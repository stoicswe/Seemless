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
    /// The step failed because the agent connection went away under it
    /// (`RunnerAgentLoss`), not because the guest refused: repeatable steps
    /// are tried again on a fresh connection.
    public var agentLost = false
    public init(_ failure: RunnerContract.Failure, _ reason: String, agentLost: Bool = false) {
        self.failure = failure
        self.reason = reason
        self.agentLost = agentLost
    }
    public var description: String { "\(failure.rawValue): \(reason)" }
}

/// The agent connection a runner request holds can go away before its
/// program starts: it is Zen's, and Zen ends when the user shows the
/// desktop window, when its last window closes, or when the agent restarts
/// (owner's Rainbow Six Siege Play, 2026-12-19: `run-file` failed with
/// "agent connection closed: Zen mode ended", then `play` with "Windows did
/// not mount the game disk …: agent connection closed: closed by the
/// host"). Steps that start nothing in Windows (staging a launch drive,
/// preparing a channel, mounting a game disk) are repeated on a fresh
/// connection; starting the program is not (it may have started).
public enum RunnerAgentLoss {
    /// How many times a repeatable step runs in all.
    public static let attempts = 3
    /// The runner's note when it reconnects (`seemless: ` is added).
    public static let note = "the connection to the Windows agent was interrupted; reconnecting"

    /// True when `error` means the connection was lost, not refused.
    public static func isLoss(_ error: Error) -> Bool {
        switch error {
        case AgentError.disconnected, AgentError.peerRestarted: return true
        case let e as RunnerBrokerError: return e.agentLost
        case let e as GamePlayFailure: return isLoss(e.error)
        default: return false
        }
    }

    /// Runs `body` with `agent`; when it fails with a lost connection, gets
    /// a fresh agent from `reacquire` and runs it again (at most `attempts`
    /// times in all). Returns the result and the agent it succeeded with.
    public static func retrying<T: Sendable>(_ agent: RunnerAgent, attempts: Int = RunnerAgentLoss.attempts,
                                             lost: @Sendable (Error) -> Void = { _ in },
                                             reacquire: () async throws -> RunnerAgent,
                                             _ body: (RunnerAgent) async throws -> T) async throws -> (T, RunnerAgent) {
        var agent = agent
        var attempt = 1
        while true {
            do {
                return (try await body(agent), agent)
            } catch where isLoss(error) && attempt < attempts {
                lost(error)
                attempt += 1
                agent = try await reacquire()
            }
        }
    }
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
    /// A running launch's connection went (Zen ended, say): the agent that
    /// holds the VM's channel now, to adopt the launch on. The app prefers
    /// whatever already holds it (the desktop window's watcher) to entering
    /// Zen again. Default: `agent(for:progress:)`.
    func followAgent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent
}

extension RunnerBackend {
    public func followAgent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        try await agent(for: vm, progress: progress)
    }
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
        // Remembered after the start too: a launch followed again on
        // another connection (Zen ended) is ended there as well.
        let t = lock.withLock { () -> (GuestProcesses, UInt64)? in
            gone = true; force = f
            return target
        }
        if let (processes, id) = t { try? await processes.terminate(id, force: f, grace: grace) }
    }

    /// The runner cancelled (or went away).
    var cancelled: Bool { lock.withLock { gone } }

    /// The program started (or is followed on another connection): a
    /// cancel that came meanwhile ends it now.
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
            // Every request that uses a VM keeps its Zen from giving way
            // until it ends (and a moment after: `RunnerZenHold.linger`).
            let using = Self.vm(of: command)
            if let using { await beginUse(using) }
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
                    // Adding a channel is idempotent: a lost connection
                    // while Windows prepares it is simply tried again.
                    let c = try await repeatingOnAgentLoss(vm: target, progress: progress) {
                        try await self.backend.channel(vm: target, name: name, progress: progress)
                    }
                    log("runner: channel \(name) of \(target) for \(prefix): \(c.socket)")
                    reply(["ev": "result", "value": RunnerContract.channelJSON(c)])
                } catch { reply(Self.failed(Self.brokerError(error))) }
            case .hello, .targets, .check:
                reply(Self.failed(RunnerBrokerError(.usage, "not a broker request")))
            }
            if let using { await endUse(using) }
        }
    }

    /// The VM a request uses (nil: none, e.g. `running`).
    static func vm(of command: RunnerContract.Command) -> String? {
        switch command {
        case .launch(let l): return l.target
        case .runFile(_, let t, _, _, _, _), .tool(_, let t, _, _), .programs(_, let t, _), .channel(_, let t, _): return t
        case .stop, .running, .hello, .targets, .check: return nil
        }
    }

    /// Runs a step that starts nothing in Windows, again (up to
    /// `RunnerAgentLoss.attempts` in all) when the agent connection was lost
    /// under it: the backend gets a fresh connection for the next try.
    private nonisolated func repeatingOnAgentLoss<T: Sendable>(vm: String, progress: @escaping @Sendable (String) -> Void,
                                                              _ body: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do { return try await body() } catch where RunnerAgentLoss.isLoss(error) && attempt < RunnerAgentLoss.attempts {
                attempt += 1
                log("runner: \(vm): agent connection lost (\(error)); trying again (\(attempt)/\(RunnerAgentLoss.attempts))")
                progress(RunnerAgentLoss.note)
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
                // A fresh launch drive per try: an earlier one stays plugged
                // until the 120 s rule (or its program) lets it go.
                let path = try await repeatingOnAgentLoss(vm: t, progress: progress) {
                    try await self.backend.stage(file: URL(fileURLWithPath: file), vm: t, keepDrives: keep, progress: progress)
                }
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
        var agent: RunnerAgent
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
                // Lost while Windows mounts it (the disk is unplugged again
                // by then, nothing ran): plugged and mounted anew on a fresh
                // connection. A lost dependency install is not repeated.
                let (g, a) = try await RunnerAgentLoss.retrying(agent, lost: { [log] e in
                    log("runner: \(vm): agent connection lost while mounting the game disk (\(e)); trying again")
                    progress(RunnerAgentLoss.note)
                },
                                                                    reacquire: { try await self.backend.agent(for: vm, progress: progress) }) { a in
                    try await self.backend.plugGame(folder: URL(fileURLWithPath: p.folder), mountAt: p.mountAt, vm: vm, agent: a,
                                                    deps: p.deps == .auto, progress: progress)
                }
                game = g
                agent = a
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
        // Nothing started yet: a connection lost since (Zen ended) is
        // replaced rather than failing the launch on it.
        if await !agent.client.isConnected {
            log("runner: \(vm): agent connection lost before the launch; reconnecting")
            do { agent = try await backend.agent(for: vm, progress: progress) } catch {
                var f = Self.failed(Self.brokerError(error))
                if let game, case .object(var o) = f {
                    let out = await backend.unplugGame(game, vm: vm, agent: nil)
                    await playEnded()
                    o["writes"] = .string(out.writes.rawValue)
                    o["writesReason"] = out.reason.map { .string($0) } ?? .null
                    f = .object(o)
                }
                reply(f)
                return
            }
        }
        let endGame: @Sendable (RunnerAgent?) async -> [String: JSONValue] = { [backend, game] alive in
            guard let game else { return [:] }
            let o = await backend.unplugGame(game, vm: vm, agent: alive)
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
        let started: GuestProcesses.Started, firstEvents: AsyncStream<GuestProcesses.Event>
        do {
            // Held by the agent when this connection goes, for the next.
            var held = launch
            held.hold = Self.launchHold
            (started, firstEvents) = try await agent.processes.launch(held)
        } catch {
            var f = Self.failed(Self.brokerError(error))
            if case .object(var o) = f { o.merge(await endGame(agent)) { a, _ in a }; f = .object(o) }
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
        var events = firstEvents
        var current = agent
        var follows = 0
        following: while !ended {
            var lostWhy: String?
            for await e in events {
                switch e {
                case .output(let stderr, let data):
                    reply(["ev": "output", "stderr": .bool(stderr), "data": .string(data.base64EncodedString())])
                case .gap: break
                case .exited(let code, let terminated, let forced, let dropped):
                    if dropped > 0 { progress("\(dropped) bytes of output dropped (over the 4 MiB cap)") }
                    var o: [String: JSONValue] = ["ev": "exited", "code": .number(Double(code)), "terminated": .bool(terminated), "forced": .bool(forced)]
                    if game != nil {
                        // --wait process: children the game left get a moment.
                        if launch.waitTree == false { try? await Task.sleep(for: Self.playGrace) }
                        progress("unmounting the game folder")
                        o.merge(await endGame(current)) { a, _ in a }
                    }
                    reply(.object(o))
                    ended = true
                case .lost(let why):
                    lostWhy = why
                }
            }
            if ended { break }
            // The connection went (Zen ended, the desktop window took over):
            // the agent holds the launch; follow it on the next connection.
            if follows < Self.maxFollows,
               let (a, e) = await followAgain(vm: vm, id: started.launchID, why: lostWhy ?? "the launch was no longer followed", progress: progress) {
                follows += 1
                current = a
                events = e
                await register(key, info, a.processes)
                await watch.started(a.processes, started.launchID, grace: grace)
                continue following
            }
            var f = Self.failed(RunnerBrokerError(.vm, lostWhy ?? "the launch was no longer followed"))
            if game != nil, case .object(var o) = f { o.merge(await endGame(nil)) { a, _ in a }; f = .object(o) }
            reply(f)
            ended = true
        }
        await unregister(key)
    }

    /// After a `play` with `--wait process` ends, before unmounting (§2A.11).
    public static let playGrace: Duration = .seconds(5)
    /// How long the agent holds a runner launch for another connection
    /// once its own goes (agent 0.0.31; not adopted by then, it is ended:
    /// §2A.6, the program never outlives the runner for long).
    public static let launchHold: Duration = .seconds(120)
    /// How long the broker keeps trying to follow a launch again.
    public static let followWindow: Duration = .seconds(90)
    /// Connection changes one launch may go through (Zen ⇄ desktop window).
    public static let maxFollows = 50

    /// Adopts launch `id` on whatever holds the VM's channel now. Nil when
    /// the agent holds no such launch (an older agent, or it ended and was
    /// forgotten) or no connection came within `followWindow`.
    private nonisolated func followAgain(vm: String, id: UInt64, why: String,
                                         progress: @escaping @Sendable (String) -> Void) async -> (RunnerAgent, AsyncStream<GuestProcesses.Event>)? {
        log("runner: \(vm) launch \(id): \(why); following it on another connection")
        progress(RunnerAgentLoss.note)
        let deadline = ContinuousClock.now + Self.followWindow
        var last = ""
        while ContinuousClock.now < deadline, !Task.isCancelled {
            do {
                // Quiet: the runner saw `vm: ready` already (§2A.12).
                let a = try await backend.followAgent(for: vm, progress: { _ in })
                let (_, events) = try await a.processes.adopt(id)
                log("runner: \(vm) launch \(id): followed again")
                return (a, events)
            } catch where RunnerAgentLoss.isLoss(error) {
                last = String(describing: error)
                try? await Task.sleep(for: .milliseconds(500))
            } catch {
                last = String(describing: error)
                break
            }
        }
        log("runner: \(vm) launch \(id): can't follow it again (\(last))")
        return nil
    }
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

    private var inUse: [String: Int] = [:]
    private var usingChanged: (@Sendable (Set<String>) -> Void)?
    private func beginUse(_ vm: String) {
        inUse[vm, default: 0] += 1
        if inUse[vm] == 1 { usingChanged?(vmsInUse) }
    }
    private func endUse(_ vm: String) {
        guard let n = inUse[vm] else { return }
        if n <= 1 { inUse[vm] = nil; usingChanged?(vmsInUse) } else { inUse[vm] = n - 1 }
    }
    /// VMs a runner request is using now (from its arrival until it ends,
    /// a launch's whole run included).
    public var vmsInUse: Set<String> { Set(inUse.keys) }
    /// Called when `vmsInUse` changes (the app holds Zen for them,
    /// `RunnerZenHold`).
    public func onUsingChange(_ body: (@Sendable (Set<String>) -> Void)?) { usingChanged = body }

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
