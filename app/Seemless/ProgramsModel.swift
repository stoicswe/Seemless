import AppKit
import SeemlessKit

/// The Programs grid of one VM (VMDetailView): the Windows programs installed
/// in the guest (`ListApps`, agent 0.0.13; docs/05 "Programs view").
struct ProgramsState {
    enum Phase: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    var phase: Phase = .idle
    var programs: [GuestProgram] = []
    /// Icons by icon id, from the per-VM cache or the agent.
    var icons: [UInt64: NSImage] = [:]
    /// The program being started (its key).
    var launching: String?
    var agentVersion = ""
}

enum ProgramsError: Error, CustomStringConvertible {
    case notRunning

    var description: String {
        switch self {
        case .notRunning: return "The VM is not running."
        }
    }
}

extension AppModel {
    func programsState(_ name: String) -> ProgramsState { programs[name] ?? ProgramsState() }

    /// Runs `work` after the VM's earlier program work has finished.
    private func enqueueProgramWork(_ name: String, _ work: @escaping @MainActor () async -> Void) {
        let previous = programWork[name]
        programWork[name] = Task { @MainActor in
            await previous?.value
            await work()
        }
    }

    /// Talks to the VM's agent over the connection that already holds its
    /// channel (Zen, or the watcher that brings Zen back), or a short one of
    /// its own (`shared` false) closed afterwards: the channel serves one
    /// client at a time.
    private func withProgramAgent<T>(_ name: String, _ body: (AgentClient, _ shared: Bool) async throws -> T) async throws -> T {
        if let broker = zenBrokers[name] { return try await body(broker.agent, true) }
        if let session = zenSessions[name] { return try await body(session.agent, true) }
        if let watcher = returnWatchers[name] { return try await body(watcher.agent, true) }
        guard let manager, let remote = VMRemote.attach(manager.store.files(for: name)) else { throw ProgramsError.notRunning }
        let socket = developerSettings().agentSocketOverride ?? remote.record.run.agentSocket
        var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.windows,
                                                         AgentHandshake.Capability.apps])
        options.helloTimeout = .seconds(5)
        let client = try await AgentClient.connect(socket: socket, options: options, connectTimeout: .seconds(3))
        do {
            let result = try await body(client, false)
            await client.close()
            return result
        } catch {
            await client.close()
            throw error
        }
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case AgentError.remote(.unsupported, _):
            return "The guest tools are too old to list programs. Update them (VM ▸ Update Guest Tools) to 0.0.13 or later."
        case AgentError.timeout, AgentError.disconnected:
            return "The guest agent isn’t answering yet. Windows may still be starting, or nobody is signed in."
        default:
            return String(describing: error)
        }
    }

    /// Loads (or reloads) the program list, then any icons not cached yet.
    func loadPrograms(_ name: String) {
        guard let manager, item(name)?.status.state == .running else { return }
        if programsState(name).phase == .loading { return }
        programs[name, default: ProgramsState()].phase = .loading
        let cache = GuestProgramIconCache(vm: manager.store.files(for: name))
        enqueueProgramWork(name) { [self] in
            do {
                try await withProgramAgent(name) { client, _ in
                    let (list, rejected) = try await GuestPrograms.list(client)
                    if rejected > 0 { NSLog("Seemless %@: %d programs rejected by validation", name, rejected) }
                    let version = (try? await client.guestInfo())?.agentVersion ?? ""
                    var state = programs[name] ?? ProgramsState()
                    state.programs = list
                    state.agentVersion = version
                    state.phase = .loaded
                    for p in list where p.iconID != 0 && state.icons[p.iconID] == nil {
                        if let data = cache.load(p.iconID), let image = NSImage(data: data) { state.icons[p.iconID] = image }
                    }
                    programs[name] = state
                    if !list.isEmpty { cache.prune(keeping: Set(list.map(\.iconID))) }
                    // Missing icons, one at a time (each up to ~257 KiB on the control channel).
                    for p in list where p.iconID != 0 && programs[name]?.icons[p.iconID] == nil {
                        guard !Task.isCancelled else { break }
                        guard let png = try? await GuestPrograms.iconPNG(client, iconID: p.iconID) else { continue }
                        try? cache.store(png, for: p.iconID)
                        if let image = NSImage(data: png) { programs[name]?.icons[p.iconID] = image }
                    }
                }
            } catch {
                programs[name, default: ProgramsState()].phase = .failed(Self.describe(error))
            }
        }
    }

    /// Starts a program. In Zen it opens as its own Mac app; otherwise the
    /// program is started, its window awaited, and the VM enters Zen.
    func launchProgram(_ name: String, _ program: GuestProgram) {
        guard programsState(name).launching == nil else { return }
        programs[name, default: ProgramsState()].launching = program.key
        enqueueProgramWork(name) { [self] in
            defer { programs[name]?.launching = nil }
            do {
                let enter = try await withProgramAgent(name) { client, shared -> Bool in
                    if shared {
                        try await GuestPrograms.launch(client, key: program.key)
                        return false
                    }
                    try await Self.launchAndAwaitWindow(client, key: program.key)
                    return true
                }
                if enter, item(name)?.config.hasWacOS != true { enterZen(name) }
            } catch {
                self.error = AppError(title: "Couldn’t open “\(program.name)”", message: Self.describe(error))
            }
        }
    }

    /// On our own connection: waits for the window snapshot, launches, then
    /// waits (at most 10 s) for a new program window, so Zen starts with it
    /// on screen rather than handing over to the desktop first.
    private static func launchAndAwaitWindow(_ client: AgentClient, key: String) async throws {
        // true: the snapshot (or 3 s without one); false: a new program window.
        let (signals, feed) = AsyncStream.makeStream(of: Bool.self)
        let reader = Task {
            var model = ZenWindowModel(bounds: GuestRect(x: -65_536, y: -65_536, width: 131_072, height: 131_072))
            for await envelope in client.events {
                guard let body = envelope.body else { continue }
                for change in model.apply(body) {
                    if case .added(let w) = change, w.isOpenAppWindow { feed.yield(false) }
                }
                if case .windowSnapshot = body { feed.yield(true) }
            }
            feed.finish()
        }
        let snapshotTimer = Task { try? await Task.sleep(for: .seconds(3)); feed.yield(true) }
        let endTimer = Task { try? await Task.sleep(for: .seconds(13)); feed.finish() }
        defer { reader.cancel(); snapshotTimer.cancel(); endTimer.cancel() }
        var launched = false
        for await isSnapshot in signals {
            if !launched {
                guard isSnapshot else { continue }
                launched = true
                try await GuestPrograms.launch(client, key: key)
            } else if !isSnapshot {
                return
            }
        }
        if !launched { try await GuestPrograms.launch(client, key: key) }
    }
}
