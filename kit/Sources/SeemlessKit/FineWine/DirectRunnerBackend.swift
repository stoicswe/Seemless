import Foundation

/// A `RunnerBackend` without the app: it talks straight to a VM's agent
/// socket (the VM must already run, and nothing else may hold its agent
/// channel), or to one socket for every target (`seemlessctl mock-agent`).
/// Used by `seemlessctl finewine broker` and the runner's contract tests.
/// It neither boots VMs nor shows Zen; the app's backend does (WP6.9).
public actor DirectRunnerBackend: RunnerBackend {
    private let layout: StorageLayout
    private let socketOverride: URL?
    private var agents: [String: RunnerAgent] = [:]
    private var connecting: [String: Task<RunnerAgent, Error>] = [:]
    /// With a mock agent: each VM's channels echo (no QEMU behind them).
    private var echoHosts: [String: EchoChannelHost] = [:]

    /// Brings the VM's guest tools up to date over the connection this
    /// backend holds (`VMManager.ensureToolsCurrent`); nil: no updates
    /// (tests, a mock agent).
    public typealias ToolsUpdater = @Sendable (_ vm: String, _ progress: @escaping @Sendable (String) -> Void) async throws -> Void
    private let updateTools: ToolsUpdater?

    public init(layout: StorageLayout, socket: URL? = nil, updateTools: ToolsUpdater? = nil) {
        self.layout = layout
        self.socketOverride = socket
        self.updateTools = updateTools
    }

    public static let capabilities = [AgentHandshake.Capability.core, AgentHandshake.Capability.apps, AgentHandshake.Capability.process,
                                      AgentHandshake.Capability.channel, AgentHandshake.Capability.gameDisk,
                                      AgentHandshake.Capability.system]

    public func agent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        if let a = agents[vm], await a.client.negotiated != nil, await a.client.isConnected {
            progress(RunnerVMProgress.ready.text)
            return a
        }
        agents[vm] = nil
        if let t = connecting[vm] { let a = try await t.value; progress(RunnerVMProgress.ready.text); return a }
        let socket: URL
        if let socketOverride {
            socket = socketOverride
        } else {
            guard let remote = VMRemote.attach(VMFiles(directory: layout.vm(named: vm))) else {
                throw RunnerBrokerError(.vm, "\"\(vm)\" is not running (this broker does not start VMs; Seemless does)")
            }
            socket = remote.record.run.agentSocket
        }
        let task = Task { () throws -> RunnerAgent in
            progress("connecting to the Windows agent of '\(vm)'")
            let client: AgentClient
            do {
                client = try await AgentClient.connect(socket: socket, options: AgentClient.Options(capabilities: Self.capabilities).holding(),
                                                       connectTimeout: .seconds(5))
            } catch {
                throw RunnerBrokerError(.vm, "no Windows agent in '\(vm)': \(error)")
            }
            // Older tools than the bundled ones: update first, over this
            // connection, then go on (owner, 2026-12-15).
            if let updateTools = self.updateTools, socketOverride == nil {
                do { try await updateTools(vm, progress) } catch {
                    await client.close()
                    throw RunnerBrokerError(.vm, "updating the Seemless tools in '\(vm)' failed: \(error)")
                }
            }
            // process.v1 comes from the session agent, which may connect a
            // little after the service (sign-in, or right after an update).
            let deadline = ContinuousClock.now + (self.updateTools == nil ? .zero : .seconds(60))
            while await client.negotiated?.capabilities.contains(AgentHandshake.Capability.process) != true,
                  await client.isConnected, ContinuousClock.now < deadline {
                try await Task.sleep(for: .seconds(1))
            }
            guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.process) else {
                await client.close()
                throw RunnerBrokerError(.vm, "the Windows agent in '\(vm)' can't run programs for FineWine (needs process.v1): Windows isn't signed in, or the tools couldn't be updated")
            }
            let processes = GuestProcesses(client: client)
            Task {
                for await e in client.events {
                    if let body = e.body { await processes.handle(body) }
                }
                await processes.lost("the connection to the Windows agent of '\(vm)' closed")
            }
            Task {
                for await s in client.states {
                    if case .peerRestarted = s { await processes.reset("the Windows agent of '\(vm)' restarted") }
                }
            }
            return RunnerAgent(client: client, processes: processes)
        }
        connecting[vm] = task
        defer { connecting[vm] = nil }
        let a = try await task.value
        agents[vm] = a
        progress(RunnerVMProgress.ready.text)       // §2A.12
        return a
    }

    /// Launch drives this broker attached, per VM (`keepDrives` aside, the
    /// same 120 s rule as the app).
    public func stage(file: URL, vm: String, keepDrives: Bool, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        let files = VMFiles(directory: layout.vm(named: vm))
        guard let data = FileManager.default.contents(atPath: files.config.path(percentEncoded: false)),
              let config = try? JSONDecoder().decode(VMConfig.self, from: data) else {
            throw RunnerBrokerError(.vm, "no VM named '\(vm)'")
        }
        if let why = GuestChannels.quarantineReason(config) { throw RunnerBrokerError(.refused, why) }
        if socketOverride != nil {
            // Mock agent: no QEMU to attach a drive to; the mock runs E:\<name>.
            return #"E:\"# + GuestLaunch.guestFileName(for: file)
        }
        let agent = try await self.agent(for: vm, progress: progress)
        guard let remote = VMRemote.attach(files) else {
            throw RunnerBrokerError(.vm, "\"\(vm)\" is not running (this broker does not start VMs; Seemless does)")
        }
        progress("copying \(file.lastPathComponent) to \(vm)")
        let directory = files.directory.appending(path: "launch", directoryHint: .isDirectory)
        let request = try await GuestLaunch.makeDrive(for: file, in: directory, autoRun: false)
        let qmp: QMPClient
        do { qmp = try await remote.connect() } catch {
            try? FileManager.default.removeItem(at: request.image)
            throw RunnerBrokerError(.vm, "can't reach QEMU of '\(vm)': \(error)")
        }
        do {
            await GuestLaunch.removeStale(qmp: qmp, directory: directory, olderThan: keepDrives ? .seconds(Int64.max / 4) : .seconds(120))
            try await GuestLaunch.attach(request, qmp: qmp)
            await qmp.close()
        } catch {
            await qmp.close()
            try? FileManager.default.removeItem(at: request.image)
            throw RunnerBrokerError(.vm, "couldn't give '\(vm)' the file: \(error)")
        }
        guard let letter = try await GuestLaunch.findDriveLetter(request, processes: agent.processes) else {
            throw RunnerBrokerError(.vm, "Windows didn't show the launch drive within 30 seconds")
        }
        return "\(letter):\\\(request.fileName)"
    }

    public func showSettings(vm: String) async throws {
        throw RunnerBrokerError(.runner, "tool settings needs Seemless.app")
    }

    public func channel(vm: String, name: String, progress: @escaping @Sendable (String) -> Void) async throws -> GuestChannels.Channel {
        let files = VMFiles(directory: layout.vm(named: vm))
        guard let data = FileManager.default.contents(atPath: files.config.path(percentEncoded: false)),
              let config = try? JSONDecoder().decode(VMConfig.self, from: data) else {
            throw RunnerBrokerError(.vm, "no VM named '\(vm)'")
        }
        if socketOverride != nil {
            let host = echoHosts[vm] ?? EchoChannelHost()
            echoHosts[vm] = host
            progress(RunnerVMProgress.ready.text)     // the mock agent is always up
            return try await GuestChannels.open(name: name, vmDirectory: files.directory, config: config, host: host)
        }
        guard let remote = VMRemote.attach(files) else {
            throw RunnerBrokerError(.vm, "\"\(vm)\" is not running (this broker does not start VMs; Seemless does)")
        }
        if let why = GuestChannels.checkName(name) { throw GuestChannels.Failure.badName(why) }
        if let why = GuestChannels.quarantineReason(config) { throw GuestChannels.Failure.quarantined(why) }
        let agent = try await self.agent(for: vm, progress: progress)
        let qmp: QMPClient
        do { qmp = try await remote.connect() } catch { throw RunnerBrokerError(.vm, "can't reach QEMU of '\(vm)': \(error)") }
        let channel: GuestChannels.Channel
        do {
            channel = try await GuestChannels.open(name: name, vmDirectory: files.directory, config: config, host: QMPChannelHost(qmp: qmp))
            await qmp.close()
        } catch {
            await qmp.close()
            throw error
        }
        progress("making channel \(name) usable in Windows")
        try await GuestChannels.prepareInGuest(agent.client, name: name)
        return channel
    }

    public func plugGame(folder: URL, mountAt: String, vm: String, agent: RunnerAgent, deps: Bool,
                         progress: @escaping @Sendable (String) -> Void) async throws -> GameDiskSession {
        let files = VMFiles(directory: layout.vm(named: vm))
        guard let data = FileManager.default.contents(atPath: files.config.path(percentEncoded: false)),
              let config = try? JSONDecoder().decode(VMConfig.self, from: data) else {
            throw RunnerBrokerError(.vm, "no VM named '\(vm)'")
        }
        if let why = GuestChannels.quarantineReason(config) { throw RunnerBrokerError(.refused, why) }
        return try await GamePlay.plug(folder: folder, mountAt: mountAt, storage: layout.root, agent: agent, qmp: qmp(vm),
                                       dependencies: deps ? files.directory : nil, progress: progress)
    }

    public func unplugGame(_ session: GameDiskSession, vm: String, agent: RunnerAgent?) async -> GameDiskSession.Outcome {
        await GamePlay.unplug(session, agent: agent?.client, qmp: qmp(vm))
    }

    /// A fresh QMP connection per use; nil with a mock agent.
    private func qmp(_ vm: String) -> GamePlay.QMP? {
        guard socketOverride == nil else { return nil }
        let files = VMFiles(directory: layout.vm(named: vm))
        return { body in
            guard let remote = VMRemote.attach(files) else { throw RunnerBrokerError(.vm, "VM '\(vm)' is not running") }
            let q = try await remote.connect()
            do { try await body(q); await q.close() } catch { await q.close(); throw error }
        }
    }

    public func close() async {
        for a in agents.values { await a.client.close() }
        agents = [:]
        for h in echoHosts.values { await h.close() }
        echoHosts = [:]
    }
}
