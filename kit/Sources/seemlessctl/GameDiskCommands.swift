import ArgumentParser
import Foundation
import SeemlessKit

/// `seemlessctl game-disk serve`: a game disk on an NBD socket, for tests
/// and experiments (S7). Seemless's own runner plugs it in by itself.
struct GameDiskCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "game-disk",
        abstract: "Serve a Mac folder as an exFAT game disk over NBD (tests; S7).",
        subcommands: [Serve.self, Commit.self, Pending.self, Apply.self, Discard.self])

    struct Serve: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Serve --folder on --socket until interrupted; guest writes go to --overlay.")
        @Option(help: ArgumentHelp("The Mac folder.", valueName: "dir")) var folder: String
        @Option(help: ArgumentHelp("Unix socket to serve on (0600).", valueName: "path")) var socket: String
        @Option(help: ArgumentHelp("Folder for the write overlay.", valueName: "dir")) var overlay: String
        @Option(help: "Room for guest writes, MiB.") var freeMib: UInt64 = 4096
        @Option(help: "Volume label (≤ 11 characters).") var label = "GAME"

        func run() throws {
            let vol = try ExFATVolume(root: URL(filePath: folder), label: label, freeBytes: freeMib << 20)
            for s in vol.skipped { FileHandle.standardError.write(Data("skipped \(s.path): \(s.reason)\n".utf8)) }
            let ov = try GameDiskOverlay(directory: URL(filePath: overlay), size: vol.byteSize)
            let server = GameDiskServer(volume: vol, overlay: ov, socketPath: socket)
            setvbuf(stdout, nil, _IOLBF, 0)
            // Block the signals before the server thread starts, so only
            // sigwait below sees them.
            var set = sigset_t()
            // A shell starts background jobs with SIGINT ignored, and an
            // ignored signal never reaches sigwait.
            signal(SIGINT, SIG_DFL); signal(SIGTERM, SIG_DFL)
            sigemptyset(&set); sigaddset(&set, SIGINT); sigaddset(&set, SIGTERM)
            pthread_sigmask(SIG_BLOCK, &set, nil)
            try server.start()
            print("serving \(vol.nodes.count) entries, \(vol.byteSize >> 20) MiB volume on \(socket)")
            var sig: Int32 = 0
            sigwait(&set, &sig)
            server.stop()
            try? ov.flush()
            print("stopped; \(ov.writtenBlocks.count) blocks written by the guest")
            for l in server.log { print(l) }
        }
    }

    struct Commit: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Apply an overlay left by `serve` to --folder (the folder must be as it was when served).")
        @Option(help: ArgumentHelp("The Mac folder.", valueName: "dir")) var folder: String
        @Option(help: ArgumentHelp("Overlay folder from `serve`.", valueName: "dir")) var overlay: String
        @Option(help: "Room for guest writes, MiB (as when served).") var freeMib: UInt64 = 4096
        @Flag(help: "Print the plan only.") var dryRun = false

        func run() throws {
            let vol = try ExFATVolume(root: URL(filePath: folder), freeBytes: freeMib << 20)
            let dir = URL(filePath: overlay)
            let blocks = try GameDiskOverlay.load(directory: dir, size: vol.byteSize)
            let view = try GameDiskView(volume: vol, overlayData: dir.appending(path: "overlay"), written: blocks)
            let reader = try ExFATReader(read: view.read, expectedSize: vol.byteSize)
            print("volume \(reader.dirty ? "dirty" : "clean"), \(blocks.count) blocks written")
            if reader.dirty { throw ValidationError("not committed: the volume is marked dirty") }
            let plan = GameDiskCommit.plan(original: vol, guest: try reader.entries(), written: blocks, reader: reader)
            print("created \(plan.summary.created), changed \(plan.summary.changed), renamed \(plan.summary.renamed), deleted \(plan.summary.deleted)")
            for op in plan.ops { print("  \(op)") }
            if !dryRun { try plan.apply(root: vol.root, reader: reader, journal: dir.appending(path: "commit.json")); print("committed") }
        }
    }

    struct Pending: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List game folders whose writes from a play wait to be applied.")
        @OptionGroup var root: RootOption
        func run() throws {
            let list = GameDiskSession.pending(storage: root.layout.root)
            if list.isEmpty { print("no pending game writes"); return }
            for r in list { print("\(r.folder)\t\(r.state)\t\(r.reason ?? "")") }
        }
    }

    struct Apply: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Apply a game folder's pending writes (checked as at the end of a play).")
        @OptionGroup var root: RootOption
        @Option(help: ArgumentHelp("The Mac game folder.", valueName: "dir")) var folder: String
        func run() throws {
            let o = try GameDiskSession.applyPending(folder: URL(filePath: folder), storage: root.layout.root)
            print("writes \(o.writes.rawValue)\(o.summary.map { ": \($0)" } ?? "")\(o.reason.map { ": \($0)" } ?? "")")
            if o.writes == .pending { throw ExitCode(1) }
        }
    }

    struct Discard: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Drop a game folder's pending writes.")
        @OptionGroup var root: RootOption
        @Option(help: ArgumentHelp("The Mac game folder.", valueName: "dir")) var folder: String
        func run() throws {
            try GameDiskSession.discardPending(folder: URL(filePath: folder), storage: root.layout.root)
            print("discarded")
        }
    }
}

/// `--root` alone (game disk storage needs no VM).
struct RootOption: ParsableArguments {
    @Option(name: .long, help: ArgumentHelp("Storage root (default: ~/Library/Application Support/Seemless).", valueName: "dir"))
    var root: String?
    var layout: StorageLayout { root.map { StorageLayout(root: URL(filePath: $0)) } ?? .default }
}
