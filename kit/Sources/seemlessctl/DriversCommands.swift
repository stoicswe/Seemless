import ArgumentParser
import Foundation
import SeemlessKit

/// `seemlessctl drivers`: the guest drivers the app downloads on the
/// user's Mac (kit `GuestDriverInstaller`): UTM's signed Neptune graphics
/// driver (owner Q13) and Fedora's virtio-win NetKVM + vioserial.
struct DriversCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "drivers",
        abstract: "Show or download the guest drivers (UTM's Neptune graphics driver, virtio-win NetKVM and vioserial).",
        subcommands: [Status.self, Fetch.self], defaultSubcommand: Status.self)

    struct Common: ParsableArguments {
        @Option(help: ArgumentHelp("Storage root (default: ~/Library/Application Support/Seemless).", valueName: "dir"))
        var root: String?

        var store: GuestDriverStore {
            GuestDriverStore(layout: root.map { StorageLayout(root: URL(filePath: $0, directoryHint: .isDirectory)) } ?? .default)
        }
    }

    static func release(named name: String) throws -> GuestDriverRelease {
        guard let r = GuestDriverRelease.all.first(where: { $0.name == name }) else {
            throw ValidationError("unknown release '\(name)' (one of: \(GuestDriverRelease.all.map(\.name).joined(separator: ", ")))")
        }
        return r
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print each pin, its install and which folder installs would use.")
        @OptionGroup var common: Common

        @Option(help: ArgumentHelp("Use this drivers folder instead of looking for one (it must hold viogpu3d).", valueName: "dir"))
        var guestDrivers: String?

        func run() async throws {
            let store = common.store
            let found = GuestDrivers.locate(explicit: guestDrivers.map { URL(filePath: $0, directoryHint: .isDirectory) },
                                            supportDirectory: store.directory)
            print("store     \(store.directory.path(percentEncoded: false))")
            print("in use    \(found.map { "\($0.root.path(percentEncoded: false)) (\($0.driverNames.joined(separator: ", ")))" } ?? "none")")
            for pin in GuestDriverRelease.all {
                print("")
                print("\(pin.name) (\(pin.components.map(\.driverFolder).joined(separator: ", ")))")
                print("  pinned    \(pin.tag) \(pin.url.absoluteString)")
                print("  sha256    \(pin.sha256) (\(pin.size) bytes)")
                if let r = store.record(pin) {
                    let current = store.installed(pin) != nil
                    print("  installed \(r.tag) \(r.sha256.prefix(12))… \(current ? "(current)" : "(NOT the pinned release, or incomplete)")")
                } else {
                    print("  installed no")
                }
                print("  download  \(store.needsDownload(found: found, release: pin) ? "needed" : "not needed")")
            }
        }
    }

    struct Fetch: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Download, verify (SHA-256) and install the pinned releases into the storage root.")
        @OptionGroup var common: Common

        @Option(name: .customLong("release"), help: ArgumentHelp(
            "Only this release (\(GuestDriverRelease.all.map(\.name).joined(separator: ", "))); repeatable. Default: all.",
            valueName: "name"))
        var releases: [String] = []

        @Option(help: ArgumentHelp("Fetch the same file from another URL (the hash still decides; for tests). Needs exactly one --release.", valueName: "url"))
        var url: String?

        func validate() throws {
            for name in releases { _ = try DriversCommand.release(named: name) }
            if url != nil, releases.count != 1 { throw ValidationError("--url needs exactly one --release") }
        }

        func run() async throws {
            var list = try releases.isEmpty ? GuestDriverRelease.all : releases.map(DriversCommand.release(named:))
            if let url {
                guard let u = URL(string: url), u.scheme == "https" || u.scheme == "http" else {
                    throw ValidationError("--url must be an http(s) URL")
                }
                list[0] = list[0].fetched(from: u)
            }
            let store = common.store
            for release in list {
                if store.installed(release) != nil {
                    print("\(release.name): already installed")
                    continue
                }
                print("\(release.name): fetching \(release.url.absoluteString)")
                let tick = ProgressPrinter()
                do {
                    let d = try await GuestDriverInstaller(release: release, store: store).install { tick.show($0) }
                    print("\(release.name): installed \(release.tag) (sha256 \(release.sha256.prefix(12))… verified): \(d.root.path(percentEncoded: false)) [\(d.driverNames.joined(separator: ", "))]")
                } catch let e as GuestDriverDownloadError {
                    throw ValidationError("\(release.name): \(e.description)")
                }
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
