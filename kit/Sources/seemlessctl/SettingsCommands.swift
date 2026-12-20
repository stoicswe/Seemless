import ArgumentParser
import Foundation
import SeemlessKit

/// `seemlessctl zen`: a VM's Zen settings in `vms/<name>/display.json`, the
/// same values as the app's VM menu (docs/01 D17: settings, not environment
/// variables). The VM may be running: Zen reads them when it starts.
struct ZenCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "zen",
        abstract: "Show or change a VM's Zen and keyboard settings (read when Zen starts).",
        subcommands: [Settings.self], defaultSubcommand: Settings.self)

    struct Settings: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the VM's Zen settings; options change them.",
            discussion: "Zen draws guest pixels at the VM's display scaling: standard is one Mac point per guest pixel, retina one screen pixel.")
        @OptionGroup var vm: VMSelection
        @Option(help: ArgumentHelp("Each Windows program as its own Mac app: on or off.", valueName: "on|off"))
        var appHosts: String?
        @Option(help: ArgumentHelp("Per-window capture (tier 1 atlas): on or off (off: crops of the guest screen).", valueName: "on|off"))
        var atlas: String?
        @Option(help: ArgumentHelp("Display scaling, also used by Zen: standard or retina.", valueName: "mode"))
        var scaling: String?
        @Option(help: ArgumentHelp("Windows notifications as Mac notifications: on or off.", valueName: "on|off"))
        var notifications: String?
        @Option(help: ArgumentHelp("Share the Mac clipboard with Windows (Mac → Windows): on or off.", valueName: "on|off"))
        var clipboard: String?
        @Option(help: ArgumentHelp("Keyboard: mac (⌘ shortcuts act as Ctrl, ⌘C/⌘V copy and paste) or pc (⌘ is the Windows key).", valueName: "mac|pc"))
        var keyboard: String?
        @Option(help: ArgumentHelp("Mac keyboard: a lone ⌘ tap is the Windows key (opens Start): on or off (default off).", valueName: "on|off"))
        var windowsKey: String?

        func run() async throws {
            let files = vm.files
            guard FileManager.default.fileExists(atPath: files.directory.path(percentEncoded: false)) else {
                throw ValidationError("no VM named '\(vm.name)'")
            }
            var p = DisplayPreferences.load(files)
            let before = p
            if let appHosts { p.zenAppHosts = try onOff(appHosts, "--app-hosts") }
            if let atlas { p.zenAtlas = try onOff(atlas, "--atlas") }
            if let notifications { p.notifications = try onOff(notifications, "--notifications") }
            if let clipboard { p.clipboard = try onOff(clipboard, "--clipboard") }
            if let keyboard {
                guard let k = KeyboardStyle(rawValue: keyboard) else { throw ValidationError("--keyboard must be mac or pc") }
                p.keyboard = k
            }
            if let windowsKey { p.windowsKey = try onOff(windowsKey, "--windows-key") }
            if let scaling {
                guard let s = DisplayScaling(rawValue: scaling) else { throw ValidationError("--scaling must be standard or retina") }
                p.scaling = s
            }
            if p != before { try p.save(files) }
            print("app-hosts \(p.zenAppHosts ? "on" : "off")")
            print("atlas     \(p.zenAtlas ? "on" : "off")")
            print("scaling   \(p.scaling.rawValue)")
            print("resolution \(p.resolution) (seemlessctl vm set --resolution)")
            print("notifications \(p.notifications ? "on" : "off")")
            print("clipboard \(p.clipboard ? "on" : "off") (Mac → Windows)")
            print("keyboard  \(p.keyboard.rawValue) (\(p.keyboard == .mac ? "⌘ shortcuts act as Ctrl" : "⌘ is the Windows key"))")
            print("windows-key \(p.windowsKey ? "on" : "off") (a lone ⌘ tap opens Start\(p.keyboard == .pc ? "; pc keyboard: ⌘ is always the Windows key" : ""))")
        }
    }
}

/// `seemlessctl developer`: the app's developer settings (`<root>/developer.json`),
/// the same as Settings ▸ Developer in the app.
struct DeveloperCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "developer",
        abstract: "Show or change the app's developer settings (Zen diagnostics and test drivers).")

    @Option(help: ArgumentHelp("Storage root (default: ~/Library/Application Support/Seemless).", valueName: "dir"))
    var root: String?
    @Option(help: ArgumentHelp("Log Zen diagnostics: on or off.", valueName: "on|off"))
    var zenStats: String?
    @Option(help: ArgumentHelp("Use this mock-agent socket instead of the VM's agent (absolute path).", valueName: "path"))
    var agentSocket: String?
    @Flag(help: "Use the VM's own agent again.") var clearAgentSocket = false
    @Option(help: ArgumentHelp("Synthetic input for each new Zen session: click:<title>@x,y; type:<text>; wait:<ms>.", valueName: "steps"))
    var zenScript: String?
    @Flag(help: "Remove the Zen test script.") var clearZenScript = false
    @Option(help: ArgumentHelp("Program apps minimise their first window after this many seconds, then restore it.", valueName: "s"))
    var minimizeTest: Double?
    @Flag(help: "Turn the minimise test off.") var clearMinimizeTest = false

    func validate() throws {
        if let agentSocket {
            guard agentSocket.hasPrefix("/") else { throw ValidationError("--agent-socket must be an absolute path") }
            guard agentSocket.utf8.count <= StorageLayout.maxSocketPathBytes else {
                throw ValidationError("--agent-socket is longer than \(StorageLayout.maxSocketPathBytes) bytes; use /tmp")
            }
        }
        #if !SEEMLESS_INPUT_AUTOMATION
        if zenScript != nil { throw ValidationError(InputAutomation.unavailable("--zen-script")) }
        #endif
        if let zenScript, zenScript.utf8.count > DeveloperSettings.maxScriptBytes {
            throw ValidationError("--zen-script is longer than \(DeveloperSettings.maxScriptBytes) bytes")
        }
        if let minimizeTest, !DeveloperSettings.minimizeTestRange.contains(minimizeTest) {
            throw ValidationError("--minimize-test must be \(DeveloperSettings.minimizeTestRange.lowerBound)–\(DeveloperSettings.minimizeTestRange.upperBound)")
        }
    }

    func run() async throws {
        let layout = root.map { StorageLayout(root: URL(filePath: $0, directoryHint: .isDirectory)) } ?? .default
        var s = DeveloperSettings.load(layout: layout)
        let before = s
        if let zenStats { s.zenStats = try onOff(zenStats, "--zen-stats") }
        if clearAgentSocket { s.zenAgentSocket = nil }
        if let agentSocket { s.zenAgentSocket = agentSocket }
        if clearZenScript { s.zenTestScript = nil }
        if let zenScript { s.zenTestScript = zenScript }
        if clearMinimizeTest { s.appHostMinimizeTest = nil }
        if let minimizeTest { s.appHostMinimizeTest = minimizeTest }
        if s != before { try s.save(layout: layout) }
        print("file           \(DeveloperSettings.file(layout: layout).path(percentEncoded: false))")
        print("zen-stats      \(s.zenStats ? "on" : "off")")
        print("agent-socket   \(s.zenAgentSocket ?? "(the VM's agent)")")
        print("zen-script     \(s.zenTestScript ?? "(none)")")
        print("minimize-test  \(s.appHostMinimizeTest.map { "\($0) s" } ?? "off")")
        for p in s.problems { print("ignored: \(p)") }
    }
}

private func onOff(_ value: String, _ option: String) throws -> Bool {
    switch value {
    case "on": return true
    case "off": return false
    default: throw ValidationError("\(option) must be on or off")
    }
}
