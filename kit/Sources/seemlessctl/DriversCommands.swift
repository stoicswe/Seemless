import ArgumentParser
import Foundation
import SeemlessKit

/// `seemlessctl drivers`: the Neptune guest driver the app downloads from
/// UTM's signed release (owner Q13; kit `GuestDriverInstaller`).
struct DriversCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "drivers",
        abstract: "Show or download the guest graphics driver (UTM's signed Neptune release).",
        subcommands: [Status.self, Fetch.self], defaultSubcommand: Status.self)

    struct Common: ParsableArguments {
        @Option(help: ArgumentHelp("Storage root (default: ~/Library/Application Support/Seemless).", valueName: "dir"))
        var root: String?

        var store: GuestDriverStore {
            GuestDriverStore(layout: root.map { StorageLayout(root: URL(filePath: $0, directoryHint: .isDirectory)) } ?? .default)
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the pin, the install and which folder installs would use.")
        @OptionGroup var common: Common

        @Option(help: ArgumentHelp("Use this drivers folder instead of looking for one (it must hold viogpu3d).", valueName: "dir"))
        var guestDrivers: String?

        func run() async throws {
            let pin = GuestDriverRelease.pinned
            let store = common.store
            print("pinned    \(pin.tag) \(pin.url.absoluteString)")
            print("sha256    \(pin.sha256) (\(pin.size) bytes)")
            print("store     \(store.directory.path(percentEncoded: false))")
            if let r = store.record {
                let current = store.installed(pin) != nil
                print("installed \(r.tag) \(r.sha256.prefix(12))… \(current ? "(current)" : "(NOT the pinned release)")")
            } else {
                print("installed no")
            }
            let found = GuestDrivers.locate(explicit: guestDrivers.map { URL(filePath: $0, directoryHint: .isDirectory) },
                                            supportDirectory: store.directory)
            print("in use    \(found.map { "\($0.root.path(percentEncoded: false)) (\($0.driverNames.joined(separator: ", ")))" } ?? "none")")
            print("download  \(store.needsDownload(found: found) ? "needed" : "not needed")")
        }
    }

    struct Fetch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download, verify (SHA-256) and install the pinned release into the storage root.")
        @OptionGroup var common: Common

        @Option(help: ArgumentHelp("Fetch the same file from another URL (the hash still decides; for tests).", valueName: "url"))
        var url: String?

        func run() async throws {
            var release = GuestDriverRelease.pinned
            if let url {
                guard let u = URL(string: url), u.scheme == "https" || u.scheme == "http" else {
                    throw ValidationError("--url must be an http(s) URL")
                }
                release = release.fetched(from: u)
            }
            let store = common.store
            if let done = store.installed(release) {
                print("already installed: \(done.root.path(percentEncoded: false))")
                return
            }
            print("fetching \(release.url.absoluteString)")
            let tick = ProgressPrinter()
            do {
                let d = try await GuestDriverInstaller(release: release, store: store).install { tick.show($0) }
                print("installed \(release.tag) (sha256 \(release.sha256.prefix(12))… verified): \(d.root.path(percentEncoded: false)) [\(d.driverNames.joined(separator: ", "))]")
            } catch let e as GuestDriverDownloadError {
                throw ValidationError(e.description)
            }
        }
    }
}

/// Prints a line per 10 % and per phase.
private final class ProgressPrinter: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (GuestDriverProgress.Phase, Int)?

    func show(_ p: GuestDriverProgress) {
        let step = Int(p.fraction * 10)
        let line: String? = lock.withLock {
            if let last, last.0 == p.phase, last.1 == step { return nil }
            last = (p.phase, step)
            return p.phase == .downloading ? "  downloading \(p.received)/\(p.total) bytes" : "  \(p.phase.rawValue)"
        }
        if let line { print(line) }
    }
}
