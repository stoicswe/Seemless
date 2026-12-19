import Foundation
import Testing
@testable import SeemlessKit

// The VM page's Log/Terminal view (docs/05 "Log/Terminal page"; docs/06
// events.v1 and shell.v1).

/// `body` gets the client, its process feed and the guest event batches
/// (one reader of `client.events`: the pump here).
private func withMock(_ script: MockAgentScript,
                      _ body: (AgentClient, GuestProcessFeed, AsyncStream<Seemless_V1_GuestEvents>) async throws -> Void) async throws {
    let dir = URL(filePath: "/tmp/slt-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let socket = dir.appending(path: "agent.sock")
    let mock = MockAgent(script: script)
    let server = Task { try await mock.serve(socket: socket) }
    var opts = AgentClient.Options(capabilities: ["core.v1", "process.v1", "shell.v1", "events.v1"])
    opts.helloTimeout = .seconds(5)
    let client: AgentClient
    do {
        client = try await AgentClient.connect(socket: socket, options: opts, connectTimeout: .seconds(5))
    } catch {
        server.cancel()
        throw error
    }
    let feed = GuestProcessFeed(client: client)
    let (guestEvents, sink) = AsyncStream.makeStream(of: Seemless_V1_GuestEvents.self)
    let pump = Task {
        for await e in client.events {
            guard let b = e.body else { continue }
            if case .guestEvents(let g) = b { sink.yield(g) } else { feed.feed(b) }
        }
        sink.finish()
    }
    defer { pump.cancel() }
    do {
        try await body(client, feed, guestEvents)
    } catch {
        await client.close()
        _ = try? await server.value
        throw error
    }
    await client.close()
    try await server.value
}

private func shellScript() throws -> MockAgentScript {
    try JSONDecoder().decode(MockAgentScript.self, from: Data(#"""
    {"capabilities": ["core.v1", "process.v1", "shell.v1", "events.v1"],
     "processes": {"C:\\Windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe": {"shell": true}},
     "events": [
       {"channel": "System", "provider": "Microsoft-Windows-Kernel-General", "eventId": 12, "level": "EVENT_LEVEL_INFORMATION", "message": "The operating system started."},
       {"channel": "System", "provider": "Service Control Manager", "eventId": 7000, "level": "EVENT_LEVEL_ERROR", "message": "A service failed to start."},
       {"channel": "Application", "provider": "x", "eventId": 1, "level": "EVENT_LEVEL_VERBOSE", "message": "chatty"}
     ]}
    """#.utf8))
}

@Suite(.timeLimit(.minutes(1))) struct ConsoleTests {
    // MARK: Log

    @Test func logKeepsTheNewestAndFilters() {
        var log = VMActivityLog(capacity: 3)
        log.append(LogEntry(severity: .error, source: .windows, channel: "System", provider: "Disk", eventID: 7, text: "bad block"))
        log.append(LogEntry(severity: .information, source: .boot, text: "Starting the VM"))
        log.append(LogEntry(severity: .warning, source: .seemless, text: "Café warning"))
        log.append(LogEntry(severity: .verbose, source: .windows, channel: "Application", text: "noise"))
        #expect(log.entries.count == 3)
        #expect(log.trimmed == 1)
        #expect(log.entries.map(\.id) == [2, 3, 4])
        #expect(log.filtered(minimum: .warning).map(\.text) == ["Café warning"])
        #expect(log.filtered(minimum: .verbose, query: "cafe WARN").count == 1)
        #expect(log.filtered(minimum: .verbose, query: "application").map(\.text) == ["noise"])
        #expect(log.filtered(minimum: .verbose, sources: [.boot]).map(\.text) == ["Starting the VM"])
        let text = VMActivityLog.text(log.filtered(minimum: .information))
        #expect(text.contains("Information  Boot: Starting the VM"))
        #expect(LogSeverity(name: "warn") == .warning && LogSeverity(name: "5") == .verbose && LogSeverity(name: "loud") == nil)
    }

    @Test func guestEventsAreCheckedAndCleaned() {
        var g = Seemless_V1_GuestEvents()
        func ev(_ channel: String, _ level: Seemless_V1_EventLevel, _ msg: String, time: Int64 = 1_700_000_000_000) -> Seemless_V1_GuestEvent {
            .with { $0.channel = channel; $0.level = level; $0.message = msg; $0.provider = "P\u{202E}x\u{0}"; $0.eventID = 9; $0.timeUnixMs = time }
        }
        g.events = [ev("system", .critical, "disk\u{1B}[31m gone\r\n\u{200B}line two"), ev("Security", .error, "nope"),
                    ev("Application", .UNRECOGNIZED(42), "odd level", time: 9_999_999_999_999), ev("Seemless", .warning, "agent line"),
                    ev("Setup", .information, String(repeating: "x", count: 5000))]
        g.dropped = 7
        g.backlogDone = true
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let b = GuestEventLog.validate(g, now: now)
        #expect(b.refused == 1)
        #expect(b.dropped == 7 && b.backlogDone)
        #expect(b.entries.count == 4)
        #expect(b.entries[0].channel == "System" && b.entries[0].severity == .critical)
        #expect(b.entries[0].text == "disk [31m gone\nline two")
        #expect(b.entries[0].provider == "Px")
        #expect(b.entries[1].severity == .information && b.entries[1].date == now)
        #expect(b.entries[2].source == .seemless && b.entries[2].eventID == nil)
        #expect(b.entries[3].text.utf8.count <= GuestEventLog.maxMessage && b.entries[3].text.hasSuffix("…"))
        var many = Seemless_V1_GuestEvents()
        many.events = Array(repeating: ev("System", .error, "x"), count: 70)
        #expect(GuestEventLog.validate(many).entries.count == 64)
        #expect(GuestEventLog.validate(many).refused == 6)
    }

    @Test func repeatedBacklogsAreDropped() {
        func ev(_ channel: String, _ record: UInt64) -> Seemless_V1_GuestEvent {
            .with { $0.channel = channel; $0.recordID = record; $0.level = .information; $0.message = "m"; $0.timeUnixMs = 1 }
        }
        var g = Seemless_V1_GuestEvents()
        g.events = [ev("System", 10), ev("System", 11), ev("Application", 5), ev("Seemless", 1)]
        var repeats = GuestEventRepeats()
        #expect(repeats.fresh(GuestEventLog.validate(g).entries).count == 4)
        g.events = [ev("System", 11), ev("System", 12), ev("Application", 5), ev("Seemless", 1)]
        let again = repeats.fresh(GuestEventLog.validate(g).entries)
        #expect(again.map(\.recordID) == [12, nil])   // agent lines carry no record number
        repeats.reset()
        #expect(repeats.fresh(GuestEventLog.validate(g).entries).count == 4)
    }

    @Test func bootMonitorNamesTheSteps() {
        var m = BootMonitor()
        let t0 = Date(timeIntervalSince1970: 1000)
        var lines: [String] = []
        func step(_ f: BootMonitor.Facts, _ dt: TimeInterval) {
            lines += m.update(f, now: t0.addingTimeInterval(dt)).map { "\($0.source.rawValue) \($0.severity.title): \($0.text)" }
        }
        step(.init(state: .stopped), 0)
        step(.init(state: .starting), 0)
        step(.init(state: .running), 1)
        #expect(m.wantsKernelProbe)
        step(.init(state: .running, kernelStarted: false), 3)
        step(.init(state: .running, kernelStarted: false), 70)
        step(.init(state: .running, kernelStarted: true), 72)
        #expect(!m.wantsKernelProbe)
        step(.init(state: .running, kernelStarted: true, agent: .service(build: "0.0.30 (abc+dirty)")), 80)
        step(.init(state: .running, kernelStarted: true, agent: .session(build: "0.0.30 (abc+dirty)"), tools: "Updating Seemless Tools 0.0.29 → 0.0.30…"), 90)
        step(.init(state: .running, kernelStarted: true, agent: .session(build: "0.0.30 (abc+dirty)"), zen: true), 91)
        step(.init(state: .stopped), 100)
        #expect(lines == [
            "boot Information: Starting the VM",
            "boot Information: QEMU is running: firmware and Windows Boot Manager (only the first processor runs)",
            "boot Warning: Windows hasn't started after 60 s: the VM may be waiting in the firmware or boot manager (Show Display to see)",
            "boot Information: Windows' kernel started (all processors running) after 72 s",
            "boot Information: Windows services are up: the Seemless agent service answered (agent 0.0.30) after 80 s",
            "boot Information: Waiting for someone to sign in",
            "boot Information: Signed in: the session agent answered after 90 s. Ready",
            "seemless Information: Updating Seemless Tools 0.0.29 → 0.0.30…",
            "seemless Information: Zen mode started",
            "seemless Information: Stopped",
            "seemless Information: Zen mode ended",
        ])
    }

    @Test func bootMonitorOnARunningVMStartsFromTheAgent() {
        var m = BootMonitor()
        let lines = m.update(.init(state: .running, agent: .session(build: "0.0.30")), now: Date()).map(\.text)
        #expect(lines == ["Windows' kernel started", "Windows services are up (agent 0.0.30)", "Signed in: the session agent answered. Ready"])
        #expect(BootMonitor.version("seemless-agent-svc 0.0.30 (3d32a56ce642+dirty)") == "agent 0.0.30")
        let crash = m.update(.init(state: .crashed("QEMU exited with status 1")), now: Date())
        #expect(crash.first?.severity == .error)
    }

    // MARK: Terminal text

    @Test func filterRemovesEscapesAndControls() {
        var f = TerminalFilter()
        #expect(f.feed(Data("a\u{1B}[1;31mred\u{1B}[0m b\u{7}\u{8}c\u{1B}]0;title\u{7}d\u{1B}]8;;http://x\u{1B}\\e\u{1B}(Bf".utf8)) == "ared bcdef")
        // A sequence split across chunks.
        #expect(f.feed(Data("x\u{1B}[3".utf8)) == "x")
        #expect(f.feed(Data("2mok".utf8)) == "ok")
        // C1 controls, bidi overrides and zero-width characters.
        #expect(f.feed(Data("1\u{9B}2J2\u{202E}3\u{200D}4\u{85}5".utf8)) == "12345")
        // A UTF-8 character split across chunks.
        let e = Array("é€😀".utf8)
        #expect(f.feed(Data(e[0..<1])) == "")
        #expect(f.feed(Data(e[1..<4])) == "é")
        #expect(f.feed(Data(e[4..<6])) == "€")
        #expect(f.feed(Data(e[6...])) == "😀")
        // Invalid bytes become U+FFFD; tabs, CR and LF stay.
        #expect(f.feed(Data([0x61, 0xFF, 0x62, 0x09, 0x0D, 0x0A])) == "a\u{FFFD}b\t\r\n")
        // A runaway OSC ends after its cap.
        var g = TerminalFilter()
        _ = g.feed(Data(("\u{1B}]" + String(repeating: "x", count: TerminalFilter.maxSequence + 1)).utf8))
        #expect(g.feed(Data("visible".utf8)) == "visible")
    }

    @Test func screenLinesKindsAndCarriageReturn() {
        var s = TerminalScreen()
        s.write("progress 10%\rprogress 99%\ndone\n", kind: .output)
        s.line("Get-Date", kind: .command(prompt: "PS C:\\>"))
        s.write("par", kind: .output)
        s.write("oops\n", kind: .error)
        s.write("tial\n", kind: .output)
        #expect(s.lines.map(\.text) == ["progress 99%", "done", "Get-Date", "par", "oops", "tial"])
        #expect(s.lines[4].kind == .error)
        #expect(s.text.contains("PS C:\\> Get-Date"))
        var big = TerminalScreen()
        big.write(String(repeating: "x", count: TerminalScreen.maxLineLength + 10) + "\n", kind: .output)
        #expect(big.lines[0].text.count == TerminalScreen.maxLineLength + 1)
        for i in 0..<(TerminalScreen.maxLines + 5) { big.write("\(i)\n", kind: .output) }
        #expect(big.lines.count == TerminalScreen.maxLines)
    }

    // MARK: Shell

    @Test func shellLinesCarryAnyText() {
        let cmd = "Write-Output 'é ✓'\nGet-ChildItem | % { $_.Name }"
        let line = ShellScript.line(for: cmd, nonce: "00ff")
        #expect(line.hasSuffix("\n") && line.filter { $0 == "\n" }.count == 1)
        #expect(ShellScript.command(in: line) == cmd)
        #expect(ShellScript.nonce(in: line) == "00ff")
        #expect(ShellScript.nonce(in: ShellScript.setup(nonce: "abc1")) == "abc1")
        #expect(ShellScript.nonce().count == 16)
    }

    @Test func splitterFindsPromptsAcrossChunks() {
        var s = ShellOutputSplitter(nonce: "beef")
        #expect(s.feed(Data("hello\nwor".utf8)) == [.text(Data("hello\nwor".utf8))])
        #expect(s.feed(Data("ld\n\u{1}SLP:be".utf8)) == [.text(Data("ld\n".utf8))])
        #expect(s.feed(Data("ef:C:\\Users\\me\r\nnext".utf8)) == [.prompt("C:\\Users\\me"), .text(Data("next".utf8))])
        // Another nonce is just text (control characters are filtered later).
        #expect(s.feed(Data("\n\u{1}SLP:dead:C:\\\n".utf8)) == [.text(Data("\n\u{1}SLP:dead:C:\\\n".utf8))])
    }

    @Test func shellRoundTripsThroughTheMockAgent() async throws {
        try await withMock(try shellScript()) { _, feed, _ in
            let shell = GuestShell(processes: feed.processes)
            let events = try await shell.start()
            var it = events.makeAsyncIterator()
            func next(until stop: (GuestShell.Event) -> Bool) async -> [GuestShell.Event] {
                var got: [GuestShell.Event] = []
                while let e = await it.next() {
                    got.append(e)
                    if stop(e) { break }
                }
                return got
            }
            let isPrompt: (GuestShell.Event) -> Bool = { if case .prompt = $0 { return true }; return false }
            #expect(await next(until: isPrompt) == [.prompt("C:\\Users\\mock")])
            try await shell.run("Get-Date")
            let out = await next(until: isPrompt)
            #expect(out.contains(.output("\nFriday, December 19, 2026 10:00:00 AM\n\n", stderr: false)))
            try await shell.run("Write-Error broke")
            #expect(await next(until: isPrompt).contains(.output("Write-Error: broke\n", stderr: true)))
            try await shell.run("exit 3")
            let end = await next(until: { if case .ended = $0 { return true }; return false })
            #expect(end.last == .ended("PowerShell exited with code 3"))
            #expect(await !shell.isRunning)
        }
    }

    @Test func eventsComeAsABacklog() async throws {
        try await withMock(try shellScript()) { client, _, stream in
            try await GuestEventLog.watch({ try await client.request($0, timeout: $1) },
                                          GuestEventLog.watchRequest(minimum: .warning))
            var it = stream.makeAsyncIterator()
            let g = try #require(await it.next())
            let b = GuestEventLog.validate(g)
            #expect(b.backlogDone)
            #expect(b.entries.map(\.text) == ["A service failed to start."])
        }
    }

    @Test func interactiveOnlyInputIsRefusedForPlainLaunches() async throws {
        var script = try shellScript()
        script.processes[#"c:\x.exe"#] = MockAgentScript.MockProcess(exitCode: 0)
        try await withMock(script) { _, feed, _ in
            let (started, _) = try await feed.processes.launch(.init(target: .path(#"C:\x.exe"#)))
            await #expect(throws: AgentError.self) { try await feed.processes.input(started.launchID, Data("x".utf8)) }
        }
    }
}
