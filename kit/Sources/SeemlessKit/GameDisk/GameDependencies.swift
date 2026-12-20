import Foundation

/// A game's dependencies as Steam declares them (runner contract §2A.11
/// `--deps auto`): `installscript*.vdf` (or `<appid>_install.vdf`) in the game folder and under
/// `_CommonRedist`, "Run Process" entries (vcredist, DirectX, .NET, …).
/// The files come from the Mac game folder and are read as untrusted text:
/// only installers inside the folder (`%INSTALLDIR%\…`, no `..`, no links)
/// are taken, and they run from the game disk through the guest service.
public struct GameDependency: Sendable, Equatable, Codable {
    public var name: String
    /// Record key: Steam's HasRunKey, else the installer's path and arguments.
    public var key: String
    public var steps: [Step]
    public struct Step: Sendable, Equatable, Codable {
        /// Path below the game folder, as components.
        public var relative: [String]
        public var commandLine: String
    }
}

public enum GameDependencies {
    /// Exit codes that mean installed: done, done (reboot later), newer
    /// version already there.
    public static let success: Set<UInt32> = [0, 1638, 1641, 3010]
    static let maxScriptBytes = 1 << 20
    static let maxScripts = 64

    // MARK: KeyValues (Valve's text format)

    public indirect enum KV: Equatable { case string(String), object([(String, KV)])
        public static func == (a: KV, b: KV) -> Bool {
            switch (a, b) {
            case (.string(let x), .string(let y)): return x == y
            case (.object(let x), .object(let y)): return x.count == y.count && zip(x, y).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
            default: return false
            }
        }
        func children(_ key: String) -> [KV] {
            guard case .object(let o) = self else { return [] }
            return o.filter { $0.0.caseInsensitiveCompare(key) == .orderedSame }.map(\.1)
        }
        func string(_ key: String) -> String? {
            for c in children(key) { if case .string(let s) = c { return s } }
            return nil
        }
    }

    /// Parses KeyValues text; nil when malformed. Depth ≤ 16.
    public static func parse(_ text: String) -> KV? {
        var tokens: [String?] = []          // nil = "{", "\u{0}" never appears; "}" marked separately
        var closes = Set<Int>()
        var it = Array(text.unicodeScalars)[...]
        while let c = it.first {
            if CharacterSet.whitespacesAndNewlines.contains(c) { it = it.dropFirst(); continue }
            if c == "/", it.dropFirst().first == "/" { while let d = it.first, d != "\n" { it = it.dropFirst() }; continue }
            if c == "[" { while let d = it.first, d != "]" { it = it.dropFirst() }; it = it.dropFirst(); continue }  // [$WIN32] conditions
            if c == "{" { tokens.append(nil); it = it.dropFirst(); continue }
            if c == "}" { closes.insert(tokens.count); tokens.append(nil); it = it.dropFirst(); continue }
            var s = String.UnicodeScalarView()
            if c == "\"" {
                it = it.dropFirst()
                var closed = false
                while let d = it.first {
                    it = it.dropFirst()
                    if d == "\"" { closed = true; break }
                    if d == "\\", let e = it.first {
                        it = it.dropFirst()
                        switch e { case "n": s.append("\n"); case "t": s.append("\t"); case "\\": s.append("\\"); case "\"": s.append("\""); default: s.append("\\"); s.append(e) }
                    } else { s.append(d) }
                }
                if !closed { return nil }
            } else {
                while let d = it.first, !CharacterSet.whitespacesAndNewlines.contains(d), d != "{", d != "}", d != "\"" { s.append(d); it = it.dropFirst() }
            }
            tokens.append(String(s))
            if tokens.count > 200_000 { return nil }
        }
        var i = 0
        func object(depth: Int) -> [(String, KV)]? {
            guard depth <= 16 else { return nil }
            var out: [(String, KV)] = []
            while i < tokens.count {
                if tokens[i] == nil && closes.contains(i) { return out }
                guard let key = tokens[i] else { return nil }
                i += 1
                guard i < tokens.count else { return nil }
                if let v = tokens[i] { out.append((key, .string(v))); i += 1; continue }
                guard !closes.contains(i) else { return nil }
                i += 1
                guard let o = object(depth: depth + 1), i < tokens.count, closes.contains(i) else { return nil }
                i += 1
                out.append((key, .object(o)))
            }
            return depth == 0 ? out : nil
        }
        guard let o = object(depth: 0), i == tokens.count else { return nil }
        return .object(o)
    }

    // MARK: Finding them

    /// Every dependency the game folder declares, in script order, without
    /// duplicates (by key). `problems`: entries left out, and why.
    public static func find(in folder: URL) -> (deps: [GameDependency], problems: [String]) {
        var scripts: [URL] = []
        func scan(_ dir: URL, depth: Int, top: Bool) {
            guard depth <= 4, scripts.count < maxScripts,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)) else { return }
            for n in names.sorted() {
                let u = dir.appending(path: n)
                var st = stat()
                guard lstat(u.path(percentEncoded: false), &st) == 0 else { continue }
                let lower = n.lowercased()
                if st.st_mode & S_IFMT == S_IFREG, isInstallScript(lower, top: top) { scripts.append(u) }
                else if st.st_mode & S_IFMT == S_IFDIR, !top || lower == "_commonredist" { scan(u, depth: depth + 1, top: false) }
            }
        }
        scan(folder, depth: 0, top: true)
        var deps: [GameDependency] = [], problems: [String] = [], keys = Set<String>()
        for s in scripts {
            let rel = s.path(percentEncoded: false).dropFirst(folder.path(percentEncoded: false).count)
            guard let data = FileManager.default.contents(atPath: s.path(percentEncoded: false)), data.count <= maxScriptBytes,
                  let kv = parse(String(decoding: data, as: UTF8.self)) else { problems.append("\(rel): not a readable install script"); continue }
            for script in kv.children("InstallScript") {
                for run in script.children("Run Process") {
                    guard case .object(let entries) = run else { continue }
                    for (name, entry) in entries {
                        if let os = entry.children("Requirement_OS").first, os.string("Is64BitWindows") == "0" { continue }
                        var steps: [GameDependency.Step] = []
                        var bad: String?
                        for n in 1...16 {
                            guard let p = entry.string("process \(n)") else { break }
                            switch installer(p, in: folder) {
                            case .success(let r): steps.append(.init(relative: r, commandLine: entry.string("command \(n)") ?? ""))
                            case .failure(let why): bad = why.text
                            }
                        }
                        if let bad { problems.append("\(name): \(bad)"); continue }
                        guard !steps.isEmpty else { continue }
                        if steps.contains(where: { $0.commandLine.utf8.count > 4096 || $0.commandLine.contains("\0") }) { problems.append("\(name): bad command line"); continue }
                        if steps.contains(where: { isBatch($0.relative.last?.lowercased() ?? "") && $0.commandLine.contains(where: batchMetacharacters.contains) }) {
                            problems.append("\(name): batch installer arguments have cmd.exe metacharacters"); continue
                        }
                        // Steam counts runs per HasRunKey; entries sharing one key with a
                        // different MinimumHasRunValue are separate (R6 Siege: Ubisoft
                        // Connect and Ubisoft Anti-Cheat share the app's key).
                        let key = entry.string("HasRunKey").map { "run:" + $0.lowercased() + (entry.string("MinimumHasRunValue").map { "#" + $0 } ?? "") }
                            ?? "file:" + steps.map { $0.relative.joined(separator: "\\").lowercased() + " " + $0.commandLine }.joined(separator: ";")
                        guard keys.insert(key).inserted else { continue }
                        deps.append(GameDependency(name: String(name.prefix(100)), key: key, steps: steps))
                    }
                }
            }
        }
        return (deps, problems)
    }

    /// `installscript*.vdf` anywhere scanned, or Steam's `<appid>_install.vdf`
    /// in the game folder itself (Rainbow Six Siege: `359550_install.vdf`).
    static func isInstallScript(_ lower: String, top: Bool) -> Bool {
        guard lower.hasSuffix(".vdf") else { return false }
        if lower.hasPrefix("installscript") { return true }
        guard top, lower.hasSuffix("_install.vdf") else { return false }
        let id = lower.dropLast("_install.vdf".count)
        return !id.isEmpty && id.count <= 10 && id.allSatisfy(\.isASCII) && id.allSatisfy(\.isNumber)
    }

    /// `.bat`/`.cmd`: the guest service runs it through cmd.exe (Easy Anti-Cheat's `install.bat`).
    static func isBatch(_ lowerName: String) -> Bool { lowerName.hasSuffix(".bat") || lowerName.hasSuffix(".cmd") }

    /// A batch installer's arguments may not hold cmd.exe's metacharacters
    /// (the guest service refuses them rather than escaping them).
    static let batchMetacharacters: Set<Character> = ["&", "|", "<", ">", "^", "%", "!", "(", ")", "\"", "\n", "\r"]

    /// `%INSTALLDIR%\a\b.exe` → ["a", "b.exe"], an existing regular file
    /// below the folder (no links on the way) that the game disk shows.
    static func installer(_ p: String, in folder: URL) -> Result<[String], DepProblem> {
        let lower = p.lowercased()
        guard lower.hasPrefix("%installdir%") else { return .failure(DepProblem(text: "installer outside the game folder: \(p.prefix(200))")) }
        let parts = p.dropFirst("%installdir%".count).split(whereSeparator: { $0 == "\\" || $0 == "/" }).map(String.init)
        guard !parts.isEmpty, parts.allSatisfy({ ExFAT.checkName($0) == nil }) else { return .failure(DepProblem(text: "bad installer path \(p.prefix(200))")) }
        guard let last = parts.last?.lowercased(), last.hasSuffix(".exe") || last.hasSuffix(".msi") || isBatch(last) else {
            return .failure(DepProblem(text: "installer isn't an .exe, .msi, .bat or .cmd: \(p.prefix(200))"))
        }
        // cmd.exe expands these even inside quotes: the guest service refuses them too.
        if isBatch(last), parts.contains(where: { $0.contains(where: { "%!^".contains($0) }) }) {
            return .failure(DepProblem(text: "batch installer path has %, ! or ^: \(p.prefix(200))"))
        }
        var path = folder.path(percentEncoded: false)
        for (i, c) in parts.enumerated() {
            path = (path as NSString).appendingPathComponent(c)
            var st = stat()
            guard lstat(path, &st) == 0 else { return .failure(DepProblem(text: "installer missing: \(parts.joined(separator: "\\"))")) }
            let want = i == parts.count - 1 ? S_IFREG : S_IFDIR
            guard st.st_mode & S_IFMT == want else { return .failure(DepProblem(text: "installer path has a link or isn't a file: \(parts.joined(separator: "\\"))")) }
        }
        return .success(parts)
    }

    // MARK: Per-VM record

    public struct Record: Codable, Sendable { public var installed: [String: Entry] = [:]
        public struct Entry: Codable, Sendable { public var name: String; public var date: Date; public var exitCode: UInt32 } }

    public static func recordURL(vmDirectory: URL) -> URL { vmDirectory.appending(path: "game-dependencies.json") }

    public static func load(vmDirectory: URL) -> Record {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
        return (try? d.decode(Record.self, from: Data(contentsOf: recordURL(vmDirectory: vmDirectory)))) ?? Record()
    }

    public static func save(_ r: Record, vmDirectory: URL) throws {
        let e = JSONEncoder(); e.outputFormatting = [.prettyPrinted, .sortedKeys]; e.dateEncodingStrategy = .iso8601
        try e.encode(r).write(to: recordURL(vmDirectory: vmDirectory), options: .atomic)
    }
}

struct DepProblem: Error { var text: String }
