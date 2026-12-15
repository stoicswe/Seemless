import Foundation
import Synchronization

/// App-wide developer settings (`<root>/developer.json`): diagnostics and
/// test drivers, shown in the app's Settings ▸ Developer and set by
/// `seemlessctl developer`. They replace the old `SEEMLESS_ZEN_*` and
/// `SEEMLESS_APPHOST_*` environment switches (docs/01 D17: no environment
/// switches anywhere). Missing or unreadable values mean the defaults,
/// which are all "off". Read when Zen starts.
public struct DeveloperSettings: Codable, Sendable, Equatable {
    /// Zen logs hit tests, `SetWindowRect`s, frames every 10 s and each
    /// click's guest pixel (also in per-app hosts).
    public var zenStats: Bool
    /// Zen, the Programs grid and the return watcher talk to this socket
    /// instead of the VM's agent channel: a `seemlessctl mock-agent`, before
    /// or without the Windows agent. Nil: the VM's own channel.
    public var zenAgentSocket: String?
    /// Synthetic input run in each new single-process Zen session (the WP5.3
    /// test script, docs/testing/seamless.md): steps separated by `;`,
    /// `click:<title part>@x,y`, `type:<text>`, `wait:<ms>`.
    public var zenTestScript: String?
    /// Per-app hosts Dock-minimise their first window after this many
    /// seconds and restore it as long again (WP6.8 check). Nil: off.
    public var appHostMinimizeTest: Double?

    public init(zenStats: Bool = false, zenAgentSocket: String? = nil, zenTestScript: String? = nil,
                appHostMinimizeTest: Double? = nil) {
        self.zenStats = zenStats
        self.zenAgentSocket = zenAgentSocket
        self.zenTestScript = zenTestScript
        self.appHostMinimizeTest = appHostMinimizeTest
    }

    /// Accepted range for `appHostMinimizeTest`, in seconds.
    public static let minimizeTestRange: ClosedRange<Double> = 0.5...60
    /// Longest accepted test script, in bytes.
    public static let maxScriptBytes = 4096

    private enum CodingKeys: String, CodingKey { case zenStats, zenAgentSocket, zenTestScript, appHostMinimizeTest }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        zenStats = (try? c.decodeIfPresent(Bool.self, forKey: .zenStats)) ?? false
        zenAgentSocket = (try? c.decodeIfPresent(String.self, forKey: .zenAgentSocket)) ?? nil
        zenTestScript = (try? c.decodeIfPresent(String.self, forKey: .zenTestScript)) ?? nil
        appHostMinimizeTest = (try? c.decodeIfPresent(Double.self, forKey: .appHostMinimizeTest)) ?? nil
    }

    // MARK: Checked values (what the app uses)

    /// The mock-agent socket, if set to an absolute path short enough for `sun_path`.
    public var agentSocketOverride: URL? {
        guard let p = zenAgentSocket?.trimmingCharacters(in: .whitespaces), !p.isEmpty, p.hasPrefix("/"),
              p.utf8.count <= StorageLayout.maxSocketPathBytes else { return nil }
        return URL(filePath: p)
    }

    /// The test script, if set and not too long.
    public var testScript: String? {
        #if !SEEMLESS_INPUT_AUTOMATION
        return nil   // docs/spikes/real-input-only.md §5
        #endif
        guard let s = zenTestScript?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty,
              s.utf8.count <= Self.maxScriptBytes else { return nil }
        return s
    }

    /// The minimise-test delay, if set and inside `minimizeTestRange`.
    public var minimizeTestDelay: Double? {
        guard let d = appHostMinimizeTest, Self.minimizeTestRange.contains(d) else { return nil }
        return d
    }

    /// Why a value would be ignored, for the Settings form and `seemlessctl developer`.
    public var problems: [String] {
        var out: [String] = []
        if let p = zenAgentSocket, !p.trimmingCharacters(in: .whitespaces).isEmpty, agentSocketOverride == nil {
            out.append("agent socket must be an absolute path of at most \(StorageLayout.maxSocketPathBytes) bytes")
        }
        if let s = zenTestScript, s.utf8.count > Self.maxScriptBytes {
            out.append("test script is longer than \(Self.maxScriptBytes) bytes")
        }
        if appHostMinimizeTest != nil, minimizeTestDelay == nil {
            out.append("minimise test delay must be \(Self.minimizeTestRange.lowerBound)–\(Self.minimizeTestRange.upperBound) s")
        }
        return out
    }

    // MARK: File

    public static func file(layout: StorageLayout) -> URL { layout.root.appending(path: "developer.json") }

    /// Defaults when the file is missing or unreadable.
    public static func load(layout: StorageLayout) -> DeveloperSettings {
        guard let data = try? Data(contentsOf: file(layout: layout)),
              let s = try? JSONDecoder().decode(DeveloperSettings.self, from: data) else { return DeveloperSettings() }
        return s
    }

    public func save(layout: StorageLayout) throws {
        try FileManager.default.createDirectory(at: layout.root, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: Self.file(layout: layout), options: .atomic)
    }
}

/// Whether Zen logs its diagnostics in this process (`DeveloperSettings.zenStats`;
/// a per-app host gets it in its launch arguments). Set by the app, read
/// from any thread.
public enum ZenDiagnostics {
    private static let flag = Atomic<Bool>(false)

    public static var stats: Bool {
        get { flag.load(ordering: .relaxed) }
        set { flag.store(newValue, ordering: .relaxed) }
    }

    private static let benchLock = NSLock()
    nonisolated(unsafe) private static var benchFolder: URL?

    /// Where this process writes Zen bench samples (`--zen-bench-out`; a
    /// per-app host gets it in its launch arguments), or nil.
    public static var benchOut: URL? {
        get { benchLock.withLock { benchFolder } }
        set { benchLock.withLock { benchFolder = newValue } }
    }
}
