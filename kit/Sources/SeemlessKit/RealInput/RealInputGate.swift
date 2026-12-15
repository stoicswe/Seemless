import CoreGraphics
import Foundation
import os
import Synchronization

/// The one check every keyboard and pointer event passes before Seemless
/// sends it to a VM (docs/spikes/real-input-only.md). Not configurable:
/// the owner made it non-optional (2026-12-15), so there is no setting,
/// launch argument or environment switch that turns it off.
///
/// Used by the desktop window, single-process Zen and every per-app host
/// (each checks the events its own process receives; the main app only
/// relays hosts it launched, `QMPRelay` peer check).
public final class RealInputGate: Sendable {
    public static let shared = RealInputGate()

    private struct State {
        var devices: [UInt64: Result<PhysicalHIDDevice, DeviceRejection>] = [:]
        var cadence = PressCadenceGuard()
        var logged: [String: Int] = [:]
    }

    private let state: Mutex<State>
    private let ancestry: @Sendable (UInt64) -> [HIDRegistryNode]
    private let creatorCheck: @Sendable (HIDDeviceCreator) -> Bool
    private let log = Logger(subsystem: "app.seemless", category: "real-input")

    /// `ancestry` and `creatorCheck` are the registry and code-signature
    /// lookups (tests pass fixtures).
    public init(ancestry: @escaping @Sendable (UInt64) -> [HIDRegistryNode] = HIDDeviceClassifier.ancestry(ofEntryID:),
                creatorCheck: @escaping @Sendable (HIDDeviceCreator) -> Bool = HIDDeviceClassifier.appleDaemonCheck,
                cadence: PressCadenceGuard.Limits = .standard) {
        self.ancestry = ancestry
        self.creatorCheck = creatorCheck
        state = Mutex(State(cadence: PressCadenceGuard(limits: cadence)))
    }

    /// Kinds of event, for the press cadence check.
    public enum Press: Sendable, Equatable {
        /// Not a press (pointer motion, scroll, a release, modifiers).
        case none
        case button(Int)
        case key(UInt16)

        var control: PressCadenceGuard.Control? {
            switch self {
            case .none: nil
            case .button(let b): "btn:\(b)"
            case .key(let k): "key:\(k)"
            }
        }
    }

    /// Checks one AppKit event's CGEvent. `press` names the button or key
    /// when the event is a press; `timestamp` is the event's own time.
    public func admit(_ event: CGEvent?, press: Press = .none, timestamp: TimeInterval) -> InputVerdict {
        admit(InputEventOrigin(event), press: press, timestamp: timestamp)
    }

    #if SEEMLESS_INPUT_AUTOMATION
    /// Developer builds only: events this process made itself pass (the
    /// `--display-type` and Zen test-script switches send AppKit events
    /// through the windows). Set only when such a switch is in use.
    private let ownEvents = Mutex(false)
    public func allowOwnProcessEventsForTesting() { ownEvents.withLock { $0 = true } }
    #endif

    public func admit(_ origin: InputEventOrigin, press: Press = .none, timestamp: TimeInterval) -> InputVerdict {
        #if SEEMLESS_INPUT_AUTOMATION
        if ownEvents.withLock({ $0 }), !origin.hasSystemEvent || origin.sourcePID == Int64(getpid()) {
            return .physical(senderID: 0)
        }
        #endif
        let first = InputProvenance.check(origin)
        guard case .physical(let sender) = first else { return note(first) }
        let cached = state.withLock { $0.devices[sender] }
        let device: Result<PhysicalHIDDevice, DeviceRejection>
        if let cached {
            device = cached
        } else {
            // Registry IDs are never reused within a boot, so a verdict holds
            // for the sender's lifetime.
            device = HIDDeviceClassifier.classify(ancestry(sender), creatorIsAppleDaemon: creatorCheck)
            state.withLock { $0.devices[sender] = device }
            if case .success(let d) = device { log.info("real input: \(d.product, privacy: .public) (\(d.transport, privacy: .public)) admitted") }
        }
        if case .failure(let why) = device { return note(.rejected(.device(why))) }
        if let control = press.control {
            let ok = state.withLock { $0.cadence.press(control, at: timestamp) }
            if !ok { return note(.rejected(.machineCadence)) }
        }
        return .physical(senderID: sender)
    }

    /// Logs a rejection, at most 5 times per reason (no flood from an autoclicker).
    private func note(_ verdict: InputVerdict) -> InputVerdict {
        guard case .rejected(let why) = verdict else { return verdict }
        let key = why.description
        let count = state.withLock { s -> Int in s.logged[key, default: 0] += 1; return s.logged[key]! }
        if count <= 5 {
            log.notice("real input: event not sent to the VM: \(key, privacy: .public)\(count == 5 ? " (further ones not logged)" : "")")
        }
        return verdict
    }
}
