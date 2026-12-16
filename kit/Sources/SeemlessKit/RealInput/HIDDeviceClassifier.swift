import Foundation
import IOKit
import Security

// Which HID senders are physical keyboards and pointers (docs/spikes/real-input-only.md §3).
//
// The rules come from this Mac's IORegistry (2026-12-15):
//   - built-in keyboard/trackpad: AppleHIDKeyboardEventDriverV2 → … →
//     AppleHIDTransportHIDDevice (Transport FIFO) → … → IOPlatformDevice "arm-io"
//   - wired USB: … → IOUSBHostInterface → IOUSBHostDevice → XHCI → arm-io
//   - Bluetooth LE keyboard: AppleUserHIDEventService → IOHIDUserDevice
//     (Transport "Bluetooth Low Energy", HIDVirtualDevice No) →
//     IOHIDResourceDeviceUserClient (creator "pid 565, BTLEServer") → IOResources
//   - WindowServer's keyboard backlight: IOHIDUserDevice, HIDVirtualDevice Yes,
//     Transport "USB" (claims USB: the transport string alone proves nothing)
// So a physical device hangs under the hardware tree, or is a userland HID
// device that Apple's own Bluetooth daemons created. Software devices
// (DriverKit virtual HID such as Karabiner's, IOHIDUserDevice from macro or
// remote-control apps) hang under IOResources/IOUserResources and fail.

/// One node of a sender's ancestry in the IOService plane, child first.
public struct HIDRegistryNode: Sendable, Equatable {
    public var className: String
    public var name: String
    public var transport: String?
    public var product: String?
    public var virtualDevice: Bool?
    /// `IOUserClientCreator`, e.g. "pid 565, BTLEServer".
    public var userClientCreator: String?

    public init(className: String, name: String = "", transport: String? = nil, product: String? = nil,
                virtualDevice: Bool? = nil, userClientCreator: String? = nil) {
        self.className = className
        self.name = name.isEmpty ? className : name
        self.transport = transport
        self.product = product
        self.virtualDevice = virtualDevice
        self.userClientCreator = userClientCreator
    }
}

/// The process that created a userland HID device.
public struct HIDDeviceCreator: Sendable, Equatable {
    public var pid: Int32
    public var name: String

    /// Parses `IOUserClientCreator` ("pid 565, BTLEServer").
    public init?(_ text: String) {
        guard text.hasPrefix("pid "), let comma = text.firstIndex(of: ",") else { return nil }
        guard let pid = Int32(text[text.index(text.startIndex, offsetBy: 4)..<comma].trimmingCharacters(in: .whitespaces)),
              pid > 0 else { return nil }
        self.pid = pid
        self.name = text[text.index(after: comma)...].trimmingCharacters(in: .whitespaces)
    }

    public init(pid: Int32, name: String) { self.pid = pid; self.name = name }
}

public enum DeviceRejection: Error, Sendable, Equatable, CustomStringConvertible {
    case notFound
    case virtualDevice(product: String)
    case softwareDevice(product: String, creator: String)
    case noHardwareParent(product: String)

    public var description: String {
        switch self {
        case .notFound: "the sending device is gone or unknown"
        case .virtualDevice(let p): "virtual device “\(p)”"
        case .softwareDevice(let p, let c): "software device “\(p)” made by \(c)"
        case .noHardwareParent(let p): "device “\(p)” has no hardware behind it"
        }
    }
}

/// A sender that passed.
public struct PhysicalHIDDevice: Sendable, Equatable {
    public var product: String
    public var transport: String
}

public enum HIDDeviceClassifier {
    /// Apple daemons that create userland HID devices for real Bluetooth
    /// peripherals, by executable path. Only these, Apple-signed.
    /// BTLEServer runs from /usr/sbin on macOS 27 (owner's Bluetooth mouse
    /// was rejected, 2026-12-15); /usr/libexec is kept for other releases.
    public static let bluetoothDaemons: [String: [String]] = [
        "BTLEServer": ["/usr/sbin/BTLEServer", "/usr/libexec/BTLEServer"],
        "bluetoothd": ["/usr/sbin/bluetoothd"],
    ]

    /// Classifies a sender from its ancestry (child first). `creatorIsAppleDaemon`
    /// checks that a userland device's creator really is the named Apple
    /// daemon (code signature and path; `appleDaemonCheck`).
    public static func classify(_ ancestry: [HIDRegistryNode],
                                creatorIsAppleDaemon: (HIDDeviceCreator) -> Bool) -> Result<PhysicalHIDDevice, DeviceRejection> {
        guard !ancestry.isEmpty else { return .failure(.notFound) }
        let product = ancestry.lazy.compactMap(\.product).first ?? ancestry[0].name
        let transport = ancestry.lazy.compactMap(\.transport).first ?? ""
        if ancestry.contains(where: { $0.virtualDevice == true }) {
            return .failure(.virtualDevice(product: product))
        }
        if let client = ancestry.first(where: { $0.className == "IOHIDResourceDeviceUserClient" }) {
            // A userland IOHIDUserDevice: allowed only for Apple's Bluetooth daemons.
            let text = client.userClientCreator ?? "an unknown process"
            guard let creator = client.userClientCreator.flatMap(HIDDeviceCreator.init),
                  bluetoothDaemons[creator.name] != nil,
                  transport.hasPrefix("Bluetooth"),
                  creatorIsAppleDaemon(creator) else {
                return .failure(.softwareDevice(product: product, creator: text))
            }
            return .success(PhysicalHIDDevice(product: product, transport: transport))
        }
        let names = Set(ancestry.map(\.className))
        if names.contains("IOResources") || names.contains("IOUserResources") {
            return .failure(.softwareDevice(product: product, creator: "a driver"))
        }
        guard names.contains("IOPlatformDevice") else { return .failure(.noHardwareParent(product: product)) }
        return .success(PhysicalHIDDevice(product: product, transport: transport))
    }

    // MARK: Reading the registry

    /// The sender's ancestry, child first, or [] if the entry is gone.
    public static func ancestry(ofEntryID id: UInt64) -> [HIDRegistryNode] {
        guard let matching = IORegistryEntryIDMatching(id) else { return [] }
        var entry = IOServiceGetMatchingService(kIOMainPortDefault, matching)
        var nodes: [HIDRegistryNode] = []
        while entry != 0, nodes.count < 64 {
            nodes.append(node(entry))
            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            IOObjectRelease(entry)
            entry = kr == KERN_SUCCESS ? parent : 0
        }
        if entry != 0 { IOObjectRelease(entry) }
        return nodes
    }

    private static func node(_ e: io_registry_entry_t) -> HIDRegistryNode {
        var cls = [CChar](repeating: 0, count: 128)
        IOObjectGetClass(e, &cls)
        var name = [CChar](repeating: 0, count: 128)
        IORegistryEntryGetName(e, &name)
        func prop(_ key: String) -> Any? { IORegistryEntryCreateCFProperty(e, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() }
        func string(_ cs: [CChar]) -> String { String(decoding: cs.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) }
        let virtual: Bool? = (prop("HIDVirtualDevice") as? NSNumber)?.boolValue
        return HIDRegistryNode(className: string(cls), name: string(name),
                               transport: prop("Transport") as? String, product: prop("Product") as? String,
                               virtualDevice: virtual, userClientCreator: prop("IOUserClientCreator") as? String)
    }

    /// True if `creator` is a running Apple-signed process at one of the
    /// daemon's known paths.
    public static func appleDaemonCheck(_ creator: HIDDeviceCreator) -> Bool {
        guard let paths = bluetoothDaemons[creator.name] else { return false }
        var buf = [CChar](repeating: 0, count: 4096)
        guard proc_pidpath(creator.pid, &buf, UInt32(buf.count)) > 0 else { return false }
        let path = String(decoding: buf.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        guard paths.contains(path) else { return false }
        var code: SecCode?
        let attrs = [kSecGuestAttributePid: NSNumber(value: creator.pid)] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attrs, [], &code) == errSecSuccess, let code else { return false }
        var req: SecRequirement?
        guard SecRequirementCreateWithString("anchor apple" as CFString, [], &req) == errSecSuccess, let req else { return false }
        return SecCodeCheckValidity(code, [], req) == errSecSuccess
    }
}
