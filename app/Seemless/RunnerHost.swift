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

    /// Zen keeps going with no window while a runner launch runs in the VM
    /// (a console program, a launcher between windows) or after the runner
    /// started the VM (owner: the VM stays running).
    func runnerKeepsZen(_ vm: String) -> Bool {
        runnerStartedVMs.contains(vm) || runnerLaunches.contains { $0.vm == vm }
    }

    /// Quit: ends runner launches gracefully (their runners report 143).
    func stopRunnerLaunches() async {
        guard let runnerBroker else { return }
        _ = await runnerBroker.stopAll()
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
        if let agent = runnerZenAgent(vm) { return try await checked(agent, vm: vm) }
        switch item.status.state {
        case .stopped, .crashed:
            progress("starting \(vm)")
            do {
                try await manager.start(vm, options: LaunchOptions(display: .exported), resume: true)
            } catch {
                throw RunnerBrokerError(.vm, "couldn’t start “\(vm)”: \(error)")
            }
            runnerStartedVMs.insert(vm)
            await refresh()
        case .paused:
            progress("resuming \(vm)")
            do { try await manager.resume(vm) } catch {
                throw RunnerBrokerError(.vm, "couldn’t resume “\(vm)”: \(error)")
            }
        case .stopping:
            throw RunnerBrokerError(.vm, "“\(vm)” is shutting down")
        case .starting, .running:
            break
        }
        progress("waiting for Windows and the Seemless agent in \(vm)")
        let deadline = ContinuousClock.now + Self.runnerZenWait
        var lastFailure = ""
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if let agent = runnerZenAgent(vm) { return try await checked(agent, vm: vm) }
            if !isZenStarting(vm) {
                if let f = zenFailures[vm], f != lastFailure {
                    lastFailure = f
                    NSLog("Seemless runner %@: Zen not ready yet: %@", vm, f)
                }
                enterZen(vm, quiet: true)
            }
            try await Task.sleep(for: .seconds(2))
        }
        throw RunnerBrokerError(.vm, "the Seemless agent in “\(vm)” didn’t answer within 5 minutes"
                                + (lastFailure.isEmpty ? "" : " (\(lastFailure))"))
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
    private func checked(_ agent: RunnerAgent, vm: String) async throws -> RunnerAgent {
        let deadline = ContinuousClock.now + .seconds(90)
        while true {
            if let n = await agent.client.negotiated, n.capabilities.contains(AgentHandshake.Capability.process) { return agent }
            guard ContinuousClock.now < deadline else {
                throw RunnerBrokerError(.vm, "the Seemless agent in “\(vm)” can't run programs for FineWine: Windows isn't signed in, or the guest tools are older than 0.0.17")
            }
            try await Task.sleep(for: .seconds(1))
        }
    }

    /// `run-file`: the Mac file goes on a read-only launch drive (no
    /// request file, so the guest's launcher task leaves it alone); a
    /// `cmd.exe` probe finds the drive letter by its marker file.
    func runnerStage(file: URL, vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let agent = try await runnerAgent(vm: vm, progress: progress)
        guard let manager else { throw RunnerBrokerError(.runner, "Seemless can't find its host stack") }
        progress("copying \(file.lastPathComponent) to \(vm)")
        let request: GuestLaunch.Request
        do {
            request = try await manager.launch(vm, installer: file, autoRun: false)
        } catch {
            throw RunnerBrokerError(.vm, "couldn’t give “\(vm)” the file: \(error)")
        }
        let marker = GuestLaunch.markerName(request.id)
        let letters = "DEFGHIJKLMNOPQRSTUVWXYZ".map { String($0) }.joined(separator: " ")
        let probe = GuestProcesses.Launch(
            target: .path(#"C:\Windows\System32\cmd.exe"#),
            args: ["/d", "/c", "for %d in (\(letters)) do @if exist %d:\\\(marker) echo %d"],
            waitTree: false, captureOutput: true)
        for _ in 0..<30 {
            try Task.checkCancellation()
            if let letter = try await probeLetter(agent.processes, probe) {
                return "\(letter):\\\(request.fileName)"
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw RunnerBrokerError(.vm, "Windows didn’t show the launch drive within 30 seconds")
    }

    private func probeLetter(_ processes: GuestProcesses, _ probe: GuestProcesses.Launch) async throws -> String? {
        let (_, events) = try await processes.launch(probe)
        var out = Data()
        for await e in events {
            switch e {
            case .output(let stderr, let d): if !stderr { out.append(d) }
            case .exited: break
            case .lost(let r): throw RunnerBrokerError(.vm, r)
            }
        }
        let text = String(decoding: out.prefix(64), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count == 1, let c = text.first, c.isASCII, c.isUppercase else { return nil }
        return text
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

    func stage(file: URL, vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        try await app().runnerStage(file: file, vm: vm, progress: progress)
    }

    func showSettings(vm: String) async throws {
        try await app().runnerShowSettings(vm: vm)
    }
}
