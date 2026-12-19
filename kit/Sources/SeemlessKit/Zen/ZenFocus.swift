import Foundation

/// Zen's input model on the host (docs/05 "Input model", WP5.3): before a
/// click reaches the guest, the clicked window must be the guest's
/// foreground window, or the click lands in whatever Windows has on top
/// (testing 2026-12-13 on wp42: a click on the Notepad Zen window landed in
/// Explorer). Pure logic; `ZenSession`'s input queue runs it in order with
/// the input itself.
public struct ZenFocus: Sendable, Equatable {
    /// What the agent answered to `Activate`.
    public enum Outcome: Sendable, Equatable {
        case activated
        /// Windows kept another window in front (`Error INTERNAL`), or the
        /// window is gone (`Error INVALID`).
        case refused
        /// An agent without `Activate` (older agent, mock): fall back to
        /// `PointerFocus`, which raises without activating.
        case unsupported
        case timedOut
    }

    /// What to do with a mouse-down once the activation answered.
    public enum Decision: Sendable, Equatable {
        case send
        /// Raise with `PointerFocus`, then send (agents without `Activate`).
        case raiseThenSend
        /// Drop the press and its release: sending it would click another window.
        case drop
    }

    /// The guest's foreground window as last known (from `ForegroundChanged`
    /// or an `Activated` answer); nil when unknown or none of ours.
    public private(set) var guestForeground: UInt64?
    /// False once the agent answered `Activate` with `UNSUPPORTED`.
    public private(set) var activateSupported = true
    /// Mouse buttons whose press was dropped; their release is dropped too.
    public private(set) var droppedButtons: Set<String> = []

    public init() {}

    /// The agent reported a new foreground window (0: none of ours).
    public mutating func foregroundChanged(_ id: UInt64) { guestForeground = id == 0 ? nil : id }

    /// The host moved the guest foreground to the agent's sink (`Deactivate`).
    public mutating func deactivated() { guestForeground = nil }

    /// A press on window `id` needs an `Activate` first. Never for a
    /// transient (menu, popup, tooltip): Windows cannot make it the
    /// foreground window, so `Activate` would be refused and the click
    /// dropped; it is on top of its owner, which keeps the foreground.
    public func needsActivation(_ id: UInt64, transient: Bool = false) -> Bool {
        !transient && activateSupported && guestForeground != id
    }

    /// Records the answer to `Activate` for `id`; for a press, whether to send it.
    @discardableResult
    public mutating func activation(_ id: UInt64, _ outcome: Outcome) -> Decision {
        switch outcome {
        case .activated:
            guestForeground = id
            return .send
        case .unsupported:
            activateSupported = false
            return .raiseThenSend
        case .refused, .timedOut:
            // Who is in front is unknown now: ask again on the next press.
            guestForeground = nil
            return .drop
        }
    }

    /// The press's decision for `button` (a QEMU button name). A dropped
    /// press is remembered so its release is dropped as well.
    public mutating func press(_ button: String, _ decision: Decision) -> Bool {
        if decision == .drop { droppedButtons.insert(button); return false }
        droppedButtons.remove(button)
        return true
    }

    /// Whether the release of `button` goes to the guest.
    public mutating func release(_ button: String) -> Bool { droppedButtons.remove(button) == nil }
}

/// The guest pointer's shape (`CursorShape`, docs/05 "Pointer") as the
/// native Mac cursor to show; the app maps these to `NSCursor`s.
public enum ZenCursor: Sendable, Equatable {
    case arrow, iBeam, crosshair, pointingHand, notAllowed, contextualHelp
    case resizeLeftRight, resizeUpDown, resizeDiagonalNWSE, resizeDiagonalNESW, move
    /// Busy: the Mac has no public busy cursor, so the arrow is shown.
    case busy
    /// The guest hid its pointer: hide the Mac one until the mouse moves.
    case hidden

    public init(_ kind: Seemless_V1_CursorShape.Kind) {
        switch kind {
        case .ibeam: self = .iBeam
        case .cross: self = .crosshair
        case .hand: self = .pointingHand
        case .no: self = .notAllowed
        case .help: self = .contextualHelp
        case .sizeWe: self = .resizeLeftRight
        case .sizeNs: self = .resizeUpDown
        case .sizeNwse: self = .resizeDiagonalNWSE
        case .sizeNesw: self = .resizeDiagonalNESW
        case .sizeAll: self = .move
        case .wait, .appStarting: self = .busy
        case .hidden: self = .hidden
        // Unknown values from a newer (or hostile) guest are just an arrow.
        case .arrow, .upArrow, .unspecified, .UNRECOGNIZED: self = .arrow
        }
    }
}
