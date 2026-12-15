import Foundation
import Testing
@testable import SeemlessKit

// WP6.9 units: process.v1 on the host (the guest is untrusted), the runner's
// argv rules, FineWine's runtime file, the app's `--runner-broker` flag.
// The end-to-end contract is FineWineRunnerContractTests.

struct GuestProcessRulesTests {
    @Test func pathsMustBeLocalAbsoluteAndPlain() {
        #expect(GuestProcessRules.checkPath(#"C:\Windows\System32\cmd.exe"#, requireExe: true) == nil)
        #expect(GuestProcessRules.checkPath(#"D:\Games\X Y\x.exe"#, requireExe: true) == nil)
        #expect(GuestProcessRules.checkPath(#"C:\Setup\a.msi"#, requireExe: false) == nil)
        for bad in [#"cmd.exe"#, #"\\server\share\x.exe"#, #"\\?\C:\x.exe"#, #"C:/x.exe"#, #"C:\a\..\x.exe"#,
                    #"C:\a\.\x.exe"#, #"C:\CON\x.exe"#, #"C:\com1.exe"#, #"C:\x.exe "#, #"C:\x.exe."#, #"C:\a\\x.exe"#,
                    "C:\\x\u{1}.exe", #"C:\x?.exe"#, #"C:\x:y.exe"#, "C:\\" + String(repeating: "a", count: 1100) + ".exe"] {
            #expect(GuestProcessRules.checkPath(bad, requireExe: true) != nil, "\(bad)")
        }
        #expect(GuestProcessRules.checkPath(#"C:\a.msi"#, requireExe: true) != nil)
    }

    @Test func argsAndAppKeysAreBounded() {
        #expect(GuestProcessRules.checkArgs(["/c", "exit 7"]) == nil)
        #expect(GuestProcessRules.checkArgs(Array(repeating: "x", count: 65)) != nil)
        #expect(GuestProcessRules.checkArgs([String(repeating: "x", count: 4097)]) != nil)
        #expect(GuestProcessRules.checkArgs(["a\0b"]) != nil)
        #expect(GuestProcessRules.checkAppKey("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App") == nil)
        #expect(GuestProcessRules.checkAppKey("") != nil)
        #expect(GuestProcessRules.checkAppKey("a\"b") != nil)
        #expect(GuestProcessRules.checkAppKey(String(repeating: "k", count: 1025)) != nil)
    }
}

/// A fake agent for `GuestProcesses`: answers LaunchProcess, records the rest.
private actor FakeAgent {
    var requests: [Seemless_V1_Envelope.OneOf_Body] = []
    var reply: (Seemless_V1_Envelope.OneOf_Body) -> Seemless_V1_Envelope.OneOf_Body = { body in
        guard case .launchProcess(let l) = body else { return .error(.with { $0.code = .invalid }) }
        return .processStarted(.with { $0.launchID = l.launchID; $0.pid = 4242; $0.exe = "c:\\x.exe"; $0.capturing = true })
    }
    func handle(_ b: Seemless_V1_Envelope.OneOf_Body) -> Seemless_V1_Envelope {
        requests.append(b)
        return Seemless_V1_Envelope(seq: 1, replyTo: 1, body: reply(b))
    }
    func set(_ r: @escaping @Sendable (Seemless_V1_Envelope.OneOf_Body) -> Seemless_V1_Envelope.OneOf_Body) { reply = r }
}

struct GuestProcessesTests {
    private func make() -> (GuestProcesses, FakeAgent) {
        let agent = FakeAgent()
        return (GuestProcesses(request: { body, _ in await agent.handle(body) }), agent)
    }

    @Test func launchReportsOutputAndExit() async throws {
        let (p, agent) = make()
        let (started, events) = try await p.launch(.init(target: .path(#"C:\x.exe"#), args: ["a"]))
        #expect(started.pid == 4242)
        guard case .launchProcess(let sent)? = await agent.requests.first else { Issue.record("no request"); return }
        #expect(sent.path == #"C:\x.exe"# && sent.args == ["a"] && sent.launchID == started.launchID)
        #expect(await p.handle(.processOutput(.with { $0.launchID = started.launchID; $0.data = Data("hi".utf8) })))
        #expect(await p.handle(.processExited(.with { $0.launchID = started.launchID; $0.exitCode = 7 })))
        var got: [GuestProcesses.Event] = []
        for await e in events { got.append(e) }
        #expect(got == [.output(stderr: false, Data("hi".utf8)),
                        .exited(code: 7, terminated: false, forced: false, outputDropped: 0)])
        #expect(await p.running.isEmpty)
    }

    @Test func untrustedEventsAreIgnored() async throws {
        let (p, _) = make()
        let (started, events) = try await p.launch(.init(target: .path(#"C:\x.exe"#)))
        // Unknown launch ids are dropped; an oversized chunk is cut to 4 KiB.
        _ = await p.handle(.processOutput(.with { $0.launchID = started.launchID + 99; $0.data = Data("x".utf8) }))
        _ = await p.handle(.processOutput(.with { $0.launchID = started.launchID; $0.data = Data(count: 5000) }))
        _ = await p.handle(.processExited(.with { $0.launchID = started.launchID; $0.exitCode = 1 }))
        var got: [GuestProcesses.Event] = []
        for await e in events { got.append(e) }
        #expect(got.count == 2)
        if case .output(false, let d)? = got.first { #expect(d.count == GuestProcesses.maxChunk) } else { Issue.record("\(got)") }
        if case .exited(1, false, false, _)? = got.last {} else { Issue.record("\(got)") }
    }

    @Test func badTargetsNeverReachTheAgent() async {
        let (p, agent) = make()
        await #expect(throws: (any Error).self) { try await p.launch(.init(target: .path("relative.exe"))) }
        await #expect(throws: (any Error).self) { try await p.launch(.init(target: .appKey(""))) }
        #expect(await agent.requests.isEmpty)
    }

    @Test func losingTheAgentEndsEveryLaunch() async throws {
        let (p, _) = make()
        let (_, events) = try await p.launch(.init(target: .path(#"C:\x.exe"#)))
        await p.lost("the Windows agent restarted")
        var got: [GuestProcesses.Event] = []
        for await e in events { got.append(e) }
        #expect(got == [.lost("the Windows agent restarted")])
    }

    @Test func terminateSendsGrace() async throws {
        let (p, agent) = make()
        await agent.set { body in
            if case .launchProcess(let l) = body {
                return .processStarted(.with { $0.launchID = l.launchID; $0.pid = 1 })
            }
            return .ack(.init())
        }
        let (started, _) = try await p.launch(.init(target: .path(#"C:\x.exe"#)))
        try await p.terminate(started.launchID, force: false, grace: .seconds(3))
        guard case .terminateProcess(let t)? = await agent.requests.last else { Issue.record("no terminate"); return }
        #expect(t.launchID == started.launchID && !t.force && t.graceMs == 3000)
    }
}

struct RunnerContractTests {
    private func prefix() throws -> URL {
        let d = URL(filePath: NSTemporaryDirectory()).appending(path: "fw-prefix-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: d.appending(path: "finewine.json"))
        return d
    }

    @Test func parsesLaunch() throws {
        let p = try prefix()
        defer { try? FileManager.default.removeItem(at: p) }
        let inv = try RunnerContract.parse(["launch", "--prefix", p.path, "--target", "Windows 11", "--path", #"C:\x.exe"#,
                                            "--arg", "--force", "--arg", "", "--wait", "process"])
        guard case .launch(let l) = inv.command else { Issue.record("\(inv)"); return }
        #expect(l.program == .path(#"C:\x.exe"#) && l.args == ["--force", ""] && l.wait == .process && l.target == "Windows 11")
    }

    @Test func usageErrors() throws {
        let p = try prefix().path
        for argv in [[], ["nope"], ["launch", "--prefix=\(p)"], ["launch", "--prefix", p, "--target", "T"],
                     ["launch", "--prefix", p, "--target", "T", "--path", #"C:\x.exe"#, "--app-key", "k"],
                     ["launch", "--prefix", p, "--target", "T", "--path", #"C:\x.exe"#, "--wait", "forever"],
                     ["launch", "--prefix", "relative", "--target", "T", "--path", #"C:\x.exe"#],
                     ["launch", "--prefix", p, "--prefix", p, "--target", "T", "--path", #"C:\x.exe"#],
                     ["hello", "--force"], ["stop", "--prefix", p, "--target", "T", "--force", "--force"],
                     ["launch", "--prefix", p, "--target", "T\u{7}", "--path", #"C:\x.exe"#],
                     ["run-file", "--prefix", p, "--target", "T", "--file", "/etc/hosts"]] {
            #expect(throws: RunnerContract.UsageError.self, "\(argv)") { try RunnerContract.parse(argv) }
        }
    }

    @Test func statusesAndFinalLines() {
        typealias O = RunnerContract.Outcome
        #expect(O.exited(code: 7).status == 7)
        #expect(O.exited(code: 0x1_00).status == 0)
        #expect(O.exited(code: 0xC000_0005).status == 5)
        #expect(O.exited(code: nil).status == 0)
        #expect(O.terminated(forced: false, code: nil).status == 143)
        #expect(O.terminated(forced: true, code: nil).status == 137)
        #expect(O.failed(.vm, "x").status == 125 && O.failed(.runner, "x").status == 125)
        #expect(O.failed(.refused, "x").status == 126 && O.failed(.usage, "x").status == 127)
        #expect(O.exited(code: 0xC000_0005).finalLine == "seemless: exit 3221225477 (0xC0000005)")
        #expect(O.exited(code: nil).finalLine == "seemless: exit unknown")
        #expect(O.terminated(forced: true, code: nil).finalLine == "seemless: terminated")
        #expect(O.failed(.vm, "two\nlines").finalLine.hasPrefix("seemless: failed vm: two"))
        #expect(!O.failed(.vm, "two\nlines").finalLine.contains("\n"))
    }

    @Test func resultFileIsAtomicAndPrivate() throws {
        let p = try prefix()
        defer { try? FileManager.default.removeItem(at: p) }
        let file = p.appending(path: "r.json").path
        let json = RunnerContract.resultJSON(.exited(code: 7), pid: 9, started: Date(timeIntervalSince1970: 0), ended: Date())
        try RunnerContract.writeAtomically(RunnerContract.encode(json), to: file)
        let back = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: URL(filePath: file)))
        #expect(back["status"] == "exited" && back["exitCode"]?.intValue == 7 && back["exitCodeHex"] == "0x00000007")
        #expect(back["started"] == "1970-01-01T00:00:00Z" && back["pid"]?.intValue == 9 && back["failure"] == .null)
        let mode = try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int
        #expect(mode == 0o600)
    }

    @Test func socketPathsStayShortAndPerRoot() {
        let a = RunnerSocket.path(root: nil), b = RunnerSocket.path(root: URL(filePath: "/tmp/some/root"))
        #expect(a.hasSuffix("/runner.sock") && b != a && b.utf8.count < 104)
        #expect(RunnerSocket.path(root: URL(filePath: "/tmp/some/root")) == b)
    }
}

struct FineWineRegistrationTests {
    private func fakeApp(in dir: URL) throws -> URL {
        let app = dir.appending(path: "Seemless.app", directoryHint: .isDirectory)
        let helpers = app.appending(path: "Contents/Helpers", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)
        let runner = helpers.appending(path: "seemless-finewine-runner")
        try Data("#!/bin/sh\n".utf8).write(to: runner)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: runner.path)
        return app
    }

    @Test func installStatusUninstall() throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fw-reg-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let root = dir.appending(path: "FineWine", directoryHint: .isDirectory)
        let reg = FineWineRegistration(root: root)
        let app = try fakeApp(in: dir)
        #expect(reg.status(app: app).state == .noFineWine)
        #expect(throws: FineWineRegistration.Failure.self) { try reg.install(app: app) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        #expect(reg.status(app: app).state == .notRegistered)
        #expect(try reg.install(app: app))
        #expect(try !reg.install(app: app))       // unchanged
        #expect(reg.status(app: app).state == .registered)
        #expect(reg.registeredApp()?.standardizedFileURL == app.standardizedFileURL)
        let v = try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: reg.runtimeFile))
        #expect(v["formatVersion"]?.intValue == 3 && v["kind"] == "runner" && v["id"] == "seemless")
        #expect(v["runner"] == "Contents/Helpers/seemless-finewine-runner" && v["runnerProtocol"]?.intValue == 1)
        let mode = try FileManager.default.attributesOfItem(atPath: reg.runtimeFile.path)[.posixPermissions] as? Int
        #expect(mode == 0o644)
        // Another copy of the app: stale until installed for it.
        let other = try fakeApp(in: dir.appending(path: "Other", directoryHint: .isDirectory))
        if case .stale = reg.status(app: other).state {} else { Issue.record("expected stale") }
        // A prefix using the runtime blocks uninstall without --force.
        let pre = reg.prefixesFolder.appending(path: "Game", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: pre, withIntermediateDirectories: true)
        try Data(#"{"name":"Game","runtimeID":"seemless","runnerTarget":"Windows 11"}"#.utf8).write(to: pre.appending(path: "finewine.json"))
        #expect(reg.prefixesUsingRunner().map(\.target) == ["Windows 11"])
        #expect(throws: FineWineRegistration.Failure.inUse(["Game"])) { try reg.uninstall() }
        #expect(try reg.uninstall(force: true))
        #expect(!FileManager.default.fileExists(atPath: reg.runtimeFolder.path))
        #expect(reg.status(app: app).state == .notRegistered)
    }

    @Test func refusesFoldersItDidNotWrite() throws {
        let dir = URL(filePath: NSTemporaryDirectory()).appending(path: "fw-reg-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let reg = FineWineRegistration(root: dir.appending(path: "FineWine", directoryHint: .isDirectory))
        try FileManager.default.createDirectory(at: reg.runtimeFolder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: reg.runtimeFolder.appending(path: "wine64"))
        let app = try fakeApp(in: dir)
        #expect(throws: FineWineRegistration.Failure.foreign(reg.runtimeFolder.path(percentEncoded: false))) { try reg.install(app: app) }
        try FileManager.default.removeItem(at: reg.runtimeFolder.appending(path: "wine64"))
        try Data(#"{"id":"seemless","kind":"wine"}"#.utf8).write(to: reg.runtimeFile)
        #expect(throws: FineWineRegistration.Failure.self) { try reg.uninstall() }
    }

    @Test func appLaunchFlag() {
        #expect(AppLaunchArguments.parse(["--runner-broker"]).runnerBroker)
        #expect(!AppLaunchArguments.parse([]).runnerBroker)
        #expect(!AppLaunchArguments.parse(["--runner-broker=1"]).problems.isEmpty)
    }
}
