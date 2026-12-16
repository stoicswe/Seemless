import Darwin
import Foundation

/// `seemless-finewine-runner` (contract §2A): what the executable does. The
/// executable target only calls `RunnerMain.main`.
///
/// It reads no environment variable (D17): the storage root comes from
/// Seemless's own preferences (or the typed `--root`), and the app is the
/// bundle the runner sits in. Run commands talk to the app's broker
/// (`RunnerBroker`), starting Seemless.app if it is not running.
public enum RunnerMain {
    /// Where output goes (tests capture it).
    public struct IO: Sendable {
        public var stdout: @Sendable (Data) -> Void
        public var stderr: @Sendable (Data) -> Void
        public init(stdout: @escaping @Sendable (Data) -> Void, stderr: @escaping @Sendable (Data) -> Void) {
            self.stdout = stdout
            self.stderr = stderr
        }

        /// fd 1 and 2 through `RunnerOutput`: FineWine may close either
        /// pipe at any time, and a write to it must never end the runner
        /// (`FileHandle.write(_:)` raises an Objective-C exception on EPIPE).
        public static let standard: IO = {
            let out = RunnerOutput(fd: STDOUT_FILENO), err = RunnerOutput(fd: STDERR_FILENO)
            return IO(stdout: { out.write($0) }, stderr: { err.write($0) })
        }()

        /// `vm: …` lines (§2A.12) go through one tracker per invocation:
        /// each phase once, in order, `ready` once.
        let vmLines = VMLines()

        func note(_ s: String) {
            if s.hasPrefix("vm: ") {
                guard let t = vmLines.pass(s) else { return }
                stderr(Data("seemless: \(t)\n".utf8))
                return
            }
            stderr(Data("seemless: \(s)\n".utf8))
        }
    }

    /// Filters `vm:` progress text by its phase (`RunnerVMProgress.Tracker`).
    final class VMLines: @unchecked Sendable {
        private let lock = NSLock()
        private var tracker = RunnerVMProgress.Tracker()
        func pass(_ text: String) -> String? {
            guard let p = RunnerVMProgress(text: text) else { return text }
            lock.lock(); defer { lock.unlock() }
            return tracker.note(p)
        }
    }

    /// One output stream of the runner (stdout or stderr), written with
    /// `write(2)`. A closed reader (EPIPE), a bad descriptor or any other
    /// write error closes the stream for the runner: that write and every
    /// later one are dropped, and the runner carries on to its contract exit
    /// status (§2A.5, §2A.6). Needs SIGPIPE ignored (`main`). Thread-safe: notes
    /// come from signal handlers as well as the broker loop.
    public final class RunnerOutput: @unchecked Sendable {
        private let fd: Int32
        private let lock = NSLock()
        private var closed = false
        public init(fd: Int32) { self.fd = fd }

        /// False once the reader has gone (or the descriptor failed).
        public var isOpen: Bool { lock.withLock { !closed } }

        public func write(_ data: Data) {
            guard !data.isEmpty else { return }
            lock.lock(); defer { lock.unlock() }
            guard !closed else { return }
            let ok = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Bool in
                guard var p = raw.baseAddress else { return true }
                var left = raw.count
                while left > 0 {
                    let n = Darwin.write(fd, p, left)
                    if n > 0 { p += n; left -= n; continue }
                    if n < 0 && errno == EINTR { continue }
                    if n < 0 && errno == EAGAIN {
                        // A non-blocking pipe that is full: wait until it
                        // drains or its reader goes.
                        var pf = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                        let r = poll(&pf, 1, -1)
                        if r < 0 && errno == EINTR { continue }
                        if r < 0 || pf.revents & Int16(POLLERR | POLLHUP | POLLNVAL) != 0 { return false }
                        continue
                    }
                    return false   // EPIPE, EBADF, EIO, …
                }
                return true
            }
            if !ok { closed = true }
        }
    }

    /// The app's preferences domain (`AppPreferences`).
    public static let appDefaultsDomain = "app.seemless.Seemless"
    /// How long `launch` waits for the broker after starting the app.
    public static let brokerWait: Duration = .seconds(30)

    /// The executable's entry point; never returns.
    public static func main() -> Never {
        // First: a write to a pipe FineWine closed returns EPIPE instead of
        // killing the runner (RunnerOutput drops output from then on).
        signal(SIGPIPE, SIG_IGN)
        let argv = Array(CommandLine.arguments.dropFirst())
        let exe = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let box = StatusBox()
        Task {
            box.status = await run(argv, io: .standard, executable: exe)
            box.done.signal()
        }
        box.done.wait()
        exit(box.status)
    }

    private final class StatusBox: @unchecked Sendable {
        var status: Int32 = 125
        let done = DispatchSemaphore(value: 0)
    }

    /// The app bundle that holds `executable` (`<App>.app/Contents/Helpers/…`).
    public static func appBundle(for executable: URL) -> URL? {
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return app.pathExtension == "app" ? app : nil
    }

    /// The storage root: `--root`, else Seemless's setting, else the default.
    public static func storageRoot(_ root: String?) -> URL {
        if let root { return URL(filePath: root, directoryHint: .isDirectory).standardizedFileURL }
        if let d = UserDefaults(suiteName: appDefaultsDomain), let r = AppPreferences.checkedFolder(AppPreferences.load(from: d).storageRoot) {
            return r
        }
        return StorageLayout.default.root
    }

    /// The broker socket for a storage root (per user; a non-default root
    /// gets its own).
    public static func socketPath(storageRoot: URL) -> String {
        storageRoot.standardizedFileURL == StorageLayout.default.root.standardizedFileURL
            ? RunnerSocket.path(root: nil) : RunnerSocket.path(root: storageRoot)
    }

    // MARK: Run

    public static func run(_ argv: [String], io: IO, executable: URL) async -> Int32 {
        let inv: RunnerContract.Invocation
        do {
            inv = try RunnerContract.parse(argv)
        } catch {
            // The final line is always `failed usage: …`; the result file
            // only when one was named.
            let outcome = RunnerContract.Outcome.failed(.usage, error.message)
            finish(outcome, pid: nil, started: nil, result: error.result, io: io)
            return outcome.status
        }
        let root = storageRoot(inv.root)
        switch inv.command {
        case .hello:
            io.stdout(RunnerContract.encode(RunnerContract.helloJSON(version: Seemless.version)))
            return 0
        case .targets:
            io.stdout(RunnerContract.encode(RunnerContract.targetsJSON(targets(root: root))))
            return 0
        case .check(_, let target):
            let reason = checkTarget(target, root: root)
            io.stdout(RunnerContract.encode(RunnerContract.checkJSON(reason: reason)))
            return reason == nil ? 0 : 1
        case .stop, .running:
            // Nothing runs without the broker: answer without starting the app.
            guard let fd = try? UnixSocket.connect(path: socketPath(storageRoot: root)) else {
                if case .stop = inv.command { io.stdout(RunnerContract.encode(RunnerContract.stoppedJSON(0))) }
                else { io.stdout(RunnerContract.encode(RunnerContract.runningJSON([]))) }
                return 0
            }
            return await query(inv.command, fd: fd, io: io)
        case .programs(_, let target, _):
            if let why = checkTarget(target, root: root) { io.note("failed vm: \(why)"); return 125 }
            switch await connect(root: root, executable: executable, io: io) {
            case .failure(let e): io.note("failed \(e.failure.rawValue): \(e.reason)"); return 125
            case .success(let fd): return await query(inv.command, fd: fd, io: io)
            }
        case .channel(_, let target, _):
            return await channel(target: target, inv: inv, root: root, executable: executable, io: io)
        case .launch, .runFile, .tool:
            return await runCommand(inv, root: root, executable: executable, io: io)
        }
    }

    static func finish(_ outcome: RunnerContract.Outcome, pid: UInt32?, started: Date?, result: String?, io: IO,
                       writes: (String, String?)? = nil) {
        // play (§2A.11): pending writes are said once, before the final line.
        if let writes, writes.0 == "pending" {
            io.stderr(Data("seemless: game writes not saved yet: \(RunnerContract.oneLine(writes.1 ?? "unknown"))\n".utf8))
        }
        io.stderr(Data((outcome.finalLine + "\n").utf8))
        if let result {
            let json = RunnerContract.resultJSON(outcome, pid: pid, started: started, ended: Date(), writes: writes)
            do { try RunnerContract.writeAtomically(RunnerContract.encode(json), to: result) }
            catch { io.note("cannot write the result file: \(error)") }
        }
    }

    // MARK: Targets

    public static func targets(root: URL) -> [RunnerContract.Target] {
        let layout = StorageLayout(root: root)
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: layout.vms.path(percentEncoded: false))) ?? []).sorted()
        var out: [RunnerContract.Target] = []
        for name in names where !name.hasPrefix(".") {
            let files = VMFiles(directory: layout.vm(named: name))
            guard let data = FileManager.default.contents(atPath: files.config.path(percentEncoded: false)),
                  let config = try? JSONDecoder().decode(VMConfig.self, from: data) else { continue }
            let running = VMRemote.attach(files) != nil
            var state: RunnerContract.Target.State = running ? .running : .stopped
            var note: String?
            if let why = unavailable(config) { state = .unavailable; note = why }
            out.append(.init(id: name, name: config.name.isEmpty ? name : config.name, state: state, note: note))
        }
        return out
    }

    static func unavailable(_ c: VMConfig) -> String? {
        if c.wacos != nil { return "a WacOS VM (no Windows agent)" }
        if let q = c.quarantine, !q.agent { return "quarantined: the Windows agent is switched off" }
        return nil
    }

    /// Nil when `target` can run programs; else why not.
    public static func checkTarget(_ target: String, root: URL) -> String? {
        guard let t = targets(root: root).first(where: { $0.id == target }) else { return "no VM named '\(RunnerContract.clip(target))'" }
        if t.state == .unavailable { return "VM '\(target)' is \(t.note ?? "unavailable")" }
        return nil
    }

    // MARK: Broker connection

    static func connect(root: URL, executable: URL, io: IO) async -> Result<Int32, RunnerBrokerError> {
        let path = socketPath(storageRoot: root)
        if let fd = try? UnixSocket.connect(path: path) { return .success(fd) }
        guard let app = appBundle(for: executable) else {
            return .failure(RunnerBrokerError(.runner, "Seemless is not running and this runner is not inside Seemless.app"))
        }
        io.note(RunnerVMProgress.startingSeemless.text)
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var args = ["-g", "-j", "-a", app.path(percentEncoded: false), "--args", "--runner-broker"]
        if root.standardizedFileURL != StorageLayout.default.root.standardizedFileURL {
            args += ["--root", root.path(percentEncoded: false)]
        }
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.environment = [:]          // nothing of ours, nothing of FineWine's
        do { try p.run() } catch { return .failure(RunnerBrokerError(.runner, "cannot start Seemless: \(error)")) }
        p.waitUntilExit()
        do {
            return .success(try await UnixSocket.connect(path: path, timeout: brokerWait))
        } catch {
            return .failure(RunnerBrokerError(.runner, "Seemless did not answer within \(brokerWait.components.seconds) s"))
        }
    }

    /// `channel` (§2A.9): 126 for quarantine and the limit, 125 for an
    /// unsafe socket folder or a VM failure.
    static func channel(target: String, inv: RunnerContract.Invocation, root: URL, executable: URL, io: IO) async -> Int32 {
        func failed(_ f: RunnerContract.Failure, _ why: String) -> Int32 {
            let o = RunnerContract.Outcome.failed(f, why)
            io.stderr(Data((o.finalLine + "\n").utf8))
            return o.status
        }
        if let config = config(target, root: root), let why = GuestChannels.quarantineReason(config) {
            return failed(.refused, why)
        }
        if let why = checkTarget(target, root: root) { return failed(.vm, why) }
        do { try GuestChannels.prepareDirectory() } catch { return failed(.runner, error.description) }
        switch await connect(root: root, executable: executable, io: io) {
        case .failure(let e): return failed(e.failure, e.reason)
        case .success(let fd): return await query(inv.command, fd: fd, io: io, failureStatus: true)
        }
    }

    static func config(_ vm: String, root: URL) -> VMConfig? {
        let files = VMFiles(directory: StorageLayout(root: root).vm(named: vm))
        guard RunnerContract.checkText(vm) == nil, !vm.contains("/"), !vm.hasPrefix("."),
              let data = FileManager.default.contents(atPath: files.config.path(percentEncoded: false)) else { return nil }
        return try? JSONDecoder().decode(VMConfig.self, from: data)
    }

    /// `failureStatus`: a broker failure exits with its contract status
    /// (126 refused, 127 usage) and a final `failed` line; otherwise 125.
    static func query(_ c: RunnerContract.Command, fd: Int32, io: IO, failureStatus: Bool = false) async -> Int32 {
        defer { close(fd) }
        guard let req = RunnerWire.request(c), RunnerWire.send(req, fd: fd) else { io.note("failed runner: broker gone"); return 125 }
        for await line in RunnerWire.lines(fd: fd) {
            guard let v = RunnerWire.decode(line) else { continue }
            switch v["ev"]?.stringValue {
            case "progress": io.note(v["text"]?.stringValue.map(RunnerContract.oneLine) ?? "")
            case "result":
                io.stdout(RunnerContract.encode(v["value"] ?? .object([:])))
                return 0
            case "failed":
                let f = v["failure"]?.stringValue.flatMap(RunnerContract.Failure.init(rawValue:)) ?? .runner
                let o = RunnerContract.Outcome.failed(f, v["reason"]?.stringValue ?? "")
                io.stderr(Data((o.finalLine + "\n").utf8))
                return failureStatus ? o.status : 125
            default: continue
            }
        }
        io.note("failed runner: Seemless closed the connection")
        return 125
    }

    // MARK: Run commands

    final class SignalState: @unchecked Sendable {
        let lock = NSLock()
        var fd: Int32 = -1
        var signalled = false
        var started = false
    }

    static func runCommand(_ inv: RunnerContract.Invocation, root: URL, executable: URL, io: IO) async -> Int32 {
        let command = inv.command
        let result = command.resultPath
        func fail(_ f: RunnerContract.Failure, _ why: String) -> Int32 {
            let o = RunnerContract.Outcome.failed(f, why)
            finish(o, pid: nil, started: nil, result: result, io: io)
            return o.status
        }
        let target: String
        switch command {
        case .launch(let l): target = l.target
        case .runFile(_, let t, _, _, _, _), .tool(_, let t, _, _): target = t
        default: return fail(.usage, "not a run command")
        }
        // run-file moves a Mac file into the VM: quarantine's Files rule, as
        // for `channel` (§2A.10).
        if case .runFile = command, let config = config(target, root: root), let why = GuestChannels.quarantineReason(config) {
            return fail(.refused, why)
        }
        if case .launch(let l) = command, l.play != nil, let config = config(target, root: root), let why = GuestChannels.quarantineReason(config) {
            return fail(.refused, why)
        }
        if let why = checkTarget(target, root: root) { return fail(.vm, why) }
        // Signals: end the launch gracefully (the broker forces after 10 s).
        let state = SignalState()
        var sources: [DispatchSourceSignal] = []
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let s = DispatchSource.makeSignalSource(signal: sig, queue: .global())
            s.setEventHandler {
                state.lock.lock()
                let first = !state.signalled
                state.signalled = true
                let fd = state.fd, started = state.started
                state.lock.unlock()
                guard first else { return }
                if started {
                    io.note("ending the program (signal \(sig))")
                    if fd >= 0 { _ = RunnerWire.send(["op": "terminate"], fd: fd) }
                } else if fd >= 0 {
                    // Nothing started yet (Seemless or the VM still starting,
                    // FineWine's Cancel, §2A.12): tell the broker and stop
                    // reading now; the VM keeps starting (Q7).
                    _ = RunnerWire.send(["op": "terminate"], fd: fd)
                    shutdown(fd, SHUT_RDWR)
                }
            }
            s.resume()
            sources.append(s)
        }
        defer { sources.forEach { $0.cancel() } }
        let fd: Int32
        switch await connect(root: root, executable: executable, io: io) {
        case .failure(let e): return fail(e.failure, e.reason)
        case .success(let f): fd = f
        }
        defer { close(fd) }
        let early = state.lock.withLock { () -> Bool in
            state.fd = fd
            return state.signalled
        }
        if early {
            Self.finish(.terminated(forced: false, code: nil), pid: nil, started: nil, result: result, io: io)
            return RunnerContract.Outcome.terminated(forced: false, code: nil).status
        }
        guard let req = RunnerWire.request(command), RunnerWire.send(req, fd: fd) else { return fail(.runner, "Seemless closed the connection") }
        var pid: UInt32?
        var started: Date?
        // The program's stderr may end mid-line: the final line starts a new one.
        var stderrOpen = false
        var isPlay = false
        if case .launch(let l) = command, l.play != nil { isPlay = true }
        func writes(_ v: JSONValue) -> (String, String?)? {
            guard isPlay else { return nil }
            let w = v["writes"]?.stringValue.flatMap { ["none", "saved", "pending"].contains($0) ? $0 : nil } ?? "none"
            return (w, v["writesReason"]?.stringValue)
        }
        func finishRun(_ o: RunnerContract.Outcome, pid: UInt32?, started: Date?, result: String?, io: IO, writes: (String, String?)? = nil) {
            if stderrOpen { io.stderr(Data("\n".utf8)) }
            Self.finish(o, pid: pid, started: started, result: result, io: io, writes: writes)
        }
        for await line in RunnerWire.lines(fd: fd) {
            guard let v = RunnerWire.decode(line) else { continue }
            switch v["ev"]?.stringValue {
            case "progress":
                io.note(v["text"]?.stringValue.map(RunnerContract.oneLine) ?? "")
            case "started":
                started = Date()
                state.lock.withLock { state.started = true }
                pid = v["pid"]?.doubleValue.flatMap { UInt32(exactly: $0) }
                let exe = RunnerContract.oneLine(v["exe"]?.stringValue ?? "")
                io.note("started \(exe) in '\(target)' (pid \(pid.map(String.init) ?? "?"))")
                if state.lock.withLock({ state.signalled }) { _ = RunnerWire.send(["op": "terminate"], fd: fd) }
            case "output":
                guard let b64 = v["data"]?.stringValue, let data = Data(base64Encoded: b64), data.count <= GuestProcesses.maxChunk else { continue }
                if v["stderr"]?.boolValue == true {
                    io.stderr(data)
                    if let last = data.last { stderrOpen = last != 0x0A }
                } else { io.stdout(data) }
            case "exited":
                let code = v["code"]?.doubleValue.flatMap { UInt32(exactly: $0) }
                let outcome: RunnerContract.Outcome = v["terminated"]?.boolValue == true
                    ? .terminated(forced: v["forced"]?.boolValue == true, code: code) : .exited(code: code)
                finishRun(outcome, pid: pid, started: started, result: result, io: io, writes: writes(v))
                _ = RunnerWire.send(["op": "detach"], fd: fd)
                return outcome.status
            case "failed":
                let f = v["failure"]?.stringValue.flatMap(RunnerContract.Failure.init(rawValue:)) ?? .runner
                let o = RunnerContract.Outcome.failed(f, v["reason"]?.stringValue ?? "unknown")
                finishRun(o, pid: pid, started: started, result: result, io: io, writes: writes(v))
                return o.status
            default:
                continue
            }
        }
        if started == nil, state.lock.withLock({ state.signalled }) {
            // Cancelled before the program started: nothing ran.
            finishRun(.terminated(forced: false, code: nil), pid: nil, started: nil, result: result, io: io)
            return RunnerContract.Outcome.terminated(forced: false, code: nil).status
        }
        let o = RunnerContract.Outcome.failed(.vm, "Seemless closed the connection before the program ended")
        // A play's disk was still in Windows: its writes wait (game-disk pending).
        finishRun(o, pid: pid, started: started, result: result, io: io,
                  writes: isPlay ? ("pending", "Seemless stopped before the game disk was unmounted") : nil)
        return o.status
    }
}
