import Foundation

/// Typed launch arguments the app parses itself (docs/01 D17: no environment
/// switches anywhere). They replace the old `SEEMLESS_OPEN`, `SEEMLESS_ROOT`,
/// `SEEMLESS_FIRSTRUN_*`, `SEEMLESS_DISPLAY_*` and similar variables.
///
/// Two kinds:
/// - one-shot automation for checks without UI automation (`--open`,
///   `--firstrun-*`, `--display-*`): they act once in this launch and are
///   never stored, so a test run cannot leave the app opening a sheet or
///   installing Windows at every later launch;
/// - per-launch overrides of a setting (`--root`, `--prefix`,
///   `--image-assets`, `--guest-drivers`, `--drivers-url`, `--virtio-drivers-url`,
///   `--screenshot-dir`): the same values as Settings (`AppPreferences`),
///   for scripts that need a throwaway root or a relocated bundle.
///
/// Pass them after `--args`: `open Seemless.app --args --root /tmp/x --open welcome`,
/// or to `Contents/MacOS/Seemless` directly. Arguments that do not start with
/// `--` belong to AppKit (`-NSKey value`) and are skipped; an unknown or
/// invalid `--` argument is ignored and reported in `problems` (logged).
public struct AppLaunchArguments: Sendable, Equatable {
    /// `--open <action>`: what to show at launch.
    public enum OpenAction: Sendable, Equatable {
        /// The first-run flow (`welcome`), or its second step (`welcome-setup`).
        case welcome, welcomeSetup
        /// The New VM sheet: manual (`new-vm`), automatic install
        /// (`new-vm-automatic`), or with its About panel (`new-vm-about`).
        case newVM, newVMAutomatic, newVMAbout
        /// `select:<vm>`: only select the VM (screenshots of the running layout).
        case select(String)
        /// `screenshot:<vm>`: select a running VM and take a screenshot.
        case screenshot(String)
        /// `display:<vm>`: Show Display (the desktop window of an exported display).
        case display(String)
        /// `zen:<vm>`: enter Zen mode.
        case zen(String)
        /// `start:<vm>`: select the VM and start it as the Start button does
        /// (checks of what happens at start, e.g. the automatic tools install).
        case start(String)
        /// `log:<vm>`: select the VM and show its Log/Terminal view
        /// (docs/05 "Log/Terminal page").
        case log(String)

        public init?(_ text: String) {
            switch text {
            case "welcome": self = .welcome
            case "welcome-setup": self = .welcomeSetup
            case "new-vm": self = .newVM
            case "new-vm-automatic": self = .newVMAutomatic
            case "new-vm-about": self = .newVMAbout
            default:
                guard let colon = text.firstIndex(of: ":") else { return nil }
                let vm = String(text[text.index(after: colon)...])
                guard !vm.isEmpty, vm.utf8.count <= 128, !vm.contains("/") else { return nil }
                switch text[..<colon] {
                case "select": self = .select(vm)
                case "screenshot": self = .screenshot(vm)
                case "display": self = .display(vm)
                case "zen": self = .zen(vm)
                case "start": self = .start(vm)
                case "log": self = .log(vm)
                default: return nil
                }
            }
        }

        public var isWelcome: Bool { self == .welcome || self == .welcomeSetup }
        public var isNewVM: Bool { self == .newVM || self == .newVMAutomatic || self == .newVMAbout }
    }

    // Per-launch overrides of settings.
    public var root: URL?
    public var prefix: URL?
    public var imageAssets: URL?
    public var guestDrivers: URL?
    public var driversURL: URL?
    public var virtioDriversURL: URL?
    public var screenshotDirectory: URL?

    // One-shot automation.
    public var open: OpenAction?
    /// `--firstrun-iso <path>`: the first-run flow picks this ISO (and moves to step 2).
    public var firstRunISO: URL?
    /// `--firstrun-profile lean|leanXbox|fat`.
    public var firstRunProfile: InstallProfile?
    /// `--firstrun-go`: press Install Windows once ISO and drivers are ready.
    public var firstRunGo = false
    /// `--display-type <script>`: typed into the desktop window once it opens
    /// (lowercase, digits, space, `\n`, `{cmd+a}`, `{ret}`, `{wait}`, …).
    public var displayType: String?
    /// `--display-resize WxH`: content size in points, set once the window opens.
    public var displayResize: CGSize?
    /// `--display-fullscreen`: toggle full screen once the window opens.
    public var displayFullScreen = false
    /// `--display-keys <combo>`: send one `GuestKeyCombo` (e.g. `ctrlAltDelete`).
    public var displayKeys: GuestKeyCombo?
    /// `--display-delay <s>`: wait before each display action (default 1).
    public var displayDelay: Double = 1
    /// `--display-scale <points>`: Mac points per guest pixel for this launch,
    /// instead of the VM's display preference.
    public var displayScale: Double?
    /// `--display-log`: log every guest size request (also a Developer setting).
    public var displayLog = false
    /// `--zen-bench-out <dir>`: every Zen process writes one sample per
    /// display frame there (`seemlessctl bench zen`, `ZenBenchSample`).
    public var zenBenchOut: URL?
    /// `--open-program <name>`: with `--open select:<vm>`, start the program
    /// of that name from the VM's Programs grid once it has loaded, as a
    /// click on its tile does (docs/05 "Programs view").
    public var openProgram: String?
    /// `--capture-window <png>`: after `--capture-after` seconds (default
    /// 8), the app draws its main window into a PNG there, in process (no
    /// Screen Recording permission needed; glass may look flatter than on
    /// screen). For checking layouts without screen access.
    public var captureWindow: URL?
    public var captureAfter: Double = 8
    /// `--runner-broker`: started by `seemless-finewine-runner` (WP6.9). The
    /// app opens no library window and does not come forward; the runner
    /// broker (always on) serves the launch.
    public var runnerBroker = false
    /// `--quit-after <s>` (debug builds of the app only): after that many
    /// seconds the app quits through `NSApp.terminate` as ⌘Q does and takes
    /// the quit alert's first button (Shut Down / Close Programs and Quit)
    /// without showing it. For checking quit with running VMs and FineWine
    /// programs without a click. Release builds ignore it.
    public var quitAfter: Double?

    /// Unknown or invalid arguments, as messages (the app logs them).
    public var problems: [String] = []

    public init() {}

    public static let displayDelayRange: ClosedRange<Double> = 0...60
    public static let displayScaleRange: ClosedRange<Double> = 0.25...4
    public static let maxDisplayTypeBytes = 4096
    public static let maxResizePoints: Double = 16384

    /// This process's arguments, parsed once.
    public static let current = parse(Array(CommandLine.arguments.dropFirst()))

    /// Options that take a value.
    static let valued: Set<String> = [
        "root", "prefix", "image-assets", "guest-drivers", "drivers-url", "virtio-drivers-url", "screenshot-dir",
        "open", "firstrun-iso", "firstrun-profile",
        "display-type", "display-resize", "display-keys", "display-delay", "display-scale",
        "zen-bench-out", "open-program", "capture-window", "capture-after", "quit-after",
    ]
    static let flags: Set<String> = ["firstrun-go", "display-fullscreen", "display-log", "runner-broker"]

    public static func parse(_ arguments: [String],
                             currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath,
                                                         directoryHint: .isDirectory)) -> AppLaunchArguments {
        var out = AppLaunchArguments()
        var i = 0
        while i < arguments.count {
            let arg = arguments[i]
            i += 1
            guard arg.hasPrefix("--"), arg.count > 2 else {
                // AppKit's own `-Key value` pairs (and the old `-psn_…`).
                if arg.hasPrefix("-"), !arg.hasPrefix("-psn_"), i < arguments.count, !arguments[i].hasPrefix("-") { i += 1 }
                continue
            }
            var name = String(arg.dropFirst(2))
            var value: String?
            if let eq = name.firstIndex(of: "=") {
                value = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            }
            if flags.contains(name) {
                if value != nil { out.problems.append("--\(name) takes no value"); continue }
                switch name {
                case "firstrun-go": out.firstRunGo = true
                case "display-fullscreen": out.displayFullScreen = true
                case "runner-broker": out.runnerBroker = true
                default: out.displayLog = true
                }
                continue
            }
            guard valued.contains(name) else { out.problems.append("unknown argument \(arg)"); continue }
            if value == nil {
                guard i < arguments.count else { out.problems.append("--\(name) needs a value"); continue }
                value = arguments[i]
                i += 1
            }
            if let problem = out.apply(name, value!, currentDirectory: currentDirectory) {
                out.problems.append("--\(name): \(problem)")
            }
        }
        return out
    }

    /// Sets one option; returns why the value was refused.
    private mutating func apply(_ name: String, _ value: String, currentDirectory: URL) -> String? {
        func path() -> URL? {
            guard !value.isEmpty, !value.contains("\0") else { return nil }
            return URL(filePath: value, directoryHint: .isDirectory, relativeTo: currentDirectory).standardizedFileURL
        }
        switch name {
        case "capture-window":
            guard !value.isEmpty, !value.contains("\0") else { return "needs a path" }
            captureWindow = URL(filePath: value, directoryHint: .notDirectory, relativeTo: currentDirectory).standardizedFileURL
        case "quit-after":
            guard let d = Double(value), (1...3600).contains(d) else { return "seconds, 1–3600" }
            quitAfter = d
        case "capture-after":
            guard let d = Double(value), (0...120).contains(d) else { return "seconds, 0–120" }
            captureAfter = d
        case "root", "prefix", "image-assets", "guest-drivers", "screenshot-dir", "firstrun-iso", "zen-bench-out":
            guard var url = path() else { return "needs a path" }
            switch name {
            case "zen-bench-out": zenBenchOut = url
            case "root": root = url
            case "prefix": prefix = url
            case "image-assets": imageAssets = url
            case "guest-drivers": guestDrivers = url
            case "screenshot-dir": screenshotDirectory = url
            default:
                url = URL(filePath: url.path(percentEncoded: false), directoryHint: .notDirectory)
                firstRunISO = url
            }
        case "drivers-url":
            guard let u = AppPreferences.checkedURL(value) else { return "must be an http(s) URL" }
            driversURL = u
        case "virtio-drivers-url":
            guard let u = AppPreferences.checkedURL(value) else { return "must be an http(s) URL" }
            virtioDriversURL = u
        case "open":
            guard let a = OpenAction(value) else { return "unknown action \(value.debugDescription)" }
            open = a
        case "firstrun-profile":
            guard let p = InstallProfile(rawValue: value) else {
                return "one of \(InstallProfile.allCases.map(\.rawValue).joined(separator: ", "))"
            }
            firstRunProfile = p
        case "display-type":
            #if !SEEMLESS_INPUT_AUTOMATION
            return InputAutomation.unavailable("--display-type")
            #endif
            guard !value.isEmpty, value.utf8.count <= Self.maxDisplayTypeBytes else {
                return "1–\(Self.maxDisplayTypeBytes) bytes"
            }
            displayType = value.replacingOccurrences(of: "\\n", with: "\n")
        case "display-resize":
            let p = value.split(separator: "x").compactMap { Double($0) }
            guard p.count == 2, p.allSatisfy({ $0 >= 1 && $0 <= Self.maxResizePoints }) else { return "WxH in points" }
            displayResize = CGSize(width: p[0], height: p[1])
        case "display-keys":
            #if !SEEMLESS_INPUT_AUTOMATION
            return InputAutomation.unavailable("--display-keys")
            #endif
            guard let k = GuestKeyCombo(rawValue: value) else {
                return "one of \(GuestKeyCombo.allCases.map(\.rawValue).joined(separator: ", "))"
            }
            displayKeys = k
        case "display-delay":
            guard let d = Double(value), Self.displayDelayRange.contains(d) else {
                return "seconds, \(Self.displayDelayRange.lowerBound)–\(Self.displayDelayRange.upperBound)"
            }
            displayDelay = d
        case "open-program":
            guard let n = GuestPrograms.cleanName(value) else { return "a program name, 1–\(GuestPrograms.maxNameBytes) bytes" }
            openProgram = n
        case "display-scale":
            guard let s = Double(value), Self.displayScaleRange.contains(s) else {
                return "points per guest pixel, \(Self.displayScaleRange.lowerBound)–\(Self.displayScaleRange.upperBound)"
            }
            displayScale = s
        default:
            return "unknown"
        }
        return nil
    }

    /// Whether any display automation is asked for.
    public var hasDisplayActions: Bool {
        displayType != nil || displayResize != nil || displayFullScreen || displayKeys != nil
    }
}
