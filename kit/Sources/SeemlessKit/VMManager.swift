import Darwin
import Foundation

/// One place to list, configure and control every VM in a storage root,
/// whether this process started it (`VMProcess`) or another one did
/// (`VMRemote`, e.g. `seemlessctl vm run` or an image build).
///
/// This is what the app's VM manager drives; `seemlessctl` uses the same
/// operations. Settings changes are only allowed while a VM is stopped,
/// because QEMU reads them at launch.
public actor VMManager {
    public nonisolated let layout: StorageLayout
    public nonisolated let stack: HostStack
    public nonisolated var store: VMStore { VMStore(layout: layout, stack: stack) }

    private var owned: [String: VMProcess] = [:]
    /// Agent links of owned VMs (WP4.4; `AgentLink`), ended with the VM.
    var links: [String: (link: AgentLink, task: Task<Void, Never>)] = [:]
    /// Tools and drivers for the automatic tools install at VM start
    /// (`ToolsInstall.swift`); nil: no automatic install.
    public private(set) var toolsSource: ToolsSource?
    /// Automatic tools installs of owned VMs, one per VM.
    var autoInstalls: [String: Task<Void, Never>] = [:]

    public func setToolsSource(_ source: ToolsSource?) { toolsSource = source }

    public init(layout: StorageLayout, stack: HostStack) {
        self.layout = layout
        self.stack = stack
    }

    // MARK: Status

    public enum Owner: String, Sendable, Equatable {
        /// Started by this process; it ends when this process stops it.
        case here
        /// Started by another process (CLI, image build). Controlled over QMP.
        case elsewhere
    }

    public struct Status: Sendable, Equatable {
        public var state: VMProcess.State
        public var owner: Owner?
        public var qemuPID: Int32?
        public var startedAt: Date?

        public static let stopped = Status(state: .stopped)

        public init(state: VMProcess.State, owner: Owner? = nil, qemuPID: Int32? = nil, startedAt: Date? = nil) {
            self.state = state
            self.owner = owner
            self.qemuPID = qemuPID
            self.startedAt = startedAt
        }

        public var isActive: Bool {
            switch state {
            case .starting, .running, .paused, .stopping: return true
            case .stopped, .crashed: return false
            }
        }
    }

    /// Every VM with a readable config, sorted by name. Unreadable ones are
    /// returned in `broken` so a UI can offer to delete them.
    public func list() -> (configs: [VMConfig], broken: [String]) {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: layout.vms.path(percentEncoded: false))) ?? []
        var configs: [VMConfig] = []
        var broken: [String] = []
        for name in names.sorted() where !name.hasPrefix(".") {
            let s = store
            guard FileManager.default.fileExists(atPath: s.files(for: name).config.path(percentEncoded: false)) else { continue }
            if let config = try? s.load(name) { configs.append(config) } else { broken.append(name) }
        }
        return (configs.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }, broken)
    }

    public func status(of name: String) async -> Status {
        if let vm = owned[name] {
            let state = await vm.state
            if state != .stopped {
                let record = RunningVM.read(store.files(for: name))
                return Status(state: state, owner: .here, qemuPID: await vm.qemuPID, startedAt: record?.startedAt)
            }
            owned[name] = nil
        }
        guard let remote = VMRemote.attach(store.files(for: name)) else { return .stopped }
        var status = Status(state: .running, owner: .elsewhere, qemuPID: remote.record.qemuPID,
                            startedAt: remote.record.startedAt)
        // The control socket serves one client at a time; if another
        // controller holds it, report "running" rather than failing.
        if let qmp = try? await remote.connect() {
            if let s = try? await qmp.queryStatus() {
                switch s.state {
                case "running": status.state = .running
                case "paused", "prelaunch", "suspended": status.state = .paused
                case "shutdown": status.state = .stopping
                case "internal-error", "guest-panicked": status.state = .crashed(s.state)
                default: status.state = s.running ? .running : .paused
                }
            }
            await qmp.close()
        }
        return status
    }

    // MARK: Lifecycle

    public enum ManagerError: Error, Equatable, CustomStringConvertible {
        case running(String), notRunning(String), cannotShrinkDisk(Int, Int), cannotRename, mediaMissing([String])
        case invalidMedia(String), noNetwork(String), quarantined(String, VMConfig.Connection)
        case notOwned(String)

        public var description: String {
            switch self {
            case .running(let n): return "VM '\(n)' is running; stop it first"
            case .notRunning(let n): return "VM '\(n)' is not running"
            case .cannotShrinkDisk(let from, let to): return "disks can only grow (\(from) GiB → \(to) GiB requested)"
            case .cannotRename: return "a VM cannot be renamed"
            case .mediaMissing(let paths): return "attached media not found: " + paths.joined(separator: ", ")
            case .invalidMedia(let why): return why
            case .noNetwork(let n): return "VM '\(n)' has no network (network mode none, or off in quarantine)"
            case .quarantined(let n, let c): return "VM '\(n)' is quarantined and its \(c.rawValue) connection is off"
            case .notOwned(let n): return "VM '\(n)' was started by another Seemless process; keyboard and mouse go only to VMs this app started (restart the VM from Seemless)"
            }
        }
    }

    /// The virtual monitor's mode at start: the VM's resolution setting
    /// (`DisplayPreferences.resolution`, auto by default) resolved against
    /// the Mac's displays now. Nil (QEMU's default) with no display to follow.
    public nonisolated func initialDisplay(_ name: String, displays: [HostDisplay] = HostDisplay.current()) -> GuestDisplayTarget? {
        let prefs = DisplayPreferences.load(store.files(for: name))
        return GuestDisplayTarget.resolve(prefs.resolution, scaling: prefs.scaling, displays: displays)
    }

    /// Starts a VM owned by this process. Without `options.initialDisplay`,
    /// a VM with a display starts at its resolution setting (`initialDisplay`).
    public func start(_ name: String, options: LaunchOptions = LaunchOptions(), resume: Bool = true) async throws {
        guard !(await status(of: name)).isActive else { throw ManagerError.running(name) }
        var options = options
        if options.initialDisplay == nil, options.display != .headless { options.initialDisplay = initialDisplay(name) }
        let config = try store.load(name)
        let missing = config.media.filter { !$0.exists }.map(\.path)
        guard missing.isEmpty else { throw ManagerError.mediaMissing(missing) }
        // Launch drives belong to one run of the VM.
        try? FileManager.default.removeItem(at: launchDirectory(name))
        let runDir = layout.runDirectory(pid: getpid()).appending(path: shortID(), directoryHint: .isDirectory)
        let vm = VMProcess(config: config, stack: stack, files: store.files(for: name), options: options, runDirectory: runDir)
        // Kept even if start fails, so status reports the crash reason.
        owned[name] = vm
        try await vm.start(resume: resume)
        startAgentLink(name, config: config, run: RunPaths(directory: runDir), vm: vm)
        startToolsAutoInstall(name, config: config)
    }

    // MARK: Open in Seemless

    /// Where a VM's launch drives live (`vms/<name>/launch/`).
    public nonisolated func launchDirectory(_ name: String) -> URL {
        store.files(for: name).directory.appending(path: "launch", directoryHint: .isDirectory)
    }

    /// Sends a Windows installer to the running VM (`GuestLaunch`): builds a
    /// launch drive and hot-plugs it. Earlier launch drives older than
    /// `replaceAfter` are unplugged first.
    @discardableResult
    public func launch(_ name: String, installer: URL, assets: ImageAssets? = nil,
                       replaceAfter: Duration = .seconds(120), autoRun: Bool = true) async throws -> GuestLaunch.Request {
        let state = await status(of: name).state
        guard state == .running || state == .paused else { throw GuestLaunch.LaunchError.notRunning(name) }
        // Hot-plugs a USB drive with the Mac's file: a file transfer.
        guard try store.load(name).allows(.files) else { throw ManagerError.quarantined(name, .files) }
        let directory = launchDirectory(name)
        let request = try await GuestLaunch.makeDrive(for: installer, in: directory, assets: assets, autoRun: autoRun)
        do {
            try await withQMP(name) { qmp in
                await GuestLaunch.removeStale(qmp: qmp, directory: directory, olderThan: replaceAfter)
                try await GuestLaunch.attach(request, qmp: qmp)
            }
        } catch {
            try? FileManager.default.removeItem(at: request.image)
            throw error
        }
        return request
    }

    /// Adds byte channel `channel` to the running VM, or returns the one it
    /// has (runner contract §2A.9, `GuestChannels`). Uses the owner's QMP or
    /// the control monitor, never the input monitor.
    public func openChannel(_ name: String, channel: String) async throws -> GuestChannels.Channel {
        let state = await status(of: name).state
        guard state == .running || state == .paused else { throw GuestLaunch.LaunchError.notRunning(name) }
        let config = try store.load(name)
        let directory = store.files(for: name).directory
        return try await withQMP(name) { qmp in
            try await GuestChannels.open(name: channel, vmDirectory: directory, config: config, host: QMPChannelHost(qmp: qmp))
        }
    }

    /// QMP access for `play`'s game disk (`GamePlay.QMP`): the owner's
    /// connection or a fresh one.
    public nonisolated func qmpAccess(_ name: String) -> GamePlay.QMP {
        { body in try await self.withQMP(name) { q in try await body(q) } }
    }

    /// True when this process started `name` (it alone has its guest input).
    public func owns(_ name: String) -> Bool { owned[name] != nil }

    /// A guest input connection for a VM this process started
    /// (`VMProcess.openGuestInput`). Nobody else can send guest input
    /// (docs/spikes/real-input-only.md §4), so a VM started elsewhere has none.
    public func guestInput(_ name: String) async throws -> QMPClient {
        guard let vm = owned[name] else { throw ManagerError.notOwned(name) }
        return try await vm.openGuestInput()
    }

    /// Runs `body` with the owner's QMP connection if this process started
    /// the VM, else with a fresh connection to its control socket.
    func withQMP<T: Sendable>(_ name: String, _ body: (QMPClient) async throws -> T) async throws -> T {
        if let vm = owned[name], let qmp = await vm.qmp { return try await body(qmp) }
        let qmp = try await remote(name).connect()
        do {
            let result = try await body(qmp)
            await qmp.close()
            return result
        } catch {
            await qmp.close()
            throw error
        }
    }

    public func pause(_ name: String) async throws {
        if let vm = owned[name] { try await vm.pause(); return }
        let qmp = try await remote(name).connect()
        defer { Task { await qmp.close() } }
        try await qmp.stop()
    }

    public func resume(_ name: String) async throws {
        if let vm = owned[name] {
            try await vm.resume()
            await links[name]?.link.syncNow() // the guest clock stood still
            return
        }
        let qmp = try await remote(name).connect()
        defer { Task { await qmp.close() } }
        try await qmp.cont()
    }

    /// Hard reset (reset button). Windows is not asked first.
    public func reset(_ name: String) async throws {
        if let vm = owned[name] { try await vm.reset(); return }
        try await remote(name).reset()
    }

    /// Asks Windows to shut down (ACPI power button), then forces it off
    /// after `graceful`. `.zero` powers off immediately.
    @discardableResult
    public func stop(_ name: String, graceful: Duration = .seconds(60)) async throws -> VMProcess.StopMethod {
        // Ask Windows through the agent first (WP4.4); the ACPI power button
        // below is then a no-op, and still the fallback without an agent.
        if graceful > .zero { _ = await askAgentToShutDown(name) }
        if let vm = owned[name] { return await vm.stop(graceful: graceful) }
        return try await remote(name).stop(graceful: graceful)
    }

    /// Stops every VM this process started (app quit). VMs started
    /// elsewhere keep running. Windows is asked through the agent first,
    /// as for `stop`: the power button alone was cut short by the timeout
    /// on a busy session, leaving Windows to stop at its next boot.
    @discardableResult
    public func stopOwned(graceful: Duration = VMManager.quitGrace) async -> [String: String] {
        let names = Array(owned.keys)
        return await withTaskGroup(of: (String, String).self) { group in
            for name in names {
                guard let vm = owned[name] else { continue }
                group.addTask {
                    let asked = graceful > .zero ? await self.askAgentToShutDown(name) : false
                    let how = await vm.stop(graceful: graceful)
                    return (name, "\(how.rawValue)\(asked ? " (asked through the agent)" : "")")
                }
            }
            var out: [String: String] = [:]
            for await (n, h) in group { out[n] = h }
            return out
        }
    }

    /// How long quitting waits for Windows to shut down before forcing the
    /// VM off (Stop VM in the app waits as long).
    public static let quitGrace: Duration = .seconds(90)

    public var ownedActiveNames: [String] {
        get async {
            var names: [String] = []
            for (name, vm) in owned where await vm.state != .stopped {
                if case .crashed = await vm.state { continue }
                names.append(name)
            }
            return names.sorted()
        }
    }

    // MARK: Network link (docs/02 "Network link")

    /// Whether the running VM's virtual network cable is plugged in; nil
    /// when the VM is not running or has no network.
    public func isNetworkConnected(_ name: String) async -> Bool? {
        guard let config = try? store.load(name), config.effectiveNetwork != .none,
              let run = await runPaths(name) else { return nil }
        return NetworkLink.isConnected(run: run)
    }

    /// Plugs the running VM's network cable in or out. Windows sees the
    /// cable change; the network settings stay as they are.
    public func setNetworkConnected(_ name: String, _ connected: Bool) async throws {
        let config = try store.load(name)
        guard config.effectiveNetwork != .none else { throw ManagerError.noNetwork(name) }
        guard let run = await runPaths(name) else { throw ManagerError.notRunning(name) }
        try await withQMP(name) { try await NetworkLink.set(connected: connected, qmp: $0, run: run) }
    }

    /// Ends an offline first setup: Windows reached the desktop, so the
    /// cable is plugged in and later starts are online. Does nothing for a
    /// VM that was not set up offline. Called when the guest agent reports
    /// a signed-in desktop, or by hand.
    public func finishOfflineSetup(_ name: String) async throws {
        var config = try store.load(name)
        guard config.offlineUntilSetupDone else { return }
        if config.effectiveNetwork != .none, await runPaths(name) != nil {
            try await setNetworkConnected(name, true)
        }
        config.offlineUntilSetupDone = false
        try store.save(config)
    }

    private func runPaths(_ name: String) async -> RunPaths? {
        if let vm = owned[name] {
            switch await vm.state {
            case .running, .paused, .starting: return vm.run
            default: return nil
            }
        }
        return VMRemote.attach(store.files(for: name))?.record.run
    }

    private func remote(_ name: String) throws -> VMRemote {
        guard let remote = VMRemote.attach(store.files(for: name)) else { throw ManagerError.notRunning(name) }
        return remote
    }

    private func shortID() -> String { String(UUID().uuidString.prefix(4)).lowercased() }

    // MARK: Create, configure, delete

    @discardableResult
    public func create(_ config: VMConfig, baseImage: URL? = nil) async throws -> VMFiles {
        try await store.create(config, baseImage: baseImage)
    }

    /// Saves a changed config. The VM must be stopped. A bigger
    /// `diskSizeGiB` grows the disk (Windows still has to extend its
    /// partition); a smaller one is refused.
    /// Saves a stopped VM's settings and returns what was saved.
    @discardableResult
    public func update(_ config: VMConfig) async throws -> VMConfig {
        var config = config
        // "Present as a physical PC" gets its random serials the first time
        // it is switched on (HardwareIdentity.seed).
        if config.hardwareIdentity.enabled { config.hardwareIdentity = config.hardwareIdentity.withSeed() }
        let errors = config.validationErrors()
        guard errors.isEmpty else { throw VMStore.StoreError.invalidConfig(errors) }
        try await requireStopped(config.name)
        let current = try store.load(config.name)
        if config.diskSizeGiB < current.diskSizeGiB {
            throw ManagerError.cannotShrinkDisk(current.diskSizeGiB, config.diskSizeGiB)
        }
        if config.diskSizeGiB > current.diskSizeGiB {
            try await DiskTool(stack: stack).resize(store.files(for: config.name).systemDisk, toGiB: config.diskSizeGiB)
        }
        try store.save(config)
        return config
    }

    /// "Windows system sounds" on or off. Unlike `update`, allowed while the
    /// VM runs: the agent link sends it with its next sync (`AgentLink`).
    @discardableResult
    public func setSystemSounds(_ name: String, _ on: Bool) async throws -> VMConfig {
        var config = try store.load(name)
        config.systemSounds = on
        try store.save(config)
        await links[name]?.link.syncNow()
        return config
    }

    /// Attaches a file as a USB drive from the next start on.
    public func attachMedia(_ name: String, file: URL, kind: VMConfig.AttachedMedia.Kind? = nil) async throws -> VMConfig {
        try await requireStopped(name)
        var config = try store.load(name)
        guard config.allows(.files) else { throw ManagerError.quarantined(name, .files) }
        let path = file.standardizedFileURL.path(percentEncoded: false)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue else {
            throw ManagerError.invalidMedia("not a file: \(path)")
        }
        guard !config.media.contains(where: { $0.path == path }) else { return config }
        let kind = kind ?? (file.pathExtension.lowercased() == "iso" ? .cdrom : .disk)
        config.media.append(.init(path: path, kind: kind))
        try store.save(config)
        return config
    }

    public func detachMedia(_ name: String, path: String) async throws -> VMConfig {
        try await requireStopped(name)
        var config = try store.load(name)
        config.media.removeAll { $0.path == path }
        try store.save(config)
        return config
    }

    /// Replaces the UEFI variable store with a blank one: boot entries and
    /// firmware settings are lost, Windows itself is not touched (it
    /// recreates its boot entry from the disk's fallback loader).
    public func resetFirmwareVariables(_ name: String) async throws {
        try await requireStopped(name)
        let url = store.files(for: name).efiVars
        try? FileManager.default.removeItem(at: url)
        try DiskTool.createEFIVars(at: url)
    }

    /// Clears the TPM. Anything sealed to it (BitLocker keys, Windows Hello
    /// PINs) is lost.
    public func resetTPM(_ name: String) async throws {
        try await requireStopped(name)
        let dir = store.files(for: name).tpmState
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    public func delete(_ name: String) async throws {
        try await requireStopped(name)
        owned[name] = nil
        try store.delete(name)
        // Its Zen app host bundles (WP6.8) go with it.
        try? FileManager.default.removeItem(at: store.layout.appHosts(vm: name))
    }

    public func diskInfo(_ name: String) async throws -> DiskTool.ImageInfo {
        try await DiskTool(stack: stack).info(store.files(for: name).systemDisk)
    }

    // MARK: Snapshots (internal qcow2 snapshots; VM must be stopped)

    public func createSnapshot(_ name: String, label: String) async throws {
        try await requireStopped(name)
        try await DiskTool(stack: stack).createSnapshot(store.files(for: name).systemDisk, name: label)
    }

    public func revertSnapshot(_ name: String, label: String) async throws {
        try await requireStopped(name)
        try await DiskTool(stack: stack).applySnapshot(store.files(for: name).systemDisk, name: label)
    }

    public func deleteSnapshot(_ name: String, label: String) async throws {
        try await requireStopped(name)
        try await DiskTool(stack: stack).deleteSnapshot(store.files(for: name).systemDisk, name: label)
    }

    private func requireStopped(_ name: String) async throws {
        guard store.exists(name) else { throw VMStore.StoreError.notFound(name) }
        if await status(of: name).isActive { throw ManagerError.running(name) }
    }
}
