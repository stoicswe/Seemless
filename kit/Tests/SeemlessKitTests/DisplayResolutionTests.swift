import CoreGraphics
import Foundation
import Testing
@testable import SeemlessKit

/// Windows' monitor resolution follows the Mac's built-in display by
/// default, with a per-VM override (owner, 2026-12-15; docs/05 "Monitor
/// resolution").
@Suite struct DisplayResolutionTests {
    /// The owner's MacBook: 1512×982 pt Retina, 3024×1964 px.
    let builtin = HostDisplay(id: 1, points: CGSize(width: 1512, height: 982), pixels: CGSize(width: 3024, height: 1964),
                              millimetres: CGSize(width: 302, height: 196), isBuiltin: true, isMain: true)
    /// A 27" 4K external at "looks like 2560×1440".
    let external = HostDisplay(id: 2, points: CGSize(width: 2560, height: 1440), pixels: CGSize(width: 5120, height: 2880),
                               millimetres: CGSize(width: 597, height: 336), isBuiltin: false, isMain: false)

    @Test func parsesAutoAndSizes() throws {
        #expect(try DisplayResolution(parsing: "auto") == .auto)
        #expect(try DisplayResolution(parsing: " AUTO ") == .auto)
        #expect(try DisplayResolution(parsing: "1920x1080") == .fixed(width: 1920, height: 1080))
        #expect(try DisplayResolution(parsing: "2560X1440") == .fixed(width: 2560, height: 1440))
        #expect(try DisplayResolution(parsing: "1280×800") == .fixed(width: 1280, height: 800))
        #expect(DisplayResolution.fixed(width: 1920, height: 1080).description == "1920x1080")
        #expect(DisplayResolution.auto.description == "auto")
    }

    @Test func rejectsBadSizes() {
        #expect(throws: DisplayResolution.ParseError.format("big")) { try DisplayResolution(parsing: "big") }
        #expect(throws: DisplayResolution.ParseError.format("1920x")) { try DisplayResolution(parsing: "1920x") }
        #expect(throws: DisplayResolution.ParseError.outOfRange(width: 640, height: 480)) { try DisplayResolution(parsing: "640x480") }
        #expect(throws: DisplayResolution.ParseError.outOfRange(width: 8192, height: 4320)) { try DisplayResolution(parsing: "8192x4320") }
        // Every guest request keeps width % 8 == 0 and an even height.
        #expect(throws: DisplayResolution.ParseError.unaligned(width: 1366, height: 768)) { try DisplayResolution(parsing: "1366x768") }
        #expect(throws: DisplayResolution.ParseError.unaligned(width: 1920, height: 1081)) { try DisplayResolution(parsing: "1920x1081") }
        for p in DisplayResolution.presets { #expect((try? DisplayResolution(parsing: p.description)) == p) }
    }

    @Test func preferencesDefaultToAutoAndRoundTrip() throws {
        #expect(DisplayPreferences().resolution == .auto)
        // display.json written before resolutions existed.
        let old = #"{"keyboard":"mac","resizeGuest":true,"scaling":"standard"}"#
        #expect(try JSONDecoder().decode(DisplayPreferences.self, from: Data(old.utf8)).resolution == .auto)
        // A value this version can't read falls back to auto, the rest is kept.
        let bad = #"{"keyboard":"pc","resolution":"huge"}"#
        let p = try JSONDecoder().decode(DisplayPreferences.self, from: Data(bad.utf8))
        #expect(p.resolution == .auto && p.keyboard == .pc)
        let fixed = DisplayPreferences(resolution: .fixed(width: 1920, height: 1200))
        let data = try JSONEncoder().encode(fixed)
        #expect(String(decoding: data, as: UTF8.self).contains(#""resolution":"1920x1200""#))
        #expect(try JSONDecoder().decode(DisplayPreferences.self, from: data) == fixed)

        let dir = FileManager.default.temporaryDirectory.appending(path: "res-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let files = VMFiles(directory: dir)
        try fixed.save(files)
        #expect(DisplayPreferences.load(files).resolution == .fixed(width: 1920, height: 1200))
    }

    @Test func autoMatchesTheBuiltinDisplayAtTheVMsScaling() {
        let standard = GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: [builtin])
        #expect(standard == GuestDisplayTarget(width: 1512, height: 982, widthMM: 302, heightMM: 196))
        let retina = GuestDisplayTarget.resolve(.auto, scaling: .retina, displays: [builtin])
        #expect(retina == GuestDisplayTarget(width: 3024, height: 1964, widthMM: 302, heightMM: 196))
    }

    @Test func autoPrefersTheBuiltinDisplayOverAMainExternal() {
        var ext = external; ext.isMain = true
        var mac = builtin; mac.isMain = false
        #expect(HostDisplay.autoTarget([ext, mac]) == mac)
        #expect(GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: [ext, mac])?.width == 1512)
        // Lid closed: the main display.
        #expect(HostDisplay.autoTarget([external, ext]) == ext)
        #expect(GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: [ext])?.width == 2560)
        #expect(GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: [ext])?.height == 1440)
        // No display (no window server): QEMU's default.
        #expect(GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: []) == nil)
    }

    @Test func autoIsAlignedAndClamped() {
        // An odd "looks like" size: width down to a multiple of 8, height even.
        let odd = HostDisplay(points: CGSize(width: 1366, height: 769), pixels: CGSize(width: 1366, height: 769),
                              isBuiltin: true, isMain: true)
        #expect(GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: [odd])?.width == 1360)
        #expect(GuestDisplayTarget.resolve(.auto, scaling: .standard, displays: [odd])?.height == 768)
        // A 6K panel's pixels at Retina are past the 8K limit: clamped.
        let huge = HostDisplay(points: CGSize(width: 6016, height: 3384), pixels: CGSize(width: 12032, height: 6768),
                               isBuiltin: false, isMain: true)
        let t = GuestDisplayTarget.resolve(.auto, scaling: .retina, displays: [huge])
        #expect(t?.width == DisplayResize.maximum.width && t?.height == DisplayResize.maximum.height)
        #expect(t?.widthMM == 0, "no physical size reported")
    }

    @Test func fixedIsKeptWithTheSizeItFillsOnTheDisplay() {
        let t = GuestDisplayTarget.resolve(.fixed(width: 1920, height: 1080), scaling: .retina, displays: [builtin])
        // 16:9 on a 302×196 mm panel: full width, letterboxed height.
        #expect(t == GuestDisplayTarget(width: 1920, height: 1080, widthMM: 302, heightMM: 170))
        #expect(GuestDisplayTarget.resolve(.fixed(width: 1280, height: 800), scaling: .standard, displays: [])
                == GuestDisplayTarget(width: 1280, height: 800))
    }

    @Test func gameModeKeepsAPickedResolution() {
        let screen = CGSize(width: 1512, height: 982)
        let s = GuestDisplayTarget.gameSize(.auto, screen: screen, pointsPerPixel: 1)
        #expect(s.width == 1512 && s.height == 982)
        let r = GuestDisplayTarget.gameSize(.auto, screen: screen, pointsPerPixel: 0.5)
        #expect(r.width == 3024 && r.height == 1964)
        let f = GuestDisplayTarget.gameSize(.fixed(width: 1920, height: 1080), screen: screen, pointsPerPixel: 0.5)
        #expect(f.width == 1920 && f.height == 1080)
    }

    @Test func zenAsksForTheResolutionNotTheUsableArea() {
        let usable = CGSize(width: 1512, height: 949)
        let auto = ZenGeometry.baseDisplay(resolution: .auto, scaling: .standard, displays: [builtin],
                                           usableArea: usable, pointsPerPixel: 1)
        #expect(auto.width == 1512 && auto.height == 982)
        let fixed = ZenGeometry.baseDisplay(resolution: .fixed(width: 2560, height: 1600), scaling: .standard,
                                            displays: [builtin], usableArea: usable, pointsPerPixel: 1)
        #expect(fixed.width == 2560 && fixed.height == 1600)
        // No display to follow: the old usable area + taskbar rule.
        let none = ZenGeometry.baseDisplay(resolution: .auto, scaling: .standard, displays: [],
                                           usableArea: usable, pointsPerPixel: 1)
        #expect(none.width == 1512 && none.height == 996)
    }

    @Test func desktopWindowFollowsOnlyWithAuto() {
        #expect(DisplayPreferences().windowResizesGuest)
        #expect(!DisplayPreferences(resizeGuest: false).windowResizesGuest)
        #expect(!DisplayPreferences(resolution: .fixed(width: 1920, height: 1080)).windowResizesGuest)
    }

    @Test func qemuStartsAtTheInitialMode() {
        func args(_ initial: GuestDisplayTarget?, _ display: LaunchOptions.Display = .exported) -> [String] {
            QEMUCommand(
                config: VMConfig(cpuCount: 4, memoryMiB: 8192, macAddress: "02:00:00:00:00:01"),
                stack: HostStack(prefix: URL(filePath: "/p", directoryHint: .isDirectory)),
                files: VMFiles(directory: URL(filePath: "/vm", directoryHint: .isDirectory)),
                run: RunPaths(directory: URL(filePath: "/r", directoryHint: .isDirectory)),
                options: LaunchOptions(display: display, initialDisplay: initial)).arguments
        }
        let t = GuestDisplayTarget(width: 1512, height: 982, widthMM: 302, heightMM: 196)
        #expect(args(t).contains("virtio-ramfb-gl,hostmem=8G,blob=true,venus=true,neptune=true,max_outputs=2,xres=1512,yres=982"))
        #expect(args(nil).contains("virtio-ramfb-gl,hostmem=8G,blob=true,venus=true,neptune=true,max_outputs=2"))
        #expect(args(t, .headless).contains("virtio-ramfb,max_outputs=2,xres=1512,yres=982"))
    }

    @Test func managerResolvesTheVMsSetting() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "resmgr-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = VMManager(layout: StorageLayout(root: root), stack: HostStack(prefix: root))
        let files = manager.store.files(for: "x")
        try FileManager.default.createDirectory(at: files.directory, withIntermediateDirectories: true)
        #expect(manager.initialDisplay("x", displays: [builtin]) == GuestDisplayTarget(width: 1512, height: 982, widthMM: 302, heightMM: 196))
        try DisplayPreferences(scaling: .retina).save(files)
        #expect(manager.initialDisplay("x", displays: [builtin])?.width == 3024)
        try DisplayPreferences(resolution: .fixed(width: 1920, height: 1200)).save(files)
        #expect(manager.initialDisplay("x", displays: [builtin])?.height == 1200)
    }
}

@Suite struct DisplayStartSizeTests {
    let target = GuestDisplayTarget(width: 1512, height: 982)
    let gl = DisplayStartSize.driverSource

    func look(_ s: inout DisplayStartSize, frameSource: UInt32?, width: Int, height: Int, generation: UInt32,
              at now: TimeInterval = 0) -> Bool {
        s.observe(frameSource: frameSource, width: width, height: height, generation: generation, now: now)
    }

    @Test func retriesWhileWindowsIgnoresRequests() {
        var s = DisplayStartSize(target: target)
        do { let r = look(&s, frameSource: gl, width: 1920, height: 1080, generation: 4, at: 0); #expect(r) }
        // Ignored (logon screen): no new mode; wait retryAfter.
        do { let r = look(&s, frameSource: gl, width: 1920, height: 1080, generation: 4, at: 10); #expect(!r) }
        do { let r = look(&s, frameSource: gl, width: 1920, height: 1080, generation: 4, at: 20); #expect(r) }
        do { let r = look(&s, frameSource: gl, width: 1512, height: 982, generation: 5, at: 22); #expect(!r) }
        #expect(s.done && s.requests == 2)
    }

    @Test func reAsksAnnounceADifferentPhysicalSize() {
        // QEMU drops a request equal to the last one (dpy_set_ui_info), so a
        // second ask changes the EDID height by 1 mm to be passed on.
        var s = DisplayStartSize(target: GuestDisplayTarget(width: 1512, height: 982, widthMM: 302, heightMM: 196))
        do { let r = look(&s, frameSource: gl, width: 1280, height: 800, generation: 2); #expect(r) }
        #expect(s.request.heightMM == 196)
        do { let r = look(&s, frameSource: gl, width: 1920, height: 1080, generation: 4); #expect(r) }
        #expect(s.request.heightMM == 197)
        do { let r = look(&s, frameSource: gl, width: 1920, height: 1080, generation: 6); #expect(r) }
        #expect(s.request.heightMM == 196)
        #expect(s.request.width == 1512 && s.request.height == 982)
    }

    @Test func asksAgainWhenWindowsRestoresItsSavedMode() {
        var s = DisplayStartSize(target: target)
        // Firmware / basic display (2D): never.
        do { let r = look(&s, frameSource: 1, width: 800, height: 600, generation: 1); #expect(!r) }
        // The driver draws at Windows' early mode: ask.
        do { let r = look(&s, frameSource: gl, width: 1280, height: 800, generation: 2); #expect(r) }
        // Same mode still: wait for the answer.
        do { let r = look(&s, frameSource: gl, width: 1280, height: 800, generation: 2); #expect(!r) }
        // Windows restored its saved 1920×1080 afterwards (p2): ask again.
        do { let r = look(&s, frameSource: gl, width: 1920, height: 1080, generation: 4); #expect(r) }
        // Answered.
        do { let r = look(&s, frameSource: gl, width: 1512, height: 982, generation: 5); #expect(!r) }
        #expect(s.done && s.requests == 2)
    }

    @Test func givesUpAfterMaxRequestsAndNeverAsksWhenAlreadyThere() {
        var s = DisplayStartSize(target: target)
        for g in 1...DisplayStartSize.maxRequests { let r = look(&s, frameSource: gl, width: 1280, height: 720, generation: UInt32(g)); #expect(r) }
        do { let r = look(&s, frameSource: gl, width: 1280, height: 720, generation: 9); #expect(!r) }
        #expect(s.done && s.requests == DisplayStartSize.maxRequests)
        var t = DisplayStartSize(target: target)
        do { let r = look(&t, frameSource: gl, width: 1512, height: 982, generation: 1); #expect(!r) }
        #expect(t.done && t.requests == 0)
    }
}
