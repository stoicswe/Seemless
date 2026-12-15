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

    public init(layout: StorageLayout, socket: URL? = nil) {
        self.layout = layout
        self.socketOverride = socket
    }

    public static let capabilities = [AgentHandshake.Capability.core, AgentHandshake.Capability.apps, AgentHandshake.Capability.process]

    public func agent(for vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> RunnerAgent {
        if let a = agents[vm], await a.client.negotiated != nil, await a.client.isConnected { return a }
        agents[vm] = nil
        if let t = connecting[vm] { return try await t.value }
        let socket: URL
        if let socketOverride {
            socket = socketOverride
        } else {
            guard let remote = VMRemote.attach(VMFiles(directory: layout.vm(named: vm))) else {
                throw RunnerBrokerError(.vm, "VM '\(vm)' is not running (this broker does not start VMs; Seemless does)")
            }
            socket = remote.record.run.agentSocket
        }
        let task = Task { () throws -> RunnerAgent in
            progress("connecting to the Windows agent of '\(vm)'")
            let client: AgentClient
            do {
                client = try await AgentClient.connect(socket: socket, options: AgentClient.Options(capabilities: Self.capabilities),
                                                       connectTimeout: .seconds(5))
            } catch {
                throw RunnerBrokerError(.vm, "no Windows agent in '\(vm)': \(error)")
            }
            guard let n = await client.negotiated, n.capabilities.contains(AgentHandshake.Capability.process) else {
                await client.close()
                throw RunnerBrokerError(.vm, "the Windows agent in '\(vm)' is too old for programs from FineWine (needs process.v1; run seemlessctl tools update)")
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
        return a
    }

    public func stage(file: URL, vm: String, progress: @escaping @Sendable (String) -> Void) async throws -> String {
        throw RunnerBrokerError(.runner, "run-file needs Seemless.app (this broker cannot attach files to the VM)")
    }

    public func showSettings(vm: String) async throws {
        throw RunnerBrokerError(.runner, "tool settings needs Seemless.app")
    }

    public func close() async {
        for a in agents.values { await a.client.close() }
        agents = [:]
    }
}
