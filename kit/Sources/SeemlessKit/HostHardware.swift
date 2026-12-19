import Foundation
import IOKit

/// What this Mac says about its own hardware, for the "This Mac" hardware
/// identity (`HardwareIdentity.Profile.mac`, docs/spikes/vm-identity.md):
/// model, marketing name, chip, firmware, memory type and the internal SSD's
/// model. Read once from sysctl and the IORegistry, never from environment
/// variables (D17).
///
/// **Privacy:** only model-wide facts are read. The Mac's serial number,
/// hardware UUID, provisioning UDID, region and order number
/// (`model-number`) are never read, so they cannot reach a guest. Every
/// serial and the UUID the guest sees come from the VM's own seed.
public struct HostHardware: Sendable, Equatable {
    /// `hw.model`, e.g. "Mac15,3".
    public var modelIdentifier: String?
    /// IODeviceTree:/product `product-name`, e.g. "MacBook Pro (14-inch, Nov 2023)".
    public var marketingName: String?
    /// IODeviceTree:/ `target-type`, Apple's board name, e.g. "J504".
    public var boardID: String?
    /// `machdep.cpu.brand_string`, e.g. "Apple M3".
    public var cpuBrand: String
    /// Highest CPU core clock in MHz, from the power manager's CPU cluster
    /// frequency tables (`pmgr` `voltage-states1-sram`/`voltage-states5-sram`).
    public var cpuMaxMHz: Int?
    /// IODeviceTree:/chosen `system-firmware-version`, e.g. "mBoot-20457.80.49.0.1".
    public var firmwareVersion: String?
    /// SMBIOS date (MM/DD/YYYY) for the firmware: the build date of the
    /// running macOS (`kern.version`), whose release carries the Mac's system
    /// firmware. The Mac publishes no firmware date of its own.
    public var firmwareDate: String?
    /// IODeviceTree:/chosen `dram-type`, e.g. "LPDDR5".
    public var memoryType: String?
    /// IODeviceTree:/chosen `dram-vendor`, e.g. "Micron".
    public var memoryVendor: String?
    /// The internal NVMe controller's model, e.g. "APPLE SSD AP2048Z".
    public var diskModel: String?
    /// Its firmware revision, e.g. "591.40.3".
    public var diskFirmware: String?

    public init(modelIdentifier: String? = nil, marketingName: String? = nil, boardID: String? = nil,
                cpuBrand: String = "ARM Processor", cpuMaxMHz: Int? = nil, firmwareVersion: String? = nil,
                firmwareDate: String? = nil,
                memoryType: String? = nil, memoryVendor: String? = nil, diskModel: String? = nil,
                diskFirmware: String? = nil) {
        self.modelIdentifier = modelIdentifier
        self.marketingName = marketingName
        self.boardID = boardID
        self.cpuBrand = cpuBrand
        self.cpuMaxMHz = cpuMaxMHz
        self.firmwareVersion = firmwareVersion
        self.firmwareDate = firmwareDate
        self.memoryType = memoryType
        self.memoryVendor = memoryVendor
        self.diskModel = diskModel
        self.diskFirmware = diskFirmware
    }

    /// This Mac, read once per process.
    public static let current: HostHardware = read()

    /// Reads this Mac. Values that are missing or are not a valid SMBIOS
    /// string (1–64 printable ASCII) are left nil.
    static func read() -> HostHardware {
        func clean(_ s: String?) -> String? {
            guard let s = s?.trimmingCharacters(in: .whitespaces), HardwareIdentity.isValidSMBIOSString(s) else { return nil }
            return s
        }
        let root = "IODeviceTree:/"
        var h = HostHardware()
        h.modelIdentifier = clean(sysctlString("hw.model"))
        h.cpuBrand = clean(sysctlString("machdep.cpu.brand_string")) ?? "ARM Processor"
        h.marketingName = clean(registryString(path: root + "product", key: "product-name"))
        h.boardID = clean(registryString(path: root, key: "target-type"))
        h.firmwareVersion = clean(registryString(path: root + "chosen", key: "system-firmware-version"))
        h.firmwareDate = sysctlString("kern.version").flatMap(smbiosDate(kernelVersion:))
        h.memoryType = clean(registryString(path: root + "chosen", key: "dram-type"))
        h.memoryVendor = clean(registryString(path: root + "chosen", key: "dram-vendor"))
        h.cpuMaxMHz = cpuMaxMHz()
        if let (model, firmware) = internalNVMe() {
            h.diskModel = clean(model)
            h.diskFirmware = clean(firmware)
        }
        return h
    }

    // MARK: Derived

    /// The marketing family: the marketing name before " (", e.g. "MacBook Pro".
    public var family: String? {
        guard let name = marketingName else { return nil }
        let base = name.split(separator: "(", maxSplits: 1).first.map { $0.trimmingCharacters(in: .whitespaces) } ?? name
        return base.isEmpty ? nil : base
    }

    /// SMBIOS chassis type for this kind of Mac: Notebook (0x0A) for
    /// MacBooks, All in One (0x0D) for iMacs, Mini PC (0x23) for the Mac
    /// mini, Desktop (0x03) otherwise.
    public var chassisType: UInt8 {
        let name = (marketingName ?? modelIdentifier ?? "").lowercased()
        if name.hasPrefix("macbook") { return 0x0A }
        if name.hasPrefix("imac") { return 0x0D }
        if name.hasPrefix("mac mini") || name.hasPrefix("macmini") { return 0x23 }
        return 0x03
    }

    /// "Darwin Kernel Version 27.4.0: Fri Dec  4 23:55:32 PST 2026; …" →
    /// "12/04/2026".
    static func smbiosDate(kernelVersion: String) -> String? {
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard let m = kernelVersion.firstMatch(of: /: \w{3} (\w{3}) +(\d{1,2}) [\d:]+ \w+ (\d{4});/),
              let month = months.firstIndex(of: String(m.1)), let day = Int(m.2), let year = Int(m.3),
              (1...31).contains(day), (2000...2999).contains(year) else { return nil }
        return String(format: "%02d/%02d/%04d", month + 1, day, year)
    }

    // MARK: Reading

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else { return nil }
        return String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    /// A device-tree property: NUL-terminated bytes (`Data`) or a string.
    static func registryString(path: String, key: String) -> String? {
        let entry = IORegistryEntryFromPath(kIOMainPortDefault, path)
        guard entry != 0 else { return nil }
        defer { IOObjectRelease(entry) }
        return registryValue(entry, key: key).flatMap(stringValue)
    }

    static func registryValue(_ entry: io_registry_entry_t, key: String) -> Any? {
        IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
    }

    static func stringValue(_ value: Any) -> String? {
        if let s = value as? String { return s }
        if let d = value as? Data {
            let bytes = d.prefix { $0 != 0 }
            return bytes.isEmpty ? nil : String(decoding: bytes, as: UTF8.self)
        }
        return nil
    }

    /// The highest frequency in the CPU clusters' tables, in MHz. Entries
    /// are (frequency Hz, voltage) pairs of little-endian UInt32.
    static func cpuMaxMHz() -> Int? {
        guard let pmgr = firstDeviceTreeEntry(named: "pmgr") else { return nil }
        defer { IOObjectRelease(pmgr) }
        var best = 0
        for key in ["voltage-states1-sram", "voltage-states5-sram"] {
            guard let data = registryValue(pmgr, key: key) as? Data else { continue }
            best = max(best, maxFrequencyMHz(data))
        }
        return (500...6000).contains(best) ? best : nil
    }

    static func maxFrequencyMHz(_ table: Data) -> Int {
        let bytes = [UInt8](table)
        var best = 0
        var i = 0
        while i + 4 <= bytes.count {
            let hz = UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24
            best = max(best, Int(hz / 1_000_000))
            i += 8
        }
        return best
    }

    private static func firstDeviceTreeEntry(named name: String) -> io_registry_entry_t? {
        let root = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/")
        guard root != 0 else { return nil }
        defer { IOObjectRelease(root) }
        var iterator: io_iterator_t = 0
        guard IORegistryEntryCreateIterator(root, kIODeviceTreePlane, IOOptionBits(kIORegistryIterateRecursively), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            var buffer = [CChar](repeating: 0, count: 128)
            if IORegistryEntryGetName(entry, &buffer) == KERN_SUCCESS,
               String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) == name {
                return entry
            }
            IOObjectRelease(entry)
        }
        return nil
    }

    /// Model and firmware revision of the first NVMe controller whose model
    /// says "APPLE" (the internal SSD). Its serial number is not read.
    static func internalNVMe() -> (String?, String?)? {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IONVMeController"), &iterator) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iterator) }
        while case let entry = IOIteratorNext(iterator), entry != 0 {
            defer { IOObjectRelease(entry) }
            let model = registryValue(entry, key: "Model Number").flatMap(stringValue)?.trimmingCharacters(in: .whitespaces)
            guard let model, model.uppercased().hasPrefix("APPLE") else { continue }
            let firmware = registryValue(entry, key: "Firmware Revision").flatMap(stringValue)?.trimmingCharacters(in: .whitespaces)
            return (model, firmware)
        }
        return nil
    }
}
