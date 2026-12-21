import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import SeemlessKit

// WP6.8: per-app host processes (docs/05 "Per-app host processes").

private func win(_ id: UInt64, app: String, icon: UInt64 = 0, kind: Seemless_V1_WindowKind = .normal,
                 state: Seemless_V1_WindowShowState = .normal) -> Seemless_V1_Window {
    .with {
        $0.id = id
        $0.kind = kind
        $0.rect = .with { $0.x = 10; $0.y = 10; $0.width = 300; $0.height = 200 }
        $0.title = "w\(id)"
        $0.appKey = app
        $0.state = state
        $0.iconID = icon
    }
}

private func model(_ windows: [Seemless_V1_Window]) -> ZenWindowModel {
    var m = ZenWindowModel(bounds: GuestRect(x: 0, y: 0, width: 800, height: 600))
    _ = m.apply(.windowSnapshot(.with { $0.windows = windows }))
    return m
}

private func tempDir(_ prefix: String) throws -> URL {
    let dir = URL(filePath: "/tmp/\(prefix)-\(UUID().uuidString.prefix(6))", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func png(width: Int, height: Int) -> Data {
    let image = AppHostIcon.render(size: max(width, height)) { ctx, rect in
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        ctx.fill(rect)
    }!
    let cropped = image.cropping(to: CGRect(x: 0, y: 0, width: width, height: height))!
    let data = NSMutableData()
    let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, cropped, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

@Suite struct AppHostIdentityTests {
    @Test func namesComeFromTheExecutable() {
        #expect(AppHostIdentity.displayName(forAppKey: "c:\\windows\\system32\\notepad.exe") == "notepad.exe")
        #expect(AppHostIdentity.displayName(forAppKey: "c:/program files/foo/Bar.exe") == "Bar.exe")
        #expect(AppHostIdentity.displayName(forAppKey: "microsoft.windowsnotepad_8wekyb3d8bbwe!app") == "windowsnotepad")
        #expect(AppHostIdentity.displayName(forAppKey: "Microsoft.WindowsCalculator_8wekyb3d8bbwe!App") == "WindowsCalculator")
        #expect(AppHostIdentity.displayName(forAppKey: "nopublisher_8wekyb3d8bbwe!App") == "nopublisher")
        #expect(AppHostIdentity.displayName(forAppKey: "trailing._x!App") == "trailing.")
        // Store apps are keyed by their own exe (the agent looks inside ApplicationFrameHost's frame).
        #expect(AppHostIdentity.displayName(forAppKey: "c:\\program files\\windowsapps\\microsoft.windowscalculator_11.2508.4.0_arm64__8wekyb3d8bbwe\\calculatorapp.exe") == "calculatorapp.exe")
        #expect(AppHostIdentity.displayName(forAppKey: "") == AppHostIdentity.fallbackName)
        #expect(AppHostIdentity.displayName(forAppKey: "c:\\x\\") == "x")
        #expect(AppHostIdentity.displayName(forAppKey: "c:\\a\\b\u{7}ad\u{0}.exe") == "bad.exe")
        let long = "c:\\" + String(repeating: "a", count: 300) + ".exe"
        #expect(AppHostIdentity.displayName(forAppKey: long).count == AppHostIdentity.maxNameLength)
        #expect(AppHostIdentity.fileName(".hidden:x/y") == "_hidden_x_y")
    }

    @Test func bundleIdentifiersAreStableAndDistinct() {
        let a = AppHostIdentity(vm: "wp42", appKey: "c:\\windows\\notepad.exe")
        let b = AppHostIdentity(vm: "wp42", appKey: "c:\\windows\\explorer.exe")
        let c = AppHostIdentity(vm: "other", appKey: "c:\\windows\\notepad.exe")
        #expect(a.bundleIdentifier == AppHostIdentity(vm: "wp42", appKey: "c:\\windows\\notepad.exe").bundleIdentifier)
        #expect(Set([a.bundleIdentifier, b.bundleIdentifier, c.bundleIdentifier]).count == 3)
        #expect(a.bundleIdentifier.hasPrefix("app.seemless.host."))
        #expect(a.keyHash.count == 16 && a.vmHash.count == 8)
        let layout = StorageLayout(root: URL(filePath: "/x", directoryHint: .isDirectory))
        #expect(a.bundleURL(in: layout).path(percentEncoded: false) == "/x/app-hosts/wp42/\(a.keyHash)/notepad.exe.app/")
        #expect(a.infoPlist["CFBundleName"] as? String == "notepad.exe")
        #expect(a.infoPlist[AppHostBundle.marker] as? Bool == true)
    }

    @Test func bundleIsWrittenOnceAndRefreshedWhenTheExecutableChanges() throws {
        let dir = try tempDir("slah")
        defer { try? FileManager.default.removeItem(at: dir) }
        let layout = StorageLayout(root: dir)
        // A real signed Mach-O, so the signature check below means something.
        let exe = dir.appending(path: "Seemless")
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: exe)
        let id = AppHostIdentity(vm: "vm1", appKey: "c:\\windows\\notepad.exe")
        let first = try AppHostBundle.ensure(id, executable: exe, layout: layout)
        #expect(first.changed)
        let plist = try #require(NSDictionary(contentsOf: first.url.appending(path: "Contents/Info.plist")))
        #expect(plist["CFBundleName"] as? String == "notepad.exe")
        #expect(plist["CFBundleExecutable"] as? String == "SeemlessAppHost")
        #expect(FileManager.default.isExecutableFile(atPath: first.url.appending(path: "Contents/MacOS/SeemlessAppHost").path(percentEncoded: false)))
        try AppHostBundle.sign(first.url)
        #expect(Bundle(url: first.url)?.object(forInfoDictionaryKey: "CFBundleIdentifier") as? String == id.bundleIdentifier)

        #expect(try AppHostBundle.ensure(id, executable: exe, layout: layout).changed == false)
        // A placeholder icon from the start; the program's own icon, once a
        // host saved it, replaces it on the next launch.
        #expect(FileManager.default.fileExists(atPath: AppHostBundle.iconURL(first.url).path(percentEncoded: false)))
        try AppHostIcon.writeICNS(AppHostIcon.placeholder(name: "Z")!, to: AppHostBundle.iconCache(id, layout: layout))
        #expect(try AppHostBundle.ensure(id, executable: exe, layout: layout).changed)
        #expect(try Data(contentsOf: AppHostBundle.iconURL(first.url)) == Data(contentsOf: AppHostBundle.iconCache(id, layout: layout)))
        #expect(try AppHostBundle.ensure(id, executable: exe, layout: layout).changed == false)
        // A rebuilt Seemless (new mtime) refreshes the clone.
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: 60)], ofItemAtPath: exe.path(percentEncoded: false))
        #expect(try AppHostBundle.ensure(id, executable: exe, layout: layout).changed)
    }

    @Test func gamesGetTheGamesCategory() throws {
        let id = AppHostIdentity(vm: "vm1", appKey: "c:\\games\\fullscreentest.exe")
        #expect(id.infoPlist["LSApplicationCategoryType"] == nil)
        #expect(id.infoPlist(game: true)["LSApplicationCategoryType"] as? String == "public.app-category.games")
        let dir = try tempDir("slgame")
        defer { try? FileManager.default.removeItem(at: dir) }
        let layout = StorageLayout(root: dir)
        let exe = dir.appending(path: "Seemless")
        try FileManager.default.copyItem(at: URL(filePath: "/usr/bin/true"), to: exe)
        _ = try AppHostBundle.ensure(id, executable: exe, layout: layout)
        // Becoming a game rewrites the plist (and so asks for signing again).
        let game = try AppHostBundle.ensure(id, executable: exe, layout: layout, game: true)
        #expect(game.changed)
        let plist = try #require(NSDictionary(contentsOf: game.url.appending(path: "Contents/Info.plist")))
        #expect(plist["LSApplicationCategoryType"] as? String == AppHostIdentity.gameCategory)
        #expect(try AppHostBundle.ensure(id, executable: exe, layout: layout, game: true).changed == false)
    }

    @Test func theGamesListIsKeptPerVM() throws {
        let dir = try tempDir("slgames")
        defer { try? FileManager.default.removeItem(at: dir) }
        let layout = StorageLayout(root: dir)
        #expect(AppHostGames.load(vm: "vm1", layout: layout).keys.isEmpty)
        var g = AppHostGames()
        let added = g.insert("C:\\Games\\R6X.exe")
        let again = g.insert("c:\\games\\r6x.exe")
        let empty = g.insert("")
        #expect(added)
        #expect(!again, "keys compare without case, as Windows paths do")
        #expect(!empty)
        try g.save(vm: "vm1", layout: layout)
        let back = AppHostGames.load(vm: "vm1", layout: layout)
        #expect(back.contains("c:\\games\\R6X.EXE"))
        #expect(!AppHostGames.load(vm: "vm2", layout: layout).contains("c:\\games\\r6x.exe"))
        // A garbled file is an empty list.
        try Data("{".utf8).write(to: AppHostGames.url(vm: "vm1", layout: layout))
        #expect(AppHostGames.load(vm: "vm1", layout: layout).keys.isEmpty)
        // Bounded.
        var big = AppHostGames()
        for i in 0..<(AppHostGames.maxKeys + 5) { big.insert("c:\\g\\\(i).exe") }
        #expect(big.keys.count == AppHostGames.maxKeys)
    }

    @Test func aHostIsAGameIfRecordedOrItsWindowIsFullScreen() {
        var g = AppHostGames()
        g.insert("c:\\a\\known.exe")
        #expect(g.isGame("C:\\A\\KNOWN.EXE", fullscreenWindow: nil))
        var w = ZenWindowInfo(id: 4, ownerID: 0, kind: .normal, rect: GuestRect(x: 0, y: 0, width: 1512, height: 949),
                              fullRect: GuestRect(x: 0, y: 0, width: 1512, height: 949), title: "", appKey: "d:\\fullscreentest.exe",
                              pid: 1, state: .normal, resizable: false, topmost: false, hasAlpha: false, iconID: 0)
        #expect(g.isGame("d:\\fullscreentest.exe", fullscreenWindow: w))
        #expect(!g.isGame("c:\\windows\\notepad.exe", fullscreenWindow: w))
        w.appKey = "x"
        #expect(!g.isGame("d:\\fullscreentest.exe", fullscreenWindow: w))
        #expect(!g.isGame("d:\\fullscreentest.exe", fullscreenWindow: nil))
    }

    @Test func launchArgumentsRoundTripAndAreChecked() throws {
        let launch = AppHostLaunch(vm: "wp42", appKey: "c:\\windows\\notepad.exe", runDirectory: "/r", agentSocket: "/tmp/a.agent",
                                   qmpSocket: "/tmp/a.qmp", pointsPerPixel: 0.5, activate: true, parentPID: 42)
        #expect(try AppHostLaunch.parse(["SeemlessAppHost", "-psn_0_1"] + launch.arguments) == launch)
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(["SeemlessAppHost"]) }
        var bad = launch
        bad.agentSocket = "relative.sock"
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(bad.arguments) }
        bad = launch
        bad.qmpSocket = "/" + String(repeating: "s", count: 200)
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(bad.arguments) }
        bad = launch
        bad.pointsPerPixel = 0
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(bad.arguments) }
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse([AppHostLaunch.flag, "{not json"]) }
        // The VM's keyboard reaches the host (docs/07 "Keyboard"); absent: defaults.
        #expect(launch.keyboard == nil && launch.windowsKey == nil)
        var keys = launch
        keys.keyboard = .pc
        keys.windowsKey = true
        #expect(try AppHostLaunch.parse(keys.arguments) == keys)
    }

    @Test func developerSettingsReachTheHostInItsArguments() throws {
        let launch = AppHostLaunch(vm: "wp42", appKey: "c:\\windows\\notepad.exe", runDirectory: "/r", agentSocket: "/tmp/a.agent",
                                   qmpSocket: "/tmp/a.qmp", pointsPerPixel: 1, activate: false, parentPID: 42,
                                   zenStats: true, minimizeTest: 2.5)
        let parsed = try AppHostLaunch.parse(launch.arguments)
        #expect(parsed.zenStats && parsed.minimizeTest == 2.5)
        // Defaults: off.
        let plain = AppHostLaunch(vm: "wp42", appKey: "k", runDirectory: "/r", agentSocket: "/tmp/a.agent",
                                  qmpSocket: "/tmp/a.qmp", pointsPerPixel: 1, activate: false, parentPID: 42)
        #expect(try !AppHostLaunch.parse(plain.arguments).zenStats)
        #expect(try AppHostLaunch.parse(plain.arguments).minimizeTest == nil)
        var bad = launch
        bad.minimizeTest = 0
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(bad.arguments) }
        bad.minimizeTest = 3600
        #expect(throws: AppHostError.self) { try AppHostLaunch.parse(bad.arguments) }
    }

    @Test func socketsFallBackToTmpWhenThePathIsTooLong() {
        let short = StorageLayout(root: URL(filePath: "/Users/x/Library/Application Support/Seemless", directoryHint: .isDirectory))
        #expect(AppHostSockets.directory(layout: short, pid: 123).path(percentEncoded: false).hasSuffix("Seemless/run/123/zen/"))
        let long = StorageLayout(root: URL(filePath: "/" + String(repeating: "d", count: 90), directoryHint: .isDirectory))
        #expect(AppHostSockets.directory(layout: long, pid: 123, uid: 501).path(percentEncoded: false) == "/tmp/seemless-501/123/")
        let id = AppHostIdentity(vm: "vm", appKey: "k")
        let s = AppHostSockets.agent(AppHostSockets.directory(layout: short, pid: 99999), identity: id, serial: 12345)
        #expect(StorageLayout.isValidSocketPath(s))
    }
}

@Suite struct AppHostPlanTests {
    @Test func zenEntryLaunchesOneHostPerProgramAndActivatesOnlyTheFrontOne() {
        var plan = AppHostPlan()
        let a = plan.update(openApps: ["notepad", "explorer"], frontApp: "notepad", now: 0)
        #expect(a == [.launch("explorer", activate: false), .launch("notepad", activate: true)])
        #expect(plan.running == ["notepad", "explorer"])
        // Nothing changes: nothing to do.
        #expect(plan.update(openApps: ["notepad", "explorer"], frontApp: "notepad", now: 1).isEmpty)
        // A program opened later comes forward, like a Mac app on launch.
        #expect(plan.update(openApps: ["notepad", "explorer", "paint"], frontApp: "explorer", now: 2) == [.launch("paint", activate: true)])
    }

    @Test func aHostQuitsTwoSecondsAfterItsLastWindowAndSurvivesASplashSwap() {
        var plan = AppHostPlan()
        _ = plan.update(openApps: ["setup"], frontApp: "setup", now: 0)
        #expect(plan.update(openApps: [], frontApp: nil, now: 10) == [.checkAfter(2)])
        // The next window arrives within the delay: the host stays.
        #expect(plan.update(openApps: ["setup"], frontApp: "setup", now: 11).isEmpty)
        #expect(plan.update(openApps: [], frontApp: nil, now: 20) == [.checkAfter(2)])
        #expect(plan.update(openApps: [], frontApp: nil, now: 21) == [.checkAfter(1)])
        #expect(plan.update(openApps: [], frontApp: nil, now: 22) == [.quit("setup")])
        #expect(plan.running.isEmpty)
        // It exiting after being asked is not a crash.
        plan.hostExited("setup", now: 22.5)
        #expect(plan.update(openApps: ["setup"], frontApp: "setup", now: 23) == [.launch("setup", activate: true)])
    }

    @Test func aCrashedHostIsRelaunchedAfterADelayAndGivenUpOnAfterThreeTries() {
        var plan = AppHostPlan()
        _ = plan.update(openApps: ["app"], frontApp: "app", now: 0)
        var now = 10.0
        for _ in 0..<AppHostPlan.maxRelaunches {
            plan.hostExited("app", now: now)
            #expect(plan.update(openApps: ["app"], frontApp: "app", now: now + 0.25) == [.checkAfter(0.75)])
            #expect(plan.update(openApps: ["app"], frontApp: "app", now: now + 1) == [.launch("app", activate: false)])
            now += 5
        }
        plan.hostExited("app", now: now)
        #expect(plan.abandoned == ["app"])
        #expect(plan.update(openApps: ["app"], frontApp: "app", now: now + 5).isEmpty)
    }

    @Test func openAppsCountMinimisedWindowsButNotTransients() {
        let m = model([win(1, app: "a", state: .minimized), win(2, app: "b", kind: .menu), win(3, app: "c"), win(4, app: "d")])
        let open = AppHostPlan.openApps(m.windows, order: m.order)
        #expect(open.keys == ["a", "c", "d"])
        #expect(open.front == "c")
    }
}

@Suite struct ZenHostPolicyTests {
    let windows = model([win(1, app: "notepad", icon: 11), win(2, app: "explorer", icon: 22)]).windows

    @Test func hostsReachOnlyTheirOwnWindows() {
        #expect(ZenHostPolicy.check(.pointerFocus(.with { $0.id = 1 }), appKey: "notepad", windows: windows) == .forward)
        #expect(ZenHostPolicy.check(.setWindowRect(.with { $0.id = 1 }), appKey: "notepad", windows: windows) == .forward)
        #expect(ZenHostPolicy.check(.hitTest(.with { $0.id = 1 }), appKey: "notepad", windows: windows) == .forward)
        #expect(ZenHostPolicy.check(.activate(.with { $0.id = 1 }), appKey: "notepad", windows: windows) == .forward)
        #expect(ZenHostPolicy.check(.deactivate(.init()), appKey: "notepad", windows: windows) == .forward)
        guard case .refuse(.denied, _) = ZenHostPolicy.check(.windowCommand(.with { $0.id = 2; $0.cmd = .close }), appKey: "notepad", windows: windows) else {
            Issue.record("another app's window was reachable"); return
        }
        guard case .refuse(.invalid, _) = ZenHostPolicy.check(.pointerFocus(.with { $0.id = 9 }), appKey: "notepad", windows: windows) else {
            Issue.record("unknown window accepted"); return
        }
    }

    /// A 4×4 PNG written by the agent's own encoder (guest/agent session
    /// `icon::png_from_bgra`: stored deflate, unfiltered RGBA): red, green at
    /// half alpha, clear, blue on every row.
    static let agentPNG = Data(stride(from: 0, to: agentPNGHex.count, by: 2).map {
        UInt8(agentPNGHex[agentPNGHex.index(agentPNGHex.startIndex, offsetBy: $0)...].prefix(2), radix: 16)!
    })
    static let agentPNGHex = "89504e470d0a1a0a0000000d4948445200000004000000040806000000a9f19e7e0000004f494441547801014400bbff00ff0000ff00800080000000000000ffff00ff0000ff00800080000000000000ffff00ff0000ff00800080000000000000ffff00ff0000ff00800080000000000000ffffa44a13f1613cb9870000000049454e44ae426082"

    @Test func agentIconsDecodeAndBecomeICNS() throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "apphost-icon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "AppIcon.icns")
        let image = try AppHostIcon.save(png: Self.agentPNG, to: url)
        #expect(image.width == 4 && image.height == 4)
        // The pixels survive: read the first row back as RGBA.
        var px = [UInt8](repeating: 0, count: 4 * 4 * 4)
        let ctx = CGContext(data: &px, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 4))
        #expect(Array(px[0..<4]) == [255, 0, 0, 255])
        #expect(px[7] == 128)
        #expect(px[11] == 0)
        #expect(Array(px[12..<16]) == [0, 0, 255, 255])
        let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetCount(source) >= 5, "icns sizes")
        // Damaged: the cache is not written.
        var bad = Self.agentPNG
        bad[1] = 0
        let other = dir.appending(path: "bad.icns")
        #expect(throws: AppHostError.self) { try AppHostIcon.save(png: bad, to: other) }
        #expect(!FileManager.default.fileExists(atPath: other.path(percentEncoded: false)))
    }

    @Test func iconsOnlyForTheirOwnAppAndInlineSizes() {
        #expect(ZenHostPolicy.check(.getIcon(.with { $0.iconID = 11; $0.size = 256 }), appKey: "notepad", windows: windows) == .forward)
        #expect(ZenHostPolicy.check(.getIcon(.with { $0.iconID = 22; $0.size = 256 }), appKey: "notepad", windows: windows) != .forward)
        #expect(ZenHostPolicy.check(.getIcon(.with { $0.iconID = 11; $0.size = 512 }), appKey: "notepad", windows: windows) != .forward)
        #expect(ZenHostPolicy.check(.getIcon(.with { $0.iconID = 0; $0.size = 32 }), appKey: "", windows: windows) != .forward)
    }

    @Test func everythingElseIsRefused() {
        for body: Seemless_V1_Envelope.OneOf_Body in [.shutdown(.init()), .launch(.init()), .runCommand(.init()), .clipboardRequest(.init()), .getGuestInfo(.init())] {
            guard case .refuse(.unsupported, _) = ZenHostPolicy.check(body, appKey: "notepad", windows: windows) else {
                Issue.record("\(body) was allowed"); continue
            }
        }
        #expect(ZenHostPolicy.check(nil, appKey: "notepad", windows: windows) != .forward)
    }

    @Test func qmpAllowsOnlyPlainInput() throws {
        let ok: JSONValue = ["execute": "input-send-event", "arguments": ["device": "evil", "events": .array(GuestInputEvent.key(qcode: "a", down: true).qmp)]]
        #expect(try ZenHostPolicy.checkQMP(ok).get() == ["events": .array(GuestInputEvent.key(qcode: "a", down: true).qmp)])
        for bad: JSONValue in [
            ["execute": "quit"],
            ["execute": "human-monitor-command", "arguments": ["command-line": "quit"]],
            ["execute": "input-send-event", "arguments": ["events": []]],
            ["execute": "input-send-event", "arguments": ["events": [["type": "mtt", "data": [:]]]]],
            ["execute": "input-send-event", "arguments": ["events": .array(Array(repeating: ["type": "key", "data": [:]], count: 65))]],
            ["arguments": [:]],
        ] {
            #expect((try? ZenHostPolicy.checkQMP(bad).get()) == nil, "\(bad)")
        }
    }
}

@Suite struct AppHostIconTests {
    @Test func acceptsASmallPNG() throws {
        let image = try AppHostIcon.decode(png: png(width: 256, height: 256))
        #expect(image.width == 256)
    }

    @Test func refusesWhatIsNotASmallPNG() {
        #expect(throws: AppHostError.self) { try AppHostIcon.decode(png: Data()) }
        #expect(throws: AppHostError.self) { try AppHostIcon.decode(png: Data("GIF89a not a png at all".utf8)) }
        #expect(throws: AppHostError.self) { try AppHostIcon.decode(png: Data(repeating: 0x89, count: AppHostIcon.maxBytes + 1)) }
        #expect(throws: AppHostError.self) { try AppHostIcon.decode(png: png(width: 1100, height: 16)) }
        // A PNG signature in front of garbage.
        #expect(throws: AppHostError.self) { try AppHostIcon.decode(png: Data(AppHostIcon.pngSignature + [UInt8](repeating: 7, count: 64))) }
    }

    @Test func writesAnICNSAndAPlaceholder() throws {
        let dir = try tempDir("slai")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appending(path: "AppIcon.icns")
        let placeholder = try #require(AppHostIcon.placeholder(name: "notepad.exe"))
        try AppHostIcon.writeICNS(placeholder, to: url)
        let src = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
        #expect(CGImageSourceGetCount(src) >= 4)
    }
}

@Suite struct AtlasLayoutTests {
    private func entry(_ id: UInt64, x: Int32) -> Seemless_V1_AtlasEntry {
        .with { $0.id = id; $0.atlasRect = .with { $0.x = x; $0.y = 0; $0.width = 100; $0.height = 50 } }
    }

    @Test func lateHostsGetTheNewestLayout() {
        let m = model([win(1, app: "a"), win(2, app: "b")])
        var layout = AtlasLayout()
        #expect(layout.replay == nil)
        layout.apply(.atlasFrame(.with { $0.serial = 5; $0.shown = true; $0.entries = [entry(1, x: 0), entry(2, x: 200)] }), windows: m.windows)
        // Each frame is a full layout.
        layout.apply(.atlasFrame(.with { $0.serial = 6; $0.shown = true; $0.entries = [entry(1, x: 400), entry(2, x: 200)] }), windows: m.windows)
        #expect(layout.replay?.serial == 6)
        #expect(layout.replay?.entries.map(\.atlasRect.x) == [400, 200])
        // A stale present changes nothing; unknown windows are left out.
        layout.apply(.atlasFrame(.with { $0.serial = 4; $0.entries = [entry(1, x: 9)] }), windows: m.windows)
        #expect(layout.replay?.serial == 6)
        layout.apply(.atlasFrame(.with { $0.serial = 7; $0.shown = true; $0.entries = [entry(1, x: 400), entry(2, x: 200), entry(99, x: 9)] }), windows: m.windows)
        #expect(layout.replay?.entries.map(\.id) == [1, 2])
        // A closed window's rectangle goes with it.
        layout.apply(.windowRemoved(.with { $0.id = 2 }), windows: m.windows)
        #expect(layout.replay?.entries.map(\.id) == [1])
        // The overlay went down: that is the newest layout too.
        layout.apply(.atlasFrame(.with { $0.serial = 8; $0.shown = false }), windows: m.windows)
        #expect(layout.replay?.shown == false)
    }
}

@Suite struct RelayGuestStateTests {
    @Test func lateHostsHearOfAGameAlreadyFullScreen() {
        let m = model([win(1, app: "game"), win(2, app: "b")])
        var g = RelayGuestState()
        #expect(g.replay.isEmpty)
        g.apply(.fullscreenState(.with { $0.id = 1; $0.exclusive = true }), windows: m.windows)
        g.apply(.foregroundChanged(.with { $0.id = 1 }), windows: m.windows)
        g.apply(.cursorShape(.with { $0.kind = .hidden }), windows: m.windows)
        #expect(g.replay == [.fullscreenState(.with { $0.id = 1; $0.exclusive = true }),
                             .foregroundChanged(.with { $0.id = 1 }), .cursorShape(.with { $0.kind = .hidden })])
        // Full screen ended: nothing to replay for it.
        g.apply(.fullscreenState(.with { $0.id = 0 }), windows: m.windows)
        #expect(g.fullscreen == nil)
        // A window the relay doesn't know is never replayed.
        g.apply(.fullscreenState(.with { $0.id = 99 }), windows: m.windows)
        #expect(g.fullscreen == nil)
        // The game's window closes: its state goes with it.
        g.apply(.fullscreenState(.with { $0.id = 1 }), windows: m.windows)
        let after = model([win(2, app: "b")])
        g.apply(.windowRemoved(.with { $0.id = 1 }), windows: after.windows)
        #expect(g.fullscreen == nil && g.foreground == nil)
        // A new agent's snapshot clears it; the agent sends it again.
        g.apply(.foregroundChanged(.with { $0.id = 2 }), windows: after.windows)
        g.apply(.windowSnapshot(.init()), windows: after.windows)
        #expect(g.foreground == nil)
    }
}

// MARK: - Relays over real sockets

@Suite struct ZenRelayTests {
    @Test func agentRelayGivesEachHostTheFeedAndOnlyItsOwnWindows() async throws {
        let dir = try tempDir("slr")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try JSONDecoder().decode(MockAgentScript.self, from: Data("""
            {"capabilities": ["core.v1", "windows.v1"],
             "steps": [
               {"send": {"windowSnapshot": {"windows": [
                 {"id": "1", "kind": "WINDOW_KIND_NORMAL", "rect": {"x": 0, "y": 0, "width": 300, "height": 200}, "appKey": "notepad", "iconId": "11"},
                 {"id": "2", "kind": "WINDOW_KIND_NORMAL", "rect": {"x": 50, "y": 50, "width": 300, "height": 200}, "appKey": "explorer"}]}}},
               {"expect": "windowCommand", "timeoutMs": 10000},
               {"send": {"windowAdded": {"window": {"id": "3", "kind": "WINDOW_KIND_DIALOG", "ownerId": "1",
                 "rect": {"x": 5, "y": 5, "width": 100, "height": 80}, "appKey": "notepad"}}}}]}
            """.utf8))
        let mock = MockAgent(script: script)
        let upSocket = dir.appending(path: "up.sock")
        let server = Task { try await mock.serve(socket: upSocket) }
        let upstream = try await AgentClient.connect(
            socket: upSocket, options: .init(capabilities: ["core.v1", "windows.v1"]), connectTimeout: .seconds(5))
        let relay = ZenAgentRelay(upstream: upstream)
        await relay.start()
        // Wait for the relay to have the guest's snapshot.
        for _ in 0..<100 where await relay.windows.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        #expect(await relay.windows.count == 2)

        let port = try await relay.openPort(socket: dir.appending(path: "h.agent"), appKey: "notepad")
        var opts = AgentClient.Options(capabilities: ["core.v1", "windows.v1"])
        opts.heartbeatInterval = .milliseconds(100)
        let host = try await AgentClient.connect(socket: dir.appending(path: "h.agent"), options: opts, connectTimeout: .seconds(5))
        #expect(await host.negotiated?.has("windows.v1") == true)
        var events = host.events.makeAsyncIterator()
        let first = try #require(await events.next())
        guard case .windowSnapshot(let snap) = first.body else { Issue.record("got \(first.bodyName)"); return }
        #expect(snap.windows.map(\.id) == [1, 2], "every window, so the host knows the guest stack")

        // Its own window: forwarded to the agent, answered.
        // (The mock has no hit test: the agent's own Error comes back through the relay.)
        await #expect(throws: AgentError.remote(.unsupported, "the mock agent has no reply for hitTest")) {
            _ = try await host.request(.hitTest(.with { $0.id = 1 }))
        }
        // Another program's window: refused by the relay, never reaches the agent.
        await #expect(throws: AgentError.remote(.denied, "window 2 belongs to another app")) {
            _ = try await host.request(.windowCommand(.with { $0.id = 2; $0.cmd = .close }))
        }
        // An agent-wide request: refused.
        await #expect(throws: AgentError.self) { _ = try await host.request(.shutdown(.init())) }
        let ack = try await host.request(.windowCommand(.with { $0.id = 1; $0.cmd = .minimize }))
        #expect(ack.bodyName == "ack")
        // Live events follow.
        let added = try #require(await events.next())
        guard case .windowAdded(let a) = added.body else { Issue.record("got \(added.bodyName)"); return }
        #expect(a.window.id == 3)
        // Heartbeats are answered by the relay: the host stays connected.
        try await Task.sleep(for: .milliseconds(400))
        #expect(await host.isConnected)
        let sent = await mock.messages.map(\.bodyName)
        #expect(sent.filter { $0 == "windowCommand" }.count == 1)
        #expect(!sent.contains("shutdown"))

        // Closing the port ends the host's connection.
        await relay.closePort(port)
        var closed = false
        for _ in 0..<100 { if !(await host.isConnected) { closed = true; break }; try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed)
        await relay.stop()
        await upstream.close()
        _ = try? await server.value
    }

    @Test func agentRelayClosesHostsWhenTheGuestAgentGoes() async throws {
        let dir = try tempDir("slr")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try JSONDecoder().decode(MockAgentScript.self, from: Data("""
            {"capabilities": ["core.v1", "windows.v1"], "steps": [{"expect": "hitTest", "timeoutMs": 10000}, {"disconnect": true}]}
            """.utf8))
        let mock = MockAgent(script: script)
        let server = Task { try await mock.serve(socket: dir.appending(path: "up.sock")) }
        let upstream = try await AgentClient.connect(socket: dir.appending(path: "up.sock"),
                                                     options: .init(capabilities: ["core.v1", "windows.v1"]), connectTimeout: .seconds(5))
        let relay = ZenAgentRelay(upstream: upstream)
        await relay.start()
        _ = try await relay.openPort(socket: dir.appending(path: "h.agent"), appKey: "x")
        let host = try await AgentClient.connect(socket: dir.appending(path: "h.agent"),
                                                 options: .init(capabilities: ["core.v1", "windows.v1"]), connectTimeout: .seconds(5))
        // The relay doesn't know window 5 yet, so this is refused, but the
        // relay's upstream request is what the mock waits for: send one directly.
        _ = try? await upstream.request(.hitTest(.with { $0.id = 5 }), timeout: .seconds(1))
        var closed = false
        for _ in 0..<150 { if !(await host.isConnected) { closed = true; break }; try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed, "the host's session must end when the guest agent goes")
        var relayEvents = relay.events.makeAsyncIterator()
        while await relayEvents.next() != nil {}   // finishes
        await upstream.close()
        _ = try? await server.value
    }

    @Test func agentRelayDeliversNotificationsToTheirProgramsHostOnly() async throws {
        let dir = try tempDir("sln")
        defer { try? FileManager.default.removeItem(at: dir) }
        let script = try JSONDecoder().decode(MockAgentScript.self, from: Data("""
            {"capabilities": ["core.v1", "windows.v1", "notifications.v1"],
             "steps": [{"send": {"windowSnapshot": {"windows": [
                 {"id": "1", "kind": "WINDOW_KIND_NORMAL", "rect": {"x": 0, "y": 0, "width": 300, "height": 200}, "appKey": "notepad"}]}}}]}
            """.utf8))
        let mock = MockAgent(script: script)
        let server = Task { try await mock.serve(socket: dir.appending(path: "up.sock")) }
        let upstream = try await AgentClient.connect(socket: dir.appending(path: "up.sock"),
                                                     options: .init(capabilities: ["core.v1", "windows.v1", "notifications.v1"]),
                                                     connectTimeout: .seconds(5))
        let relay = ZenAgentRelay(upstream: upstream)
        await relay.start()
        _ = try await relay.openPort(socket: dir.appending(path: "n.agent"), appKey: "notepad")
        _ = try await relay.openPort(socket: dir.appending(path: "e.agent"), appKey: "explorer")
        let opts = AgentClient.Options(capabilities: ["core.v1", "windows.v1", "notifications.v1"])
        let notepad = try await AgentClient.connect(socket: dir.appending(path: "n.agent"), options: opts, connectTimeout: .seconds(5))
        let explorer = try await AgentClient.connect(socket: dir.appending(path: "e.agent"), options: opts, connectTimeout: .seconds(5))
        // Both hosts are connected once their first snapshot arrived.
        var nEvents = notepad.events.makeAsyncIterator()
        var eEvents = explorer.events.makeAsyncIterator()
        _ = await nEvents.next()
        _ = await eEvents.next()

        let toast = Seemless_V1_Notification.with { $0.id = 42; $0.title = "Saved"; $0.programKey = "notepad" }
        #expect(await relay.deliver(toast, toAppKey: "Notepad"), "program keys compare without case")
        #expect(await relay.deliver(.with { $0.id = 43 }, toAppKey: "calc") == false, "no host for it")
        // The next notification-family event (window feed events may come between).
        func nextNotice() async -> Seemless_V1_Envelope? {
            while let e = await nEvents.next() {
                switch e.body { case .notification, .notificationRemoved: return e; default: continue }
            }
            return nil
        }
        let got = try #require(await nextNotice())
        guard case .notification(let n) = got.body else { Issue.record("got \(got.bodyName)"); return }
        #expect(n.id == 42)

        // Another program's host may not act on it; its own may, once.
        await #expect(throws: AgentError.remote(.denied, "notification 42 belongs to another app")) {
            _ = try await explorer.request(.activateNotification(.with { $0.id = 42 }))
        }
        var actions = relay.notificationActions.makeAsyncIterator()
        _ = try await notepad.request(.activateNotification(.with { $0.id = 42 }))
        let action = try #require(await actions.next())
        #expect(action.id == 42 && action.activated)
        await #expect(throws: AgentError.remote(.invalid, "unknown notification 42")) {
            _ = try await notepad.request(.dismissNotification(.with { $0.id = 42 }))
        }
        #expect(await mock.messages.map(\.bodyName).filter { $0.hasSuffix("Notification") } == ["activateNotification"])

        // A withdrawal reaches the host that has it.
        #expect(await relay.deliver(.with { $0.id = 44; $0.title = "x" }, toAppKey: "notepad"))
        _ = await nextNotice()
        await relay.withdraw(44)
        let removed = try #require(await nextNotice())
        guard case .notificationRemoved(let r) = removed.body else { Issue.record("got \(removed.bodyName)"); return }
        #expect(r.id == 44)

        await relay.stop()
        await upstream.close()
        _ = try? await server.value
    }

    @Test func qmpRelayPassesInputAndNothingElse() async throws {
        let dir = try tempDir("slq")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = try FakeQMPServer(respond: QMPClientTests.standard)
        let upstream = try await QMPClient.connect(socket: fake.url, timeout: .seconds(5))
        let relay = ZenQMPRelay(upstream: upstream)
        let port = try await relay.openPort(socket: dir.appending(path: "h.qmp"))
        // Only the app host the broker launched may connect (real input only).
        await relay.authorize(port, pid: getpid())
        let host = try await QMPClient.connect(socket: dir.appending(path: "h.qmp"), timeout: .seconds(5))
        let input = GuestInput(qmp: host)
        await input.send([.key(qcode: "a", down: true), .key(qcode: "a", down: false)])
        await #expect(throws: QMPError.self) { try await host.execute("quit") }
        await #expect(throws: QMPError.self) { try await host.execute("input-send-event", arguments: ["events": []]) }
        #expect(await relay.forwarded == 1)
        #expect(fake.received == ["qmp_capabilities", "input-send-event"])
        await relay.closePort(port)
        var closed = false
        for _ in 0..<100 { if !(await host.isConnected) { closed = true; break }; try await Task.sleep(for: .milliseconds(20)) }
        #expect(closed)
        await relay.stop()
        await upstream.close()
    }

    /// Real input only: a relay port held for another pid never reaches QEMU,
    /// and in-process leases need no socket.
    @Test func qmpRelayRefusesOtherProcesses() async throws {
        let dir = try tempDir("slr")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fake = try FakeQMPServer(respond: QMPClientTests.standard)
        let upstream = try await QMPClient.connect(socket: fake.url, timeout: .seconds(5))
        let relay = ZenQMPRelay(upstream: upstream)
        let port = try await relay.openPort(socket: dir.appending(path: "o.qmp"))
        await relay.authorize(port, pid: getpid() + 100_000)
        await #expect(throws: (any Error).self) {
            let c = try await QMPClient.connect(socket: dir.appending(path: "o.qmp"), timeout: .seconds(1))
            await GuestInput(qmp: c).send([.key(qcode: "a", down: true)])
            await c.close()
        }
        #expect(await relay.forwarded == 0)

        let lease = try await QMPClient.adopt(fd: try await relay.openPair(), timeout: .seconds(5))
        await GuestInput(qmp: lease).send([.key(qcode: "a", down: true), .key(qcode: "a", down: false)])
        #expect(await relay.forwarded == 1)
        await lease.close()
        await relay.stop()
        await upstream.close()
    }
}
