import Foundation

/// App-wide settings that decide where things are (Seemless ▸ Settings ▸
/// General and Developer). Stored in the app's user defaults, not in the
/// storage root, because one of them is the storage root itself. They
/// replace `SEEMLESS_ROOT`, `SEEMLESS_PREFIX`, `SEEMLESS_IMAGE_ASSETS`,
/// `SEEMLESS_GUEST_DRIVERS`, `SEEMLESS_DRIVERS_URL`, `SEEMLESS_SCREENSHOT_DIR`
/// and `SEEMLESS_DISPLAY_LOG` (docs/01 D17). Empty means the default.
/// Zen and per-app-host switches are `DeveloperSettings` (`<root>/developer.json`).
public struct AppPreferences: Sendable, Equatable {
    /// General: the storage root (images, VMs, caches). Nil:
    /// `~/Library/Application Support/Seemless`. Applies at the next launch.
    public var storageRoot: String?
    /// General: where screenshots are saved. Nil: where macOS saves them.
    public var screenshotDirectory: String?
    /// Developer: the host stack prefix (QEMU, swtpm, firmware). Nil: the
    /// app bundle's, else `build/prefix` in the repository. Next launch.
    public var hostStackPrefix: String?
    /// Developer: the image/ folder (unattend, recipes, WinPE scripts). Next launch.
    public var imageAssets: String?
    /// Developer: a guest drivers folder holding viogpu3d, used instead of
    /// the downloaded one or the repository's. Next launch.
    public var guestDrivers: String?
    /// Developer: fetch the pinned driver release from this URL instead
    /// (a local server for tests; the SHA-256 still decides).
    public var driversURL: String?
    /// Developer: the same for the virtio-win RPM (NetKVM, vioserial).
    public var virtioDriversURL: String?
    /// Developer: log every guest size request of the desktop window.
    public var logDisplaySizeRequests: Bool
    /// General ▸ FineWine: FineWine's data folder, where its runtime file
    /// goes (WP6.9). Nil: `~/Library/Application Support/FineWine`.
    public var fineWineFolder: String?

    public init(storageRoot: String? = nil, screenshotDirectory: String? = nil, hostStackPrefix: String? = nil,
                imageAssets: String? = nil, guestDrivers: String? = nil, driversURL: String? = nil,
                virtioDriversURL: String? = nil, logDisplaySizeRequests: Bool = false, fineWineFolder: String? = nil) {
        self.storageRoot = storageRoot
        self.screenshotDirectory = screenshotDirectory
        self.hostStackPrefix = hostStackPrefix
        self.imageAssets = imageAssets
        self.guestDrivers = guestDrivers
        self.driversURL = driversURL
        self.virtioDriversURL = virtioDriversURL
        self.logDisplaySizeRequests = logDisplaySizeRequests
        self.fineWineFolder = fineWineFolder
    }

    /// FineWine's data folder (the setting, else FineWine's default).
    public var fineWineRoot: URL { Self.checkedFolder(fineWineFolder) ?? FineWineRegistration.defaultRoot }

    // MARK: Storage

    enum Key: String, CaseIterable {
        case storageRoot, screenshotDirectory, hostStackPrefix, imageAssets, guestDrivers, driversURL, virtioDriversURL,
             logDisplaySizeRequests, fineWineFolder
        var name: String { "Seemless." + rawValue }
    }

    public static func load(from defaults: UserDefaults = .standard) -> AppPreferences {
        func s(_ k: Key) -> String? {
            guard let v = defaults.string(forKey: k.name)?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
            return v
        }
        return AppPreferences(storageRoot: s(.storageRoot), screenshotDirectory: s(.screenshotDirectory),
                              hostStackPrefix: s(.hostStackPrefix), imageAssets: s(.imageAssets),
                              guestDrivers: s(.guestDrivers), driversURL: s(.driversURL),
                              virtioDriversURL: s(.virtioDriversURL),
                              logDisplaySizeRequests: defaults.bool(forKey: Key.logDisplaySizeRequests.name),
                              fineWineFolder: s(.fineWineFolder))
    }

    public func save(to defaults: UserDefaults = .standard) {
        func set(_ k: Key, _ v: String?) {
            if let v, !v.trimmingCharacters(in: .whitespaces).isEmpty { defaults.set(v, forKey: k.name) }
            else { defaults.removeObject(forKey: k.name) }
        }
        set(.storageRoot, storageRoot)
        set(.screenshotDirectory, screenshotDirectory)
        set(.hostStackPrefix, hostStackPrefix)
        set(.imageAssets, imageAssets)
        set(.guestDrivers, guestDrivers)
        set(.driversURL, driversURL)
        set(.virtioDriversURL, virtioDriversURL)
        set(.fineWineFolder, fineWineFolder)
        if logDisplaySizeRequests { defaults.set(true, forKey: Key.logDisplaySizeRequests.name) }
        else { defaults.removeObject(forKey: Key.logDisplaySizeRequests.name) }
    }

    // MARK: Checked values

    /// An absolute folder path (with `~` expanded), else nil.
    public static func checkedFolder(_ path: String?) -> URL? {
        guard let p = path?.trimmingCharacters(in: .whitespaces), !p.isEmpty, !p.contains("\0") else { return nil }
        let expanded = (p as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { return nil }
        return URL(filePath: expanded, directoryHint: .isDirectory).standardizedFileURL
    }

    /// An http(s) URL with a host, else nil.
    public static func checkedURL(_ text: String?) -> URL? {
        guard let t = text?.trimmingCharacters(in: .whitespaces), let u = URL(string: t),
              u.scheme == "https" || u.scheme == "http", u.host?.isEmpty == false else { return nil }
        return u
    }

    /// Why a value would be ignored, for the Settings form.
    public var problems: [String] {
        var out: [String] = []
        for (label, value) in [("Storage folder", storageRoot), ("Screenshot folder", screenshotDirectory),
                               ("Host stack folder", hostStackPrefix), ("Image assets folder", imageAssets),
                               ("Guest drivers folder", guestDrivers), ("FineWine folder", fineWineFolder)] where value != nil && Self.checkedFolder(value) == nil {
            out.append("\(label) must be an absolute path")
        }
        if driversURL != nil, Self.checkedURL(driversURL) == nil { out.append("Driver download URL must be an http(s) URL") }
        if virtioDriversURL != nil, Self.checkedURL(virtioDriversURL) == nil {
            out.append("virtio-win download URL must be an http(s) URL")
        }
        return out
    }
}

/// What this launch uses: a launch argument wins over the setting, the
/// setting over the default. Resolved once at launch (the app's paths do
/// not change while it runs).
public struct AppLocations: Sendable, Equatable {
    public var layout: StorageLayout
    /// Nil: `HostStack.locate()`'s own search.
    public var hostStackPrefix: URL?
    public var imageAssets: URL?
    public var guestDrivers: URL?
    /// Nil: the pinned release's own URL.
    public var driversURL: URL?
    /// Nil: the pinned virtio-win RPM's own URL.
    public var virtioDriversURL: URL?
    /// Nil: `VMScreenshot.defaultDirectory()`.
    public var screenshotDirectory: URL?
    public var logDisplaySizeRequests: Bool

    public static func resolve(preferences p: AppPreferences, launch a: AppLaunchArguments) -> AppLocations {
        let root = a.root ?? AppPreferences.checkedFolder(p.storageRoot)
        return AppLocations(
            layout: root.map { StorageLayout(root: $0) } ?? .default,
            hostStackPrefix: a.prefix ?? AppPreferences.checkedFolder(p.hostStackPrefix),
            imageAssets: a.imageAssets ?? AppPreferences.checkedFolder(p.imageAssets),
            guestDrivers: a.guestDrivers ?? AppPreferences.checkedFolder(p.guestDrivers),
            driversURL: a.driversURL ?? AppPreferences.checkedURL(p.driversURL),
            virtioDriversURL: a.virtioDriversURL ?? AppPreferences.checkedURL(p.virtioDriversURL),
            screenshotDirectory: a.screenshotDirectory ?? AppPreferences.checkedFolder(p.screenshotDirectory),
            logDisplaySizeRequests: a.displayLog || p.logDisplaySizeRequests)
    }
}
