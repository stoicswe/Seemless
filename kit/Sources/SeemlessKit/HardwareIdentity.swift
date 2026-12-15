import CryptoKit
import Foundation

/// "Present as a physical PC" (owner request, 2026-12-14): a per-VM option,
/// off by default, that replaces the hardware identity QEMU reports with a
/// generic, self-consistent PC, so developers can test their software as if
/// it ran on a normal host. Survey and limits: docs/spikes/vm-identity.md.
///
/// It changes what the firmware tables and a few device strings say
/// (SMBIOS, ACPI OEM IDs, the disk's model and serial, optionally the NIC's
/// OUI). It is **not** undetectable: the virtio devices, the CPU, the
/// guest drivers and timing still show a VM, and some software's terms
/// forbid running in a VM. Changing it on an installed Windows can trigger
/// reactivation.
///
/// The values are fictional ("Contoso", Microsoft's documentation company)
/// and never copy a real vendor's names or serials. Serials and the UUID are
/// derived from `seed`, which is random once per VM, so they are stable
/// across starts and different between VMs.
public struct HardwareIdentity: Codable, Sendable, Equatable {
    public enum Profile: String, Codable, Sendable, CaseIterable {
        /// A thin ARM laptop (SMBIOS chassis "Notebook").
        case laptop
        /// A small ARM desktop (SMBIOS chassis "Desktop").
        case desktop
    }

    public var enabled: Bool
    public var profile: Profile
    /// 32 lowercase hex digits, random once per VM (`withSeed()`); every
    /// serial and the UUID are derived from it. Kept when the option is
    /// switched off, so switching it on again gives the same machine.
    public var seed: String?
    /// Replaces the profile's manufacturer ("Contoso") everywhere it
    /// appears (system, board, chassis, BIOS vendor, ACPI OEM ID).
    public var manufacturer: String?
    /// Replaces the profile's product name (SMBIOS system product).
    public var model: String?
    /// First three bytes of the NIC's MAC, six hex digits (e.g. `a1b2c3`),
    /// universally administered. nil keeps the VM's locally administered
    /// MAC (`02:…`): every real OUI belongs to some vendor, so Seemless
    /// does not pick one; set one you are entitled to use.
    public var macOUI: String?

    public init(enabled: Bool = false, profile: Profile = .laptop, seed: String? = nil,
                manufacturer: String? = nil, model: String? = nil, macOUI: String? = nil) {
        self.enabled = enabled
        self.profile = profile
        self.seed = seed
        self.manufacturer = manufacturer
        self.model = model
        self.macOUI = macOUI
    }

    private enum CodingKeys: String, CodingKey { case enabled, profile, seed, manufacturer, model, macOUI }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        profile = try c.decodeIfPresent(Profile.self, forKey: .profile) ?? .laptop
        seed = try c.decodeIfPresent(String.self, forKey: .seed)
        manufacturer = try c.decodeIfPresent(String.self, forKey: .manufacturer)
        model = try c.decodeIfPresent(String.self, forKey: .model)
        macOUI = try c.decodeIfPresent(String.self, forKey: .macOUI)
    }

    /// A fresh random seed.
    public static func randomSeed() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// This identity with a seed: the existing one, or a new random one.
    public func withSeed() -> HardwareIdentity {
        var copy = self
        if copy.seed == nil { copy.seed = Self.randomSeed() }
        return copy
    }

    /// The user-facing description (app setting, `vm set --help`, docs).
    public static let summary = """
        Reports a generic PC's hardware identity instead of QEMU's: firmware \
        tables (manufacturer, model, serial numbers, BIOS, chassis), ACPI \
        OEM IDs and the disk's model and serial. For testing software as if \
        it ran on a normal PC. It is not undetectable: virtual devices, \
        drivers and timing still show a VM, and some software's terms \
        forbid running in a VM. Changing it on an installed Windows may \
        trigger reactivation: take a disk snapshot first.
        """

    // MARK: Validation

    public func validationErrors() -> [String] {
        var errors: [String] = []
        if let seed, seed.wholeMatch(of: /[0-9a-f]{32}/) == nil {
            errors.append("hardwareIdentity.seed must be 32 lowercase hex digits")
        }
        if enabled, seed == nil {
            errors.append("hardwareIdentity needs a seed when enabled")
        }
        for (field, value) in [("manufacturer", manufacturer), ("model", model)] {
            guard let value else { continue }
            if !Self.isValidSMBIOSString(value) {
                errors.append("hardwareIdentity.\(field) must be 1-64 printable ASCII characters")
            } else if field == "manufacturer", Self.acpiID(value, length: 6).trimmingCharacters(in: .whitespaces).isEmpty {
                errors.append("hardwareIdentity.manufacturer needs at least one letter or digit")
            }
        }
        if let macOUI {
            if macOUI.wholeMatch(of: /[0-9a-f]{6}/) == nil {
                errors.append("hardwareIdentity.macOUI must be six lowercase hex digits")
            } else if let first = UInt8(macOUI.prefix(2), radix: 16), first & 0x03 != 0 {
                errors.append("hardwareIdentity.macOUI must be a universally administered unicast OUI (low two bits of the first byte clear)")
            }
        }
        return errors
    }

    static func isValidSMBIOSString(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.unicodeScalars.allSatisfy { (0x20...0x7e).contains($0.value) }
            && s.trimmingCharacters(in: .whitespaces) == s
    }

    // MARK: Resolved values

    /// Everything the identity puts on the command line, resolved from the
    /// profile, the overrides and the seed.
    public struct Values: Sendable, Equatable {
        public var manufacturer: String
        public var product: String
        public var version: String
        public var family: String
        public var sku: String
        public var systemSerial: String
        public var uuid: String
        public var boardProduct: String
        public var boardVersion: String
        public var boardSerial: String
        /// SMBIOS type 3 chassis type: 0x0A Notebook, 0x03 Desktop.
        public var chassisType: UInt8
        public var biosVersion: String
        public var biosDate: String
        public var biosMajor: UInt8
        public var biosMinor: UInt8
        /// 6 and 8 characters, space padded (ACPI table headers).
        public var acpiOEMID: String
        public var acpiOEMTableID: String
        public var diskModel: String
        public var diskSerial: String
        public var diskFirmware: String
        public var cpuManufacturer: String
        public var cpuVersion: String
        public var memoryManufacturer: String
    }

    /// The resolved values. `cpuBrand` is the host's real chip name
    /// (`hostCPUBrand`): `-cpu host` shows Windows the real CPU, so SMBIOS
    /// says the same instead of QEMU's "virt-10.0".
    public func values(cpuBrand: String) -> Values {
        let hash = Self.digest(seed ?? "")
        let maker = manufacturer ?? "Contoso"
        let product: String
        let family: String
        let sku: String
        let board: String
        let chassis: UInt8
        switch profile {
        case .laptop:
            product = model ?? "\(maker) Book 14"
            family = "\(maker) Book"
            sku = "CB14-A1"
            board = "CB14-MB"
            chassis = 0x0A
        case .desktop:
            product = model ?? "\(maker) Mini 5"
            family = "\(maker) Mini"
            sku = "CM5-A1"
            board = "CM5-MB"
            chassis = 0x03
        }
        let cpuMaker = cpuBrand.split(separator: " ").first.map(String.init) ?? "ARM"
        return Values(
            manufacturer: maker,
            product: product,
            version: "1.0",
            family: family,
            sku: sku,
            systemSerial: Self.serial(hash, from: 0, length: 10),
            uuid: Self.uuid(hash),
            boardProduct: board,
            boardVersion: "A01",
            boardSerial: Self.serial(hash, from: 10, length: 15),
            chassisType: chassis,
            biosVersion: "1.4.2",
            biosDate: "09/18/2026",
            biosMajor: 1,
            biosMinor: 4,
            acpiOEMID: Self.acpiID(maker, length: 6),
            acpiOEMTableID: Self.acpiID(sku.replacingOccurrences(of: "-", with: ""), length: 8),
            diskModel: "\(maker) NVMe SSD",
            diskSerial: Self.hexSerial(hash, from: 25, length: 16),
            diskFirmware: "41A0",
            cpuManufacturer: cpuMaker,
            cpuVersion: cpuBrand,
            memoryManufacturer: maker)
    }

    /// The MAC the NIC gets: `macOUI` + the VM's own last three bytes.
    public func macAddress(base: String) -> String {
        guard enabled, let macOUI, macOUI.count == 6 else { return base }
        let oui = stride(from: 0, to: 6, by: 2).map { i -> String in
            let start = macOUI.index(macOUI.startIndex, offsetBy: i)
            return String(macOUI[start..<macOUI.index(start, offsetBy: 2)])
        }
        let tail = base.split(separator: ":").suffix(3).map(String.init)
        return (oui + tail).joined(separator: ":")
    }

    /// The host chip's name (`machdep.cpu.brand_string`, e.g. "Apple M4 Pro").
    public static let hostCPUBrand: String = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return "ARM Processor" }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buffer, &size, nil, 0) == 0 else { return "ARM Processor" }
        let s = String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        return isValidSMBIOSString(s) ? s : "ARM Processor"
    }()

    // MARK: Derivation

    /// 64 bytes of stable pseudo-random material from the seed.
    static func digest(_ seed: String) -> [UInt8] {
        let a = SHA256.hash(data: Data("seemless-identity-1:\(seed)".utf8))
        let b = SHA256.hash(data: Data("seemless-identity-2:\(seed)".utf8))
        return Array(a) + Array(b)
    }

    /// Upper-case serial without the easily confused I and O.
    static func serial(_ hash: [UInt8], from: Int, length: Int) -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ0123456789")
        return String((0..<length).map { alphabet[Int(hash[from + $0]) % alphabet.count] })
    }

    static func hexSerial(_ hash: [UInt8], from: Int, length: Int) -> String {
        (0..<(length / 2)).map { String(format: "%02X", hash[from + $0]) }.joined()
    }

    /// An RFC 4122 version 4 UUID from the hash.
    static func uuid(_ hash: [UInt8]) -> String {
        var b = Array(hash[48..<64])
        b[6] = (b[6] & 0x0F) | 0x40
        b[8] = (b[8] & 0x3F) | 0x80
        let hex = b.map { String(format: "%02x", $0) }.joined()
        let parts = [0..<8, 8..<12, 12..<16, 16..<20, 20..<32].map { r in
            String(hex[hex.index(hex.startIndex, offsetBy: r.lowerBound)..<hex.index(hex.startIndex, offsetBy: r.upperBound)])
        }
        return parts.joined(separator: "-")
    }

    /// Upper-case letters and digits of `s`, cut and space padded.
    static func acpiID(_ s: String, length: Int) -> String {
        let chars = s.uppercased().unicodeScalars.filter { ("A"..."Z").contains($0) || ("0"..."9").contains($0) }
        let id = String(String.UnicodeScalarView(chars.prefix(length)))
        return id.padding(toLength: length, withPad: " ", startingAt: 0)
    }
}

// MARK: - SMBIOS tables QEMU hardcodes

/// SMBIOS structures handed to QEMU as files (`-smbios file=`), for the two
/// tables whose key fields QEMU's `-smbios type=…` options cannot set:
/// type 0 always says "virtual machine" (characteristics extension byte 2
/// bit 4) and type 3 always says chassis "Other". With a file for a type,
/// QEMU leaves that type to the file (`smbios_have_binfile_bitmap`).
public enum SMBIOSBlob {
    /// Type 0, BIOS Information (SMBIOS 2.4 layout, 24 bytes). Handle 0x0000
    /// like QEMU's own (T0_BASE).
    public static func type0(vendor: String, version: String, date: String, major: UInt8, minor: UInt8) -> Data {
        var d = Data([0, 0x18, 0x00, 0x00])
        d.append(1)                      // vendor string
        d.append(2)                      // version string
        d.append(contentsOf: [0, 0])     // starting segment: 0 on UEFI systems
        d.append(3)                      // release date string
        d.append(0x7F)                   // ROM size: (0x7F + 1) * 64 KiB = 8 MiB
        // Characteristics: PCI (bit 7), flash upgradeable (11), boot from CD
        // (15), selectable boot (16).
        let characteristics: UInt64 = (1 << 7) | (1 << 11) | (1 << 15) | (1 << 16)
        withUnsafeBytes(of: characteristics.littleEndian) { d.append(contentsOf: $0) }
        d.append(0x01)                   // ext byte 1: ACPI
        d.append(0x0D)                   // ext byte 2: boot spec, targeted content distribution, UEFI (no VM bit)
        d.append(major)
        d.append(minor)
        d.append(contentsOf: [0xFF, 0xFF]) // no embedded controller firmware
        d.append(strings([vendor, version, date]))
        return d
    }

    /// Type 3, System Enclosure (SMBIOS 2.7 layout with SKU, 22 bytes).
    /// Handle 0x0300 like QEMU's own (T3_BASE), which type 2 points at.
    public static func type3(manufacturer: String, chassisType: UInt8, version: String, serial: String,
                             asset: String, sku: String) -> Data {
        var list: [String] = []
        func index(_ s: String) -> UInt8 {
            guard !s.isEmpty else { return 0 }
            list.append(s)
            return UInt8(list.count)
        }
        var d = Data([3, 0x16, 0x00, 0x03])
        d.append(index(manufacturer))
        d.append(chassisType)
        d.append(index(version))
        d.append(index(serial))
        d.append(index(asset))
        d.append(contentsOf: [0x03, 0x03, 0x03]) // boot-up, power supply, thermal: safe
        d.append(0x03)                           // security status: none
        d.append(contentsOf: [0, 0, 0, 0])       // OEM defined
        d.append(0)                              // height: unspecified
        d.append(1)                              // power cords
        d.append(contentsOf: [0, 0])             // no contained elements
        d.append(index(sku))
        d.append(strings(list))
        return d
    }

    /// The string set after a structure: each string NUL-terminated, then a
    /// final NUL (two NULs when there are none).
    static func strings(_ list: [String]) -> Data {
        guard !list.isEmpty else { return Data([0, 0]) }
        var d = Data()
        for s in list { d.append(Data(s.utf8)); d.append(0) }
        d.append(0)
        return d
    }
}
