import CoreGraphics
import Foundation

// Real peripherals only (owner, 2026-12-15, non-optional; docs/spikes/real-input-only.md).
//
// Every keyboard and pointer event the app forwards to a VM is checked here
// first: it must come from the HID system (not from a process that posted a
// CGEvent), and its sender must be a physical device (`HIDDeviceClassifier`).
// The fields below were measured on this macOS with real hardware
// (2026-12-15, spike §2): real clicks and keys carry source pid 0, source
// state 1 (HID system) and the sending IOHIDEventService's registry ID in
// field 87; an event a process creates carries that process's pid.

/// The CGEvent fields that say where one event came from.
public struct InputEventOrigin: Sendable, Equatable {
    /// False when AppKit made the event itself (no CGEvent behind it).
    public var hasSystemEvent: Bool
    /// `kCGEventSourceUnixProcessID`: 0 for the HID system, else the process
    /// that created or posted the event.
    public var sourcePID: Int64
    /// `kCGEventSourceStateID`: 1 (`.hidSystemState`) for hardware.
    public var sourceStateID: Int64
    /// The registry entry ID of the IOHIDEventService that sent the event
    /// (CGEvent field 87, undocumented; measured, spike §2). 0 when absent.
    public var senderID: UInt64

    public init(hasSystemEvent: Bool = true, sourcePID: Int64, sourceStateID: Int64, senderID: UInt64) {
        self.hasSystemEvent = hasSystemEvent
        self.sourcePID = sourcePID
        self.sourceStateID = sourceStateID
        self.senderID = senderID
    }

    /// CGEvent field 87: the sender's registry ID.
    public static let senderIDField = CGEventField(rawValue: 87)

    public init(_ event: CGEvent?) {
        guard let event else {
            self.init(hasSystemEvent: false, sourcePID: 0, sourceStateID: 0, senderID: 0)
            return
        }
        let sender = Self.senderIDField.map { event.getIntegerValueField($0) } ?? 0
        self.init(sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID),
                  sourceStateID: event.getIntegerValueField(.eventSourceStateID),
                  senderID: UInt64(bitPattern: sender))
    }
}

/// Why an event does not reach the guest.
public enum InputRejection: Sendable, Equatable, CustomStringConvertible {
    /// AppKit created the event (accessibility actions, `NSApp.postEvent`).
    case noSystemEvent
    /// A process created or posted it (autoclickers, macro tools, remote
    /// desktop, Voice Control, Keyboard Viewer, Universal Control).
    case postedByProcess(pid: Int64)
    /// Not from the HID system state.
    case notHIDSystem(stateID: Int64)
    /// No sending device recorded.
    case noSender
    /// The sending device is not a physical keyboard or pointer.
    case device(DeviceRejection)
    /// A press repeated with machine regularity or at an impossible rate
    /// (`PressCadenceGuard`): firmware autoclickers and turbo buttons.
    case machineCadence

    public var description: String {
        switch self {
        case .noSystemEvent: "made by an app, not by a device"
        case .postedByProcess(let pid): "posted by process \(pid)\(processName(pid).map { " (\($0))" } ?? "")"
        case .notHIDSystem(let s): "not from the HID system (source state \(s))"
        case .noSender: "no sending device"
        case .device(let d): d.description
        case .machineCadence: "repeated with machine regularity (autoclicker)"
        }
    }
}

/// The verdict for one event.
public enum InputVerdict: Sendable, Equatable {
    case physical(senderID: UInt64)
    case rejected(InputRejection)

    public var isPhysical: Bool { if case .physical = self { true } else { false } }
}

public enum InputProvenance {
    /// The first step: did the HID system deliver this event? The sender
    /// itself is checked by `HIDDeviceClassifier` (`RealInputGate`).
    public static func check(_ origin: InputEventOrigin) -> InputVerdict {
        guard origin.hasSystemEvent else { return .rejected(.noSystemEvent) }
        guard origin.sourcePID == 0 else { return .rejected(.postedByProcess(pid: origin.sourcePID)) }
        guard origin.sourceStateID == Int64(CGEventSourceStateID.hidSystemState.rawValue) else {
            return .rejected(.notHIDSystem(stateID: origin.sourceStateID))
        }
        guard origin.senderID != 0 else { return .rejected(.noSender) }
        return .physical(senderID: origin.senderID)
    }
}

/// A process's name for log lines (`proc_name`); nil if it is gone.
func processName(_ pid: Int64) -> String? {
    guard pid > 0, pid <= Int64(Int32.max) else { return nil }
    var buf = [CChar](repeating: 0, count: 256)
    guard proc_name(Int32(pid), &buf, UInt32(buf.count)) > 0 else { return nil }
    return String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
}
