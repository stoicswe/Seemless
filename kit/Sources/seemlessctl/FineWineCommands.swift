import ArgumentParser
import Foundation
import SeemlessKit

// MARK: - agent launch (process.v1)

/// `seemlessctl agent launch`: start a guest program and follow it to its
/// exit (process.v1, WP6.9). Holds the VM's agent channel while it runs.
struct AgentLaunchCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "launch",
        abstract: "Start a guest program and wait for its exit (process.v1, agent 0.0.17).",
        discussion: """
            Starts the program unelevated (Explorer's token) in a job object, prints `started`, passes its \
            console output through, and exits with its exit code & 0xFF (the full code is printed). \
            --kill-after ends it (graceful: windows asked to close, the job ended after --grace; with --force \
            at once). Exit 125: agent/VM problem, 126: the guest refused to start it, 127: bad arguments.
            """)

    @OptionGroup var target: AgentTarget
    @Option(help: ArgumentHelp("Guest path of an .exe (X:\\…).", valueName: "path")) var path: String?
    @Option(name: .customLong("app-key"), help: "A program key from `agent programs`.") var appKey: String?
    @Option(help: "An argument for the program (repeatable, in order).") var arg: [String] = []
    @Option(help: ArgumentHelp("Guest working folder.", valueName: "path")) var cwd: String?
    @Option(help: "tree: until the program and every process it started end; process: the first process only.") var wait = "tree"
    @Flag(name: .customLong("no-capture"), help: "Do not pass console output through.") var noCapture = false
    @Option(name: .customLong("kill-after"), help: "End the program after this many seconds.") var killAfter: Double?
    @Flag(help: "With --kill-after: end it at once instead of asking its windows to close first.") var force = false
    @Option(help: "Seconds between asking windows to close and ending the job.") var grace: Double = 10

    func run() async throws {
        let launch: GuestProcesses.Target
        switch (path, appKey) {
        case (let p?, nil):
            if let why = GuestProcessRules.checkPath(p, requireExe: false) { throw failure(127, "--path: \(why)") }
            launch = .path(p)
        case (nil, let k?):
            if let why = GuestProcessRules.checkAppKey(k) { throw failure(127, "--app-key: \(why)") }
            launch = .appKey(k)
        default:
            throw failure(127, "give --path or --app-key")
        }
        if let why = GuestProcessRules.checkArgs(arg) { throw failure(127, "--arg: \(why)") }
        if let cwd, let why = GuestProcessRules.checkPath(cwd, requireExe: false) { throw failure(127, "--cwd: \(why)") }
        guard wait == "tree" || wait == "process" else { throw failure(127, "--wait must be tree or process") }

        var options = AgentClient.Options(capabilities: DirectRunnerBackend.capabilities)
        options.helloTimeout = .milliseconds(Int(target.timeout * 1000))
        let client: AgentClient
        do {
            if let s = target.socket {
                client = try await AgentClient.connect(socket: URL(filePath: s), options: options, connectTimeout: .seconds(2))
            } else {
                guard let remote = VMRemote.attach(target.vm.files) else { throw failure(125, "VM '\(target.vm.name)' is not running") }
                client = try await AgentClient.connect(socket: remote.record.run.agentSocket, options: options, connectTimeout: .seconds(2))
            }
        } catch let e as ExitCode { throw e } catch { throw failure(125, "\(error)") }
        defer { Task { await client.close() } }
        guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.process) else {
            throw failure(125, "the agent does not offer process.v1 (guest tools older than 0.0.17?)")
        }
        let processes = GuestProcesses(client: client)
        let feed = Task {
            for await e in client.events { if let b = e.body { await processes.handle(b) } }
            await processes.lost("agent connection closed")
        }
        defer { feed.cancel() }
        if case .appKey = launch { _ = try? await GuestPrograms.list(client) }
        let t0 = ContinuousClock.now
        let started: GuestProcesses.Started, events: AsyncStream<GuestProcesses.Event>
        do {
            (started, events) = try await processes.launch(.init(target: launch, args: arg, workingDirectory: cwd ?? "",
                                                                  waitTree: wait == "tree", captureOutput: !noCapture))
        } catch AgentError.remote(let code, let message) {
            throw failure(code == .busy ? 125 : 126, "refused (\(code)): \(message)")
        } catch {
            throw failure(125, "\(error)")
        }
        setvbuf(stdout, nil, _IOLBF, 0)
        FileHandle.standardError.write(Data("started launch \(started.launchID) pid \(started.pid) \(started.exe)\(started.capturing ? " (output captured)" : "")\n".utf8))
        var killer: Task<Void, Never>?
        if let killAfter {
            let id = started.launchID, force = force, grace = Duration.milliseconds(Int(grace * 1000))
            killer = Task {
                try? await Task.sleep(for: .milliseconds(Int(killAfter * 1000)))
                guard !Task.isCancelled else { return }
                FileHandle.standardError.write(Data("ending launch \(id)\(force ? " (force)" : "")\n".utf8))
                do { try await processes.terminate(id, force: force, grace: grace) }
                catch { FileHandle.standardError.write(Data("terminate failed: \(error)\n".utf8)) }
            }
        }
        defer { killer?.cancel() }
        for await e in events {
            switch e {
            case .output(let stderr, let data):
                (stderr ? FileHandle.standardError : FileHandle.standardOutput).write(data)
            case .gap: break
            case .exited(let code, let terminated, let forced, let dropped):
                let took = (ContinuousClock.now - t0).formatted(.units(allowed: [.seconds, .milliseconds]))
                let how = terminated ? (forced ? " (terminated, forced)" : " (terminated)") : ""
                FileHandle.standardError.write(Data("exit \(code) (\(RunnerContract.hex(code)))\(how) after \(took)\(dropped > 0 ? "; \(dropped) bytes of output dropped" : "")\n".utf8))
                throw ExitCode(Int32(code & 0xFF))
            case .lost(let why):
                throw failure(125, "lost: \(why)")
            }
        }
        throw failure(125, "the launch was no longer followed")
    }

    private func failure(_ status: Int32, _ message: String) -> ExitCode {
        FileHandle.standardError.write(Data("seemlessctl agent launch: \(message)\n".utf8))
        return ExitCode(status)
    }
}

// MARK: - finewine

struct FineWineCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "finewine",
        abstract: "Register Seemless as a FineWine runner (WP6.9; never touches Steam).",
        subcommands: [InstallRunner.self, UninstallRunner.self, Status.self, Broker.self])

    struct Location: ParsableArguments {
        @Option(name: .customLong("finewine-root"), help: ArgumentHelp("FineWine's data folder (default ~/Library/Application Support/FineWine).", valueName: "dir"))
        var finewineRoot: String?

        var registration: FineWineRegistration {
            FineWineRegistration(root: finewineRoot.map { URL(filePath: ($0 as NSString).expandingTildeInPath, directoryHint: .isDirectory) }
                                 ?? FineWineRegistration.defaultRoot)
        }
    }

    /// The Seemless.app to register: `--app`, else the bundle this
    /// seemlessctl is in, else build/app/Seemless.app in the repository.
    static func app(_ explicit: String?) throws -> URL {
        if let explicit { return URL(filePath: (explicit as NSString).expandingTildeInPath, directoryHint: .isDirectory).standardizedFileURL }
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        var dir = exe.deletingLastPathComponent()
        for _ in 0..<4 {
            if dir.pathExtension == "app" { return dir }
            dir = dir.deletingLastPathComponent()
        }
        // In the repository: walk up to the folder holding kit/Package.swift.
        var up = exe.deletingLastPathComponent()
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: up.appending(path: "kit/Package.swift").path(percentEncoded: false)) {
                let app = up.appending(path: "build/app/Seemless.app", directoryHint: .isDirectory)
                if FileManager.default.fileExists(atPath: app.path(percentEncoded: false)) { return app }
                break
            }
            up = up.deletingLastPathComponent()
        }
        throw ValidationError("pass --app <Seemless.app> (no app bundle found next to seemlessctl or in build/app)")
    }

    struct InstallRunner: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "install-runner",
            abstract: "Write FineWine's Runtimes/seemless/runtime.json pointing at a Seemless.app (contract §2A.1).")
        @OptionGroup var location: Location
        @Option(help: ArgumentHelp("The Seemless.app FineWine should use.", valueName: "Seemless.app")) var app: String?

        func run() async throws {
            let r = location.registration
            let bundle = try FineWineCommand.app(app)
            do {
                let changed = try r.install(app: bundle)
                print("\(changed ? "registered" : "already registered"): \(r.runtimeFile.path(percentEncoded: false)) → \(bundle.path(percentEncoded: false))")
            } catch { throw ValidationError(error.description) }
        }
    }

    struct UninstallRunner: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "uninstall-runner",
            abstract: "Remove FineWine's Runtimes/seemless (refused while a prefix uses it, unless --force).")
        @OptionGroup var location: Location
        @Flag(help: "Remove it even though prefixes use it (they fall back to FineWine's Wine runtime).") var force = false

        func run() async throws {
            let r = location.registration
            do {
                let users = r.prefixesUsingRunner()
                let removed = try r.uninstall(force: force)
                if force && !users.isEmpty {
                    print("warning: \(users.count) prefix(es) still name the Seemless runner: \(users.map(\.name).joined(separator: ", "))")
                }
                print(removed ? "unregistered: removed \(r.runtimeFile.path(percentEncoded: false))" : "not registered")
            } catch { throw ValidationError(error.description) }
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Whether Seemless is registered with FineWine, and which prefixes use it.")
        @OptionGroup var location: Location
        @Option(help: ArgumentHelp("Compare against this Seemless.app.", valueName: "Seemless.app")) var app: String?

        func run() async throws {
            let r = location.registration
            let s = r.status(app: try? FineWineCommand.app(app))
            print("\(s.line)  (\(s.file))")
            for p in s.prefixes { print("  prefix \(p.name)  target \(p.target ?? "(none)")  \(p.path)") }
        }
    }

    struct Broker: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Serve the runner broker without the app (tests): VMs must already run; nothing else may hold their agent.",
            discussion: """
                Listens where seemless-finewine-runner looks for the root (`/tmp/seemless-<uid>/runner*.sock`) and \
                passes run requests to the VM's agent, or to --agent-socket for every target (a mock agent). \
                Does not start VMs, enter Zen, or support run-file and tool settings. `channel` hot-adds the \
                port through the VM's control monitor; with --agent-socket each channel is an echo socket instead \
                (no QEMU).
                """)
        @Option(help: ArgumentHelp("Storage root (the one the runner gets with --root).", valueName: "dir")) var root: String?
        @Option(name: .customLong("agent-socket"), help: ArgumentHelp("Use this agent socket for every target.", valueName: "path")) var agentSocket: String?
        @Option(help: ArgumentHelp("Guest tools for updating older agents before a launch (default: the app bundle's, or build/guest-tools).", valueName: "dir"))
        var tools: String?

        func run() async throws {
            let rootURL = root.map { URL(filePath: $0, directoryHint: .isDirectory).standardizedFileURL } ?? StorageLayout.default.root
            let layout = StorageLayout(root: rootURL)
            // Agents older than the guest tools are updated before a launch
            // (docs/06 "Automatic tools updates").
            var updater: DirectRunnerBackend.ToolsUpdater?
            if agentSocket == nil, let tools = tools.map({ GuestTools(root: URL(filePath: $0, directoryHint: .isDirectory)) }) ?? GuestTools.locate(),
               let stack = HostStack.locate(explicit: nil) {
                let manager = VMManager(layout: layout, stack: stack)
                await manager.setToolsSource(VMManager.ToolsSource(tools: tools, drivers: { nil }))
                updater = { vm, progress in _ = try await manager.ensureToolsCurrent(vm, log: progress) }
            }
            let backend = DirectRunnerBackend(layout: layout, socket: agentSocket.map { URL(filePath: $0) }, updateTools: updater)
            let path = RunnerMain.socketPath(storageRoot: rootURL)
            setvbuf(stdout, nil, _IOLBF, 0)
            let broker = RunnerBroker(backend: backend, socketPath: path) { print($0) }
            try await broker.start()
            print("broker ready: \(path)")
            while !Task.isCancelled { try await Task.sleep(for: .seconds(3600)) }
        }
    }
}
