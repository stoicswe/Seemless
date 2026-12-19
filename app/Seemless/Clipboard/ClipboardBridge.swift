import AppKit
import SeemlessKit

/// The Mac clipboard → Windows (clipboard.v1, WP4.5a; docs/06 "Session
/// agent: clipboard").
///
/// Every `tick` it asks which VM's window is frontmost (its desktop window,
/// a Zen window, or one of its per-app host apps). For that VM only, a Mac
/// clipboard it has not had yet (`ClipboardWatch`) is read, checked
/// (`GuestClipboard.decide`: concealed and transient items never go) and
/// sent: on the VM's long agent connection when one is open (Zen, the
/// broker, the return watcher), else on a short one, since QEMU's agent
/// channel serves one client at a time. Nothing is read or sent while no
/// guest window is in front.
@MainActor
final class ClipboardBridge {
    struct Target: Sendable {
        var vm: String
        var agentSocket: URL
    }

    /// Running VMs that may get the clipboard (setting on, connection allowed).
    var targets: () -> [Target] = { [] }
    /// The VM whose window is frontmost on the Mac, if any.
    var frontmostVM: () -> String? = { nil }
    /// The VM's long agent connection, if something holds one.
    var owner: (String) -> AgentClient? = { _ in nil }

    static let tick: Duration = .milliseconds(250)
    /// After a failed send, wait this long before trying the VM again.
    static let retryAfter: TimeInterval = 2

    private var watch = ClipboardWatch()
    private var loop: Task<Void, Never>?
    private var sending: Set<String> = []
    private var quietUntil: [String: Date] = [:]
    /// The last skip logged per VM, so a refused clipboard is logged once.
    private var lastSkip: [String: Int] = [:]

    func start() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                self?.check()
                try? await Task.sleep(for: Self.tick)
            }
        }
    }

    private func check() {
        guard let vm = frontmostVM(), !sending.contains(vm) else { return }
        let changeCount = MacPasteboard.changeCount
        guard watch.due(vm: vm, changeCount: changeCount) else { return }
        if let quiet = quietUntil[vm], quiet > Date() { return }
        guard let target = targets().first(where: { $0.vm == vm }) else { return }
        switch GuestClipboard.decide(MacPasteboard.read()) {
        case .skip(let why):
            watch.delivered(vm: vm, changeCount: changeCount)
            if lastSkip[vm] != changeCount {
                lastSkip[vm] = changeCount
                NSLog("Seemless %@: Mac clipboard not sent to Windows: %@", vm, why)
            }
        case .send(let items):
            let serial = watch.nextSerial()
            sending.insert(vm)
            Task {
                let ok = await self.send(target, serial: serial, items: items)
                self.sending.remove(vm)
                if ok {
                    self.watch.delivered(vm: vm, changeCount: changeCount)
                    self.quietUntil[vm] = nil
                } else {
                    self.quietUntil[vm] = Date().addingTimeInterval(Self.retryAfter)
                }
            }
        }
    }

    private func send(_ t: Target, serial: UInt64, items: [Seemless_V1_ClipboardItem]) async -> Bool {
        do {
            if let client = owner(t.vm), await client.isConnected {
                try await GuestClipboard.send(client, serial: serial, items: items)
            } else {
                guard FileManager.default.fileExists(atPath: t.agentSocket.path(percentEncoded: false)) else { return false }
                var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.clipboard])
                options.helloTimeout = .seconds(3)
                let client = try await AgentClient.connect(socket: t.agentSocket, options: options, connectTimeout: .seconds(2))
                defer { Task { await client.close() } }
                try await GuestClipboard.send(client, serial: serial, items: items)
            }
            NSLog("Seemless %@: Mac clipboard %llu sent to Windows: %@", t.vm, serial, GuestClipboard.describe(items))
            return true
        } catch AgentError.remote(let code, let message) where code == .unsupported {
            // Old guest tools or nobody signed in: counted as delivered so it
            // is not retried every tick; the next copy is tried again.
            NSLog("Seemless %@: Windows can't take the Mac clipboard: %@", t.vm, message)
            return true
        } catch {
            NSLog("Seemless %@: Mac clipboard not sent: %@", t.vm, String(describing: error))
            return false
        }
    }

    /// A VM stopped.
    func forget(_ vm: String) {
        watch.forget(vm: vm)
        quietUntil[vm] = nil
        lastSkip[vm] = nil
    }
}
