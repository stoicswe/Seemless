import AppKit
import SeemlessKit

/// Windows toasts → Mac notifications for every running VM (notifications.v1,
/// docs/05 "Notifications").
///
/// - While something holds the VM's agent channel for long (Zen, a per-app
///   host broker, the return watcher), that owner forwards the toast events
///   here (`event`) and the bridge watches on its connection (`attach`).
/// - Otherwise (a VM running in its desktop window, or in the background)
///   the bridge looks every `pollInterval` with a short connection, as the
///   agent link does for the clock: the channel serves one client at a time.
/// - `GuestNotificationCenter` decides what is posted and withdrawn. With
///   per-app hosts a toast goes to its program's host, which posts it as
///   its own (`deliverToHost`); otherwise Seemless posts it with the
///   program's icon.
/// - A click opens the program: Zen is entered if needed, the program's Mac
///   app comes forward, and the guest opens the toast's sender
///   (`ActivateNotification`).
@MainActor
final class NotificationBridge {
    /// A running VM the bridge may look at.
    struct Target: Sendable {
        var vm: String
        var agentSocket: URL
    }

    /// Running VMs whose agent may be asked (setting on, agent allowed).
    var targets: () -> [Target] = { [] }
    /// Gives a toast to the VM's per-app host for its program; true when one took it.
    var deliverToHost: (String, GuestNotification, Seemless_V1_Notification) async -> Bool = { _, _, _ in false }
    /// The toast left Windows: hosts withdraw theirs.
    var withdrawFromHost: (String, UInt64) async -> Void = { _, _ in }
    /// The user clicked a toast: bring its program forward (enter Zen if needed).
    /// Returns once the VM's long connection, if any, is attached.
    var openProgram: (String, GuestNotification?) async -> Void = { _, _ in }

    static let pollInterval: Duration = .seconds(3)
    /// Watches on long connections are renewed this often (an agent restart forgets them).
    static let renewInterval: TimeInterval = 15

    private struct VMState {
        var center = GuestNotificationCenter()
        var owner: AgentClient?
        var renewed: Date?
        /// No agent with notifications.v1 answered: wait before asking again.
        var quietUntil: Date?
    }
    private var vms: [String: VMState] = [:]
    private var loop: Task<Void, Never>?
    private let poster = GuestNotificationPoster.shared

    func start() {
        guard loop == nil else { return }
        poster.install()
        poster.onClick = { [weak self] ref in self?.clicked(ref) }
        poster.onDismiss = { [weak self] ref in self?.dismissed(ref) }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.tick()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    // MARK: Long connections

    /// `client` holds the VM's agent channel from now on (Zen, a broker or
    /// the return watcher); its owner forwards toast events to `event`.
    func attach(_ vm: String, client: AgentClient) {
        vms[vm, default: VMState()].owner = client
        vms[vm]?.renewed = nil
        Task { await self.watch(vm, client: client) }
    }

    /// From an owner's event loop.
    func event(_ vm: String, _ body: Seemless_V1_Envelope.OneOf_Body) {
        guard enabled(vm) else { return }
        switch body {
        case .notification(let n):
            guard let changes = vms[vm]?.center.added(n) else { return }
            apply(vm, changes, client: vms[vm]?.owner)
        case .notificationRemoved(let r):
            guard let changes = vms[vm]?.center.removed(r.id) else { return }
            apply(vm, changes, client: nil)
        default:
            break
        }
    }

    private func enabled(_ vm: String) -> Bool { targets().contains { $0.vm == vm } }

    private func watch(_ vm: String, client: AgentClient) async {
        guard enabled(vm), await client.isConnected,
              await client.negotiated?.capabilities.contains(AgentHandshake.Capability.notifications) == true else { return }
        vms[vm]?.renewed = Date()
        do {
            let w = try await GuestNotifications.watch(client)
            guard let changes = vms[vm]?.center.list(w) else { return }
            apply(vm, changes, client: client)
        } catch {
            NSLog("Seemless %@: WatchNotifications failed: %@", vm, String(describing: error))
        }
    }

    // MARK: Polling

    private func tick() async {
        let targets = targets()
        let names = Set(targets.map(\.vm))
        // VMs that stopped (or turned the setting off): their notifications go.
        for (vm, state) in vms where !names.contains(vm) {
            for id in state.center.live.keys { poster.withdraw(vm: vm, id: id) }
            vms[vm] = nil
        }
        for t in targets {
            var state = vms[t.vm, default: VMState()]
            if let owner = state.owner {
                if await owner.isConnected {
                    if Date().timeIntervalSince(state.renewed ?? .distantPast) > Self.renewInterval { await watch(t.vm, client: owner) }
                    continue
                }
                // The owner ended: the guest lists again on the next poll; nothing is posted twice.
                state.owner = nil
                state.center.reset()
                vms[t.vm] = state
            }
            if let quiet = state.quietUntil, quiet > Date() { continue }
            vms[t.vm] = state
            await poll(t)
        }
    }

    private func poll(_ t: Target) async {
        guard FileManager.default.fileExists(atPath: t.agentSocket.path(percentEncoded: false)) else { return }
        var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.notifications])
        options.helloTimeout = .seconds(3)
        guard let client = try? await AgentClient.connect(socket: t.agentSocket, options: options, connectTimeout: .seconds(1)) else { return }
        defer { Task { await client.close() } }
        guard await client.negotiated?.capabilities.contains(AgentHandshake.Capability.notifications) == true else {
            vms[t.vm]?.quietUntil = Date().addingTimeInterval(60)   // old tools, or nobody signed in
            return
        }
        guard vms[t.vm]?.owner == nil else { return }   // Zen connected meanwhile
        do {
            let w = try await GuestNotifications.watch(client, timeout: .seconds(5))
            guard let changes = vms[t.vm]?.center.list(w) else { return }
            await applyNow(t.vm, changes, client: client)
        } catch {
            NSLog("Seemless %@: notification poll failed: %@", t.vm, String(describing: error))
        }
    }

    // MARK: Posting

    private func apply(_ vm: String, _ changes: [GuestNotificationCenter.Change], client: AgentClient?) {
        guard !changes.isEmpty else { return }
        Task { await self.applyNow(vm, changes, client: client) }
    }

    private func applyNow(_ vm: String, _ changes: [GuestNotificationCenter.Change], client: AgentClient?) async {
        for change in changes {
            switch change {
            case .post(let n):
                if !n.programKey.isEmpty, await deliverToHost(vm, n, Self.proto(n)) { continue }
                await poster.post(n, vm: vm, icon: await icon(for: n, client: client))
            case .withdraw(let id):
                poster.withdraw(vm: vm, id: id)
                await withdrawFromHost(vm, id)
            case .dismissInGuest(let id):
                // AutoPlay for one of Seemless's own drives: gone in Windows too.
                if let client, await client.isConnected {
                    do { try await GuestNotifications.dismiss(client, id: id) } catch {
                        NSLog("Seemless %@: can't dismiss AutoPlay toast %llu: %@", vm, id, String(describing: error))
                    }
                }
            }
        }
    }

    /// The program's icon: the agent's (GetIcon, as app hosts get theirs),
    /// else the logo the toast carried.
    private func icon(for n: GuestNotification, client: AgentClient?) async -> Data? {
        if n.iconID != 0, let client, await client.isConnected,
           let reply = try? await client.request(.getIcon(.with { $0.iconID = n.iconID; $0.size = 64 }), timeout: .seconds(3)),
           case .iconImage(let icon)? = reply.body, icon.iconID == n.iconID, (try? AppHostIcon.decode(png: icon.png)) != nil {
            return icon.png
        }
        return n.imagePNG
    }

    /// The validated toast in protocol form, for a host's relay.
    static func proto(_ n: GuestNotification) -> Seemless_V1_Notification {
        .with {
            $0.id = n.id
            $0.appKey = n.appKey
            $0.appName = n.appName
            $0.title = n.title
            $0.body = n.body
            $0.programKey = n.programKey
            $0.iconID = n.iconID
            $0.createdUnixMs = Int64(n.created.timeIntervalSince1970 * 1000)
        }
    }

    // MARK: Clicks

    private func clicked(_ ref: GuestNotificationPoster.Ref) {
        let n = vms[ref.vm]?.center.live[ref.id]
        vms[ref.vm]?.center.handled(ref.id)
        Task {
            await openProgram(ref.vm, n)
            await send(ref.vm) { try await GuestNotifications.activate($0, id: ref.id) }
        }
    }

    /// A per-app host acted on a toast it posted (through its relay).
    func hostHandled(_ vm: String, id: UInt64) {
        vms[vm]?.center.handled(id)
    }

    /// Whether `client` is the VM's attached long connection (for owners' checks).
    func isAttached(_ vm: String) -> Bool { vms[vm]?.owner != nil }

    private func dismissed(_ ref: GuestNotificationPoster.Ref) {
        vms[ref.vm]?.center.handled(ref.id)
        Task { await send(ref.vm) { try await GuestNotifications.dismiss($0, id: ref.id) } }
    }

    /// On the long connection if there is one, else on a short one. The
    /// agent acts only on toasts it listed to the current host connection
    /// (a new connection, Zen's included, starts with none), so it watches first.
    private func send(_ vm: String, _ body: @escaping (AgentClient) async throws -> Void) async {
        do {
            if let owner = vms[vm]?.owner, await owner.isConnected {
                _ = try await GuestNotifications.watch(owner)
                try await body(owner)
                return
            }
            guard let t = targets().first(where: { $0.vm == vm }) else { return }
            var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.notifications])
            options.helloTimeout = .seconds(4)
            let client = try await AgentClient.connect(socket: t.agentSocket, options: options, connectTimeout: .seconds(3))
            defer { Task { await client.close() } }
            // A new connection's agent knows only what it has listed to it.
            _ = try await GuestNotifications.watch(client)
            try await body(client)
        } catch {
            NSLog("Seemless %@: notification request failed: %@", vm, String(describing: error))
        }
    }
}
