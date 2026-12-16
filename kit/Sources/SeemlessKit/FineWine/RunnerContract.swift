import Foundation

/// The FineWine runner contract, version 1 (docs/spikes/finewine-runner.md
/// §2A; WP6.9): how FineWine runs `seemless-finewine-runner`. This file is
/// the Seemless side's reading of that text: argv parsing and checks
/// (§2A.3/2A.4), exit statuses, the final stderr line and the result file
/// (§2A.5). It is written fresh from the contract; no FineWine code.
public enum RunnerContract {
    public static let protocolVersion = 1
    public static let runnerName = "seemless"

    // MARK: Commands

    public enum Wait: String, Sendable, Equatable { case tree, process }

    /// The tools `tool --tool N` knows (§2A.4).
    public enum Tool: String, Sendable, Equatable, CaseIterable {
        case regedit, control, taskmgr, cmd, notepad, explorer, appsfeatures, settings

        /// What runs in the guest (nil: nothing runs there).
        public var guest: (path: String, args: [String])? {
            switch self {
            case .regedit: return (#"C:\Windows\regedit.exe"#, [])
            case .control: return (#"C:\Windows\System32\control.exe"#, [])
            case .taskmgr: return (#"C:\Windows\System32\Taskmgr.exe"#, [])
            case .cmd: return (#"C:\Windows\System32\cmd.exe"#, [])
            case .notepad: return (#"C:\Windows\System32\notepad.exe"#, [])
            case .explorer: return (#"C:\Windows\explorer.exe"#, [])
            case .appsfeatures: return (#"C:\Windows\explorer.exe"#, ["ms-settings:appsfeatures"])
            case .settings: return nil
            }
        }
    }

    public struct Launch: Sendable, Equatable {
        public var prefix: String
        public var target: String
        public enum Program: Sendable, Equatable { case appKey(String), path(String) }
        public var program: Program
        public var cwd: String?
        public var args: [String]
        public var wait: Wait
        public var result: String?
        /// `play` (§2A.11): the game folder shown in the guest for this launch.
        public var play: Play? = nil
    }

    /// `play`'s game disk (§2A.11, `play.v1`).
    public struct Play: Sendable, Equatable {
        public enum Deps: String, Sendable { case auto, none }
        public var folder: String
        public var mountAt: String
        public var deps: Deps
    }

    /// `{game}` → the mount folder, `{{game}}` → a literal `{game}`.
    public static func substituteGame(_ s: String, mountAt: String) -> String {
        let marker = "\u{0}"
        return s.replacingOccurrences(of: "{{game}}", with: marker)
            .replacingOccurrences(of: "{game}", with: mountAt)
            .replacingOccurrences(of: marker, with: "{game}")
    }

    /// `--folder`: an absolute real folder (not a link), not `/`, not the
    /// home folder itself.
    public static func checkGameFolder(_ p: String) -> String? {
        guard p.hasPrefix("/") else { return "must be an absolute path" }
        let std = URL(fileURLWithPath: p).standardizedFileURL.path(percentEncoded: false)
        let trimmed = std.count > 1 && std.hasSuffix("/") ? String(std.dropLast()) : std
        if trimmed == "/" || trimmed == NSHomeDirectory() { return "can't be / or the home folder" }
        var st = stat()
        guard lstat(trimmed, &st) == 0 else { return "no such folder" }
        guard st.st_mode & S_IFMT == S_IFDIR else { return "must be a folder, not a link or a file" }
        return nil
    }

    /// `--mount-at`: same rules as the guest service's (router.rs
    /// `validate_mount_at`); nil when fine.
    public static func checkMountAt(_ path: String) -> String? {
        let p = path.hasSuffix("\\") ? String(path.dropLast()) : path
        if p.utf16.count > 200 { return "longer than 200 characters" }
        let lower = p.lowercased()
        guard lower.hasPrefix("c:\\") else { return "must be an absolute path on C:" }
        let parts = lower.dropFirst(3).split(separator: "\\", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return "must be at least two folders deep" }
        for c in parts {
            if c.isEmpty || c == "." || c == ".." || c.hasSuffix(".") || c.hasSuffix(" ") { return "bad folder name \"\(clip(c))\"" }
            if c.unicodeScalars.contains(where: { $0.value < 0x20 || "<>:\"/|?*".unicodeScalars.contains($0) }) { return "bad character in \"\(clip(c))\"" }
        }
        let first = parts[0]
        if ["windows", "programdata", "$recycle.bin", "system volume information", "recovery", "boot", "efi"].contains(first)
            || first.hasPrefix("program files") || (first == "users" && parts.count >= 3 && parts[2] == "appdata") {
            return "inside a Windows system folder"
        }
        return nil
    }

    public enum Command: Sendable, Equatable {
        case hello
        case targets
        case check(prefix: String, target: String)
        case launch(Launch)
        case runFile(prefix: String, target: String, file: String, args: [String], wait: Wait, result: String?)
        case tool(prefix: String, target: String, tool: Tool, result: String?)
        case programs(prefix: String, target: String, icons: String)
        case stop(prefix: String, target: String, force: Bool)
        case running(prefix: String)
        /// §2A.9 (`channel.v1`): a named byte channel into the guest.
        case channel(prefix: String, target: String, name: String)

        public var isRun: Bool {
            switch self {
            case .launch, .runFile, .tool: return true
            default: return false
            }
        }

        public var resultPath: String? {
            switch self {
            case .launch(let l): return l.result
            case .runFile(_, _, _, _, _, let r), .tool(_, _, _, let r): return r
            default: return nil
            }
        }
    }

    /// A parsed command line: the command plus Seemless's own test option
    /// `--root <dir>` (a throwaway storage root, D17; FineWine never passes it).
    public struct Invocation: Sendable, Equatable {
        public var command: Command
        public var root: String?
    }

    public struct UsageError: Error, Equatable, CustomStringConvertible {
        public var message: String
        /// `--result`, when it parsed: the result file is still written (§2A.5).
        public var result: String?
        public var description: String { message }
    }

    public static let maxValueBytes = 1024
    public static let maxFileBytes: UInt64 = 4 << 30

    /// Parses argv after `argv[0]`. `fileManager` checks paths.
    public static func parse(_ argv: [String], fileManager: FileManager = .default) throws(UsageError) -> Invocation {
        guard let name = argv.first else { throw UsageError(message: "missing command") }
        var options: [String: String] = [:]
        var args: [String] = []
        var force = false
        var i = 1
        let valued: Set<String> = ["folder", "mount-at", "deps", "prefix", "target", "app-key", "path", "cwd", "arg", "wait", "result", "file", "tool", "icons", "root", "name"]
        // First pass for --result, so a later usage error can still write it.
        var resultSeen: String?
        do {
            var j = 1
            while j < argv.count {
                if argv[j] == "--result", j + 1 < argv.count, checkAbsoluteFileTarget(argv[j + 1], fileManager) == nil { resultSeen = argv[j + 1] }
                j += 1
            }
        }
        func fail(_ m: String) -> UsageError { UsageError(message: m, result: resultSeen) }
        while i < argv.count {
            let a = argv[i]
            guard a.hasPrefix("--"), a.count > 2, !a.contains("=") else { throw fail("unexpected argument \"\(clip(a))\"") }
            let key = String(a.dropFirst(2))
            if key == "force" {
                if force { throw fail("--force given twice") }
                force = true
                i += 1
                continue
            }
            guard valued.contains(key) else { throw fail("unknown option --\(clip(key))") }
            guard i + 1 < argv.count else { throw fail("--\(key) needs a value") }
            let v = argv[i + 1]
            let limit = key == "arg" ? GuestProcessRules.maxArgBytes : maxValueBytes
            if key == "arg" {
                if v.contains("\0") { throw fail("NUL in --arg") }
            } else if let why = checkText(v, limit: limit) {
                throw fail("--\(key): \(why)")
            }
            if v.utf8.count > limit { throw fail("--\(key) longer than \(limit) bytes") }
            if key == "arg" {
                args.append(v)
            } else {
                if options[key] != nil { throw fail("--\(key) given twice") }
                options[key] = v
            }
            i += 2
        }
        var used: Set<String> = []
        func take(_ k: String) -> String? { used.insert(k); return options[k] }
        func need(_ k: String) throws(UsageError) -> String {
            guard let v = take(k) else { throw fail("missing --\(k)") }
            return v
        }
        func prefix() throws(UsageError) -> String {
            let p = try need("prefix")
            if let why = checkPrefix(p, fileManager) { throw fail("--prefix: \(why)") }
            return p
        }
        func target() throws(UsageError) -> String { try need("target") }
        func wait() throws(UsageError) -> Wait {
            guard let w = take("wait") else { return .tree }
            guard let v = Wait(rawValue: w) else { throw fail("--wait must be tree or process") }
            return v
        }
        func result() throws(UsageError) -> String? {
            guard let r = take("result") else { return nil }
            if let why = checkAbsoluteFileTarget(r, fileManager) { throw fail("--result: \(why)") }
            return r
        }
        func argsChecked() throws(UsageError) -> [String] {
            if let why = GuestProcessRules.checkArgs(args) { throw fail("--arg: \(why)") }
            return args
        }
        let root = take("root")
        if let root, !root.hasPrefix("/") { throw fail("--root must be an absolute path") }
        var allowsArgs = false
        var allowsForce = false
        let command: Command
        switch name {
        case "hello": command = .hello
        case "targets": command = .targets
        case "check": command = .check(prefix: try prefix(), target: try target())
        case "launch":
            allowsArgs = true
            let p = try prefix(), t = try target()
            let program: Launch.Program
            switch (take("app-key"), take("path")) {
            case (let k?, nil):
                if let why = GuestProcessRules.checkAppKey(k) { throw fail("--app-key: \(why)") }
                program = .appKey(k)
            case (nil, let w?):
                if let why = GuestProcessRules.checkPath(w, requireExe: true) { throw fail("--path: \(why)") }
                program = .path(w)
            case (nil, nil): throw fail("launch needs --app-key or --path")
            default: throw fail("give --app-key or --path, not both")
            }
            let cwd = take("cwd")
            if let cwd, let why = GuestProcessRules.checkPath(cwd, requireExe: false) { throw fail("--cwd: \(why)") }
            command = .launch(Launch(prefix: p, target: t, program: program, cwd: cwd, args: try argsChecked(),
                                     wait: try wait(), result: try result()))
        case "play":
            allowsArgs = true
            let p = try prefix(), t = try target(), folder = try need("folder"), mount = try need("mount-at")
            if let why = checkGameFolder(folder) { throw fail("--folder: \(why)") }
            if let why = checkMountAt(mount) { throw fail("--mount-at: \(why)") }
            let m = mount.hasSuffix("\\") ? String(mount.dropLast()) : mount
            let deps: Play.Deps
            switch take("deps") { case nil, "auto": deps = .auto; case "none": deps = .none; default: throw fail("--deps must be auto or none") }
            guard let rawPath = take("path") else { throw fail("play needs --path") }
            let path = substituteGame(rawPath, mountAt: m)
            if let why = GuestProcessRules.checkPath(path, requireExe: true) { throw fail("--path: \(why)") }
            let cwd = take("cwd").map { substituteGame($0, mountAt: m) }
            if let cwd, let why = GuestProcessRules.checkPath(cwd, requireExe: false) { throw fail("--cwd: \(why)") }
            args = args.map { substituteGame($0, mountAt: m) }
            command = .launch(Launch(prefix: p, target: t, program: .path(path), cwd: cwd, args: try argsChecked(),
                                     wait: try wait(), result: try result(),
                                     play: Play(folder: URL(fileURLWithPath: folder).standardizedFileURL.path(percentEncoded: false), mountAt: m, deps: deps)))
        case "run-file":
            allowsArgs = true
            let p = try prefix(), t = try target(), f = try need("file")
            if let why = checkMacFile(f, fileManager) { throw fail("--file: \(why)") }
            command = .runFile(prefix: p, target: t, file: f, args: try argsChecked(), wait: try wait(), result: try result())
        case "tool":
            let p = try prefix(), t = try target(), n = try need("tool")
            guard let tool = Tool(rawValue: n) else {
                throw fail("--tool must be one of \(Tool.allCases.map(\.rawValue).joined(separator: ", "))")
            }
            command = .tool(prefix: p, target: t, tool: tool, result: try result())
        case "programs":
            let p = try prefix(), t = try target(), d = try need("icons")
            var dir: ObjCBool = false
            guard d.hasPrefix("/"), fileManager.fileExists(atPath: d, isDirectory: &dir), dir.boolValue else {
                throw fail("--icons must be an existing folder")
            }
            command = .programs(prefix: p, target: t, icons: d)
        case "stop":
            allowsForce = true
            command = .stop(prefix: try prefix(), target: try target(), force: force)
        case "running": command = .running(prefix: try prefix())
        case "channel":
            let p = try prefix(), t = try target(), n = try need("name")
            if let why = GuestChannels.checkName(n) { throw fail("--name: \(why)") }
            command = .channel(prefix: p, target: t, name: n)
        default: throw fail("unknown command \"\(clip(name))\"")
        }
        if let extra = options.keys.sorted().first(where: { !used.contains($0) }) {
            throw fail("\(name) takes no --\(extra)")
        }
        if !args.isEmpty && !allowsArgs { throw fail("\(name) takes no --arg") }
        if force && !allowsForce { throw fail("\(name) takes no --force") }
        return Invocation(command: command, root: root)
    }

    static func clip(_ s: String) -> String {
        String(s.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }.prefix(64).map(Character.init))
    }

    /// Text values: no NUL or other control characters, ≤ `limit` bytes.
    public static func checkText(_ s: String, limit: Int = maxValueBytes) -> String? {
        if s.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) { return "control character" }
        if s.utf8.count > limit { return "longer than \(limit) bytes" }
        return nil
    }

    /// An absolute Mac folder holding `finewine.json`.
    public static func checkPrefix(_ p: String, _ fm: FileManager) -> String? {
        guard p.hasPrefix("/") else { return "must be an absolute path" }
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: p, isDirectory: &dir), dir.boolValue else { return "no such folder" }
        guard fm.fileExists(atPath: (p as NSString).appendingPathComponent("finewine.json")) else { return "no finewine.json in it" }
        return nil
    }

    /// An absolute path whose folder exists and that is not itself a folder.
    public static func checkAbsoluteFileTarget(_ p: String, _ fm: FileManager) -> String? {
        guard p.hasPrefix("/"), !p.hasSuffix("/") else { return "must be an absolute file path" }
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: (p as NSString).deletingLastPathComponent, isDirectory: &dir), dir.boolValue else {
            return "its folder does not exist"
        }
        if fm.fileExists(atPath: p, isDirectory: &dir), dir.boolValue { return "is a folder" }
        return nil
    }

    /// `run-file`: a regular Mac file ending `.exe` or `.msi`, ≤ 4 GiB.
    public static func checkMacFile(_ p: String, _ fm: FileManager) -> String? {
        guard p.hasPrefix("/") else { return "must be an absolute path" }
        let lower = p.lowercased()
        guard lower.hasSuffix(".exe") || lower.hasSuffix(".msi") else { return "must be an .exe or .msi" }
        guard let a = try? fm.attributesOfItem(atPath: p), (a[.type] as? FileAttributeType) == .typeRegular else {
            return "not a regular file"
        }
        if let size = (a[.size] as? NSNumber)?.uint64Value, size > maxFileBytes { return "larger than 4 GiB" }
        return nil
    }

    // MARK: Outcome of a run command (§2A.5)

    public enum Failure: String, Sendable, Equatable, Codable {
        case runner, vm, refused, usage
    }

    public enum Outcome: Sendable, Equatable {
        /// `code` nil: started, but the exit code was not observed.
        case exited(code: UInt32?)
        /// Ended by stop/signal/quit; `forced`: the job had to be ended.
        case terminated(forced: Bool, code: UInt32?)
        case failed(Failure, String)

        /// The process exit status.
        public var status: Int32 {
            switch self {
            case .exited(let code?): return Int32(code & 0xFF)
            case .exited(nil): return 0
            case .terminated(let forced, _): return forced ? 137 : 143
            case .failed(.runner, _), .failed(.vm, _): return 125
            case .failed(.refused, _): return 126
            case .failed(.usage, _): return 127
            }
        }

        /// The last stderr line.
        public var finalLine: String {
            switch self {
            case .exited(let code?): return "seemless: exit \(code) (\(hex(code)))"
            case .exited(nil): return "seemless: exit unknown"
            case .terminated: return "seemless: terminated"
            case .failed(let f, let reason): return "seemless: failed \(f.rawValue): \(oneLine(reason))"
            }
        }
    }

    public static func hex(_ code: UInt32) -> String { String(format: "0x%08X", code) }

    static func oneLine(_ s: String) -> String {
        let t = s.unicodeScalars.map { CharacterSet.controlCharacters.contains($0) ? " " : String($0) }.joined()
        return String(t.trimmingCharacters(in: .whitespaces).prefix(500))
    }

    /// The `--result` file (§2A.5).
    public static func resultJSON(_ outcome: Outcome, pid: UInt32?, started: Date?, ended: Date, writes: (String, String?)? = nil) -> JSONValue {
        var v = resultJSONBase(outcome, pid: pid, started: started, ended: ended)
        if let writes, case .object(var o) = v {
            o["writes"] = .string(writes.0)
            o["writesReason"] = writes.1.map { .string(oneLine($0)) } ?? .null
            v = .object(o)
        }
        return v
    }

    static func resultJSONBase(_ outcome: Outcome, pid: UInt32?, started: Date?, ended: Date) -> JSONValue {
        let status: String, code: UInt32?, failure: JSONValue, reason: JSONValue
        switch outcome {
        case .exited(let c): (status, code, failure, reason) = ("exited", c, .null, .null)
        case .terminated(_, let c): (status, code, failure, reason) = ("terminated", c, .null, .null)
        case .failed(let f, let r): (status, code, failure, reason) = ("failed", nil, .string(f.rawValue), .string(oneLine(r)))
        }
        return .object([
            "protocol": .number(Double(protocolVersion)),
            "status": .string(status),
            "exitCode": code.map { .number(Double($0)) } ?? .null,
            "exitCodeHex": code.map { .string(hex($0)) } ?? .null,
            "pid": pid.map { .number(Double($0)) } ?? .null,
            "failure": failure,
            "reason": reason,
            "started": started.map { .string(iso($0)) } ?? .null,
            "ended": .string(iso(ended)),
        ])
    }

    public static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: d)
    }

    /// One JSON object and a newline (stdout of query commands; files).
    public static func encode(_ v: JSONValue) -> Data {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var d = (try? e.encode(v)) ?? Data("{}".utf8)
        d.append(0x0A)
        return d
    }

    /// Writes `data` to `path` atomically (temp file + rename), mode 0600.
    public static func writeAtomically(_ data: Data, to path: String) throws {
        let dir = (path as NSString).deletingLastPathComponent
        let tmp = (dir as NSString).appendingPathComponent(".\((path as NSString).lastPathComponent).\(getpid()).tmp")
        guard FileManager.default.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: tmp])
        }
        if rename(tmp, path) != 0 {
            let e = errno
            unlink(tmp)
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
    }

    // MARK: Query outputs (§2A.4)

    /// Additive features this runner has (§2A.9: `hello` lists them).
    public static let features = ["channel.v1", "play.v1"]

    public static func helloJSON(version: String) -> JSONValue {
        ["protocol": .number(Double(protocolVersion)), "runner": .string(runnerName), "version": .string(version),
         "features": .array(features.map { .string($0) })]
    }

    public struct Target: Sendable, Equatable {
        public enum State: String, Sendable { case stopped, starting, running, paused, unavailable }
        public var id: String
        public var name: String
        public var state: State
        public var note: String?
        public init(id: String, name: String, state: State, note: String? = nil) {
            self.id = id; self.name = name; self.state = state; self.note = note
        }
    }

    public static func targetsJSON(_ targets: [Target]) -> JSONValue {
        .object(["targets": .array(targets.map {
            .object(["id": .string($0.id), "name": .string($0.name), "state": .string($0.state.rawValue),
                     "note": $0.note.map { .string($0) } ?? .null])
        })])
    }

    public static func checkJSON(reason: String?) -> JSONValue {
        guard let reason else { return ["ok": true] }
        return ["ok": false, "reason": .string(oneLine(reason))]
    }

    public struct Program: Sendable, Equatable {
        public var key: String
        public var name: String
        public var path: String
        public var store: Bool
        /// File name in the icons folder, or nil.
        public var icon: String?
        public init(key: String, name: String, path: String, store: Bool, icon: String?) {
            self.key = key; self.name = name; self.path = path; self.store = store; self.icon = icon
        }
    }

    public static func programsJSON(_ programs: [Program]) -> JSONValue {
        .object(["programs": .array(programs.map {
            .object(["key": .string($0.key), "name": .string($0.name), "path": .string($0.path),
                     "source": .string($0.store ? "store" : "start_menu"), "icon": $0.icon.map { .string($0) } ?? .null])
        })])
    }

    public struct Running: Sendable, Equatable, Codable {
        public var launch: String
        public var name: String
        public var pid: UInt32?
        public init(launch: String, name: String, pid: UInt32?) { self.launch = launch; self.name = name; self.pid = pid }
    }

    public static func runningJSON(_ r: [Running]) -> JSONValue {
        .object(["running": .array(r.map {
            .object(["launch": .string($0.launch), "name": .string($0.name), "pid": $0.pid.map { .number(Double($0)) } ?? .null])
        })])
    }

    public static func stoppedJSON(_ n: Int) -> JSONValue { ["stopped": .number(Double(n))] }

    public static func channelJSON(_ c: GuestChannels.Channel) -> JSONValue {
        ["socket": .string(c.socket), "port": .string(c.port)]
    }
}
