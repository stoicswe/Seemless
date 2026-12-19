import Foundation
import Observation
import SeemlessKit

/// What the Log/Terminal page talks to Windows over: the client that holds
/// the VM's agent channel (Zen's broker or session, the return watcher, or
/// the page's own connection) and its process feed.
struct ConsoleLink {
    let client: AgentClient
    let processes: GuestProcesses
    var id: ObjectIdentifier { ObjectIdentifier(client) }
}

/// One VM's Log/Terminal page (docs/05 "Log/Terminal page"): the activity
/// log (boot steps, Seemless's own lines, Windows events) and a PowerShell
/// terminal. Kept per VM for the app's life; `AppModel.tickConsoles` feeds
/// it once a second. Everything from the guest is checked in the kit
/// (`GuestEventLog.validate`, `TerminalFilter`) before it gets here.
@MainActor @Observable
final class VMConsole {
    enum ShellState: Equatable {
        /// No terminal possible now (why).
        case unavailable(String)
        /// It can start; it isn't running (why it ended, or nothing yet).
        case off(String)
        case starting
        case ready
        case busy
    }

    let vm: String
    private(set) var log = VMActivityLog()
    /// Severity shown (and everything more severe); saved in page.json.
    private(set) var minimum: LogSeverity
    /// Windows channels asked for; saved in page.json.
    private(set) var channels: [String]
    var follow = true
    var query = ""
    private(set) var screen = TerminalScreen()
    private(set) var shell: ShellState = .unavailable("The VM isn't running.")
    private(set) var prompt = "PS>"
    private(set) var history: [String] = []
    /// Why there are no Windows lines (nil: they come).
    private(set) var windowsNote: String? = "The VM isn't running."

    static let maxHistory = 200

    /// The page is on screen: it may open a connection of its own.
    @ObservationIgnored var visible = false
    /// The page's own connection, when nothing else holds the channel.
    @ObservationIgnored var own: OwnConnection?
    @ObservationIgnored private(set) var boot = BootMonitor()
    @ObservationIgnored private var repeats = GuestEventRepeats()
    @ObservationIgnored private var link: ConsoleLink?
    @ObservationIgnored private var watched: (level: LogSeverity, channels: [String], link: ObjectIdentifier)?
    @ObservationIgnored private var watchRequested = false
    @ObservationIgnored private var guestShell: GuestShell?
    @ObservationIgnored private var shellLink: ObjectIdentifier?
    /// Start PowerShell when it can (first show; Restart).
    @ObservationIgnored private var shellWanted = true
    @ObservationIgnored private var hellos: Task<Void, Never>?
    @ObservationIgnored private var hellosSocket: URL?
    /// Last agent stage seen (kept while no connection is open after sign-in).
    @ObservationIgnored var lastAgent: BootMonitor.Agent = .none
    @ObservationIgnored var probing = false
    @ObservationIgnored var opening = false
    @ObservationIgnored var lastOpen = Date.distantPast
    @ObservationIgnored var lastProbe = Date.distantPast
    @ObservationIgnored var lastKernelProbe = Date.distantPast
    @ObservationIgnored var kernelStarted: Bool?

    init(vm: String, preferences: VMPagePreferences) {
        self.vm = vm
        minimum = preferences.logSeverity
        channels = preferences.logChannels
    }

    var shown: [LogEntry] { log.filtered(minimum: minimum, query: query) }

    // MARK: Boot and host lines

    func update(_ facts: BootMonitor.Facts) {
        if facts.state == .stopped || { if case .crashed = facts.state { return true }; return false }() {
            lastAgent = .none
            kernelStarted = nil
        }
        let lines = boot.update(facts)
        if !lines.isEmpty { log.append(contentsOf: lines) }
    }

    func note(_ text: String, _ severity: LogSeverity = .information) {
        log.append(LogEntry(severity: severity, source: .seemless, text: text))
    }

    // MARK: Connection

    /// The channel holder now (nil: none). Starts the event watch and the
    /// shell on a new one; the old one's shell ended with it.
    func use(_ new: ConsoleLink?, running: Bool, agentAllowed: Bool, socket: URL?) {
        if !running {
            windowsNote = "The VM isn't running."
            shellUnavailable("The VM isn't running.")
        } else if !agentAllowed {
            windowsNote = "The guest agent is off (Settings ▸ Quarantine): no Windows events or terminal."
            shellUnavailable("The guest agent is off (Settings ▸ Quarantine).")
        }
        watchHellos(socket: running ? socket : nil)
        if new?.id != link?.id {
            link = new
            watched = nil
            watchRequested = false
        }
        guard let link, running, agentAllowed else {
            if running, agentAllowed {
                windowsNote = visible ? "Connecting to Windows…" : "Shown while this page is open (or while Zen runs)."
                if guestShell == nil { shellUnavailable("Waiting for Windows…") }
            }
            return
        }
        Task { await self.refresh(link) }
    }

    private func refresh(_ link: ConsoleLink) async {
        let caps = await link.client.negotiated?.capabilities ?? []
        guard self.link?.id == link.id else { return }
        if caps.contains(AgentHandshake.Capability.events) {
            if watched == nil || watched?.level != wantedLevel || watched?.channels != channels || watched?.link != link.id,
               !watchRequested {
                await watch(link)
            }
        } else {
            windowsNote = "The Seemless tools in Windows are older than 0.0.30: no Windows events yet."
        }
        if caps.contains(AgentHandshake.Capability.shell) {
            if guestShell == nil || shellLink != link.id {
                if shellWanted, visible { await startShell(link) } else if guestShell == nil, case .unavailable = shell {
                    shell = .off("")
                }
            }
        } else if guestShell == nil {
            shellUnavailable(caps.contains(AgentHandshake.Capability.windows) || caps.contains(AgentHandshake.Capability.process)
                             ? "The Seemless tools in Windows are older than 0.0.30: no terminal yet."
                             : "Waiting for someone to sign in to Windows…")
        }
    }

    private var wantedLevel: LogSeverity { minimum == .verbose ? .verbose : .information }

    private func watch(_ link: ConsoleLink) async {
        watchRequested = true
        defer { watchRequested = false }
        let level = wantedLevel
        let chans = channels
        let request = GuestEventLog.watchRequest(minimum: level, channels: chans, sinceBoot: true,
                                                 backlog: GuestEventLog.defaultBacklog)
        do {
            try await GuestEventLog.watch({ try await link.client.request($0, timeout: $1) }, request)
            guard self.link?.id == link.id else { return }
            watched = (level, chans, link.id)
            windowsNote = nil
        } catch {
            guard self.link?.id == link.id else { return }
            windowsNote = "Windows events: \(ConsoleText.clean(String(describing: error), maxBytes: 300, lines: false))"
            watched = (level, chans, link.id)   // don't ask again every second; a new connection or Hello does
        }
    }

    /// A fresh Hello (agent restart, sign-in): the agent forgot the watch.
    private func watchHellos(socket: URL?) {
        guard socket != hellosSocket else { return }
        hellos?.cancel()
        hellosSocket = socket
        guard let socket else { hellos = nil; return }
        hellos = Task { [weak self] in
            for await _ in await AgentPresence.shared.hellos(socket: socket) {
                guard let self else { return }
                self.watched = nil
                if let link = self.link { await self.refresh(link) }
            }
        }
    }

    /// From the holder's event loop (`onConsoleEvent`) or the page's own.
    func event(_ body: Seemless_V1_Envelope.OneOf_Body) {
        guard case .guestEvents(let g) = body else { return }
        let batch = GuestEventLog.validate(g)
        let fresh = repeats.fresh(batch.entries)
        if !fresh.isEmpty { log.append(contentsOf: fresh) }
        if batch.dropped > 0 {
            log.append(LogEntry(severity: .warning, source: .seemless, text: "\(batch.dropped) Windows events were not sent (over 200 a second)"))
        }
        if batch.refused > 0 {
            log.append(LogEntry(severity: .warning, source: .seemless, text: "\(batch.refused) Windows events were refused (not valid)"))
        }
    }

    // MARK: Settings

    func setMinimum(_ level: LogSeverity) {
        minimum = level
        if let link { Task { await self.refresh(link) } }
    }

    func setChannel(_ channel: String, on: Bool) {
        var set = Set(channels)
        if on { set.insert(channel) } else { set.remove(channel) }
        if set.isEmpty { return }
        channels = GuestEventLog.channels.filter(set.contains)
        if let link { Task { await self.refresh(link) } }
    }

    func clearLog() { log.clear() }

    // MARK: Terminal

    private func shellUnavailable(_ why: String) {
        guard guestShell == nil else { return }
        if shell != .unavailable(why) { shell = .unavailable(why) }
    }

    private func startShell(_ link: ConsoleLink) async {
        guard guestShell == nil || shellLink != link.id else { return }
        if let old = guestShell { await old.stop() }
        let s = GuestShell(processes: link.processes)
        guestShell = s
        shellLink = link.id
        shellWanted = false
        shell = .starting
        do {
            let events = try await s.start()
            Task { [weak self] in
                for await e in events { self?.shellEvent(e, from: s) }
            }
        } catch {
            guard guestShell === s else { return }
            guestShell = nil
            shellLink = nil
            let why = ConsoleText.clean(String(describing: error), maxBytes: 300, lines: false)
            screen.line("PowerShell didn't start: \(why)", kind: .note)
            shell = .off("PowerShell didn't start.")
        }
    }

    private func shellEvent(_ e: GuestShell.Event, from s: GuestShell) {
        guard guestShell === s else { return }
        switch e {
        case .output(let text, let stderr):
            screen.write(text, kind: stderr ? .error : .output)
        case .prompt(let location):
            prompt = GuestShell.prompt(location)
            shell = .ready
        case .dropped(let bytes):
            screen.line("[\(bytes) bytes of output not sent: over the agent's rate limit]", kind: .note)
        case .ended(let why):
            guestShell = nil
            shellLink = nil
            screen.line(why, kind: .note)
            shell = .off(why)
        }
    }

    /// Runs what the user typed (any text; it goes to PowerShell's input only).
    func run(_ command: String) {
        guard let s = guestShell, shell == .ready else { return }
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, history.last != command {
            history.append(command)
            if history.count > Self.maxHistory { history.removeFirst(history.count - Self.maxHistory) }
        }
        screen.line(command, kind: .command(prompt: prompt))
        shell = .busy
        Task {
            do { try await s.run(command) } catch {
                guard guestShell === s else { return }
                screen.line(ConsoleText.clean(String(describing: error), maxBytes: 300, lines: false), kind: .note)
                shell = .ready
            }
        }
    }

    /// Stop: ends PowerShell (a running command with it); Restart starts a new one.
    func stopShell() {
        guard let s = guestShell else { return }
        Task { await s.stop() }
    }

    func restartShell() {
        shellWanted = true
        if let link { Task { await self.refresh(link) } }
    }

    func clearTerminal() { screen.clear() }

    /// The page closed or the VM stopped: nothing more to show.
    func released() {
        hellos?.cancel()
        hellos = nil
        hellosSocket = nil
    }
}

/// The page's own agent connection, opened while the page shows a running
/// VM that nothing else holds (docs/05: "gives it up before Zen starts").
/// It holds the channel, so the agent link, shutdown, tools updates,
/// notifications and the clipboard go over it meanwhile.
@MainActor
final class OwnConnection {
    static let capabilities = [AgentHandshake.Capability.core, AgentHandshake.Capability.system,
                               AgentHandshake.Capability.windows, AgentHandshake.Capability.notifications,
                               AgentHandshake.Capability.clipboard, AgentHandshake.Capability.process,
                               AgentHandshake.Capability.events, AgentHandshake.Capability.shell]

    let client: AgentClient
    let feed: GuestProcessFeed
    private var loop: Task<Void, Never>?
    private var restarts: Task<Void, Never>?
    private(set) var closed: Task<Void, Never>?

    var link: ConsoleLink { ConsoleLink(client: client, processes: feed.processes) }

    static func open(socket: URL) async throws -> OwnConnection {
        var options = AgentClient.Options(capabilities: capabilities).holding()
        options.helloTimeout = .seconds(4)
        let client = try await AgentClient.connect(socket: socket, options: options, connectTimeout: .seconds(2))
        return OwnConnection(client: client)
    }

    private init(client: AgentClient) {
        self.client = client
        feed = GuestProcessFeed(client: client)
    }

    /// Hands every guest event to `handle` (after the process feed's) until
    /// the connection ends; then `ended`.
    func start(handle: @escaping (Seemless_V1_Envelope.OneOf_Body) -> Void, ended: @escaping () -> Void) {
        let client = client
        let feed = feed
        restarts = Task {
            for await state in client.states {
                if case .peerRestarted = state { feed.agentRestarted() }
            }
        }
        loop = Task { @MainActor in
            for await envelope in client.events {
                guard let body = envelope.body else { continue }
                if feed.feed(body) { continue }
                handle(body)
            }
            feed.end("the connection to Windows ended")
            ended()
        }
    }

    func close() {
        guard closed == nil else { return }
        loop?.cancel()
        restarts?.cancel()
        let client = client
        let feed = feed
        closed = Task {
            feed.end("the page gave the connection to Zen")
            await client.close()
        }
    }
}
