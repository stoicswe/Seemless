import Foundation

// The VM page's Log view (owner, 2026-12-19; docs/05 "Log/Terminal page"):
// boot status, Windows' event log and Seemless's own lines in one list.
// Logic only; the app draws it.

/// Severity, most severe first (the protocol's `EventLevel` numbers).
public enum LogSeverity: Int, Codable, Sendable, CaseIterable, Comparable, Identifiable {
    case critical = 1, error, warning, information, verbose

    public var id: Int { rawValue }
    public static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    public var title: String {
        switch self {
        case .critical: return "Critical"
        case .error: return "Error"
        case .warning: return "Warning"
        case .information: return "Information"
        case .verbose: return "Verbose"
        }
    }

    /// SF Symbol for a line.
    public var symbol: String {
        switch self {
        case .critical: return "xmark.octagon.fill"
        case .error: return "exclamationmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .information: return "info.circle"
        case .verbose: return "text.alignleft"
        }
    }

    /// The protocol's level; unknown and unspecified read as information.
    public init(_ level: Seemless_V1_EventLevel) {
        switch level {
        case .critical: self = .critical
        case .error: self = .error
        case .warning: self = .warning
        case .verbose: self = .verbose
        default: self = .information
        }
    }

    public var protoLevel: Seemless_V1_EventLevel {
        switch self {
        case .critical: return .critical
        case .error: return .error
        case .warning: return .warning
        case .information: return .information
        case .verbose: return .verbose
        }
    }

    /// Parses "error", "warn", "info", "3"… (CLI).
    public init?(name: String) {
        let n = name.lowercased()
        if let v = Int(n), let s = LogSeverity(rawValue: v) { self = s; return }
        switch n {
        case "critical", "crit": self = .critical
        case "error", "err": self = .error
        case "warning", "warn": self = .warning
        case "information", "info": self = .information
        case "verbose", "debug", "all": self = .verbose
        default: return nil
        }
    }
}

/// Where a line comes from.
public enum LogSource: String, Codable, Sendable, CaseIterable {
    /// The app: the VM's start and stop, Zen, tools, the agent connection.
    case seemless
    /// Boot steps the host can see (`BootMonitor`).
    case boot
    /// Windows' event log (events.v1).
    case windows

    public var title: String {
        switch self {
        case .seemless: return "Seemless"
        case .boot: return "Boot"
        case .windows: return "Windows"
        }
    }
}

public struct LogEntry: Sendable, Equatable, Identifiable {
    public var id: UInt64 = 0
    public var date: Date
    public var severity: LogSeverity
    public var source: LogSource
    /// Windows: the channel ("System"); otherwise empty.
    public var channel: String
    /// Windows: the provider; otherwise empty.
    public var provider: String
    public var eventID: UInt32?
    /// Windows: the event's record number in its channel (to drop repeats
    /// when a watch starts again); otherwise nil.
    public var recordID: UInt64?
    public var text: String

    public init(date: Date = Date(), severity: LogSeverity = .information, source: LogSource, channel: String = "",
                provider: String = "", eventID: UInt32? = nil, recordID: UInt64? = nil, text: String) {
        self.date = date
        self.severity = severity
        self.source = source
        self.channel = channel
        self.provider = provider
        self.eventID = eventID
        self.recordID = recordID
        self.text = text
    }

    /// "System · Kernel-General 12" for Windows lines, else the source.
    public var origin: String {
        guard source == .windows else { return source.title }
        var s = channel.isEmpty ? "Windows" : channel
        if !provider.isEmpty { s += " · \(provider)" }
        if let eventID { s += " \(eventID)" }
        return s
    }

    /// One line of text for Copy: time, severity, origin, message.
    public func line(_ formatter: DateFormatter = LogEntry.timeFormatter) -> String {
        "\(formatter.string(from: date))  \(severity.title.padding(toLength: 11, withPad: " ", startingAt: 0))  \(origin): \(text)"
    }

    nonisolated(unsafe) public static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()
}

/// A VM's log lines, oldest first, at most `capacity` (the oldest go).
public struct VMActivityLog: Sendable, Equatable {
    public static let defaultCapacity = 5000

    public private(set) var entries: [LogEntry] = []
    public let capacity: Int
    private var nextID: UInt64 = 1
    /// Lines dropped off the front so far.
    public private(set) var trimmed = 0

    public init(capacity: Int = VMActivityLog.defaultCapacity) { self.capacity = max(1, capacity) }

    public mutating func append(_ entry: LogEntry) {
        var e = entry
        e.id = nextID
        nextID += 1
        entries.append(e)
        if entries.count > capacity {
            let over = entries.count - capacity
            entries.removeFirst(over)
            trimmed += over
        }
    }

    public mutating func append(contentsOf list: [LogEntry]) {
        for e in list { append(e) }
    }

    public mutating func clear() {
        trimmed += entries.count
        entries.removeAll()
    }

    /// Lines at `minimum` or more severe whose text or origin has every word
    /// of `query` (case and accents ignored), from `sources`.
    public func filtered(minimum: LogSeverity, query: String = "", sources: Set<LogSource> = Set(LogSource.allCases)) -> [LogEntry] {
        let words = query.split(whereSeparator: \.isWhitespace).map { String($0).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil) }
        return entries.filter { e in
            guard e.severity <= minimum, sources.contains(e.source) else { return false }
            guard !words.isEmpty else { return true }
            let hay = "\(e.origin) \(e.text)".folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            return words.allSatisfy { hay.contains($0) }
        }
    }

    /// Counts per severity (for the filter menu).
    public func counts() -> [LogSeverity: Int] {
        var c: [LogSeverity: Int] = [:]
        for e in entries { c[e.severity, default: 0] += 1 }
        return c
    }

    /// The lines as text, one per line (Copy).
    public static func text(_ entries: [LogEntry]) -> String {
        entries.map { $0.line() }.joined(separator: "\n") + (entries.isEmpty ? "" : "\n")
    }
}
