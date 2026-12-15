import Foundation

/// Makes sure the guest drivers are there before something needs them: a
/// new VM's payload (`seemlessctl image build`) or a tools CD (`seemlessctl
/// tools install`). Downloads every pinned release the store still lacks
/// (`GuestDriverInstaller`, SHA-256 checked) unless a folder was found
/// elsewhere (an explicit one, a developer's `build/guest-drivers`). The
/// app runs its own downloads (it shows their progress) with the same rule.
public enum GuestDriverSetup {
    public struct Unavailable: Error, Equatable, CustomStringConvertible {
        /// Release title and why it failed, per failed download.
        public var failures: [String]
        public var missing: [String]

        public var description: String {
            var text = "Seemless needs the Windows drivers (\(missing.joined(separator: ", "))) and could not get them"
            if !failures.isEmpty { text += ": " + failures.joined(separator: " ") }
            return text + " Try again once this Mac is online (`seemlessctl drivers fetch`)."
        }
    }

    /// The drivers to use: found, or downloaded now. Throws `Unavailable`
    /// when the 3D driver or the network and agent-channel drivers are still
    /// missing afterwards. `source` swaps a release's URL (tests).
    public static func ensure(store: GuestDriverStore, explicit: URL? = nil,
                              source: @Sendable (GuestDriverRelease) -> GuestDriverRelease = { $0 },
                              log: @Sendable (String) -> Void = { _ in }) async throws -> GuestDrivers {
        if let explicit {
            let d = GuestDrivers(root: explicit)
            guard d.hasGraphicsDriver else {
                throw Unavailable(failures: [], missing: ["\(GuestDrivers.graphicsINF) in \(explicit.path(percentEncoded: false))"])
            }
            return d
        }
        var failures: [String] = []
        let found = GuestDrivers.locate(supportDirectory: store.directory)
        for pin in GuestDriverRelease.all where store.needsDownload(found: found, release: pin) {
            let release = source(pin)
            log("downloading \(pin.title) \(pin.tag) (\(release.url.absoluteString))")
            do {
                try await GuestDriverInstaller(release: release, store: store).install()
                log("installed \(pin.title) (sha256 \(pin.sha256.prefix(12))… verified)")
            } catch {
                failures.append("\(pin.title): \(error)")
            }
        }
        let drivers = GuestDrivers.locate(supportDirectory: store.directory)
        var missing: [String] = []
        if drivers?.hasGraphicsDriver != true { missing.append("3D graphics") }
        if drivers?.hasNetworkAndAgentDrivers != true { missing.append("network and agent channel") }
        guard let drivers, missing.isEmpty else { throw Unavailable(failures: failures, missing: missing) }
        return drivers
    }
}
