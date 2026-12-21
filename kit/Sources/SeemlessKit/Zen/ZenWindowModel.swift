import Foundation

/// A rectangle in guest pixels (scanout 0), origin top-left, as the agent
/// reports windows (`DWMWA_EXTENDED_FRAME_BOUNDS`).
public struct GuestRect: Sendable, Equatable, CustomStringConvertible {
    public var x: Int, y: Int, width: Int, height: Int

    public init(x: Int, y: Int, width: Int, height: Int) {
        self.x = x; self.y = y; self.width = width; self.height = height
    }

    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var maxX: Int { x + width }
    public var maxY: Int { y + height }

    public func intersection(_ o: GuestRect) -> GuestRect {
        let x0 = max(x, o.x), y0 = max(y, o.y)
        let x1 = min(maxX, o.maxX), y1 = min(maxY, o.maxY)
        return GuestRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
    }

    public var description: String { "\(width)x\(height)+\(x)+\(y)" }
}

extension ZenWindowInfo {
    /// One line for `seemlessctl agent windows`: id, kind, state, the
    /// rectangle as reported, whether Zen shows it (`*`), owner, app, title.
    public var summary: String {
        let kind = String(describing: kind).replacingOccurrences(of: "Kind", with: "")
        let app = appKey.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last.map(String.init) ?? appKey
        var line = "\(isMirrored ? "*" : " ") \(id) \(kind) \(state) \(fullRect)"
        if ownerID != 0 { line += " owner=\(ownerID)" }
        line += " \(app.isEmpty ? "?" : app) \"\(title)\""
        return line
    }
}

/// One guest window as the host keeps it: everything validated, because the
/// guest is untrusted (docs/06 "Host-side validation rules").
public struct ZenWindowInfo: Sendable, Equatable {
    public var id: UInt64
    public var ownerID: UInt64
    public var kind: Seemless_V1_WindowKind
    /// The part on the guest display: what the Zen window shows.
    public var rect: GuestRect
    /// As reported (sizes capped), possibly reaching off the display. Moves
    /// and resizes made on the Mac are applied to this rectangle, so a window
    /// that is partly off-screen keeps its real size in the guest.
    public var fullRect: GuestRect
    /// Plain text, control characters removed, at most `ZenWindowModel.maxTitleLength`.
    public var title: String
    public var appKey: String
    public var pid: UInt32
    public var state: Seemless_V1_WindowShowState
    public var resizable: Bool
    public var topmost: Bool
    public var hasAlpha: Bool
    public var iconID: UInt64

    /// Shown as its own Zen window in Z1: app windows, dialogs and splash
    /// screens that are not minimised and have a visible area. Menus,
    /// tooltips and other transients become non-activating panels in Z5.
    /// A splash (the agent's `splash`: the only, frameless window of a
    /// program that is still starting) counts as the app's window: before
    /// 2026-12-20 it showed nowhere, so a game compiling its shaders behind
    /// an "Optimizing shaders" splash had no window in Zen and no host
    /// (Rainbow Six Extraction through FineWine's Play).
    public var isMirrored: Bool {
        guard !rect.isEmpty, state != .minimized else { return false }
        switch kind {
        case .normal, .dialog, .splash, .unspecified: return true
        default: return false
        }
    }

    /// A menu, tooltip or popup (docs/05 "Transient"; Notepad's menus are
    /// owned `PopupWindowSiteBridge` windows, kind popup). Zen shows it as a
    /// non-activating window that never becomes key, so its owner keeps the
    /// guest foreground, and a click on it goes to the guest without
    /// `Activate` (Windows never makes such a window the foreground one).
    /// Needed since the atlas (tier 1): its slots hold one window each, so a
    /// menu is not inside its owner's picture as it is in a desktop crop
    /// (owner, 2026-12-19: Notepad's File/Edit/View menus never appeared).
    public var isTransient: Bool {
        guard !rect.isEmpty, state != .minimized else { return false }
        switch kind {
        case .menu, .tooltip, .popup: return true
        default: return false
        }
    }

    /// Has a Zen window: an app window or dialog, or a transient.
    public var isShown: Bool { isMirrored || isTransient }
}

extension ZenWindowInfo {
    /// An app window that is open: mirrored now, or a minimised app window
    /// or dialog (still running, shown in the Dock).
    public var isOpenAppWindow: Bool {
        if isMirrored { return true }
        guard state == .minimized else { return false }
        switch kind {
        case .normal, .dialog, .splash, .unspecified: return true
        default: return false
        }
    }
}

/// Decides when Zen should hand over to the desktop window because the
/// guest closed its last app window (owner, 2026-11-24: "Closing all the
/// running programs that have windows in Zen mode should cause the VM to
/// show the full windows desktop view"). docs/05 "Mode transitions".
///
/// Fires only after open app windows went from some to none and stayed
/// none for `delay` (an app that swaps a splash screen for its main window
/// must not flip to the desktop and back; 1 s, owner 2026-12-13, so a
/// program that closes one window and opens the next, such as Run → Notepad
/// or an installer's steps, stays in Zen). Starting with no windows fires
/// only through `firstSnapshot`. Agent loss, VM stop and Exit Zen end the session instead, so
/// they never reach here. Pure logic: the session feeds it and runs the timer.
public struct ZenLastWindowWatch: Sendable, Equatable {
    public static let defaultDelay = 1.0
    public let delay: Double
    /// Some app window has been open since the start (or the last reset).
    public private(set) var sawWindows = false
    /// When the set became empty, while a switch is pending.
    public private(set) var emptySince: Double?

    public init(delay: Double = Self.defaultDelay) { self.delay = delay }

    public enum Action: Sendable, Equatable {
        case none
        /// Check again (`shouldSwitch`) after this many seconds.
        case checkAfter(Double)
    }

    /// Call after every change to the window model.
    public mutating func update(hasOpenWindows: Bool, now: Double) -> Action {
        if hasOpenWindows {
            sawWindows = true
            emptySince = nil              // a new window cancels a pending switch
            return .none
        }
        guard sawWindows, emptySince == nil else { return .none }
        emptySince = now
        return .checkAfter(delay)
    }

    /// The agent's first snapshot: entering Zen with no program open shows
    /// the desktop too (owner, 2026-12-13), after the same `delay`, and the
    /// desktop window then waits for a program (`ZenReturnWatch`).
    public mutating func firstSnapshot(hasOpenWindows: Bool, now: Double) -> Action {
        if !hasOpenWindows { sawWindows = true }
        return update(hasOpenWindows: hasOpenWindows, now: now)
    }

    /// At the timer: true if the set is still empty and has been for `delay`.
    public func shouldSwitch(hasOpenWindows: Bool, now: Double) -> Bool {
        guard !hasOpenWindows, let since = emptySince else { return false }
        return now - since >= delay - 1e-9
    }

    /// Forget the history (a restarted agent: its snapshot is a fresh start).
    public mutating func reset() {
        sawWindows = false
        emptySince = nil
    }
}

/// The host's idea of the guest's stacking order, front first. Tier 2 crops
/// one shared guest screen, so a window covered by another in Windows would
/// show the other's pixels (testing 2026-12-13 on an 800x600 guest: Notepad
/// and Explorer overlapped, each Zen window showed the same program, and
/// clicks reached the front one). The host raises a window in the guest
/// before sending it a click (`PointerFocus`) and keeps a covered window's
/// last picture. The agent sends no z-order changes, so this follows the
/// snapshot (back to front), new windows (on top) and the host's raises;
/// changes made inside Windows (Alt+Tab there) are not seen.
public struct ZenGuestStack: Sendable, Equatable {
    public private(set) var frontFirst: [UInt64] = []

    public init() {}

    public var front: UInt64? { frontFirst.first }

    /// A snapshot: its windows in back-to-front order.
    public mutating func reset(backToFront: [UInt64]) { frontFirst = backToFront.reversed() }

    /// A new window, or one raised by the host: now on top.
    public mutating func raise(_ id: UInt64) {
        frontFirst.removeAll { $0 == id }
        frontFirst.insert(id, at: 0)
    }

    public mutating func remove(_ id: UInt64) { frontFirst.removeAll { $0 == id } }

    /// True when a shown window above `id` overlaps it in the guest. `shown`
    /// holds the guest rectangles of windows on screen (not minimised).
    public func isCovered(_ id: UInt64, shown: [UInt64: GuestRect]) -> Bool {
        guard let mine = shown[id] else { return false }
        for above in frontFirst {
            if above == id { return false }
            if let r = shown[above], !r.intersection(mine).isEmpty { return true }
        }
        return false
    }
}

/// When to go back to Zen from the desktop window it handed over to: a
/// program opened in the guest (owner, 2026-12-13: "Zen mode (if enabled)"
/// stays on; the desktop is shown only while no program window is open).
/// Fires once app windows have been open for `delay`, so a splash screen
/// that closes at once does not flip the view. Pure logic: the watcher
/// feeds it and runs the timer.
public struct ZenReturnWatch: Sendable, Equatable {
    public static let defaultDelay = 0.5
    public let delay: Double
    /// When app windows appeared, while a return is pending.
    public private(set) var openSince: Double?

    public init(delay: Double = Self.defaultDelay) { self.delay = delay }

    /// Call after every change to the window model.
    public mutating func update(hasOpenWindows: Bool, now: Double) -> ZenLastWindowWatch.Action {
        guard hasOpenWindows else { openSince = nil; return .none }
        guard openSince == nil else { return .none }
        openSince = now
        return .checkAfter(delay)
    }

    /// At the timer: true if app windows are still open and have been for `delay`.
    public func shouldReturn(hasOpenWindows: Bool, now: Double) -> Bool {
        guard hasOpenWindows, let since = openSince else { return false }
        return now - since >= delay - 1e-9
    }
}

/// The host's view of the guest's top-level windows, built from the agent's
/// `WindowSnapshot` / `WindowAdded` / `WindowUpdated` / `WindowRemoved`
/// messages (docs/05, docs/06). Pure logic; the Zen UI applies its changes.
public struct ZenWindowModel: Sendable {
    public static let maxWindows = 512
    public static let maxTitleLength = 256
    public static let maxAppKeyLength = 256

    public enum Change: Sendable, Equatable {
        case added(ZenWindowInfo)
        case updated(ZenWindowInfo)
        case removed(UInt64)
    }

    /// Guest display bounds; window rectangles are clamped to it.
    public var bounds: GuestRect
    public private(set) var windows: [UInt64: ZenWindowInfo] = [:]
    /// Back-to-front, as the snapshot gave it; new windows go on top.
    public private(set) var order: [UInt64] = []
    /// Messages ignored by validation (for diagnostics and tests).
    public private(set) var rejected = 0

    public init(bounds: GuestRect) { self.bounds = bounds }

    /// The guest display changed size: every window is clipped again.
    public mutating func setBounds(_ newBounds: GuestRect) -> [Change] {
        guard newBounds != bounds else { return [] }
        bounds = newBounds
        var changes: [Change] = []
        for id in order {
            guard var info = windows[id] else { continue }
            let visible = info.fullRect.intersection(bounds)
            guard visible != info.rect else { continue }
            info.rect = visible
            windows[id] = info
            changes.append(.updated(info))
        }
        return changes
    }

    public var mirrored: [ZenWindowInfo] { order.compactMap { windows[$0] }.filter(\.isMirrored) }
    /// Every window with a Zen window: `mirrored` plus transients.
    public var shown: [ZenWindowInfo] { order.compactMap { windows[$0] }.filter(\.isShown) }

    /// True while some app window is open: mirrored, or minimised (the app
    /// still runs; it sits in the Dock). Drives `ZenLastWindowWatch`.
    public var hasOpenAppWindows: Bool { windows.values.contains { $0.isOpenAppWindow } }

    /// Applies one agent message. Bodies that are not about windows give no changes.
    public mutating func apply(_ body: Seemless_V1_Envelope.OneOf_Body) -> [Change] {
        switch body {
        case .windowSnapshot(let snap): return applySnapshot(snap.windows)
        case .windowAdded(let added): return upsert(added.window).map { [$0] } ?? []
        case .windowUpdated(let upd): return update(upd.window, changed: upd.changed).map { [$0] } ?? []
        case .windowRemoved(let rem):
            guard windows.removeValue(forKey: rem.id) != nil else { return [] }
            order.removeAll { $0 == rem.id }
            return [.removed(rem.id)]
        default: return []
        }
    }

    /// After a (re)connect the agent sends a full snapshot and the host
    /// discards what it had (docs/06).
    private mutating func applySnapshot(_ list: [Seemless_V1_Window]) -> [Change] {
        var next: [UInt64: ZenWindowInfo] = [:]
        var nextOrder: [UInt64] = []
        for w in list {
            guard nextOrder.count < Self.maxWindows else { rejected += 1; continue }
            guard let info = validated(w), next[info.id] == nil else { rejected += 1; continue }
            next[info.id] = info
            nextOrder.append(info.id)
        }
        var changes: [Change] = []
        for id in order where next[id] == nil { changes.append(.removed(id)) }
        for id in nextOrder {
            let info = next[id]!
            if let old = windows[id] {
                if old != info { changes.append(.updated(info)) }
            } else {
                changes.append(.added(info))
            }
        }
        windows = next
        order = nextOrder
        return changes
    }

    private mutating func upsert(_ w: Seemless_V1_Window) -> Change? {
        guard let info = validated(w) else { rejected += 1; return nil }
        if let old = windows[info.id] {
            windows[info.id] = info
            return old == info ? nil : .updated(info)
        }
        guard windows.count < Self.maxWindows else { rejected += 1; return nil }
        windows[info.id] = info
        order.append(info.id)
        return .added(info)
    }

    /// `WindowUpdated` is field-masked: only the fields in `changed` count.
    private mutating func update(_ w: Seemless_V1_Window, changed: [Seemless_V1_WindowField]) -> Change? {
        guard var info = windows[w.id] else { rejected += 1; return nil }
        let old = info
        for field in changed {
            switch field {
            case .ownerID: info.ownerID = w.ownerID
            case .kind: info.kind = w.kind
            case .rect:
                info.fullRect = Self.sanitized(w.rect)
                info.rect = info.fullRect.intersection(bounds)
            case .title: info.title = Self.plainText(w.title, max: Self.maxTitleLength)
            case .appKey: info.appKey = Self.plainText(w.appKey, max: Self.maxAppKeyLength)
            case .pid: info.pid = w.pid
            case .state: info.state = w.state
            case .flags:
                info.resizable = w.flags.resizable
                info.topmost = w.flags.topmost
                info.hasAlpha = w.flags.hasAlpha_p
            case .iconID: info.iconID = w.iconID
            default: break  // unknown fields from a newer agent are ignored
            }
        }
        guard info != old else { return nil }
        windows[w.id] = info
        return .updated(info)
    }

    private func validated(_ w: Seemless_V1_Window) -> ZenWindowInfo? {
        guard w.id != 0, w.id != w.ownerID else { return nil }
        let full = Self.sanitized(w.rect)
        return ZenWindowInfo(
            id: w.id, ownerID: w.ownerID, kind: w.kind, rect: full.intersection(bounds), fullRect: full,
            title: Self.plainText(w.title, max: Self.maxTitleLength),
            appKey: Self.plainText(w.appKey, max: Self.maxAppKeyLength),
            pid: w.pid, state: w.state, resizable: w.flags.resizable, topmost: w.flags.topmost,
            hasAlpha: w.flags.hasAlpha_p, iconID: w.iconID)
    }

    /// Largest coordinate or size accepted from the guest (Windows' own
    /// virtual-screen limit is far below this).
    public static let maxCoordinate = 1 << 20

    /// The reported rectangle with every value capped, so arithmetic on it
    /// can never overflow (the guest is untrusted).
    private static func sanitized(_ r: Seemless_V1_Rect) -> GuestRect {
        let m = maxCoordinate
        let w = Int(min(r.width, UInt32(m))), h = Int(min(r.height, UInt32(m)))
        return GuestRect(x: min(max(Int(r.x), -m), m), y: min(max(Int(r.y), -m), m), width: w, height: h)
    }

    /// Text shown in the Mac UI: no control characters, no rich text, capped.
    static func plainText(_ s: String, max: Int) -> String {
        let cleaned = String(String.UnicodeScalarView(s.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
        }))
        return String(cleaned.prefix(max))
    }
}
