import ArgumentParser
import Foundation
import SeemlessKit
import Synchronization

// The VM page's Log/Terminal view from the command line (docs/05
// "Log/Terminal page"; docs/06 events.v1 and shell.v1).

struct AgentEventsCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "events",
        abstract: "Print Windows' event log (events.v1): the events since boot, then live ones with --follow.",
        discussion: """
            The agent service reads System and Application (and Setup or its own log lines, `Seemless`, with \
            --channel) and sends what is at --severity or more severe. Each line is checked and cleaned as the \
            app's Log view does. While this runs it holds the VM's agent channel.
            """)
    @OptionGroup var target: AgentTarget
    @Option(help: "Most verbose level shown: critical, error, warning, information, verbose.") var severity = "information"
    @Option(help: "System, Application, Setup or Seemless (repeatable; default System and Application).") var channel: [String] = []
    @Flag(inversion: .prefixedNo, help: "Start with the events since Windows started.") var sinceBoot = true
    @Option(help: "At most this many events since boot (1-5000).") var backlog: UInt32 = 1000
    @Option(help: "Seconds to keep following after the backlog (0: stop after it).") var follow: Double = 0

    func run() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard let level = LogSeverity(name: severity) else { throw ValidationError("unknown severity '\(severity)'") }
        let client = try await target.connect()
        defer { Task { await client.close() } }
        guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.events) else {
            throw ValidationError("the agent does not offer events.v1 (guest tools older than 0.0.30)")
        }
        let (stream, sink) = AsyncStream.makeStream(of: Seemless_V1_GuestEvents.self)
        let pump = Task {
            for await e in client.events { if case .guestEvents(let g) = e.body { sink.yield(g) } }
            sink.finish()
        }
        defer { pump.cancel() }
        let t0 = ContinuousClock.now
        try await GuestEventLog.watch({ try await client.request($0, timeout: $1) },
                                      GuestEventLog.watchRequest(minimum: level, channels: channel, sinceBoot: sinceBoot, backlog: backlog))
        var count = 0
        let deadline = Mutex<ContinuousClock.Instant?>(sinceBoot ? nil : .now + .milliseconds(Int(max(follow, 0) * 1000)))
        let timer = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                let d = deadline.withLock { $0 }
                if let d, ContinuousClock.now >= d { sink.finish(); return }
                if d == nil, ContinuousClock.now - t0 > .seconds(60) { sink.finish(); return }   // no backlog_done
            }
        }
        defer { timer.cancel() }
        for await g in stream {
            let b = GuestEventLog.validate(g)
            for e in b.entries where e.severity <= level {
                print(e.line())
                count += 1
            }
            if b.dropped > 0 { print("! \(b.dropped) events dropped by the agent (over 200 a second)") }
            if b.refused > 0 { print("! \(b.refused) events refused") }
            if b.backlogDone {
                let took = (ContinuousClock.now - t0).formatted(.units(allowed: [.seconds, .milliseconds]))
                print("-- \(count) events since boot in \(took)\(follow > 0 ? "; following for \(Int(follow)) s" : "")")
                if follow <= 0 { break }
                deadline.withLock { $0 = .now + .milliseconds(Int(follow * 1000)) }
            }
        }
        try? await GuestEventLog.watch({ try await client.request($0, timeout: $1) }, GuestEventLog.watchRequest(watch: false))
    }
}

struct AgentShellCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "shell",
        abstract: "Run PowerShell in the guest (shell.v1): unelevated, in the signed-in user's session.",
        discussion: """
            With --command, runs each command in turn, prints its output (stderr to stderr) and exits when \
            PowerShell has ended. Without it, reads commands from standard input, one per line, until end of \
            input. Output is shown as plain text, as in the app's terminal. While this runs it holds the VM's \
            agent channel.
            """)
    @OptionGroup var target: AgentTarget
    @Option(name: .customLong("command"), help: "A command to run (repeatable).") var commands: [String] = []
    @Option(help: "Seconds to wait for each command to finish.") var commandTimeout: Double = 60

    func run() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        let client = try await target.connect()
        defer { Task { await client.close() } }
        guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.shell) else {
            throw ValidationError("the agent does not offer shell.v1 (nobody signed in, or guest tools older than 0.0.30)")
        }
        let feed = GuestProcessFeed(client: client)
        let pump = Task {
            for await e in client.events { if let b = e.body { feed.feed(b) } }
            feed.end("the connection closed")
        }
        defer { pump.cancel() }
        let shell = GuestShell(processes: feed.processes)
        let t0 = ContinuousClock.now
        let events = try await shell.start()
        var it = events.makeAsyncIterator()
        var ended: String?
        // Prints events until a prompt (returns it) or the end.
        func drain() async -> String? {
            while let e = await it.next() {
                switch e {
                case .output(let t, let stderr):
                    if stderr { FileHandle.standardError.write(Data(t.utf8)) } else { print(t, terminator: "") }
                case .prompt(let loc): return loc
                case .dropped(let n): FileHandle.standardError.write(Data("[\(n) bytes of output dropped]\n".utf8))
                case .ended(let why): ended = why; return nil
                }
            }
            return nil
        }
        guard let first = await drain() else { throw ValidationError(ended ?? "PowerShell ended") }
        let took = (ContinuousClock.now - t0).formatted(.units(allowed: [.seconds, .milliseconds]))
        FileHandle.standardError.write(Data("PowerShell ready at \(first) in \(took)\n".utf8))
        var location = first
        func runOne(_ c: String) async throws -> Bool {
            FileHandle.standardError.write(Data("\(GuestShell.prompt(location)) \(c)\n".utf8))
            let s = ContinuousClock.now
            try await shell.run(c)
            guard let loc = await drain() else { return false }
            location = loc
            let took = (ContinuousClock.now - s).formatted(.units(allowed: [.seconds, .milliseconds]))
            FileHandle.standardError.write(Data("[done in \(took)]\n".utf8))
            return true
        }
        if commands.isEmpty {
            while let line = readLine(strippingNewline: true) {
                if !(try await runOne(line)) { break }
            }
        } else {
            for c in commands {
                if !(try await runOne(c)) { break }
            }
        }
        if ended == nil {
            try? await shell.closeInput()
            _ = await drain()
        }
        FileHandle.standardError.write(Data("\(ended ?? "PowerShell ended")\n".utf8))
    }
}

struct VMBootLogCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "boot-log",
        abstract: "Print the boot status lines of a VM as it starts (the Log view's Boot lines).",
        discussion: """
            Waits for the VM to run (start it with `vm run` in another shell), then follows QEMU's state, \
            whether Windows' kernel has started (QEMU's register dump, read-only), and the agent's Hello \
            until someone is signed in. Holds the VM's agent channel once the agent answers.
            """)
    @OptionGroup var vm: VMSelection
    @Option(help: "Seconds to wait before giving up.") var timeout: Double = 300

    func run() async throws {
        setvbuf(stdout, nil, _IOLBF, 0)
        var monitor = BootMonitor()
        var client: AgentClient?
        defer { if let client { Task { await client.close() } } }
        let deadline = ContinuousClock.now + .milliseconds(Int(timeout * 1000))
        var announcedWait = false
        func emit(_ lines: [LogEntry]) { for l in lines { print(l.line()) } }
        while ContinuousClock.now < deadline {
            var facts = BootMonitor.Facts(state: .stopped)
            if let remote = VMRemote.attach(vm.files) {
                if let qmp = try? await remote.connect() {
                    if let status = try? await qmp.queryStatus() {
                        switch status.state {
                        case "running": facts.state = .running
                        case "paused", "suspended": facts.state = .paused
                        default: facts.state = .starting
                        }
                    } else {
                        facts.state = .starting
                    }
                    if monitor.wantsKernelProbe || monitor.phase < .firmware,
                       let dump = try? await qmp.execute("human-monitor-command", arguments: ["command-line": "info registers -a"]),
                       let text = dump.stringValue {
                        facts.kernelStarted = BootProbe.kernelStarted(registers: text)
                    }
                    await qmp.close()
                } else {
                    facts.state = .starting
                }
                if client == nil, monitor.phase >= .firmware {
                    var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.system,
                                                                     AgentHandshake.Capability.windows, AgentHandshake.Capability.events])
                    options.helloTimeout = .seconds(2)
                    client = try? await AgentClient.connect(socket: remote.record.run.agentSocket, options: options, connectTimeout: .seconds(1))
                }
                if let c = client {
                    if await c.isConnected, let n = await c.negotiated {
                        facts.agent = n.capabilities.contains(AgentHandshake.Capability.windows) ? .session(build: n.peerBuild) : .service(build: n.peerBuild)
                    } else {
                        await c.close()
                        client = nil
                    }
                }
            } else if !announcedWait {
                announcedWait = true
                print("waiting for '\(vm.name)' to start")
            }
            emit(monitor.update(facts))
            if monitor.phase == .signedIn { return }
            try await Task.sleep(for: .seconds(1))
        }
        throw ExitCode(124)
    }
}
