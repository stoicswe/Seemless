import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SeemlessKit

// The Programs view (ListApps / Launch, agent 0.0.13; docs/06 "Apps and shell").

private func app(_ key: String, _ name: String, icon: UInt64 = 7, store: Bool = false) -> Seemless_V1_App {
    .with { $0.appKey = key; $0.name = name; $0.iconID = icon; $0.source = store ? .uwp : .startMenu }
}

private func redPNG(_ side: Int = 8) -> Data {
    let image = AppHostIcon.render(size: side) { ctx, rect in
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(rect)
    }!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

private func jsonBody(_ envelope: Seemless_V1_Envelope) throws -> JSONValue {
    try JSONDecoder().decode(JSONValue.self, from: Data(try envelope.jsonString().utf8))
}

@Suite struct GuestProgramsTests {
    static let notepad = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"

    @Test func validatesSortsAndDeduplicates() {
        let list = Seemless_V1_AppList.with {
            $0.apps = [
                app(Self.notepad, "Notepad", store: true),
                app("Microsoft.Windows.Explorer", "File Explorer"),
                app("microsoft.windows.explorer", "Explorer again"),     // same key, any case
                app("{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cmd.exe", "Command Prompt"),
                app("", "No key"),
                app("k1", "   "),
                app("k2", "Bell\u{07}"),
                app("k3\n", "Newline key"),
                app("k4", String(repeating: "n", count: GuestPrograms.maxNameBytes + 1)),
                app(String(repeating: "k", count: GuestPrograms.maxKeyBytes + 1), "Long key"),
                app("k5", "\u{202E}exe.txt\u{202C} Evil"),
            ]
        }
        let (programs, rejected) = GuestPrograms.validate(list)
        #expect(programs.map(\.name) == ["Command Prompt", "exe.txt Evil", "File Explorer", "Notepad"])
        #expect(rejected == 7)
        #expect(programs.last?.isStoreApp == true)
        #expect(programs.first?.isStoreApp == false)
        #expect(programs.last?.key == Self.notepad)
    }

    @Test func countIsCapped() {
        let list = Seemless_V1_AppList.with { l in
            l.apps = (0..<(GuestPrograms.maxCount + 5)).map { app("k\($0)", "App \($0)") }
        }
        let (programs, rejected) = GuestPrograms.validate(list)
        #expect(programs.count == GuestPrograms.maxCount)
        #expect(rejected == 5)
    }

    @Test func searchMatchesEveryWord() {
        let programs = [GuestProgram(key: "a", name: "File Explorer"), GuestProgram(key: "b", name: "Notepad"),
                        GuestProgram(key: "c", name: "Café Menu")]
        #expect(GuestPrograms.filter(programs, query: "").count == 3)
        #expect(GuestPrograms.filter(programs, query: "  file  expl ").map(\.key) == ["a"])
        #expect(GuestPrograms.filter(programs, query: "NOTE").map(\.key) == ["b"])
        #expect(GuestPrograms.filter(programs, query: "cafe").map(\.key) == ["c"])
        #expect(GuestPrograms.filter(programs, query: "file pad").isEmpty)
    }

    @Test func iconCacheKeepsOnlyCheckedPNGs() throws {
        let dir = URL(filePath: "/tmp/sgp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = GuestProgramIconCache(directory: dir)
        #expect(cache.load(1) == nil)
        #expect(throws: AppHostError.self) { try cache.store(Data("not a png".utf8), for: 1) }
        #expect(cache.load(1) == nil)
        let png = redPNG()
        try cache.store(png, for: 1)
        try cache.store(png, for: 2)
        #expect(cache.load(1) == png)
        // A file changed on disk is checked again.
        try Data("junk".utf8).write(to: cache.url(2))
        #expect(cache.load(2) == nil)
        cache.prune(keeping: [2])
        #expect(!FileManager.default.fileExists(atPath: cache.url(1).path(percentEncoded: false)))
        #expect(cache.url(0x1234).lastPathComponent == "0000000000001234.png")
    }

    @Test func listIconAndLaunchThroughTheAgent() async throws {
        let png = redPNG()
        var script = MockAgentScript()
        script.capabilities = ["core.v1", "apps.v1"]
        let list = Seemless_V1_AppList.with { $0.apps = [app(Self.notepad, "Notepad", icon: 42, store: true), app("", "bad")] }
        script.replies["listApps"] = try jsonBody(Seemless_V1_Envelope.with { $0.appList = list })
        script.replies["getIcon"] = try jsonBody(Seemless_V1_Envelope.with {
            $0.iconImage = .with { $0.iconID = 42; $0.size = 256; $0.png = png }
        })
        let dir = URL(filePath: "/tmp/sgp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let socket = dir.appending(path: "agent.sock")
        let mock = MockAgent(script: script)
        let server = Task { try await mock.serve(socket: socket) }
        var opts = AgentClient.Options(capabilities: ["core.v1", "apps.v1"])
        opts.helloTimeout = .seconds(5)
        let client = try await AgentClient.connect(socket: socket, options: opts, connectTimeout: .seconds(5))
        let (programs, rejected) = try await GuestPrograms.list(client)
        #expect(programs.map(\.name) == ["Notepad"])
        #expect(rejected == 1)
        #expect(try await GuestPrograms.iconPNG(client, iconID: 42) == png)
        await #expect(throws: AgentError.self) { try await GuestPrograms.iconPNG(client, iconID: 43) }
        try await GuestPrograms.launch(client, key: Self.notepad)
        await #expect(throws: AgentError.self) { try await GuestPrograms.launch(client, key: "") }
        await client.close()
        _ = try? await server.value
    }

    @Test func openProgramLaunchArgument() {
        let a = AppLaunchArguments.parse(["--open", "select:Windows 11", "--open-program", "Notepad"])
        #expect(a.openProgram == "Notepad")
        #expect(a.problems.isEmpty)
        let bad = AppLaunchArguments.parse(["--open-program", "\u{07}"])
        #expect(bad.openProgram == nil)
        #expect(bad.problems.count == 1)
    }
}

/// The real list from 'Windows 11' (agent 0.0.13, 2026-12-14): S = Store app.
private let windows11: [GuestProgram] = """
S|Calculator|Microsoft.WindowsCalculator_8wekyb3d8bbwe!App
S|Camera|Microsoft.WindowsCamera_8wekyb3d8bbwe!App
-|Character Map|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\charmap.exe
S|Click to Do|MicrosoftWindows.Client.CoreAI_cw5n1h2txyewy!ClickToDoApp
S|Clock|Microsoft.WindowsAlarms_8wekyb3d8bbwe!App
-|Command Prompt|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cmd.exe
-|Component Services|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\comexp.msc
-|Computer Management|Microsoft.AutoGenerated.{8ABD94FB-E7D6-84A6-A997-C918EDDE0AE5}
-|Control Panel|Microsoft.Windows.ControlPanel
-|Defragment and Optimize Drives|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\dfrgui.exe
-|Disk Cleanup|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cleanmgr.exe
-|Event Viewer|Microsoft.AutoGenerated.{BB044BFD-25B7-2FAA-22A8-6371A93E0456}
-|File Explorer|Microsoft.Windows.Explorer
S|Get Started|MicrosoftWindows.Client.CBS_cw5n1h2txyewy!WebExperienceHost
-|Live captions|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\LiveCaptions.exe
-|Local Security Policy|Microsoft.AutoGenerated.{BD3F924E-55FB-A1BA-9DE6-B50F9F2460AC}
-|Magnifier|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\magnify.exe
S|Microsoft Store|Microsoft.WindowsStore_8wekyb3d8bbwe!App
-|Narrator|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\narrator.exe
S|Notepad|Microsoft.WindowsNotepad_8wekyb3d8bbwe!App
-|ODBC Data Sources (32-bit)|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\odbcad32.exe
-|On-Screen Keyboard|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\osk.exe
S|Paint|Microsoft.Paint_8wekyb3d8bbwe!App
-|Performance Monitor|Microsoft.AutoGenerated.{8AA47365-B2B3-1961-69EB-F866E376B12F}
S|Photos|Microsoft.Windows.Photos_8wekyb3d8bbwe!App
-|Recovery Drive|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\RecoveryDrive.exe
-|Registry Editor|{F38BF404-1D43-42F2-9305-67DE0B28FC23}\\regedit.exe
-|Remote Desktop Connection|Microsoft.Windows.RemoteDesktop
-|Resource Monitor|Microsoft.AutoGenerated.{C804BBA7-FA5F-CBF7-8B55-2096E5F972CB}
-|Run|Microsoft.Windows.Shell.RunDialog
-|Services|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\services.msc
S|Settings|windows.immersivecontrolpanel_cw5n1h2txyewy!microsoft.windows.immersivecontrolpanel
S|Snipping Tool|Microsoft.ScreenSketch_8wekyb3d8bbwe!App
S|Sound Recorder|Microsoft.WindowsSoundRecorder_8wekyb3d8bbwe!App
-|System Configuration|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\msconfig.exe
-|System Information|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\msinfo32.exe
-|Task Manager|Microsoft.AutoGenerated.{923DD477-5846-686B-A659-0FCCD73851A8}
-|Task Scheduler|Microsoft.AutoGenerated.{C1C6F8AC-40A3-0F5C-146F-65A9DC70BBB4}
S|Terminal|Microsoft.WindowsTerminal_8wekyb3d8bbwe!App
-|Voice access|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\voiceaccess.exe
S|Windows Backup|MicrosoftWindows.Client.CBS_cw5n1h2txyewy!WindowsBackup
-|Windows Defender Firewall with Advanced Security|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WF.msc
-|Windows PowerShell|{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\WindowsPowerShell\\v1.0\\powershell.exe
-|Windows PowerShell (x64)|Microsoft.AutoGenerated.{335D0CCA-C277-6F8D-054D-EE7B73085310}
-|Windows PowerShell (x86)|{D65231B0-B2F1-4857-A4CE-A8E7C6EA7D27}\\WindowsPowerShell\\v1.0\\powershell.exe
S|Windows Security|Microsoft.SecHealthUI_8wekyb3d8bbwe!SecHealthUI
-|Windows Tools|Microsoft.Windows.AdministrativeTools
""".split(separator: "\n").map { line in
    let f = line.split(separator: "|", maxSplits: 2).map(String.init)
    return GuestProgram(key: f[2], name: f[1], isStoreApp: f[0] == "S")
}

@Suite struct ProgramFilterTests {
    @Test func adminToolsAreSystemTools() {
        let tools = windows11.filter { $0.kind == .systemTool }.map(\.name)
        #expect(tools == ["Character Map", "Component Services", "Computer Management", "Control Panel",
                          "Defragment and Optimize Drives", "Disk Cleanup", "Event Viewer", "Live captions",
                          "Local Security Policy", "Magnifier", "Narrator", "ODBC Data Sources (32-bit)",
                          "On-Screen Keyboard", "Performance Monitor", "Recovery Drive", "Registry Editor",
                          "Resource Monitor", "Run", "Services", "System Configuration", "System Information",
                          "Task Manager", "Task Scheduler", "Voice access",
                          "Windows Defender Firewall with Advanced Security", "Windows Tools"])
        let desktop = GuestPrograms.view(windows11, filter: .desktop, sort: .name, query: "", usage: ProgramUsage()).map(\.name)
        #expect(desktop == ["Command Prompt", "File Explorer", "Remote Desktop Connection", "Windows PowerShell",
                            "Windows PowerShell (x64)", "Windows PowerShell (x86)"])
    }

    @Test func filterCountsAndSearch() {
        var usage = ProgramUsage()
        let counts = GuestPrograms.counts(windows11, usage: usage)
        #expect(counts[.all] == 47)
        #expect(counts[.apps] == 21)
        #expect(counts[.store] == 15)
        #expect(counts[.desktop] == 6)
        #expect(counts[.systemTools] == 26)
        #expect(counts[.recent] == 0)
        usage.record("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App")
        #expect(GuestPrograms.view(windows11, filter: .apps, sort: .name, query: "note", usage: usage).map(\.name) == ["Notepad"])
        #expect(GuestPrograms.view(windows11, filter: .systemTools, sort: .name, query: "note", usage: usage).isEmpty)
    }

    @Test func recentFirst() {
        var usage = ProgramUsage()
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        usage.record("microsoft.windows.explorer", at: t0)
        usage.record("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", at: t0.addingTimeInterval(60))
        let recent = GuestPrograms.view(windows11, filter: .recent, sort: .name, query: "", usage: usage).map(\.name)
        #expect(recent == ["Notepad", "File Explorer"])
        let sorted = GuestPrograms.view(windows11, filter: .apps, sort: .recent, query: "", usage: usage).map(\.name)
        #expect(Array(sorted.prefix(3)) == ["Notepad", "File Explorer", "Calculator"])
        #expect(sorted.count == 21)
    }

    @Test func usageIsBounded() {
        var usage = ProgramUsage()
        let t0 = Date(timeIntervalSince1970: 0)
        for i in 0..<(ProgramUsage.maxEntries + 10) { usage.record("k\(i)", at: t0.addingTimeInterval(Double(i))) }
        #expect(usage.launches.count == ProgramUsage.maxEntries)
        #expect(usage.lastLaunch("k0") == nil)
        #expect(usage.lastLaunch("K\(ProgramUsage.maxEntries + 9)") != nil)
    }

    @Test func preferencesRoundTripAndTolerateUnknownValues() throws {
        let dir = URL(filePath: "/tmp/spp-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = VMFiles(directory: dir)
        #expect(ProgramPreferences.load(files) == ProgramPreferences())
        var p = ProgramPreferences(filter: .store, sort: .recent)
        p.usage.record("a", at: Date(timeIntervalSince1970: 1_700_000_000))
        try p.save(files)
        #expect(ProgramPreferences.load(files) == p)
        try Data(#"{"filter":"future","sort":"name"}"#.utf8).write(to: ProgramPreferences.file(for: files))
        #expect(ProgramPreferences.load(files).filter == .apps)
    }
}
