import Foundation

/// Windows' secure desktop in Zen (docs/05 "Elevated windows (UAC)", owner
/// 2026-12-19: Windows keeps `PromptOnSecureDesktop` on).
///
/// While a UAC prompt is up, Windows shows the secure desktop instead of
/// the user's: the scanout is a dimmed picture of the desktop with the
/// prompt on it, and no program window is really there. Zen then keeps
/// every program window's last picture and shows one "User Account
/// Control" window that draws only the prompt's rectangle from the
/// scanout, with real input mapped to it, until the secure desktop goes.
///
/// The rectangle comes from the guest (`SessionState.secure_prompt`, agent
/// 0.0.28) and is untrusted: it is clipped to the display, and one that is
/// missing, too small or (nearly) the whole display shows the whole display
/// instead (Ctrl+Alt+Del, or a prompt the agent didn't find).
public enum ZenSecurePrompt: Equatable, Sendable {
    /// The user's desktop: no prompt window.
    case none
    /// The prompt's rectangle on the display, clipped.
    case prompt(GuestRect)
    /// The secure desktop without a usable rectangle: the whole display.
    case wholeDisplay

    /// The prompt window's title (also in Mission Control and the Window menu).
    public static let title = "User Account Control"
    /// Its id among Zen's windows: never a guest window's (the agent's ids
    /// are HWNDs, below 2^32, `ZenWindowModel`).
    public static let windowID: UInt64 = 0x5EC0_0000_0000_0001
    /// The smallest rectangle believed (Windows 11's prompt is ~456×400 at 100 %).
    public static let minSize = (width: 120, height: 80)
    /// A rectangle covering this much of the display is the display.
    static let wholeFraction = 0.9

    /// What Zen shows for a `SessionState` on a display of this size. A
    /// locked session shows nothing here: the lock screen is not a prompt.
    public init(_ s: Seemless_V1_SessionState, displayWidth: Int, displayHeight: Int) {
        guard s.secureDesktop, !s.locked, displayWidth > 0, displayHeight > 0 else { self = .none; return }
        guard s.hasSecurePrompt else { self = .wholeDisplay; return }
        let p = s.securePrompt
        let display = GuestRect(x: 0, y: 0, width: displayWidth, height: displayHeight)
        let reported = GuestRect(x: Int(p.x), y: Int(p.y), width: Int(min(p.width, 1 << 15)), height: Int(min(p.height, 1 << 15)))
        let r = reported.intersection(display)
        guard r.width >= Self.minSize.width, r.height >= Self.minSize.height else { self = .wholeDisplay; return }
        let fraction = Double(r.width * r.height) / Double(displayWidth * displayHeight)
        self = fraction >= Self.wholeFraction ? .wholeDisplay : .prompt(r)
    }

    public var isActive: Bool { self != .none }

    /// The guest rectangle the window shows, nil for `.none`.
    public func rect(displayWidth: Int, displayHeight: Int) -> GuestRect? {
        switch self {
        case .none: nil
        case .prompt(let r): r
        case .wholeDisplay: GuestRect(x: 0, y: 0, width: displayWidth, height: displayHeight)
        }
    }

    /// The prompt as a Zen window (a dialog, topmost, not resizable).
    public static func windowInfo(rect: GuestRect) -> ZenWindowInfo {
        ZenWindowInfo(id: windowID, ownerID: 0, kind: .dialog, rect: rect, fullRect: rect, title: title,
                      appKey: "consent.exe", pid: 0, state: .normal, resizable: false, topmost: true,
                      hasAlpha: false, iconID: 0)
    }
}

/// Follows `SessionState`s and says what the prompt window does.
///
/// The secure desktop comes up a moment before consent.exe's dialog: on
/// 'Windows 11' (2026-12-19) the watcher saw it 0.3 s before the prompt's
/// rectangle. The whole-display fallback therefore waits `wholeDisplayGrace`
/// (program windows are held at once), so a UAC prompt never flashes the
/// whole display first; Ctrl+Alt+Del still shows it after the grace.
public struct ZenSecurePromptTracker: Sendable {
    public enum Action: Equatable, Sendable {
        case show(GuestRect)
        case move(GuestRect)
        case close
        /// Call `tick(now:)` after this many seconds.
        case checkAfter(Double)
    }

    public static let wholeDisplayGrace = 0.6

    public private(set) var state = ZenSecurePrompt.none
    private var last: Seemless_V1_SessionState?
    private var size = (width: 0, height: 0)
    /// When the secure desktop came up without a rectangle, waiting.
    private var waitingSince: Double?
    /// The host asked Windows to shut down or restart (quit, Stop VM):
    /// Windows' "Shutting down" screen is on the secure desktop too, and no
    /// prompt window is shown for it (seen when quitting, 2026-12-19).
    public private(set) var guestStopping = false
    /// The rectangle the window shows now.
    public private(set) var shown: GuestRect?

    public init() {}

    /// True while program windows should keep their last picture.
    public var holdsWindows: Bool { state.isActive }

    /// A `SessionState` arrived.
    public mutating func update(_ s: Seemless_V1_SessionState, displayWidth: Int, displayHeight: Int, now: Double) -> Action? {
        last = s
        size = (displayWidth, displayHeight)
        return apply(ZenSecurePrompt(s, displayWidth: displayWidth, displayHeight: displayHeight), now: now)
    }

    /// The display changed size: the last state again against it.
    public mutating func displayChanged(width: Int, height: Int, now: Double) -> Action? {
        size = (width, height)
        guard let last else { return nil }
        return apply(ZenSecurePrompt(last, displayWidth: width, displayHeight: height), now: now)
    }

    /// The host is stopping the VM: close the window and show none until
    /// `reset()` (a new agent after a restart).
    public mutating func stopping() -> Action? {
        guestStopping = true
        return apply(state, now: 0)
    }

    /// After `.checkAfter`.
    public mutating func tick(now: Double) -> Action? { apply(state, now: now) }

    /// The agent restarted or the connection is gone: no secure desktop known.
    public mutating func reset() -> Action? {
        last = nil
        guestStopping = false
        return apply(.none, now: 0)
    }

    private mutating func apply(_ new: ZenSecurePrompt, now: Double) -> Action? {
        state = new
        var r = new.rect(displayWidth: size.width, displayHeight: size.height)
        if new == .wholeDisplay, shown == nil, !guestStopping {
            // Wait for the prompt's rectangle before showing everything.
            let since = waitingSince ?? now
            waitingSince = since
            let left = Self.wholeDisplayGrace - (now - since)
            if left > 0 { return .checkAfter(left) }
        } else if new != .wholeDisplay {
            waitingSince = nil
        }
        if !new.isActive || guestStopping { r = nil }
        defer { shown = r }
        switch (shown, r) {
        case (nil, nil): return nil
        case (_?, nil): return .close
        case (nil, let r?): return .show(r)
        case (let old?, let r?): return old == r ? nil : .move(r)
        }
    }
}
