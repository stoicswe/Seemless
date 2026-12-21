import AppKit
import SeemlessKit

/// Zen with one Mac process per Windows program (WP6.8, docs/05 "Per-app
/// host processes"). The main app keeps the VM's agent channel and Zen's
/// QMP input monitor, relays both to a `SeemlessAppHost` process per
/// program (`ZenAgentRelay`, `ZenQMPRelay`), launches and quits those
/// processes (`AppHostPlan`), asks the guest for the display size, and hands
/// over to the desktop window when the last program closes. Each host draws
/// its own windows from its own `DisplayClient`.
@MainActor
final class ZenBroker {
    let vm: String
    private let run: RunPaths
    private let layout: StorageLayout
    private let pointsPerPixel: CGFloat
    /// The VM's monitor resolution and scaling (docs/05 "Monitor resolution").
    private var resolution = DisplayResolution.auto
    private var scaling = DisplayScaling.standard
    /// The VM's keyboard, passed to each per-app host (docs/07 "Keyboard").
    private var keyboard = KeyboardStyle.mac
    private var windowsKey = false
    /// The main app holds the atlas lease (the VM's per-window capture setting).
    private var holdsAtlas = true
    private var developer = DeveloperSettings()
    private let display: DisplayClient
    let agent: AgentClient
    private let qmp: QMPClient
    private let agentRelay: ZenAgentRelay
    private let qmpRelay: ZenQMPRelay
    private let socketDir: URL
    private var model: ZenWindowModel
    private var plan = AppHostPlan()
    private var lastWindowWatch = ZenLastWindowWatch()
    private var lastWindowCheck: Task<Void, Never>?
    private var planCheck: Task<Void, Never>?
    private var awaitingFirstSnapshot = true
    private var tasks: [Task<Void, Never>] = []
    private var observers: [NSObjectProtocol] = []
    private var stopped = false
    private var serial = 0
    private var lastDisplayRequest: (width: Int, height: Int)?
    /// Asks again while Windows ignores the request (it does for a while
    /// after it starts; docs/05 "Monitor resolution").
    private var displaySettle: DisplayStartSize?
    /// The relay's events, validated, for growing the display (WP5.4).
    private var atlas = ZenAtlas()
    private var atlasGrowth = ZenAtlasGrowth()
    /// Game mode (WP7.1): the hosts show it; the broker, which drives the
    /// display size, runs the same decisions on the same events to ask for
    /// the screen's size and back. It doesn't see a host's window leaving
    /// full screen by the user's hand, so the game keeps the screen-sized
    /// display until it leaves full screen itself.
    private var gameMode = ZenGameMode()
    private var gameModeCheck: Task<Void, Never>?
    private let clockStart = ContinuousClock.now
    /// The "User Account Control" window (docs/05 "Elevated windows (UAC)"):
    /// the main app shows it; hosts hold their pictures and input.
    private var securePrompt: ZenSecurePromptWindow?
    /// Its input, in order, into the VM's input lease.
    private enum PromptInput { case events([GuestInputEvent]), releaseAll }
    private var promptInput: AsyncStream<PromptInput>.Continuation?

    private struct Host {
        var identity: AppHostIdentity
        var agentPort: ZenAgentRelay.PortID
        var qmpPort: ZenQMPRelay.PortID
        var app: NSRunningApplication?
    }
    private var hosts: [String: Host] = [:]
    /// Programs known to be games: their hosts get the games category, so
    /// macOS Game Mode turns on in full screen (`AppHostGames`).
    private lazy var games = AppHostGames.load(vm: vm, layout: layout)
    /// Whether `pid` is one of this VM's per-app hosts (the clipboard bridge's "frontmost VM").
    func hostsProcess(_ pid: pid_t) -> Bool { hosts.values.contains { $0.app?.processIdentifier == pid } }
    /// Launches in progress, so a quick quit/relaunch doesn't double up.
    private var launching: Set<String> = []

    /// Called once when Zen ends by itself (agent gone or silent, VM
    /// stopped), with the reason to show (nil: nothing to report); not after `stop()`.
    var onEnd: ((ZenBroker, String?) -> Void)?
    /// Called once, instead of `onEnd`, when the guest closed its last app window.
    var onLastWindowClosed: ((ZenBroker) -> Void)?
    /// process.v1 events of the VM's agent connection, for the FineWine
    /// runner (WP6.9).
    let processFeed: GuestProcessFeed
    /// While true, closing the last window does not hand over to the desktop
    /// window (a FineWine launch still runs, or the runner started the VM).
    var keepWhenEmpty: (() -> Bool)?
    /// Toast events for the app's notification bridge (notifications.v1).
    var onNotificationEvent: ((Seemless_V1_Envelope.OneOf_Body) -> Void)?
    /// Windows events for the Log/Terminal page (events.v1).
    var onConsoleEvent: ((Seemless_V1_Envelope.OneOf_Body) -> Void)?
    /// A host clicked (true) or dismissed (false) a toast it posted.
    var onHostNotificationAction: ((UInt64, Bool) -> Void)?
    /// Finishes once `stop()` has closed the QMP input connection.
    private(set) var closed: Task<Void, Never>?

    /// `atlas`: the VM's per-window capture setting (`DisplayPreferences.zenAtlas`).
    /// `developer`: the app's developer settings, passed on to each host.
    static func start(vm: String, run: RunPaths, agentSocket: URL, input qmp: QMPClient, pointsPerPixel: CGFloat,
                      layout: StorageLayout, atlas: Bool, developer: DeveloperSettings,
                      resolution: DisplayResolution = .auto, scaling: DisplayScaling = .standard,
                      keyboard: KeyboardStyle = .mac, windowsKey: Bool = false) async throws -> ZenBroker {
        let display = try DisplayClient(run: run)
        var size: (width: Int, height: Int)?
        for _ in 0..<50 {
            if let f = display.latestFrame() { size = (f.width, f.height); break }
            if let sc = display.scanout(), sc.width > 0, sc.height > 0 { size = (sc.width, sc.height); break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let size else { display.close(); throw ZenSession.StartError.noFrame }
        // `qmp`: a guest input lease (VMManager.guestInput); the host relay
        // forwards into it, so hosts reach QEMU only through the VM's owner.
        let agent: AgentClient
        do {
            agent = try await AgentClient.connect(
                socket: agentSocket,
                options: AgentClient.Options(capabilities: ZenSession.capabilities).holding(),
                connectTimeout: .seconds(3))
        } catch {
            await qmp.close()
            display.close()
            throw error
        }
        let dir = AppHostSockets.directory(layout: layout)
        do { try AppHostSockets.prepare(dir) } catch {
            await qmp.close(); await agent.close(); display.close()
            throw error
        }
        let broker = ZenBroker(vm: vm, run: run, layout: layout, pointsPerPixel: pointsPerPixel, display: display,
                               agent: agent, qmp: qmp, socketDir: dir, size: size)
        broker.holdsAtlas = atlas
        broker.developer = developer
        broker.resolution = resolution
        broker.scaling = scaling
        broker.keyboard = keyboard
        broker.windowsKey = windowsKey
        await broker.agentRelay.start()
        broker.begin()
        return broker
    }

    private init(vm: String, run: RunPaths, layout: StorageLayout, pointsPerPixel: CGFloat, display: DisplayClient,
                 agent: AgentClient, qmp: QMPClient, socketDir: URL, size: (width: Int, height: Int)) {
        self.vm = vm
        self.run = run
        self.layout = layout
        self.pointsPerPixel = pointsPerPixel
        self.display = display
        self.agent = agent
        self.processFeed = GuestProcessFeed(client: agent)
        self.qmp = qmp
        self.socketDir = socketDir
        agentRelay = ZenAgentRelay(upstream: agent)
        qmpRelay = ZenQMPRelay(upstream: qmp)
        model = ZenWindowModel(bounds: GuestRect(x: 0, y: 0, width: size.width, height: size.height))
    }

    private func begin() {
        requestDisplaySize()
        startSecurePrompt()
        let relay = agentRelay
        tasks.append(Task { [weak self] in
            for await e in relay.events {
                guard let body = e.body else { continue }
                self?.handle(body)
            }
            self?.end("The connection to the Windows agent closed.")
        })
        tasks.append(Task { [weak self] in
            for await action in relay.notificationActions { self?.onHostNotificationAction?(action.id, action.activated) }
        })
        tasks.append(Task { [weak self] in
            for await state in relay.states {
                switch state {
                case .unresponsive: self?.end("The Windows agent stopped responding.")
                case .peerRestarted:
                    self?.processFeed.agentRestarted()
                    self?.securePrompt?.reset()
                    self?.atlas.reset()
                    self?.lastWindowWatch.reset()
                    self?.lastWindowCheck?.cancel()
                default: break
                }
            }
        })
        // The main app holds the atlas lease; the hosts read the AtlasFrames
        // the relay forwards (tier 1, WP5.4).
        if holdsAtlas {
            let agent = agent, vm = vm
            tasks.append(Task { [weak self] in await ZenSession.holdAtlasLease(agent, vm: vm) { self?.stopped ?? true } })
        }
        // ...and keeps Windows' pointer hidden, atlas on or off (docs/05 "Pointer").
        do {
            let agent = agent, vm = vm
            tasks.append(Task { [weak self] in await ZenSession.holdPointerLease(agent, vm: vm) { self?.stopped ?? true } })
        }
        let qmp = qmp
        tasks.append(Task { [weak self] in
            for await _ in qmp.events {}
            self?.end(nil)          // the VM stopped
        })
        tasks.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.checkDisplaySize()
                self.checkDisplaySettle()
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.requestDisplaySize() }
        })
        observers.append(NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated { if let pid { self?.hostTerminated(pid: pid) } }
        })
    }

    /// The app is stopping the VM (quit, Stop VM): no prompt window for
    /// Windows' shutdown screen.
    func guestStopping() { securePrompt?.guestStopping() }

    private func startSecurePrompt() {
        guard let renderer = ZenRenderer(display: display) else {
            NSLog("Zen %@: no Metal renderer for the User Account Control window", vm)
            return
        }
        let (stream, cont) = AsyncStream.makeStream(of: PromptInput.self, bufferingPolicy: .unbounded)
        promptInput = cont
        let input = GuestInput(qmp: qmp)
        tasks.append(Task.detached {
            for await op in stream {
                switch op {
                case .events(let e): await input.send(e)
                case .releaseAll: await input.releaseAll()
                }
            }
        })
        let ppp = pointsPerPixel
        securePrompt = ZenSecurePromptWindow(
            vm: vm, display: display, renderer: renderer,
            geometry: { [weak self] in
                let b = self?.model.bounds ?? GuestRect(x: 0, y: 0, width: 0, height: 0)
                return ZenGeometry(guestWidth: b.width, guestHeight: b.height, topLeft: ZenSession.guestTopLeft(), pointsPerPixel: ppp)
            },
            send: { cont.yield(.events($0)) }, releaseAll: { cont.yield(.releaseAll) })
    }

    private var now: Double {
        let d = ContinuousClock.now - clockStart
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    // MARK: Window feed

    private func handle(_ body: Seemless_V1_Envelope.OneOf_Body) {
        guard !stopped else { return }
        if processFeed.feed(body) { return }
        switch body {
        case .notification, .notificationRemoved:
            onNotificationEvent?(body)
            return
        case .guestEvents:
            onConsoleEvent?(body)
            return
        case .sessionState(let s):
            securePrompt?.sessionState(s)
            return
        default: break
        }
        _ = model.apply(body)
        switch body {
        case .windowSnapshot:
            gameActions(gameMode.snapshot(now: now))
        case .windowRemoved(let r):
            gameActions(gameMode.windowRemoved(id: r.id, now: now))
        case .windowUpdated(let u) where u.changed.contains(.rect):
            gameActions(gameMode.windowResized(id: u.window.id, now: now))
        case .windowAdded, .windowUpdated: break
        case .fullscreenState(let f):
            let id = model.windows[f.id] != nil ? f.id : 0
            gameActions(gameMode.fullscreenChanged(id: id, exclusive: f.exclusive, inFront: f.inFront, now: now))
            return
        case .foregroundChanged(let f):
            gameActions(gameMode.foregroundChanged(id: f.id, now: now))
            return
        case .atlasFrame(let f):
            // Hosts draw; the broker only grows the display when windows don't fit.
            if (try? atlas.apply(f)) != nil, !gameMode.isActive {
                if atlasGrowth.update(atlas, base: baseDisplay().size) { requestDisplaySize() }
            }
            return
        default: return
        }
        updatePlan()
        if case .windowSnapshot = body, awaitingFirstSnapshot {
            awaitingFirstSnapshot = false
            scheduleLastWindowCheck(lastWindowWatch.firstSnapshot(hasOpenWindows: model.hasOpenAppWindows, now: now))
            return
        }
        scheduleLastWindowCheck(lastWindowWatch.update(hasOpenWindows: model.hasOpenAppWindows, now: now))
    }

    /// Checks again whether the last window has gone (after `keepWhenEmpty`
    /// stopped holding Zen open).
    func recheckLastWindow() {
        guard !stopped else { return }
        if !model.hasOpenAppWindows, lastWindowWatch.emptySince != nil {
            scheduleLastWindowCheck(.checkAfter(0.1))       // empty long enough already
        } else {
            scheduleLastWindowCheck(lastWindowWatch.update(hasOpenWindows: model.hasOpenAppWindows, now: now))
        }
    }

    private func scheduleLastWindowCheck(_ action: ZenLastWindowWatch.Action) {
        guard case .checkAfter(let delay) = action else { return }
        lastWindowCheck?.cancel()
        lastWindowCheck = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self, !self.stopped,
                  self.lastWindowWatch.shouldSwitch(hasOpenWindows: self.model.hasOpenAppWindows, now: self.now),
                  self.keepWhenEmpty?() != true
            else { return }
            self.stop()
            self.onLastWindowClosed?(self)
        }
    }

    private func updatePlan() {
        guard !stopped else { return }
        let open = AppHostPlan.openApps(model.windows, order: model.order)
        for action in plan.update(openApps: open.keys, frontApp: open.front, now: now) {
            switch action {
            case .launch(let key, let activate): launch(key, activate: activate)
            case .quit(let key): quit(key)
            case .checkAfter(let delay):
                planCheck?.cancel()
                planCheck = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    self?.updatePlan()
                }
            }
        }
    }

    // MARK: Hosts

    private func launch(_ key: String, activate: Bool) {
        guard !launching.contains(key), hosts[key] == nil else { return }
        launching.insert(key)
        let identity = AppHostIdentity(vm: vm, appKey: key)
        serial += 1
        let agentSocket = AppHostSockets.agent(socketDir, identity: identity, serial: serial)
        let qmpSocket = AppHostSockets.qmp(socketDir, identity: identity, serial: serial)
        let layout = layout
        Task {
            defer { launching.remove(key) }
            do {
                guard let exe = Bundle.main.executableURL else { throw AppHostError.badLaunch("no executable") }
                await prefetchIcon(identity)
                // Decided as late as possible: the agent's FullscreenState
                // follows the window's WindowAdded.
                let game = games.isGame(key, fullscreenWindow: gameMode.fullscreen != 0 ? model.windows[gameMode.fullscreen] : nil)
                if game { NSLog("Zen %@: %@ starts as a game (Game Mode in full screen)", vm, identity.displayName) }
                // Writing and signing touch the disk (codesign runs ~0.1 s): off the main actor.
                let bundle = try await Task.detached {
                    let r = try AppHostBundle.ensure(identity, executable: exe, layout: layout, game: game)
                    if r.changed { try AppHostBundle.sign(r.url) }
                    return r.url
                }.value
                guard !stopped, plan.running.contains(key) else { return }
                let agentPort = try await agentRelay.openPort(socket: agentSocket, appKey: key)
                let qmpPort: ZenQMPRelay.PortID
                do { qmpPort = try await qmpRelay.openPort(socket: qmpSocket) } catch {
                    await agentRelay.closePort(agentPort); throw error
                }
                hosts[key] = Host(identity: identity, agentPort: agentPort, qmpPort: qmpPort)
                let args = AppHostLaunch(vm: vm, appKey: key, runDirectory: run.directory.path(percentEncoded: false),
                                         agentSocket: agentSocket.path(percentEncoded: false),
                                         qmpSocket: qmpSocket.path(percentEncoded: false),
                                         pointsPerPixel: Double(pointsPerPixel), activate: activate, parentPID: getpid(),
                                         zenStats: developer.zenStats, minimizeTest: developer.minimizeTestDelay,
                                         zenBenchOut: ZenDiagnostics.benchOut?.path(percentEncoded: false),
                                         keyboard: keyboard, windowsKey: windowsKey)
                let config = NSWorkspace.OpenConfiguration()
                config.arguments = args.arguments
                config.createsNewApplicationInstance = true
                config.activates = activate
                config.addsToRecentItems = false
                // Developer settings reach the hosts in `args`, never through the environment (D17).
                let app = try await NSWorkspace.shared.openApplication(at: bundle, configuration: config)
                if hosts[key] != nil {
                    hosts[key]?.app = app
                    // Only this process may use the host's input socket
                    // (docs/spikes/real-input-only.md §4).
                    await qmpRelay.authorize(qmpPort, pid: app.processIdentifier)
                } else { app.terminate() }
                NSLog("Zen %@: launched %@ (pid %d) for %@", vm, identity.displayName, app.processIdentifier, key)
            } catch {
                NSLog("Zen %@: couldn't launch the app host for %@: %@", vm, key, String(describing: error))
                closePorts(key)
                plan.hostExited(key, now: now)
                updatePlan()
            }
        }
    }

    /// The program's icon into the bundle's icon cache before its first
    /// launch (WP6.8b), so the bundle, its Dock tile and Cmd-Tab show the
    /// real icon from the start instead of the placeholder. Hosts fetch it
    /// again at launch (the agent caches it) and refresh the cache.
    private func prefetchIcon(_ identity: AppHostIdentity) async {
        let cache = AppHostBundle.iconCache(identity, layout: layout)
        guard !FileManager.default.fileExists(atPath: cache.path(percentEncoded: false)),
              let iconID = model.windows.values.first(where: { $0.appKey == identity.appKey && $0.iconID != 0 })?.iconID
        else { return }
        do {
            let reply = try await agent.request(.getIcon(.with { $0.iconID = iconID; $0.size = AppHostIcon.requestSize }),
                                                timeout: .seconds(4))
            guard case .iconImage(let icon) = reply.body, icon.iconID == iconID else { return }
            let png = icon.png
            try FileManager.default.createDirectory(at: cache.deletingLastPathComponent(), withIntermediateDirectories: true)
            try await Task.detached { _ = try AppHostIcon.save(png: png, to: cache) }.value
        } catch {
            NSLog("Zen %@: no icon for %@: %@", vm, identity.displayName, String(describing: error))
        }
    }

    /// The program has no windows left: closing its relay connections ends
    /// the host's session, and it quits by itself (terminated if it hangs).
    private func quit(_ key: String) {
        guard let host = hosts[key] else { return }
        closePorts(key)
        let app = host.app
        Task {
            try? await Task.sleep(for: .seconds(3))
            if let app, !app.isTerminated { app.forceTerminate() }
        }
    }

    private func closePorts(_ key: String) {
        guard let host = hosts.removeValue(forKey: key) else { return }
        let agentRelay = agentRelay, qmpRelay = qmpRelay
        Task {
            await agentRelay.closePort(host.agentPort)
            await qmpRelay.closePort(host.qmpPort)
        }
    }

    private func hostTerminated(pid: pid_t) {
        guard let (key, _) = hosts.first(where: { $0.value.app?.processIdentifier == pid }) else { return }
        NSLog("Zen %@: the app host for %@ exited", vm, key)
        closePorts(key)
        plan.hostExited(key, now: now)
        updatePlan()
    }

    // MARK: Notifications

    /// Gives a validated toast to its program's host, which posts it as its
    /// own. False when that program has no running host.
    func deliverNotification(_ n: Seemless_V1_Notification, programKey: String) async -> Bool {
        guard !stopped, hosts.keys.contains(where: { $0.caseInsensitiveCompare(programKey) == .orderedSame }) else { return false }
        return await agentRelay.deliver(n, toAppKey: programKey)
    }

    func withdrawNotification(_ id: UInt64) async {
        await agentRelay.withdraw(id)
    }

    /// Brings a program's host app forward (a notification Seemless posted
    /// was clicked). False when it has none.
    @discardableResult
    func activateHost(programKey: String) -> Bool {
        guard let host = hosts.first(where: { $0.key.caseInsensitiveCompare(programKey) == .orderedSame })?.value,
              let app = host.app else { return false }
        return app.activate()
    }

    // MARK: Display size (as single-process Zen does)

    /// Polled with the display size: asks again while Windows ignores the
    /// last request (`DisplayStartSize`); never during game mode.
    private func checkDisplaySettle() {
        guard var settle = displaySettle else { return }
        guard !gameMode.isActive else { displaySettle = nil; return }
        guard let sc = display.scanout() else { return }
        if settle.observe(frameSource: display.latestFrame()?.source, width: sc.width, height: sc.height,
                          generation: sc.generation, now: now) {
            let r = settle.request
            NSLog("Zen %@: Windows is at %dx%d; asking for %dx%d again", vm, sc.width, sc.height, r.width, r.height)
            try? display.requestSize(width: r.width, height: r.height, widthMM: r.widthMM, heightMM: r.heightMM)
        }
        displaySettle = settle.done ? nil : settle
    }

    private func checkDisplaySize() {
        guard !stopped, let s = display.scanout(), s.width > 0, s.height > 0,
              s.width != model.bounds.width || s.height != model.bounds.height else { return }
        if gameMode.isActive { NSLog("Zen %@: guest display %dx%d -> %dx%d (game mode)", vm, model.bounds.width, model.bounds.height, s.width, s.height) }
        _ = model.setBounds(GuestRect(x: 0, y: 0, width: s.width, height: s.height))
        securePrompt?.displayChanged()
        updatePlan()
    }

    private func gameActions(_ actions: [ZenGameMode.Action]) {
        for action in actions {
            switch action {
            case .checkAfter(let delay):
                gameModeCheck?.cancel()
                gameModeCheck = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self, !self.stopped else { return }
                    self.gameActions(self.gameMode.tick(now: self.now))
                }
            case .enter(let id, let resize):
                NSLog("Zen %@: game mode for window %llu%@", vm, id, resize ? ": asking for the screen's size" : "")
                if resize { requestDisplaySize() }
                // Its host starts as a game from now on. A running host keeps
                // its category (macOS read it at launch; re-signing a running
                // bundle is not safe): the next launch has it.
                if let key = model.windows[id]?.appKey, games.insert(key) {
                    NSLog("Zen %@: %@ recorded as a game", vm, AppHostIdentity.displayName(forAppKey: key))
                    do { try games.save(vm: vm, layout: layout) } catch {
                        NSLog("Zen %@: couldn't save the games list: %@", vm, String(describing: error))
                    }
                }
            case .leave(let id, let restore):
                NSLog("Zen %@: game mode ends for window %llu", vm, id)
                if restore { requestDisplaySize() }
            case .restoreDisplay:
                NSLog("Zen %@: the game left full screen after the user did: display back", vm)
                requestDisplaySize()
            }
        }
    }

    /// The display wanted before atlas growth: the VM's resolution (auto:
    /// the built-in display's size at the VM's scaling).
    private func baseDisplay() -> GuestDisplayTarget {
        let area = NSScreen.screens.first?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        return ZenGeometry.baseDisplay(resolution: resolution, scaling: scaling, displays: HostDisplay.current(),
                                       usableArea: area, pointsPerPixel: pointsPerPixel)
    }

    /// VM Settings ▸ Display changed the resolution while Zen runs.
    func setResolution(_ r: DisplayResolution) {
        guard r != resolution else { return }
        resolution = r
        requestDisplaySize()
    }

    private func requestDisplaySize() {
        guard !stopped, let screen = NSScreen.screens.first else { return }
        let base = baseDisplay()
        var size = atlasGrowth.size(base: base.size)
        var mm = size == base.size ? (width: base.widthMM, height: base.heightMM) : (width: 0, height: 0)
        if gameMode.isActive {
            // Never fight a game's own mode change (WP7.1).
            guard gameMode.resized else { return }
            // Not when the driver ignored the last request (as ZenSession).
            if let last = lastDisplayRequest, last != (model.bounds.width, model.bounds.height) {
                NSLog("Zen %@: the guest kept %dx%d after asking for %dx%d: no game resize", vm, model.bounds.width, model.bounds.height, last.width, last.height)
                return
            }
            size = GuestDisplayTarget.gameSize(resolution, screen: screen.fullScreenArea, pointsPerPixel: pointsPerPixel)
            mm = (0, 0)
            NSLog("Zen %@: asking for a %dx%d display for the game (now %dx%d)", vm, size.width, size.height, model.bounds.width, model.bounds.height)
        }
        if let last = lastDisplayRequest, last == size { return }
        lastDisplayRequest = size
        if mm == (0, 0), let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            let content = CGSize(width: CGFloat(size.width) * pointsPerPixel, height: CGFloat(size.height) * pointsPerPixel)
            mm = DisplayResize.physicalSize(forContent: content, screenPoints: screen.frame.size, screenMillimetres: CGDisplayScreenSize(id))
        }
        displaySettle = gameMode.isActive ? nil
            : DisplayStartSize(target: GuestDisplayTarget(width: size.width, height: size.height, widthMM: mm.width, heightMM: mm.height),
                               askedAt: display.scanout()?.generation ?? 0, now: now)
        do {
            try display.requestSize(width: size.width, height: size.height, widthMM: mm.width, heightMM: mm.height)
            NSLog("Zen %@: asked the guest for a %dx%d display (resolution %@, now %dx%d)", vm, size.width, size.height,
                  resolution.description, model.bounds.width, model.bounds.height)
        } catch {
            NSLog("Zen %@: display size request failed: %@", vm, String(describing: error))
        }
    }

    // MARK: Ending

    /// Ends Zen: every host's relay connection closes, so every host quits.
    func stop() {
        guard !stopped else { return }
        stopped = true
        processFeed.end("Zen mode ended")
        for o in observers {
            NotificationCenter.default.removeObserver(o)
            NSWorkspace.shared.notificationCenter.removeObserver(o)
        }
        observers.removeAll()
        lastWindowCheck?.cancel()
        planCheck?.cancel()
        gameModeCheck?.cancel()
        securePrompt?.stop()
        promptInput?.finish()
        for t in tasks { t.cancel() }
        let apps = hosts.values.compactMap(\.app)
        hosts.removeAll()
        let agentRelay = agentRelay, qmpRelay = qmpRelay, agent = agent, qmp = qmp
        // Relay sockets are unlinked as their ports close; the directory is
        // shared with other VMs' brokers and stays.
        closed = Task {
            await ZenSession.releaseAtlas(agent)     // before the desktop window shows the scanout
            await ZenPointerLease.release(agent)     // desktop mode shows Windows' pointer
            await qmpRelay.stop()
            await agentRelay.stop()
            await qmp.close()
            await agent.close()
        }
        Task {
            try? await Task.sleep(for: .seconds(3))
            for app in apps where !app.isTerminated { app.forceTerminate() }
        }
        display.close()
    }

    private func end(_ reason: String?) {
        guard !stopped else { return }
        stop()
        onEnd?(self, reason)
    }
}
