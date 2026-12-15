import AppKit
import SeemlessKit

// Real peripherals only (owner, 2026-12-15, non-optional;
// docs/spikes/real-input-only.md). Every AppKit event a Zen window, a
// per-app host or the desktop window would send to the guest passes
// `RealInputGate` first: the HID system must have delivered it, from a
// physical keyboard or pointer, and presses must not repeat like a machine.

extension NSEvent {
    /// The button or key this event presses, for the cadence check.
    private var realInputPress: RealInputGate.Press {
        switch type {
        case .leftMouseDown: .button(0)
        case .rightMouseDown: .button(1)
        case .otherMouseDown: .button(buttonNumber)
        case .keyDown: isARepeat ? .none : .key(keyCode)
        default: .none
        }
    }

    /// True if this event may reach the guest.
    var admittedForGuest: Bool {
        RealInputGate.shared.admit(cgEvent, press: realInputPress, timestamp: timestamp).isPhysical
    }
}

enum RealInput {
    /// For menu commands that send keys (Send Ctrl-Alt-Delete …): the event
    /// that triggered the command must be a real click or key, not an
    /// AppleScript or accessibility action.
    @MainActor static var currentEventIsPhysical: Bool {
        guard let e = NSApp.currentEvent else { return false }
        return RealInputGate.shared.admit(e.cgEvent, timestamp: e.timestamp).isPhysical
    }
}
