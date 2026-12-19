import Foundation
import SeemlessKit

/// The Log/Terminal page's plumbing (docs/05 "Log/Terminal page"): one
/// `VMConsole` per VM, fed once a second from `refresh`, using whatever
/// holds the VM's agent channel, or a connection of its own while the page
/// is shown and nothing else holds it.
extension AppModel {
    /// The VM's console (made on first use; kept for the app's life).
    func console(_ name: String) -> VMConsole {
        if let c = consoles[name] { return c }
        let prefs = manager.map { VMPagePreferences.load($0.store.files(for: name)) } ?? VMPagePreferences()
        let c = VMConsole(vm: name, preferences: prefs)
        consoles[name] = c
        return c
    }

    /// The client that holds the channel for Zen, its broker or the return
    /// watcher, with its process feed (nil: none).
    func consoleHolder(_ name: String) -> ConsoleLink? {
        if let b = zenBrokers[name] { return ConsoleLink(client: b.agent, processes: b.processFeed.processes) }
        if let s = zenSessions[name], let feed = s.processFeed {
            return ConsoleLink(client: s.agentClient, processes: feed.processes)
        }
        if let w = returnWatchers[name] { return ConsoleLink(client: w.agent, processes: w.processFeed.processes) }
        return nil
    }

    /// Guest events from a holder's event loop.
    func consoleEvent(_ name: String, _ body: Seemless_V1_Envelope.OneOf_Body) {
        consoles[name]?.event(body)
    }

    /// The page's own connection, closed so Zen (or the return watcher) can
    /// connect: await `closed` before connecting.
    func releaseConsoleConnection(_ name: String) -> OwnConnection? {
        guard let c = consoles[name], let own = c.own else { return nil }
        c.own = nil
        own.close()
        return own
    }

    func setConsoleSeverity(_ name: String, _ level: LogSeverity) {
        console(name).setMinimum(level)
        saveConsolePreferences(name)
    }

    func setConsoleChannel(_ name: String, _ channel: String, on: Bool) {
        console(name).setChannel(channel, on: on)
        saveConsolePreferences(name)
    }

    private func saveConsolePreferences(_ name: String) {
        guard let manager, let c = consoles[name] else { return }
        let files = manager.store.files(for: name)
        var p = VMPagePreferences.load(files)
        p.logSeverity = c.minimum
        p.logChannels = c.channels
        do { try p.save(files) } catch {
            NSLog("Seemless %@: can't save page.json: %@", name, String(describing: error))
        }
    }

    // MARK: Tick

    func tickConsoles() async {
        guard let manager else { return }
        let override = developerSettings().agentSocketOverride
        for item in items {
            let name = item.id
            // Only VMs whose page was opened, or that run (boot lines from the start).
            guard consoles[name] != nil || item.status.isActive else { continue }
            let c = console(name)
            let state = item.status.state
            let live = state == .running || state == .paused
            let allowed = item.config.allows(.agent) || override != nil
            let socket: URL? = live ? (override ?? VMRemote.attach(manager.store.files(for: name))?.record.run.agentSocket) : nil
            let holder = consoleHolder(name)

            // The page's own connection.
            let wantOwn = c.visible && state == .running && allowed && holder == nil && socket != nil && consoleMayConnect(name)
            if let own = c.own {
                let connected = await own.client.isConnected
                if !wantOwn || !connected { _ = releaseConsoleConnection(name) }
            }
            if wantOwn, c.own == nil, !c.opening, let socket, Date().timeIntervalSince(c.lastOpen) > 3 {
                c.opening = true
                c.lastOpen = Date()
                Task { await self.openConsoleConnection(name, socket: socket) }
            }

            let link = holder ?? c.own?.link
            var facts = BootMonitor.Facts(state: state, tools: toolsStatus[name]?.line,
                                          toolsFailed: toolsStatus[name]?.failed == true, zen: isInZen(name))
            if let link, let n = await link.client.negotiated {
                c.lastAgent = n.capabilities.contains(AgentHandshake.Capability.windows)
                    ? .session(build: n.peerBuild) : .service(build: n.peerBuild)
            } else if live, allowed, holder == nil, c.own == nil, !c.opening, c.boot.phase < .signedIn,
                      consoleMayConnect(name), !c.probing, Date().timeIntervalSince(c.lastProbe) > 3, let socket {
                c.probing = true
                c.lastProbe = Date()
                Task { await self.probeConsoleAgent(name, socket: socket) }
            }
            facts.agent = live ? c.lastAgent : .none
            if live, c.boot.wantsKernelProbe, Date().timeIntervalSince(c.lastKernelProbe) > 2 {
                c.lastKernelProbe = Date()
                Task { c.kernelStarted = await manager.kernelStarted(name) }
            }
            facts.kernelStarted = c.kernelStarted
            c.update(facts)
            c.use(link, running: live, agentAllowed: allowed, socket: socket)
        }
    }

    private func openConsoleConnection(_ name: String, socket: URL) async {
        let c = console(name)
        defer { c.opening = false }
        guard FileManager.default.fileExists(atPath: socket.path(percentEncoded: false)) else { return }
        let own: OwnConnection
        do { own = try await OwnConnection.open(socket: socket) } catch { return }
        // Zen (or the watcher) may have started meanwhile, or the page closed.
        guard c.visible, consoleHolder(name) == nil, consoleMayConnect(name), c.own == nil else {
            own.close()
            return
        }
        c.own = own
        own.start(handle: { [weak self] body in
            switch body {
            case .notification, .notificationRemoved: self?.notifications.event(name, body)
            default: self?.consoleEvent(name, body)
            }
        }, ended: { [weak self] in
            if self?.consoles[name]?.own === own { self?.consoles[name]?.own = nil }
        })
        // It holds the channel now: toasts and the clipboard go over it.
        notifications.attach(name, client: own.client)
        c.note("Connected to Windows for this page")
    }

    /// Before sign-in with nothing holding the channel: one short Hello to
    /// tell "the service answers" from "the session agent answers".
    private func probeConsoleAgent(_ name: String, socket: URL) async {
        let c = console(name)
        defer { c.probing = false }
        guard FileManager.default.fileExists(atPath: socket.path(percentEncoded: false)) else { return }
        var options = AgentClient.Options(capabilities: [AgentHandshake.Capability.core, AgentHandshake.Capability.windows])
        options.helloTimeout = .seconds(3)
        guard let client = try? await AgentClient.connect(socket: socket, options: options, connectTimeout: .seconds(1)) else { return }
        if let n = await client.negotiated {
            c.lastAgent = n.capabilities.contains(AgentHandshake.Capability.windows)
                ? .session(build: n.peerBuild) : .service(build: n.peerBuild)
        }
        await client.close()
    }
}
