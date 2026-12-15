import Foundation
import Testing
@testable import SeemlessKit

/// Installing the tools into a VM without an agent (docs/06 "Installing
/// tools without an agent"): the CD the Mac builds, its cache, the install
/// record and the driver check new VMs rely on.
@Suite struct ToolsInstallTests {
    private func temp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString)", directoryHint: .isDirectory)
    }

    private func write(_ text: String, _ url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    /// A tools folder as build.sh stages it.
    private func makeTools(setup: Bool = true, version: String = "0.0.18 (abc123)") throws -> GuestTools {
        let root = temp("tools")
        let agent = root.appending(path: "agent")
        for f in ["seemless-agent-svc.exe", "seemless-agent.exe", "install.cmd", "uninstall.cmd"] {
            try write("MZ \(f)", agent.appending(path: f))
        }
        if setup { try write("MZ setup", agent.appending(path: GuestTools.setupName)) }
        try write("\(version)\r\n", agent.appending(path: "version.txt"))
        try write("@echo off\r\n", root.appending(path: "install.cmd"))
        return GuestTools(root: root)
    }

    /// A downloaded-drivers folder: driver folders plus a loose record file.
    private func makeDrivers() throws -> GuestDrivers {
        let root = temp("drivers")
        try write("[Version]", root.appending(path: "viogpu3d/viogpu3d.inf"))
        try write("sys", root.appending(path: "viogpu3d/viogpu3d.sys"))
        try write("[Version]", root.appending(path: "netkvm/netkvm.inf"))
        try write("[Version]", root.appending(path: "vioserial/vioser.inf"))
        try write("{}", root.appending(path: "neptune-drivers.json"))
        return GuestDrivers(root: root)
    }

    @Test func setupNeedsTheExeAndTheTopLevelScript() throws {
        #expect(try makeTools().canInstallWithoutAgent)
        #expect(try !makeTools(setup: false).canInstallWithoutAgent)
        let t = try makeTools()
        try FileManager.default.removeItem(at: t.installScript)
        #expect(!t.canInstallWithoutAgent)
    }

    @Test func cdHasTheToolsISOLayoutAndOnlyDriverFolders() throws {
        let tools = try makeTools()
        let drivers = try makeDrivers()
        let stage = temp("stage")
        try ToolsMedia.stage(tools: tools, drivers: drivers, into: stage)
        let fm = FileManager.default
        let top = try fm.contentsOfDirectory(atPath: stage.path(percentEncoded: false)).sorted()
        #expect(top == ["agent", "drivers", "install.cmd", "uninstall.cmd", "version.txt"])
        let driverFolders = try fm.contentsOfDirectory(atPath: stage.appending(path: "drivers").path(percentEncoded: false)).sorted()
        #expect(driverFolders == ["netkvm", "viogpu3d", "vioserial"])
        #expect(fm.fileExists(atPath: stage.appending(path: "agent/\(GuestTools.setupName)").path(percentEncoded: false)))
        #expect(try String(contentsOf: stage.appending(path: "version.txt"), encoding: .utf8).contains("0.0.18"))

        let bare = temp("stage")
        try ToolsMedia.stage(tools: tools, drivers: nil, into: bare)
        #expect(!fm.fileExists(atPath: bare.appending(path: "drivers").path(percentEncoded: false)))
    }

    @Test func cacheKeyFollowsToolsVersionAndDriverFiles() throws {
        let tools = try makeTools()
        let drivers = try makeDrivers()
        let k = ToolsMedia.key(tools: tools, drivers: drivers)
        #expect(k == ToolsMedia.key(tools: tools, drivers: drivers))
        #expect(k != ToolsMedia.key(tools: tools, drivers: nil))
        try write("a bigger driver file", drivers.root.appending(path: "netkvm/netkvm.sys"))
        #expect(k != ToolsMedia.key(tools: tools, drivers: drivers))
        #expect(ToolsMedia.key(tools: try makeTools(version: "0.0.19 (def)"), drivers: nil)
                != ToolsMedia.key(tools: tools, drivers: nil))
    }

    @Test func makeBuildsAnISOOnceAndReusesIt() async throws {
        let tools = try makeTools()
        let cache = temp("cache")
        let iso = try await ToolsMedia.make(tools: tools, drivers: try makeDrivers(), cache: cache)
        #expect(iso.lastPathComponent == GuestTools.isoName)
        let size = try #require(try iso.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(size > 0)
        // ISO 9660 primary volume descriptor at sector 16: "CD001" and the label.
        let data = try Data(contentsOf: iso)
        #expect(data.count > 0x8000 + 72)
        #expect(String(decoding: data[0x8001..<0x8006], as: UTF8.self) == "CD001")
        #expect(String(decoding: data[0x8028..<0x8028 + 32], as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: " \0")) == GuestTools.volumeLabel)
        let modified = try iso.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        let again = try await ToolsMedia.make(tools: tools, drivers: try makeDrivers(), cache: cache)
        #expect(again == iso)
        #expect(try again.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate == modified)
    }

    @Test func incompleteToolsAreRefused() async throws {
        await #expect(throws: ToolsMedia.MediaError.self) {
            _ = try await ToolsMedia.make(tools: try makeTools(setup: false), drivers: nil, cache: temp("cache"))
        }
    }

    @Test func recordRoundTripsAndAutoInstallRunsOncePerVersion() throws {
        let files = VMFiles(directory: temp("vm"))
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        #expect(ToolsInstallRecord.load(files) == nil)
        #expect(ToolsInstallRecord.shouldAutoInstall(nil, tools: "0.0.18 (a)"))

        let r = ToolsInstallRecord(agentVersion: nil, autoAttempt: "0.0.18 (a)", lastResult: "sent tools 0.0.18 (a)",
                                   updated: Date(timeIntervalSince1970: 1_800_000_000))
        try r.save(files)
        let back = try #require(ToolsInstallRecord.load(files))
        #expect(back == r)
        #expect(!ToolsInstallRecord.shouldAutoInstall(back, tools: "0.0.18 (a)"))
        #expect(ToolsInstallRecord.shouldAutoInstall(back, tools: "0.0.19 (b)"))

        // A damaged or oversized record counts as none.
        try Data("{not json".utf8).write(to: ToolsInstallRecord.url(files))
        #expect(ToolsInstallRecord.load(files) == nil)
        try Data(repeating: 0x20, count: 70_000).write(to: ToolsInstallRecord.url(files))
        #expect(ToolsInstallRecord.load(files) == nil)
    }

    @Test func driverSetupTakesAnExplicitFolderOnlyWithTheGraphicsDriver() async throws {
        let store = GuestDriverStore(layout: StorageLayout(root: temp("root")))
        let good = try makeDrivers()
        let d = try await GuestDriverSetup.ensure(store: store, explicit: good.root)
        #expect(d.root == good.root)
        let bad = temp("drivers")
        try write("[Version]", bad.appending(path: "netkvm/netkvm.inf"))
        await #expect(throws: GuestDriverSetup.Unavailable.self) {
            _ = try await GuestDriverSetup.ensure(store: store, explicit: bad)
        }
    }

    @Test func unavailableDriversSayWhatIsMissingAndHowToRetry() {
        let e = GuestDriverSetup.Unavailable(failures: ["Neptune: offline."], missing: ["3D graphics"])
        #expect(e.description.contains("3D graphics"))
        #expect(e.description.contains("Neptune: offline."))
        #expect(e.description.contains("seemlessctl drivers fetch"))
    }
}
