import Foundation
import Testing
@testable import SeemlessKit

// The VM page's view tabs and header chips (docs/05 "Programs view").

@Suite struct VMPageTests {
    private func scratch() throws -> VMFiles {
        let dir = FileManager.default.temporaryDirectory.appending(path: "vmpage-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return VMFiles(directory: dir)
    }

    @Test func tabsInToolbarOrder() {
        #expect(VMPageTab.allCases == [.programs, .settings, .info, .log])
        #expect(VMPageTab.allCases.map(\.symbol) == ["square.grid.2x2", "slider.horizontal.3", "info.circle", "terminal"])
        #expect(VMPageTab.allCases.filter(\.searches) == [.programs])
    }

    @Test func tabIsRememberedPerVM() throws {
        let files = try scratch()
        #expect(VMPagePreferences.load(files).tab == .programs)
        try VMPagePreferences(tab: .info).save(files)
        #expect(VMPagePreferences.load(files).tab == .info)
        try Data(#"{"tab":"files"}"#.utf8).write(to: VMPagePreferences.file(for: files))
        #expect(VMPagePreferences.load(files).tab == .programs)
        try Data("not json".utf8).write(to: VMPagePreferences.file(for: files))
        #expect(VMPagePreferences.load(files).tab == .programs)
    }

    @Test func logSettingsAreRememberedAndChecked() throws {
        let files = try scratch()
        #expect(VMPagePreferences.load(files).logSeverity == .information)
        #expect(VMPagePreferences.load(files).logChannels == ["System", "Application"])
        var p = VMPagePreferences(tab: .log)
        p.logSeverity = .warning
        p.logChannels = ["System", "Setup"]   // canonical order, as the app saves it
        try p.save(files)
        #expect(VMPagePreferences.load(files) == p)
        try Data(#"{"tab":"log","logSeverity":9,"logChannels":["Security","Seemless","System","System"]}"#.utf8).write(to: VMPagePreferences.file(for: files))
        let q = VMPagePreferences.load(files)
        #expect(q.tab == .log && q.logSeverity == .information && q.logChannels == ["System", "Seemless"])
    }

    @Test func agentChipSkipsTheProgramName() {
        #expect(VMChips.agentText("seemless-agent-svc 0.0.30 (3d32a56ce642+dirty)") == "Agent 0.0.30")
        #expect(VMChips.agentText("0.0.18 (fcc6280004e3+dirty)") == "Agent 0.0.18")
    }

    @Test func chipsForTheRunningVM() {
        var f = VMChipFacts(state: .running)
        f.inZen = true
        f.edition = "Windows 11 Pro"
        f.osBuild = "10.0.26300.9457"
        f.agentVersion = "0.0.18 (fcc6280004e3+dirty)"
        f.diskBytes = 21_474_836_480
        f.graphics = "DXMT (Metal)"
        let chips = VMChips.make(f)
        #expect(chips.map(\.kind) == [.state, .windows, .agent, .disk, .graphics])
        #expect(chips.map(\.text) == ["Running · Zen", "Windows 11 Pro · 26300", "Agent 0.0.18",
                                      VMChips.diskText(21_474_836_480), "DXMT (Metal)"])
        #expect(chips[0].tint == .green)
        #expect(chips[2].help == "Seemless guest agent 0.0.18 (fcc6280004e3+dirty)")
        #expect(chips[1].help == "Windows 11 Pro, build 10.0.26300.9457")
    }

    @Test func chipsForAStoppedVMWithoutAgent() {
        var f = VMChipFacts(state: .stopped)
        f.inZen = true  // Zen only shows while running
        f.diskBytes = 0
        let chips = VMChips.make(f)
        #expect(chips.map(\.text) == ["Stopped"])
        #expect(chips[0].tint == .neutral)
    }

    @Test func crashQuarantineAndTools() {
        var f = VMChipFacts(state: .crashed("qemu exited 1"))
        f.quarantined = true
        f.tools = ("Seemless tools installed: 0.0.18", false, false)
        let chips = VMChips.make(f)
        #expect(chips.map(\.kind) == [.state, .quarantine, .tools])
        #expect(chips[0].tint == .red && chips[0].help == "qemu exited 1")
        #expect(chips[2].text == "Tools installed" && chips[2].help == "Seemless tools installed: 0.0.18")
        f.tools = ("copying drivers", true, false)
        #expect(VMChips.make(f).last?.text == "Installing tools…")
        f.tools = ("no CD drive", false, true)
        #expect(VMChips.make(f).last?.tint == .red)
    }

    @Test func windowsText() {
        #expect(VMChips.windowsText(edition: nil, build: "10.0.26300.9457") == "Windows 11 · 26300")
        #expect(VMChips.windowsText(edition: nil, build: "10.0.19045.1") == "Windows · 19045")
        #expect(VMChips.windowsText(edition: "Windows 11 Home", build: nil) == "Windows 11 Home")
        #expect(VMChips.windowsText(edition: nil, build: "mock") == nil)
        #expect(VMChips.windowsText(edition: "  ", build: "") == nil)
        #expect(VMChips.windowsText(edition: "Bad\u{7}Name", build: nil) == nil)
        #expect(VMChips.windowsText(edition: String(repeating: "x", count: 200), build: nil)?.count == 64)
        #expect(VMChips.agentText("  ") == nil)
        #expect(VMChips.agentText("mock") == "Agent mock")
    }

    @Test func imageBuildSummary() throws {
        let files = try scratch()
        #expect(ImageBuildSummary.load(files) == nil)
        try Data(#"{"edition":"Windows 11 Pro","build":"10.0.26300.9457","iso":"x.iso"}"#.utf8)
            .write(to: files.directory.appending(path: "image-build.json"))
        #expect(ImageBuildSummary.load(files) == ImageBuildSummary(edition: "Windows 11 Pro", build: "10.0.26300.9457"))
    }

    @Test func captureWindowLaunchArgument() {
        let a = AppLaunchArguments.parse(["--capture-window", "/tmp/page.png", "--capture-after", "3"])
        #expect(a.captureWindow?.path == "/tmp/page.png")
        #expect(a.captureAfter == 3)
        #expect(a.problems.isEmpty)
        let bad = AppLaunchArguments.parse(["--capture-after", "500"])
        #expect(bad.captureAfter == 8 && bad.problems.count == 1)
    }

    @Test func quitAfterLaunchArgument() {
        #expect(AppLaunchArguments.parse(["--runner-broker", "--quit-after", "75"]).quitAfter == 75)
        #expect(AppLaunchArguments.parse([]).quitAfter == nil)
        for bad in ["0", "5000", "soon"] {
            let a = AppLaunchArguments.parse(["--quit-after", bad])
            #expect(a.quitAfter == nil && a.problems.count == 1, "\(bad)")
        }
    }
}
