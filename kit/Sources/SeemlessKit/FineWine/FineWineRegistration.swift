import Foundation

/// Registers Seemless as a FineWine runner (contract §2A.1; WP6.9): writes,
/// removes and checks `<FineWine data>/Runtimes/seemless/runtime.json`, and
/// reads (never writes) prefixes' `finewine.json` to see which use it.
/// Nothing else of FineWine's is touched, and nothing of Steam's (FineWine's
/// Steam tool only takes runtimes with a Steam bridge; this has none).
public struct FineWineRegistration: Sendable {
    public static let runtimeID = "seemless"
    public static let runtimeName = "Seemless VM"
    /// Inside Seemless.app.
    public static let runnerPath = "Contents/Helpers/seemless-finewine-runner"

    /// FineWine's data folder (default `~/Library/Application Support/FineWine`).
    public var root: URL

    public init(root: URL) { self.root = root }

    public static var defaultRoot: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "FineWine", directoryHint: .isDirectory)
    }

    public var runtimeFolder: URL { root.appending(path: "Runtimes/\(Self.runtimeID)", directoryHint: .isDirectory) }
    public var runtimeFile: URL { runtimeFolder.appending(path: "runtime.json") }
    public var prefixesFolder: URL { root.appending(path: "Prefixes", directoryHint: .isDirectory) }

    public enum Failure: Error, Equatable, CustomStringConvertible {
        case noFineWine(String)
        case notAnApp(String)
        case noRunner(String)
        case inUse([String])
        case foreign(String)
        case io(String)

        public var description: String {
            switch self {
            case .noFineWine(let p): return "no FineWine data folder at \(p) (start FineWine once, or pass --finewine-root)"
            case .notAnApp(let p): return "\(p) is not a Seemless.app bundle"
            case .noRunner(let p): return "\(p) has no executable runner (\(FineWineRegistration.runnerPath)); rebuild the app"
            case .inUse(let prefixes): return "prefixes use the Seemless runner: \(prefixes.joined(separator: ", ")) (pass --force to unregister anyway; FineWine then falls back to its built-in Wine runtime for them, which cannot run programs installed in the VM)"
            case .foreign(let p): return "\(p) holds files that Seemless did not write; not touching it"
            case .io(let m): return m
            }
        }
    }

    /// `runtime.json` for an app bundle (§2A.1).
    public static func manifest(app: URL, version: String) -> JSONValue {
        .object([
            "formatVersion": 3,
            "kind": "runner",
            "id": .string(runtimeID),
            "name": .string(runtimeName),
            "version": .string(version),
            "root": .string(app.standardizedFileURL.path(percentEncoded: false).trimmingSuffix("/")),
            "runner": .string(runnerPath),
            "runnerProtocol": .number(Double(RunnerContract.protocolVersion)),
        ])
    }

    /// Writes the description pointing at `app`, atomically. Returns whether
    /// the file changed.
    @discardableResult
    public func install(app: URL, version: String = Seemless.version, fileManager fm: FileManager = .default) throws(Failure) -> Bool {
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: root.path(percentEncoded: false), isDirectory: &dir), dir.boolValue else {
            throw .noFineWine(root.path(percentEncoded: false))
        }
        let appPath = app.standardizedFileURL.path(percentEncoded: false)
        guard appPath.hasSuffix(".app") || appPath.hasSuffix(".app/"), fm.fileExists(atPath: appPath, isDirectory: &dir), dir.boolValue else {
            throw .notAnApp(appPath)
        }
        let runner = app.appending(path: Self.runnerPath).path(percentEncoded: false)
        guard fm.isExecutableFile(atPath: runner) else { throw .noRunner(appPath) }
        let folder = runtimeFolder.path(percentEncoded: false)
        if let extra = try? fm.contentsOfDirectory(atPath: folder).filter({ $0 != "runtime.json" && !$0.hasPrefix(".runtime.json.") }), !extra.isEmpty {
            throw .foreign(folder)
        }
        let data = RunnerContract.encode(Self.manifest(app: app, version: version))
        if fm.contents(atPath: runtimeFile.path(percentEncoded: false)) == data { return false }
        do {
            try fm.createDirectory(at: runtimeFolder, withIntermediateDirectories: true)
            try RunnerContract.writeAtomically(data, to: runtimeFile.path(percentEncoded: false))
            // Readable by FineWine (same user); 0644 like FineWine's own.
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: runtimeFile.path(percentEncoded: false))
        } catch {
            throw .io("cannot write \(runtimeFile.path(percentEncoded: false)): \(error.localizedDescription)")
        }
        return true
    }

    /// Removes the description (and its folder, if empty). Refuses while a
    /// prefix names the runtime, unless `force`.
    @discardableResult
    public func uninstall(force: Bool = false, fileManager fm: FileManager = .default) throws(Failure) -> Bool {
        let users = prefixesUsingRunner(fileManager: fm)
        if !users.isEmpty && !force { throw .inUse(users.map(\.name)) }
        let file = runtimeFile.path(percentEncoded: false)
        guard fm.fileExists(atPath: file) else { return false }
        guard Self.isOurs(fm.contents(atPath: file)) else { throw .foreign(file) }
        do {
            try fm.removeItem(atPath: file)
            if (try? fm.contentsOfDirectory(atPath: runtimeFolder.path(percentEncoded: false)))?.isEmpty == true {
                try fm.removeItem(at: runtimeFolder)
            }
        } catch {
            throw .io("cannot remove \(file): \(error.localizedDescription)")
        }
        return true
    }

    /// The app bundle the runtime file names, if it is ours.
    public func registeredApp(fileManager fm: FileManager = .default) -> URL? {
        let data = fm.contents(atPath: runtimeFile.path(percentEncoded: false))
        guard Self.isOurs(data), let data, let v = try? JSONDecoder().decode(JSONValue.self, from: data),
              let root = v["root"]?.stringValue, root.hasPrefix("/") else { return nil }
        return URL(filePath: root, directoryHint: .isDirectory)
    }

    static func isOurs(_ data: Data?) -> Bool {
        guard let data, let v = try? JSONDecoder().decode(JSONValue.self, from: data) else { return false }
        return v["id"]?.stringValue == runtimeID && v["kind"]?.stringValue == "runner"
    }

    public struct Status: Sendable, Equatable {
        public enum State: Sendable, Equatable {
            case noFineWine
            case notRegistered
            /// Registered for this app.
            case registered
            /// Registered, but for another app path (or an unreadable file).
            case stale(String)
        }
        public var state: State
        public var file: String
        public var prefixes: [PrefixUse]

        public var line: String {
            switch state {
            case .noFineWine: return "FineWine not found"
            case .notRegistered: return "Not registered"
            case .registered: return prefixes.isEmpty ? "Registered" : "Registered, used by \(prefixes.count) prefix\(prefixes.count == 1 ? "" : "es")"
            case .stale(let why): return "Registered for another copy of Seemless (\(why))"
            }
        }
    }

    public struct PrefixUse: Sendable, Equatable {
        public var name: String
        public var path: String
        public var target: String?
    }

    public func status(app: URL?, fileManager fm: FileManager = .default) -> Status {
        let file = runtimeFile.path(percentEncoded: false)
        var dir: ObjCBool = false
        guard fm.fileExists(atPath: root.path(percentEncoded: false), isDirectory: &dir), dir.boolValue else {
            return Status(state: .noFineWine, file: file, prefixes: [])
        }
        let users = prefixesUsingRunner(fileManager: fm)
        guard let data = fm.contents(atPath: file) else { return Status(state: .notRegistered, file: file, prefixes: users) }
        guard let v = try? JSONDecoder().decode(JSONValue.self, from: data), Self.isOurs(data) else {
            return Status(state: .stale("unreadable runtime.json"), file: file, prefixes: users)
        }
        if let app, v != Self.manifest(app: app, version: v["version"]?.stringValue ?? "") {
            return Status(state: .stale("root \(v["root"]?.stringValue ?? "?")"), file: file, prefixes: users)
        }
        return Status(state: .registered, file: file, prefixes: users)
    }

    /// Prefixes in FineWine's default Prefixes folder whose `finewine.json`
    /// names `runtimeID: "seemless"` (read only; other prefix locations are
    /// FineWine's and not scanned).
    public func prefixesUsingRunner(fileManager fm: FileManager = .default) -> [PrefixUse] {
        guard let names = try? fm.contentsOfDirectory(atPath: prefixesFolder.path(percentEncoded: false)) else { return [] }
        var out: [PrefixUse] = []
        for name in names.sorted() {
            let dir = prefixesFolder.appending(path: name, directoryHint: .isDirectory)
            let meta = dir.appending(path: "finewine.json").path(percentEncoded: false)
            guard let attrs = try? fm.attributesOfItem(atPath: meta), (attrs[.size] as? NSNumber)?.intValue ?? .max < 1 << 20,
                  let data = fm.contents(atPath: meta),
                  let v = try? JSONDecoder().decode(JSONValue.self, from: data),
                  v["runtimeID"]?.stringValue == Self.runtimeID else { continue }
            let display = v["name"]?.stringValue.flatMap { RunnerContract.checkText($0, limit: 256) == nil ? $0 : nil } ?? name
            out.append(PrefixUse(name: display, path: dir.path(percentEncoded: false), target: v["runnerTarget"]?.stringValue))
        }
        return out
    }
}

extension String {
    func trimmingSuffix(_ s: String) -> String {
        hasSuffix(s) && count > s.count ? String(dropLast(s.count)) : self
    }
}
