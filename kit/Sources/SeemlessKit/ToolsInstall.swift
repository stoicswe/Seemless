import CryptoKit
import Foundation

// Installing the Seemless tools into a VM that has no agent yet (docs/06
// "Installing tools without an agent"; owner, 2026-12-15: "This tools disc
// should be in the Seemless VM software and mounted at first start +
// triggered to be installed.").
//
// The Mac builds a tools CD from the bundled agent plus the downloaded
// drivers (`ToolsMedia`), hot-plugs it, and hot-plugs a launch drive
// (`GuestLaunch`) holding only `seemless-tools-setup.exe`. The guest's
// elevated logon task `\Seemless\Launcher` starts that exe, which runs the
// CD's install.cmd (drivers through pnputil, then the agent service). The
// Mac waits for the new agent's Hello, then unplugs both drives. Nothing
// the guest does comes back except that Hello, which AgentClient validates.

extension GuestTools {
    public static let setupName = "seemless-tools-setup.exe"

    /// `agent/seemless-tools-setup.exe`.
    public var setupExecutable: URL { agentDirectory.appending(path: Self.setupName) }
    /// The tools CD's top-level `install.cmd` (next to `agent/`).
    public var installScript: URL { root.appending(path: "install.cmd") }

    /// Everything needed to build a tools CD and start it without an agent.
    public var canInstallWithoutAgent: Bool {
        hasAgent && version != nil
            && [setupExecutable, installScript].allSatisfy { FileManager.default.isReadableFile(atPath: $0.path(percentEncoded: false)) }
    }
}

/// Builds the tools CD (volume `SEEMLESS_TOOLS`) on the Mac:
///
///     install.cmd  uninstall.cmd  version.txt  agent/  drivers/
///
/// the same layout as `guest/tools/build.sh --drivers`, so the guest's
/// install path is the one the ISO has always used. The CD is cached in
/// `<root>/cache/tools-media/<key>/` by tools version and driver files.
public enum ToolsMedia {
    public enum MediaError: Error, Equatable, CustomStringConvertible {
        case incompleteTools(String)

        public var description: String {
            switch self {
            case .incompleteTools(let p):
                return "the guest tools at \(p) are incomplete (agent, install.cmd, seemless-tools-setup.exe and version.txt are needed)"
            }
        }
    }

    /// Driver folders copied onto the CD: the top-level folders of the
    /// drivers root (viogpu3d, netkvm, vioserial, …), never loose files
    /// such as the download records.
    static func driverFolders(_ drivers: GuestDrivers) -> [URL] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: drivers.root, includingPropertiesForKeys: [.isDirectoryKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        return items.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The cache key: tools version, then every driver file's relative path
    /// and size. A new tools build or driver release gives a new CD.
    static func key(tools: GuestTools, drivers: GuestDrivers?) -> String {
        var text = "tools \(tools.version ?? "?")\n"
        for f in [tools.setupExecutable, tools.installScript,
                  tools.agentDirectory.appending(path: "seemless-agent-svc.exe"),
                  tools.agentDirectory.appending(path: "seemless-agent.exe")] {
            text += "\(f.lastPathComponent) \(size(f))\n"
        }
        if let drivers {
            for folder in driverFolders(drivers) {
                // Paths relative to the folder, both sides with symlinks
                // resolved (/var vs /private/var).
                let base = folder.resolvingSymlinksInPath().path(percentEncoded: false)
                let e = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: [.fileSizeKey])
                var lines: [String] = []
                while let url = e?.nextObject() as? URL {
                    let full = url.resolvingSymlinksInPath().path(percentEncoded: false)
                    let rel = full.hasPrefix(base) ? String(full.dropFirst(base.count)) : url.lastPathComponent
                    lines.append("\(folder.lastPathComponent)\(rel) \(size(url))")
                }
                text += lines.sorted().joined(separator: "\n") + "\n"
            }
        }
        return SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16).lowercased()
    }

    private static func size(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
    }

    /// Writes the CD's folder tree into `stage` (which must not exist).
    static func stage(tools: GuestTools, drivers: GuestDrivers?, into stage: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        try fm.copyItem(at: tools.agentDirectory, to: stage.appending(path: "agent"))
        try fm.copyItem(at: tools.agentDirectory.appending(path: "version.txt"), to: stage.appending(path: "version.txt"))
        try fm.copyItem(at: tools.installScript, to: stage.appending(path: "install.cmd"))
        let uninstall = tools.agentDirectory.appending(path: "uninstall.cmd")
        if fm.fileExists(atPath: uninstall.path(percentEncoded: false)) {
            try fm.copyItem(at: uninstall, to: stage.appending(path: "uninstall.cmd"))
        }
        if let drivers {
            let target = stage.appending(path: "drivers", directoryHint: .isDirectory)
            try fm.createDirectory(at: target, withIntermediateDirectories: true)
            for folder in driverFolders(drivers) {
                try fm.copyItem(at: folder, to: target.appending(path: folder.lastPathComponent))
            }
        }
    }

    /// The tools CD for `tools` and `drivers`, built on first use.
    public static func make(tools: GuestTools, drivers: GuestDrivers?, cache: URL,
                            log: @Sendable (String) -> Void = { _ in }) async throws -> URL {
        guard tools.canInstallWithoutAgent else { throw MediaError.incompleteTools(tools.root.path(percentEncoded: false)) }
        let fm = FileManager.default
        let dir = cache.appending(path: "tools-media/\(key(tools: tools, drivers: drivers))", directoryHint: .isDirectory)
        let iso = dir.appending(path: GuestTools.isoName)
        if fm.isReadableFile(atPath: iso.path(percentEncoded: false)) {
            log("tools CD: \(iso.path(percentEncoded: false)) (cached)")
            return iso
        }
        // Older CDs are of no further use.
        try? fm.removeItem(at: dir.deletingLastPathComponent())
        let work = dir.appending(path: "stage-\(UUID().uuidString)", directoryHint: .isDirectory)
        defer { try? fm.removeItem(at: work) }
        try stage(tools: tools, drivers: drivers, into: work)
        let partial = dir.appending(path: "\(GuestTools.isoName).part")
        try? fm.removeItem(at: partial)
        // ISO 9660 + Joliet, as guest/tools/build.sh: Windows reads both and
        // the volume name is the label the guest looks for.
        try await ProcessRunner.run(URL(filePath: "/usr/bin/hdiutil"), [
            "makehybrid", "-quiet", "-iso", "-joliet", "-default-volume-name", GuestTools.volumeLabel,
            "-o", partial.path(percentEncoded: false), work.path(percentEncoded: false),
        ])
        // hdiutil may append .iso to a name without it.
        let made = fm.fileExists(atPath: partial.path(percentEncoded: false)) ? partial
            : URL(filePath: partial.path(percentEncoded: false) + ".iso")
        try fm.moveItem(at: made, to: iso)
        let names = drivers.map { driverFolders($0).map(\.lastPathComponent).joined(separator: ", ") } ?? "none"
        log("tools CD: built \(iso.path(percentEncoded: false)) (tools \(tools.version ?? "?"), drivers: \(names.isEmpty ? "none" : names))")
        return iso
    }
}

/// What Seemless did about a VM's tools (`vms/<name>/tools-install.json`).
/// The automatic install runs at most once per tools version; "Install
/// Seemless Tools" (`seemlessctl tools install`) retries by hand.
public struct ToolsInstallRecord: Codable, Sendable, Equatable {
    /// The last version an agent in this VM reported (nil: none seen yet).
    public var agentVersion: String?
    /// The tools version last installed automatically at VM start.
    public var autoAttempt: String?
    /// The outcome of the last install, for display ("installed 0.0.18 (…)").
    public var lastResult: String?
    public var updated: Date

    public init(agentVersion: String? = nil, autoAttempt: String? = nil, lastResult: String? = nil, updated: Date = Date()) {
        self.agentVersion = agentVersion
        self.autoAttempt = autoAttempt
        self.lastResult = lastResult
        self.updated = updated
    }

    public static let fileName = "tools-install.json"

    public static func url(_ files: VMFiles) -> URL { files.directory.appending(path: fileName) }

    public static func load(_ files: VMFiles) -> ToolsInstallRecord? {
        guard let data = FileManager.default.contents(atPath: url(files).path(percentEncoded: false)), data.count < 64 * 1024 else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ToolsInstallRecord.self, from: data)
    }

    public func save(_ files: VMFiles) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        try enc.encode(self).write(to: Self.url(files), options: .atomic)
    }

    /// Whether VM start should install `tools` by itself, once the agent has
    /// not answered in the grace period: only if this tools version was
    /// never tried automatically in this VM.
    public static func shouldAutoInstall(_ record: ToolsInstallRecord?, tools version: String) -> Bool {
        record?.autoAttempt != version
    }
}

extension VMManager {
    /// Where the automatic install takes its tools and drivers from. The
    /// app and `seemlessctl vm run` set it; `drivers` may wait for a
    /// download (the app's) and returns nil if there are none.
    public struct ToolsSource: Sendable {
        public var tools: GuestTools
        public var drivers: @Sendable () async -> GuestDrivers?
        /// Progress lines, per VM ("tools CD attached", …).
        public var log: @Sendable (_ vm: String, _ line: String) -> Void
        /// How long after VM start an agent may take to answer before the
        /// automatic install starts.
        public var agentGrace: Duration = .seconds(120)

        public init(tools: GuestTools, drivers: @escaping @Sendable () async -> GuestDrivers?,
                    log: @escaping @Sendable (_ vm: String, _ line: String) -> Void = { _, _ in }) {
            self.tools = tools
            self.drivers = drivers
            self.log = log
        }
    }

    public struct ToolsInstall: Sendable, Equatable {
        public enum Outcome: Sendable, Equatable { case alreadyInstalled, installed, updated }
        public var outcome: Outcome
        public var version: String
    }

    public enum ToolsInstallError: Error, Equatable, CustomStringConvertible {
        case incomplete(String), noAnswer(String, Int, String)

        public var description: String {
            switch self {
            case .incomplete(let p):
                return "the guest tools at \(p) cannot be installed without an agent (seemless-tools-setup.exe or install.cmd missing; rebuild with guest/tools/build.sh)"
            case .noAnswer(let want, let minutes, let last):
                return "the agent did not answer as \(want) within \(minutes) min (last seen: \(last.isEmpty ? "none" : last)). Windows must be signed in for the install to start; see %ProgramData%\\Seemless\\logs\\tools-setup.log in the guest"
            }
        }
    }

    /// Installs the tools in running VM `name` whether or not it has an
    /// agent. With an agent answering this is `updateTools` (nothing to do
    /// when the versions match, unless `force`). Without one it hot-plugs a
    /// tools CD built with `drivers` and a launch drive with
    /// seemless-tools-setup.exe, then waits up to `wait` for the agent's
    /// Hello with the tools version (Windows must be signed in for the
    /// guest's launcher task to run). Both drives are unplugged afterwards.
    @discardableResult
    public func installTools(_ name: String, tools: GuestTools, drivers: GuestDrivers?, force: Bool = false,
                             automatic: Bool = false, wait: Duration = .seconds(15 * 60),
                             log: @escaping @Sendable (String) -> Void = { _ in }) async throws -> ToolsInstall {
        let config = try store.load(name)
        guard config.allows(.agent) else { throw ManagerError.quarantined(name, .agent) }
        guard config.allows(.files) else { throw ManagerError.quarantined(name, .files) }
        guard tools.canInstallWithoutAgent, let target = tools.version else {
            throw ToolsInstallError.incomplete(tools.root.path(percentEncoded: false))
        }
        let files = store.files(for: name)
        if let seen = try? await installedToolsVersion(name, timeout: .seconds(5)) {
            noteAgent(name, version: seen)
            log("an agent answers (\(seen)): updating through it")
            let u = try await updateTools(name, tools: tools, force: force, log: log)
            noteAgent(name, version: u.after)
            return ToolsInstall(outcome: u.outcome == .upToDate ? .alreadyInstalled : .updated, version: u.after)
        }

        let iso = try await ToolsMedia.make(tools: tools, drivers: drivers, cache: layout.cache, log: log)
        var record = ToolsInstallRecord.load(files) ?? ToolsInstallRecord()
        if automatic { record.autoAttempt = target }
        record.lastResult = "sent tools \(target)"
        record.updated = Date()
        try? record.save(files)

        try await withQMP(name) { qmp in try await GuestTools.attach(iso: iso, qmp: qmp) }
        log("tools CD attached (volume \(GuestTools.volumeLabel), \(drivers == nil ? "no drivers" : "with drivers"))")
        do {
            try await launch(name, installer: tools.setupExecutable, replaceAfter: .zero)
            log("launch drive attached: Windows' Seemless launcher starts \(GuestTools.setupName) once someone is signed in")
            let version = try await waitForAgent(name, target: target, wait: wait, log: log)
            await removeToolsDrives(name)
            log("tools CD and launch drive removed")
            record = ToolsInstallRecord.load(files) ?? record
            record.agentVersion = version
            record.lastResult = "installed \(version)"
            record.updated = Date()
            try? record.save(files)
            return ToolsInstall(outcome: .installed, version: version)
        } catch {
            await removeToolsDrives(name)
            record = ToolsInstallRecord.load(files) ?? record
            record.lastResult = "failed: \(error)"
            record.updated = Date()
            try? record.save(files)
            throw error
        }
    }

    private func removeToolsDrives(_ name: String) async {
        let directory = launchDirectory(name)
        try? await withQMP(name) { qmp in
            await GuestTools.detach(qmp: qmp)
            await GuestLaunch.removeStale(qmp: qmp, directory: directory, olderThan: .zero)
        }
    }

    /// Polls for an agent Hello reporting `target`.
    private func waitForAgent(_ name: String, target: String, wait: Duration,
                              log: @Sendable (String) -> Void) async throws -> String {
        let start = ContinuousClock.now
        var lastSeen = ""
        var nextNote = start + .seconds(60)
        while ContinuousClock.now - start < wait {
            try Task.checkCancellation()
            let state = await status(of: name).state
            guard state == .running || state == .paused else { throw ManagerError.notRunning(name) }
            if let v = try? await installedToolsVersion(name, timeout: .seconds(3)) {
                lastSeen = v
                if v == target { return v }
            }
            if ContinuousClock.now >= nextNote {
                let m = Int((ContinuousClock.now - start).components.seconds / 60)
                log("waiting for the agent (\(m) min; Windows must be signed in)\(lastSeen.isEmpty ? "" : ", last seen \(lastSeen)")")
                nextNote += .seconds(60)
            }
            try await Task.sleep(for: .seconds(3))
        }
        throw ToolsInstallError.noAnswer(target, Int(wait.components.seconds / 60), lastSeen)
    }

    /// Remembers the agent version a VM reported.
    func noteAgent(_ name: String, version: String) {
        let files = store.files(for: name)
        var record = ToolsInstallRecord.load(files) ?? ToolsInstallRecord()
        guard record.agentVersion != version else { return }
        record.agentVersion = version
        record.updated = Date()
        try? record.save(files)
    }

    /// At VM start (`start`): if no agent answers within the grace period
    /// and this tools version was never installed automatically in this
    /// VM, installs the tools (`installTools`, automatic).
    func startToolsAutoInstall(_ name: String, config: VMConfig) {
        autoInstalls[name]?.cancel()
        autoInstalls[name] = nil
        guard config.allows(.agent), config.allows(.files), let source = toolsSource,
              source.tools.canInstallWithoutAgent, let target = source.tools.version else { return }
        autoInstalls[name] = Task { [weak self] in
            await self?.autoInstallTools(name, source: source, target: target)
        }
    }

    private func autoInstallTools(_ name: String, source: ToolsSource, target: String) async {
        let log: @Sendable (String) -> Void = { source.log(name, $0) }
        let deadline = ContinuousClock.now + source.agentGrace
        while ContinuousClock.now < deadline {
            if Task.isCancelled { return }
            let state = await status(of: name).state
            guard state == .running || state == .paused else { return }
            if let v = try? await installedToolsVersion(name, timeout: .seconds(3)) {
                noteAgent(name, version: v)
                return
            }
            try? await Task.sleep(for: .seconds(5))
        }
        let files = store.files(for: name)
        guard ToolsInstallRecord.shouldAutoInstall(ToolsInstallRecord.load(files), tools: target) else {
            log("no agent answered; tools \(target) were already installed automatically once (use Install Seemless Tools to retry)")
            return
        }
        log("no agent answered within \(source.agentGrace.components.seconds) s: installing Seemless tools \(target)")
        let drivers = await source.drivers()
        if drivers == nil { log("no guest drivers found: the tools CD carries the agent only") }
        do {
            let r = try await installTools(name, tools: source.tools, drivers: drivers, automatic: true, log: log)
            log("Seemless tools installed: \(r.version)")
        } catch is CancellationError {
        } catch {
            log("installing the tools failed: \(error)")
        }
    }
}
