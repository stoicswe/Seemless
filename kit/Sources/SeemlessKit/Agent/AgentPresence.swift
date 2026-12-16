import Foundation

/// Every agent connection this process has open, by agent socket, and the
/// build each one last saw. QEMU's agent chardev serves one client at a time
/// (docs/06 "Host side: AgentLink"): while Zen or the runner holds it, a
/// fresh connection cannot get a Hello, so the automatic tools update
/// (`ToolsAutoUpdate`) uses the client that holds it, and hears about every
/// Hello (first connect or `peerRestarted`) from here.
public actor AgentPresence {
    public static let shared = AgentPresence()

    private struct Entry {
        weak var client: AgentClient?
        var build: String
        var holds: Bool
    }
    private var open: [String: [ObjectIdentifier: Entry]] = [:]
    private var watchers: [String: [UUID: AsyncStream<String>.Continuation]] = [:]

    public init() {}

    /// A Hello from the agent behind `client.socketPath`.
    public func saw(_ client: AgentClient, build: String, holds: Bool = false) {
        let key = client.socketPath
        guard !key.isEmpty else { return }
        let id = ObjectIdentifier(client)
        open[key, default: [:]][id] = Entry(client: client, build: build, holds: holds)
        for c in (watchers[key] ?? [:]).values { c.yield(build) }
    }

    /// `client` closed.
    public func gone(_ client: AgentClient) {
        open[client.socketPath]?[ObjectIdentifier(client)] = nil
        if open[client.socketPath]?.isEmpty == true { open[client.socketPath] = nil }
    }

    /// An open, connected long-lived client (`Options.holdsChannel`) of the
    /// agent at `socket` and the build it last saw (nil: none open here).
    public func holder(socket: URL) async -> (client: AgentClient, build: String)? {
        let key = socket.standardizedFileURL.path(percentEncoded: false)
        for (id, e) in open[key] ?? [:] {
            guard let c = e.client else { open[key]?[id] = nil; continue }
            guard e.holds else { continue }
            if await c.isConnected { return (c, e.build) }
        }
        return nil
    }

    /// The agent at `socket` is about to restart on purpose (a tools
    /// update): every open client of this process to it expects it, not only
    /// the one the update goes over. `holder` picks any holding client; Zen's
    /// own connection must not call the restart "unresponsive" and end Zen
    /// (owner's first real Play, 2026-12-15: "Zen mode ended" mid-run-file).
    public func expectRestart(socket: String, within: Duration) async {
        for (id, e) in open[socket] ?? [:] {
            guard let c = e.client else { open[socket]?[id] = nil; continue }
            await c.expectRestart(within: within)
        }
    }

    /// The builds of every Hello the agent at `socket` sends from now on,
    /// to any client of this process.
    public func hellos(socket: URL) -> AsyncStream<String> {
        let key = socket.standardizedFileURL.path(percentEncoded: false)
        let id = UUID()
        let (stream, cont) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(4))
        watchers[key, default: [:]][id] = cont
        cont.onTermination = { _ in Task { await self.unwatch(key, id) } }
        return stream
    }

    private func unwatch(_ key: String, _ id: UUID) { watchers[key]?[id] = nil }
}
