import Foundation
import Testing
@testable import SeemlessKit

/// Automatic guest tools updates (docs/06 "Automatic tools updates"): the
/// version rule, the backoff, the record, the per-VM lock and the agent
/// connection a held channel is found by.
@Suite struct ToolsAutoUpdateTests {
    @Test func versionsParseAndCompareByNumberOnly() throws {
        let a = try #require(ToolsVersion("0.0.18 (fcc6280004e3+dirty)"))
        #expect(a.numbers == [0, 0, 18])
        #expect(a.revision == "fcc6280004e3+dirty")
        #expect(a.isDevelopment)
        let b = try #require(ToolsVersion("0.0.20"))
        #expect(a < b)
        #expect(ToolsVersion("0.0.20 (abc)") == b)
        #expect(try #require(ToolsVersion("0.1")) > b)
        #expect(try #require(ToolsVersion("0.0.9")) < a)  // numeric, not text
        for bad in ["", "x", "1..2", "-1.0.0", "1.2.3.4.5", "1.2.9999999", "١.٢.٣"] {
            #expect(ToolsVersion(bad) == nil, "\(bad)")
        }
    }

    @Test func policyUpdatesOnlyOlderAgents() {
        #expect(ToolsUpdatePolicy.decide(installed: "0.0.18 (a+dirty)", bundled: "0.0.20 (b)") == .update)
        // Same number: another build or a developer build is not an update.
        #expect(ToolsUpdatePolicy.decide(installed: "0.0.20 (a+dirty)", bundled: "0.0.20 (b)") == .upToDate)
        #expect(ToolsUpdatePolicy.decide(installed: "0.0.20 (b)", bundled: "0.0.20 (a+dirty)") == .upToDate)
        // Never downgrade.
        #expect(ToolsUpdatePolicy.decide(installed: "0.0.21 (c)", bundled: "0.0.20 (b)") == .newerInstalled)
        // A guest that reports nonsense is left alone.
        #expect(ToolsUpdatePolicy.decide(installed: "evil\u{0}", bundled: "0.0.20") == .unknown)
        #expect(ToolsUpdatePolicy.decide(installed: "0.0.18", bundled: "") == .unknown)
    }

    @Test func backoffGrowsAndCaps() {
        let minutes = (0...9).map { ToolsUpdatePolicy.backoff(failures: $0).components.seconds / 60 }
        #expect(minutes == [0, 2, 4, 8, 16, 32, 64, 120, 120, 120])
    }

    @Test func failuresBackOffPerTargetAndSuccessClears() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var r = ToolsUpdatePolicy.failed(nil, target: "0.0.20", error: "no Hello", now: t0)
        #expect(r.updateFailures == 1 && r.lastError == "no Hello")
        #expect(!ToolsUpdatePolicy.mayAttempt(r, target: "0.0.20", now: t0.addingTimeInterval(60)))
        #expect(ToolsUpdatePolicy.mayAttempt(r, target: "0.0.20", now: t0.addingTimeInterval(121)))
        // A newer target is not held back by the old one's failures.
        #expect(ToolsUpdatePolicy.mayAttempt(r, target: "0.0.21", now: t0))
        r = ToolsUpdatePolicy.failed(r, target: "0.0.20", error: "again", now: t0)
        #expect(r.updateFailures == 2)
        #expect(r.nextUpdateAttempt == t0.addingTimeInterval(240))
        #expect(ToolsUpdatePolicy.failed(r, target: "0.0.21", error: "x", now: t0).updateFailures == 1)
        r.succeeded("updated 0.0.18 → 0.0.20", version: "0.0.20 (b)", at: t0)
        #expect(r.agentVersion == "0.0.20 (b)" && r.lastError == nil && r.updateFailures == nil && r.nextUpdateAttempt == nil)
        #expect(ToolsUpdatePolicy.mayAttempt(r, target: "0.0.20", now: t0))
    }

    @Test func recordKeepsOldFilesReadable() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "tar-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = VMFiles(directory: dir)
        // A record written by Seemless before automatic updates.
        try Data(#"{"agentVersion":"0.0.18 (a)","autoAttempt":"0.0.18 (a)","lastResult":"installed 0.0.18 (a)","updated":"2026-12-15T03:16:27Z"}"#.utf8)
            .write(to: ToolsInstallRecord.url(files))
        var r = try #require(ToolsInstallRecord.load(files))
        #expect(r.lastError == nil && r.updateFailures == nil)
        r = ToolsUpdatePolicy.failed(r, target: "0.0.20", error: "boom", now: Date(timeIntervalSince1970: 1_800_000_000))
        try r.save(files)
        #expect(ToolsInstallRecord.load(files) == r)
    }

    @Test func oneUpdatePerVMAtATime() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "tal-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = VMFiles(directory: dir)
        let first = try #require(ToolsUpdateLock(files))
        #expect(ToolsUpdateLock(files) == nil)
        first.release()
        let again = try #require(ToolsUpdateLock(files))
        again.release()
    }

    /// Only a connection that says it holds the channel (Zen, the runner)
    /// is used for an update; short ones (syncs, program lists) are not.
    /// Every Hello reaches the watchers.
    @Test func presenceFindsTheHolderAndReportsHellos() async throws {
        var script = MockAgentScript()
        script.build = "seemless-agent-svc 0.0.18 (abc)"
        let dir = URL(filePath: "/tmp/stu-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let presence = AgentPresence.shared
        let hellos = await presence.hellos(socket: socket)
        let server = Task { try await MockAgent(script: script).serve(socket: socket, connections: 2) }
        defer { server.cancel() }

        let short = try await AgentClient.connect(socket: socket, connectTimeout: .seconds(5))
        #expect(await presence.holder(socket: socket) == nil)
        var it = hellos.makeAsyncIterator()
        #expect(await it.next() == "seemless-agent-svc 0.0.18 (abc)")
        await short.close()

        let held = try await AgentClient.connect(socket: socket, options: AgentClient.Options().holding(), connectTimeout: .seconds(5))
        let found = try #require(await presence.holder(socket: socket))
        #expect(found.client === held)
        #expect(GuestTools.version(fromBuild: found.build) == "0.0.18 (abc)")
        await held.close()
        try await Task.sleep(for: .milliseconds(100))
        #expect(await presence.holder(socket: socket) == nil)
    }

    /// A restart the host asked for (a tools update) does not make the
    /// client unresponsive, so Zen keeps its windows; the fresh Hello counts.
    @Test func expectedRestartIsNotUnresponsive() async throws {
        var script = MockAgentScript()
        script.steps = [.pings(false), .sleep(milliseconds: 500), .hello, .pings(true), .sleep(milliseconds: 300)]
        let dir = URL(filePath: "/tmp/str-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let server = Task { try await MockAgent(script: script).serve(socket: socket) }
        defer { server.cancel() }
        let o = AgentClient.Options(heartbeatInterval: .milliseconds(50), missedPings: 2).holding()
        let client = try await AgentClient.connect(socket: socket, options: o, connectTimeout: .seconds(5))
        await client.expectRestart(within: .seconds(10))
        let states = client.states
        let watch = Task { () -> [String] in
            var seen: [String] = []
            for await s in states {
                switch s {
                case .unresponsive: seen.append("unresponsive")
                case .peerRestarted: seen.append("restarted")
                default: break
                }
            }
            return seen
        }
        // Wait for the restart rather than a fixed time: on a busy CI runner
        // the mock's scripted sleeps run seconds late.
        try await waitUntil { await client.restarts >= 1 }
        #expect(await client.restarts == 1)
        await client.close()
        #expect(await watch.value == ["restarted"])
    }

    /// A tools update that brings the agent back in two steps (a fresh
    /// Hello, then another silence) and a second client of this process on
    /// the same socket: neither ends Zen (2026-12-15).
    @Test func restartInStepsAndOtherClientsAreExcused() async throws {
        var script = MockAgentScript()
        script.steps = [.pings(false), .sleep(milliseconds: 400), .hello, .pings(false), .sleep(milliseconds: 400),
                        .hello, .pings(true), .sleep(milliseconds: 300)]
        let dir = URL(filePath: "/tmp/sts-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let server = Task { try await MockAgent(script: script).serve(socket: socket) }
        defer { server.cancel() }
        let o = AgentClient.Options(heartbeatInterval: .milliseconds(50), missedPings: 2).holding()
        let client = try await AgentClient.connect(socket: socket, options: o, connectTimeout: .seconds(5))
        // Told through AgentPresence, as when the update goes over another client.
        await AgentPresence.shared.expectRestart(socket: client.socketPath, within: .seconds(10))
        let states = client.states
        let watch = Task { () -> [String] in
            var seen: [String] = []
            for await s in states {
                switch s {
                case .unresponsive: seen.append("unresponsive")
                case .peerRestarted: seen.append("restarted")
                default: break
                }
            }
            return seen
        }
        try await waitUntil { await client.restarts >= 2 }
        #expect(await client.restarts == 2)
        await client.close()
        #expect(await watch.value == ["restarted", "restarted"])
    }

    /// Quit and Stop ask Windows to shut down over the client that holds the
    /// one-client agent channel (Zen, the runner). Before 2026-12-15 they
    /// opened a new connection, got no Hello, and fell back to the power
    /// button; the owner's VM was cut off mid-shutdown.
    @Test func shutdownGoesOverTheHeldClient() async throws {
        var script = MockAgentScript()
        script.capabilities = [AgentHandshake.Capability.core, AgentHandshake.Capability.system]
        let dir = URL(filePath: "/tmp/sdh-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let log = LogLines()
        let server = Task { try await MockAgent(script: script) { log.add($0) }.serve(socket: socket, connections: 1) }
        defer { server.cancel() }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: socket.path(percentEncoded: false)) {
            try await Task.sleep(for: .milliseconds(20))
        }
        let o = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.system]).holding()
        let held = try await AgentClient.connect(socket: socket, options: o, connectTimeout: .seconds(5))
        #expect(await AgentLink.requestShutdown(socket: socket))
        #expect(log.all.contains { $0.contains("← shutdown") }, "\(log.all)")
        await held.close()
    }
}

final class LogLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
    var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
}

/// Polls `condition` every 20 ms until it holds or `timeout` passes. Timing
/// tests use it instead of a fixed sleep: CI runners have few cores, and
/// with hundreds of tests starting at once wakeups come seconds late.
private func waitUntil(timeout: Duration = .seconds(10), _ condition: () async -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
}
