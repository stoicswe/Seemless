import CoreGraphics
import CoreText
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Per-app host processes (WP6.8, docs/05 "Per-app host processes"): one Mac
// process per running Windows program in Zen, so each has its own Cmd-Tab
// entry named after its executable, its own Dock tile and icon. This file
// is the logic: names, bundles, when hosts run, launch arguments, icons.

extension StorageLayout {
    /// Generated host bundles: `app-hosts/<vm>/<key hash>/<name>.app`.
    public var appHosts: URL { root.appending(path: "app-hosts", directoryHint: .isDirectory) }

    public func appHosts(vm: String) -> URL { appHosts.appending(path: vm, directoryHint: .isDirectory) }
}

// MARK: - Identity

/// Who a host is: one Windows program (`app_key`) of one VM.
public struct AppHostIdentity: Sendable, Equatable, Hashable {
    public let vm: String
    public let appKey: String

    public init(vm: String, appKey: String) {
        self.vm = vm
        self.appKey = appKey
    }

    /// The Mac name: the executable's file name (`notepad.exe`).
    public var displayName: String { Self.displayName(forAppKey: appKey) }

    /// 16 hex digits of SHA-256 over the key: stable across runs and builds.
    public var keyHash: String { Self.hash(appKey, digits: 16) }
    public var vmHash: String { Self.hash(vm, digits: 8) }

    /// Unique per VM and app, so the Dock keeps two programs (or one program
    /// in two VMs) on separate tiles.
    public var bundleIdentifier: String { "app.seemless.host.\(vmHash).\(keyHash)" }

    public func bundleURL(in layout: StorageLayout) -> URL {
        layout.appHosts(vm: vm)
            .appending(path: keyHash, directoryHint: .isDirectory)
            .appending(path: Self.fileName(displayName) + ".app", directoryHint: .isDirectory)
    }

    static func hash(_ s: String, digits: Int) -> String {
        SHA256.hash(data: Data(s.utf8)).map { String(format: "%02x", $0) }.joined().prefix(digits).description
    }

    public static let fallbackName = "Windows app"
    public static let maxNameLength = 64

    /// `c:\windows\system32\notepad.exe` → `notepad.exe`. The agent keys
    /// every program by its exe, Store apps included (it names the app
    /// inside `ApplicationFrameHost`'s frame, WP6.8b). An AUMID key
    /// (`Microsoft.WindowsCalculator_8wekyb3d8bbwe!App`) would give the
    /// package name without its publisher prefix (`WindowsCalculator`), the
    /// closest the key itself has to a display name.
    public static func displayName(forAppKey key: String) -> String {
        var name: Substring
        if key.contains("\\") || key.contains("/") {
            name = key.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last ?? ""
        } else if let bang = key.firstIndex(of: "!") {
            name = key[..<bang]
            if let underscore = name.lastIndex(of: "_") { name = name[..<underscore] }
            if let dot = name.lastIndex(of: "."), name.index(after: dot) < name.endIndex { name = name[name.index(after: dot)...] }
        } else {
            name = Substring(key)
        }
        let cleaned = String(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) })
            .trimmingCharacters(in: .whitespaces)
        if cleaned.isEmpty { return fallbackName }
        return String(cleaned.prefix(maxNameLength))
    }

    /// Safe as a file name: no `/` or `:`, no leading dot.
    static func fileName(_ name: String) -> String {
        var s = name.replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: ":", with: "_")
        if s.hasPrefix(".") { s = "_" + s.dropFirst() }
        return s.isEmpty ? fallbackName : s
    }

    /// The host bundle's `Info.plist` (as for a program that isn't a game).
    public var infoPlist: [String: Any] { infoPlist(game: false) }

    /// macOS turns Game Mode on for an app whose bundle says it is a game,
    /// while one of its windows is in a full-screen Space (FineWine,
    /// docs/project-information/23 "Game Mode"; check with Xcode's
    /// `gamepolicyctl game-mode status`). It reads the category when the app
    /// starts.
    public static let gameCategory = "public.app-category.games"

    /// The host bundle's `Info.plist`. `game`: the program is a game
    /// (`AppHostGames`): the bundle carries the games category.
    public func infoPlist(game: Bool) -> [String: Any] {
        var plist: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": displayName,
            "CFBundleDisplayName": displayName,
            "CFBundleExecutable": AppHostBundle.executableName,
            "CFBundlePackageType": "APPL",
            "CFBundleIconFile": "AppIcon",
            "CFBundleShortVersionString": Seemless.version,
            "CFBundleVersion": Seemless.version,
            "LSMinimumSystemVersion": "26.0",
            "NSHighResolutionCapable": true,
            "NSPrincipalClass": "NSApplication",
            "NSSupportsAutomaticTermination": false,
            AppHostBundle.marker: true,
            "SeemlessAppHostVM": vm,
            "SeemlessAppHostAppKey": appKey,
        ]
        if game { plist["LSApplicationCategoryType"] = Self.gameCategory }
        return plist
    }
}

// MARK: - Games

/// The programs of one VM known to be games, so their hosts start with the
/// games category (`AppHostIdentity.infoPlist(game:)`) and get macOS Game
/// Mode in full screen. macOS reads the category when an app starts, so a
/// host must know before it launches:
/// - a program whose window entered game mode before (recorded here, in
///   `app-hosts/<vm>/games.json`, kept across runs), or
/// - a program whose window is the agent's fullscreen window when its host
///   launches (a game that opens straight into full screen).
/// A game that showed another window first (a splash, a launcher window)
/// and only then went full screen runs its first time without Game Mode;
/// from then on it is recorded.
public struct AppHostGames: Sendable, Equatable, Codable {
    public private(set) var keys: Set<String> = []
    public static let fileName = "games.json"
    public static let maxKeys = 512

    public init() {}

    static func normalized(_ key: String) -> String { key.lowercased() }

    public func contains(_ key: String) -> Bool { keys.contains(Self.normalized(key)) }

    /// Records a game. False when it was known already (or the list is full).
    @discardableResult
    public mutating func insert(_ key: String) -> Bool {
        let k = Self.normalized(key)
        guard !k.isEmpty, !keys.contains(k), keys.count < Self.maxKeys else { return false }
        keys.insert(k)
        return true
    }

    public static func url(vm: String, layout: StorageLayout) -> URL {
        layout.appHosts(vm: vm).appending(path: fileName)
    }

    /// A missing or unreadable file is an empty list.
    public static func load(vm: String, layout: StorageLayout) -> AppHostGames {
        guard let data = try? Data(contentsOf: url(vm: vm, layout: layout)),
              let games = try? JSONDecoder().decode(AppHostGames.self, from: data) else { return AppHostGames() }
        var out = AppHostGames()
        for k in games.keys.prefix(maxKeys) { out.insert(k) }
        return out
    }

    public func save(vm: String, layout: StorageLayout) throws {
        let u = Self.url(vm: vm, layout: layout)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(self).write(to: u, options: .atomic)
    }

    /// Whether the host about to launch for `key` is a game's.
    public func isGame(_ key: String, fullscreenWindow: ZenWindowInfo?) -> Bool {
        contains(key) || fullscreenWindow.map { Self.normalized($0.appKey) == Self.normalized(key) } == true
    }
}

// MARK: - Bundle

/// Writes and refreshes host bundles. The executable is an APFS clone of
/// Seemless's own (one binary; it runs in host mode when its bundle carries
/// `marker`), so a host costs no disk space.
public enum AppHostBundle {
    public static let executableName = "SeemlessAppHost"
    /// `Info.plist` key that makes the Seemless binary start in host mode.
    public static let marker = "SeemlessAppHost"
    static let stampName = "host-source.txt"

    public struct Result: Sendable, Equatable {
        public var url: URL
        /// Something was written: the bundle needs signing again.
        public var changed: Bool
    }

    /// Makes sure the bundle exists and matches `identity` and `executable`.
    public static func ensure(_ identity: AppHostIdentity, executable: URL, layout: StorageLayout, game: Bool = false) throws -> Result {
        let fm = FileManager.default
        let url = identity.bundleURL(in: layout)
        let contents = url.appending(path: "Contents", directoryHint: .isDirectory)
        let macOS = contents.appending(path: "MacOS", directoryHint: .isDirectory)
        let resources = contents.appending(path: "Resources", directoryHint: .isDirectory)
        try fm.createDirectory(at: macOS, withIntermediateDirectories: true)
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        var changed = false

        let plistURL = contents.appending(path: "Info.plist")
        let plist = try PropertyListSerialization.data(fromPropertyList: identity.infoPlist(game: game), format: .xml, options: 0)
        if (try? Data(contentsOf: plistURL)) != plist {
            try plist.write(to: plistURL, options: .atomic)
            changed = true
        }

        let exe = macOS.appending(path: executableName)
        let stampURL = resources.appending(path: stampName)
        let stamp = try sourceStamp(executable)
        if (try? String(contentsOf: stampURL, encoding: .utf8)) != stamp || !fm.isExecutableFile(atPath: exe.path(percentEncoded: false)) {
            try? fm.removeItem(at: exe)
            try fm.copyItem(at: executable, to: exe)        // clonefile on APFS
            try stamp.write(to: stampURL, atomically: true, encoding: .utf8)
            changed = true
        }
        // The icon: the one the host saved beside the bundle (`iconCache`),
        // else a placeholder, so the Dock and Cmd-Tab show a tile from launch.
        let icon = iconURL(url)
        if let cached = try? Data(contentsOf: iconCache(identity, layout: layout)) {
            if (try? Data(contentsOf: icon)) != cached {
                try cached.write(to: icon, options: .atomic)
                changed = true
            }
        } else if !fm.fileExists(atPath: icon.path(percentEncoded: false)), let placeholder = AppHostIcon.placeholder(name: identity.displayName) {
            try AppHostIcon.writeICNS(placeholder, to: icon)
            changed = true
        }
        if changed {
            // LaunchServices re-reads a bundle (its icon too) whose date changed.
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path(percentEncoded: false))
        }
        return Result(url: url, changed: changed)
    }

    /// Where a host saves its program's icon (`.icns`), outside the signed
    /// bundle; `ensure` copies it in on the next launch.
    public static func iconCache(_ identity: AppHostIdentity, layout: StorageLayout) -> URL {
        identity.bundleURL(in: layout).deletingLastPathComponent().appending(path: "AppIcon.icns")
    }

    /// Path, size and modification time: changes whenever Seemless is rebuilt or updated.
    static func sourceStamp(_ executable: URL) throws -> String {
        let a = try FileManager.default.attributesOfItem(atPath: executable.path(percentEncoded: false))
        let size = (a[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (a[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(executable.path(percentEncoded: false))\n\(size)\n\(mtime)\n"
    }

    /// Ad-hoc signs a bundle written by `ensure` (its executable came from a
    /// signed binary, but the bundle's Info.plist and resources are new).
    public static func sign(_ bundle: URL) throws {
        let p = Process()
        p.executableURL = URL(filePath: "/usr/bin/codesign")
        p.arguments = ["--force", "--sign", "-", "--timestamp=none", bundle.path(percentEncoded: false)]
        let err = Pipe()
        p.standardError = err
        p.standardOutput = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw AppHostError.signing(msg.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    /// The `.icns` the bundle names (`CFBundleIconFile`).
    public static func iconURL(_ bundle: URL) -> URL {
        bundle.appending(path: "Contents/Resources/AppIcon.icns")
    }
}

public enum AppHostError: Error, Equatable, CustomStringConvertible {
    case signing(String)
    case badIcon(String)
    case badLaunch(String)

    public var description: String {
        switch self {
        case .signing(let m): "couldn't sign the app host bundle: \(m)"
        case .badIcon(let m): "icon refused: \(m)"
        case .badLaunch(let m): "bad app host launch arguments: \(m)"
        }
    }
}

// MARK: - Launch arguments

/// What the main app tells a host when it launches it (as one JSON argument
/// after `flag`). A host started without it (Finder, Spotlight) quits.
public struct AppHostLaunch: Codable, Sendable, Equatable {
    public static let flag = "--seemless-app-host"

    public var vm: String
    public var appKey: String
    public var runDirectory: String
    public var agentSocket: String
    public var qmpSocket: String
    public var pointsPerPixel: Double
    /// Come to the front on the first window (a program that opened while Zen runs).
    public var activate: Bool
    /// The main app's pid: the host quits if it goes away.
    public var parentPID: Int32
    /// Log Zen diagnostics (the main app's `DeveloperSettings.zenStats`).
    public var zenStats: Bool
    /// Dock-minimise test delay in seconds (`DeveloperSettings.appHostMinimizeTest`).
    public var minimizeTest: Double?
    /// Zen bench sample folder (the main app's `--zen-bench-out`).
    public var zenBenchOut: String?
    /// The VM's keyboard settings (`DisplayPreferences.keyboard`, `.windowsKey`);
    /// missing: Mac style, no Windows key.
    public var keyboard: KeyboardStyle?
    public var windowsKey: Bool?

    public init(vm: String, appKey: String, runDirectory: String, agentSocket: String, qmpSocket: String,
                pointsPerPixel: Double, activate: Bool, parentPID: Int32, zenStats: Bool = false, minimizeTest: Double? = nil,
                zenBenchOut: String? = nil, keyboard: KeyboardStyle? = nil, windowsKey: Bool? = nil) {
        self.vm = vm; self.appKey = appKey; self.runDirectory = runDirectory
        self.agentSocket = agentSocket; self.qmpSocket = qmpSocket
        self.pointsPerPixel = pointsPerPixel; self.activate = activate; self.parentPID = parentPID
        self.zenStats = zenStats; self.minimizeTest = minimizeTest; self.zenBenchOut = zenBenchOut
        self.keyboard = keyboard; self.windowsKey = windowsKey
    }

    public var arguments: [String] {
        let data = (try? JSONEncoder().encode(self)) ?? Data()
        return [Self.flag, String(decoding: data, as: UTF8.self)]
    }

    /// Finds and checks the launch description in a process's arguments.
    public static func parse(_ arguments: [String]) throws -> AppHostLaunch {
        guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { throw AppHostError.badLaunch("missing \(flag)") }
        let launch: AppHostLaunch
        do { launch = try JSONDecoder().decode(AppHostLaunch.self, from: Data(arguments[i + 1].utf8)) } catch {
            throw AppHostError.badLaunch("\(error)")
        }
        for p in [launch.runDirectory, launch.agentSocket, launch.qmpSocket] + [launch.zenBenchOut].compactMap({ $0 }) where !p.hasPrefix("/") {
            throw AppHostError.badLaunch("not an absolute path: \(p)")
        }
        for p in [launch.agentSocket, launch.qmpSocket] where p.utf8.count > StorageLayout.maxSocketPathBytes {
            throw AppHostError.badLaunch("socket path too long: \(p)")
        }
        guard launch.pointsPerPixel > 0, launch.pointsPerPixel <= 8 else { throw AppHostError.badLaunch("scale \(launch.pointsPerPixel)") }
        if let d = launch.minimizeTest, !DeveloperSettings.minimizeTestRange.contains(d) {
            throw AppHostError.badLaunch("minimise test \(d)")
        }
        return launch
    }
}

/// Where the relay sockets go: `run/<pid>/zen/` under the storage root, or
/// `/tmp/seemless-<uid>/<pid>/` when that would be too long for `sun_path`.
public enum AppHostSockets {
    public static func directory(layout: StorageLayout, pid: Int32 = getpid(), uid: uid_t = getuid()) -> URL {
        let preferred = layout.runDirectory(pid: pid).appending(path: "zen", directoryHint: .isDirectory)
        // The longest name used below is "<8 hex>-<4 digits>.agent" (19 bytes).
        if preferred.path(percentEncoded: false).utf8.count + 1 + 19 <= StorageLayout.maxSocketPathBytes { return preferred }
        return URL(filePath: "/tmp/seemless-\(uid)/\(pid)", directoryHint: .isDirectory)
    }

    public static func agent(_ dir: URL, identity: AppHostIdentity, serial: Int) -> URL {
        dir.appending(path: "\(identity.vmHash)-\(serial % 10000).agent")
    }

    public static func qmp(_ dir: URL, identity: AppHostIdentity, serial: Int) -> URL {
        dir.appending(path: "\(identity.vmHash)-\(serial % 10000).qmp")
    }

    /// Creates the directory, readable by this user only.
    public static func prepare(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        chmod(dir.path(percentEncoded: false), 0o700)
    }
}

// MARK: - When hosts run

/// Decides which hosts run (pure; the main app runs the timers and the
/// launches). A host runs while its program has an open app window
/// (mirrored or minimised). It is asked to quit after its program has had
/// none for `quitDelay`, so a splash → main window swap keeps it. A host
/// that exits by itself while its program still has windows is relaunched
/// after `relaunchDelay`, at most `maxRelaunches` times a minute.
public struct AppHostPlan: Sendable, Equatable {
    public static let quitDelay = 2.0
    public static let relaunchDelay = 1.0
    public static let maxRelaunches = 3

    public enum Action: Sendable, Equatable {
        case launch(String, activate: Bool)
        case quit(String)
        /// Call `update` again after this many seconds.
        case checkAfter(Double)
    }

    public private(set) var running: Set<String> = []
    private var emptySince: [String: Double] = [:]
    private var exits: [String: [Double]] = [:]
    /// Keys whose host kept exiting: not launched again by this plan.
    public private(set) var abandoned: Set<String> = []
    private var started = false

    public init() {}

    /// App keys with an open app window, and the key of the front-most one.
    public static func openApps(_ windows: [UInt64: ZenWindowInfo], order: [UInt64]) -> (keys: Set<String>, front: String?) {
        let keys = Set(windows.values.filter(\.isOpenAppWindow).map(\.appKey))
        let front = order.lazy.compactMap { windows[$0] }.first(where: \.isMirrored)?.appKey
        return (keys, front)
    }

    /// Call after every change to the window list, and when a `checkAfter` is due.
    public mutating func update(openApps: Set<String>, frontApp: String?, now: Double) -> [Action] {
        var actions: [Action] = []
        var nextCheck: Double?
        func check(_ d: Double) { nextCheck = min(nextCheck ?? d, d) }
        let initial = !started
        started = true
        for key in openApps.sorted() where !running.contains(key) && !abandoned.contains(key) {
            if let last = exits[key]?.last, now - last < Self.relaunchDelay {
                check(Self.relaunchDelay - (now - last))
                continue
            }
            running.insert(key)
            emptySince[key] = nil
            // At Zen entry only the front program's host comes forward; a
            // program opened later comes forward like a Mac app on launch.
            let relaunch = exits[key] != nil
            actions.append(.launch(key, activate: !relaunch && (initial ? key == frontApp : true)))
        }
        for key in running.sorted() {
            if openApps.contains(key) { emptySince[key] = nil; continue }
            let since = emptySince[key] ?? now
            emptySince[key] = since
            if now - since >= Self.quitDelay {
                running.remove(key)
                emptySince[key] = nil
                actions.append(.quit(key))
            } else {
                check(Self.quitDelay - (now - since))
            }
        }
        if let nextCheck { actions.append(.checkAfter(nextCheck)) }
        return actions
    }

    /// A host process ended. If the plan still wanted it, that was a crash:
    /// it is relaunched by a later `update` (rate-limited).
    public mutating func hostExited(_ key: String, now: Double) {
        guard running.remove(key) != nil else { return }
        emptySince[key] = nil
        var times = (exits[key] ?? []).filter { now - $0 < 60 }
        times.append(now)
        exits[key] = times
        if times.count > Self.maxRelaunches { abandoned.insert(key) }
    }
}

// MARK: - Icons

/// The program's icon from the agent (`IconImage`), checked as untrusted
/// data (docs/06 "Host-side validation rules"): PNG only, size-capped,
/// decoded by ImageIO in-process only after those checks.
public enum AppHostIcon {
    public static let maxBytes = 512 * 1024
    public static let maxPixels = 1024
    static let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]

    public static func decode(png: Data) throws -> CGImage {
        guard !png.isEmpty, png.count <= maxBytes else { throw AppHostError.badIcon("\(png.count) bytes (at most \(maxBytes))") }
        guard png.count > pngSignature.count, Array(png.prefix(pngSignature.count)) == pngSignature else {
            throw AppHostError.badIcon("not a PNG")
        }
        let options = [kCGImageSourceTypeIdentifierHint: UTType.png.identifier,
                       kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(png as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1 else { throw AppHostError.badIcon("not a single PNG image") }
        // Dimensions before decoding pixels.
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int, let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= maxPixels, h <= maxPixels else { throw AppHostError.badIcon("bad dimensions") }
        guard let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw AppHostError.badIcon("undecodable") }
        return image
    }

    /// The size hosts and the broker ask the agent for (`GetIcon`).
    public static let requestSize: UInt32 = 256

    /// Checks a PNG from the guest (`decode`) and writes it as the `.icns`
    /// at `url` (an `AppHostBundle.iconCache`). Returns the image.
    @discardableResult
    public static func save(png: Data, to url: URL) throws -> CGImage {
        let image = try decode(png: png)
        try writeICNS(image, to: url)
        return image
    }

    /// Writes an `.icns` with the sizes the Dock and Cmd-Tab use.
    public static func writeICNS(_ image: CGImage, to url: URL) throws {
        let sizes = [16, 32, 64, 128, 256, 512]
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.icns.identifier as CFString, sizes.count, nil) else {
            throw AppHostError.badIcon("can't write icns")
        }
        for s in sizes {
            guard let scaled = render(size: s, { ctx, rect in
                ctx.interpolationQuality = .high
                ctx.draw(image, in: fit(CGSize(width: image.width, height: image.height), in: rect))
            }) else { continue }
            CGImageDestinationAddImage(dest, scaled, nil)
        }
        guard CGImageDestinationFinalize(dest) else { throw AppHostError.badIcon("can't write icns") }
    }

    /// Until the agent answers `GetIcon`: the name's first letter on a
    /// neutral rounded square, so tiles are at least told apart.
    public static func placeholder(name: String, size: Int = 512) -> CGImage? {
        render(size: size) { ctx, rect in
            let inset = rect.insetBy(dx: rect.width * 0.1, dy: rect.height * 0.1)
            let path = CGPath(roundedRect: inset, cornerWidth: inset.width * 0.225, cornerHeight: inset.width * 0.225, transform: nil)
            ctx.addPath(path)
            ctx.setFillColor(CGColor(red: 0.20, green: 0.42, blue: 0.75, alpha: 1))
            ctx.fillPath()
            let letter = name.first.map { String($0).uppercased() } ?? "?"
            let font = CTFontCreateUIFontForLanguage(.system, inset.height * 0.55, nil)
                ?? CTFontCreateWithName("Helvetica" as CFString, inset.height * 0.55, nil)
            let attrs = [kCTFontAttributeName: font,
                         kCTForegroundColorAttributeName: CGColor(gray: 1, alpha: 1)] as CFDictionary
            guard let str = CFAttributedStringCreate(nil, letter as CFString, attrs) else { return }
            let line = CTLineCreateWithAttributedString(str)
            let bounds = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
            ctx.textPosition = CGPoint(x: inset.midX - bounds.midX, y: inset.midY - bounds.midY)
            CTLineDraw(line, ctx)
        }
    }

    static func fit(_ size: CGSize, in rect: CGRect) -> CGRect {
        let s = min(rect.width / size.width, rect.height / size.height)
        let w = size.width * s, h = size.height * s
        return CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
    }

    static func render(size: Int, _ draw: (CGContext, CGRect) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        draw(ctx, CGRect(x: 0, y: 0, width: size, height: size))
        return ctx.makeImage()
    }
}
