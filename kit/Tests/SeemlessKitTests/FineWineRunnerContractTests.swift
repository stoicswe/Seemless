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
    let server: Task<Void, Error>
    let mockLog = LogBox()

    init(grace: Duration = .seconds(1)) async throws {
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
        broker = RunnerBroker(backend: backend, socketPath: RunnerMain.socketPath(storageRoot: root), grace: grace)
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
                       signalAfterStart: Int32? = nil, killAfterStart: Bool = false) async throws -> Run {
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
    while p.isRunning { try await Task.sleep(for: .milliseconds(10)) }
    for _ in 0..<500 where done.all.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    return Run(status: p.terminationStatus, stdout: outBox.all.joined(), stderr: errText.all.joined())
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
            }
            argv += ["--root", rig.root.path(percentEncoded: false)]
            let sig: Int32? = c["signal"]?.stringValue == "TERM" ? SIGTERM : nil
            let run = try await runRunner(exe, argv, cwd: rig.prefix, signalAfterStart: sig)
            #expect(run.status == Int32(c["status"]?.intValue ?? -1), "\(name): status \(run.status)\n\(run.stderr)")
            if let f = c["final"]?.stringValue { #expect(run.finalLine == f, "\(name): \(run.stderr.debugDescription)") }
            if let f = c["finalPrefix"]?.stringValue { #expect(run.finalLine.hasPrefix(f), "\(name): \(run.finalLine)") }
            if let s = c["stdout"]?.stringValue { #expect(run.stdout.contains(s), "\(name): stdout \(run.stdout)") }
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
