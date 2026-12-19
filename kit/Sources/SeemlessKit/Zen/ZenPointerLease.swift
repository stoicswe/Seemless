import Foundation

/// Windows' own pointer is never shown in Zen (docs/05 "Pointer", owner
/// 2026-11-24). UTM's viogpu3d draws a software cursor into the scanout, so
/// it is in the atlas and in tier 2 crops alike, and the host cannot take it
/// out of the pixels. Zen therefore holds a lease on the agent's
/// `SetPointerHidden` (windows.v1, agent 0.0.26): while it is held, the
/// agent swaps Windows' system cursors for transparent ones. The agent
/// gives them back 6 s after the last renewal (Zen quit or crashed), on
/// `{hidden: false}` (`release`, before the desktop window shows the
/// scanout), on a new host Hello, and when it starts or exits.
public enum ZenPointerLease {
    /// The agent restores the cursors 6 s after the last renewal.
    public static let renew: Duration = .seconds(2)
    /// After `UNSUPPORTED`, ask again this much later. An old agent says it
    /// every time; the service also says it while no session agent runs
    /// (Windows signing in, a tools update restarting the agent), and the
    /// pointer must be hidden again as soon as the agent is back.
    public static let retryAfterRefusal: Duration = .seconds(5)

    /// Keeps Windows' pointer hidden until `done()` returns true or the task
    /// is cancelled. After `UNSUPPORTED` (an agent older than 0.0.26, or no
    /// session agent running right now) it asks again after
    /// `retryAfterRefusal`, or at once when the agent's build changes.
    public static func hold(_ agent: AgentClient, renew: Duration = Self.renew,
                            retryAfterRefusal: Duration = Self.retryAfterRefusal,
                            log: @escaping @Sendable (String) -> Void = { _ in },
                            done: @escaping @MainActor () -> Bool) async {
        var refused: (build: String, at: ContinuousClock.Instant)?
        var held = false
        let clock = ContinuousClock()
        while !Task.isCancelled {
            if await done() { return }
            if let n = await agent.negotiated,
               refused.map({ $0.build != n.peerBuild || clock.now - $0.at >= retryAfterRefusal }) ?? true {
                do {
                    _ = try await agent.request(.setPointerHidden(.with { $0.hidden = true }), timeout: .seconds(1))
                    if !held { log("Windows' pointer hidden"); held = true }
                    refused = nil
                } catch AgentError.remote(.unsupported, let why) {
                    if refused == nil || held {
                        log("the agent cannot hide Windows' pointer now (\(why)): asking again in \(retryAfterRefusal)")
                    }
                    refused = (n.peerBuild, clock.now)
                    held = false
                } catch {
                    log("SetPointerHidden failed: \(error)")
                }
            }
            try? await Task.sleep(for: renew)
        }
    }

    /// Gives Windows its pointer back now (Zen ends; desktop mode needs it).
    public static func release(_ agent: AgentClient) async {
        guard await agent.negotiated != nil else { return }
        _ = try? await agent.request(.setPointerHidden(.with { $0.hidden = false }), timeout: .milliseconds(500))
    }
}
