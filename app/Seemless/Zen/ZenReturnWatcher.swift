import Foundation
import SeemlessKit

/// Runs while the desktop window shows a VM that Zen handed over to (its
/// last program closed): follows the agent's window list and calls
/// `onProgramOpened` once a program window has stayed open for a moment, so
/// the app can go back to Zen (owner, 2026-12-13; docs/05 "Mode
/// transitions"). It holds the VM's agent channel, which serves one client
/// at a time, so it must be stopped (and `closed` awaited) before Zen
/// connects again.
@MainActor
final class ZenReturnWatcher {
    let vm: String
    var onProgramOpened: ((ZenReturnWatcher) -> Void)?
    /// Toast events for the app's notification bridge (notifications.v1).
    var onNotificationEvent: ((Seemless_V1_Envelope.OneOf_Body) -> Void)?
    /// Windows events for the Log/Terminal page (events.v1).
    var onConsoleEvent: ((Seemless_V1_Envelope.OneOf_Body) -> Void)?
    /// The Log/Terminal page's PowerShell runs over this connection meanwhile.
    let processFeed: GuestProcessFeed
    private(set) var closed: Task<Void, Never>?
    let agent: AgentClient
    // Bounds only clamp rectangles; "is a program open" does not depend on them.
    private var model = ZenWindowModel(bounds: GuestRect(x: 0, y: 0, width: 16384, height: 16384))
    private var watch = ZenReturnWatch()
    private var tasks: [Task<Void, Never>] = []
    private var check: Task<Void, Never>?
    private var stopped = false
    private let clock = ContinuousClock()
    private let started: ContinuousClock.Instant

    static func start(vm: String, agentSocket: URL) async throws -> ZenReturnWatcher {
        let agent = try await AgentClient.connect(
            socket: agentSocket,
            options: AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.windows,
                                                        AgentHandshake.Capability.notifications,
                                                        AgentHandshake.Capability.process, AgentHandshake.Capability.events,
                                                        AgentHandshake.Capability.shell]).holding(),
            connectTimeout: .seconds(3))
        return ZenReturnWatcher(vm: vm, agent: agent)
    }

    private init(vm: String, agent: AgentClient) {
        self.vm = vm
        self.agent = agent
        processFeed = GuestProcessFeed(client: agent)
        started = clock.now
        tasks.append(Task { [weak self] in
            for await envelope in agent.events {
                guard let body = envelope.body else { continue }
                self?.handle(body)
            }
            self?.stop()       // agent gone (VM stopped, agent restarting): nothing to watch
        })
        let feed = processFeed
        tasks.append(Task {
            for await state in agent.states { if case .peerRestarted = state { feed.agentRestarted() } }
        })
    }

    private var now: Double {
        let d = clock.now - started
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    private func handle(_ body: Seemless_V1_Envelope.OneOf_Body) {
        guard !stopped else { return }
        if processFeed.feed(body) { return }
        switch body {
        case .notification, .notificationRemoved:
            onNotificationEvent?(body)
            return
        case .guestEvents:
            onConsoleEvent?(body)
            return
        default: break
        }
        _ = model.apply(body)
        guard case .checkAfter(let delay) = watch.update(hasOpenWindows: model.hasOpenAppWindows, now: now) else { return }
        check?.cancel()
        check = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopped,
                  self.watch.shouldReturn(hasOpenWindows: self.model.hasOpenAppWindows, now: self.now) else { return }
            if ZenDiagnostics.stats {
                NSLog("Zen %@: a program opened on the desktop: back to Zen", self.vm)
            }
            self.onProgramOpened?(self)
        }
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        check?.cancel()
        for t in tasks { t.cancel() }
        processFeed.end("the connection to Windows ended")
        let agent = agent
        closed = Task { await agent.close() }
    }
}
