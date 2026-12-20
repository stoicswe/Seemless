import AppKit
import Foundation
import SeemlessKit

/// FineWine's runner, app side (WP6.9, docs/spikes/finewine-runner.md §2.6).
/// The `seemless-finewine-runner` helper talks to `RunnerBroker` over a
/// per-user socket; the broker asks this backend for a VM's agent. The app
/// is the agent channel's only client, so launches go through Zen's own
/// connection (per-app hosts or the single-process session) and its
/// `GuestProcessFeed`.
extension AppModel {
    /// Starts the broker (once). Always on: with the FineWine toggle off
    /// nothing knows about the runner, and the socket only serves this user.
    func startRunnerBroker() {
        guard runnerBroker == nil else { return }
        let path = RunnerMain.socketPath(storageRoot: layout.root)
        let broker = RunnerBroker(backend: AppRunnerBackend(model: self), socketPath: path) { line in
            NSLog("Seemless runner: %@", line)
        }
        runnerBroker = broker
        Task {
            await broker.onChange { [weak self] launches in
                Task { @MainActor in self?.runnerLaunchesChanged(launches) }
            }
            await broker.onUsingChange { [weak self] vms in
                Task { @MainActor in self?.runnerUsingChanged(vms) }
            }
            do { try await broker.start() } catch {
                NSLog("Seemless runner: can't listen on %@: %@", path, String(describing: error))
            }
        }
        refreshRunnerRegistration()
    }

    /// The app moved: a registered runner whose app is gone is pointed at
    /// this copy. A runner registered for another copy that still exists
    /// (a development build next to a release) is left alone.
    func refreshRunnerRegistration() {
        let reg = FineWineRegistration(root: AppPreferences.load().fineWineRoot)
        guard case .stale = reg.status(app: Bundle.main.bundleURL).state,
              let old = reg.registeredApp(), !FileManager.default.fileExists(atPath: old.path(percentEncoded: false))
        else { return }
        do { _ = try reg.install(app: Bundle.main.bundleURL) } catch {
            NSLog("Seemless runner: can't update FineWine's runtime file: %@", String(describing: error))
        }
    }

    private func runnerLaunchesChanged(_ launches: [RunnerBroker.LaunchInfo]) {
        let before = Set(runnerLaunches.map(\.vm))
        setRunnerLaunches(launches)
        let now = Set(launches.map(\.vm))
        for vm in before.subtracting(now) {
            zenBrokers[vm]?.recheckLastWindow()
            zenSessions[vm]?.recheckLastWindow()
        }
    }

    /// Runner requests in flight hold Zen (`RunnerZenHold.runnerUsing`); a
    /// VM's last one ending lets Zen give way after the linger, if it is
    /// still empty then.
    private func runnerUsingChanged(_ vms: Set<String>) {
        let left = runnerZenHold.runnerUsing(vms)
        guard !left.isEmpty else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: RunnerZenHold.linger + .milliseconds(200))
            guard let self else { return }
            for vm in left where !self.runnerKeepsZen(vm) {
                self.zenBrokers[vm]?.recheckLastWindow()
                self.zenSessions[vm]?.recheckLastWindow()
            }
        }
    }

    /// Zen keeps going with no window while a runner launch runs in the VM
    /// (a console program, a launcher between windows), after the runner
    /// started the VM (owner: the VM stays running) or entered Zen for it:
    /// runner work never opens the desktop window by itself (owner,
    /// 2026-12-15; `RunnerZenHold`).
    func runnerKeepsZen(_ vm: String) -> Bool {
        runnerZenHold.keepsZen(vm, runnerProgramRunning: runnerLaunches.contains { $0.vm == vm })
    }

    /// Quit: ends runner launches gracefully (their runners report 143).
    func stopRunnerLaunches() async {
        guard let runnerBroker else { return }
        let n = await runnerBroker.stopAll()
        NSLog("Seemless runner: quit: asked %d FineWine program(s) to end", n)
        // play: game disks are unmounted and their writes handled first.
        await runnerBroker.waitForPlays()
        NSLog("Seemless runner: quit: game disks done")
        await runnerBroker.stop()
    }

    // MARK: Backend

    static let runnerZenWait: Duration = .seconds(300)

    /// Starts or resumes the VM exported, enters Zen quietly (retrying while
    /// Windows boots and the agent comes up), and returns Zen's agent.
    func runnerAgent(vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        guard let manager else { throw RunnerBrokerError(.runner, "Seemless can't find its host stack") }
        await refresh()
        guard let item = item(vm) else { throw RunnerBrokerError(.vm, "no VM named “\(vm)” in Seemless") }
        if item.config.hasWacOS { throw RunnerBrokerError(.vm, "“\(vm)” runs WacOS; the runner can't use it yet") }
        if !item.config.allows(.agent), developerSettings().agentSocketOverride == nil {
            throw RunnerBrokerError(.vm, "“\(vm)” is quarantined with its guest agent off")
        }
        if let agent = runnerZenAgent(vm) { return try await checked(agent, vm: vm, progress: progress) }
        var startedAt: ContinuousClock.Instant?
        switch item.status.state {
        case .stopped, .crashed:
            progress(RunnerVMProgress.starting(vm: vm).text)
            do {
                try await manager.start(vm, options: LaunchOptions(display: .exported), resume: true)
            } catch {
                throw RunnerBrokerError(.vm, RunnerVMFailure.startFailed(vm: vm, error: error))
            }
            startedAt = .now
            runnerZenHold.runnerStarted(vm)
            await refresh()
        case .paused:
            progress(RunnerVMProgress.resuming(vm: vm).text)
            do { try await manager.resume(vm) } catch {
                throw RunnerBrokerError(.vm, "couldn't resume \(RunnerVMProgress.quoted(vm)): \(error)")
            }
        case .stopping:
            throw RunnerBrokerError(.vm, "“\(vm)” is shutting down")
        case .starting, .running:
            // Zen needs guest input, which only the process that started the
            // VM has: fail at once rather than after the 5-minute wait.
            if await !manager.owns(vm), developerSettings().agentSocketOverride == nil {
                throw RunnerBrokerError(.vm, RunnerVMFailure.startFailed(vm: vm, error: VMManager.ManagerError.notOwned(vm)))
            }
        }
        progress(RunnerVMProgress.waitingForWindows.text)
        var deadline = ContinuousClock.now + Self.runnerZenWait
        var lastFailure = ""
        var lastTry: ContinuousClock.Instant?
        var restarted = false
        // BootProbe: Windows' kernel not started yet (nil: not looked yet).
        var kernelUp: Bool?
        var lastProbe: ContinuousClock.Instant?
        var screenShown = false
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let t = startedAt, kernelUp != true, ContinuousClock.now - t > BootProbe.screenAfter,
               lastProbe.map({ ContinuousClock.now - $0 >= .seconds(5) }) ?? true {
                lastProbe = .now
                kernelUp = await manager.kernelStarted(vm)
            }
            let stuck = kernelUp == false
            // Not started well after a normal boot: something on the screen
            // may need the user (owner, 2026-12-15: never hide that).
            if stuck, !screenShown {
                screenShown = true
                NSLog("Seemless runner %@: Windows hasn't started after %d s; showing its screen", vm,
                      Int(BootProbe.screenAfter.components.seconds))
                progress(RunnerVMProgress.showingScreen(vm: vm).text)
                showScreenForRunner(vm)
            }
            // The user is at that screen (typing a recovery key, say): no
            // restart, and the wait goes on as long as they are.
            if stuck, userAtScreen(vm) {
                deadline = max(deadline, ContinuousClock.now + .seconds(60))
            }
            // Still before Windows long after any normal boot: restart once.
            // Nothing of Windows runs yet, so forcing it off loses nothing.
            if let t = startedAt, !restarted, stuck, !userAtScreen(vm), ContinuousClock.now - t > BootProbe.firmwareLimit {
                restarted = true
                NSLog("Seemless runner %@: Windows didn't start within %d s; restarting the VM", vm,
                      Int(BootProbe.firmwareLimit.components.seconds))
                progress(RunnerVMProgress.restarting(vm: vm).text)
                closeScreenForRunner(vm)
                _ = try? await manager.stop(vm, graceful: .zero)
                await refresh()
                do {
                    try await manager.start(vm, options: LaunchOptions(display: .exported), resume: true)
                } catch {
                    throw RunnerBrokerError(.vm, RunnerVMFailure.startFailed(vm: vm, error: error))
                }
                runnerZenHold.runnerStarted(vm)
                await refresh()
                startedAt = .now
                lastTry = nil
                kernelUp = nil
                lastProbe = nil
                screenShown = false
                deadline = ContinuousClock.now + Self.runnerZenWait
                continue
            }
            // While the screen is shown for the user, entering Zen would
            // close it again; Zen comes back once Windows has started.
            if stuck { try await Task.sleep(for: .milliseconds(250)); continue }
            // Checked often: Zen's agent is caught as soon as it is up.
            if let agent = runnerZenAgent(vm) { return try await checked(agent, vm: vm, progress: progress) }
            if !isZenStarting(vm), lastTry.map({ ContinuousClock.now - $0 >= .seconds(2) }) ?? true {
                if let f = zenFailures[vm], f != lastFailure {
                    lastFailure = f
                    NSLog("Seemless runner %@: Zen not ready yet: %@", vm, f)
                }
                // Held before Zen starts: its first, empty window list
                // must not give way to the desktop window.
                runnerZenHold.runnerEnteredZen(vm)
                lastTry = ContinuousClock.now
                enterZen(vm, quiet: true)
            }
            try await Task.sleep(for: .milliseconds(250))
        }
        throw RunnerBrokerError(.vm, "Windows in \(RunnerVMProgress.quoted(vm)) didn't answer within 5 minutes"
                                + (lastFailure.isEmpty ? "" : " (\(lastFailure))"))
    }

    /// A runner launch's connection went (Zen handed over to the desktop
    /// window, say): whatever holds the VM's agent channel now — Zen, the
    /// desktop window's return watcher, the Log page — so the launch is
    /// adopted without entering Zen again. Nothing within 20 s: as for a
    /// new request (enters Zen).
    func runnerFollowAgent(vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        let deadline = ContinuousClock.now + .seconds(20)
        while ContinuousClock.now < deadline {
            if let a = runnerZenAgent(vm) ?? runnerChannelHolder(vm), await a.client.isConnected,
               await a.client.negotiated?.capabilities.contains(AgentHandshake.Capability.process) == true {
                return a
            }
            try await Task.sleep(for: .milliseconds(500))
        }
        return try await runnerAgent(vm: vm, progress: progress)
    }

    /// The desktop window's watcher or the Log page's own connection.
    private func runnerChannelHolder(_ vm: String) -> RunnerAgent? {
        if let w = returnWatchers[vm] { return RunnerAgent(client: w.agent, processes: w.processFeed.processes) }
        if let own = consoles[vm]?.own { return RunnerAgent(client: own.client, processes: own.feed.processes) }
        return nil
    }

    private func runnerZenAgent(_ vm: String) -> RunnerAgent? {
        if let b = zenBrokers[vm] { return RunnerAgent(client: b.agent, processes: b.processFeed.processes) }
        if let s = zenSessions[vm], let feed = s.processFeed {
            return RunnerAgent(client: s.agentClient, processes: feed.processes)
        }
        return nil
    }

    /// `process.v1` comes from the user's session agent: right after boot
    /// the service answers alone and sends a fresh Hello once the session
    /// agent connects (after sign-in). Wait for it before calling the agent
    /// too old.
    private func checked(_ agent: RunnerAgent, vm: String, progress: @escaping @Sendable (String) -> Void = { _ in }) async throws -> RunnerAgent {
        // Older tools than this app's: update first (over Zen's connection,
        // which survives the agent's restart), then go on (owner, 2026-12-15).
        if let manager, let target = guestTools?.version, let build = await agent.client.negotiated?.peerBuild,
           ToolsUpdatePolicy.decide(installed: GuestTools.version(fromBuild: build), bundled: target) == .update {
            do { try await manager.ensureToolsCurrent(vm, log: progress) } catch {
                throw RunnerBrokerError(.vm, "updating the Seemless tools in “\(vm)” failed: \(error)")
            }
        }
        let deadline = ContinuousClock.now + .seconds(90)
        while true {
            if let n = await agent.client.negotiated, n.capabilities.contains(AgentHandshake.Capability.process) {
                progress(RunnerVMProgress.ready.text)       // §2A.12
                return agent
            }
            guard ContinuousClock.now < deadline else {
                throw RunnerBrokerError(.vm, "the Seemless agent in “\(vm)” can't run programs for FineWine: Windows isn't signed in, or its guest tools couldn't be updated (see the VM's Info in Seemless)")
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// `run-file` (§2A.10): the Mac file goes on a new read-only launch
    /// drive (no request file, so the guest's launcher task leaves it
    /// alone); a `cmd.exe` probe finds the drive letter by its marker file.
    /// `keepDrives`: a run-file program still runs from an earlier drive, so
    /// none is unplugged now.
    func runnerStage(file: URL, vm: String, keepDrives: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        guard let manager else { throw RunnerBrokerError(.runner, "Seemless can't find its host stack") }
        await refresh()
        guard let item = item(vm) else { throw RunnerBrokerError(.vm, "no VM named “\(vm)” in Seemless") }
        if let why = GuestChannels.quarantineReason(item.config) { throw RunnerBrokerError(.refused, why) }
        let agent = try await runnerAgent(vm: vm, progress: progress)
        progress("copying \(file.lastPathComponent) to \(vm)")
        let request: GuestLaunch.Request
        do {
            request = try await manager.launch(vm, installer: file, replaceAfter: keepDrives ? .seconds(Int64.max / 4) : .seconds(120),
                                               autoRun: false)
        } catch {
            throw RunnerBrokerError(.vm, "couldn’t give “\(vm)” the file: \(error)")
        }
        guard let letter = try await GuestLaunch.findDriveLetter(request, processes: agent.processes) else {
            throw RunnerBrokerError(.vm, "Windows didn’t show the launch drive within 30 seconds")
        }
        return "\(letter):\\\(request.fileName)"
    }

    /// `channel` (§2A.9): the VM is started as for a launch (Windows signed
    /// in, agent up, so the guest's serial driver is loaded), then the port
    /// is hot-added over the app's own QMP connection.
    func runnerChannel(vm: String, name: String, progress: @escaping @Sendable (String) -> Void) async throws -> GuestChannels.Channel {
        guard let manager else { throw RunnerBrokerError(.runner, "Seemless can't find its host stack") }
        await refresh()
        guard let item = item(vm) else { throw RunnerBrokerError(.vm, "no VM named “\(vm)” in Seemless") }
        if let why = GuestChannels.quarantineReason(item.config) { throw GuestChannels.Failure.quarantined(why) }
        let agent = try await runnerAgent(vm: vm, progress: progress)
        let channel: GuestChannels.Channel
        do {
            channel = try await manager.openChannel(vm, channel: name)
        } catch let e as GuestChannels.Failure {
            throw e
        } catch {
            throw RunnerBrokerError(.vm, "couldn’t add the channel to “\(vm)”: \(error)")
        }
        progress("making channel \(name) usable in Windows")
        try await GuestChannels.prepareInGuest(agent.client, name: name)
        return channel
    }

    /// `play` (§2A.11): the game folder as a disk in the VM, over the app's
    /// own QMP connection.
    func runnerPlugGame(folder: URL, mountAt: String, vm: String, agent: RunnerAgent, deps: Bool,
                        progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession {
        guard let manager else { throw RunnerBrokerError(.runner, "Seemless can't find its host stack") }
        guard let item = item(vm) else { throw RunnerBrokerError(.vm, "no VM named “\(vm)” in Seemless") }
        if let why = GuestChannels.quarantineReason(item.config) { throw RunnerBrokerError(.refused, why) }
        return try await GamePlay.plug(folder: folder, mountAt: mountAt, storage: manager.store.layout.root, agent: agent,
                                       qmp: manager.qmpAccess(vm), dependencies: deps ? manager.store.files(for: vm).directory : nil,
                                       progress: progress)
    }

    func runnerUnplugGame(_ s: GameDiskSession, vm: String, agent: RunnerAgent?) async -> GameDiskSession.Outcome {
        await GamePlay.unplug(s, agent: agent?.client, qmp: manager?.qmpAccess(vm))
    }

    /// `tool settings`: the VM's Settings sheet in the library window.
    func runnerShowSettings(vm: String) throws {
        guard item(vm) != nil else { throw RunnerBrokerError(.vm, "no VM named “\(vm)” in Seemless") }
        showingWelcome = false
        selection = vm
        settingsRequest = vm
        NSApp.activate()
        for w in NSApp.windows where w.identifier?.rawValue.contains("library") == true { w.makeKeyAndOrderFront(nil) }
    }
}

/// The broker's view of the app. Every call hops to the main actor.
struct AppRunnerBackend: RunnerBackend {
    weak var model: AppModel?

    private func app() throws -> AppModel {
        guard let model else { throw RunnerBrokerError(.runner, "Seemless is quitting") }
        return model
    }

    func agent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        try await app().runnerAgent(vm: vm, progress: progress)
    }

    func followAgent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        try await app().runnerFollowAgent(vm: vm, progress: progress)
    }

    func stage(file: URL, vm: String, keepDrives: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await app().runnerStage(file: file, vm: vm, keepDrives: keepDrives, progress: progress)
    }

    func showSettings(vm: String) async throws {
        try await app().runnerShowSettings(vm: vm)
    }

    func channel(vm: String, name: String, progress: @escaping @Sendable (String) -> Void) async throws -> GuestChannels.Channel {
        try await app().runnerChannel(vm: vm, name: name, progress: progress)
    }

    func plugGame(folder: URL, mountAt: String, vm: String, agent: RunnerAgent, deps: Bool,
                  progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession {
        try await app().runnerPlugGame(folder: folder, mountAt: mountAt, vm: vm, agent: agent, deps: deps, progress: progress)
    }

    func unplugGame(_ session: GameDiskSession, vm: String, agent: RunnerAgent?) async -> GameDiskSession.Outcome {
        // Also while Seemless quits (the model may be going away).
        guard let model else { return await GamePlay.unplug(session, agent: agent?.client, qmp: nil) }
        return await model.runnerUnplugGame(session, vm: vm, agent: agent)
    }
}
