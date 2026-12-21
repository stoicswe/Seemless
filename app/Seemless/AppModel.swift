import AppKit
import Foundation
import Observation
import SeemlessKit

/// UI state over `VMManager`. Views read from here and call its actions;
/// every decision about VMs is made in SeemlessKit.
@Observable @MainActor
final class AppModel {
    struct Item: Identifiable, Equatable {
        var config: VMConfig
        var status: VMManager.Status
        /// The running VM's virtual network cable: nil when stopped or
        /// without a network (docs/02 "Network link").
        var networkConnected: Bool? = nil
        var id: String { config.name }
    }

    enum Environment {
        case ready(VMManager)
        case stackMissing([String])
    }

    let layout: StorageLayout
    let environment: Environment
    let assets: ImageAssets?
    /// Guest drivers injected by automatic installs (3D display, network,
    /// agent channel). Nil: Windows installs with basic graphics only.
    /// Releases download them on first run: UTM's 3D driver (owner Q13) and
    /// virtio-win's NetKVM + vioserial (owner, 2026-12-14).
    private(set) var drivers: GuestDrivers?
    /// One first-run download (`GuestDriverRelease.all`).
    enum DriverDownload: Equatable {
        case idle
        case running(GuestDriverProgress?)
        case failed(String)
        case done
    }
    /// By `GuestDriverRelease.name`; missing means idle.
    private(set) var driverDownloads: [String: DriverDownload] = [:]
    /// The guest tools in this app (`Contents/Resources/guest-tools`, or a
    /// developer's build/guest-tools): installed into VMs without an agent.
    let guestTools: GuestTools?
    /// The latest tools-install line per VM ("tools CD attached", …), shown
    /// on the VM's page while an install runs or after it failed.
    private(set) var toolsStatus: [String: ToolsStatus] = [:]
    struct ToolsStatus: Equatable {
        var line: String
        var running: Bool
        var failed = false
        /// Shown by the automatic install or update (not "Install Seemless Tools").
        var automatic = false
    }
    let host = HostInfo.current
    /// First run (WP3.4): the welcome flow fills the window while it is set.
    /// Set when the library is empty at launch (or `--open welcome`);
    /// cleared when the person goes to the library.
    var showingWelcome = false
    private var welcomeDecided = false

    private(set) var items: [Item] = []
    private(set) var broken: [String] = []
    private(set) var diskInfo: [String: DiskTool.ImageInfo] = [:]
    /// VM names with an action in flight (buttons show progress, disable).
    private(set) var busy: Set<String> = []
    var selection: String?
    var error: AppError?
    var showingNewVM = false
    /// Unattended builds started from this app, by VM name.
    private(set) var builds: [String: BuildProgress] = [:]
    /// Last screenshot taken here, shown in a preview sheet.
    var screenshot: ScreenshotResult?
    /// VMs currently in Zen mode (docs/05; Z1 preview).
    private(set) var zenSessions: [String: ZenSession] = [:]
    /// VMs in Zen with one Mac process per Windows program (WP6.8, opt-in per
    /// VM: VM ▸ Show Programs as Separate Mac Apps, `DisplayPreferences.zenAppHosts`;
    /// off: single-process `zenSessions`).
    private(set) var zenBrokers: [String: ZenBroker] = [:]
    func isInZen(_ name: String) -> Bool { zenSessions[name] != nil || zenBrokers[name] != nil }
    /// VMs whose Zen session is connecting (so a second Enter does not start another).
    private var zenStarting: Set<String> = []
    /// VMs the user put in Zen and hasn't taken out (Exit Zen, Show Display):
    /// a handover to the desktop window keeps it, and a program opening
    /// there brings Zen back (owner, 2026-12-13).
    private var zenWanted: Set<String> = []
    private(set) var returnWatchers: [String: ZenReturnWatcher] = [:]
    /// Log/Terminal pages by VM (`AppModel+Console`; docs/05 "Log/Terminal page").
    @ObservationIgnored var consoles: [String: VMConsole] = [:]
    /// No Zen starting or wanted: the Log/Terminal page may hold the channel.
    func consoleMayConnect(_ name: String) -> Bool { !zenStarting.contains(name) && !zenWanted.contains(name) }
    /// Windows toasts as Mac notifications (notifications.v1, docs/05 "Notifications").
    @ObservationIgnored let notifications = NotificationBridge()
    /// The Mac clipboard → Windows (WP4.5a).
    @ObservationIgnored let clipboard = ClipboardBridge()
    /// The Programs grid per VM (ProgramsModel.swift).
    var programs: [String: ProgramsState] = [:]
    /// VM page tabs (`vms/<name>/page.json`), once read or changed.
    var pageTabs: [String: VMPageTab] = [:]
    @ObservationIgnored var imageSummaries: [String: ImageBuildSummary?] = [:]
    /// One agent conversation per VM at a time for the grid (the channel
    /// serves one client): loads and launches queue behind each other.
    @ObservationIgnored var programWork: [String: Task<Void, Never>] = [:]
    /// `--open-program` ran (one-shot).
    @ObservationIgnored var openProgramDone = false
    /// Desktop windows (whole guest screen) for VMs with an exported display (WP3.2).
    private var desktopSessions: [String: DesktopSession] = [:]
    private var desktopStarting: Set<String> = []
    /// FineWine's runner (WP6.9, RunnerHost.swift): the broker the
    /// `seemless-finewine-runner` helper talks to, its launches, and the VMs
    /// it started or entered Zen for (Zen stays open for them with no
    /// window instead of showing the desktop: `RunnerZenHold`).
    @ObservationIgnored var runnerBroker: RunnerBroker?
    private(set) var runnerLaunches: [RunnerBroker.LaunchInfo] = []
    @ObservationIgnored var runnerZenHold = RunnerZenHold()
    /// Why the last quiet Zen entry (`enterZen(_:quiet:)`) failed, per VM.
    @ObservationIgnored var zenFailures: [String: String] = [:]
    /// Set to a VM's name to open its Settings sheet (the runner's
    /// `tool settings`); the detail view clears it.
    var settingsRequest: String?
    func setRunnerLaunches(_ l: [RunnerBroker.LaunchInfo]) { runnerLaunches = l }
    func isZenStarting(_ name: String) -> Bool { zenStarting.contains(name) }

    struct ScreenshotResult: Identifiable {
        let id = UUID()
        var vm: String
        var file: URL
        var image: NSImage
        var shot: VMScreenshot
    }

    private var pollTask: Task<Void, Never>?
    private var launchSwitchesDone = false
    /// Set by `--open select:<vm>`; applied by a later refresh, after
    /// the sidebar list has settled its initial selection.
    private var pendingSelection: String?
    private var lastDiskRefresh: [String: Date] = [:]

    struct AppError: Identifiable {
        let id = UUID()
        var title: String
        var message: String
    }

    /// This launch's typed arguments (`AppLaunchArguments`: `--open`,
    /// `--root`, `--firstrun-*`, `--display-*`, …). Never the environment (D17).
    let launch: AppLaunchArguments
    /// Paths this launch uses: launch argument, else Settings, else default.
    let locations: AppLocations

    init(launch: AppLaunchArguments = .current, preferences: AppPreferences = .load()) {
        self.launch = launch
        for problem in launch.problems { NSLog("Seemless: ignored launch argument: %@", problem) }
        let locations = AppLocations.resolve(preferences: preferences, launch: launch)
        self.locations = locations
        let layout = locations.layout
        self.layout = layout
        self.assets = ImageAssets.locate(explicit: locations.imageAssets)
        self.drivers = GuestDrivers.locate(explicit: locations.guestDrivers,
                                           supportDirectory: GuestDriverStore(layout: layout).directory)
        self.guestTools = GuestTools.locate()
        // Checks without UI automation: --open welcome / new-vm / select:<vm>.
        if launch.open?.isWelcome == true {
            showingWelcome = true
            welcomeDecided = true
        }
        showingNewVM = launch.open?.isNewVM == true
        if case .select(let vm) = launch.open {
            pendingSelection = vm
            selection = vm
        }
        if case .log(let vm) = launch.open {
            pendingSelection = vm
            selection = vm
        }
        let stack = HostStack.locate(explicit: locations.hostStackPrefix)
        if let stack, stack.missingFiles().isEmpty {
            environment = .ready(VMManager(layout: layout, stack: stack))
        } else {
            environment = .stackMissing(stack?.missingFiles() ?? ["build/prefix (run scripts/build-deps.sh all)"])
        }
        // A VM whose agent does not answer after start gets the tools CD
        // once per tools version (docs/06 "Installing tools without an
        // agent"); an agent older than these tools is updated in place at
        // once (docs/06 "Automatic tools updates").
        if case .ready(let manager) = environment, let tools = guestTools, tools.canInstallWithoutAgent {
            var source = VMManager.ToolsSource(tools: tools, drivers: { [weak self] in
                await self?.driversForTools()
            }, log: { [weak self] vm, line in
                NSLog("Seemless tools [%@]: %@", vm, line)
                Task { @MainActor in self?.noteToolsDetail(vm, line) }
            })
            source.event = { [weak self] vm, event in
                Task { @MainActor in self?.noteToolsEvent(vm, event) }
            }
            // A restart of the agent would end the tracking of programs
            // FineWine started (their exit codes): wait for them.
            source.isBusy = { [weak self] vm in
                await MainActor.run { self?.runnerLaunches.contains { $0.vm == vm } ?? false }
            }
            Task { await manager.setToolsSource(source) }
        } else {
            NSLog("Seemless tools: no guest tools that can install without an agent (Contents/Resources/guest-tools or build/guest-tools)")
        }
    }

    /// `--open` actions that need the VM list, run once from ContentView:
    /// `screenshot:<vm>`, `display:<vm>`, `zen:<vm>` (`select:` is handled
    /// in init and refresh).
    func runLaunchSwitches() async {
        guard !launchSwitchesDone else { return }
        launchSwitchesDone = true
        WindowCapture.run(launch)
        switch launch.open {
        case .display(let vm):
            await refresh()
            selection = vm
            showDisplay(vm)
        case .zen(let vm):
            await refresh()
            selection = vm
            enterZen(vm)
        case .screenshot(let vm):
            await refresh()
            selection = vm
            takeScreenshot(vm)
        case .start(let vm):
            await refresh()
            selection = vm
            if item(vm)?.status.isActive == false { start(vm) }
        case .log(let vm):
            pageTabs[vm] = .log    // shown, not saved
        default:
            break
        }
    }

    var manager: VMManager? {
        if case .ready(let m) = environment { return m }
        return nil
    }

    var selectedItem: Item? { items.first { $0.id == selection } }

    func item(_ name: String) -> Item? { items.first { $0.id == name } }

    // MARK: Polling

    func startPolling() {
        guard pollTask == nil, manager != nil else { return }
        startNotifications()
        startClipboard()
        startRunnerBroker()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    func refresh() async {
        guard let manager else { return }
        let listed = await manager.list()
        var next: [Item] = []
        for config in listed.configs {
            let status = await manager.status(of: config.name)
            let link = status.isActive ? await manager.isNetworkConnected(config.name) : nil
            next.append(Item(config: config, status: status, networkConnected: link))
        }
        if next != items { items = next }
        for item in next where !item.status.isActive { runnerZenHold.vmStopped(item.id) }
        if !welcomeDecided {
            welcomeDecided = true
            showingWelcome = next.isEmpty && listed.broken.isEmpty
        }
        if listed.broken != broken { broken = listed.broken }
        if let pending = pendingSelection, items.contains(where: { $0.id == pending }) {
            pendingSelection = nil
            selection = pending
        }
        if pendingSelection == nil {
            if let selection, !items.contains(where: { $0.id == selection }) { self.selection = nil }
            if selection == nil { selection = items.first?.id }
        }
        for item in items where shouldRefreshDisk(item.id) {
            lastDiskRefresh[item.id] = Date()
            if let info = try? await manager.diskInfo(item.id) { diskInfo[item.id] = info }
        }
        await tickConsoles()
    }

    private func shouldRefreshDisk(_ name: String) -> Bool {
        guard let last = lastDiskRefresh[name] else { return true }
        let running = item(name)?.status.isActive == true
        return Date().timeIntervalSince(last) > (running ? 10 : 60)
    }

    func refreshDiskSoon(_ name: String) { lastDiskRefresh[name] = nil }

    // MARK: Actions

    /// Runs a VM action, marking the VM busy and turning errors into an alert.
    func perform(_ name: String, _ title: String, _ action: @escaping @Sendable (VMManager) async throws -> Void) {
        guard let manager, !busy.contains(name) else { return }
        busy.insert(name)
        Task {
            defer { busy.remove(name) }
            do {
                try await action(manager)
            } catch {
                self.error = AppError(title: title, message: String(describing: error))
            }
            await refresh()
        }
    }

    /// Starts the VM with its screen exported (`-display seemless`). The
    /// desktop window does not open by itself (owner, 2026-12-20): Show
    /// Display opens it. It opens here only when the start needs the user
    /// at the screen: boot keys (firmware setup, installer media) or
    /// `showWindow` (the first run's licence page). `qemuWindow` uses QEMU's
    /// own Cocoa window instead (troubleshooting).
    func start(_ name: String, keys: BootKeys? = nil, paused: Bool = false, qemuWindow: Bool = false,
               showWindow: Bool = false) {
        guard let manager, !busy.contains(name) else { return }
        busy.insert(name)
        Task {
            defer { busy.remove(name) }
            do {
                let display: LaunchOptions.Display = qemuWindow ? .cocoaWindow : .exported
                try await manager.start(name, options: LaunchOptions(display: display, bootKeys: keys), resume: !paused)
            } catch {
                self.error = AppError(title: "Couldn’t start “\(name)”", message: String(describing: error))
                await refresh()
                return
            }
            await refresh()
            if !qemuWindow, showWindow || keys != nil { showDisplay(name) }
        }
    }

    /// Saves the VM's screen where macOS saves screenshots and shows it.
    /// Not marked busy: it does not change the VM.
    func takeScreenshot(_ name: String) {
        guard let manager else { return }
        Task {
            do {
                let shot = try await manager.screenshot(name)
                // Settings ▸ General ▸ Screenshots, or --screenshot-dir (checks without touching the Desktop).
                let dir = locations.screenshotDirectory ?? VMScreenshot.defaultDirectory()
                let file = dir.appending(path: VMScreenshot.fileName(vm: name))
                try shot.png.write(to: file)
                guard let image = NSImage(data: shot.png) else { return }
                screenshot = ScreenshotResult(vm: name, file: file, image: image, shot: shot)
            } catch {
                self.error = AppError(title: "Couldn’t take a screenshot of “\(name)”", message: String(describing: error))
            }
        }
    }

    /// Plugs the VM's network cable in or out (Machine menu). Connecting a
    /// VM that is still in its offline first setup also ends that setup, so
    /// it starts online from then on.
    func setNetwork(_ name: String, connected: Bool) {
        let offlineSetup = item(name)?.config.offlineUntilSetupDone == true
        let verb = connected ? "connect" : "disconnect"
        perform(name, "Couldn’t \(verb) “\(name)” \(connected ? "to" : "from") the network") { m in
            if connected, offlineSetup { try await m.finishOfflineSetup(name) }
            else { try await m.setNetworkConnected(name, connected) }
        }
    }

    func pause(_ name: String) { perform(name, "Couldn’t pause “\(name)”") { try await $0.pause(name) } }
    func resume(_ name: String) { perform(name, "Couldn’t resume “\(name)”") { try await $0.resume(name) } }
    func restart(_ name: String) {
        guestStopping(name)
        perform(name, "Couldn’t restart “\(name)”") { try await $0.reset(name) }
    }

    /// Windows' shutdown screen is on the secure desktop: Zen shows no
    /// "User Account Control" window for it (docs/05 "Elevated windows").
    private func guestStopping(_ name: String) {
        zenSessions[name]?.guestStopping()
        zenBrokers[name]?.guestStopping()
    }

    func shutDown(_ name: String, force: Bool = false) {
        guestStopping(name)
        perform(name, "Couldn’t shut down “\(name)”") { m in
            _ = try await m.stop(name, graceful: force ? .zero : .seconds(90))
        }
    }

    func save(_ config: VMConfig) async -> Bool {
        guard let manager else { return false }
        do {
            try await manager.update(config)
            refreshDiskSoon(config.name)
            await refresh()
            return true
        } catch {
            self.error = AppError(title: "Couldn’t save settings", message: String(describing: error))
            return false
        }
    }

    /// "Windows system sounds": saved at once and sent to a running VM's
    /// agent (no restart needed, unlike the other settings).
    func setSystemSounds(_ name: String, _ on: Bool) async {
        guard let manager else { return }
        do {
            try await manager.setSystemSounds(name, on)
            await refresh()
        } catch {
            self.error = AppError(title: "Couldn’t change Windows system sounds", message: String(describing: error))
        }
    }

    func attach(_ name: String, files: [URL]) {
        perform(name, "Couldn’t attach media") { m in
            for file in files { _ = try await m.attachMedia(name, file: file) }
        }
    }

    func detach(_ name: String, path: String) {
        perform(name, "Couldn’t eject media") { m in _ = try await m.detachMedia(name, path: path) }
    }

    func resetFirmware(_ name: String) {
        perform(name, "Couldn’t reset UEFI variables") { try await $0.resetFirmwareVariables(name) }
    }

    func resetTPM(_ name: String) { perform(name, "Couldn’t clear the TPM") { try await $0.resetTPM(name) } }

    func delete(_ name: String) {
        UserDefaults.standard.removeObject(forKey: Self.licenceNoticeKey(name))
        perform(name, "Couldn’t delete “\(name)”") { try await $0.delete(name) }
    }

    func snapshot(_ name: String, _ op: SnapshotOp, label: String) {
        refreshDiskSoon(name)
        perform(name, "Snapshot failed") { m in
            switch op {
            case .create: try await m.createSnapshot(name, label: label)
            case .revert: try await m.revertSnapshot(name, label: label)
            case .delete: try await m.deleteSnapshot(name, label: label)
            }
        }
    }

    enum SnapshotOp { case create, revert, delete }

    // MARK: Zen mode

    /// Shows the VM's Windows windows as chrome-less Mac windows (Z1 preview).
    /// Needs a VM started with an exported display ("Start without Window").
    /// The window list comes from the VM's agent channel, or from the socket
    /// in Settings ▸ Developer ▸ Agent socket (a `seemlessctl mock-agent`).
    /// Zen draws guest pixels at the VM's display scaling (VM ▸ Display
    /// Scaling: standard 1 point, Retina 1 screen pixel), and per-window
    /// capture follows the VM's `DisplayPreferences.zenAtlas`.
    /// `quiet` (FineWine's runner): failures go to `zenFailures` instead of
    /// an alert.
    func enterZen(_ name: String, quiet: Bool = false) {
        guard !isInZen(name), !zenStarting.contains(name), let manager else { return }
        zenFailures[name] = nil
        let alert: (String, String) -> Void = { [weak self] title, message in
            if quiet { self?.zenFailures[name] = message } else { self?.error = AppError(title: title, message: message) }
        }
        guard let remote = VMRemote.attach(manager.store.files(for: name)) else {
            alert("Zen mode needs a running VM", "Start “\(name)” first.")
            return
        }
        let developer = developerSettings()
        ZenDiagnostics.stats = developer.zenStats
        ZenDiagnostics.benchOut = launch.zenBenchOut
        if item(name)?.config.allows(.agent) == false, developer.agentSocketOverride == nil {
            alert("Zen mode needs the guest agent",
                  "“\(name)” is quarantined with its guest agent off. Turn it on in Settings ▸ Quarantine, then restart the VM.")
            return
        }
        // WacOS VMs (experimental): its own menu bar, Dock and Mac title bars
        // would double up with the real Mac ones. Zen with WacOS comes after
        // testing it in desktop mode (owner, 2026-11-24; docs/05).
        if item(name)?.config.hasWacOS == true {
            alert("Zen mode is off for WacOS VMs",
                  "“\(name)” runs the experimental WacOS shell. Use the desktop window for now; Zen mode with WacOS comes later.")
            return
        }
        let agentSocket = developer.agentSocketOverride ?? remote.record.run.agentSocket
        let prefs = displayPreferences(name)
        let scale = prefs.scaling.zenPointsPerPixel(backingScale: NSScreen.main?.backingScaleFactor ?? 2)
        // Zen and the desktop window are two views of one screen and share
        // the input monitor: entering Zen closes the desktop window first.
        let desktop = desktopSessions.removeValue(forKey: name)
        desktop?.stop()
        // The return watcher holds the agent channel (one client at a time).
        let watcher = returnWatchers.removeValue(forKey: name)
        watcher?.stop()
        // So does the Log/Terminal page's own connection.
        let console = releaseConsoleConnection(name)
        zenWanted.insert(name)
        zenStarting.insert(name)
        Task {
            defer { zenStarting.remove(name) }
            await desktop?.closed?.value
            await watcher?.closed?.value
            await console?.closed?.value
            if prefs.zenAppHosts {
                do {
                    let input = try await manager.guestInput(name)
                    let broker: ZenBroker
                    do {
                        broker = try await ZenBroker.start(vm: name, run: remote.record.run, agentSocket: agentSocket,
                                                           input: input, pointsPerPixel: scale, layout: manager.store.layout,
                                                           atlas: prefs.zenAtlas, developer: developer,
                                                           resolution: prefs.resolution, scaling: prefs.scaling,
                                                           keyboard: prefs.keyboard, windowsKey: prefs.windowsKey)
                    } catch { await input.close(); throw error }
                    broker.onEnd = { ended, reason in
                        NSLog("Seemless %@: Zen ended: %@", ended.vm, reason ?? "the VM stopped")
                        guard self.zenBrokers[ended.vm] === ended else { return }
                        self.zenBrokers[ended.vm] = nil
                        if let reason { self.error = AppError(title: "Zen mode ended for “\(ended.vm)”", message: reason) }
                    }
                    broker.onLastWindowClosed = { ended in
                        guard self.zenBrokers[ended.vm] === ended else { return }
                        self.zenBrokers[ended.vm] = nil
                        self.showDisplay(ended.vm, after: nil, endedBroker: ended)
                    }
                    broker.keepWhenEmpty = { [weak self] in self?.runnerKeepsZen(name) ?? false }
                    zenBrokers[name] = broker
                    broker.onNotificationEvent = { [weak self] body in self?.notifications.event(name, body) }
                    broker.onConsoleEvent = { [weak self] body in self?.consoleEvent(name, body) }
                    broker.onHostNotificationAction = { [weak self] id, _ in self?.notifications.hostHandled(name, id: id) }
                    notifications.attach(name, client: broker.agent)
                } catch {
                    alert("Couldn’t enter Zen mode", String(describing: error))
                }
                return
            }
            do {
                var options = ZenSession.Options()
                options.atlas = prefs.zenAtlas
                options.resolution = prefs.resolution
                options.scaling = prefs.scaling
                options.keyboard = prefs.keyboard
                options.windowsKey = prefs.windowsKey
                options.input = try await manager.guestInput(name)
                let session: ZenSession
                do {
                    session = try await ZenSession.start(vm: name, run: remote.record.run, agentSocket: agentSocket,
                                                         pointsPerPixel: scale, options: options)
                } catch { await options.input?.close(); throw error }
                // The model lives as long as the app, so a strong capture is fine.
                // Only this session's own end clears the entry: after Exit and
                // a quick re-enter the entry belongs to the new session.
                session.onEnd = { ended, reason in
                    NSLog("Seemless %@: Zen ended: %@", ended.vm, reason ?? "the VM stopped")
                    guard self.zenSessions[ended.vm] === ended else { return }
                    self.zenSessions[ended.vm] = nil
                    if let reason { self.error = AppError(title: "Zen mode ended for “\(ended.vm)”", message: reason) }
                }
                // The guest closed its last app window: show the whole desktop
                // (owner, 2026-11-24; docs/05 "Mode transitions"). No alert.
                session.onLastWindowClosed = { ended in
                    guard self.zenSessions[ended.vm] === ended else { return }
                    self.zenSessions[ended.vm] = nil
                    self.showDisplay(ended.vm, after: ended)
                }
                session.keepWhenEmpty = { [weak self] in self?.runnerKeepsZen(name) ?? false }
                zenSessions[name] = session
                session.onNotificationEvent = { [weak self] body in self?.notifications.event(name, body) }
                session.onConsoleEvent = { [weak self] body in self?.consoleEvent(name, body) }
                notifications.attach(name, client: session.agentClient)
                #if SEEMLESS_INPUT_AUTOMATION
                if let script = developer.testScript {
                    RealInputGate.shared.allowOwnProcessEventsForTesting()
                    Task { await session.runTestScript(script) }
                }
                #endif
            } catch {
                alert("Couldn’t enter Zen mode", String(describing: error))
            }
        }
    }

    // MARK: Notifications

    // MARK: Clipboard

    private func startClipboard() {
        clipboard.targets = { [weak self] in
            guard let self, let manager = self.manager else { return [] }
            let socketOverride = self.developerSettings().agentSocketOverride
            return self.items.compactMap { item in
                guard item.status.isActive, item.config.allows(.agent) || socketOverride != nil,
                      item.config.allows(.clipboardToGuest),
                      DisplayPreferences.load(manager.store.files(for: item.id)).clipboard,
                      let remote = VMRemote.attach(manager.store.files(for: item.id)) else { return nil }
                return ClipboardBridge.Target(vm: item.id, agentSocket: socketOverride ?? remote.record.run.agentSocket)
            }
        }
        clipboard.frontmostVM = { [weak self] in self?.frontmostGuestVM() }
        clipboard.owner = { [weak self] vm in
            guard let self else { return nil }
            return self.zenSessions[vm]?.agentClient ?? self.zenBrokers[vm]?.agent ?? self.returnWatchers[vm]?.agent
                ?? self.consoles[vm]?.own?.client
        }
        clipboard.start()
    }

    /// The VM whose window is frontmost on the Mac: its desktop window or a
    /// Zen window is key in Seemless, or one of its per-app host apps is
    /// the active app.
    func frontmostGuestVM() -> String? {
        guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
        if front.processIdentifier == getpid() {
            guard let key = NSApp.keyWindow else { return nil }
            if let d = desktopSessions.first(where: { $0.value.window === key }) { return d.key }
            return zenSessions.first(where: { $0.value.zenWindows.contains { $0 === key } })?.key
        }
        return zenBrokers.first(where: { $0.value.hostsProcess(front.processIdentifier) })?.key
    }

    private func startNotifications() {
        notifications.targets = { [weak self] in
            guard let self, let manager = self.manager else { return [] }
            let socketOverride = self.developerSettings().agentSocketOverride
            return self.items.compactMap { item in
                guard item.status.isActive, item.config.allows(.agent) || socketOverride != nil,
                      DisplayPreferences.load(manager.store.files(for: item.id)).notifications,
                      let remote = VMRemote.attach(manager.store.files(for: item.id)) else { return nil }
                return NotificationBridge.Target(vm: item.id, agentSocket: socketOverride ?? remote.record.run.agentSocket)
            }
        }
        notifications.deliverToHost = { [weak self] vm, n, raw in
            guard let broker = self?.zenBrokers[vm] else { return false }
            return await broker.deliverNotification(raw, programKey: n.programKey)
        }
        notifications.withdrawFromHost = { [weak self] vm, id in
            await self?.zenBrokers[vm]?.withdrawNotification(id)
        }
        notifications.openProgram = { [weak self] vm, n in await self?.openNotifiedProgram(vm, n) }
        notifications.start()
    }

    /// A Windows notification was clicked: Zen (entered if needed) brings
    /// the program forward; the bridge then has the guest open the sender.
    private func openNotifiedProgram(_ vm: String, _ n: GuestNotification?) async {
        if !isInZen(vm) {
            enterZen(vm)
            for _ in 0..<60 where !(isInZen(vm) && notifications.isAttached(vm)) {
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        let key = n?.programKey.isEmpty == false ? n?.programKey : nil
        if let broker = zenBrokers[vm] {
            if let key { broker.activateHost(programKey: key) }
        } else if let session = zenSessions[vm] {
            session.bringForward(appKey: key)
        }
    }

    func exitZen(_ name: String) {
        zenWanted.remove(name)
        runnerZenHold.userTookOver(name)
        returnWatchers.removeValue(forKey: name)?.stop()
        zenSessions.removeValue(forKey: name)?.stop()
        zenBrokers.removeValue(forKey: name)?.stop()
    }

    /// Watches the agent's window list while the desktop window stands in
    /// for Zen; a program opening there goes back to Zen.
    private func startReturnWatcher(_ name: String, agentSocket: URL) {
        guard zenWanted.contains(name), returnWatchers[name] == nil else { return }
        let console = releaseConsoleConnection(name)
        Task {
            do {
                await console?.closed?.value
                let watcher = try await ZenReturnWatcher.start(vm: name, agentSocket: agentSocket)
                // Zen may have been left (or re-entered) while connecting.
                guard self.zenWanted.contains(name), !self.isInZen(name), self.returnWatchers[name] == nil,
                      self.desktopSessions[name] != nil else { watcher.stop(); return }
                watcher.onProgramOpened = { w in
                    guard self.returnWatchers[w.vm] === w else { return }
                    self.enterZen(w.vm)
                }
                self.returnWatchers[name] = watcher
                watcher.onNotificationEvent = { [weak self] body in self?.notifications.event(name, body) }
                watcher.onConsoleEvent = { [weak self] body in self?.consoleEvent(name, body) }
                self.notifications.attach(name, client: watcher.agent)
            } catch {
                NSLog("Seemless %@: can't watch for programs to return to Zen: %@", name, String(describing: error))
            }
        }
    }

    /// Shows the VM's screen. A VM started with an exported display ("Start
    /// without Window") gets the app's own desktop window (opened, or brought
    /// forward); one with QEMU's window has that window brought to the front.
    /// Leaves Zen mode first: the two are views of the same screen.
    /// `--display-scale` sets Mac points per guest pixel for this launch.
    func showDisplay(_ name: String) {
        // Asked for by the user: the desktop is what they want, not Zen.
        zenWanted.remove(name)
        runnerZenHold.userTookOver(name)
        returnWatchers.removeValue(forKey: name)?.stop()
        showDisplay(name, after: nil)
    }

    /// FineWine's runner: Windows hasn't started in a VM it started, and
    /// something on its screen may need the user (a boot manager recovery
    /// prompt, BitLocker, the firmware). Shows the desktop window without
    /// giving up Zen: once Windows runs, the runner enters Zen again.
    func showScreenForRunner(_ name: String) {
        Task {
            // The runner tried Zen until now: a desktop window that opens
            // while a Zen start is still under way gives way to it (see
            // showDisplay), so wait for that attempt to end (it fails: no agent).
            let until = ContinuousClock.now + .seconds(20)
            while zenStarting.contains(name) || isInZen(name), ContinuousClock.now < until {
                try? await Task.sleep(for: .milliseconds(250))
            }
            NSLog("Seemless runner %@: showing its screen (desktop window %@)", name,
                  desktopSessions[name] == nil ? "not open" : "open")
            showDisplay(name, after: nil)
        }
    }

    /// Closes that window before the runner restarts the VM: a session
    /// whose QEMU was forced off isn't always noticed ending (2026-12-15,
    /// the old window stayed beside the new run's).
    func closeScreenForRunner(_ name: String) {
        let session = desktopSessions.removeValue(forKey: name)
        NSLog("Seemless runner %@: closing its screen (%@)", name, session == nil ? "no desktop window" : "desktop window open")
        session?.stop()
    }

    /// The user clicked or typed in `name`'s desktop window in the last
    /// minute (answering a recovery prompt, say).
    func userAtScreen(_ name: String) -> Bool {
        guard let t = desktopSessions[name]?.lastUserInput else { return false }
        return ContinuousClock.now - t < .seconds(60)
    }

    /// `endedZen`: a Zen session that already stopped itself; its input
    /// connection must close before the desktop window opens its own.
    private func showDisplay(_ name: String, after endedZen: ZenSession?, endedBroker: ZenBroker? = nil) {
        if let session = desktopSessions[name] { session.show(); return }
        guard !desktopStarting.contains(name), let manager else { return }
        let agentSocket = developerSettings().agentSocketOverride
        guard let remote = VMRemote.attach(manager.store.files(for: name)) else {
            activateQEMUWindow(name)
            return
        }
        let scale = launch.displayScale.map { CGFloat($0) }
        let logSizes = locations.logDisplaySizeRequests
        let files = manager.store.files(for: name)
        desktopStarting.insert(name)
        Task {
            defer { desktopStarting.remove(name) }
            // Zen's input connection must be gone before ours connects.
            let zen = zenSessions.removeValue(forKey: name) ?? endedZen
            zen?.stop()
            await zen?.closed?.value
            let broker = zenBrokers.removeValue(forKey: name) ?? endedBroker
            broker?.stop()
            await broker?.closed?.value
            do {
                let input = try await manager.guestInput(name)
                let session: DesktopSession
                do {
                    session = try await DesktopSession.start(vm: name, run: remote.record.run, files: files, input: input,
                                                             scaleOverride: scale, logSizeRequests: logSizes)
                } catch { await input.close(); throw error }
                // Zen started while this window was opening (FineWine's
                // runner entering it as the VM boots): Zen keeps the screen
                // and the input connection; two views would fight over both.
                if isInZen(name) || zenStarting.contains(name) {
                    session.stop()
                    return
                }
                session.onEnd = { ended in
                    guard self.desktopSessions[ended.vm] === ended else { return }
                    self.desktopSessions[ended.vm] = nil
                    // The user closed the desktop window: Zen is not coming back by itself.
                    self.zenWanted.remove(ended.vm)
                    self.returnWatchers.removeValue(forKey: ended.vm)?.stop()
                }
                session.onNoticeDismissed = { s in
                    UserDefaults.standard.set(true, forKey: Self.licenceNoticeKey(s.vm))
                }
                desktopSessions[name] = session
                startReturnWatcher(name, agentSocket: agentSocket ?? remote.record.run.agentSocket)
                if licenceNoticePending(name) { session.showLicenceNotice() }
                session.show()
                await runDisplaySwitches(session)
            } catch DisplayError.notExported {
                activateQEMUWindow(name)    // QEMU has its own window
            } catch {
                NSLog("Seemless %@: couldn't show the display: %@", name, String(describing: error))
                self.error = AppError(title: "Couldn’t show the display of “\(name)”", message: String(describing: error))
            }
        }
    }

    /// Launch-argument automation for checks without UI automation, run
    /// once per window opened: `--display-resize WxH` (points),
    /// `--display-fullscreen`, `--display-keys <GuestKeyCombo>`,
    /// `--display-type <script>` (see `typeForTesting`), each after
    /// `--display-delay` seconds.
    private func runDisplaySwitches(_ session: DesktopSession) async {
        guard launch.hasDisplayActions else { return }
        let delay = launch.displayDelay
        if let size = launch.displayResize {
            try? await Task.sleep(for: .seconds(delay))
            session.resizeForTesting(points: size)
        }
        if launch.displayFullScreen {
            try? await Task.sleep(for: .seconds(delay))
            session.toggleFullScreen()
        }
        // Input automation exists only in developer builds
        // (docs/spikes/real-input-only.md §5); release builds refuse the
        // arguments when parsing them.
        #if SEEMLESS_INPUT_AUTOMATION
        if let combo = launch.displayKeys {
            try? await Task.sleep(for: .seconds(delay))
            session.send(combo)
        }
        if let text = launch.displayType {
            RealInputGate.shared.allowOwnProcessEventsForTesting()
            try? await Task.sleep(for: .seconds(delay))
            await session.typeForTesting(text)
        }
        #endif
    }

    // MARK: Desktop window menu (Display menu)

    /// The desktop window the Display menu acts on: the key window if it is
    /// one, else the selected VM's.
    var activeDesktop: DesktopSession? {
        if let key = NSApp.keyWindow, let s = desktopSessions.values.first(where: { $0.window === key }) { return s }
        return selection.flatMap { desktopSessions[$0] }
    }

    /// Bumped when display preferences change, so menus redraw their checkmarks.
    private(set) var displayRevision = 0

    func displayPreferences(_ name: String) -> DisplayPreferences {
        _ = displayRevision
        if let s = desktopSessions[name] { return s.preferences }
        guard let manager else { return DisplayPreferences() }
        return DisplayPreferences.load(manager.store.files(for: name))
    }

    func setDisplayPreferences(_ name: String, _ prefs: DisplayPreferences) {
        // A new resolution applies to a running Zen at once (docs/05 "Monitor resolution").
        zenBrokers[name]?.setResolution(prefs.resolution)
        zenSessions[name]?.setResolution(prefs.resolution)
        if let s = desktopSessions[name] {
            s.update(prefs)
        } else if let manager {
            do { try prefs.save(manager.store.files(for: name)) } catch {
                self.error = AppError(title: "Couldn’t save display settings", message: String(describing: error))
            }
        }
        displayRevision += 1
    }

    /// Display menu ▸ Send … : only when a real click or key chose the
    /// command, never an AppleScript or accessibility action
    /// (docs/spikes/real-input-only.md §3).
    func send(_ combo: GuestKeyCombo) {
        guard RealInput.currentEventIsPhysical else {
            NSLog("real input: “%@” not sent to the VM: the menu was not chosen with a keyboard or mouse", combo.rawValue)
            return
        }
        activeDesktop?.send(combo)
    }

    func toggleFullScreen() {
        // A game's Zen window (WP7.1): its own full screen, as the user's action.
        if let z = NSApp.keyWindow as? ZenWindow, z.gameMode || z.gameCandidate {
            z.toggleFullScreen(nil)
            return
        }
        activeDesktop?.toggleFullScreen()
    }

    func hasDesktopWindow(_ name: String) -> Bool { desktopSessions[name] != nil }

    // MARK: Licence notice

    nonisolated static func licenceNoticeKey(_ name: String) -> String { "Seemless.licenceNoticeDone.\(name)" }

    /// The VM was installed here without the licence accepted on the Mac
    /// (always, for installs made by this app), and the person has not yet
    /// dismissed the notice: Windows will show its licence page.
    func licenceNoticePending(_ name: String) -> Bool {
        guard let manager, !UserDefaults.standard.bool(forKey: Self.licenceNoticeKey(name)) else { return false }
        let manifest = manager.store.files(for: name).directory.appending(path: "image-build.json")
        guard let data = try? Data(contentsOf: manifest),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return json["licenseAcceptedOnHost"] as? Bool == false
    }

    /// Brings QEMU's own display window (`-display cocoa`) to the front.
    private func activateQEMUWindow(_ name: String) {
        guard let pid = item(name)?.status.qemuPID,
              let app = NSRunningApplication(processIdentifier: pid) else { return }
        // Cooperative activation (macOS 14+): the active app yields first.
        NSApp.yieldActivation(to: app)
        app.activate()
    }

    func revealInFinder(_ name: String) {
        guard let manager else { return }
        NSWorkspace.shared.activateFileViewerSelecting([manager.store.files(for: name).directory])
    }

    func openLogs(_ name: String) {
        guard let manager else { return }
        NSWorkspace.shared.open(manager.store.files(for: name).logs)
    }

    func copyWindowsPassword(_ name: String) {
        do {
            guard let password = try WindowsCredentials.load(account: name) else {
                error = AppError(title: "No saved password", message: "Only VMs installed automatically have a Windows password in the Keychain.")
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(password, forType: .string)
        } catch {
            self.error = AppError(title: "Keychain", message: String(describing: error))
        }
    }

    func hasWindowsPassword(_ name: String) -> Bool { ((try? WindowsCredentials.load(account: name)) ?? nil) != nil }

    // MARK: New VMs

    /// Manual install: blank disk, the ISO attached, Space pressed at the
    /// "boot from CD" prompt on the first start.
    func createManual(_ config: VMConfig, iso: URL?, startNow: Bool) async -> Bool {
        guard let manager else { return false }
        do {
            try await manager.create(config)
            if let iso { _ = try await manager.attachMedia(config.name, file: iso, kind: .cdrom) }
            await refresh()
            selection = config.name
            if startNow { start(config.name, keys: iso == nil ? nil : .cdPrompt) }
            return true
        } catch {
            self.error = AppError(title: "Couldn’t create “\(config.name)”", message: String(describing: error))
            return false
        }
    }

    // MARK: Guest driver downloads (owner Q13; virtio-win 2026-12-14)

    var driverStore: GuestDriverStore { GuestDriverStore(layout: layout) }

    func driverDownload(_ release: GuestDriverRelease) -> DriverDownload { driverDownloads[release.name] ?? .idle }

    /// True when no driver folder was found, or the downloaded one lacks
    /// this pinned release. A developer's `build/guest-drivers` or the
    /// Developer setting's / `--guest-drivers` folder means no download.
    func needsDriverDownload(_ release: GuestDriverRelease) -> Bool { driverStore.needsDownload(found: drivers, release: release) }

    /// Any release still to download.
    var needsDriverDownload: Bool { GuestDriverRelease.all.contains { needsDriverDownload($0) } }

    private var driverDownloadOffered = false

    /// The welcome flow's automatic start: once per launch, so a view that
    /// appears again does not retry a failed download by itself.
    func downloadGuestDriversIfNeeded() {
        guard !driverDownloadOffered else { return }
        driverDownloadOffered = true
        if needsDriverDownload { downloadGuestDrivers() }
    }

    var isDownloadingDrivers: Bool {
        driverDownloads.values.contains { if case .running = $0 { true } else { false } }
    }

    /// The failures of the last attempt, by release title.
    var driverDownloadFailures: [(title: String, message: String)] {
        GuestDriverRelease.all.compactMap { r in
            if case .failed(let m) = driverDownload(r) { (r.title, m) } else { nil }
        }
    }

    /// Settings ▸ Developer's download URLs (or `--drivers-url`,
    /// `--virtio-drivers-url`) fetch the same pinned files from elsewhere (a
    /// local server for tests; the hash still decides).
    private func source(_ release: GuestDriverRelease) -> GuestDriverRelease {
        let override = release.name == GuestDriverRelease.lockName ? locations.driversURL : locations.virtioDriversURL
        return override.map { release.fetched(from: $0) } ?? release
    }

    /// Downloads every release still needed into `<root>/guest-drivers`, one
    /// after another, each verified by SHA-256 before use. A failed one does
    /// not stop the next.
    func downloadGuestDrivers() {
        if isDownloadingDrivers { return }
        let wanted = GuestDriverRelease.all.filter { needsDriverDownload($0) }
        for r in GuestDriverRelease.all { driverDownloads[r.name] = wanted.contains(r) ? .running(nil) : .done }
        guard !wanted.isEmpty else { return }
        let store = driverStore
        Task {
            for pin in wanted {
                let release = source(pin)
                let name = pin.name
                NSLog("Seemless drivers: downloading %@ %@ from %@", name, release.tag, release.url.absoluteString)
                do {
                    let d = try await GuestDriverInstaller(release: release, store: store).install { p in
                        Task { @MainActor [weak self] in
                            guard let self, case .running = self.driverDownload(pin) else { return }
                            self.driverDownloads[name] = .running(p)
                        }
                    }
                    drivers = GuestDrivers.locate(explicit: locations.guestDrivers, supportDirectory: store.directory) ?? d
                    driverDownloads[name] = .done
                    NSLog("Seemless drivers: installed %@ %@ (sha256 %@ verified) in %@", name, release.tag, release.sha256,
                          d.root.path(percentEncoded: false))
                } catch {
                    driverDownloads[name] = .failed(String(describing: error))
                    NSLog("Seemless drivers: %@ download failed: %@", name, String(describing: error))
                }
            }
        }
    }

    /// Downloads what is missing and waits for it: the drivers a new VM or
    /// a tools CD needs. Nil when they are still missing (offline): the
    /// caller says so and offers Try Again.
    func ensureGuestDrivers() async -> GuestDrivers? {
        if needsDriverDownload { downloadGuestDrivers() }
        while isDownloadingDrivers { try? await Task.sleep(for: .milliseconds(300)) }
        guard let d = drivers, d.hasGraphicsDriver, d.hasNetworkAndAgentDrivers else { return nil }
        return d
    }

    /// Drivers for a tools CD: the ones found or downloaded now; else the
    /// CD carries the agent only.
    func driversForTools() async -> GuestDrivers? {
        await ensureGuestDrivers() ?? drivers
    }

    /// The text of the drivers' download failures, for an error message.
    var driverProblem: String {
        let failures = driverDownloadFailures.map { "\($0.title): \($0.message)" }
        return failures.isEmpty ? "The Windows drivers are not on this Mac." : failures.joined(separator: "\n")
    }

    /// A progress line while an install or update shows (the status keeps
    /// its "Updating…" title otherwise).
    fileprivate func noteToolsDetail(_ vm: String, _ line: String) {
        guard toolsStatus[vm]?.running == true, toolsStatus[vm]?.automatic == false else { return }
        noteTools(vm, line)
    }

    /// The automatic install's and update's status: non-blocking, in the
    /// VM's header and Info; a success fades after 15 s, a failure stays.
    fileprivate func noteToolsEvent(_ vm: String, _ event: VMManager.ToolsEvent) {
        switch event {
        case .installing(let v):
            toolsStatus[vm] = ToolsStatus(line: "Installing Seemless Tools \(v)…", running: true, automatic: true)
        case .updating(let from, let to):
            toolsStatus[vm] = ToolsStatus(line: "Updating Seemless Tools \(from) → \(to)…", running: true, automatic: true)
        case .waiting(let line):
            toolsStatus[vm] = ToolsStatus(line: line, running: false, automatic: true)
        case .done(let v):
            let status = ToolsStatus(line: "Seemless Tools \(v)", running: false, automatic: true)
            toolsStatus[vm] = status
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(15))
                if self?.toolsStatus[vm] == status { self?.toolsStatus[vm] = nil }
            }
            if case .failed = programsState(vm).phase { loadPrograms(vm) }
        case .failed(let line):
            toolsStatus[vm] = ToolsStatus(line: line, running: false, failed: true, automatic: true)
        }
    }

    /// `vms/<name>/tools-install.json` (the Info tab's last tools error).
    func toolsRecord(_ vm: String) -> ToolsInstallRecord? {
        manager.flatMap { ToolsInstallRecord.load($0.store.files(for: vm)) }
    }

    fileprivate func noteTools(_ vm: String, _ line: String) {
        let done = line.hasPrefix("Seemless tools installed") || line.hasPrefix("no agent answered; tools")
        let failed = line.hasPrefix("installing the tools failed")
        toolsStatus[vm] = ToolsStatus(line: line, running: !done && !failed, failed: failed)
    }

    func dismissToolsStatus(_ vm: String) { toolsStatus[vm] = nil }

    /// "Install Seemless Tools": the tools CD and its setup, or an update
    /// through the agent if one answers (`VMManager.installTools`).
    func installTools(_ name: String) {
        guard let manager, let tools = guestTools else {
            error = AppError(title: "Couldn’t install Seemless Tools", message: "This copy of Seemless has no guest tools.")
            return
        }
        guard toolsStatus[name]?.running != true else { return }
        toolsStatus[name] = ToolsStatus(line: "Preparing the tools CD…", running: true)
        Task {
            let drivers = await ensureGuestDrivers()
            if drivers == nil {
                noteTools(name, "no Windows drivers (\(driverProblem)): the tools CD carries the agent only")
            }
            do {
                let r = try await manager.installTools(name, tools: tools, drivers: drivers ?? self.drivers, force: true) { [weak self] line in
                    NSLog("Seemless tools [%@]: %@", name, line)
                    Task { @MainActor in self?.noteTools(name, line) }
                }
                noteTools(name, "Seemless tools installed: \(r.version)")
            } catch {
                noteTools(name, "installing the tools failed: \(error)")
            }
        }
    }

    /// Unattended install (docs/03) in the background; progress in `builds`.
    /// The guest drivers are injected when found, the screen is exported (no
    /// QEMU window; "Watch" opens it in a desktop window), and Microsoft's
    /// licence is never accepted here: Windows shows it at first start for
    /// the person to accept. `startWhenDone` starts Windows in its desktop
    /// window after a successful install.
    func createAutomatic(_ request: ImageBuilder.Request, startWhenDone: Bool = true) {
        guard let manager, let assets else { return }
        var request = request
        request.acceptWindowsLicense = false
        request.display = .exported
        let name = request.vm.name
        let progress = BuildProgress()
        progress.hasDrivers = true
        builds[name] = progress
        let builder = ImageBuilder(layout: layout, stack: manager.stack, assets: assets)
        let disk = manager.store.files(for: name).systemDisk
        progress.task = Task {
            // Every new VM gets its drivers (3D, network, agent channel):
            // wait for the download, never build silently without them.
            if request.drivers == nil {
                if needsDriverDownload || isDownloadingDrivers {
                    progress.append("waiting for the Windows drivers to download")
                }
                guard let d = await ensureGuestDrivers() else {
                    let message = "Seemless could not download the Windows drivers this VM needs (3D graphics, network, agent channel), so nothing was created. \(driverProblem)"
                    progress.fail(message)
                    progress.retry = request
                    // The New VM sheet has closed and no VM page exists yet:
                    // say it in an alert (the welcome flow shows `progress`).
                    if !showingWelcome {
                        builds[name] = nil
                        self.error = AppError(title: "Couldn’t create “\(name)”",
                                              message: message + "\n\nCheck that this Mac is online, then create the VM again.")
                    }
                    return
                }
                request.drivers = d.root
            }
            let watch = Task { @MainActor in
                while !Task.isCancelled {
                    let v = try? disk.resourceValues(forKeys: [.totalFileAllocatedSizeKey])
                    progress.diskBytes = Int64(v?.totalFileAllocatedSize ?? 0)
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            defer { watch.cancel() }
            do {
                let report = try await builder.build(request, phase: { phase in
                    Task { @MainActor in progress.phase = phase }
                }) { line in
                    Task { @MainActor in progress.append(line) }
                }
                progress.finish(status: report.result.status, directory: report.resultDirectory, timedOut: report.timedOut)
            } catch {
                progress.fail(String(describing: error))
            }
            await refresh()
            // The licence page waits for the person: open the window (first run).
            if progress.succeeded, startWhenDone { start(name, showWindow: true) }
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            await refresh()
            selection = name
        }
    }

    func dismissBuild(_ name: String) { builds[name] = nil }

    /// Try Again after the drivers could not be downloaded (nothing was
    /// created yet).
    func retryBuild(_ name: String) {
        guard let request = builds[name]?.retry else { return }
        builds[name] = nil
        createAutomatic(request)
    }

    // MARK: Open in Seemless

    /// Installers waiting for the person to pick a VM and confirm.
    var launchRequest: LaunchRequest?

    struct LaunchRequest: Identifiable {
        let id = UUID()
        var files: [URL]
        var rejected: [URL]
    }

    func requestLaunch(_ urls: [URL]) {
        let files = urls.filter(GuestLaunch.isSupported)
        let rejected = urls.filter { !GuestLaunch.isSupported($0) }
        if var existing = launchRequest {
            existing.files += files.filter { !existing.files.contains($0) }
            existing.rejected += rejected
            launchRequest = existing
        } else {
            launchRequest = LaunchRequest(files: files, rejected: rejected)
        }
    }

    /// The VM an installer goes to by default: the only running one, else
    /// the selected one, else the first.
    var defaultLaunchTarget: String? {
        let running = items.filter { $0.status.state == .running || $0.status.state == .paused }
        if running.count == 1 { return running[0].id }
        return selection ?? items.first?.id
    }

    /// Starts or resumes the VM if needed, then hot-plugs one launch drive
    /// per installer. Returns an error message, or nil on success.
    func sendInstallers(_ files: [URL], to name: String) async -> String? {
        guard let manager else { return "The host stack is not built." }
        busy.insert(name)
        defer { busy.remove(name) }
        do {
            switch await manager.status(of: name).state {
            case .stopped, .crashed:
                try await manager.start(name, options: LaunchOptions(display: .exported))
            case .paused:
                try await manager.resume(name)
            case .starting, .stopping:
                return "“\(name)” is busy starting or stopping. Try again in a moment."
            case .running:
                break
            }
            for file in files {
                try await manager.launch(name, installer: file, assets: assets)
            }
            await refresh()
            showDisplay(name)
            return nil
        } catch {
            await refresh()
            return String(describing: error)
        }
    }

    // MARK: Quit

    var ownedActiveCount: Int { items.filter { $0.status.owner == .here && $0.status.isActive }.count }

    func shutDownOwned() async {
        await stopRunnerLaunches()
        for name in Set(zenSessions.keys).union(zenBrokers.keys) { guestStopping(name) }
        let t0 = ContinuousClock.now
        for (name, how) in await manager?.stopOwned() ?? [:] {
            NSLog("Seemless: quit: %@ stopped: %@ after %d s", name, how, Int((ContinuousClock.now - t0).components.seconds))
        }
    }
}

/// Log and outcome of one unattended install.
@Observable @MainActor
final class BuildProgress {
    private(set) var lines: [String] = []
    private(set) var outcome: Outcome = .running
    var task: Task<Void, Never>?
    var phase: ImageBuilder.Phase?
    let started = Date()
    /// Bytes the system disk takes so far (a sign of life while Windows installs).
    var diskBytes: Int64 = 0
    var hasDrivers = false
    /// Set when the build stopped before creating anything (no drivers):
    /// Try Again starts it anew.
    var retry: ImageBuilder.Request?

    enum Outcome: Equatable {
        case running
        case finished(status: String?, directory: URL, timedOut: Bool)
        case failed(String)
    }

    func append(_ line: String) { lines.append(line) }
    func finish(status: String?, directory: URL, timedOut: Bool) {
        outcome = .finished(status: status, directory: directory, timedOut: timedOut)
    }
    func fail(_ message: String) { outcome = .failed(message); lines.append("error: \(message)") }

    var succeeded: Bool {
        if case .finished(let status, _, let timedOut) = outcome { return status == "FIRSTBOOT_OK" && !timedOut }
        return false
    }
}
