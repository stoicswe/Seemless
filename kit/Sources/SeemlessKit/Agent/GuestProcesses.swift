import Foundation

/// The host side of `process.v1` (docs/06 "Session agent: processes"; the
/// FineWine runner, WP6.9): starts guest programs with `LaunchProcess` and
/// follows each to its `ProcessExited`.
///
/// The guest is untrusted: every reply and event is checked here. Events for
/// a launch id this object did not issue (or that already ended) are
/// dropped; output chunks over 4 KiB are cut and a launch's output stops at
/// 4 MiB; text fields are capped and stripped of control characters. Output
/// bytes are only ever passed on as bytes (never a path, URL or command).
///
/// `AgentClient.events` has one consumer, so the owner of the client feeds
/// process events in with `handle(_:)` (Zen's relay in the app, a loop in
/// `seemlessctl agent launch`) and calls `lost(_:)` when the agent goes.
public actor GuestProcesses {
    public typealias Request = @Sendable (Seemless_V1_Envelope.OneOf_Body, Duration) async throws -> Seemless_V1_Envelope

    /// What `launch` starts.
    public enum Target: Sendable, Equatable {
        case appKey(String)
        case path(String)
    }

    public struct Launch: Sendable, Equatable {
        public var target: Target
        public var args: [String]
        public var workingDirectory: String
        /// true: until the program and every process it started have ended.
        public var waitTree: Bool
        public var captureOutput: Bool
        /// shell.v1: stdin over `input`, no total output cap (docs/06).
        public var interactive: Bool
        /// Agent 0.0.31: when this connection goes, the agent holds the
        /// launch this long for another connection to `adopt`, then ends
        /// it (zero: it runs on, unfollowed). At most 600 s.
        public var hold: Duration

        public init(target: Target, args: [String] = [], workingDirectory: String = "", waitTree: Bool = true,
                    captureOutput: Bool = true, interactive: Bool = false, hold: Duration = .zero) {
            self.target = target
            self.args = args
            self.workingDirectory = workingDirectory
            self.waitTree = waitTree
            self.captureOutput = captureOutput
            self.interactive = interactive
            self.hold = hold
        }
    }

    public struct Started: Sendable, Equatable {
        public var launchID: UInt64
        public var pid: UInt32
        /// The exe as the agent resolved it (lowercase; cleaned), for logs.
        public var exe: String
        public var capturing: Bool
    }

    public enum Event: Sendable, Equatable {
        case output(stderr: Bool, Data)
        /// Bytes of a stream the agent dropped over its rate cap, just
        /// before the next `.output` of that stream (shell.v1).
        case gap(stderr: Bool, bytes: UInt64)
        case exited(code: UInt32, terminated: Bool, forced: Bool, outputDropped: UInt64)
        /// The agent went away (or the host stopped following) before the exit.
        case lost(String)
    }

    /// Limits (docs/06; the agent applies the same ones).
    public static let maxChunk = 4096
    public static let maxOutput = 4 * 1024 * 1024
    public static let maxText = 1024

    /// Bytes per `ProcessInput` (the agent's limit).
    public static let maxInput = 4096

    private struct Entry {
        var sink: AsyncStream<Event>.Continuation
        var received = 0
        var interactive = false
    }

    private let request: Request
    /// Launch ids stay in use on the agent while it holds a launch for
    /// another connection, so each object counts from its own random base
    /// (ids unique across this app's connections).
    private var nextID: UInt64 = UInt64(UInt32.random(in: 1 ... .max)) << 32
    private var entries: [UInt64: Entry] = [:]
    private var lostReason: String?

    public init(request: @escaping Request) {
        self.request = request
    }

    /// Over an `AgentClient`'s `request`.
    public init(client: AgentClient) {
        self.request = { body, timeout in try await client.request(body, timeout: timeout) }
    }

    /// Launch ids being followed.
    public var running: [UInt64] { entries.keys.sorted() }

    /// Starts a program; the stream ends with `.exited` or `.lost`.
    /// Throws `AgentError.remote` when the agent refuses (its code says why).
    /// Throws `InvalidLaunch` before anything is sent when the target,
    /// arguments or folder break the limits (docs/06).
    public func launch(_ l: Launch, timeout: Duration = .seconds(30)) async throws -> (Started, AsyncStream<Event>) {
        if let why = Self.check(l) { throw InvalidLaunch(reason: why) }
        if let lostReason { throw AgentError.disconnected(lostReason) }
        nextID += 1
        let id = nextID
        var msg = Seemless_V1_LaunchProcess()
        msg.launchID = id
        switch l.target {
        case .appKey(let k): msg.appKey = k
        case .path(let p): msg.path = p
        }
        msg.args = l.args
        msg.workingDir = l.workingDirectory
        msg.wait = l.waitTree ? .tree : .process
        msg.captureOutput = l.captureOutput || l.interactive
        msg.interactive = l.interactive
        msg.holdMs = Self.milliseconds(l.hold, max: 600_000)
        // Registered before the request: the exit of a quick program can be
        // handled before the reply's continuation runs.
        let (stream, sink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .unbounded)
        entries[id] = Entry(sink: sink, interactive: l.interactive)
        let reply: Seemless_V1_Envelope
        do {
            reply = try await request(.launchProcess(msg), timeout)
        } catch {
            entries.removeValue(forKey: id)?.sink.finish()
            throw error
        }
        guard case .processStarted(let s) = reply.body, s.launchID == id else {
            entries.removeValue(forKey: id)?.sink.finish()
            throw AgentError.unexpectedReply(expected: "ProcessStarted", got: reply.bodyName)
        }
        return (Started(launchID: id, pid: s.pid, exe: Self.clean(s.exe), capturing: s.capturing), stream)
    }

    /// Follows a launch another connection started with a `hold`, after
    /// that connection went (agent 0.0.31): the agent replies as for a
    /// launch; one that ended meanwhile gets its `.exited` at once. Throws
    /// `AgentError.remote(.invalid, …)` when the agent holds no such launch.
    public func adopt(_ id: UInt64, timeout: Duration = .seconds(10)) async throws -> (Started, AsyncStream<Event>) {
        if let lostReason { throw AgentError.disconnected(lostReason) }
        guard id != 0, entries[id] == nil else { throw AgentError.remote(.invalid, "launch \(id) is followed here already") }
        var msg = Seemless_V1_AdoptProcess()
        msg.launchID = id
        let (stream, sink) = AsyncStream.makeStream(of: Event.self, bufferingPolicy: .unbounded)
        entries[id] = Entry(sink: sink)
        let reply: Seemless_V1_Envelope
        do {
            reply = try await request(.adoptProcess(msg), timeout)
        } catch {
            entries.removeValue(forKey: id)?.sink.finish()
            throw error
        }
        guard case .processStarted(let s) = reply.body, s.launchID == id else {
            entries.removeValue(forKey: id)?.sink.finish()
            throw AgentError.unexpectedReply(expected: "ProcessStarted", got: reply.bodyName)
        }
        return (Started(launchID: id, pid: s.pid, exe: Self.clean(s.exe), capturing: s.capturing), stream)
    }

    static func milliseconds(_ d: Duration, max: UInt32) -> UInt32 {
        let ms = d.components.seconds * 1000 + d.components.attoseconds / 1_000_000_000_000_000
        return UInt32(clamping: Swift.min(Int64(max), Swift.max(0, ms)))
    }

    public struct InvalidLaunch: Error, Equatable, CustomStringConvertible {
        public var reason: String
        public var description: String { "invalid launch: \(reason)" }
    }

    static func check(_ l: Launch) -> String? {
        switch l.target {
        case .appKey(let k): if let why = GuestProcessRules.checkAppKey(k) { return why }
        case .path(let p): if let why = GuestProcessRules.checkPath(p, requireExe: false) { return why }
        }
        if let why = GuestProcessRules.checkArgs(l.args) { return why }
        if !l.workingDirectory.isEmpty, let why = GuestProcessRules.checkPath(l.workingDirectory, requireExe: false) {
            return "working folder: \(why)"
        }
        return nil
    }

    /// Ends a launch (graceful: windows asked to close, the job ended after
    /// `grace`; force: now). The exit still arrives as `.exited`.
    public func terminate(_ id: UInt64, force: Bool, grace: Duration = .seconds(10)) async throws {
        guard entries[id] != nil else { return }
        var msg = Seemless_V1_TerminateProcess()
        msg.launchID = id
        msg.force = force
        let ms = grace.components.seconds * 1000 + grace.components.attoseconds / 1_000_000_000_000_000
        msg.graceMs = UInt32(clamping: max(1, ms))
        _ = try await request(.terminateProcess(msg), .seconds(10))
    }

    /// Sends bytes to an interactive launch's stdin, in pieces of at most
    /// `maxInput`; `close` closes it after them.
    public func input(_ id: UInt64, _ data: Data, close: Bool = false) async throws {
        guard entries[id]?.interactive == true else { throw AgentError.remote(.invalid, "launch \(id) is not an interactive launch of this host") }
        var pieces: [Data] = stride(from: 0, to: data.count, by: Self.maxInput).map { data.subdata(in: $0 ..< min(data.count, $0 + Self.maxInput)) }
        if pieces.isEmpty { pieces = [Data()] }
        for (i, piece) in pieces.enumerated() {
            var msg = Seemless_V1_ProcessInput()
            msg.launchID = id
            msg.data = piece
            msg.close = close && i == pieces.count - 1
            if piece.isEmpty && !msg.close { continue }
            _ = try await request(.processInput(msg), .seconds(10))
        }
    }

    /// Stops following a launch (its program keeps running in the guest).
    public func forget(_ id: UInt64) {
        entries.removeValue(forKey: id)?.sink.finish()
    }

    /// Feeds an agent event. Returns whether it was a process event (handled
    /// or dropped), so callers can route everything else elsewhere.
    @discardableResult
    public func handle(_ body: Seemless_V1_Envelope.OneOf_Body) -> Bool {
        switch body {
        case .processOutput(let o):
            guard var e = entries[o.launchID] else { return true }
            if o.dropped > 0 { e.sink.yield(.gap(stderr: o.stderr, bytes: o.dropped)) }
            let room = e.interactive ? Int.max : max(0, Self.maxOutput - e.received)
            let data = o.data.prefix(min(Self.maxChunk, room))
            e.received += data.count
            entries[o.launchID] = e
            if !data.isEmpty { e.sink.yield(.output(stderr: o.stderr, Data(data))) }
            return true
        case .processExited(let x):
            guard let e = entries.removeValue(forKey: x.launchID) else { return true }
            e.sink.yield(.exited(code: x.exitCode, terminated: x.terminated, forced: x.forced && x.terminated,
                                 outputDropped: x.outputDropped))
            e.sink.finish()
            return true
        case .processStarted:
            return true      // only valid as a reply
        default:
            return false
        }
    }

    /// The agent is gone: every launch ends with `.lost`; later launches fail.
    public func lost(_ reason: String) {
        lostReason = reason
        let all = entries
        entries.removeAll()
        for (_, e) in all {
            e.sink.yield(.lost(reason))
            e.sink.finish()
        }
    }

    /// The agent restarted (new Hello): launch ids of the old connection are
    /// gone on the guest side, so every launch is lost, but new ones work.
    public func reset(_ reason: String) {
        lost(reason)
        lostReason = nil
    }

    static func clean(_ s: String) -> String {
        String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(maxText).map(Character.init))
    }
}

/// Checks on what a host sends in `LaunchProcess` (the same rules as the
/// agent's, docs/06 and the FineWine runner contract §2A.4), so bad input
/// fails on the Mac with a clear message.
public enum GuestProcessRules {
    public static let maxPathUnits = 1024
    public static let maxArgs = 64
    public static let maxArgBytes = 4096
    public static let maxAppKeyBytes = 1024

    /// An absolute guest path `X:\…`; `requireExe`: must end in `.exe`.
    public static func checkPath(_ p: String, requireExe: Bool) -> String? {
        if p.utf16.count > maxPathUnits { return "path too long" }
        if p.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return "control character in path" }
        let b = Array(p.utf8)
        guard b.count >= 4, (b[0] | 0x20) >= 0x61, (b[0] | 0x20) <= 0x7a, b[1] == 0x3a, b[2] == 0x5c else {
            return "path must be absolute (X:\\…)"
        }
        let rest = String(p.dropFirst(3))
        if rest.contains("/") { return "use \\ in paths" }
        if rest.contains(where: { ":*?\"<>|".contains($0) }) { return "character not allowed in a path" }
        let parts = rest.split(separator: "\\", omittingEmptySubsequences: false)
        for (i, part) in parts.enumerated() {
            if part.isEmpty && i != parts.count - 1 { return "empty path part" }
            if part == "." || part == ".." { return "relative path part" }
            if part.hasSuffix(" ") || (part.hasSuffix(".") && !part.isEmpty) { return "path part ends with a space or dot" }
            let stem = part.split(separator: ".", omittingEmptySubsequences: false).first.map { $0.uppercased() } ?? ""
            let numbered = (stem.hasPrefix("COM") || stem.hasPrefix("LPT")) && stem.count == 4 && stem.last!.isNumber
            if ["CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$"].contains(stem) || numbered { return "device name in path" }
        }
        if requireExe && !p.lowercased().hasSuffix(".exe") { return "not an .exe" }
        return nil
    }

    public static func checkArgs(_ args: [String]) -> String? {
        if args.count > maxArgs { return "more than \(maxArgs) arguments" }
        for a in args {
            if a.utf8.count > maxArgBytes { return "argument longer than \(maxArgBytes) bytes" }
            if a.contains("\0") { return "NUL in an argument" }
        }
        return nil
    }

    public static func checkAppKey(_ k: String) -> String? {
        if k.isEmpty { return "empty app key" }
        if k.utf8.count > maxAppKeyBytes { return "app key too long" }
        if k.contains("\"") || k.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "control character or quote in app key"
        }
        return nil
    }
}

/// Feeds an agent connection's process events to a `GuestProcesses` in
/// arrival order, from synchronous code (Zen's event handlers). Owned by
/// whatever holds the VM's agent channel (Zen); the runner broker launches
/// through `processes`.
public final class GuestProcessFeed: Sendable {
    public let processes: GuestProcesses
    private enum Item: Sendable { case body(Seemless_V1_Envelope.OneOf_Body), reset(String), end(String) }
    private let sink: AsyncStream<Item>.Continuation

    public init(client: AgentClient) {
        let processes = GuestProcesses(client: client)
        self.processes = processes
        let (stream, sink) = AsyncStream.makeStream(of: Item.self, bufferingPolicy: .unbounded)
        self.sink = sink
        Task {
            for await item in stream {
                switch item {
                case .body(let b): await processes.handle(b)
                case .reset(let why): await processes.reset(why)
                case .end(let why): await processes.lost(why)
                }
            }
        }
    }

    /// Whether `body` is a process event (it is then queued for `processes`).
    @discardableResult
    public func feed(_ body: Seemless_V1_Envelope.OneOf_Body) -> Bool {
        switch body {
        case .processOutput, .processExited, .processStarted:
            sink.yield(.body(body))
            return true
        default:
            return false
        }
    }

    /// The agent restarted: running launches are lost, new ones work.
    public func agentRestarted() { sink.yield(.reset("the Windows agent restarted")) }

    /// The connection ends: every launch is lost.
    public func end(_ reason: String) {
        sink.yield(.end(reason))
        sink.finish()
    }
}
