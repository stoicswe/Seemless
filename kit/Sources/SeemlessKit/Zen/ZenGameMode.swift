import CoreGraphics
import Foundation

// Game mode (WP7.1, docs/05 "Mode transitions" and "Game mode"): a Windows
// game that goes full screen in Zen goes full screen on the Mac like a
// native game: its Mac window enters macOS full screen (its own Space) and
// shows the whole guest display, scaled to fit with the aspect ratio kept.

/// When Zen enters and leaves game mode. Pure logic, fed with the agent's
/// `FullscreenState` and `ForegroundChanged` and the user's own full-screen
/// actions; every process that shows Zen windows (single-process Zen, each
/// per-app host, the broker that drives the display size) runs its own copy
/// on the same events, so they agree.
///
/// - Seamless → Game: a fullscreen-class window (`FullscreenState.id`) has
///   been in front for `enterDelay`: the guest's foreground window, or the
///   front-most window by the agent's z-order (`FullscreenState.in_front`,
///   agent 0.0.32). A game a launcher starts while the Mac has another app
///   in front can't take Windows' foreground (Windows' foreground lock;
///   Zen's `Deactivate` gave it to the agent's sink), yet it covers the
///   screen: Rainbow Six Extraction through FineWine's Play, 2026-12-20.
/// - Game → Seamless: the window closes or loses fullscreen (the game quit
///   or went windowed), or the user leaves macOS full screen. Another window
///   taking the foreground doesn't leave: the game keeps its Space, as a
///   native Mac game does when the user switches apps.
/// - The user leaving full screen is respected: the same window doesn't
///   enter again until the game resizes it (its rectangle or display mode
///   changes, or it stops being full screen) or the user enters full screen
///   on it again (as FineWine's "Mac full screen" does).
/// - When the game runs at the desktop's own mode (not `exclusive`), Zen asks
///   the guest for a display the size of the Mac screen (`resize`). The game
///   may take a moment to follow, so losing fullscreen within `resizeGrace`
///   of that request doesn't leave game mode. A window that doesn't follow
///   leaves game mode, the display goes back, and it is never resized again.
///   A game's own mode change (`exclusive`) is never fought.
public struct ZenGameMode: Sendable, Equatable {
    public static let enterDelay = 0.5
    public static let resizeGrace = 3.0

    public enum Action: Sendable, Equatable {
        /// Enter game mode for this window. `resize`: ask the guest for a
        /// display the size of the Mac screen (only the process that drives
        /// the display size does).
        case enter(id: UInt64, resize: Bool)
        /// Leave game mode. `restoreDisplay`: ask for the normal Zen display
        /// size again (a resize was asked for on entry).
        case leave(id: UInt64, restoreDisplay: Bool)
        /// Ask for the normal Zen display size again, game mode not being
        /// active: the user left full screen earlier (the game kept its
        /// size meanwhile, as in FineWine) and now the game left full
        /// screen or closed.
        case restoreDisplay
        /// Call `tick` after this many seconds.
        case checkAfter(Double)
    }

    /// The fullscreen-class window the agent reports (0: none).
    public private(set) var fullscreen: UInt64 = 0
    /// The display mode is the game's own (`FullscreenState.exclusive`).
    public private(set) var exclusive = false
    /// The guest's foreground window.
    public private(set) var foreground: UInt64 = 0
    /// The agent says `fullscreen` is in front (front-most in its z-order,
    /// or the foreground window). Older agents never set it.
    public private(set) var inFront = false
    /// Since when `fullscreen` has been in front (candidate for entering).
    private var candidateSince: Double?
    /// The window in game mode, if any.
    public private(set) var active: UInt64?
    /// A resize was asked for when `active` entered.
    public private(set) var resized = false
    /// While set, a loss of fullscreen doesn't leave (the game follows the
    /// display the resize asked for).
    private var graceUntil: Double?
    /// The user left full screen on this window: no automatic entry while
    /// it stays the fullscreen window.
    public private(set) var dismissed: UInt64?
    /// Windows that didn't follow a display resize.
    public private(set) var keepsDisplay: Set<UInt64> = []
    /// The user left full screen while the display had the game's size: it
    /// stays so (the game's window keeps its size, now an ordinary Zen
    /// window) and goes back when the game stops being full screen.
    public private(set) var owesDisplay = false

    public init() {}

    public var isActive: Bool { active != nil }

    // MARK: Events

    public mutating func fullscreenChanged(id: UInt64, exclusive: Bool, inFront: Bool = false, now: Double) -> [Action] {
        var out: [Action] = []
        if id != fullscreen, dismissed != nil, dismissed != id { dismissed = nil }
        if id == 0 { dismissed = nil }
        if dismissed == nil, owesDisplay, active == nil, id != fullscreen {
            owesDisplay = false
            out.append(.restoreDisplay)
        }
        // The game changed its display mode: a resize of its own.
        if id != 0, id == dismissed, id == fullscreen, exclusive != self.exclusive { dismissed = nil }
        fullscreen = id
        self.exclusive = id == 0 ? false : exclusive
        self.inFront = id != 0 && inFront
        return out + evaluate(now: now)
    }

    /// The window's rectangle in the guest changed (`WindowUpdated`). Only
    /// matters after the user left full screen: the game resizing its
    /// window lets it enter again.
    public mutating func windowResized(id: UInt64, now: Double) -> [Action] {
        guard dismissed == id else { return [] }
        dismissed = nil
        return evaluate(now: now)
    }

    public mutating func foregroundChanged(id: UInt64, now: Double) -> [Action] {
        foreground = id
        return evaluate(now: now)
    }

    /// A window closed.
    public mutating func windowRemoved(id: UInt64, now: Double) -> [Action] {
        keepsDisplay.remove(id)
        var out: [Action] = []
        if dismissed == id {
            dismissed = nil
            if owesDisplay { owesDisplay = false; out.append(.restoreDisplay) }
        }
        if fullscreen == id { fullscreen = 0; exclusive = false; inFront = false }
        if foreground == id { foreground = 0 }
        if active == id { out.append(leave()) }
        out += evaluate(now: now)
        return out
    }

    /// A new window list (the agent restarted or the host reconnected): the
    /// agent sends the current `FullscreenState` again after it.
    public mutating func snapshot(now: Double) -> [Action] {
        fullscreen = 0
        exclusive = false
        inFront = false
        dismissed = nil
        keepsDisplay = []
        // The agent re-sends the game's state: if it is still full screen
        // and in front it enters again (asking for its size); if not, the
        // display goes back.
        let owed = owesDisplay
        owesDisplay = false
        return (owed ? [.restoreDisplay] : []) + evaluate(now: now)
    }

    /// The timer from `.checkAfter` fired.
    public mutating func tick(now: Double) -> [Action] { evaluate(now: now) }

    /// The user left macOS full screen on the game's window (green button,
    /// Control-Command-F, Window ▸ Exit Full Screen). Not called when Zen
    /// itself took the window out of full screen.
    public mutating func userLeftFullScreen(id: UInt64, now: Double) -> [Action] {
        guard active == id else { return [] }
        dismissed = id
        // The game keeps the screen-sized display: putting the display back
        // would resize its window, which counts as the game resizing it and
        // would enter again at once. It goes back when the game stops being
        // full screen (`restoreDisplay`).
        owesDisplay = owesDisplay || resized
        resized = false
        return [leave()]
    }

    /// The user put the fullscreen window into macOS full screen themself
    /// (after leaving it): game mode again, with no resize.
    public mutating func userEnteredFullScreen(id: UInt64, now: Double) -> [Action] {
        guard active == nil, id == fullscreen, id != 0 else { return [] }
        dismissed = nil
        candidateSince = nil
        active = id
        // The display still has the game's size if the user left earlier:
        // leaving again later puts it back.
        resized = owesDisplay
        owesDisplay = false
        graceUntil = nil
        return []
    }

    // MARK: Decisions

    private mutating func leave() -> Action {
        let id = active ?? 0
        let restore = resized
        active = nil
        resized = false
        graceUntil = nil
        candidateSince = nil
        return .leave(id: id, restoreDisplay: restore)
    }

    private mutating func evaluate(now: Double) -> [Action] {
        if let id = active {
            // Like a native Mac game, it keeps its Space while the user
            // works elsewhere: the foreground moving away doesn't leave.
            if fullscreen == id {
                graceUntil = nil                         // it followed (or never left)
                return []
            }
            if let until = graceUntil {
                if now < until - 1e-9 { return [.checkAfter(until - now)] }
                keepsDisplay.insert(id)                  // didn't follow the resize
            }
            return [leave()] + evaluate(now: now)
        }
        guard fullscreen != 0, foreground == fullscreen || inFront, dismissed != fullscreen else {
            candidateSince = nil
            return []
        }
        guard let since = candidateSince else {
            candidateSince = now
            return [.checkAfter(Self.enterDelay)]
        }
        if now - since < Self.enterDelay - 1e-9 { return [.checkAfter(Self.enterDelay - (now - since))] }
        candidateSince = nil
        let id = fullscreen
        let resize = !exclusive && !keepsDisplay.contains(id)
        active = id
        // Owed from an earlier user exit: the display has the game's size
        // already, and leaving puts it back either way.
        resized = resize || owesDisplay
        owesDisplay = false
        graceUntil = resize ? now + Self.resizeGrace : nil
        return [.enter(id: id, resize: resize)]
    }
}

/// Where game mode draws the guest display in its full-screen window: as
/// large as fits, centred, aspect ratio kept (black bars on the sides or at
/// top and bottom), and how a point there maps back to a guest pixel.
public struct ZenLetterbox: Sendable, Equatable {
    /// The guest display in pixels.
    public var guestWidth: Int
    public var guestHeight: Int
    /// The view (the full-screen window's content) in points.
    public var view: CGSize

    public init(guestWidth: Int, guestHeight: Int, view: CGSize) {
        self.guestWidth = guestWidth
        self.guestHeight = guestHeight
        self.view = view
    }

    /// The picture's rectangle in the view, in points, origin top-left.
    public var picture: CGRect {
        guard guestWidth > 0, guestHeight > 0, view.width > 0, view.height > 0 else { return .zero }
        let scale = min(view.width / CGFloat(guestWidth), view.height / CGFloat(guestHeight))
        let w = CGFloat(guestWidth) * scale, h = CGFloat(guestHeight) * scale
        return CGRect(x: (view.width - w) / 2, y: (view.height - h) / 2, width: w, height: h)
    }

    /// The guest pixel under a view point (origin top-left), clamped to the
    /// display: a click on a bar lands on the nearest edge.
    public func guestPoint(fromView p: CGPoint) -> CGPoint {
        let r = picture
        guard r.width > 0, r.height > 0 else { return .zero }
        let x = (p.x - r.minX) / r.width * CGFloat(guestWidth)
        let y = (p.y - r.minY) / r.height * CGFloat(guestHeight)
        return CGPoint(x: min(max(x, 0), CGFloat(guestWidth - 1)), y: min(max(y, 0), CGFloat(guestHeight - 1)))
    }

    /// How the picture is scaled to the screen (owner, 2026-12-15: a game
    /// rendering below the screen's resolution is upscaled with MetalFX).
    public enum Scaling: Sendable, Equatable {
        /// Sampled straight into the picture (linear filter): the game's
        /// pixels are already about as many as the screen's, or more.
        case direct
        /// MetalFX spatial upscaling from the guest display to this many
        /// screen pixels, then drawn 1:1.
        case metalFX(width: Int, height: Int)
    }

    /// Below this ratio of screen pixels to game pixels the picture is
    /// sampled directly: MetalFX would cost a pass for no visible gain.
    public static let upscaleThreshold: CGFloat = 1.1

    /// The scaling for a screen with `backingScale` pixels per point.
    public func scaling(backingScale: CGFloat) -> Scaling {
        let r = picture
        guard r.width > 0, r.height > 0, guestWidth > 0, guestHeight > 0 else { return .direct }
        let w = Int((r.width * backingScale).rounded()), h = Int((r.height * backingScale).rounded())
        guard CGFloat(w) >= CGFloat(guestWidth) * Self.upscaleThreshold,
              CGFloat(h) >= CGFloat(guestHeight) * Self.upscaleThreshold else { return .direct }
        return .metalFX(width: w, height: h)
    }

    /// The guest display size game mode asks for when the game allows it:
    /// the whole full-screen Space (not just the usable area) at Zen's
    /// scaling. Pass `fullScreenArea`, not the screen's frame: on a display
    /// with a camera housing the Space ends below it.
    public static func guestDisplaySize(forScreen screen: CGSize, pointsPerPixel: CGFloat) -> (width: Int, height: Int) {
        DisplayResize.guestSize(forContent: screen, pixelsPerPoint: 1 / max(pointsPerPixel, 0.25))
    }

    /// The size of a full-screen window on this screen, in points. On a
    /// display with a camera housing (`safeAreaTop` > 0) macOS puts
    /// full-screen windows below it: 1512×949 of 1512×982 on a 14-inch
    /// MacBook Pro, measured with CGWindowList; the band it leaves is the
    /// menu bar's height (`frame.maxY − visibleFrame.maxY`, 33 pt), one more
    /// than `safeAreaInsets.top` (32). If the menu bar hides itself (no
    /// band in `visibleFrame`), `safeAreaTop` rounded up plus one. Windows
    /// must see this size, or its picture is letterboxed into it and, for a
    /// game that keeps the whole display, clicks land low (FineWine,
    /// docs/project-information/23 "camera housing").
    public static func fullScreenArea(frame: CGRect, visibleFrame: CGRect, safeAreaTop: CGFloat) -> CGSize {
        guard safeAreaTop > 0 else { return frame.size }
        let menuBar = frame.maxY - visibleFrame.maxY
        let band = menuBar > safeAreaTop - 1e-6 ? menuBar : safeAreaTop.rounded(.up) + 1
        return CGSize(width: frame.width, height: max(frame.height - band, 1))
    }
}
