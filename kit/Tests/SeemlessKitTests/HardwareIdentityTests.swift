import Foundation
import Testing
@testable import SeemlessKit

/// "Present as a physical PC" (docs/spikes/vm-identity.md).
@Suite struct HardwareIdentityTests {
    static let seed = "00112233445566778899aabbccddeeff"

    func command(_ identity: HardwareIdentity, features: QEMUFeatures = [.nvmeModel]) -> QEMUCommand {
        QEMUCommand(
            config: VMConfig(cpuCount: 4, memoryMiB: 8192, macAddress: "02:00:00:aa:bb:cc", hardwareIdentity: identity),
            stack: HostStack(prefix: URL(filePath: "/p", directoryHint: .isDirectory)),
            files: VMFiles(directory: URL(filePath: "/vm", directoryHint: .isDirectory)),
            run: RunPaths(directory: URL(filePath: "/r", directoryHint: .isDirectory)),
            options: LaunchOptions(display: .headless),
            features: features, hostCPUBrand: "Apple M4 Pro")
    }

    @Test func offByDefaultAndCommandLineUnchanged() {
        let c = command(HardwareIdentity())
        #expect(VMConfig().hardwareIdentity.enabled == false)
        #expect(c.arguments.contains("virt,highmem=on"))
        #expect(c.arguments.contains("nvme,drive=sys,serial=seemless0,bootindex=1"))
        #expect(!c.arguments.contains("-smbios"))
        #expect(c.supportFiles.isEmpty)
    }

    @Test func oldConfigsDecodeWithIdentityOff() throws {
        let json = #"{"name":"x","cpuCount":2,"memoryMiB":4096,"diskSizeGiB":64,"macAddress":"02:00:00:00:00:01"}"#
        let c = try JSONDecoder().decode(VMConfig.self, from: Data(json.utf8))
        #expect(c.hardwareIdentity == HardwareIdentity())
    }

    @Test func roundTrips() throws {
        let id = HardwareIdentity(enabled: true, profile: .desktop, seed: Self.seed, manufacturer: "Acme, Inc", macOUI: "a0b1c2")
        let c = VMConfig(name: "x", hardwareIdentity: id)
        let back = try JSONDecoder().decode(VMConfig.self, from: JSONEncoder().encode(c))
        #expect(back.hardwareIdentity == id)
    }

    @Test func enabledLaptopArguments() {
        let c = command(HardwareIdentity(enabled: true, seed: Self.seed))
        let a = c.arguments
        let v = c.identity!
        #expect(a.contains("virt,highmem=on,x-oem-id=CONTOS,x-oem-table-id=CB14A1  "))
        #expect(a.contains("nvme,drive=sys,serial=\(v.diskSerial),model=Contoso NVMe SSD,firmware-rev=41A0,bootindex=1"))
        #expect(a.contains("file=/r/smbios-type0.bin"))
        #expect(a.contains("file=/r/smbios-type3.bin"))
        #expect(a.contains("type=1,manufacturer=Contoso,product=Contoso Book 14,version=1.0,serial=\(v.systemSerial),uuid=\(v.uuid),sku=CB14-A1,family=Contoso Book"))
        #expect(a.contains("type=2,manufacturer=Contoso,product=CB14-MB,version=A01,serial=\(v.boardSerial)"))
        #expect(a.contains("type=4,manufacturer=Apple,version=Apple M4 Pro"))
        #expect(a.contains("type=17,manufacturer=Contoso,loc_pfx=LPDDR5"))
        #expect(v.chassisType == 0x0A)
        // No QEMU, BOCHS or BXPC string left in what the identity sets.
        for s in a where s.contains("QEMU") || s.contains("BOCHS") || s.contains("BXPC") { Issue.record("left: \(s)") }
    }

    @Test func withoutPatchTheDiskKeepsQEMUsModel() {
        let a = command(HardwareIdentity(enabled: true, seed: Self.seed), features: []).arguments
        #expect(a.contains { $0.hasPrefix("nvme,drive=sys,serial=") && !$0.contains("model=") })
        #expect(!a.contains { $0.contains("x-hypervisor-vendor-id") })
    }

    @Test func withPatch0005TheFADTNamesNoHypervisor() {
        let a = command(HardwareIdentity(enabled: true, seed: Self.seed), features: [.nvmeModel, .hypervisorVendorID]).arguments
        #expect(a.contains("virt,highmem=on,x-oem-id=CONTOS,x-oem-table-id=CB14A1  ,x-hypervisor-vendor-id="))
        // Off: never, even when the binary has the patch.
        let off = command(HardwareIdentity(), features: [.nvmeModel, .hypervisorVendorID]).arguments
        #expect(off.contains("virt,highmem=on"))
    }

    @Test func desktopProfileAndOverrides() {
        let v = command(HardwareIdentity(enabled: true, profile: .desktop, seed: Self.seed,
                                         manufacturer: "Acme, Inc", model: "Box 9")).identity!
        #expect(v.chassisType == 0x03)
        #expect(v.product == "Box 9")
        #expect(v.acpiOEMID == "ACMEIN")
        let a = command(HardwareIdentity(enabled: true, profile: .desktop, seed: Self.seed, manufacturer: "Acme, Inc")).arguments
        // QEMU option values double their commas.
        #expect(a.contains { $0.hasPrefix("type=1,manufacturer=Acme,, Inc,product=Acme,, Inc Mini 5,") })
    }

    @Test func serialsAreStablePerSeedAndDifferBetweenVMs() {
        let a = HardwareIdentity(enabled: true, seed: Self.seed).values(cpuBrand: "x")
        let b = HardwareIdentity(enabled: true, seed: Self.seed).values(cpuBrand: "x")
        let other = HardwareIdentity(enabled: true, seed: "ffeeddccbbaa99887766554433221100").values(cpuBrand: "x")
        #expect(a == b)
        #expect(a.systemSerial != other.systemSerial)
        #expect(a.uuid != other.uuid)
        #expect(a.diskSerial != other.diskSerial)
        #expect(a.systemSerial.count == 10 && a.boardSerial.count == 15 && a.diskSerial.count == 16)
        #expect(a.systemSerial.allSatisfy { $0.isUppercase || $0.isNumber } && !a.systemSerial.contains("I") && !a.systemSerial.contains("O"))
        // RFC 4122 version 4, variant 10xx.
        #expect(a.uuid.wholeMatch(of: /[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}/) != nil)
    }

    @Test func withSeedKeepsAnExistingSeed() {
        #expect(HardwareIdentity(seed: Self.seed).withSeed().seed == Self.seed)
        let fresh = HardwareIdentity().withSeed().seed
        #expect(fresh?.count == 32)
        #expect(fresh != HardwareIdentity().withSeed().seed)
    }

    @Test func validation() {
        #expect(HardwareIdentity().validationErrors().isEmpty)
        #expect(HardwareIdentity(enabled: true, seed: Self.seed).validationErrors().isEmpty)
        #expect(!HardwareIdentity(enabled: true).validationErrors().isEmpty)               // no seed
        #expect(!HardwareIdentity(seed: "XYZ").validationErrors().isEmpty)
        #expect(!HardwareIdentity(manufacturer: "").validationErrors().isEmpty)
        #expect(!HardwareIdentity(manufacturer: "---").validationErrors().isEmpty)        // empty OEM ID
        #expect(!HardwareIdentity(model: "tab\there").validationErrors().isEmpty)
        #expect(!HardwareIdentity(model: String(repeating: "x", count: 65)).validationErrors().isEmpty)
        #expect(!HardwareIdentity(macOUI: "02aabb").validationErrors().isEmpty)           // locally administered
        #expect(!HardwareIdentity(macOUI: "01aabb").validationErrors().isEmpty)           // multicast
        #expect(!HardwareIdentity(macOUI: "A0B1C2").validationErrors().isEmpty)           // upper case
        #expect(HardwareIdentity(macOUI: "a0b1c2").validationErrors().isEmpty)
        #expect(!VMConfig(hardwareIdentity: HardwareIdentity(enabled: true)).validationErrors().isEmpty)
    }

    @Test func macOUIReplacesTheFirstThreeBytesOnlyWhenEnabled() {
        let on = command(HardwareIdentity(enabled: true, seed: Self.seed, macOUI: "a0b1c2")).arguments
        #expect(on.contains { $0.hasSuffix("mac=a0:b1:c2:aa:bb:cc") })
        let off = command(HardwareIdentity(enabled: false, seed: Self.seed, macOUI: "a0b1c2")).arguments
        #expect(off.contains { $0.hasSuffix("mac=02:00:00:aa:bb:cc") })
        let noOUI = command(HardwareIdentity(enabled: true, seed: Self.seed)).arguments
        #expect(noOUI.contains { $0.hasSuffix("mac=02:00:00:aa:bb:cc") })
    }

    @Test func supportFilesAreValidSMBIOSStructures() {
        let files = command(HardwareIdentity(enabled: true, seed: Self.seed)).supportFiles
        #expect(files.map(\.url.lastPathComponent) == ["smbios-type0.bin", "smbios-type3.bin"])
        let t0 = [UInt8](files[0].contents)
        #expect(t0[0] == 0 && t0[1] == 0x18 && t0[2] == 0 && t0[3] == 0)
        #expect(t0[0x13] & 0x10 == 0)    // not a virtual machine
        #expect(t0[0x13] & 0x08 != 0)    // UEFI
        #expect(strings(t0) == ["Contoso", "1.4.2", "09/18/2026"])
        let t3 = [UInt8](files[1].contents)
        #expect(t3[0] == 3 && t3[1] == 0x16 && t3[2] == 0x00 && t3[3] == 0x03)
        #expect(t3[5] == 0x0A)           // Notebook
        let v = command(HardwareIdentity(enabled: true, seed: Self.seed)).identity!
        #expect(strings(t3) == ["Contoso", "1.0", v.systemSerial, "CB14-A1"])
        #expect(t3[8] == 0)              // no asset tag string
        #expect(t3[0x15] == 4)           // SKU is the 4th string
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
