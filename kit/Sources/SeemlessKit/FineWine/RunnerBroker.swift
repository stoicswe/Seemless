import CryptoKit
import Darwin
import Foundation

/// Where the runner finds the broker: a per-user socket in a 0700 folder
/// (`/tmp/seemless-<uid>/runner.sock`; socket paths must stay under 104
/// bytes). A throwaway storage root (`--root`, tests) gets its own socket,
/// so tests never meet the real app's broker.
public enum RunnerSocket {
    public static func directory(uid: uid_t = getuid()) -> String { "/tmp/seemless-\(uid)" }

    public static func path(root: URL?, uid: uid_t = getuid()) -> String {
        guard let root else { return directory(uid: uid) + "/runner.sock" }
        let digest = SHA256.hash(data: Data(root.standardizedFileURL.path(percentEncoded: false).utf8))
        let tag = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return directory(uid: uid) + "/runner-\(tag).sock"
    }

    /// Creates the folder 0700 (or checks an existing one is ours and 0700).
    public static func prepareDirectory(uid: uid_t = getuid()) throws {
        let dir = directory(uid: uid)
        if mkdir(dir, 0o700) != 0 && errno != EEXIST {
            throw UnixSocket.Failure.system("mkdir \(dir)", errno)
        }
        var st = stat()
        guard lstat(dir, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR, st.st_uid == uid else {
            throw RunnerBrokerError(.runner, "\(dir) is not a folder owned by this user")
        }
        if st.st_mode & 0o077 != 0 { chmod(dir, 0o700) }
    }

    /// Whether the peer of a connected Unix socket is this user.
    public static func peerIsSameUser(_ fd: Int32) -> Bool {
        var uid: uid_t = 0, gid: gid_t = 0
        return getpeereid(fd, &uid, &gid) == 0 && uid == getuid()
    }
}

public struct RunnerBrokerError: Error, Equatable, CustomStringConvertible {
    public var failure: RunnerContract.Failure
    public var reason: String
    public init(_ failure: RunnerContract.Failure, _ reason: String) {
        self.failure = failure
        self.reason = reason
    }
    public var description: String { "\(failure.rawValue): \(reason)" }
}

/// What the broker needs from the app (or a test): a VM's agent, ready.
public struct RunnerAgent: Sendable {
    public var client: AgentClient
    public var processes: GuestProcesses
    public init(client: AgentClient, processes: GuestProcesses) {
        self.client = client
        self.processes = processes
    }
}

public protocol RunnerBackend: Sendable {
    /// Starts or resumes the VM as needed, enters Zen (per-app hosts), waits
    /// for the agent with `process.v1`. Progress lines go to the runner's
    /// stderr. Throws `RunnerBrokerError` (`.vm`, `.runner`).
    func agent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent
    /// `run-file` (§2A.10): makes a Mac file visible in the guest on a new
    /// read-only launch drive; its guest path. `keepDrives`: a run-file
    /// launch still runs on `vm`, so no earlier drive may be unplugged.
    func stage(file: URL, vm: String, keepDrives: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> String
    /// `tool settings`: shows Seemless's VM Settings for `vm`.
    func showSettings(vm: String) async throws
    /// `channel` (§2A.9): starts the VM as for `programs`, then adds the
    /// channel (or finds it). Throws `GuestChannels.Failure` or
    /// `RunnerBrokerError`.
    func channel(vm: String, name: String, progress: @escaping @Sendable (String) -> Void) async throws -> GuestChannels.Channel
    /// `play` (§2A.11): serves the folder as a game disk, plugs it into
    /// `vm` and has the guest mount it at `mountAt`. Throws
    /// `GameDiskSession.Failure` or `RunnerBrokerError`.
    func plugGame(folder: URL, mountAt: String, vm: String, agent: RunnerAgent, deps: Bool,
                  progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession
    /// Dismounts (if the guest still answers), unplugs, then applies or keeps
    /// the guest's writes. Never throws: every exit path ends here.
    func unplugGame(_ session: GameDiskSession, vm: String, agent: RunnerAgent?) async -> GameDiskSession.Outcome
}

// MARK: Wire

/// Runner ↔ broker messages: one JSON object per line. Requests carry `op`,
/// replies and events `ev`. Both sides check every field.
public enum RunnerWire {
    public static let maxLine = 256 * 1024

    public static func line(_ v: JSONValue) -> Data { RunnerContract.encode(v) }

    public static func send(_ v: JSONValue, fd: Int32) -> Bool {
        let d = line(v)
        return d.withUnsafeBytes { raw -> Bool in
            var off = 0
            while off < raw.count {
                let n = write(fd, raw.baseAddress! + off, raw.count - off)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { return false }
                off += n
            }
            return true
        }
    }

    public static func lines(fd: Int32) -> AsyncStream<String> { LineReader.lines(fd: fd, maxLineBytes: maxLine) }

    public static func decode(_ line: String) -> JSONValue? {
        guard line.utf8.count <= maxLine, let v = try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8)),
              v.objectValue != nil else { return nil }
        return v
    }

    /// A run request from the runner (launch, run-file, tool).
    public static func request(_ c: RunnerContract.Command) -> JSONValue? {
        switch c {
        case .launch(let l):
            var o: [String: JSONValue] = ["op": "launch", "prefix": .string(l.prefix), "target": .string(l.target),
                                          "args": .array(l.args.map { .string($0) }), "wait": .string(l.wait.rawValue)]
            switch l.program {
            case .appKey(let k): o["appKey"] = .string(k)
            case .path(let p): o["path"] = .string(p)
            }
            if let cwd = l.cwd { o["cwd"] = .string(cwd) }
            if let p = l.play {
                o["op"] = "play"
                o["folder"] = .string(p.folder); o["mountAt"] = .string(p.mountAt); o["deps"] = .string(p.deps.rawValue)
            }
            return .object(o)
        case .runFile(let p, let t, let f, let args, let w, _):
            return ["op": "run-file", "prefix": .string(p), "target": .string(t), "file": .string(f),
                    "args": .array(args.map { .string($0) }), "wait": .string(w.rawValue)]
        case .tool(let p, let t, let tool, _):
            return ["op": "tool", "prefix": .string(p), "target": .string(t), "tool": .string(tool.rawValue)]
        case .programs(let p, let t, let icons):
            return ["op": "programs", "prefix": .string(p), "target": .string(t), "icons": .string(icons)]
        case .stop(let p, let t, let force):
            return ["op": "stop", "prefix": .string(p), "target": .string(t), "force": .bool(force)]
        case .running(let p):
            return ["op": "running", "prefix": .string(p)]
        case .channel(let p, let t, let n):
            return ["op": "channel", "prefix": .string(p), "target": .string(t), "name": .string(n)]
        case .hello, .targets, .check:
            return nil
        }
    }

    /// The broker's reading of a request line back into a command (every
    /// field checked as the runner does, §2A.3/2A.4).
    public static func command(from v: JSONValue, fileManager fm: FileManager = .default) -> Result<RunnerContract.Command, RunnerBrokerError> {
        func s(_ k: String) -> String? { v[k]?.stringValue }
        func bad(_ m: String) -> Result<RunnerContract.Command, RunnerBrokerError> { .failure(RunnerBrokerError(.usage, m)) }
        guard let op = s("op") else { return bad("no op") }
        guard let prefix = s("prefix"), RunnerContract.checkPrefix(prefix, fm) == nil else { return bad("bad prefix") }
        if op == "running" { return .success(.running(prefix: prefix)) }
        guard let target = s("target"), RunnerContract.checkText(target) == nil, !target.isEmpty else { return bad("bad target") }
        let args = v["args"]?.arrayValue?.compactMap(\.stringValue) ?? []
        if (v["args"]?.arrayValue?.count ?? 0) != args.count || GuestProcessRules.checkArgs(args) != nil { return bad("bad args") }
        let wait = RunnerContract.Wait(rawValue: s("wait") ?? "tree") ?? .tree
        switch op {
        case "launch", "play":
            var play: RunnerContract.Play?
            if op == "play" {
                guard let f = s("folder"), RunnerContract.checkGameFolder(f) == nil else { return bad("bad folder") }
                guard let m = s("mountAt"), RunnerContract.checkMountAt(m) == nil, !m.hasSuffix("\\") else { return bad("bad mountAt") }
                guard let d = RunnerContract.Play.Deps(rawValue: s("deps") ?? "auto") else { return bad("bad deps") }
                guard s("appKey") == nil else { return bad("play takes a path") }
                play = .init(folder: f, mountAt: m, deps: d)
            }
            let program: RunnerContract.Launch.Program
            if let k = s("appKey"), s("path") == nil, GuestProcessRules.checkAppKey(k) == nil { program = .appKey(k) }
            else if let p = s("path"), s("appKey") == nil, GuestProcessRules.checkPath(p, requireExe: true) == nil { program = .path(p) }
            else { return bad("bad program") }
            let cwd = s("cwd")
            if let cwd, GuestProcessRules.checkPath(cwd, requireExe: false) != nil { return bad("bad cwd") }
            return .success(.launch(.init(prefix: prefix, target: target, program: program, cwd: cwd, args: args, wait: wait, result: nil, play: play)))
        case "run-file":
            guard let f = s("file"), RunnerContract.checkMacFile(f, fm) == nil else { return bad("bad file") }
            return .success(.runFile(prefix: prefix, target: target, file: f, args: args, wait: wait, result: nil))
        case "tool":
            guard let t = s("tool").flatMap(RunnerContract.Tool.init(rawValue:)) else { return bad("bad tool") }
            return .success(.tool(prefix: prefix, target: target, tool: t, result: nil))
        case "programs":
            var dir: ObjCBool = false
            guard let icons = s("icons"), icons.hasPrefix("/"), fm.fileExists(atPath: icons, isDirectory: &dir), dir.boolValue else { return bad("bad icons") }
            return .success(.programs(prefix: prefix, target: target, icons: icons))
        case "stop":
            return .success(.stop(prefix: prefix, target: target, force: v["force"]?.boolValue ?? false))
        case "channel":
            guard let n = s("name"), GuestChannels.checkName(n) == nil else { return bad("bad name") }
            return .success(.channel(prefix: prefix, target: target, name: n))
        default:
            return bad("unknown op")
        }
    }
}

/// Hands the connection's line iterator to the watcher task (it alone
/// reads from then on).
private final class IteratorBox: @unchecked Sendable {
    var it: AsyncStream<String>.AsyncIterator
    init(_ it: AsyncStream<String>.AsyncIterator) { self.it = it }
}

/// The runner's side of one run command, read from the moment it is
/// received: a `terminate` or the runner going away before the program
/// started (FineWine's Cancel while the VM boots, §2A.12) means it is never
/// started; after it started, the launch is ended (§2A.6).
private final class ClientWatch: @unchecked Sendable {
    private let lock = NSLock()
    private var gone = false, force = false
    private var target: (GuestProcesses, UInt64)?
    private(set) var task: Task<Void, Never>?

    init(_ rest: AsyncStream<String>.AsyncIterator, grace: Duration) {
        let box = IteratorBox(rest)
        task = Task.detached { [weak self] in
            var asked = false
            while let line = await box.it.next() {
                guard let v = RunnerWire.decode(line), let op = v["op"]?.stringValue else { continue }
                if op == "terminate" {
                    asked = true
                    await self?.end(force: v["force"]?.boolValue ?? false, grace: grace)
                } else if op == "detach" {
                    return
                }
            }
            if !Task.isCancelled && !asked { await self?.end(force: false, grace: grace) }
        }
    }

    private func end(force f: Bool, grace: Duration) async {
        let t = lock.withLock { () -> (GuestProcesses, UInt64)? in
            if target == nil { gone = true; force = f }
            return target
        }
        if let (processes, id) = t { try? await processes.terminate(id, force: f, grace: grace) }
    }

    /// The runner cancelled before the program started.
    var cancelled: Bool { lock.withLock { gone } }

    /// The program started: a cancel that came meanwhile ends it now.
    func started(_ processes: GuestProcesses, _ id: UInt64, grace: Duration) async {
        let (g, f) = lock.withLock { () -> (Bool, Bool) in target = (processes, id); return (gone, force) }
        if g { try? await processes.terminate(id, force: f, grace: grace) }
    }
}

// MARK: Broker

/// The app side of the runner (contract §2A; design §2.6): a socket server
/// for `seemless-finewine-runner` processes. Each run request is one
/// connection that lives as long as the launch; the broker keeps a table of
/// launches by prefix for `stop` and `running`. A runner that disappears
/// without its launch having ended (SIGKILL) has its launch ended
/// gracefully, forced after 10 s (owner, Q4).
public actor RunnerBroker {
    public struct LaunchInfo: Sendable, Equatable {
        public var id: UInt64
        public var prefix: String
        public var vm: String
        public var name: String
        public var pid: UInt32?
        /// A `run-file` launch: its program runs from a launch drive, which
        /// must stay plugged in until it ends (§2A.10).
        public var runFile = false
    }

    private let backend: RunnerBackend
    private let socketPath: String
    private var listener: Int32 = -1
    private var acceptThread: Thread?
    private var launches: [String: (info: LaunchInfo, processes: GuestProcesses)] = [:]   // key "<vm>/<id>"
    private var serial = 0
    private var stopped = false
    private var changed: (@Sendable ([LaunchInfo]) -> Void)?
    /// Every line the broker logs (app: the console; tests: assertions).
    private let log: @Sendable (String) -> Void
    /// Grace before a graceful end is forced (contract: 10 s).
    public static let grace: Duration = .seconds(10)
    /// This broker's grace (tests shorten it).
    public nonisolated let grace: Duration

    public init(backend: RunnerBackend, socketPath: String, grace: Duration = RunnerBroker.grace,
                log: @escaping @Sendable (String) -> Void = { _ in }) {
        self.grace = grace
        self.backend = backend
        self.socketPath = socketPath
        self.log = log
    }

    public var activeLaunches: [LaunchInfo] { launches.values.map(\.info).sorted { $0.id < $1.id } }

    /// Starts listening (the folder is created 0700, the socket 0600).
    public func start() throws {
        try RunnerSocket.prepareDirectory()
        let old = umask(0o177)
        defer { umask(old) }
        listener = try UnixSocket.listen(path: socketPath, backlog: 16)
        chmod(socketPath, 0o600)
        let fd = listener
        let thread = Thread { [weak self] in
            while true {
                let c = Darwin.accept(fd, nil, nil)
                if c < 0 {
                    if errno == EINTR { continue }
                    return
                }
                Task { await self?.accepted(c) }
            }
        }
        thread.name = "seemless.RunnerBroker.accept"
        thread.start()
        acceptThread = thread
        log("runner broker listening on \(socketPath)")
    }

    public func stop() {
        stopped = true
        if listener >= 0 {
            shutdown(listener, SHUT_RDWR)
            close(listener)
            unlink(socketPath)
            listener = -1
        }
    }

    private func accepted(_ fd: Int32) {
        guard !stopped, RunnerSocket.peerIsSameUser(fd) else {
            log("runner broker: refused a connection from another user")
            close(fd)
            return
        }
        Task.detached { [self] in await self.serve(fd) }
    }

    private nonisolated func serve(_ fd: Int32) async {
        defer { close(fd) }
        let lines = RunnerWire.lines(fd: fd)
        var it = lines.makeAsyncIterator()
        guard let first = await it.next(), let v = RunnerWire.decode(first) else { return }
        let reply: @Sendable (JSONValue) -> Void = { _ = RunnerWire.send($0, fd: fd) }
        let progress: @Sendable (String) -> Void = { reply(["ev": "progress", "text": .string(String($0.prefix(1000)))]) }
        switch RunnerWire.command(from: v) {
        case .failure(let e):
            reply(Self.failed(e))
        case .success(let command):
            switch command {
            case .launch, .runFile, .tool:
                await run(command, reply: reply, progress: progress, rest: it)
            case .programs(_, let target, let icons):
                do { reply(["ev": "result", "value": try await programs(vm: target, icons: icons, progress: progress)]) }
                catch { reply(Self.failed(Self.brokerError(error))) }
            case .stop(let prefix, let target, let force):
                let n = await stopLaunches(prefix: prefix, vm: target, force: force)
                reply(["ev": "result", "value": RunnerContract.stoppedJSON(n)])
            case .running(let prefix):
                let r = await activeLaunches.filter { $0.prefix == prefix }
                    .map { RunnerContract.Running(launch: String($0.id), name: $0.name, pid: $0.pid) }
                reply(["ev": "result", "value": RunnerContract.runningJSON(r)])
            case .channel(let prefix, let target, let name):
                do {
                    let c = try await backend.channel(vm: target, name: name, progress: progress)
                    log("runner: channel \(name) of \(target) for \(prefix): \(c.socket)")
                    reply(["ev": "result", "value": RunnerContract.channelJSON(c)])
                } catch { reply(Self.failed(Self.brokerError(error))) }
            case .hello, .targets, .check:
                reply(Self.failed(RunnerBrokerError(.usage, "not a broker request")))
            }
        }
    }

    static func failed(_ e: RunnerBrokerError) -> JSONValue {
        ["ev": "failed", "failure": .string(e.failure.rawValue), "reason": .string(String(e.reason.prefix(500)))]
    }

    /// Maps what went wrong to the contract's failure kinds.
    static func brokerError(_ error: Error) -> RunnerBrokerError {
        switch error {
        case let e as RunnerBrokerError: return e
        case AgentError.remote(let code, let message):
            switch code {
            case .busy: return RunnerBrokerError(.runner, "the guest is busy: \(message)")
            default: return RunnerBrokerError(.refused, message)
            }
        case let e as AgentError: return RunnerBrokerError(.vm, e.description)
        case let e as GuestProcesses.InvalidLaunch: return RunnerBrokerError(.usage, e.reason)
        case let e as GameDiskSession.Failure:
            switch e {
            case .inUse, .refused: return RunnerBrokerError(.refused, e.description)
            case .vm: return RunnerBrokerError(.vm, e.description)
            }
        case let e as ExFATVolume.BuildError: return RunnerBrokerError(.refused, "Seemless can't show the game folder in Windows: \(e)")
        case let e as GuestChannels.Failure:
            switch e {
            case .badName: return RunnerBrokerError(.usage, e.description)
            case .limit, .quarantined: return RunnerBrokerError(.refused, e.description)
            case .unsafe: return RunnerBrokerError(.runner, e.description)
            }
        default: return RunnerBrokerError(.runner, "\(error)")
        }
    }

    private nonisolated func run(_ command: RunnerContract.Command, reply: @escaping @Sendable (JSONValue) -> Void,
                                 progress: @escaping @Sendable (String) -> Void, rest: AsyncStream<String>.AsyncIterator) async {
        let watch = ClientWatch(rest, grace: grace)
        defer { watch.task?.cancel() }
        let cancelled = "the runner was cancelled before the program started"
        // Resolve what to start.
        let vm: String, prefix: String, launch: GuestProcesses.Launch, name: String
        var playing: RunnerContract.Play?
        switch command {
        case .launch(let l):
            vm = l.target; prefix = l.prefix
            playing = l.play
            switch l.program {
            case .appKey(let k):
                launch = .init(target: .appKey(k), args: l.args, workingDirectory: l.cwd ?? "", waitTree: l.wait == .tree)
                name = k
            case .path(let p):
                launch = .init(target: .path(p), args: l.args, workingDirectory: l.cwd ?? "", waitTree: l.wait == .tree)
                name = String(p.split(separator: "\\").last ?? Substring(p))
            }
        case .runFile(let p, let t, let file, let args, let wait, _):
            vm = t; prefix = p
            do {
                let keep = await activeLaunches.contains { $0.vm == t && $0.runFile }
                let path = try await backend.stage(file: URL(fileURLWithPath: file), vm: t, keepDrives: keep, progress: progress)
                launch = .init(target: .path(path), args: args, waitTree: wait == .tree)
                name = (file as NSString).lastPathComponent
            } catch {
                reply(Self.failed(Self.brokerError(error)))
                return
            }
        case .tool(let p, let t, let tool, _):
            vm = t; prefix = p
            guard let g = tool.guest else {
                do {
                    try await backend.showSettings(vm: t)
                    reply(["ev": "exited", "code": nil])
                } catch { reply(Self.failed(Self.brokerError(error))) }
                return
            }
            launch = .init(target: .path(g.path), args: g.args, waitTree: false, captureOutput: false)
            name = tool.rawValue
        default:
            return
        }
        let agent: RunnerAgent
        do {
            agent = try await backend.agent(for: vm, progress: progress)
        } catch {
            reply(Self.failed(Self.brokerError(error)))
            return
        }
        if watch.cancelled { log("runner: \(vm): \(cancelled)"); return }
        // play: the game folder goes in first; it comes out on every path
        // below (owner: unmounted however the game ends).
        var game: GameDiskSession?
        if let p = playing {
            do {
                game = try await backend.plugGame(folder: URL(fileURLWithPath: p.folder), mountAt: p.mountAt, vm: vm, agent: agent, deps: p.deps == .auto, progress: progress)
            } catch let f as GamePlayFailure {
                var o = Self.failed(Self.brokerError(f.error))
                if case .object(var d) = o {
                    d["writes"] = .string(f.outcome.writes.rawValue)
                    d["writesReason"] = f.outcome.reason.map { .string($0) } ?? .null
                    o = .object(d)
                }
                reply(o)
                return
            } catch {
                reply(Self.failed(Self.brokerError(error)))
                return
            }
            await playStarted()
            if watch.cancelled {
                log("runner: \(vm): \(cancelled)")
                _ = await backend.unplugGame(game!, vm: vm, agent: agent)
                await playEnded()
                return
            }
        }
        let endGame: @Sendable (Bool) async -> [String: JSONValue] = { [backend, game] processAlive in
            guard let game else { return [:] }
            let o = await backend.unplugGame(game, vm: vm, agent: processAlive ? agent : nil)
            await self.playEnded()
            self.log("runner: game disk for \(game.folder.path(percentEncoded: false)): writes \(o.writes.rawValue)\(o.summary.map { " (\($0))" } ?? "")\(o.reason.map { ": \($0)" } ?? "")")
            return ["writes": .string(o.writes.rawValue), "writesReason": o.reason.map { .string($0) } ?? .null]
        }
        // An app key must be in the agent's latest list.
        if case .appKey = launch.target {
            do { _ = try await GuestPrograms.list(agent.client) } catch {
                reply(Self.failed(Self.brokerError(error)))
                return
            }
        }
        let started: GuestProcesses.Started, events: AsyncStream<GuestProcesses.Event>
        do {
            (started, events) = try await agent.processes.launch(launch)
        } catch {
            var f = Self.failed(Self.brokerError(error))
            if case .object(var o) = f { o.merge(await endGame(true)) { a, _ in a }; f = .object(o) }
            reply(f)
            return
        }
        let key = "\(vm)/\(started.launchID)"
        var info = LaunchInfo(id: started.launchID, prefix: prefix, vm: vm, name: name, pid: started.pid)
        if case .runFile = command { info.runFile = true }
        await register(key, info, agent.processes)
        reply(["ev": "started", "launch": .string(String(started.launchID)), "pid": .number(Double(started.pid)),
               "exe": .string(started.exe), "capturing": .bool(started.capturing)])
        log("runner: \(vm) launch \(started.launchID) pid \(started.pid) \(started.exe) for \(prefix)")
        // The runner may ask to terminate; its going away without asking
        // means it was killed: end the launch gracefully (ClientWatch).
        await watch.started(agent.processes, started.launchID, grace: grace)
        var ended = false
        for await e in events {
            switch e {
            case .output(let stderr, let data):
                reply(["ev": "output", "stderr": .bool(stderr), "data": .string(data.base64EncodedString())])
            case .exited(let code, let terminated, let forced, let dropped):
                if dropped > 0 { progress("\(dropped) bytes of output dropped (over the 4 MiB cap)") }
                var o: [String: JSONValue] = ["ev": "exited", "code": .number(Double(code)), "terminated": .bool(terminated), "forced": .bool(forced)]
                if game != nil {
                    // --wait process: children the game left get a moment.
                    if launch.waitTree == false { try? await Task.sleep(for: Self.playGrace) }
                    progress("unmounting the game folder")
                    o.merge(await endGame(true)) { a, _ in a }
                }
                reply(.object(o))
                ended = true
            case .lost(let why):
                var f = Self.failed(RunnerBrokerError(.vm, why))
                if game != nil, case .object(var o) = f { o.merge(await endGame(false)) { a, _ in a }; f = .object(o) }
                reply(f)
                ended = true
            }
        }
        if !ended {
            var f = Self.failed(RunnerBrokerError(.vm, "the launch was no longer followed"))
            if game != nil, case .object(var o) = f { o.merge(await endGame(false)) { a, _ in a }; f = .object(o) }
            reply(f)
        }
        await unregister(key)
    }

    /// After a `play` with `--wait process` ends, before unmounting (§2A.11).
    public static let playGrace: Duration = .seconds(5)
    private var plays = 0
    private var playWaiters: [CheckedContinuation<Void, Never>] = []
    private func playStarted() { plays += 1 }
    private func playEnded() {
        plays -= 1
        if plays == 0 { playWaiters.forEach { $0.resume() }; playWaiters = [] }
    }
    /// Waits (bounded) until every `play`'s game disk is unmounted and its
    /// writes handled (Seemless quits after `stopAll`).
    public func waitForPlays(timeout: Duration = .seconds(60)) async {
        if plays == 0 { return }
        let t = Task { try? await Task.sleep(for: timeout); self.releasePlayWaiters() }
        await withCheckedContinuation { playWaiters.append($0) }
        t.cancel()
    }
    private func releasePlayWaiters() { playWaiters.forEach { $0.resume() }; playWaiters = [] }

    private func register(_ key: String, _ info: LaunchInfo, _ p: GuestProcesses) {
        launches[key] = (info, p)
        changed?(activeLaunches)
    }
    private func unregister(_ key: String) {
        guard launches.removeValue(forKey: key) != nil else { return }
        changed?(activeLaunches)
    }

    /// Called whenever a launch starts or ends (the app keeps Zen open and
    /// counts launches for the quit confirmation).
    public func onChange(_ body: (@Sendable ([LaunchInfo]) -> Void)?) { changed = body }

    /// Ends every launch of `prefix` on `vm`.
    public func stopLaunches(prefix: String, vm: String, force: Bool) async -> Int {
        let mine = launches.values.filter { $0.info.prefix == prefix && $0.info.vm == vm }
        for l in mine {
            try? await l.processes.terminate(l.info.id, force: force, grace: self.grace)
        }
        log("runner: stop \(mine.count) launch(es) of \(prefix)\(force ? " (force)" : "")")
        return mine.count
    }

    /// Ends every launch (Seemless quits): graceful, as for SIGTERM.
    public func stopAll() async -> Int {
        let all = launches.values
        for l in all { try? await l.processes.terminate(l.info.id, force: false, grace: self.grace) }
        return all.count
    }

    private nonisolated func programs(vm: String, icons: String, progress: @escaping @Sendable (String) -> Void) async throws -> JSONValue {
        let agent = try await backend.agent(for: vm, progress: progress)
        let (all, _) = try await GuestPrograms.list(agent.client)
        let apps = all.filter { ProgramFilter.apps.includes($0, recent: ProgramUsage()) }
        var out: [RunnerContract.Program] = []
        for p in apps {
            var icon: String?
            if p.iconID != 0, let png = try? await GuestPrograms.iconPNG(agent.client, iconID: p.iconID) {
                let name = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined() + ".png"
                let url = URL(fileURLWithPath: icons).appending(path: name)
                if FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) || (try? png.write(to: url, options: .atomic)) != nil {
                    icon = name
                }
            }
            let path = GuestProcessRules.checkPath(p.exe, requireExe: false) == nil ? p.exe : ""
            out.append(.init(key: p.key, name: p.name, path: path, store: p.isStoreApp, icon: icon))
        }
        return RunnerContract.programsJSON(out)
    }
}
