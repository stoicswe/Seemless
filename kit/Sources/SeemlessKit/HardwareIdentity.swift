import CryptoKit
import Foundation

/// The VM's hardware identity: **always the Mac it runs on** (owner,
/// 2026-12-19, D21: "It will ALWAYS be Mac hardware being reported, based
/// on the mac hardware it is really running"; "The user will not be able to
/// override this"). There is no setting: every start reads the host
/// (`HostHardware`) and reports Apple, the Mac's model, chip, firmware,
/// memory and SSD in SMBIOS, the ACPI OEM IDs and the disk's model. A VM
/// moved to another Mac reports that Mac at its next start. Survey, values
/// and limits: docs/spikes/vm-identity.md.
///
/// Only the serial numbers and the SMBIOS UUID are per VM: derived from
/// `seed`, random once per VM, so they are stable across starts, differ
/// between VMs and never are the Mac's own (which are never read).
///
/// It is **not** undetectable: the virtio devices, the guest drivers and
/// timing still show a VM. Configs from before 2026-12-19 carried an
/// on/off switch, a Contoso profile and overrides; they are ignored on
/// load, only the seed is kept, so such a VM keeps its serials.
public struct HardwareIdentity: Codable, Sendable, Equatable {
    /// 32 lowercase hex digits, random once per VM; every serial and the
    /// UUID are derived from it. nil (a VM from before the identity
    /// existed): `effectiveSeed` derives one from the VM's MAC address.
    public var seed: String?

    public init(seed: String? = HardwareIdentity.randomSeed()) {
        self.seed = seed
    }

    private enum CodingKeys: String, CodingKey { case seed }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        seed = try c.decodeIfPresent(String.self, forKey: .seed)
    }

    /// A fresh random seed.
    public static func randomSeed() -> String {
        (0..<16).map { _ in String(format: "%02x", UInt8.random(in: 0...255)) }.joined()
    }

    /// The seed the serials come from: `seed`, or for a VM without one a
    /// stable value derived from its MAC address (random per VM, kept in
    /// its config), so old VMs need no migration step.
    public func effectiveSeed(macAddress: String) -> String {
        if let seed { return seed }
        let d = SHA256.hash(data: Data("seemless-identity-mac:\(macAddress.lowercased())".utf8))
        return d.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The user-facing description (VM Settings, `vm show`, docs).
    public static let summary = """
        Windows sees the Mac it runs on: Apple, this Mac's model, chip, \
        firmware, memory and SSD, read again at every start. Serial numbers \
        and the system UUID are made up once per VM, never the Mac's. If the \
        VM moves to another Mac, Windows sees that Mac and may ask to be \
        activated again. It does not hide that Windows runs in a VM: \
        virtual devices, drivers and timing still show it.
        """

    // MARK: Validation

    public func validationErrors() -> [String] {
        if let seed, seed.wholeMatch(of: /[0-9a-f]{32}/) == nil {
            return ["hardwareIdentity.seed must be 32 lowercase hex digits"]
        }
        return []
    }

    static func isValidSMBIOSString(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && s.unicodeScalars.allSatisfy { (0x20...0x7e).contains($0.value) }
            && s.trimmingCharacters(in: .whitespaces) == s
    }

    // MARK: Resolved values

    /// Everything the identity puts on the command line.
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
        /// SMBIOS type 3 chassis type (`HostHardware.chassisType`).
        public var chassisType: UInt8
        public var biosVersion: String
        /// The running macOS build's date (`HostHardware.firmwareDate`), or empty.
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
        /// SMBIOS type 4 max/current speed in MHz; nil leaves QEMU's.
        public var cpuMaxMHz: Int?
        public var memoryManufacturer: String
        /// SMBIOS type 17 locator prefix ("LPDDR5" → "LPDDR5 0").
        public var memoryLocator: String
    }

    /// The values for this host and this VM: what the Mac says about
    /// itself (with fallbacks for anything it does not say), serials and
    /// the UUID from the seed. The CPU is the host's real chip, which is
    /// also what `-cpu host` shows Windows. The BIOS is the Mac's system
    /// firmware version (the VM's UEFI runs on it), dated by the macOS
    /// build that carries it.
    public func values(host: HostHardware, macAddress: String) -> Values {
        let hash = Self.digest(effectiveSeed(macAddress: macAddress))
        let maker = "Apple Inc."
        let identifier = host.modelIdentifier ?? "Mac"
        let cpuMaker = host.cpuBrand.split(separator: " ").first.map(String.init) ?? "Apple"
        // The SSD model without its capacity code ("APPLE SSD AP2048Z" →
        // "APPLE SSD"): the VM's disk is not the Mac's size.
        let diskModel = host.diskModel.map { $0.uppercased().hasPrefix("APPLE SSD") ? "APPLE SSD" : $0 } ?? "APPLE SSD"
        return Values(
            manufacturer: maker,
            product: host.marketingName ?? identifier,
            version: identifier,
            family: host.family ?? "Mac",
            sku: identifier,
            systemSerial: Self.serial(hash, from: 0, length: 10),
            uuid: Self.uuid(hash),
            boardProduct: host.boardID ?? identifier,
            boardVersion: identifier,
            boardSerial: Self.serial(hash, from: 10, length: 15),
            chassisType: host.chassisType,
            biosVersion: host.firmwareVersion ?? "1.0",
            biosDate: host.firmwareDate ?? "",
            biosMajor: 0xFF,
            biosMinor: 0xFF,
            // "APPLE ", as Apple's own ACPI tables say.
            acpiOEMID: Self.acpiID("Apple", length: 6),
            acpiOEMTableID: Self.acpiID(identifier, length: 8),
            diskModel: diskModel,
            diskSerial: Self.hexSerial(hash, from: 25, length: 16),
            diskFirmware: host.diskFirmware.map { String($0.prefix(8)) } ?? "1.0",
            cpuManufacturer: cpuMaker,
            cpuVersion: host.cpuBrand,
            cpuMaxMHz: host.cpuMaxMHz,
            memoryManufacturer: host.memoryVendor ?? maker,
            memoryLocator: host.memoryType ?? "LPDDR5")
    }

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
    /// An empty string is left out (string number 0).
    public static func type0(vendor: String, version: String, date: String, major: UInt8, minor: UInt8) -> Data {
        var list: [String] = []
        func index(_ s: String) -> UInt8 {
            guard !s.isEmpty else { return 0 }
            list.append(s)
            return UInt8(list.count)
        }
        var d = Data([0, 0x18, 0x00, 0x00])
        d.append(index(vendor))          // vendor string
        d.append(index(version))         // version string
        d.append(contentsOf: [0, 0])     // starting segment: 0 on UEFI systems
        d.append(index(date))            // release date string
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
        d.append(strings(list))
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
