import Darwin
import Foundation
import Testing
@testable import SeemlessKit

// FineWine runner contract v1 (WP6.9, docs/spikes/finewine-runner.md §2A).
// Drives the built `seemless-finewine-runner` the way FineWine will: argv
// only, a poisoned environment, stdin /dev/null, the prefix as the working
// folder. Behind it: a `RunnerBroker` with `DirectRunnerBackend` over a
// mock agent (proto/mock/process.json, copied into the fixtures). The cases
// are data (Fixtures/finewine-runner-v1/cases.json) so FineWine's side can
// run the same table against a real runner.

private let fixtures = URL(filePath: #filePath).deletingLastPathComponent()
    .appending(path: "Fixtures/finewine-runner-v1", directoryHint: .isDirectory)

/// The runner next to this test bundle (the test target depends on it).
private func runnerExecutable() -> URL? {
    var dir = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent()
    for _ in 0..<3 {
        let c = dir.appending(path: "seemless-finewine-runner")
        if FileManager.default.isExecutableFile(atPath: c.path(percentEncoded: false)) { return c }
        dir = dir.deletingLastPathComponent()
    }
    return nil
}
private final class BundleToken {}

/// A storage root with one VM ("Windows 11"), a FineWine-style prefix, a
/// mock agent and a broker on the root's own socket.
private final class Rig: @unchecked Sendable {
    let dir: URL
    let root: URL
    let prefix: URL
    let agentSocket: URL
    let broker: RunnerBroker
    let backend: DirectRunnerBackend
    /// Set: the VM "boots" this long before the agent answers (§2A.12).
    let slow: SlowBackend?
    let server: Task<Void, Error>
    let mockLog = LogBox()

    init(grace: Duration = .seconds(1), agentDelay: Duration? = nil,
         wrap: ((DirectRunnerBackend) -> RunnerBackend)? = nil) async throws {
        let id = UUID().uuidString.prefix(8)
        dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fw-contract-\(id)", directoryHint: .isDirectory)
        root = dir.appending(path: "root", directoryHint: .isDirectory)
        prefix = dir.appending(path: "Prefixes/Test", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: prefix, withIntermediateDirectories: true)
        try Data(#"{"name":"Test","runtimeID":"seemless","runnerTarget":"Windows 11"}"#.utf8)
            .write(to: prefix.appending(path: "finewine.json"))
        let layout = StorageLayout(root: root)
        let files = VMFiles(directory: layout.vm(named: "Windows 11"))
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        try JSONEncoder().encode(VMConfig(name: "Windows 11", cpuCount: 2, memoryMiB: 4096, macAddress: "02:00:00:00:00:01"))
            .write(to: files.config)
        // §2A.10: Mac files for `run-file` ({dir}/…).
        try Data("MZ".utf8).write(to: dir.appending(path: "fwsteam.exe"))
        try Data("MZ".utf8).write(to: dir.appending(path: "con.EXE"))
        try Data("MZ".utf8).write(to: dir.appending(path: "helper.dll"))
        try FileManager.default.createDirectory(at: dir.appending(path: "folder.exe"), withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: dir.appending(path: "link.exe"), withDestinationURL: dir.appending(path: "fwsteam.exe"))
        // §2A.11: a game folder for `play` ({dir}/Game) and a link to it.
        try FileManager.default.createDirectory(at: dir.appending(path: "Game/Data"), withIntermediateDirectories: true)
        try Data("MZ".utf8).write(to: dir.appending(path: "Game/Game.exe"))
        try Data("data".utf8).write(to: dir.appending(path: "Game/Data/a.pak"))
        try? FileManager.default.createSymbolicLink(at: dir.appending(path: "GameLink"), withDestinationURL: dir.appending(path: "Game"))
        // §2A.9: channels are refused here (agent on, Files off).
        let qFiles = VMFiles(directory: layout.vm(named: "Quarantined (Files off)"))
        try FileManager.default.createDirectory(at: qFiles.directory, withIntermediateDirectories: true)
        var q = VMConfig(name: "Quarantined (Files off)", cpuCount: 2, memoryMiB: 4096, macAddress: "02:00:00:00:00:02")
        q.quarantine = Quarantine(agent: true, files: false)
        try JSONEncoder().encode(q).write(to: qFiles.config)
        agentSocket = URL(filePath: "/tmp/fw-contract-\(id).sock")
        let script = try MockAgentScript.load(fixtures.appending(path: "agent.json"))
        let log = mockLog
        let mock = MockAgent(script: script) { log.add($0) }
        let socket = agentSocket
        server = Task { try await mock.serve(socket: socket, connections: nil) }
        for _ in 0..<50 where !FileManager.default.fileExists(atPath: socket.path(percentEncoded: false)) {
            try await Task.sleep(for: .milliseconds(20))
        }
        backend = DirectRunnerBackend(layout: layout, socket: agentSocket)
        let direct = backend
        let slowed = agentDelay.map { SlowBackend(inner: direct, delay: $0) }
        slow = slowed
        let chosen: RunnerBackend = wrap?(direct) ?? slowed.map { $0 as RunnerBackend } ?? direct
        broker = RunnerBroker(backend: chosen, socketPath: RunnerMain.socketPath(storageRoot: root), grace: grace)
        try await broker.start()
    }

    func close() async {
        await broker.stop()
        await backend.close()
        server.cancel()
        unlink(agentSocket.path(percentEncoded: false))
        try? FileManager.default.removeItem(at: dir)
    }
}

/// A VM that takes `delay` to boot: `vm: starting`/`waiting` first.
struct SlowBackend: RunnerBackend {
    let inner: DirectRunnerBackend
    let delay: Duration
    func agent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        progress(RunnerVMProgress.starting(vm: vm).text)
        progress(RunnerVMProgress.waitingForWindows.text)
        try await Task.sleep(for: delay)
        return try await inner.agent(for: vm, progress: progress)
    }
    func stage(file: URL, vm: String, keepDrives: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await inner.stage(file: file, vm: vm, keepDrives: keepDrives, progress: progress)
    }
    func showSettings(vm: String) async throws { try await inner.showSettings(vm: vm) }
    func channel(vm: String, name: String, progress: @escaping @Sendable (String) -> Void) async throws -> GuestChannels.Channel {
        try await inner.channel(vm: vm, name: name, progress: progress)
    }
    func plugGame(folder: URL, mountAt: String, vm: String, agent: RunnerAgent, deps: Bool,
                  progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession {
        try await inner.plugGame(folder: folder, mountAt: mountAt, vm: vm, agent: agent, deps: deps, progress: progress)
    }
    func unplugGame(_ session: GameDiskSession, vm: String, agent: RunnerAgent?) async -> GameDiskSession.Outcome {
        await inner.unplugGame(session, vm: vm, agent: agent)
    }
}

/// Zen ending under a request (owner's Rainbow Six Siege Play,
/// 2026-12-19): the agent connection a step holds closes before its program
/// starts. The first `stage`, `channel` and `plugGame` each lose it; the
/// first agent handed out for a `launch` is closed right after.
actor LosingBackend: RunnerBackend {
    let inner: DirectRunnerBackend
    private(set) var lost: [String] = []
    private var agents = 0
    init(inner: DirectRunnerBackend) { self.inner = inner }

    private func loseOnce(_ what: String) -> Bool {
        if lost.contains(what) { return false }
        lost.append(what)
        return true
    }

    func agent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        let a = try await inner.agent(for: vm, progress: progress)
        agents += 1
        if agents == 1, loseOnce("agent") { await a.client.close() }      // Zen ended right after
        return a
    }
    func stage(file: URL, vm: String, keepDrives: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        // As the app's probe sees it: "agent connection closed: Zen mode ended".
        if loseOnce("stage") { throw AgentError.disconnected("Zen mode ended") }
        return try await inner.stage(file: file, vm: vm, keepDrives: keepDrives, progress: progress)
    }
    func showSettings(vm: String) async throws { try await inner.showSettings(vm: vm) }
    func channel(vm: String, name: String, progress: @escaping @Sendable (String) -> Void) async throws -> GuestChannels.Channel {
        if loseOnce("channel") {
            throw RunnerBrokerError(.vm, "Windows did not make channel \(name) usable: agent connection closed: closed by the host", agentLost: true)
        }
        return try await inner.channel(vm: vm, name: name, progress: progress)
    }
    func plugGame(folder: URL, mountAt: String, vm: String, agent: RunnerAgent, deps: Bool,
                  progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession {
        // Zen stops (the desktop window opens) as Windows mounts the disk.
        if loseOnce("plug") { await agent.client.close() }
        return try await inner.plugGame(folder: folder, mountAt: mountAt, vm: vm, agent: agent, deps: deps, progress: progress)
    }
    func unplugGame(_ session: GameDiskSession, vm: String, agent: RunnerAgent?) async -> GameDiskSession.Outcome {
        await inner.unplugGame(session, vm: vm, agent: agent)
    }
}

final class LogBox: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func add(_ s: String) { lock.withLock { lines.append(s) } }
    var all: [String] { lock.withLock { lines } }
}

/// One runner run: its status, stdout, stderr.
private struct Run {
    var status: Int32
    var stdout: String
    var stderr: String
    var finalLine: String { stderr.split(whereSeparator: \.isNewline).last.map(String.init) ?? "" }
}

private func runRunner(_ exe: URL, _ argv: [String], cwd: URL,
                       signalAfterStart: Int32? = nil, killAfterStart: Bool = false,
                       signalAfterLine: (String, Int32)? = nil) async throws -> Run {
    let p = Process()
    p.executableURL = exe
    p.arguments = argv
    p.currentDirectoryURL = cwd
    // FineWine's variables (and a few others) must change nothing (D17).
    p.environment = ["WINEPREFIX": "/nonexistent", "WINEDEBUG": "+all", "WINEDLLOVERRIDES": "x=n",
                     "SEEMLESS_ROOT": "/nonexistent", "HOME": cwd.path(percentEncoded: false),
                     "PATH": "/nonexistent", "TMPDIR": "/nonexistent"]
    p.standardInput = FileHandle.nullDevice
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    let errText = LogBox(), outBox = LogBox(), done = LogBox()
    err.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { h.readabilityHandler = nil; done.add("err"); return }
        errText.add(String(decoding: d, as: UTF8.self))
    }
    out.fileHandleForReading.readabilityHandler = { h in
        let d = h.availableData
        if d.isEmpty { h.readabilityHandler = nil; done.add("out"); return }
        outBox.add(String(decoding: d, as: UTF8.self))
    }
    try p.run()
    if signalAfterStart != nil || killAfterStart {
        for _ in 0..<500 where !errText.all.joined().contains("seemless: started ") {
            try await Task.sleep(for: .milliseconds(10))
        }
        if killAfterStart { kill(p.processIdentifier, SIGKILL) }
        else if let s = signalAfterStart { kill(p.processIdentifier, s) }
    }
    if let (line, sig) = signalAfterLine {
        for _ in 0..<500 where !errText.all.joined().contains(line) { try await Task.sleep(for: .milliseconds(10)) }
        kill(p.processIdentifier, sig)
    }
    while p.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    for _ in 0..<500 where done.all.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    return Run(status: p.terminationStatus, stdout: outBox.all.joined(), stderr: errText.all.joined())
}

/// A run whose reader goes away: FineWine closes the runner's stdout and
/// stderr (after `closeAfter` shows on stderr, else at once), then
/// optionally signals it. Only the status is left to see.
private func runRunnerClosingPipes(_ exe: URL, _ argv: [String], cwd: URL,
                                   closeAfter: String? = nil, thenSignal: Int32? = nil) async throws -> Int32 {
    let p = Process()
    p.executableURL = exe
    p.arguments = argv
    p.currentDirectoryURL = cwd
    p.environment = ["HOME": cwd.path(percentEncoded: false), "PATH": "/nonexistent"]
    p.standardInput = FileHandle.nullDevice
    let out = Pipe(), err = Pipe()
    p.standardOutput = out
    p.standardError = err
    try p.run()
    // Our copies of the write ends must go too, or the pipe never breaks.
    try out.fileHandleForWriting.close()
    try err.fileHandleForWriting.close()
    if let closeAfter {
        var seen = ""
        let fd = err.fileHandleForReading.fileDescriptor
        for _ in 0..<500 where !seen.contains(closeAfter) {
            seen += readSome(fd, timeout: 0.01)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(seen.contains(closeAfter), "never saw \(closeAfter): \(seen)")
    }
    try out.fileHandleForReading.close()
    try err.fileHandleForReading.close()
    if let thenSignal { kill(p.processIdentifier, thenSignal) }
    for _ in 0..<1500 where p.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    if p.isRunning { p.terminate(); Issue.record("runner hung with closed pipes") }
    p.waitUntilExit()
    // A crash (the old NSFileHandleOperationException → SIGABRT) is an
    // uncaught signal, not an exit status.
    #expect(p.terminationReason == .exit, "runner died of signal \(p.terminationStatus)")
    return p.terminationStatus
}

/// What arrives on `fd` within `timeout` seconds ("" for nothing).
private func readSome(_ fd: Int32, timeout: Double) -> String {
    var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard poll(&p, 1, Int32(timeout * 1000)) > 0 else { return "" }
    var buf = [UInt8](repeating: 0, count: 256)
    let n = read(fd, &buf, buf.count)
    return n > 0 ? String(decoding: buf[..<n], as: UTF8.self) : ""
}

@Suite(.serialized)
struct FineWineRunnerContractTests {
    @Test func casesFromTheFixtureTable() async throws {
        guard let exe = runnerExecutable() else {
            Issue.record("seemless-finewine-runner not built next to the tests")
            return
        }
        let rig = try await Rig()
        defer { Task { await rig.close() } }
        let data = try Data(contentsOf: fixtures.appending(path: "cases.json"))
        let table = try JSONDecoder().decode(JSONValue.self, from: data)
        for c in table["cases"]?.arrayValue ?? [] {
            let name = c["name"]?.stringValue ?? "?"
            let result = rig.dir.appending(path: "result-\(UUID().uuidString.prefix(6)).json").path(percentEncoded: false)
            var argv = (c["argv"]?.arrayValue ?? []).compactMap(\.stringValue).map {
                $0.replacingOccurrences(of: "{prefix}", with: rig.prefix.path(percentEncoded: false))
                    .replacingOccurrences(of: "{result}", with: result)
                    .replacingOccurrences(of: "{dir}", with: rig.dir.path(percentEncoded: false))
            }
            argv += ["--root", rig.root.path(percentEncoded: false)]
            let sig: Int32? = c["signal"]?.stringValue == "TERM" ? SIGTERM : nil
            let run = try await runRunner(exe, argv, cwd: rig.prefix, signalAfterStart: sig)
            #expect(run.status == Int32(c["status"]?.intValue ?? -1), "\(name): status \(run.status)\n\(run.stderr)")
            if let f = c["final"]?.stringValue { #expect(run.finalLine == f, "\(name): \(run.stderr.debugDescription)") }
            if let f = c["finalPrefix"]?.stringValue { #expect(run.finalLine.hasPrefix(f), "\(name): \(run.finalLine)") }
            if let s = c["stdout"]?.stringValue { #expect(run.stdout.contains(s), "\(name): stdout \(run.stdout)") }
            if let want = c["vmLines"]?.arrayValue {
                let got = run.stderr.split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix("seemless: vm: ") }
                #expect(got == want.compactMap(\.stringValue), "\(name): vm lines \(got)")
            }
            if let want = c["result"]?.objectValue {
                let got = (try? Data(contentsOf: URL(filePath: result)))
                    .flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
                #expect(got?["protocol"]?.intValue == 1, "\(name): result file")
                for (k, v) in want { #expect(got?[k] == v, "\(name): result \(k) = \(String(describing: got?[k]))") }
                var st = stat()
                if stat(result, &st) == 0 { #expect(st.st_mode & 0o777 == 0o600, "\(name): result mode") }
            }
            if c["json"] != nil || c["jsonKeys"] != nil {
                let lines = run.stdout.split(whereSeparator: \.isNewline)
                #expect(lines.count == 1, "\(name): one JSON object on stdout")
                let v = lines.first.flatMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
                for (k, want) in c["json"]?.objectValue ?? [:] { #expect(v?[k] == want, "\(name): \(k)") }
                for k in (c["jsonKeys"]?.arrayValue ?? []).compactMap(\.stringValue) { #expect(v?[k] != nil, "\(name): \(k)") }
            }
        }
    }

    /// §2A.12: a slow boot prints the vm steps; FineWine's Cancel (SIGTERM)
    /// while the VM boots ends the runner at once (143, `terminated`), and
    /// the program is never started when the VM is up.
    @Test func commandsSurviveTheAgentConnectionClosingBeforeTheProgramStarts() async throws {
        guard let exe = runnerExecutable() else { Issue.record("runner not built"); return }
        var losing: LosingBackend?
        let rig = try await Rig(wrap: { d in let l = LosingBackend(inner: d); losing = l; return l })
        defer { Task { await rig.close() } }
        let p = rig.prefix.path(percentEncoded: false), r = rig.root.path(percentEncoded: false), d = rig.dir.path(percentEncoded: false)
        let note = "seemless: the connection to the Windows agent was interrupted; reconnecting"

        // launch: the agent it was given is already closed; a fresh one runs it.
        let launch = try await runRunner(exe, ["launch", "--prefix", p, "--target", "Windows 11",
            "--path", #"C:\Windows\System32\cmd.exe"#, "--arg", "/c", "--arg", "exit 7", "--root", r], cwd: rig.prefix)
        #expect(launch.status == 7, "\(launch.stderr)")

        // FineWine's Steam Play order: channel, run-file, channel, play.
        let ch = try await runRunner(exe, ["channel", "--prefix", p, "--target", "Windows 11", "--name", "files", "--root", r], cwd: rig.prefix)
        #expect(ch.status == 0, "\(ch.stderr)")
        #expect(ch.stderr.contains(note), "\(ch.stderr)")
        #expect(ch.stdout.contains(#""port":"app.seemless.chan.files""#), "\(ch.stdout)")

        let rf = try await runRunner(exe, ["run-file", "--prefix", p, "--target", "Windows 11", "--file", "\(d)/fwsteam.exe", "--root", r],
                                     cwd: rig.prefix)
        #expect(rf.stderr.contains(note), "\(rf.stderr)")
        #expect(rf.stderr.contains("seemless: started "), "\(rf.stderr)")
        #expect(!rf.finalLine.hasPrefix("seemless: failed"), "\(rf.stderr)")

        let result = rig.dir.appending(path: "r-lost-play.json").path(percentEncoded: false)
        let play = try await runRunner(exe, ["play", "--prefix", p, "--target", "Windows 11", "--folder", "\(d)/Game",
            "--mount-at", #"C:\Games\Test"#, "--path", #"{game}\Game.exe"#, "--cwd", "{game}", "--arg", "{{game}}",
            "--result", result, "--root", r], cwd: rig.prefix)
        #expect(play.status == 9, "\(play.stderr)")
        #expect(play.stderr.contains(note), "\(play.stderr)")
        #expect(play.stdout.contains("played"))
        let res = (try? Data(contentsOf: URL(filePath: result))).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(res?["status"]?.stringValue == "exited" && res?["writes"]?.stringValue == "none", "\(String(describing: res))")
        let lost = await losing?.lost ?? []
        #expect(Set(lost) == ["agent", "channel", "stage", "plug"], "\(lost)")
    }

    /// Zen ends while the game runs (its last window closed, 2026-12-20):
    /// the agent holds the launch, the broker adopts it on the next
    /// connection and the runner gets the real exit code; no orphan.
    @Test func launchIsFollowedAgainWhenItsConnectionGoes() async throws {
        guard let exe = runnerExecutable() else { Issue.record("runner not built"); return }
        let rig = try await Rig()
        defer { Task { await rig.close() } }
        let note = "seemless: the connection to the Windows agent was interrupted; reconnecting"
        let result = rig.dir.appending(path: "r-handover.json").path(percentEncoded: false)
        let run = try await runRunner(exe, ["launch", "--prefix", rig.prefix.path(percentEncoded: false), "--target", "Windows 11",
            "--path", #"C:\Tests\handover.exe"#, "--result", result, "--root", rig.root.path(percentEncoded: false)], cwd: rig.prefix)
        #expect(run.status == 5, "\(run.stderr)")
        #expect(run.stderr.contains(note), "\(run.stderr)")
        let vmLines = run.stderr.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("seemless: vm: ") }
        #expect(vmLines == ["seemless: vm: ready"], "\(vmLines)")
        let res = (try? Data(contentsOf: URL(filePath: result))).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(res?["status"]?.stringValue == "exited", "\(String(describing: res))")
        #expect(rig.mockLog.all.contains { $0.contains("(adopted)") }, "\(rig.mockLog.all)")
        #expect(await rig.broker.activeLaunches.isEmpty)
    }

    /// A step that keeps losing the connection fails with the last error.
    @Test func agentLossIsRetriedOnlyForLostConnections() async throws {
        #expect(RunnerAgentLoss.isLoss(AgentError.disconnected("Zen mode ended")))
        #expect(RunnerAgentLoss.isLoss(AgentError.peerRestarted))
        #expect(RunnerAgentLoss.isLoss(RunnerBrokerError(.vm, "x", agentLost: true)))
        #expect(!RunnerAgentLoss.isLoss(RunnerBrokerError(.vm, "x")))
        #expect(!RunnerAgentLoss.isLoss(AgentError.timeout("Launch")))
        #expect(!RunnerAgentLoss.isLoss(AgentError.remote(.invalid, "no")))
        #expect(RunnerAgentLoss.isLoss(GamePlayFailure(error: RunnerBrokerError(.vm, "m", agentLost: true), outcome: .init(writes: .none))))
    }

    @Test func vmStepsAndCancelWhileTheVMStarts() async throws {
        guard let exe = runnerExecutable() else { Issue.record("runner not built"); return }
        let rig = try await Rig(agentDelay: .seconds(2))
        defer { Task { await rig.close() } }
        let result = rig.dir.appending(path: "r-slow.json").path(percentEncoded: false)
        let argv = ["launch", "--prefix", rig.prefix.path(percentEncoded: false), "--target", "Windows 11",
                    "--path", #"C:\Windows\System32\cmd.exe"#, "--arg", "/c", "--arg", "exit 7",
                    "--result", result, "--root", rig.root.path(percentEncoded: false)]
        let ok = try await runRunner(exe, argv, cwd: rig.prefix)
        let vm = ok.stderr.split(whereSeparator: \.isNewline).map(String.init).filter { $0.hasPrefix("seemless: vm: ") }
        #expect(vm == [#"seemless: vm: starting "Windows 11""#, "seemless: vm: waiting for Windows", "seemless: vm: ready"], "\(ok.stderr)")
        #expect(ok.status == 7)
        let launchesBefore = rig.mockLog.all.filter { $0.lowercased().contains("launch") }.count

        let t0 = ContinuousClock.now
        let cancelled = try await runRunner(exe, argv, cwd: rig.prefix, signalAfterLine: ("seemless: vm: waiting for Windows", SIGTERM))
        #expect(ContinuousClock.now - t0 < .seconds(1.5), "the runner waited for the VM")
        #expect(cancelled.status == 143, "\(cancelled.stderr)")
        #expect(cancelled.finalLine == "seemless: terminated", "\(cancelled.stderr)")
        #expect(!cancelled.stderr.contains("seemless: vm: ready"))
        let r = (try? Data(contentsOf: URL(filePath: result))).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        #expect(r?["status"]?.stringValue == "terminated" && r?["pid"] == .null && r?["started"] == .null)
        // The VM comes up after the cancel: nothing is launched.
        try await Task.sleep(for: .seconds(3))
        #expect(rig.mockLog.all.filter { $0.lowercased().contains("launch") }.count == launchesBefore, "\(rig.mockLog.all)")
    }

    /// FineWine closed the runner's stdout and stderr (§2A.3 "Closed
    /// pipes"): every later write — VM progress, `started`, the program's
    /// output, the final line, a signal handler's note — is dropped, and the
    /// runner still exits with its contract status and writes the result.
    /// Before the fix it aborted on EPIPE (`NSFileHandleOperationException`).
    @Test func closedStdoutAndStderrChangeNothingButTheOutput() async throws {
        guard let exe = runnerExecutable() else { Issue.record("runner not built"); return }
        let rig = try await Rig(agentDelay: .milliseconds(500))
        defer { Task { await rig.close() } }
        let p = rig.prefix.path(percentEncoded: false), r = rig.root.path(percentEncoded: false)
        func result(_ path: String) -> JSONValue? {
            (try? Data(contentsOf: URL(filePath: path))).flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }
        }

        // Closed before anything is written: the VM steps come later.
        let r1 = rig.dir.appending(path: "r-closed-1.json").path(percentEncoded: false)
        let s1 = try await runRunnerClosingPipes(exe, ["launch", "--prefix", p, "--target", "Windows 11",
            "--path", #"C:\Windows\System32\cmd.exe"#, "--arg", "/c", "--arg", "exit 7", "--result", r1, "--root", r], cwd: rig.prefix)
        #expect(s1 == 7)
        #expect(result(r1)?["status"]?.stringValue == "exited" && result(r1)?["exitCode"]?.intValue == 7, "\(String(describing: result(r1)))")

        // Closed while the program runs, then FineWine's Stop: the signal
        // handler's "ending the program" note is the write that crashed
        // on 2026-12-15.
        let r2 = rig.dir.appending(path: "r-closed-2.json").path(percentEncoded: false)
        let s2 = try await runRunnerClosingPipes(exe, ["launch", "--prefix", p, "--target", "Windows 11",
            "--path", #"C:\Tests\forever.exe"#, "--result", r2, "--root", r], cwd: rig.prefix,
            closeAfter: "seemless: started ", thenSignal: SIGTERM)
        #expect(s2 == 143)
        #expect(result(r2)?["status"]?.stringValue == "terminated", "\(String(describing: result(r2)))")

        // A query command's JSON has nowhere to go: still status 0.
        #expect(try await runRunnerClosingPipes(exe, ["targets", "--root", r], cwd: rig.prefix) == 0)
    }

    /// `RunnerOutput` alone: a write after the reader closed drops quietly
    /// and closes the stream; earlier bytes arrived.
    @Test func runnerOutputDropsAfterTheReaderCloses() throws {
        signal(SIGPIPE, SIG_IGN)
        var fds: [Int32] = [0, 0]
        #expect(pipe(&fds) == 0)
        defer { close(fds[1]) }
        let o = RunnerMain.RunnerOutput(fd: fds[1])
        o.write(Data("hello\n".utf8))
        #expect(readSome(fds[0], timeout: 1) == "hello\n")
        close(fds[0])
        o.write(Data("seemless: vm: ready\n".utf8))
        #expect(!o.isOpen)
        o.write(Data(repeating: 0x41, count: 1 << 20))   // dropped, no block, no crash
        #expect(!o.isOpen)
        let bad = RunnerMain.RunnerOutput(fd: -1)
        bad.write(Data("x".utf8))
        #expect(!bad.isOpen)
    }

    /// A SIGKILLed runner can't say anything: the broker ends the launch.
    @Test func killedRunnerEndsTheGuestProgram() async throws {
        guard let exe = runnerExecutable() else {
            Issue.record("seemless-finewine-runner not built next to the tests")
            return
        }
        let rig = try await Rig()
        defer { Task { await rig.close() } }
        let argv = ["launch", "--prefix", rig.prefix.path(percentEncoded: false), "--target", "Windows 11",
                    "--path", #"C:\Tests\forever.exe"#, "--root", rig.root.path(percentEncoded: false)]
        let run = try await runRunner(exe, argv, cwd: rig.prefix, killAfterStart: true)
        #expect(run.status == 9 || run.status == 137 || run.status == -1 || run.status == SIGKILL, "status \(run.status)")
        for _ in 0..<200 where !rig.mockLog.all.contains(where: { $0.contains("← terminate") }) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(rig.mockLog.all.contains { $0.contains("← terminate") && $0.contains("force=false") })
        for _ in 0..<200 where await !rig.broker.activeLaunches.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await rig.broker.activeLaunches.isEmpty)
    }

    /// `channel` (§2A.9) end to end through the runner, with an echo "guest".
    @Test func channelIsIdempotentLimitedPrivateAndOneClientAtATime() async throws {
        guard let exe = runnerExecutable() else {
            Issue.record("seemless-finewine-runner not built next to the tests")
            return
        }
        let rig = try await Rig()
        defer { Task { await rig.close() } }
        let p = rig.prefix.path(percentEncoded: false), r = rig.root.path(percentEncoded: false)
        func channel(_ name: String) async throws -> Run {
            try await runRunner(exe, ["channel", "--prefix", p, "--target", "Windows 11", "--name", name, "--root", r], cwd: rig.prefix)
        }
        let first = try await channel("steam")
        #expect(first.status == 0, "\(first.stderr)")
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(first.stdout.utf8))
        let socket = try #require(v["socket"]?.stringValue)
        #expect(v["port"]?.stringValue == "app.seemless.chan.steam")
        #expect(socket.hasPrefix(GuestChannels.directory() + "/") && socket.utf8.count <= 100)
        let again = try await channel("steam")
        #expect(again.status == 0 && again.stdout == first.stdout, "\(again.stdout)")
        var st = stat()
        #expect(lstat(socket, &st) == 0 && (st.st_mode & S_IFMT) == S_IFSOCK && st.st_mode & 0o777 == 0o600)
        #expect(lstat(GuestChannels.directory(), &st) == 0 && st.st_mode & 0o777 == 0o700 && st.st_uid == getuid())

        for n in ["files", "c", "d"] { #expect(try await channel(n).status == 0) }
        let fifth = try await channel("e")
        #expect(fifth.status == 126, "\(fifth.stderr)")
        #expect(fifth.finalLine.hasPrefix("seemless: failed refused: the VM already has 4 channels"), "\(fifth.finalLine)")

        // Bytes go through; a second client waits and gets nothing until
        // the first closes.
        let c1 = try UnixSocket.connect(path: socket)
        #expect(write(c1, "ping", 4) == 4)
        #expect(readSome(c1, timeout: 2) == "ping")
        let c2 = try UnixSocket.connect(path: socket)
        defer { close(c2) }
        #expect(write(c2, "pong", 4) == 4)
        #expect(readSome(c2, timeout: 0.3) == "")
        close(c1)
        #expect(readSome(c2, timeout: 2) == "pong")
    }

    /// `stop --force` from a second runner ends a running launch (137).
    @Test func stopForceEndsOtherLaunches() async throws {
        guard let exe = runnerExecutable() else {
            Issue.record("seemless-finewine-runner not built next to the tests")
            return
        }
        let rig = try await Rig()
        defer { Task { await rig.close() } }
        let p = rig.prefix.path(percentEncoded: false), r = rig.root.path(percentEncoded: false)
        async let launched = runRunner(exe, ["launch", "--prefix", p, "--target", "Windows 11",
                                             "--path", #"C:\Tests\stubborn.exe"#, "--root", r], cwd: rig.prefix)
        for _ in 0..<500 where await rig.broker.activeLaunches.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let running = try await runRunner(exe, ["running", "--prefix", p, "--root", r], cwd: rig.prefix)
        #expect(running.stdout.contains("stubborn.exe"), "\(running.stdout)")
        let stop = try await runRunner(exe, ["stop", "--prefix", p, "--target", "Windows 11", "--force", "--root", r],
                                       cwd: rig.prefix)
        #expect(stop.status == 0)
        #expect(stop.stdout.contains(#""stopped":1"#), "\(stop.stdout)")
        let l = try await launched
        #expect(l.status == 137, "\(l.stderr)")
    }
}
