import CryptoKit
import Foundation

/// One `play` of a Mac game folder (runner contract §2A.11, S7 §4a/§4b):
/// the folder as an exFAT disk plugged into the VM and mounted at a guest
/// folder, and at the end the guest's writes applied to the Mac folder, or
/// kept as pending writes when they can't be.
///
/// State lives in `<root>/game-disks/<key>/` (key: the folder's path):
/// `session.json`, `overlay`, `overlay.map`, `lock`. The lock (flock) is held
/// while a play runs, so a second play of the same folder is refused, and it
/// goes away with the process, so a crashed broker leaves pending writes,
/// never a stuck lock.
public final class GameDiskSession: @unchecked Sendable {
    /// The game disk's volume label: Seemless's own, so the app can tell
    /// Windows' AutoPlay toast for it from others' and dismiss it
    /// (`GuestNotifications.isSeemlessDriveAutoPlay`).
    public static let volumeLabel = "SLGAME"
    /// The label of sessions recorded before `label` existed.
    static let legacyVolumeLabel = "GAME"

    public struct Record: Codable, Sendable, Equatable {
        public var folder: String
        public var mountAt: String
        public var serial: UInt32
        public var freeBytes: UInt64
        /// Every file and folder of the Mac folder at mount: path, size,
        /// modification time (ns). Pending writes are used only while it
        /// still matches.
        public var fingerprint: [Entry]
        /// "running" while plugged; "pending" when writes wait to be applied.
        public var state: String
        public var reason: String?
        public var started: Date
        /// The volume label (nil: "GAME", sessions before 2026-12-15).
        public var label: String?
        public struct Entry: Codable, Sendable, Equatable { public var path: String; public var size: UInt64; public var mtime: Int64 }
    }

    public enum Writes: String, Codable, Sendable { case none, saved, pending }

    public struct Outcome: Sendable, Equatable {
        public var writes: Writes
        public var reason: String?
        public var summary: String?
    }

    public enum Failure: Error, CustomStringConvertible, Equatable {
        case inUse(String)
        case refused(String)
        case vm(String)
        public var description: String {
            switch self {
            case .inUse(let f): return "\(f) is already in use by another play"
            case .refused(let w), .vm(let w): return w
            }
        }
    }

    /// Room for the guest's writes: max(4 GiB, 25 % of the folder), at most 64 GiB (S7 §4b).
    public static func quota(folderBytes: UInt64) -> UInt64 {
        min(max(4 << 30, folderBytes / 4), 64 << 30)
    }

    public static func key(_ folder: URL) -> String {
        let h = SHA256.hash(data: Data(folder.standardizedFileURL.path(percentEncoded: false).utf8))
        return h.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public let folder: URL
    public let mountAt: String
    public let directory: URL
    public private(set) var record: Record
    public private(set) var volume: ExFATVolume
    public private(set) var server: GameDiskServer?
    private(set) var lockFD: Int32
    private(set) var mountLockFD: Int32
    /// Pending writes from an earlier session were carried into this one.
    public private(set) var carried = false

    var node: String { "sl-gd-\(String(format: "%08x", record.serial))" }
    var device: String { "sl-gd-dev-\(String(format: "%08x", record.serial))" }

    /// Takes the folder's lock and builds the volume (carrying pending
    /// writes when the folder is unchanged since they were made).
    public init(folder: URL, mountAt: String, storage: URL) throws {
        self.folder = folder.standardizedFileURL
        self.mountAt = mountAt
        let base = storage.appending(path: "game-disks", directoryHint: .isDirectory)
        directory = base.appending(path: Self.key(folder), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        chmod(base.path(percentEncoded: false), 0o700)
        lockFD = try Self.lock(directory.appending(path: "lock"), what: folder.path(percentEncoded: false))
        let mounts = base.appending(path: "mounts", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: mounts, withIntermediateDirectories: true)
        let mkey = SHA256.hash(data: Data(mountAt.lowercased().utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        do { mountLockFD = try Self.lock(mounts.appending(path: mkey), what: mountAt) } catch { close(lockFD); throw error }

        do {
            let recordURL = directory.appending(path: "session.json")
            let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
            let old = try? dec.decode(Record.self, from: Data(contentsOf: recordURL))
            let probe = try ExFATVolume(root: self.folder, freeBytes: 0, serial: 1)
            let print = Self.fingerprint(probe)
            let folderBytes = probe.nodes.reduce(UInt64(0)) { $0 + $1.size }
            if let old, old.fingerprint == print, old.folder == self.folder.path(percentEncoded: false) {
                // An earlier session's writes wait: show the guest the disk as
                // that session left it.
                volume = try ExFATVolume(root: self.folder, label: old.label ?? Self.legacyVolumeLabel, freeBytes: old.freeBytes, serial: old.serial)
                record = old
                record.mountAt = mountAt
                carried = true
            } else {
                if let old { record = old; throw Failure.refused("pending game writes for this folder no longer match it (\(old.reason ?? "kept")); apply or discard them first: seemlessctl game-disk pending") }
                let free = Self.quota(folderBytes: folderBytes)
                let serial = UInt32.random(in: 1...UInt32.max)
                volume = try ExFATVolume(root: self.folder, label: Self.volumeLabel, freeBytes: free, serial: serial)
                record = Record(folder: self.folder.path(percentEncoded: false), mountAt: mountAt, serial: serial, freeBytes: free, fingerprint: print, state: "running", started: Date(),
                                label: Self.volumeLabel)
                for f in ["overlay", "overlay.map"] { try? FileManager.default.removeItem(at: directory.appending(path: f)) }
            }
            record.state = "running"
            try save()
        } catch {
            close(lockFD); close(mountLockFD)
            throw error
        }
    }

    deinit { server?.stop(); releaseLocks() }

    /// The folder and guest-folder locks end with the session (`finish`),
    /// not whenever the object happens to be freed: the next play of the
    /// same folder must not depend on that timing.
    private func releaseLocks() {
        if lockFD >= 0 { close(lockFD); lockFD = -1 }
        if mountLockFD >= 0 { close(mountLockFD); mountLockFD = -1 }
    }

    static func lock(_ url: URL, what: String) throws -> Int32 {
        let fd = open(url.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw Failure.refused("can't create \(url.path(percentEncoded: false))") }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); throw Failure.inUse(what) }
        return fd
    }

    static func fingerprint(_ v: ExFATVolume) -> [Record.Entry] {
        v.nodes.filter { !$0.path.isEmpty }.map {
            Record.Entry(path: $0.path.joined(separator: "/") + ($0.isDirectory ? "/" : ""), size: $0.size,
                         mtime: Int64(($0.modified.timeIntervalSince1970 * 1e9).rounded()))
        }
    }

    func save() throws {
        let url = directory.appending(path: "session.json")
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]; enc.dateEncodingStrategy = .iso8601
        try enc.encode(record).write(to: url, options: .atomic)
    }

    /// Serves the disk on `socket` (under 104 bytes).
    public func serve(socket: String) throws {
        let overlay = try GameDiskOverlay(directory: directory, size: volume.byteSize, resume: carried)
        let s = GameDiskServer(volume: volume, overlay: overlay, socketPath: socket)
        try s.start()
        server = s
    }

    /// Plugs the disk into the VM as a fixed USB disk.
    public func plug(qmp: QMPClient) async throws {
        guard let server else { throw Failure.vm("game disk not served") }
        // Windows missed a USB disk plugged within about a second of the
        // previous one's unplug (wp42, 2026-12-15: 4 of 4 at 0 s, none at
        // 1-5 s): let the hub settle first.
        await UnplugClock.shared.settle(Self.replugSettle)
        try await qmp.execute("blockdev-add", arguments: [
            "driver": "raw",
            "node-name": .string(node),
            "file": ["driver": "nbd", "server": ["type": "unix", "path": .string(server.socketPath)], "export": ""],
        ])
        do {
            try await qmp.execute("device_add", arguments: [
                "driver": "usb-storage", "bus": "usb.0", "drive": .string(node), "id": .string(device), "removable": false,
                // Each disk its own USB serial: with QEMU's shared default,
                // Windows didn't bring up a disk plugged right after another.
                "serial": .string(String(format: "SLGD%08X", record.serial)),
            ])
        } catch {
            _ = try? await qmp.execute("blockdev-del", arguments: ["node-name": .string(node)])
            throw error
        }
    }

    /// Unplugs it (never waiting for the guest). Safe to call twice.
    /// `quick`: only if QEMU has it (before plugging).
    public func unplug(qmp: QMPClient?, quick: Bool = false) async {
        guard let qmp else { return }
        if quick {
            let nodes = try? await qmp.execute("query-named-block-nodes", arguments: ["flat": true])
            guard (nodes?.arrayValue ?? []).contains(where: { $0["node-name"]?.stringValue == node }) else { return }
        }
        _ = try? await qmp.execute("device_del", arguments: ["id": .string(device)])
        defer { Task { await UnplugClock.shared.unplugged() } }
        for _ in 0..<50 {
            if (try? await qmp.execute("blockdev-del", arguments: ["node-name": .string(node)])) != nil { return }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    /// Time between a game disk's unplug and the next plug.
    public static let replugSettle: Duration = .seconds(3)

    /// Asks the guest's service to mount the disk at `mountAt`.
    public func mountInGuest(_ client: AgentClient, timeout: Duration = .seconds(45)) async throws {
        guard let n = await client.negotiated, n.has(AgentHandshake.Capability.gameDisk) else {
            throw RunnerBrokerError(.vm, "the guest tools are too old for play (needs \(Self.minimumAgent) or later; Seemless updates them by itself, so the update failed: see `seemlessctl tools info`)")
        }
        var m = Seemless_V1_MountGameDisk(); m.serial = record.serial; m.mountAt = mountAt
        do { _ = try await client.request(.mountGameDisk(m), timeout: timeout) } catch {
            // A lost connection is retried on a fresh one (RunnerAgentLoss):
            // the guest's mount replaces a mount point it left (prepare_folder).
            throw RunnerBrokerError(.vm, "Windows did not mount the game disk at \(mountAt): \(error)",
                                    agentLost: RunnerAgentLoss.isLoss(error))
        }
    }

    /// Flush and dismount in the guest; false if the guest didn't confirm.
    public func unmountInGuest(_ client: AgentClient?, timeout: Duration = .seconds(30)) async -> Bool {
        guard let client, let n = await client.negotiated, n.has(AgentHandshake.Capability.gameDisk) else { return false }
        var m = Seemless_V1_UnmountGameDisk(); m.serial = record.serial; m.mountAt = mountAt
        return (try? await client.request(.unmountGameDisk(m), timeout: timeout)) != nil
    }

    public static let minimumAgent = "0.0.21"

    /// After unplugging: applies the guest's writes to the Mac folder, or
    /// keeps them pending. `dismounted`: the guest confirmed a dismount.
    public func finish(dismounted: Bool) -> Outcome {
        guard let server else { return Outcome(writes: .none) }
        server.stop()
        self.server = nil
        let overlay = server.overlay
        try? overlay.flush()
        defer { releaseLocks() }
        return commit(overlay, dismounted: dismounted)
    }

    /// Applies pending writes without a VM (`seemlessctl game-disk apply`),
    /// after the same checks. Throws when there are none.
    public static func applyPending(folder: URL, storage: URL) throws -> Outcome {
        guard pending(storage: storage).contains(where: { $0.folder == folder.standardizedFileURL.path(percentEncoded: false) }) else {
            throw Failure.refused("no pending game writes for \(folder.path(percentEncoded: false))")
        }
        let s = try GameDiskSession(folder: folder, mountAt: "-", storage: storage)
        let overlay = try GameDiskOverlay(directory: s.directory, size: s.volume.byteSize, resume: true)
        return s.commit(overlay, dismounted: true)
    }

    /// Drops pending writes (`seemlessctl game-disk discard`).
    public static func discardPending(folder: URL, storage: URL) throws {
        let dir = storage.appending(path: "game-disks/\(key(folder))", directoryHint: .isDirectory)
        let fd = try lock(dir.appending(path: "lock"), what: folder.path(percentEncoded: false))
        defer { close(fd) }
        for f in ["overlay", "overlay.map", "session.json", "commit.json"] { try? FileManager.default.removeItem(at: dir.appending(path: f)) }
    }

    /// Every folder whose writes wait (state "pending", or "running" left by
    /// a Seemless that stopped mid-play).
    public static func pending(storage: URL) -> [Record] {
        let base = storage.appending(path: "game-disks", directoryHint: .isDirectory)
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        return ((try? FileManager.default.contentsOfDirectory(atPath: base.path(percentEncoded: false))) ?? []).sorted().compactMap { k in
            guard k != "mounts", let d = try? Data(contentsOf: base.appending(path: "\(k)/session.json")),
                  var r = try? dec.decode(Record.self, from: d) else { return nil }
            let map = base.appending(path: "\(k)/overlay.map").path(percentEncoded: false)
            guard FileManager.default.fileExists(atPath: map) else { return nil }
            // "running" whose lock nobody holds: that Seemless stopped mid-play.
            if r.state == "running" {
                let fd = open(base.appending(path: "\(k)/lock").path(percentEncoded: false), O_RDWR | O_CLOEXEC)
                if fd >= 0 {
                    if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                        r.state = "interrupted"
                        r.reason = r.reason ?? "Seemless stopped before the game disk was unmounted; the next play of this folder or game-disk apply saves the writes"
                        flock(fd, LOCK_UN)
                    }
                    close(fd)
                }
            }
            return r
        }
    }

    func commit(_ overlay: GameDiskOverlay, dismounted: Bool) -> Outcome {
        let written = overlay.writtenBlocks
        if written.isEmpty {
            clear()
            return Outcome(writes: .none)
        }
        func keep(_ why: String) -> Outcome {
            record.state = "pending"; record.reason = why
            try? save()
            return Outcome(writes: .pending, reason: why)
        }
        do {
            let view = try GameDiskView(volume: volume, overlayData: overlay.data, written: written)
            let reader = try ExFATReader(read: view.read, expectedSize: volume.byteSize)
            if reader.dirty {
                return keep(dismounted ? "Windows left the game disk marked in use" : "the game disk wasn't unmounted cleanly (the VM or Windows stopped first)")
            }
            let now = Self.fingerprint(try ExFATVolume(root: folder, freeBytes: 0, serial: 1))
            guard now == record.fingerprint else { return keep("the Mac folder changed while the game ran") }
            let plan = GameDiskCommit.plan(original: volume, guest: try reader.entries(), written: written, reader: reader)
            try plan.apply(root: folder, reader: reader, journal: directory.appending(path: "commit.json"))
            clear()
            let s = plan.summary
            return Outcome(writes: s.created + s.changed + s.renamed + s.deleted == 0 ? .none : .saved,
                           summary: "\(s.created) created, \(s.changed) changed, \(s.renamed) renamed, \(s.deleted) deleted")
        } catch {
            return keep("\(error)")
        }
    }

    func clear() {
        for f in ["overlay", "overlay.map", "session.json", "commit.json"] { try? FileManager.default.removeItem(at: directory.appending(path: f)) }
    }
}

/// A `play` that failed after its game disk existed: the error, and what
/// became of writes an earlier session left (still pending, usually).
public struct GamePlayFailure: Error, CustomStringConvertible {
    public var error: Error
    public var outcome: GameDiskSession.Outcome
    public var description: String { "\(error)" }
}

/// The `play` sequence shared by the app's and the CLI's runner backends.
public enum GamePlay {
    /// Runs `body` with a QMP connection to the VM; nil with a mock agent
    /// (nothing is plugged then).
    public typealias QMP = @Sendable (@Sendable (QMPClient) async throws -> Void) async throws -> Void

    public static func socketPath(for session: GameDiskSession, uid: uid_t = getuid()) -> String {
        RunnerSocket.directory(uid: uid) + "/gd-\(GameDiskSession.key(session.folder)).sock"
    }

    /// `dependencies`: the VM's folder, to install the game's dependencies
    /// (`--deps auto`) and record them there; nil skips them.
    public static func plug(folder: URL, mountAt: String, storage: URL, agent: RunnerAgent, qmp: QMP?,
                            dependencies vmDirectory: URL? = nil,
                            progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession {
        guard let n = await agent.client.negotiated, n.has(AgentHandshake.Capability.gameDisk) else {
            throw RunnerBrokerError(.vm, "the guest tools are too old for play (needs \(GameDiskSession.minimumAgent) or later; Seemless updates them by itself, so the update failed: see `seemlessctl tools info`)")
        }
        progress("showing \(folder.lastPathComponent) to Windows at \(mountAt)")
        let s = try GameDiskSession(folder: folder, mountAt: mountAt, storage: storage)
        if !s.volume.skipped.isEmpty {
            let first = s.volume.skipped[0]
            progress("left out of the game disk: \(s.volume.skipped.count) item(s), e.g. \(first.path) (\(first.reason))")
        }
        if s.carried { progress("game writes from an earlier session are shown again and saved when this one ends") }
        try RunnerSocket.prepareDirectory()
        let path = socketPath(for: s)
        unlink(path)
        do { try s.serve(socket: path) } catch { throw RunnerBrokerError(.runner, "can't serve the game disk: \(error)") }
        do {
            if let qmp {
                try await qmp { q in
                    await s.unplug(qmp: q, quick: true)          // a plug a crashed Seemless left
                    try await s.plug(qmp: q)
                }
            }
        } catch {
            let o = s.finish(dismounted: false)
            throw GamePlayFailure(error: RunnerBrokerError(.vm, "couldn't plug the game disk in: \(error)"), outcome: o)
        }
        do {
            try await s.mountInGuest(agent.client)
            if let vmDirectory { try await installDependencies(of: s, agent: agent.client, vmDirectory: vmDirectory, progress: progress) }
        } catch {
            let o = await unplug(s, agent: agent.client, qmp: qmp)
            throw GamePlayFailure(error: error, outcome: o)
        }
        return s
    }

    /// `--deps auto` (§2A.11): every dependency the game declares that this
    /// VM has no record of is installed from the mounted game disk by the
    /// guest service, then recorded. Lines start `deps: ` (the runner adds
    /// `seemless: `). Throws `RunnerBrokerError(.refused, "dependency …")`.
    public static func installDependencies(of s: GameDiskSession, agent: AgentClient, vmDirectory: URL,
                                           progress: @escaping @Sendable (String) -> Void) async throws {
        let (deps, problems) = GameDependencies.find(in: s.folder)
        for p in problems.prefix(5) { progress("deps: skipped: \(p)") }
        if deps.isEmpty { progress("deps: none declared"); return }
        var record = GameDependencies.load(vmDirectory: vmDirectory)
        for d in deps {
            if record.installed[d.key] != nil { progress("deps: \(d.name): already installed"); continue }
            progress("deps: \(d.name): installing")
            var last: UInt32 = 0
            for step in d.steps {
                var m = Seemless_V1_InstallDependency()
                m.path = s.mountAt + "\\" + step.relative.joined(separator: "\\")
                m.commandLine = step.commandLine
                let reply: Seemless_V1_Envelope
                do { reply = try await agent.request(.installDependency(m), timeout: .seconds(21 * 60)) } catch {
                    throw RunnerBrokerError(.refused, "dependency \(d.name): \(error)")
                }
                guard case .dependencyResult(let r) = reply.body else { throw RunnerBrokerError(.refused, "dependency \(d.name): no result from Windows") }
                last = r.exitCode
                guard GameDependencies.success.contains(r.exitCode) else {
                    throw RunnerBrokerError(.refused, "dependency \(d.name): \(step.relative.last ?? "installer") exited \(r.exitCode) (\(RunnerContract.hex(r.exitCode)))")
                }
            }
            record.installed[d.key] = .init(name: d.name, date: Date(), exitCode: last)
            try? GameDependencies.save(record, vmDirectory: vmDirectory)
            progress("deps: \(d.name): installed")
        }
    }

    /// Every exit path: dismount (when the agent answers), unplug, apply or
    /// keep the writes.
    public static func unplug(_ s: GameDiskSession, agent: AgentClient?, qmp: QMP?) async -> GameDiskSession.Outcome {
        let dismounted = await s.unmountInGuest(agent)
        if let qmp { try? await qmp { q in await s.unplug(qmp: q) } }
        return s.finish(dismounted: dismounted)
    }
}

/// When this process last unplugged a game disk.
actor UnplugClock {
    static let shared = UnplugClock()
    private var last: ContinuousClock.Instant?
    func unplugged() { last = .now }
    func settle(_ d: Duration) async {
        guard let last else { return }
        let wait = last + d - .now
        if wait > .zero { try? await Task.sleep(for: wait) }
    }
}
