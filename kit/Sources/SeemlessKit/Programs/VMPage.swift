import Foundation

// The VM page's view tabs and header chips (owner, 2026-12-14: "make the
// tabs for the views in the VMs to be setup similar to that of the FineWine
// app"; docs/05 "Programs view"). Logic only; the app draws it.

/// The views of a VM's page, switched by one segmented group in the toolbar.
public enum VMPageTab: String, Codable, Sendable, CaseIterable, Identifiable {
    case programs, settings, info
    /// Boot status, Windows' event log and a PowerShell terminal
    /// (owner, 2026-12-19; docs/05 "Log/Terminal page").
    case log

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .programs: return "Programs"
        case .settings: return "Settings"
        case .info: return "Info"
        case .log: return "Log and Terminal"
        }
    }

    /// SF Symbol for the toolbar segment.
    public var symbol: String {
        switch self {
        case .programs: return "square.grid.2x2"
        case .settings: return "slider.horizontal.3"
        case .info: return "info.circle"
        case .log: return "terminal"
        }
    }

    /// Only Programs has the toolbar search and the filter menu.
    public var searches: Bool { self == .programs }
}

/// Per-VM page settings (`vms/<name>/page.json`, like `display.json`): the
/// tab last shown. Unknown values fall back to Programs.
public struct VMPagePreferences: Codable, Sendable, Equatable {
    public var tab: VMPageTab = .programs
    /// The Log view's severity filter (each level shows itself and more severe).
    public var logSeverity: LogSeverity = .information
    /// Windows channels the Log view asks for (`GuestEventLog.channels`).
    public var logChannels: [String] = GuestEventLog.defaultChannels

    public init(tab: VMPageTab = .programs) { self.tab = tab }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tab = (try? c.decode(VMPageTab.self, forKey: .tab)) ?? .programs
        logSeverity = (try? c.decode(LogSeverity.self, forKey: .logSeverity)) ?? .information
        let channels = ((try? c.decode([String].self, forKey: .logChannels)) ?? GuestEventLog.defaultChannels)
            .filter { GuestEventLog.channels.contains($0) }
        logChannels = channels.isEmpty ? GuestEventLog.defaultChannels : Array(Set(channels)).sorted { a, b in
            (GuestEventLog.channels.firstIndex(of: a) ?? 9) < (GuestEventLog.channels.firstIndex(of: b) ?? 9)
        }
    }

    public static func file(for files: VMFiles) -> URL { files.directory.appending(path: "page.json") }

    public static func load(_ files: VMFiles) -> VMPagePreferences {
        guard let data = try? Data(contentsOf: file(for: files)),
              let p = try? JSONDecoder().decode(VMPagePreferences.self, from: data) else { return VMPagePreferences() }
        return p
    }

    public func save(_ files: VMFiles) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: Self.file(for: files), options: .atomic)
    }
}

/// One capsule in the row under the VM's name.
public struct VMChip: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable { case state, windows, agent, disk, graphics, quarantine, tools }
    public enum Tint: Sendable { case neutral, green, yellow, orange, red }

    public var kind: Kind
    public var text: String
    public var symbol: String
    public var tint: Tint
    /// Tooltip.
    public var help: String

    public var id: Kind { kind }

    public init(_ kind: Kind, _ text: String, symbol: String, tint: Tint = .neutral, help: String = "") {
        self.kind = kind
        self.text = text
        self.symbol = symbol
        self.tint = tint
        self.help = help.isEmpty ? text : help
    }
}

/// What the header knows about a VM, from its config, files and agent.
public struct VMChipFacts: Sendable, Equatable {
    public var state: VMProcess.State
    public var inZen = false
    /// `image-build.json`'s edition, e.g. "Windows 11 Pro".
    public var edition: String?
    /// The guest's `GuestInfo.os_build` (live), else the image's build.
    public var osBuild: String?
    /// The agent's version as it reports it, e.g. "0.0.18 (fcc6280004e3+dirty)".
    public var agentVersion: String?
    /// Bytes the disk image takes on the Mac.
    public var diskBytes: Int64?
    public var graphics: String?
    public var quarantined = false
    /// The Seemless tools install line, while there is one.
    public var tools: (line: String, running: Bool, failed: Bool)?

    public init(state: VMProcess.State) { self.state = state }

    public static func == (a: Self, b: Self) -> Bool {
        a.state == b.state && a.inZen == b.inZen && a.edition == b.edition && a.osBuild == b.osBuild
            && a.agentVersion == b.agentVersion && a.diskBytes == b.diskBytes && a.graphics == b.graphics
            && a.quarantined == b.quarantined && a.tools?.line == b.tools?.line
            && a.tools?.running == b.tools?.running && a.tools?.failed == b.tools?.failed
    }
}

public enum VMChips {
    /// The chips, in order: state, Windows, agent, disk, graphics, then
    /// quarantine and the tools install notice when they apply.
    public static func make(_ f: VMChipFacts) -> [VMChip] {
        var chips: [VMChip] = []
        chips.append(stateChip(f.state, inZen: f.inZen))
        if let windows = windowsText(edition: f.edition, build: f.osBuild) {
            chips.append(VMChip(.windows, windows, symbol: "pc",
                                help: [f.edition, f.osBuild.map { "build \($0)" }].compactMap { $0 }.joined(separator: ", ")))
        }
        if let agent = agentText(f.agentVersion) {
            chips.append(VMChip(.agent, agent, symbol: "cpu", help: "Seemless guest agent \(f.agentVersion ?? "")"))
        }
        if let bytes = f.diskBytes, bytes > 0 {
            chips.append(VMChip(.disk, diskText(bytes), symbol: "internaldrive", help: "Disk space used on this Mac"))
        }
        if let g = f.graphics, !g.isEmpty {
            chips.append(VMChip(.graphics, g, symbol: "gamecontroller", help: "Direct3D backend"))
        }
        if f.quarantined {
            chips.append(VMChip(.quarantine, "Quarantined", symbol: "lock.shield", tint: .orange,
                                help: "Only the connections switched on in Settings reach your Mac."))
        }
        if let t = f.tools {
            let text = t.running ? "Installing tools…" : t.failed ? "Tools install failed" : "Tools installed"
            chips.append(VMChip(.tools, text, symbol: t.failed ? "exclamationmark.triangle" : "shippingbox",
                                tint: t.failed ? .red : t.running ? .orange : .green, help: t.line))
        }
        return chips
    }

    static func stateChip(_ state: VMProcess.State, inZen: Bool) -> VMChip {
        let (text, tint): (String, VMChip.Tint) = switch state {
        case .stopped: ("Stopped", .neutral)
        case .starting: ("Starting", .orange)
        case .running: ("Running", .green)
        case .paused: ("Paused", .yellow)
        case .stopping: ("Shutting Down", .orange)
        case .crashed: ("Stopped Unexpectedly", .red)
        }
        var help = text
        if case .crashed(let why) = state, !why.isEmpty { help = why }
        return VMChip(.state, inZen && state == .running ? "\(text) · Zen" : text, symbol: "circle.fill", tint: tint, help: help)
    }

    /// "Windows 11 Pro · 26300": the edition, then the build number (the
    /// third part of "10.0.26300.9457"). Guest text is bounded and checked.
    public static func windowsText(edition: String?, build: String?) -> String? {
        let edition = edition.flatMap(clean)
        let number = build.flatMap(clean).flatMap { b -> String? in
            let parts = b.split(separator: ".")
            let n = parts.count >= 3 ? parts[2] : parts.first ?? ""
            return !n.isEmpty && n.allSatisfy(\.isASCII) && n.allSatisfy(\.isNumber) ? String(n) : nil
        }
        switch (edition, number) {
        case let (e?, n?): return "\(e) · \(n)"
        case let (e?, nil): return e
        case let (nil, n?): return (Int(n) ?? 0) >= 22000 ? "Windows 11 · \(n)" : "Windows · \(n)"
        default: return nil
        }
    }

    /// "Agent 0.0.18": the version without its build id.
    public static func agentText(_ version: String?) -> String? {
        // "seemless-agent-svc 0.0.30 (…)" (the service's build string) or "0.0.30 (…)".
        guard let v = version.flatMap(clean), let first = v.split(separator: " ").first(where: { $0.first?.isNumber == true })
                ?? v.split(separator: " ").first else { return nil }
        return "Agent \(first)"
    }

    public static func diskText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Trims, refuses control characters, caps at 64 characters.
    private static func clean(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return String(t.prefix(64))
    }
}

/// The parts of `image-build.json` the header shows.
public struct ImageBuildSummary: Sendable, Equatable {
    public var edition: String?
    public var build: String?

    public static func load(_ files: VMFiles) -> ImageBuildSummary? {
        guard let data = try? Data(contentsOf: files.directory.appending(path: "image-build.json")),
              data.count < 64 * 1024,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let edition = (object["edition"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let build = (object["build"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return ImageBuildSummary(edition: edition, build: build)
    }
}
