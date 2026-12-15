import Foundation

/// The Windows ARM64 guest drivers injected while installing (docs/03 step
/// 5): the `viogpu3d` 3D display driver (Neptune/Triton UMD), and, when
/// present, `netkvm` (network) and `vioserial` (agent channel). One
/// subfolder per driver holding its `.inf`.
///
/// This only finds a folder that is already there. Releases get the 3D
/// driver by downloading UTM's signed release on the user's Mac (owner
/// decision Q13; `GuestDriverInstaller` into `GuestDriverStore`).
public struct GuestDrivers: Sendable, Equatable {
    public var root: URL

    public init(root: URL) { self.root = root }

    /// The 3D driver's INF; without it Windows only has Basic Display.
    public static let graphicsINF = "viogpu3d.inf"

    /// `.inf` file names (lowercased) anywhere under `root`, sorted.
    public var infFiles: [String] {
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil,
                                                     options: [.skipsHiddenFiles]) else { return [] }
        var names: [String] = []
        for case let url as URL in e where url.pathExtension.lowercased() == "inf" {
            names.append(url.lastPathComponent.lowercased())
        }
        return names.sorted()
    }

    public var hasGraphicsDriver: Bool { infFiles.contains(Self.graphicsINF) }

    /// INFs of the network and agent-channel drivers (virtio-win).
    public static let networkINF = "netkvm.inf"
    public static let agentChannelINF = "vioser.inf"

    /// NetKVM and vioserial are both there.
    public var hasNetworkAndAgentDrivers: Bool {
        let infs = infFiles
        return infs.contains(Self.networkINF) && infs.contains(Self.agentChannelINF)
    }

    /// Driver names for display ("viogpu3d", "netkvm", …).
    public var driverNames: [String] { infFiles.map { String($0.dropLast(4)) } }

    /// `explicit` (`seemlessctl --guest-drivers`, the app's Developer
    /// settings), else `Contents/Resources/guest-drivers` of
    /// the app bundle running this code (releases leave it empty since Q13),
    /// else `supportDirectory` (the downloaded drivers,
    /// `GuestDriverStore.directory`), else `build/guest-drivers` in the
    /// repository containing the executable or the current directory. Only
    /// folders holding the 3D driver count, except that a downloaded folder
    /// holding other drivers (NetKVM, vioserial without viogpu3d, when the
    /// graphics download failed) is used when nothing else is found. Never
    /// reads the environment (D17).
    public static func locate(explicit: URL? = nil,
                              supportDirectory: URL? = nil,
                              executable: URL = URL(filePath: CommandLine.arguments.first ?? ""),
                              currentDirectory: URL = URL(filePath: FileManager.default.currentDirectoryPath,
                                                          directoryHint: .isDirectory)) -> GuestDrivers? {
        if let explicit {
            let d = GuestDrivers(root: explicit)
            return d.hasGraphicsDriver ? d : nil
        }
        let exeDir = executable.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = exeDir.deletingLastPathComponent()
        if contents.lastPathComponent == "Contents" {
            let bundled = GuestDrivers(root: contents.appending(path: "Resources/guest-drivers", directoryHint: .isDirectory))
            if bundled.hasGraphicsDriver { return bundled }
        }
        if let supportDirectory {
            let downloaded = GuestDrivers(root: supportDirectory)
            if downloaded.hasGraphicsDriver { return downloaded }
        }
        for start in [exeDir, currentDirectory] {
            var dir = start
            for _ in 0..<8 {
                let candidate = GuestDrivers(root: dir.appending(path: "build/guest-drivers", directoryHint: .isDirectory))
                if candidate.hasGraphicsDriver { return candidate }
                dir.deleteLastPathComponent()
            }
        }
        if let supportDirectory {
            let partial = GuestDrivers(root: supportDirectory)
            if !partial.infFiles.isEmpty { return partial }
        }
        return nil
    }
}
