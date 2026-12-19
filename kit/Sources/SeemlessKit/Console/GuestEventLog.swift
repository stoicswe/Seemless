import Foundation

/// Windows' event log from the guest (events.v1, agent 0.0.30; docs/06
/// "Service: Windows event log"). The guest is untrusted: every event is
/// checked and cleaned here before anything shows it.
public enum GuestEventLog {
    /// Channels the agent reads (`Seemless` = the agent service's own log).
    public static let channels = ["System", "Application", "Setup", "Seemless"]
    public static let defaultChannels = ["System", "Application"]
    public static let maxEvents = 64
    public static let maxMessage = 2048
    public static let maxName = 128
    public static let defaultBacklog: UInt32 = 1000
    public static let maxBacklog: UInt32 = 5000

    /// What one `GuestEvents` message gives the log.
    public struct Batch: Sendable, Equatable {
        public var entries: [LogEntry]
        /// Live events the agent dropped over its rate cap.
        public var dropped: UInt32
        public var backlogDone: Bool
        /// Events refused or cut here.
        public var refused: Int
    }

    /// The request to start (or, with `watch` false, stop) watching.
    public static func watchRequest(watch: Bool = true, minimum: LogSeverity = .information, channels: [String] = [],
                                    sinceBoot: Bool = true, backlog: UInt32 = 0) -> Seemless_V1_WatchEvents {
        var w = Seemless_V1_WatchEvents()
        w.watch = watch
        w.minLevel = minimum.protoLevel
        w.channels = channels
        w.sinceBoot = sinceBoot
        w.backlog = min(backlog, maxBacklog)
        return w
    }

    /// Sends `WatchEvents` over `request` (an `AgentClient`'s). Throws the
    /// agent's error (UNSUPPORTED before agent 0.0.30).
    public static func watch(_ request: GuestProcesses.Request, _ w: Seemless_V1_WatchEvents) async throws {
        let reply = try await request(.watchEvents(w), .seconds(10))
        if case .error(let e) = reply.body { throw AgentError.remote(e.code, String(e.message.prefix(512))) }
    }

    /// Checks and cleans a batch. `now` bounds times in the future.
    public static func validate(_ g: Seemless_V1_GuestEvents, now: Date = Date()) -> Batch {
        var entries: [LogEntry] = []
        var refused = max(0, g.events.count - maxEvents)
        for e in g.events.prefix(maxEvents) {
            guard let channel = channels.first(where: { $0.caseInsensitiveCompare(e.channel) == .orderedSame }) else {
                refused += 1
                continue
            }
            let severity: LogSeverity
            switch e.level {
            case .critical, .error, .warning, .information, .verbose: severity = LogSeverity(e.level)
            default: severity = .information
            }
            var date = Date(timeIntervalSince1970: Double(e.timeUnixMs) / 1000)
            if e.timeUnixMs <= 0 || date > now.addingTimeInterval(86_400) { date = now }
            let provider = ConsoleText.clean(e.provider, maxBytes: maxName, lines: false)
            let text = ConsoleText.clean(e.message, maxBytes: maxMessage, lines: true)
            entries.append(LogEntry(date: date, severity: severity, source: channel == "Seemless" ? .seemless : .windows,
                                    channel: channel == "Seemless" ? "Agent" : channel,
                                    provider: provider, eventID: channel == "Seemless" ? nil : e.eventID,
                                    recordID: channel == "Seemless" ? nil : e.recordID,
                                    text: text.isEmpty ? "(no message)" : text))
        }
        return Batch(entries: entries, dropped: g.dropped, backlogDone: g.backlogDone, refused: refused)
    }
}

/// Plain text from the guest for the Log view: no control characters (line
/// breaks and tabs kept when `lines`), no bidi overrides, isolates or
/// zero-width characters, at most `maxBytes` of UTF-8 (cut with "…").
public enum ConsoleText {
    public static func isInvisible(_ u: Unicode.Scalar) -> Bool {
        switch u.value {
        case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064, 0x2066...0x2069, 0xFEFF: return true
        default: return false
        }
    }

    public static func clean(_ s: String, maxBytes: Int, lines: Bool) -> String {
        var out = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if u == "\r" { continue }
            if (u == "\n" || u == "\t") && lines { out.append(u); continue }
            // Before the control check: Foundation counts format characters (bidi, zero-width) as controls.
            if isInvisible(u) { continue }
            if CharacterSet.controlCharacters.contains(u) || (0x80...0x9F).contains(u.value) { out.append(" "); continue }
            out.append(u)
        }
        var text = String(out)
        while let last = text.last, last.isWhitespace { text.removeLast() }
        guard text.utf8.count > maxBytes else { return text }
        var cut = ""
        for ch in text {
            if cut.utf8.count + ch.utf8.count > maxBytes - 3 { break }
            cut.append(ch)
        }
        while let last = cut.last, last.isWhitespace { cut.removeLast() }
        return cut + "…"
    }
}

/// Drops Windows events already shown: a new watch (another connection,
/// an agent restart, Verbose turned on) sends the backlog since boot again.
/// Record numbers only grow within a channel.
public struct GuestEventRepeats: Sendable, Equatable {
    private var last: [String: UInt64] = [:]

    public init() {}

    public mutating func fresh(_ entries: [LogEntry]) -> [LogEntry] {
        entries.filter { e in
            guard let r = e.recordID, !e.channel.isEmpty else { return true }
            if let l = last[e.channel], r <= l { return false }
            last[e.channel] = r
            return true
        }
    }

    public mutating func reset() { last = [:] }
}
