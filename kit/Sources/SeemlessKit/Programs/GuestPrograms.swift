import Foundation

/// A Windows program installed in the guest, as the agent lists it
/// (`ListApps` → `AppList`, apps.v1, agent 0.0.13; docs/06 "Apps and shell").
/// Only values that passed `GuestPrograms.validate` are ever built.
public struct GuestProgram: Sendable, Hashable, Identifiable {
    /// The agent's id for it (`app_key`): opaque, only sent back in `Launch`.
    public var key: String
    public var name: String
    /// The shortcut's target, when the agent knows it (may be empty).
    public var exe: String
    /// For `GetIcon` (0: none).
    public var iconID: UInt64
    /// A packaged (Store) app.
    public var isStoreApp: Bool

    public var id: String { key }

    public init(key: String, name: String, exe: String = "", iconID: UInt64 = 0, isStoreApp: Bool = false) {
        self.key = key
        self.name = name
        self.exe = exe
        self.iconID = iconID
        self.isStoreApp = isStoreApp
    }
}

/// The program list and launching, with the host-side checks (docs/06
/// "Host-side validation rules": the guest is untrusted).
public enum GuestPrograms {
    /// Programs kept at most; the agent sends at most 1000.
    public static let maxCount = 1000
    /// Longest name and key in UTF-8 bytes (the agent's own limits).
    public static let maxNameBytes = 256
    public static let maxKeyBytes = 1024
    /// The icon size the grid asks for (the agent's largest inline size).
    public static let iconSize: UInt32 = 256

    /// Characters dropped from names: they would reorder or hide text
    /// around them (bidi overrides and isolates, zero-width and BOM).
    static let hidden: Set<Unicode.Scalar> = Set(
        [0x200B, 0x200C, 0x200D, 0x200E, 0x200F, 0x202A, 0x202B, 0x202C, 0x202D, 0x202E,
         0x2066, 0x2067, 0x2068, 0x2069, 0xFEFF].compactMap(Unicode.Scalar.init))

    /// A display name as the agent sent it, cleaned; nil when unusable.
    public static func cleanName(_ raw: String) -> String? {
        guard raw.utf8.count <= maxNameBytes else { return nil }
        var scalars = String.UnicodeScalarView()
        for s in raw.unicodeScalars where !hidden.contains(s) {
            if s.properties.generalCategory == .control { return nil }
            scalars.append(s)
        }
        let name = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    static func validKey(_ key: String) -> Bool {
        !key.isEmpty && key.utf8.count <= maxKeyBytes && key == key.trimmingCharacters(in: .whitespaces)
            && !key.unicodeScalars.contains { $0.properties.generalCategory == .control }
    }

    /// The programs to show from an `AppList`: valid entries, one per key,
    /// at most `maxCount`, sorted by name as Finder sorts. `rejected` counts
    /// the entries dropped.
    public static func validate(_ list: Seemless_V1_AppList) -> (programs: [GuestProgram], rejected: Int) {
        var seen = Set<String>()
        var out: [GuestProgram] = []
        var rejected = 0
        for app in list.apps {
            guard out.count < maxCount, validKey(app.appKey), let name = cleanName(app.name),
                  seen.insert(app.appKey.lowercased()).inserted else { rejected += 1; continue }
            let exe = app.exe.utf8.count <= maxKeyBytes && validKey(app.exe) ? app.exe : ""
            out.append(GuestProgram(key: app.appKey, name: name, exe: exe, iconID: app.iconID, isStoreApp: app.source == .uwp))
        }
        out.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return (out, rejected)
    }

    /// Programs whose name contains every word of `query` (case and
    /// diacritics ignored); all of them for an empty query.
    public static func filter(_ programs: [GuestProgram], query: String) -> [GuestProgram] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return programs }
        return programs.filter { p in
            words.allSatisfy { p.name.range(of: $0, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
        }
    }

    // MARK: Requests

    /// `ListApps`, validated. The agent remembers this list: only its keys
    /// may be launched, and its icon ids fetched.
    public static func list(_ client: AgentClient, timeout: Duration = .seconds(15)) async throws -> (programs: [GuestProgram], rejected: Int) {
        let reply = try await client.request(.listApps(Seemless_V1_ListApps()), timeout: timeout)
        guard case .appList(let list)? = reply.body else {
            throw AgentError.unexpectedReply(expected: "AppList", got: reply.bodyName)
        }
        return validate(list)
    }

    /// The program's icon as a checked PNG (`AppHostIcon.decode`).
    public static func iconPNG(_ client: AgentClient, iconID: UInt64, size: UInt32 = iconSize,
                               timeout: Duration = .seconds(5)) async throws -> Data {
        let reply = try await client.request(.getIcon(.with { $0.iconID = iconID; $0.size = size }), timeout: timeout)
        guard case .iconImage(let icon)? = reply.body, icon.iconID == iconID else {
            throw AgentError.unexpectedReply(expected: "IconImage", got: reply.bodyName)
        }
        _ = try AppHostIcon.decode(png: icon.png)
        return icon.png
    }

    /// Starts a listed program (`Launch { app_key }`). Its window arrives
    /// in the window feed; in Zen it becomes its own Mac app.
    public static func launch(_ client: AgentClient, key: String, timeout: Duration = .seconds(10)) async throws {
        guard validKey(key) else { throw AgentError.remote(.invalid, "not a program key") }
        let reply = try await client.request(.launch(.with { $0.appKey = key }), timeout: timeout)
        guard case .ack? = reply.body else { throw AgentError.unexpectedReply(expected: "Ack", got: reply.bodyName) }
    }
}

/// Program icons per VM on disk (`<vm>/program-icons/<icon id>.png`), so
/// the grid draws at once on the next visit. Only PNGs that passed
/// `AppHostIcon.decode` are written; reads are checked again.
public struct GuestProgramIconCache: Sendable {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public init(vm files: VMFiles) { self.init(directory: files.directory.appending(path: "program-icons")) }

    public func url(_ iconID: UInt64) -> URL {
        directory.appending(path: String(format: "%016llx.png", iconID))
    }

    public func load(_ iconID: UInt64) -> Data? {
        guard iconID != 0, let data = try? Data(contentsOf: url(iconID)),
              (try? AppHostIcon.decode(png: data)) != nil else { return nil }
        return data
    }

    public func store(_ png: Data, for iconID: UInt64) throws {
        guard iconID != 0 else { return }
        _ = try AppHostIcon.decode(png: png)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: url(iconID), options: .atomic)
    }

    /// Removes icons no listed program uses any more.
    public func prune(keeping ids: Set<UInt64>) {
        let keep = Set(ids.map { url($0).lastPathComponent })
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
        for name in names where name.hasSuffix(".png") && !keep.contains(name) {
            try? FileManager.default.removeItem(at: directory.appending(path: name))
        }
    }
}
