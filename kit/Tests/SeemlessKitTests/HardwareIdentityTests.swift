import Foundation
import Testing
@testable import SeemlessKit

/// The hardware identity: always the Mac the VM runs on (owner, D21;
/// docs/spikes/vm-identity.md).
@Suite struct HardwareIdentityTests {
    static let seed = "00112233445566778899aabbccddeeff"
    static let mac = "02:00:00:aa:bb:cc"

    static let mbp = HostHardware(
        modelIdentifier: "Mac16,5", marketingName: "MacBook Pro (16-inch, 2024)", boardID: "J616cAP",
        cpuBrand: "Apple M4 Max", cpuMaxMHz: 4512, firmwareVersion: "mBoot-20457.80.49.0.1", firmwareDate: "12/04/2026",
        memoryType: "LPDDR5X", memoryVendor: "Micron", diskModel: "APPLE SSD AP2048Z", diskFirmware: "591.40.3")

    func command(seed: String? = HardwareIdentityTests.seed, features: QEMUFeatures = [.nvmeModel],
                 host: HostHardware = HardwareIdentityTests.mbp) -> QEMUCommand {
        QEMUCommand(
            config: VMConfig(cpuCount: 4, memoryMiB: 8192, macAddress: Self.mac, hardwareIdentity: HardwareIdentity(seed: seed)),
            stack: HostStack(prefix: URL(filePath: "/p", directoryHint: .isDirectory)),
            files: VMFiles(directory: URL(filePath: "/vm", directoryHint: .isDirectory)),
            run: RunPaths(directory: URL(filePath: "/r", directoryHint: .isDirectory)),
            options: LaunchOptions(display: .headless),
            features: features, host: host)
    }

    @Test func reportsTheHostMac() {
        let c = command()
        let v = c.identity
        let a = c.arguments
        #expect(v.manufacturer == "Apple Inc.")
        #expect(v.product == "MacBook Pro (16-inch, 2024)")
        #expect(v.family == "MacBook Pro")
        #expect(v.chassisType == 0x0A)
        #expect(v.acpiOEMID == "APPLE ")
        #expect(v.acpiOEMTableID == "MAC165  ")
        // Model identifiers have commas: QEMU options double them.
        #expect(a.contains("type=1,manufacturer=Apple Inc.,product=MacBook Pro (16-inch,, 2024),version=Mac16,,5"
            + ",serial=\(v.systemSerial),uuid=\(v.uuid),sku=Mac16,,5,family=MacBook Pro"))
        #expect(a.contains("type=2,manufacturer=Apple Inc.,product=J616cAP,version=Mac16,,5,serial=\(v.boardSerial)"))
        #expect(a.contains("type=4,manufacturer=Apple,version=Apple M4 Max,max-speed=4512,current-speed=4512"))
        #expect(a.contains("type=17,manufacturer=Micron,loc_pfx=LPDDR5X"))
        #expect(a.contains("virt,highmem=on,x-oem-id=APPLE ,x-oem-table-id=MAC165  "))
        #expect(a.contains("file=/r/smbios-type0.bin") && a.contains("file=/r/smbios-type3.bin"))
        // The SSD model without the Mac's capacity code; serial from the seed.
        #expect(a.contains("nvme,drive=sys,serial=\(v.diskSerial),model=APPLE SSD,firmware-rev=591.40.3,bootindex=1"))
        for s in a where s.contains("QEMU") || s.contains("BOCHS") || s.contains("BXPC") || s.contains("Contoso") {
            Issue.record("left: \(s)")
        }
    }

    @Test func alwaysOnWithNoSettings() throws {
        // A fresh VM has a seed; there is nothing to switch.
        #expect(VMConfig().hardwareIdentity.seed?.count == 32)
        // Old configs: the switch, the Contoso profile and the overrides are
        // ignored, the seed is kept.
        let old = #"{"enabled":false,"profile":"laptop","seed":"00112233445566778899aabbccddeeff","manufacturer":"Contoso","model":"X","macOUI":"a0b1c2"}"#
        let id = try JSONDecoder().decode(HardwareIdentity.self, from: Data(old.utf8))
        #expect(id == HardwareIdentity(seed: Self.seed))
        let encoded = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
        #expect(encoded == #"{"seed":"00112233445566778899aabbccddeeff"}"#)
        // The old NIC OUI no longer changes the MAC.
        let json = #"{"name":"x","cpuCount":2,"memoryMiB":4096,"diskSizeGiB":64,"macAddress":"02:00:00:00:00:01","hardwareIdentity":\#(old)}"#
        let c = try JSONDecoder().decode(VMConfig.self, from: Data(json.utf8))
        #expect(c.effectiveMACAddress == "02:00:00:00:00:01")
    }

    @Test func vmsWithoutASeedGetAStableOneFromTheirMAC() throws {
        let json = #"{"name":"x","cpuCount":2,"memoryMiB":4096,"diskSizeGiB":64,"macAddress":"02:00:00:00:00:01"}"#
        let c = try JSONDecoder().decode(VMConfig.self, from: Data(json.utf8))
        #expect(c.hardwareIdentity.seed == nil)
        let a = c.hardwareIdentity.values(host: Self.mbp, macAddress: c.macAddress)
        let b = try JSONDecoder().decode(VMConfig.self, from: Data(json.utf8)).hardwareIdentity.values(host: Self.mbp, macAddress: c.macAddress)
        let other = c.hardwareIdentity.values(host: Self.mbp, macAddress: "02:00:00:00:00:02")
        #expect(a == b)
        #expect(a.systemSerial != other.systemSerial && a.uuid != other.uuid)
        #expect(c.hardwareIdentity.effectiveSeed(macAddress: c.macAddress).wholeMatch(of: /[0-9a-f]{32}/) != nil)
    }

    @Test func roundTrips() throws {
        let c = VMConfig(name: "x", hardwareIdentity: HardwareIdentity(seed: Self.seed))
        let back = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c))
        #expect(back.hardwareIdentity == c.hardwareIdentity)
    }

    @Test func withoutPatchTheDiskKeepsQEMUsModel() {
        let a = command(features: []).arguments
        #expect(a.contains { $0.hasPrefix("nvme,drive=sys,serial=") && !$0.contains("model=") })
        #expect(!a.contains { $0.contains("x-hypervisor-vendor-id") })
    }

    @Test func withPatch0005TheFADTNamesNoHypervisor() {
        let a = command(features: [.nvmeModel, .hypervisorVendorID]).arguments
        #expect(a.contains("virt,highmem=on,x-oem-id=APPLE ,x-oem-table-id=MAC165  ,x-hypervisor-vendor-id="))
    }

    @Test func serialsComeFromTheSeedNotTheHost() {
        let a = command().identity
        let otherMac = command(host: HostHardware(modelIdentifier: "Mac14,3", cpuBrand: "Apple M2")).identity
        let otherVM = command(seed: "ffeeddccbbaa99887766554433221100").identity
        // Another Mac: other names, same serials. Another VM: other serials.
        #expect(otherMac.version == "Mac14,3" && otherMac.cpuVersion == "Apple M2")
        #expect(a.systemSerial == otherMac.systemSerial && a.uuid == otherMac.uuid && a.diskSerial == otherMac.diskSerial)
        #expect(a.systemSerial != otherVM.systemSerial && a.uuid != otherVM.uuid && a.diskSerial != otherVM.diskSerial)
        #expect(a.systemSerial.count == 10 && a.boardSerial.count == 15 && a.diskSerial.count == 16)
        #expect(a.systemSerial.allSatisfy { $0.isUppercase || $0.isNumber } && !a.systemSerial.contains("I") && !a.systemSerial.contains("O"))
        // RFC 4122 version 4, variant 10xx.
        #expect(a.uuid.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil)
    }

    @Test func kernelBuildDateBecomesTheBIOSDate() {
        #expect(HostHardware.smbiosDate(kernelVersion: "Darwin Kernel Version 27.4.0: Fri Dec  4 23:55:32 PST 2026; root:xnu-13432.80.42~45/RELEASE_ARM64_T8122") == "12/04/2026")
        #expect(HostHardware.smbiosDate(kernelVersion: "Darwin Kernel Version 25.0.0: Mon Aug 25 21:17:51 PDT 2025; root:x") == "08/25/2025")
        #expect(HostHardware.smbiosDate(kernelVersion: "garbage") == nil)
        // No date from the host: no date string at all.
        let t0 = [UInt8](command(host: HostHardware(cpuBrand: "Apple M1", firmwareVersion: "mBoot-1")).supportFiles[0].contents)
        #expect(t0[8] == 0 && strings(t0) == ["Apple Inc.", "mBoot-1"])
    }

    @Test func biosIsTheMacsFirmware() {
        let files = command().supportFiles
        #expect(files.map(\.url.lastPathComponent) == ["smbios-type0.bin", "smbios-type3.bin"])
        let t0 = [UInt8](files[0].contents)
        #expect(t0[0] == 0 && t0[1] == 0x18 && t0[2] == 0 && t0[3] == 0)
        #expect(strings(t0) == ["Apple Inc.", "mBoot-20457.80.49.0.1", "12/04/2026"])
        #expect(t0[4] == 1 && t0[5] == 2 && t0[8] == 3)  // vendor, version, date
        #expect(t0[0x14] == 0xFF && t0[0x15] == 0xFF)    // release not given as major.minor
        #expect(t0[0x13] & 0x10 == 0)                    // not a virtual machine
        #expect(t0[0x13] & 0x08 != 0)                    // UEFI
        let t3 = [UInt8](files[1].contents)
        #expect(t3[0] == 3 && t3[1] == 0x16 && t3[2] == 0x00 && t3[3] == 0x03)
        #expect(t3[5] == 0x0A)                           // Notebook
        let v = command().identity
        #expect(strings(t3) == ["Apple Inc.", "Mac16,5", v.systemSerial, "Mac16,5"])
        #expect(t3[8] == 0)                              // no asset tag string
        #expect(t3[0x15] == 4)                           // SKU is the 4th string
    }

    @Test func fallsBackWhenTheHostSaysLittle() {
        let c = command(host: HostHardware(cpuBrand: "Apple M1"))
        let v = c.identity
        #expect(v.product == "Mac" && v.family == "Mac" && v.chassisType == 0x03)
        #expect(v.diskModel == "APPLE SSD" && v.memoryLocator == "LPDDR5" && v.memoryManufacturer == "Apple Inc.")
        #expect(c.arguments.contains("type=4,manufacturer=Apple,version=Apple M1"))
    }

    @Test func chassisFollowsTheKindOfMac() {
        #expect(HostHardware(marketingName: "MacBook Air (13-inch, M3, 2024)").chassisType == 0x0A)
        #expect(HostHardware(marketingName: "iMac (24-inch, 2024)").chassisType == 0x0D)
        #expect(HostHardware(marketingName: "Mac mini (2024)").chassisType == 0x23)
        #expect(HostHardware(marketingName: "Mac Studio (2025)").chassisType == 0x03)
        #expect(HostHardware(marketingName: "Mac Studio (2025)").family == "Mac Studio")
    }

    @Test func cpuFrequencyTablesParse() {
        // (Hz, voltage) little-endian UInt32 pairs: 815 MHz, 4056 MHz.
        let table = Data([0x00, 0x2c, 0xa3, 0x30, 0x16, 0x03, 0, 0,  0x00, 0xa6, 0xc1, 0xf1, 0x9f, 0x03, 0, 0])
        #expect(HostHardware.maxFrequencyMHz(table) == 4056)
    }

    /// Reads this Mac (no VM): whatever it says must be usable as SMBIOS strings.
    @Test func readsThisMac() {
        let h = HostHardware.read()
        #expect(HardwareIdentity.isValidSMBIOSString(h.cpuBrand))
        for s in [h.modelIdentifier, h.marketingName, h.boardID, h.firmwareVersion, h.memoryType, h.memoryVendor, h.diskModel, h.diskFirmware].compactMap({ $0 }) {
            #expect(HardwareIdentity.isValidSMBIOSString(s), "\(s)")
        }
    }

    @Test func validation() {
        #expect(HardwareIdentity().validationErrors().isEmpty)
        #expect(HardwareIdentity(seed: nil).validationErrors().isEmpty)
        #expect(!HardwareIdentity(seed: "XYZ").validationErrors().isEmpty)
        #expect(!VMConfig(hardwareIdentity: HardwareIdentity(seed: "XYZ")).validationErrors().isEmpty)
    }

    @Test func emptyStringSetHasTwoNULs() {
        #expect(SMBIOSBlob.strings([]) == Data([0, 0]))
    }

    @Test func featureProbeParsesQEMUHelp() {
        let patched = "nvme options:\n  firmware-rev=<str>\n  model=<str>\n  serial=<str>\n"
        #expect(QEMUFeatures.parse(nvmeHelp: patched) == .nvmeModel)
        #expect(QEMUFeatures.parse(nvmeHelp: "nvme options:\n  serial=<str>\n") == [])
        let machine = "virt-10.0 options:\n  x-hypervisor-vendor-id=<string> - FADT Hypervisor Vendor Identity\n  x-oem-id=<string>\n"
        #expect(QEMUFeatures.parse(machineHelp: machine) == .hypervisorVendorID)
        #expect(QEMUFeatures.parse(machineHelp: "virt-10.0 options:\n  x-oem-id=<string>\n") == [])
    }

    /// The strings after a structure's formatted area.
    func strings(_ bytes: [UInt8]) -> [String] {
        let rest = bytes[Int(bytes[1])...]
        return rest.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
    }
}
