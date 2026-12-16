import Foundation
import ImageIO

// Windows toasts on the Mac (notifications.v1, docs/05 "Notifications",
// docs/06 "Session agent: notifications"). The guest is untrusted: every
// toast is checked here before anything shows it, and the center model
// below decides what is posted (dedup, rate limit, counts) and withdrawn.

/// One Windows toast, validated.
public struct GuestNotification: Sendable, Equatable, Identifiable {
    /// Windows' notification id: stable while the toast is in the
    /// notification centre.
    public var id: UInt64
    /// The sender's AppUserModelID; may be empty.
    public var appKey: String
    /// The sender's display name ("Notepad"); may be empty.
    public var appName: String
    public var title: String
    public var body: String
    /// The sender's program as `Window.app_key` (lowercase exe path), when
    /// the agent could match it; empty otherwise.
    public var programKey: String
    /// GetIcon id for the sender (0: none).
    public var iconID: UInt64
    public var created: Date
    /// The sender's logo, checked as a PNG (nil: none or refused).
    public var imagePNG: Data?

    public init(id: UInt64, appKey: String = "", appName: String = "", title: String, body: String = "",
                programKey: String = "", iconID: UInt64 = 0, created: Date = Date(), imagePNG: Data? = nil) {
        self.id = id
        self.appKey = appKey
        self.appName = appName
        self.title = title
        self.body = body
        self.programKey = programKey
        self.iconID = iconID
        self.created = created
        self.imagePNG = imagePNG
    }

    /// What the Mac notification is titled with: the program's name as
    /// Windows shows it, else the name its app host would get.
    public var programName: String {
        if !appName.isEmpty { return appName }
        if !programKey.isEmpty { return AppHostIdentity.displayName(forAppKey: programKey) }
        if !appKey.isEmpty { return AppHostIdentity.displayName(forAppKey: appKey) }
        return AppHostIdentity.fallbackName
    }
}

public enum GuestNotificationError: Error, Equatable, CustomStringConvertible {
    case noID
    case noText
    case tooLong(String)
    case badText(String)

    public var description: String {
        switch self {
        case .noID: "notification without an id"
        case .noText: "notification without text"
        case .tooLong(let field): "notification \(field) too long"
        case .badText(let field): "notification \(field) has control characters"
        }
    }
}

public enum GuestNotifications {
    // The agent's own limits (session/src/notifications.rs); anything over
    // them is a misbehaving guest, so the toast is refused, not cut.
    public static let maxTitleBytes = 512
    public static let maxBodyBytes = 2048
    public static let maxAppNameBytes = 256
    public static let maxKeyBytes = 1024
    public static let maxDetailBytes = 256
    /// A logo bigger than this, or not a PNG of at most `maxImagePixels`
    /// on each side, is dropped (the toast stays).
    public static let maxImageBytes = 64 * 1024
    public static let maxImagePixels = 256
    /// Toasts read from one `NotificationList` at most (the agent sends ≤ 64).
    public static let maxListed = 64
    /// The toast's age is believed only this far into the future.
    public static let clockSkew: TimeInterval = 300

    /// Text as shown: `lines` allows single line breaks; bidi and zero-width
    /// characters are removed; other control characters refuse the toast.
    static func text(_ raw: String, field: String, max: Int, lines: Bool) throws -> String {
        guard raw.utf8.count <= max else { throw GuestNotificationError.tooLong(field) }
        var scalars = String.UnicodeScalarView()
        for s in raw.unicodeScalars where !GuestPrograms.hidden.contains(s) {
            if s == "\n" && lines { scalars.append(s); continue }
            if s.properties.generalCategory == .control { throw GuestNotificationError.badText(field) }
            scalars.append(s)
        }
        return String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func key(_ raw: String, field: String) throws -> String {
        guard raw.utf8.count <= maxKeyBytes else { throw GuestNotificationError.tooLong(field) }
        guard !raw.unicodeScalars.contains(where: { $0.properties.generalCategory == .control || GuestPrograms.hidden.contains($0) }) else {
            throw GuestNotificationError.badText(field)
        }
        return raw.trimmingCharacters(in: .whitespaces)
    }

    /// Checks one toast from the guest.
    public static func validate(_ n: Seemless_V1_Notification, now: Date = Date()) throws -> GuestNotification {
        guard n.id != 0 else { throw GuestNotificationError.noID }
        let title = try text(n.title, field: "title", max: maxTitleBytes, lines: false)
        let body = try text(n.body, field: "body", max: maxBodyBytes, lines: true)
        guard !title.isEmpty || !body.isEmpty else { throw GuestNotificationError.noText }
        var created = Date(timeIntervalSince1970: Double(max(0, n.createdUnixMs)) / 1000)
        if n.createdUnixMs <= 0 || created > now.addingTimeInterval(clockSkew) { created = now }
        return GuestNotification(
            id: n.id,
            appKey: try key(n.appKey, field: "app key"),
            appName: try text(n.appName, field: "app name", max: maxAppNameBytes, lines: false),
            title: title,
            body: body,
            programKey: try key(n.programKey, field: "program key"),
            iconID: n.iconID,
            created: created,
            imagePNG: n.imagePng.isEmpty ? nil : image(n.imagePng))
    }

    /// A logo if it is a small PNG that decodes; nil otherwise.
    public static func image(_ data: Data) -> Data? {
        guard data.count <= maxImageBytes, data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]),
              // Whole: ends with the IEND chunk (ImageIO decodes a cut PNG lazily, without complaint).
              data.suffix(12).elementsEqual([0, 0, 0, 0, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) == 1, CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              (1...maxImagePixels).contains(w), (1...maxImagePixels).contains(h),
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
        else { return nil }
        return data
    }

    // MARK: Talking to the agent

    /// The agent's answer to `WatchNotifications`.
    public struct Watch: Sendable, Equatable {
        public var access: Seemless_V1_NotificationAccess
        /// Why access is not allowed (cleaned).
        public var detail: String
        /// As the guest sent them (the center validates).
        public var notifications: [Seemless_V1_Notification]

        public init(access: Seemless_V1_NotificationAccess = .allowed, detail: String = "", notifications: [Seemless_V1_Notification]) {
            self.access = access
            self.detail = detail
            self.notifications = notifications
        }
    }

    /// Starts watching (the agent replies with the toasts listed now; events
    /// follow on the client's `events`). The agent reads Windows once
    /// before it answers, so this allows longer than a plain request.
    public static func watch(_ client: AgentClient, timeout: Duration = .seconds(10)) async throws -> Watch {
        let reply = try await client.request(.watchNotifications(.with { $0.enabled = true }), timeout: timeout)
        guard case .notificationList(let list) = reply.body else {
            throw AgentError.unexpectedReply(expected: "notificationList", got: reply.bodyName)
        }
        let detail = (try? text(String(list.detail.prefix(maxDetailBytes)), field: "detail", max: maxDetailBytes, lines: false)) ?? ""
        return Watch(access: list.access, detail: detail, notifications: Array(list.notifications.prefix(maxListed)))
    }

    /// Stops watching.
    public static func unwatch(_ client: AgentClient) async throws {
        _ = try await client.request(.watchNotifications(.with { $0.enabled = false }))
    }

    /// The user clicked the toast on the Mac: the guest opens its sender and
    /// drops the toast.
    public static func activate(_ client: AgentClient, id: UInt64) async throws {
        _ = try await client.request(.activateNotification(.with { $0.id = id }), timeout: .seconds(8))
    }

    /// Volume labels of the drives Seemless plugs into a VM: launch drives
    /// (`GuestLaunch`) and game disks (`GameDiskSession`).
    public static let seemlessDriveLabels: Set<String> = [GuestLaunch.volumeLabel, GuestLaunch.runFileVolumeLabel, GameDiskSession.volumeLabel]
    /// AutoPlay's sender (`AppUserModelID`).
    public static let autoPlaySender = "Windows.SystemToast.AutoPlay"

    /// True for Windows' "SLFILE (D:) — Choose what to do with removable
    /// drive." toast: every USB disk raises one, including Seemless's own
    /// (FineWine's `run-file` and `play`, Open in Seemless). Windows 11 has
    /// no per-volume way to stop it that works (tested on wp42, 2026-12-15:
    /// `CancelAutoplay\Files` and an `IQueryCancelAutoPlay` in the ROT are
    /// both ignored), so Seemless dismisses these and posts nothing. Other
    /// drives' toasts pass as before. Title: `<label> (<letter>:)`.
    public static func isSeemlessDriveAutoPlay(_ n: GuestNotification) -> Bool {
        guard n.appKey.caseInsensitiveCompare(autoPlaySender) == .orderedSame else { return false }
        var title = Substring(n.title.trimmingCharacters(in: .whitespaces))
        if title.hasSuffix(":)"), let open = title.lastIndex(of: "(") {
            let inside = title[title.index(after: open)...].dropLast(2)
            guard inside.count == 1, inside.first?.isLetter == true, inside.first?.isASCII == true else { return false }
            title = title[..<open]
            guard title.hasSuffix(" ") else { return false }
            title = title.dropLast()
        }
        return seemlessDriveLabels.contains(String(title).uppercased())
    }

    /// The user dismissed the toast on the Mac: the guest drops it too.
    public static func dismiss(_ client: AgentClient, id: UInt64) async throws {
        _ = try await client.request(.dismissNotification(.with { $0.id = id }))
    }

    public static func describe(_ access: Seemless_V1_NotificationAccess) -> String {
        switch access {
        case .allowed: "allowed"
        case .denied: "denied"
        case .unavailable: "unavailable"
        default: "unknown"
        }
    }
}

// MARK: - What to post

/// Decides which toasts become Mac notifications (pure; the app posts).
///
/// - Every toast is validated; refused ones are counted, never shown.
/// - One Mac notification per Windows id, ever: a toast seen again (after a
///   reconnect, or in the next short connection's list) is not posted again.
/// - The first list after start only posts toasts younger than `freshness`:
///   older ones were there before Seemless looked.
/// - The same sender, title and body within `duplicateWindow` posts once.
/// - Posting is rate limited (a burst, then one per `refillInterval`);
///   toasts over the limit are counted and stay unposted.
/// - A toast that leaves the guest's list is withdrawn on the Mac.
public struct GuestNotificationCenter: Sendable {
    public enum Change: Sendable, Equatable {
        case post(GuestNotification)
        case withdraw(UInt64)
        /// Windows' AutoPlay toast for one of Seemless's own drives
        /// (`GuestNotifications.isSeemlessDriveAutoPlay`): never posted, and
        /// dismissed in the guest so the notification centre doesn't fill up.
        case dismissInGuest(UInt64)
    }

    public struct Limits: Sendable, Equatable {
        public var maxLive = GuestNotifications.maxListed
        public var burst = 5
        public var refillInterval: TimeInterval = 2
        public var freshness: TimeInterval = 60
        public var duplicateWindow: TimeInterval = 5
        public var rememberedIDs = 1024
        public init() {}
    }

    public let limits: Limits
    /// Toasts listed in the guest now, by id.
    public private(set) var live: [UInt64: GuestNotification] = [:]
    /// Ids that were posted (or deliberately not), oldest first.
    private var seenOrder: [UInt64] = []
    private var seen: Set<UInt64> = []
    private var recent: [(key: String, at: Date)] = []
    private var tokens: Double
    private var refilled: Date?
    private var baselined = false
    public private(set) var access: Seemless_V1_NotificationAccess = .unspecified
    public private(set) var detail = ""
    /// Toasts refused by validation, over the rate limit, or duplicates.
    public private(set) var rejected = 0
    public private(set) var rateLimited = 0
    public private(set) var duplicates = 0

    public init(limits: Limits = Limits()) {
        self.limits = limits
        tokens = Double(limits.burst)
    }

    /// A full list (`NotificationList`, from a watch).
    public mutating func list(_ watch: GuestNotifications.Watch, now: Date = Date()) -> [Change] {
        access = watch.access
        detail = watch.detail
        var valid: [GuestNotification] = []
        for n in watch.notifications.prefix(limits.maxLive) {
            do { valid.append(try GuestNotifications.validate(n, now: now)) } catch { rejected += 1 }
        }
        rejected += max(0, watch.notifications.count - limits.maxLive)
        let ids = Set(valid.map(\.id))
        var out: [Change] = []
        for id in live.keys.sorted() where !ids.contains(id) {
            live[id] = nil
            out.append(.withdraw(id))
        }
        let firstLook = !baselined
        baselined = true
        for n in valid.sorted(by: { ($0.created, $0.id) < ($1.created, $1.id) }) where live[n.id] == nil {
            // Old or new: Seemless's own drives' AutoPlay toasts go.
            if GuestNotifications.isSeemlessDriveAutoPlay(n) {
                remember(n.id)
                out.append(.dismissInGuest(n.id))
                continue
            }
            if firstLook && now.timeIntervalSince(n.created) > limits.freshness {
                live[n.id] = n
                remember(n.id)
                continue
            }
            out += admit(n, now: now)
        }
        return out
    }

    /// A `Notification` event.
    public mutating func added(_ raw: Seemless_V1_Notification, now: Date = Date()) -> [Change] {
        guard let n = try? GuestNotifications.validate(raw, now: now) else { rejected += 1; return [] }
        guard live[n.id] == nil else { return [] }
        baselined = true
        if GuestNotifications.isSeemlessDriveAutoPlay(n) {
            remember(n.id)
            return [.dismissInGuest(n.id)]
        }
        return admit(n, now: now)
    }

    /// A `NotificationRemoved` event.
    public mutating func removed(_ id: UInt64) -> [Change] {
        live.removeValue(forKey: id) == nil ? [] : [.withdraw(id)]
    }

    /// The user clicked or dismissed it on the Mac (macOS already took it away).
    public mutating func handled(_ id: UInt64) {
        live[id] = nil
    }

    /// The agent restarted or the connection ended: the guest re-lists what
    /// is still there, and nothing already posted is posted again.
    public mutating func reset() {
        live.removeAll()
    }

    private mutating func admit(_ n: GuestNotification, now: Date) -> [Change] {
        guard live.count < limits.maxLive else { rejected += 1; return [] }
        live[n.id] = n
        guard !seen.contains(n.id) else { return [] }
        remember(n.id)
        let key = "\(n.appKey)\u{1F}\(n.title)\u{1F}\(n.body)"
        let window = limits.duplicateWindow
        recent.removeAll { now.timeIntervalSince($0.at) > window }
        if recent.contains(where: { $0.key == key }) { duplicates += 1; return [] }
        refill(now)
        guard tokens >= 1 else { rateLimited += 1; return [] }
        tokens -= 1
        recent.append((key, now))
        return [.post(n)]
    }

    private mutating func refill(_ now: Date) {
        if let last = refilled {
            tokens = min(Double(limits.burst), tokens + max(0, now.timeIntervalSince(last)) / limits.refillInterval)
        }
        refilled = now
    }

    private mutating func remember(_ id: UInt64) {
        guard seen.insert(id).inserted else { return }
        seenOrder.append(id)
        if seenOrder.count > limits.rememberedIDs {
            seen.remove(seenOrder.removeFirst())
        }
    }
}
