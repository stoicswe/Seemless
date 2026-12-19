import Foundation
import Testing
@testable import SeemlessKit

/// App launch arguments and app preferences: the replacements for the old
/// `SEEMLESS_*` environment switches (docs/01 D17).
@Suite struct AppLaunchArgumentsTests {
    let cwd = URL(filePath: "/work/", directoryHint: .isDirectory)

    func parse(_ args: [String]) -> AppLaunchArguments { AppLaunchArguments.parse(args, currentDirectory: cwd) }

    @Test func noArgumentsMeansNothingSet() {
        let a = parse([])
        #expect(a == AppLaunchArguments())
        #expect(a.displayDelay == 1)
        #expect(!a.hasDisplayActions)
    }

    @Test func settingOverridesAreParsedAndPathsResolved() {
        let a = parse(["--root", "/tmp/sl", "--prefix=/opt/stack", "--image-assets", "image",
                       "--guest-drivers", "../drivers", "--drivers-url", "http://127.0.0.1:8000/x.zip",
                       "--screenshot-dir", "/tmp/shots"])
        #expect(a.problems.isEmpty)
        #expect(a.root?.path(percentEncoded: false) == "/tmp/sl/")
        #expect(a.prefix?.path(percentEncoded: false) == "/opt/stack/")
        #expect(a.imageAssets?.path(percentEncoded: false) == "/work/image/")
        #expect(a.guestDrivers?.path(percentEncoded: false) == "/drivers/")
        #expect(a.driversURL?.absoluteString == "http://127.0.0.1:8000/x.zip")
        #expect(a.screenshotDirectory?.path(percentEncoded: false) == "/tmp/shots/")
    }

    @Test func openActions() {
        let cases: [(String, AppLaunchArguments.OpenAction?)] = [
            ("welcome", .welcome), ("welcome-setup", .welcomeSetup), ("new-vm", .newVM),
            ("new-vm-automatic", .newVMAutomatic), ("new-vm-about", .newVMAbout),
            ("select:win", .select("win")), ("screenshot:win", .screenshot("win")), ("log:win", .log("win")),
            ("display:my vm", .display("my vm")), ("zen:win", .zen("win")), ("start:Windows 11", .start("Windows 11")),
            ("select:", nil), ("zen:a/b", nil), ("bogus", nil), ("open:win", nil),
        ]
        for (text, want) in cases {
            #expect(AppLaunchArguments.OpenAction(text) == want, "\(text)")
        }
        #expect(AppLaunchArguments.OpenAction("welcome")?.isWelcome == true)
        #expect(AppLaunchArguments.OpenAction("new-vm-about")?.isNewVM == true)
        #expect(AppLaunchArguments.OpenAction("select:x")?.isNewVM == false)
    }

    @Test func firstRunAndDisplayAutomation() {
        let a = parse(["--open", "welcome", "--firstrun-iso", "/isos/win.iso", "--firstrun-profile", "leanXbox",
                       "--firstrun-go", "--display-type", "dir\\n{cmd+a}", "--display-resize", "1280x800",
                       "--display-fullscreen", "--display-keys", "ctrlAltDelete", "--display-delay", "2.5",
                       "--display-scale", "0.5", "--display-log"])
        #expect(a.problems.isEmpty, "\(a.problems)")
        #expect(a.open == .welcome)
        #expect(a.firstRunISO?.path(percentEncoded: false) == "/isos/win.iso")
        #expect(a.firstRunProfile == .leanXbox)
        #expect(a.firstRunGo)
        #expect(a.displayType == "dir\n{cmd+a}")
        #expect(a.displayResize == CGSize(width: 1280, height: 800))
        #expect(a.displayFullScreen)
        #expect(a.displayKeys == .ctrlAltDelete)
        #expect(a.displayDelay == 2.5)
        #expect(a.displayScale == 0.5)
        #expect(a.displayLog)
        #expect(a.hasDisplayActions)
    }

    @Test func invalidValuesAreRefusedAndReported() {
        let a = parse(["--open", "nope", "--firstrun-profile", "huge", "--display-resize", "0x10",
                       "--display-keys", "ctrlAltBanana", "--display-delay", "999", "--display-scale", "9",
                       "--drivers-url", "file:///etc/passwd", "--display-type", "", "--root", "",
                       "--firstrun-go=1", "--frobnicate", "--display-delay"])
        #expect(a.open == nil)
        #expect(a.firstRunProfile == nil)
        #expect(a.displayResize == nil)
        #expect(a.displayKeys == nil)
        #expect(a.displayDelay == 1)
        #expect(a.displayScale == nil)
        #expect(a.driversURL == nil)
        #expect(a.displayType == nil)
        #expect(a.root == nil)
        #expect(!a.firstRunGo)
        #expect(a.problems.count == 12, "\(a.problems)")
        #expect(a.problems.contains("unknown argument --frobnicate"))
        #expect(a.problems.contains("--display-delay needs a value"))
    }

    @Test func appKitArgumentsAreSkipped() {
        let a = parse(["-NSDocumentRevisionsDebugMode", "YES", "-psn_0_12345", "--open", "new-vm",
                       "-ApplePersistenceIgnoreState", "YES"])
        #expect(a.problems.isEmpty)
        #expect(a.open == .newVM)
    }

    @Test func overlongTypingScriptIsRefused() {
        let a = parse(["--display-type", String(repeating: "a", count: AppLaunchArguments.maxDisplayTypeBytes + 1)])
        #expect(a.displayType == nil)
        #expect(a.problems.count == 1)
    }
}

@Suite struct AppPreferencesTests {
    func defaults() -> (UserDefaults, String) {
        let name = "seemless-tests-\(UUID().uuidString)"
        return (UserDefaults(suiteName: name)!, name)
    }

    @Test func defaultsWhenNothingIsStored() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let p = AppPreferences.load(from: d)
        #expect(p == AppPreferences())
        #expect(p.problems.isEmpty)
        let loc = AppLocations.resolve(preferences: p, launch: AppLaunchArguments())
        #expect(loc.layout == .default)
        #expect(loc.hostStackPrefix == nil && loc.imageAssets == nil && loc.guestDrivers == nil)
        #expect(loc.driversURL == nil && loc.screenshotDirectory == nil && !loc.logDisplaySizeRequests)
    }

    @Test func roundTripsAndClearsEmptyValues() {
        let (d, name) = defaults()
        defer { d.removePersistentDomain(forName: name) }
        let p = AppPreferences(storageRoot: "/Volumes/Fast/Seemless", screenshotDirectory: "~/Pictures",
                               hostStackPrefix: "/opt/sl", imageAssets: "/src/image", guestDrivers: "/src/drivers",
                               driversURL: "https://example.test/d.zip", logDisplaySizeRequests: true)
        p.save(to: d)
        #expect(AppPreferences.load(from: d) == p)
        AppPreferences(storageRoot: "  ").save(to: d)
        #expect(AppPreferences.load(from: d) == AppPreferences())
        #expect(d.object(forKey: "Seemless.storageRoot") == nil)
        #expect(d.object(forKey: "Seemless.logDisplaySizeRequests") == nil)
    }

    @Test func checkedValuesAndProblems() {
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path(percentEncoded: false)
        #expect(AppPreferences.checkedFolder("~/Pictures")?.path(percentEncoded: false) == home + "Pictures/")
        #expect(AppPreferences.checkedFolder("relative/dir") == nil)
        #expect(AppPreferences.checkedFolder("") == nil)
        #expect(AppPreferences.checkedURL("https://h/x") != nil)
        #expect(AppPreferences.checkedURL("ftp://h/x") == nil)
        #expect(AppPreferences.checkedURL("http://") == nil)
        let bad = AppPreferences(storageRoot: "relative", driversURL: "nope")
        #expect(bad.problems == ["Storage folder must be an absolute path", "Driver download URL must be an http(s) URL"])
        // An unusable setting falls back to the default, not to a relative path.
        #expect(AppLocations.resolve(preferences: bad, launch: AppLaunchArguments()).layout == .default)
    }

    @Test func launchArgumentWinsOverSettingWinsOverDefault() {
        let p = AppPreferences(storageRoot: "/set/root", screenshotDirectory: "/set/shots", hostStackPrefix: "/set/prefix",
                               imageAssets: "/set/image", guestDrivers: "/set/drivers", driversURL: "https://set.test/d.zip")
        let fromSettings = AppLocations.resolve(preferences: p, launch: AppLaunchArguments())
        #expect(fromSettings.layout.root.path(percentEncoded: false) == "/set/root/")
        #expect(fromSettings.hostStackPrefix?.path(percentEncoded: false) == "/set/prefix/")
        #expect(fromSettings.imageAssets?.path(percentEncoded: false) == "/set/image/")
        #expect(fromSettings.guestDrivers?.path(percentEncoded: false) == "/set/drivers/")
        #expect(fromSettings.driversURL?.host == "set.test")
        #expect(fromSettings.screenshotDirectory?.path(percentEncoded: false) == "/set/shots/")

        let a = AppLaunchArguments.parse(["--root", "/arg/root", "--prefix", "/arg/prefix", "--drivers-url",
                                          "http://127.0.0.1:9/d.zip", "--display-log"])
        let fromArgs = AppLocations.resolve(preferences: p, launch: a)
        #expect(fromArgs.layout.root.path(percentEncoded: false) == "/arg/root/")
        #expect(fromArgs.hostStackPrefix?.path(percentEncoded: false) == "/arg/prefix/")
        #expect(fromArgs.imageAssets?.path(percentEncoded: false) == "/set/image/")
        #expect(fromArgs.driversURL?.host == "127.0.0.1")
        #expect(fromArgs.logDisplaySizeRequests)
    }

    @Test func virtioDriversURLFromArgumentOrSetting() {
        let a = AppLaunchArguments.parse(["--virtio-drivers-url", "http://127.0.0.1:8766/v.rpm"])
        #expect(a.virtioDriversURL?.absoluteString == "http://127.0.0.1:8766/v.rpm")
        #expect(AppLaunchArguments.parse(["--virtio-drivers-url", "file:///etc/passwd"]).virtioDriversURL == nil)
        let p = AppPreferences(virtioDriversURL: "https://set.test/v.rpm")
        #expect(AppLocations.resolve(preferences: p, launch: AppLaunchArguments.parse([])).virtioDriversURL?.host == "set.test")
        #expect(AppLocations.resolve(preferences: p, launch: a).virtioDriversURL?.host == "127.0.0.1")
        #expect(AppPreferences(virtioDriversURL: "nope").problems == ["virtio-win download URL must be an http(s) URL"])
    }
}
