import AppKit
import Carbon.HIToolbox
import SeemlessKit

/// One VM in Zen mode (docs/05, step Z1): the agent's window list becomes
/// chrome-less Mac windows, each showing its crop of scanout 0 (tier 2),
/// with pointer and keys sent to the guest over QMP.
///
/// Z1 limits (docs/05 "Readiness and build order"): overlapping guest
/// windows bleed into each other's crops until the atlas (Z4); focus,
/// cursor shapes and the clipboard need the real agent (Z3, Z3b).
@MainActor
final class ZenSession: NSObject, ZenInputSink, ZenWindowBehavior, NSWindowDelegate {
    let vm: String
    private let display: DisplayClient
    let agent: AgentClient
    private let qmp: QMPClient
    private let input: GuestInput
    private let renderer: ZenRenderer
    private var model: ZenWindowModel
    private var geometry: ZenGeometry
    private var windows: [UInt64: ZenWindow] = [:]
    private var tasks: [Task<Void, Never>] = []
    private var observers: [NSObjectProtocol] = []
    /// Input in order. Releasing held keys goes through the same queue, so it
    /// can never overtake a key-down that is still waiting to be sent.
    /// Focus changes go through it too (docs/05 "Input model", WP5.3):
    /// `activate` (Mac key window → guest foreground, awaited), `press` (a
    /// mouse-down: activates its window first unless it is already the guest
    /// foreground, and is dropped if Windows refuses, so it can never click
    /// another window), `release` (dropped with its press), `deactivate` (a
    /// Mac app took focus) and `foreground` (the agent's `ForegroundChanged`).
    private enum InputOp {
        case events([GuestInputEvent]), releaseAll
        case activate(UInt64)
        /// `button` is a QEMU button name, or `key:<qcode>` for a key.
        case press(UInt64, button: String, events: [GuestInputEvent], transient: Bool = false)
        case release(button: String, events: [GuestInputEvent])
        case deactivate
        case foreground(UInt64)
        case syncModifiers(UInt)
    }
    /// The guest pointer's shape (`CursorShape`), shown as the Mac cursor.
    private var cursor = ZenCursor.arrow
    /// The window last clicked: where keys go when no Zen window is key.
    private weak var lastPressed: ZenWindow?
    private let sendInput: AsyncStream<InputOp>.Continuation
    /// Called once when the session ends by itself (agent gone or silent, VM
    /// stopped), with the reason to show (nil: nothing to report); not after `stop()`.
    var onEnd: ((ZenSession, String?) -> Void)?
    /// Called once, instead of `onEnd`, when the guest closed its last app
    /// window: the app shows the whole desktop instead (docs/05 "Mode transitions").
    var onLastWindowClosed: ((ZenSession) -> Void)?
    /// process.v1 events of this connection, for the FineWine runner (WP6.9).
    private(set) var processFeed: GuestProcessFeed!
    /// While true, closing the last window does not hand over to the desktop
    /// window (a FineWine launch still runs, or the runner started the VM).
    var keepWhenEmpty: (() -> Bool)?
    /// Toast events (`Notification`, `NotificationRemoved`, notifications.v1)
    /// for the app's notification bridge, or a host's poster.
    var onNotificationEvent: ((Seemless_V1_Envelope.OneOf_Body) -> Void)?
    /// Windows events for the Log/Terminal page (events.v1).
    var onConsoleEvent: ((Seemless_V1_Envelope.OneOf_Body) -> Void)?
    private var lastWindowWatch = ZenLastWindowWatch()
    private var lastWindowCheck: Task<Void, Never>?
    /// Finishes once `stop()` has closed the QMP input connection, so the
    /// desktop window can take `input.sock` over.
    private(set) var closed: Task<Void, Never>?
    private var stopped = false
    /// Mac keys to guest keys (docs/07 "Keyboard"), as in the desktop window.
    private var translator = KeyboardTranslator()
    /// AppKit delivers no key-up to the window while Command is held.
    private var keyUpMonitor: Any?
    /// Last hover hit test per window: the guest point it was taken at and
    /// the answer. A mouse-down uses it synchronously (docs/05, host-driven move).
    private var lastHit: [UInt64: (point: CGPoint, area: ZenHitArea)] = [:]
    /// Paces hover hit tests per window (docs/testing/seamless.md: 1,500 a minute unthrottled).
    private var hoverThrottle: [UInt64: HoverHitTestThrottle] = [:]
    private var hoverRetry: [UInt64: Task<Void, Never>] = [:]
    private var lastHover: [UInt64: CGPoint] = [:]
    private let clock = ContinuousClock()
    private let clockStart = ContinuousClock.now
    /// False once the agent cannot hit-test: clicks then all go to the guest.
    private var hitTestSupported = true
    /// Pending "tell the guest where the window is now", debounced while moving.
    private var pendingMoves: [UInt64: Task<Void, Never>] = [:]
    private var scrollAccumulator = ScrollAccumulator()
    private var resizePacer: [UInt64: LiveResizePacer] = [:]
    /// The last `SetWindowRect` per window, to learn app minimum sizes.
    private var lastSizeRequest: [UInt64: GuestRect] = [:]
    private var lastDisplayRequest: (width: Int, height: Int)?
    /// Asks again while Windows ignores the request (it does for a while
    /// after it starts; docs/05 "Monitor resolution").
    private var displaySettle: DisplayStartSize?
    private var focusOnFirstWindow = true
    private(set) var options: Options
    /// The guest z-order as far as the host knows it, for tier 2 only: a
    /// desktop crop is right only while nothing covers the window there.
    private var stack = ZenGuestStack()
    /// Tier 1 (WP5.4): where each window is in the atlas overlay.
    private var atlas = ZenAtlas()
    /// Zen bench samples (`--zen-bench-out`), or nil.
    private let bench = ZenDiagnostics.benchOut.flatMap { ZenBenchRecorder(folder: $0) }
    /// A taller guest display when the atlas drops windows.
    private var atlasGrowth = ZenAtlasGrowth()
    /// Game mode (WP7.1): when a full-screen game's window goes full screen.
    private var gameMode = ZenGameMode()
    private var gameModeCheck: Task<Void, Never>?
    /// Windows' secure desktop (UAC, docs/05 "Elevated windows"): while it
    /// is up, program windows keep their last picture and get no input.
    private var secureDesktop = ZenSecurePromptTracker()
    /// The "User Account Control" window: single-process Zen only (with
    /// per-app hosts the main app's `ZenBroker` shows it).
    private var securePrompt: ZenSecurePromptWindow?

    /// The window became key on the Mac: make it the guest's foreground
    /// window too, so keys and clicks reach it and its crop shows it.
    private func activateInGuest(_ window: ZenWindow) {
        guard !stopped, model.mirrored.contains(where: { $0.id == window.guestID }) else { return }
        stack.raise(window.guestID)
        sendInput.yield(.syncModifiers(UInt(CGEventSource.flagsState(.combinedSessionState).rawValue)))
        sendInput.yield(.activate(window.guestID))
    }

    /// Focus left Zen for a window that is not a Zen window (another app,
    /// or Seemless's own main window): keys held in the guest are released
    /// and the guest foreground moves to the agent's hidden window, so
    /// Windows apps draw themselves inactive (docs/05 "Input model" 4).
    private func focusLeftZen() {
        guard !stopped else { return }
        translator.reset()
        sendInput.yield(.releaseAll)
        sendInput.yield(.deactivate)
    }

    /// Guest rectangles of windows on screen, for `ZenGuestStack.isCovered`.
    private var shownRects: [UInt64: GuestRect] {
        var r: [UInt64: GuestRect] = [:]
        for info in model.mirrored where info.state != .minimized { r[info.id] = info.rect }
        return r
    }
    private var awaitingFirstSnapshot = true

    /// Makes the front-most open (shown, not minimised) Zen window key and
    /// the app active. False when there is none.
    @discardableResult
    private func focusTopWindow() -> Bool {
        let open = NSApp.orderedWindows.compactMap { $0 as? ZenWindow }
            .filter { windows[$0.guestID] === $0 && $0.isVisible && !$0.isMiniaturized }
        guard let top = open.first ?? windows.values.first(where: { $0.isVisible && !$0.isMiniaturized }) else { return false }
        NSApp.activate()
        top.makeKeyAndOrderFront(nil)
        return true
    }
    /// Counters for diagnostics and tests (Settings ▸ Developer ▸ Zen diagnostics logs them).
    private(set) var hitTestsSent = 0
    private(set) var setWindowRectsSent = 0
    private(set) var framesSeen = 0

    enum StartError: Error, CustomStringConvertible {
        case noMetal, noFrame, noInput
        var description: String {
            switch self {
            case .noMetal: "Metal is not available"
            case .noInput: "no keyboard and mouse connection to the VM"
            case .noFrame: "the VM's display is not exported. Start it with “Start without Window” (exported display)."
            }
        }
    }

    /// How a session runs. The defaults are single-process Zen; a per-app
    /// host process (WP6.8, docs/05 "Per-app host processes") shows one
    /// program's windows, talks to the guest through the main app's relays
    /// and leaves the display size and the desktop handover to the main app.
    struct Options {
        /// Only windows of this `app_key` become Mac windows. The model still
        /// holds every window (the guest stack needs them).
        var showOnly: String?
        /// Guest input from `VMManager.guestInput` (single-process Zen); the
        /// session closes it when it ends.
        var input: QMPClient?
        /// A per-app host's input socket (the broker's relay, which serves
        /// only this host process).
        var qmpSocket: URL?
        /// Ask the guest for a display the size of the Mac screen.
        var drivesDisplaySize = true
        /// Activate the app on the first window shown.
        var activateOnFirstWindow = true
        /// Hand over to the desktop window when the last program closes.
        var handsOver: Bool { showOnly == nil }
        /// Hold the agent's atlas lease (atlas.v1). The main app does; a
        /// per-app host reads the `AtlasFrame`s its relay forwards.
        /// The VM's Zen setting "Use per-window capture" (`DisplayPreferences.zenAtlas`)
        /// off turns tier 1 off (tier 2 crops only).
        var atlas = true
        var holdsAtlas: Bool { showOnly == nil && atlas }
        /// Keep Windows' pointer hidden (`ZenPointerLease`, docs/05
        /// "Pointer"), atlas on or off. The main app does; per-app hosts
        /// may not (their relay refuses `SetPointerHidden`).
        var hidesGuestPointer: Bool { showOnly == nil }
        /// The VM's monitor resolution and scaling (`DisplayPreferences`;
        /// auto: the built-in display, docs/05 "Monitor resolution").
        var resolution = DisplayResolution.auto
        var scaling = DisplayScaling.standard
        /// The VM's keyboard (`DisplayPreferences.keyboard`, `.windowsKey`;
        /// docs/07 "Keyboard"): Mac style by default, ⌘ shortcuts as Ctrl,
        /// and a lone ⌘ tap sends nothing.
        var keyboard = KeyboardStyle.mac
        var windowsKey = false
    }
    /// What the session asks the agent for.
    nonisolated static let capabilities = [AgentHandshake.Capability.core, AgentHandshake.Capability.windows,
                                           AgentHandshake.Capability.atlas, AgentHandshake.Capability.notifications,
                                           AgentHandshake.Capability.process, AgentHandshake.Capability.channel, AgentHandshake.Capability.gameDisk,
                                           // system.v1: Shutdown over Zen's held connection (quit, Stop).
                                           AgentHandshake.Capability.system,
                                           // The Log/Terminal page over Zen's connection (docs/05).
                                           AgentHandshake.Capability.events, AgentHandshake.Capability.shell]

    /// Connects to a running VM. `agentSocket` is the VM's agent channel, or
    /// a `seemlessctl mock-agent` socket while the Windows agent does not exist.
    static func start(vm: String, run: RunPaths, agentSocket: URL, pointsPerPixel: CGFloat,
                      options: Options = Options()) async throws -> ZenSession {
        let display = try DisplayClient(run: run)
        // The display size comes with the surface ring QEMU announces on
        // connect. A still guest screen sends no frame until something
        // changes, so do not wait for one (testing: 6-15 s on a still desktop).
        var size: (width: Int, height: Int)?
        for _ in 0..<50 {
            if let f = display.latestFrame() { size = (f.width, f.height); break }
            if let sc = display.scanout(), sc.width > 0, sc.height > 0 { size = (sc.width, sc.height); break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        guard let size else {
            display.close()
            throw StartError.noFrame
        }
        guard let renderer = ZenRenderer(display: display) else { display.close(); throw StartError.noMetal }
        // Guest input goes only through the VM owner's input channel
        // (docs/spikes/real-input-only.md §4): a lease, or a host's relay.
        let qmp: QMPClient
        if let lease = options.input {
            qmp = lease
        } else if let socket = options.qmpSocket {
            do { qmp = try await QMPClient.connect(socket: socket, timeout: .seconds(5)) } catch { display.close(); throw error }
        } else {
            display.close()
            throw StartError.noInput
        }
        let agent: AgentClient
        do {
            agent = try await AgentClient.connect(
                socket: agentSocket,
                options: AgentClient.Options(capabilities: Self.capabilities).holding(),
                connectTimeout: .seconds(3))
        } catch {
            await qmp.close()
            display.close()
            throw error
        }
        let geometry = ZenGeometry(guestWidth: size.width, guestHeight: size.height,
                                   topLeft: guestTopLeft(), pointsPerPixel: pointsPerPixel)
        return ZenSession(vm: vm, display: display, agent: agent, qmp: qmp, renderer: renderer, geometry: geometry, options: options)
    }

    private init(vm: String, display: DisplayClient, agent: AgentClient, qmp: QMPClient,
                 renderer: ZenRenderer, geometry: ZenGeometry, options: Options) {
        self.vm = vm
        self.options = options
        translator = KeyboardTranslator(style: options.keyboard, windowsKey: options.windowsKey)
        self.focusOnFirstWindow = options.activateOnFirstWindow
        self.display = display
        self.agent = agent
        self.processFeed = GuestProcessFeed(client: agent)
        self.qmp = qmp
        self.input = GuestInput(qmp: qmp)
        self.renderer = renderer
        self.geometry = geometry
        self.model = ZenWindowModel(bounds: GuestRect(x: 0, y: 0, width: geometry.guestWidth, height: geometry.guestHeight))
        // Unbounded: dropping the oldest input would drop key-ups (stuck keys).
        let (stream, cont) = AsyncStream.makeStream(of: InputOp.self, bufferingPolicy: .unbounded)
        sendInput = cont
        super.init()
        if options.showOnly == nil {
            let start = geometry
            let cont = sendInput
            securePrompt = ZenSecurePromptWindow(
                vm: vm, display: display, renderer: renderer,
                geometry: { [weak self] in self?.geometry ?? start },
                send: { cont.yield(.events($0)) }, releaseAll: { cont.yield(.releaseAll) })
        }
        requestDisplaySize()
        // One consumer keeps input in order.
        let input = self.input
        let agent = self.agent
        let vmName = vm
        tasks.append(Task.detached {
            var focus = ZenFocus()
            for await op in stream {
                switch op {
                case .events(let events): await input.send(events)
                case .releaseAll: await input.releaseAll()
                case .syncModifiers(let flags): await input.syncModifiers(flags: flags)
                case .foreground(let id): focus.foregroundChanged(id)
                case .activate(let id):
                    guard focus.activateSupported else { await Self.raise(id, agent); continue }
                    let outcome = await Self.activate(id, agent, vm: vmName)
                    if focus.activation(id, outcome) == .raiseThenSend { await Self.raise(id, agent) }
                case .press(let id, let button, let events, let transient):
                    var decision = ZenFocus.Decision.raiseThenSend
                    if transient {
                        decision = .send            // a menu or popup: never Activate (ZenFocus)
                    } else if focus.activateSupported {
                        decision = focus.needsActivation(id) ? focus.activation(id, await Self.activate(id, agent, vm: vmName)) : .send
                    }
                    // Keys (`key:<qcode>`) need no raise from old agents.
                    if decision == .raiseThenSend, !button.hasPrefix("key:") { await Self.raise(id, agent) }
                    if focus.press(button, decision) {
                        await input.send(events)
                    } else {
                        // The pointer still moves; only the click or key is withheld.
                        NSLog("Zen %@: %@ on window %llu dropped: the guest did not bring it to the front", vmName, button, id)
                        await input.send(events.filter { if case .absolute = $0 { true } else { false } })
                    }
                case .release(let button, let events):
                    if focus.release(button) {
                        await input.send(events)
                    } else {
                        await input.send(events.filter { if case .absolute = $0 { true } else { false } })
                    }
                case .deactivate:
                    focus.deactivated()
                    do {
                        _ = try await agent.request(.deactivate(Seemless_V1_Deactivate()), timeout: Self.focusTimeout)
                    } catch AgentError.remote(.unsupported, _) {
                    } catch {
                        NSLog("Zen %@: Deactivate failed: %@", vmName, String(describing: error))
                    }
                }
            }
        })
        tasks.append(Task { [weak self] in
            for await envelope in agent.events {
                guard let body = envelope.body else { continue }
                self?.handle(body)
            }
            self?.end("The connection to the Windows agent closed.")
        })
        // docs/05 "Mode transitions": no heartbeat for 3 s means the agent is
        // lost. Windows would otherwise stay up, frozen, with nothing to drive them.
        tasks.append(Task { [weak self] in
            for await state in agent.states {
                switch state {
                case .unresponsive: self?.end("The Windows agent stopped responding.")
                case .peerRestarted:
                    self?.processFeed.agentRestarted()
                    self?.agentRestarted()
                default: break
                }
            }
        })
        if options.holdsAtlas {
            tasks.append(Task { [weak self] in await Self.holdAtlasLease(agent, vm: vmName) { self?.stopped ?? true } })
        }
        if options.hidesGuestPointer {
            tasks.append(Task { [weak self] in await Self.holdPointerLease(agent, vm: vmName) { self?.stopped ?? true } })
        }
        // QMP closes when QEMU exits: the VM stopped, so Zen ends with it.
        tasks.append(Task { [weak self] in
            for await _ in qmp.events {}
            self?.end(nil)          // the VM stopped: nothing to report
        })
        // Draw when QEMU delivers a frame: one loop for all windows, and
        // nothing at all while the guest screen is still.
        tasks.append(Task { [weak self] in
            var after: UInt64 = 0
            while !Task.isCancelled {
                do {
                    after = try await display.nextFrame(after: after, timeout: .seconds(1)).serial
                } catch DisplayError.closed {
                    return
                } catch {
                    continue                     // no new frame within the timeout
                }
                let arrived = DispatchTime.now().uptimeNanoseconds
                guard let self, !self.stopped else { return }
                self.framesSeen += 1
                self.drawAll(serial: after, arrived: arrived)
            }
        })
        // The guest display can change size (resolution change, SET_SIZE).
        tasks.append(Task { [weak self] in
            let stats = ZenDiagnostics.stats
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self else { return }
                self.checkDisplaySize()
                self.checkDisplaySettle()
                ticks += 1
                if stats, ticks % 40 == 0 { self.logStats() }   // every 10 s
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.screenChanged() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.focusLeftZen() }
        })
        // AppKit does not deliver key-ups to the window while Command is
        // held; catch them here so ⌘ shortcuts release in the guest.
        keyUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyUp) { [weak self] e in
            let code = e.keyCode, physical = e.modifierFlags.contains(.command) && e.admittedForGuest
            let handled = MainActor.assumeIsolated { () -> Bool in
                guard let self, physical, !self.stopped, let w = NSApp.keyWindow as? ZenWindow,
                      self.windows[w.guestID] === w, w.firstResponder is ZenCropView else { return false }
                self.key(code: code, down: false)
                return true
            }
            return handled ? nil : e
        }
    }

    /// How long the input queue waits for `Activate`/`Deactivate`. The agent
    /// tries up to three ways, each waiting up to 50 ms for Windows.
    nonisolated static let focusTimeout: Duration = .milliseconds(500)

    /// Keeps the agent's atlas overlay up (atlas.v1, WP5.4): `SetAtlas` on
    /// now and every `ZenAtlasLease.renew` until `done()` or the agent says
    /// it has no atlas. An agent without atlas.v1 is asked again after a
    /// restart (it may have been updated). Shared with `ZenBroker`.
    nonisolated static func holdAtlasLease(_ agent: AgentClient, vm: String, done: @escaping @MainActor () -> Bool) async {
        var refused = false
        var logged = false
        while !Task.isCancelled {
            if await done() { return }
            if let n = await agent.negotiated, n.has(AgentHandshake.Capability.atlas), !refused {
                do {
                    _ = try await agent.request(.setAtlas(.with { $0.enabled = true }), timeout: .seconds(1))
                    if stats, !logged { NSLog("Zen %@: atlas lease held", vm); logged = true }
                } catch AgentError.remote(.unsupported, let why) {
                    NSLog("Zen %@: no atlas in the guest (%@): tier 2 crops only", vm, why)
                    refused = true
                } catch {
                    if stats { NSLog("Zen %@: SetAtlas failed: %@", vm, String(describing: error)) }
                }
            }
            try? await Task.sleep(for: ZenAtlasLease.renew)
        }
    }

    /// Keeps Windows' pointer out of Zen's pixels (`ZenPointerLease`).
    /// Shared with `ZenBroker`.
    nonisolated static func holdPointerLease(_ agent: AgentClient, vm: String, done: @escaping @MainActor () -> Bool) async {
        await ZenPointerLease.hold(agent, log: { NSLog("Zen %@: %@", vm, $0) }, done: done)
    }

    /// Takes the atlas overlay down (before the desktop window shows the scanout).
    nonisolated static func releaseAtlas(_ agent: AgentClient) async {
        guard let n = await agent.negotiated, n.has(AgentHandshake.Capability.atlas) else { return }
        _ = try? await agent.request(.setAtlas(.with { $0.enabled = false }), timeout: .milliseconds(500))
    }

    /// `Activate` for one window, as a `ZenFocus.Outcome`.
    nonisolated private static func activate(_ id: UInt64, _ agent: AgentClient, vm: String) async -> ZenFocus.Outcome {
        let outcome: ZenFocus.Outcome
        do {
            let reply = try await agent.request(.activate(.with { $0.id = id }), timeout: focusTimeout)
            if case .activated? = reply.body { outcome = .activated } else { outcome = .refused }
        } catch AgentError.remote(.unsupported, _) {
            outcome = .unsupported
        } catch AgentError.remote(let code, let message) {
            NSLog("Zen %@: Activate %llu refused: %@ %@", vm, id, String(describing: code), message)
            outcome = .refused
        } catch {
            NSLog("Zen %@: Activate %llu got no answer: %@", vm, id, String(describing: error))
            outcome = .timedOut
        }
        if stats { NSLog("Zen %@: Activate %llu → %@", vm, id, String(describing: outcome)) }
        return outcome
    }

    /// `PointerFocus` (raise without activating), for agents without `Activate`.
    nonisolated private static func raise(_ id: UInt64, _ agent: AgentClient) async {
        _ = try? await agent.request(.pointerFocus(.with { $0.id = id }), timeout: .milliseconds(300))
    }

    /// Guest pixel (0, 0) sits at the top-left of the primary screen's usable
    /// area (below the menu bar). The primary screen, not `NSScreen.main`,
    /// which follows the key window.
    static func guestTopLeft() -> CGPoint {
        let visible = (NSScreen.screens.first ?? NSScreen.main)?.visibleFrame ?? .zero
        return CGPoint(x: visible.minX, y: visible.maxY)
    }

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
            secureDesktopChanged(s)
            return
        default: break
        }
        let changes = model.apply(body)
        switch body {
        case .windowSnapshot:
            stack.reset(backToFront: model.mirrored.map(\.id))
            gameActions(gameMode.snapshot(now: now))
        case .fullscreenState(let f):
            // Untrusted: only a window the model knows can be the game.
            let id = model.windows[f.id] != nil ? f.id : 0
            if Self.stats { NSLog("Zen %@: fullscreen window %llu (exclusive %d)", vm, id, f.exclusive ? 1 : 0) }
            if Self.stats { NSLog("Zen %@: fullscreen window in front %d", vm, f.inFront ? 1 : 0) }
            gameActions(gameMode.fullscreenChanged(id: id, exclusive: f.exclusive, inFront: f.inFront, now: now))
        case .windowAdded(let a): stack.raise(a.window.id)   // new windows open on top
        case .windowUpdated(let u) where u.changed.contains(.rect):
            gameActions(gameMode.windowResized(id: u.window.id, now: now))
        case .windowRemoved(let r):
            stack.remove(r.id)
            atlas.remove(r.id)
            gameActions(gameMode.windowRemoved(id: r.id, now: now))
        case .atlasFrame(let f):
            do {
                let wasShown = atlas.shown
                try atlas.apply(f)
                if options.drivesDisplaySize, !gameMode.isActive, atlasGrowth.update(atlas, base: baseDisplaySize()) {
                    if Self.stats { NSLog("Zen %@: atlas full (dropped %@): asking for a taller display", vm, atlas.dropped.sorted().description) }
                    requestDisplaySize()
                }
                if Self.stats, wasShown != atlas.shown || !atlas.dropped.isEmpty {
                    NSLog("Zen %@: atlas %@ %dx%d, %d slot(s), dropped %@", vm, atlas.shown ? "shown" : "hidden",
                          atlas.width, atlas.height, atlas.slots.count, atlas.dropped.sorted().description)
                }
            } catch {
                NSLog("Zen %@: AtlasFrame %llu refused: %@", vm, f.serial, String(describing: error))
            }
        case .foregroundChanged(let f):
            // Windows' foreground window is on top of its z-order (the
            // agent sends no other z-order changes).
            if f.id != 0 { stack.raise(f.id) }
            sendInput.yield(.foreground(f.id))
            if Self.stats { NSLog("Zen %@: foreground window %llu", vm, f.id) }
            gameActions(gameMode.foregroundChanged(id: f.id, now: now))
        case .cursorShape(let c):
            cursor = ZenCursor(c.kind)
            applyCursorIfOver()
        default: break
        }
        apply(changes)
        // Entering (or returning to) Zen brings its front window forward.
        if focusOnFirstWindow, focusTopWindow() { focusOnFirstWindow = false }
        if case .windowSnapshot = body, awaitingFirstSnapshot {
            awaitingFirstSnapshot = false
            scheduleLastWindowCheck(lastWindowWatch.firstSnapshot(hasOpenWindows: model.hasOpenAppWindows, now: now))
            return
        }
        watchForLastWindow()
    }

    // MARK: Secure desktop (docs/05 "Elevated windows (UAC)")

    private func secureDesktopChanged(_ s: Seemless_V1_SessionState) {
        let held = secureDesktop.holdsWindows
        _ = secureDesktop.update(s, displayWidth: geometry.guestWidth, displayHeight: geometry.guestHeight, now: now)
        securePrompt?.sessionState(s)
        guard held != secureDesktop.holdsWindows else { return }
        if secureDesktop.holdsWindows {
            // Nothing a program held down may reach the secure desktop.
            sendInput.yield(.releaseAll)
            NSLog("Zen %@: secure desktop up: program windows keep their last picture", vm)
        } else {
            NSLog("Zen %@: secure desktop gone", vm)
            for info in model.shown where windows[info.id] == nil { show(info) }
            for w in windows.values { w.view.render() }
            if NSApp.isActive || securePrompt != nil { focusTopWindow() }
        }
    }

    /// The app is stopping the VM (quit, Stop VM): no prompt window for
    /// Windows' shutdown screen.
    func guestStopping() { securePrompt?.guestStopping() }

    /// Input for program windows is dropped while the secure desktop is up:
    /// a click on a held picture would land on the prompt.
    private var inputHeld: Bool { secureDesktop.holdsWindows }

    // MARK: Game mode (WP7.1, docs/05 "Game mode")

    private func gameActions(_ actions: [ZenGameMode.Action]) {
        defer {
            for w in windows.values { w.gameCandidate = w.guestID == gameMode.dismissed }
        }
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
                NSLog("Zen %@: game mode for window %llu (%@)", vm, id,
                      resize ? "asking for the screen's size" : gameMode.exclusive ? "the game's own display mode" : "display kept")
                if resize { requestDisplaySize() }
                // A per-app host acts only for its own program's window.
                if let w = windows[id] {
                    if !NSApp.isActive { NSApp.activate() }
                    w.enterGameMode(goFullScreen: true)
                    w.makeKeyAndOrderFront(nil)
                }
            case .leave(let id, let restore):
                NSLog("Zen %@: game mode ends for window %llu", vm, id)
                if restore { requestDisplaySize() }
                // A closed window just closes (its Space goes with it).
                if model.windows[id] != nil { windows[id]?.leaveGameMode(geometry: geometry) }
            case .restoreDisplay:
                NSLog("Zen %@: the game left full screen after the user did: display back", vm)
                requestDisplaySize()
            }
        }
    }

    func windowDidEnterFullScreen(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow else { return }
        let byZen = w.zenTogglingFullScreen
        w.fullScreenDidEnd()
        // The user put the game's window in full screen again (Control-Command-F).
        if !byZen, w.guestID == gameMode.fullscreen {
            let actions = gameMode.userEnteredFullScreen(id: w.guestID, now: now)
            if gameMode.active == w.guestID { w.enterGameMode(goFullScreen: false) }   // before candidates sync
            gameActions(actions)
        }
        w.view.render()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow else { return }
        let byZen = w.zenTogglingFullScreen
        w.fullScreenDidEnd()
        if !byZen { gameActions(gameMode.userLeftFullScreen(id: w.guestID, now: now)) }
        w.finishLeavingGameMode(geometry: geometry)
    }

    func windowDidFailToEnterFullScreen(_ window: NSWindow) {
        guard let w = window as? ZenWindow else { return }
        w.fullScreenDidEnd()
        NSLog("Zen %@: window %llu couldn't enter full screen", vm, w.guestID)
    }

    /// The guest closed its last app window (minimised ones still count):
    /// after a short debounce, hand over to the desktop window.
    private func watchForLastWindow() {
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
        guard options.handsOver, case .checkAfter(let delay) = action else { return }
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

    private func apply(_ changes: [ZenWindowModel.Change]) {
        for change in changes {
            switch change {
            case .added(let info), .updated(let info):
                // The window moved or changed under the pointer: the cached
                // hit test no longer describes what is there.
                if windows[info.id]?.info.rect != info.rect { lastHit[info.id] = nil }
                if Self.stats { NSLog("Zen %@: guest window %@", vm, info.summary) }
                if let asked = lastSizeRequest.removeValue(forKey: info.id), let w = windows[info.id],
                   w.appMinimum.learn(requested: asked, reported: info.fullRect) {
                    let s = geometry.pointsPerPixel
                    w.minSize = CGSize(width: max(ZenWindow.baseMinSize.width, CGFloat(w.appMinimum.width) * s),
                                       height: max(ZenWindow.baseMinSize.height, CGFloat(w.appMinimum.height) * s))
                    if Self.stats { NSLog("Zen %@: window %llu minimum %dx%d", vm, info.id, w.appMinimum.width, w.appMinimum.height) }
                }
                show(info)
            case .removed(let id):
                forget(id)
                if let w = windows.removeValue(forKey: id) {
                    let hadFocus = w.isKeyWindow
                    w.delegate = nil
                    w.close()
                    // Like Windows: closing the focused program focuses the
                    // next open one, not the Seemless main window.
                    if hadFocus { focusTopWindow() }
                }
            }
        }
    }

    private func forget(_ id: UInt64) {
        lastHit[id] = nil
        lastHover[id] = nil
        hoverThrottle[id] = nil
        hoverRetry.removeValue(forKey: id)?.cancel()
        pendingMoves.removeValue(forKey: id)?.cancel()
        resizePacer[id] = nil
    }

    private func agentRestarted() {
        // A new agent: it may hit-test now, and old answers are stale. Its
        // snapshot follows and replaces the window list (docs/06).
        hitTestSupported = true
        _ = secureDesktop.reset()        // its SessionState says again
        securePrompt?.reset()
        atlas.reset()                    // its serials start again
        lastWindowWatch.reset()          // its snapshot is a fresh start
        lastWindowCheck?.cancel()
        for id in Array(lastHit.keys) { lastHit[id] = nil }
        for id in Array(hoverThrottle.keys) { hoverThrottle[id] = nil }
    }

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
              s.width != geometry.guestWidth || s.height != geometry.guestHeight else { return }
        if Self.stats { NSLog("Zen %@: guest display %dx%d -> %dx%d", vm, geometry.guestWidth, geometry.guestHeight, s.width, s.height) }
        geometry.guestWidth = s.width
        geometry.guestHeight = s.height
        // Windows outside the new display are no longer mirrored; the rest
        // get new crops (texture coordinates are relative to the display).
        apply(model.setBounds(GuestRect(x: 0, y: 0, width: s.width, height: s.height)))
        relayout()
        _ = secureDesktop.displayChanged(width: s.width, height: s.height, now: now)
        securePrompt?.displayChanged()
    }

    private func screenChanged() {
        guard !stopped else { return }
        requestDisplaySize()
        let tl = Self.guestTopLeft()
        guard tl != geometry.topLeft else { return }
        geometry.topLeft = tl
        relayout()
    }

    /// The display Zen wants before atlas growth: the VM's resolution
    /// (auto: the built-in display's size at the VM's scaling).
    private func baseDisplay() -> GuestDisplayTarget {
        let area = NSScreen.screens.first?.visibleFrame.size ?? CGSize(width: 1280, height: 800)
        return ZenGeometry.baseDisplay(resolution: options.resolution, scaling: options.scaling, displays: HostDisplay.current(),
                                       usableArea: area, pointsPerPixel: geometry.pointsPerPixel)
    }

    private func baseDisplaySize() -> (width: Int, height: Int) { baseDisplay().size }

    /// VM Settings ▸ Display changed the resolution while Zen runs.
    func setResolution(_ r: DisplayResolution) {
        guard r != options.resolution else { return }
        options.resolution = r
        requestDisplaySize()
    }

    /// Asks the guest for the VM's resolution (auto: the built-in display;
    /// docs/05 "Monitor resolution"), grown when windows don't fit the atlas.
    /// The guest driver decides: viogpu3d follows within a second; Windows'
    /// basic display driver ignores it and keeps its size (wp42, 800x600).
    /// `checkDisplaySize` picks up the change.
    private func requestDisplaySize() {
        guard options.drivesDisplaySize, let screen = NSScreen.screens.first else { return }
        let base = baseDisplay()
        var size = atlasGrowth.size(base: base.size)
        var mm = size == base.size ? (width: base.widthMM, height: base.heightMM) : (width: 0, height: 0)
        if gameMode.isActive {
            // Never fight a game's own mode change; ask for the whole screen
            // only when game mode decided so on entry.
            guard gameMode.resized else { return }
            // A driver that ignored the last request (Windows' basic display
            // driver) isn't asked again: asking still makes Windows refit
            // windows to the work area (wp42, WP7.1), which ends game mode.
            if let last = lastDisplayRequest, last != (geometry.guestWidth, geometry.guestHeight) {
                if Self.stats { NSLog("Zen %@: the guest kept %dx%d after asking for %dx%d: no game resize", vm, geometry.guestWidth, geometry.guestHeight, last.width, last.height) }
                return
            }
            size = GuestDisplayTarget.gameSize(options.resolution, screen: screen.fullScreenArea, pointsPerPixel: geometry.pointsPerPixel)
            mm = (0, 0)
        }
        if let last = lastDisplayRequest, last == size { return }
        lastDisplayRequest = size
        if mm == (0, 0), let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
            let content = CGSize(width: CGFloat(size.width) * geometry.pointsPerPixel, height: CGFloat(size.height) * geometry.pointsPerPixel)
            mm = DisplayResize.physicalSize(forContent: content, screenPoints: screen.frame.size, screenMillimetres: CGDisplayScreenSize(id))
        }
        displaySettle = gameMode.isActive ? nil
            : DisplayStartSize(target: GuestDisplayTarget(width: size.width, height: size.height, widthMM: mm.width, heightMM: mm.height),
                               askedAt: display.scanout()?.generation ?? 0, now: now)
        do {
            try display.requestSize(width: size.width, height: size.height, widthMM: mm.width, heightMM: mm.height)
            if Self.stats { NSLog("Zen %@: asked the guest for a %dx%d display (now %dx%d)", vm, size.width, size.height, geometry.guestWidth, geometry.guestHeight) }
        } catch {
            NSLog("Zen %@: display size request failed: %@", vm, String(describing: error))
        }
    }

    /// Totals since the session started (Zen diagnostics on: every 10 s and at the end).
    private func logStats() {
        NSLog("Zen %@: %d hit tests, %d SetWindowRect, %d frames, %d windows",
              vm, hitTestsSent, setWindowRectsSent, framesSeen, windows.count)
        // Per window: where its pixels come from and how many frames it drew (WP5.4).
        for (id, w) in windows.sorted(by: { $0.key < $1.key }) {
            let source = atlas.source(for: w.info, guestWidth: geometry.guestWidth, guestHeight: geometry.guestHeight)
            let what: String
            switch source {
            case .atlas:
                let s = atlas.slots[id]
                what = "atlas slot \(s.map { "\($0.rect)" } ?? "?")"
            case .desktop: what = "desktop crop"
            case .hold: what = "holding last picture"
            }
            NSLog("Zen %@: window %llu \"%@\": %@, %d frames drawn, %d unchanged", vm, id, w.info.title, what, w.view.framesDrawn, w.view.framesSkipped)
        }
    }

    /// One command buffer per frame for all windows.
    /// Windows whose change check is on the GPU (`drawAll`).
    private var checking: Set<UInt64> = []
    /// Frames the change check skipped, all windows (Zen statistics).
    private var checkedUnchanged = 0

    /// Draws the new display frame into every visible window that needs
    /// it. A window whose crop did not move is drawn only if its pixels
    /// changed: a GPU pass compares its crop with what it shows, and only
    /// the windows that differ draw (docs/05 "Drawing only changed windows").
    private func drawAll(serial: UInt64, arrived: UInt64) {
        guard let cb = renderer.queue.makeCommandBuffer() else { return }
        let frame = bench?.frame(serial: serial, arrived: arrived)
        var visible = 0, drawn = 0
        var checks: [(ZenWindow, MTLTexture, UInt64, ZenCropView.PixelRect)] = []
        for w in windows.values where w.isVisible && !w.isMiniaturized && w.occlusionState.contains(.visible) {
            visible += 1
            if checking.contains(w.guestID) { continue }
            switch w.view.need() {
            case .nothing: break
            case .draw: if w.view.encode(into: cb) { drawn += 1 }
            case .check(let t, let s, let r): checks.append((w, t, s, r))
            }
        }
        var flags: MTLBuffer?
        if !checks.isEmpty, let buf = renderer.device.makeBuffer(length: 4 * checks.count, options: .storageModeShared),
           let enc = cb.makeComputeCommandEncoder() {
            memset(buf.contents(), 0, 4 * checks.count)
            enc.setComputePipelineState(renderer.compare)
            for (k, c) in checks.enumerated() { c.0.view.encodeCheck(c.1, c.3, into: enc, changed: buf, offset: 4 * k) }
            enc.endEncoding()
            flags = buf
            for c in checks { checking.insert(c.0.guestID) }
        }
        let mainMs = Double(DispatchTime.now().uptimeNanoseconds &- arrived) / 1e6
        guard drawn > 0 || flags != nil else {
            frame?.finish(cpuMs: mainMs, visible: visible, drawn: 0)
            return
        }
        frame?.add(cb)
        if let flags {
            let list = checks.map { ($0.0.guestID, $0.2) }
            let v = visible, d = drawn
            cb.addCompletedHandler { [weak self] _ in
                let changed = (0..<list.count).map { flags.contents().load(fromByteOffset: 4 * $0, as: UInt32.self) != 0 }
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.drawChecked(list, changed: changed, frame: frame, visible: v, drawn: d, mainMs: mainMs)
                    }
                }
            }
        }
        cb.commit()
        if flags == nil { frame?.finish(cpuMs: mainMs, visible: visible, drawn: drawn) }
    }

    /// Second half of `drawAll`: draws the checked windows that changed.
    private func drawChecked(_ list: [(UInt64, UInt64)], changed: [Bool], frame: ZenBenchRecorder.Frame?,
                             visible: Int, drawn: Int, mainMs: Double) {
        let start = DispatchTime.now().uptimeNanoseconds
        var more = 0
        let cb = renderer.queue.makeCommandBuffer()
        for (k, (id, serial)) in list.enumerated() {
            checking.remove(id)
            guard let w = windows[id] else { continue }
            if changed[k] {
                if let cb, w.view.encode(into: cb) { more += 1 }
            } else {
                w.view.unchanged(serial: serial)
                checkedUnchanged += 1
            }
        }
        let ms = mainMs + Double(DispatchTime.now().uptimeNanoseconds &- start) / 1e6
        if let cb, more > 0 {
            frame?.add(cb)
            cb.commit()
        }
        frame?.finish(cpuMs: ms, visible: visible, drawn: drawn + more)
    }

    /// The part of the display frame a window shows now (`ZenCropView.cropProvider`);
    /// nil keeps its last picture.
    private func crop(for w: ZenWindow) -> ZenCropView.Crop? {
        // The scanout shows the secure desktop, not this window.
        if secureDesktop.holdsWindows { return nil }
        // Game mode: the whole display (tier 3; the agent keeps the atlas
        // overlay down while a full-screen window is in front).
        if w.gameMode { return (0, 0, 1, 1) }
        let info = w.info
        switch atlas.source(for: info, guestWidth: geometry.guestWidth, guestHeight: geometry.guestHeight) {
        case .atlas(let u, let v, let width, let height):
            return (u, v, width, height)                    // tier 1: never covered
        case .hold:
            return nil
        case .desktop:
            // Tier 2, covered in the guest: the crop would show the window on
            // top of it, so keep its last picture (it updates once raised).
            if w.view.hasDrawn, stack.isCovered(w.guestID, shown: shownRects) { return nil }
            return geometry.textureRect(for: info.rect)
        }
    }

    /// Puts every window where the current geometry says.
    private func relayout() {
        for info in model.shown { windows[info.id]?.apply(info, geometry: geometry) }
    }

    private func show(_ info: ZenWindowInfo) {
        // A per-app host shows its own program only (WP6.8).
        if let only = options.showOnly, info.appKey != only {
            if let w = windows.removeValue(forKey: info.id) { forget(info.id); w.delegate = nil; w.close() }
            return
        }
        // Minimised in Windows → minimised in the Dock (not hidden), so the
        // user brings it back from there like any Mac window. That includes
        // windows that were already minimised when Zen started.
        if info.state == .minimized {
            guard !info.rect.isEmpty, info.kind == .normal || info.kind == .dialog || info.kind == .unspecified else { return }
            let w = window(for: info)
            w.apply(info, geometry: geometry)
            w.applyGuestMinimized(true)
            return
        }
        guard info.isShown else {
            windows[info.id]?.orderOut(nil)    // not an app window or transient (or off-screen)
            return
        }
        // A window that opens during the secure desktop has no picture yet:
        // it appears once the desktop is back (`secureDesktopChanged`).
        if inputHeld, windows[info.id] == nil { return }
        let window = window(for: info)
        // A menu reused after its owner moved on the Mac: the owner's offset now.
        if window.transient, let owner = windows[info.ownerID] { window.offset = owner.offset }
        window.apply(info, geometry: geometry)
        if window.isMiniaturized { window.applyGuestMinimized(false) }
        if !window.isVisible { window.orderFront(nil) }
        attachToOwner(window)
    }

    private func window(for info: ZenWindowInfo) -> ZenWindow {
        if let w = windows[info.id] { return w }
        // An owned dialog opens where Windows puts it relative to its owner,
        // wherever the owner was moved to on the Mac.
        let offset = windows[info.ownerID]?.offset ?? .zero
        let w = ZenWindow(info: info, frame: geometry.macFrame(for: info.rect, offset: offset), renderer: renderer, input: self)
        w.offset = offset
        w.delegate = self
        w.behavior = self
        w.view.cropProvider = { [weak self, weak w] in
            guard let self, let w else { return nil }
            return self.crop(for: w)
        }
        windows[info.id] = w
        return w
    }

    /// An owned dialog stays above its owner, as in Windows (docs/05 "Which
    /// windows are mirrored": child window of the owner's window).
    private func attachToOwner(_ window: ZenWindow) {
        let ownerID = window.info.ownerID
        // Transients float at pop-up menu level on their own.
        guard !window.transient, ownerID != 0, let owner = windows[ownerID], owner.isVisible, !owner.isMiniaturized,
              window.parent !== owner else { return }
        owner.addChildWindow(window, ordered: .above)
    }

    // MARK: Window actions → guest (docs/05 "The Zen window")

    private func command(_ id: UInt64, _ cmd: Seemless_V1_WindowCommand.Command) {
        let agent = agent, vm = vm
        // Logged, not swallowed: an agent that cannot reach the window (an
        // elevated program while the session agent runs unelevated, UIPI)
        // refuses it, and the Mac shortcut otherwise just does nothing.
        Task {
            do { _ = try await agent.request(.windowCommand(.with { $0.id = id; $0.cmd = cmd })) } catch {
                NSLog("Zen %@: WindowCommand %@ on window %llu failed: %@", vm, String(describing: cmd), id, String(describing: error))
            }
        }
    }

    /// Cmd-W: `WM_CLOSE`; the app may ask to save first. The Mac window
    /// closes when the agent reports the guest window gone.
    func requestClose(_ window: ZenWindow) { command(window.guestID, .close) }
    func requestMinimize(_ window: ZenWindow) { command(window.guestID, .minimize) }
    func requestToggleMaximize(_ window: ZenWindow) {
        command(window.guestID, window.info.state == .maximized ? .restore : .maximize)
    }

    /// The window was resized on the Mac: tell the guest the new size, so
    /// the app lays itself out again (the crop stretches until it reports).
    /// Moves are never sent: a Zen window moves on the Mac only (owner,
    /// 2026-11-24), and the guest window stays where Windows has it.
    private func sendSize(of window: ZenWindow) {
        // Game mode's window is the screen, not the guest window's size:
        // the full-screen animation is a live resize too (it shrank a
        // borderless game to the work area on wp42, ending game mode).
        // Nor is a full-screen game's window ever fitted into the work area.
        guard !window.gameMode, !window.isFullScreen, !window.zenTogglingFullScreen,
              window.guestID != gameMode.fullscreen else { return }
        let id = window.guestID
        pendingMoves[id]?.cancel()
        let agent = agent
        pendingMoves[id] = Task { [weak self] in
            guard !Task.isCancelled, let self, let window = self.windows[id], !window.gameMode, !window.isFullScreen else { return }
            self.pendingMoves[id] = nil
            let info = window.info
            let s = self.geometry.pointsPerPixel
            // The edges' movement, applied to the full rectangle's size only
            // (a partly off-screen window keeps its real size).
            let dw = Int((window.frame.width / s).rounded()) - info.rect.width
            let dh = Int((window.frame.height / s).rounded()) - info.rect.height
            var rect = info.fullRect
            rect.width = max(1, rect.width + dw)
            rect.height = max(1, rect.height + dh)
            // Wholly inside the guest's work area, or the taskbar and other
            // windows show through; the guest window may move to fit, since
            // only the Mac position is the user's.
            rect = ZenGeometry.place(rect, in: self.geometry.assumedWorkArea)
            // The guest window's new top-left is where the Mac frame's top-left is now.
            window.offset = self.geometry.offset(placing: rect, at: window.frame)
            if Self.stats {
                let f = info.fullRect
                let line = "resize window \(id): Mac frame \(Int(window.frame.width))x\(Int(window.frame.height)), guest "
                    + "\(f.width)x\(f.height)+\(f.x)+\(f.y) -> \(rect.width)x\(rect.height)+\(rect.x)+\(rect.y)"
                    + (rect == f ? " (unchanged, not sent)" : "")
                NSLog("Zen %@: %@", self.vm, line)
            }
            guard rect != info.fullRect else { return }
            self.setWindowRectsSent += 1
            self.lastSizeRequest[id] = rect
            do {
                let reply = try await agent.request(.setWindowRect(.with { $0.id = id; $0.rect = rect.protoRect }))
                if Self.stats, case .error(let e)? = reply.body { NSLog("Zen %@: %@", self.vm, "SetWindowRect \(id) refused: \(e.code) \(e.message)") }
            } catch {
                if Self.stats { NSLog("Zen %@: SetWindowRect %llu failed: %@", self.vm, id, String(describing: error)) }
            }
        }
    }

    /// Any Mac-side move (title-bar drag, snapping, Stage Manager) only
    /// changes where the window is shown: its offset from the guest position.
    func windowDidMove(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow, !w.applyingGuestFrame, !w.inLiveResize,
              !w.gameMode, !w.isFullScreen else { return }
        // A dialog moved along with its owner, which is following the guest:
        // it is put back by the owner (ZenWindow.followGuestFrame).
        if let owner = w.parent as? ZenWindow, owner.applyingGuestFrame { return }
        w.offset = geometry.offset(placing: w.info.rect, at: w.frame)
    }

    func windowDidResignKey(_ notification: Notification) {
        lostFocus()
        // Another Zen window becoming key activates itself; Seemless's own
        // windows (or none) leave the guest without a focused program. The
        // new key window is known on the next turn of the run loop. App
        // deactivation is handled by `didResignActive`.
        DispatchQueue.main.async { [weak self] in
            guard let self, NSApp.isActive, !(NSApp.keyWindow is ZenWindow) else { return }
            self.focusLeftZen()
        }
    }

    /// Focused on the Mac (click, Cmd-`, Mission Control, app activation):
    /// the guest's foreground window too, so its crop shows it and keys and
    /// clicks reach it.
    func windowDidBecomeKey(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow else { return }
        activateInGuest(w)
    }

    /// The Mac cursor for the guest's current pointer shape.
    var nativeCursor: NSCursor {
        switch cursor {
        case .arrow, .busy, .contextualHelp, .hidden: .arrow
        case .iBeam: .iBeam
        case .crosshair: .crosshair
        case .pointingHand: .pointingHand
        case .notAllowed: .operationNotAllowed
        case .resizeLeftRight: .frameResize(position: .left, directions: .all)
        case .resizeUpDown: .frameResize(position: .top, directions: .all)
        case .resizeDiagonalNWSE: .frameResize(position: .topLeft, directions: .all)
        case .resizeDiagonalNESW: .frameResize(position: .topRight, directions: .all)
        case .move: .openHand
        }
    }

    /// Shows the guest's pointer shape (ZenCropView asks on cursor updates).
    func applyCursor() {
        if cursor == .hidden { NSCursor.setHiddenUntilMouseMoves(true) } else { nativeCursor.set() }
    }

    /// A new shape arrived: show it if the pointer is over one of our windows.
    private func applyCursorIfOver() {
        let number = NSWindow.windowNumber(at: NSEvent.mouseLocation, belowWindowWithWindowNumber: 0)
        guard windows.values.contains(where: { $0.windowNumber == number }) else { return }
        applyCursor()
    }

    /// A window that was covered missed frames (`drawAll` skips it): catch up.
    func windowDidChangeOcclusionState(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow, w.occlusionState.contains(.visible) else { return }
        w.view.render()
    }

    /// During a live resize the guest window follows the edge (paced), so the
    /// app re-lays itself out as the user drags.
    func windowDidResize(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow, w.inLiveResize, !stopped, !w.gameMode, !w.isFullScreen else { return }
        let id = w.guestID
        var pacer = resizePacer[id] ?? LiveResizePacer()
        let decision = pacer.sizeChanged(now: now)
        resizePacer[id] = pacer
        switch decision {
        case .sendNow: sendSize(of: w)
        case .alreadyScheduled: break
        case .sendAfter(let d):
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(d))
                guard let self, let w = self.windows[id] else { return }
                self.resizePacer[id]?.scheduledSendRan(now: self.now)
                if w.inLiveResize { self.sendSize(of: w) }
            }
        }
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow, !w.gameMode, !w.isFullScreen, !w.zenTogglingFullScreen else { return }
        resizePacer[w.guestID] = nil
        sendSize(of: w)
        // Snap to the size the guest really took (apps have minimum sizes),
        // once its answer has had time to arrive.
        let id = w.guestID
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, let w = self.windows[id], !w.inLiveResize else { return }
            w.apply(w.info, geometry: self.geometry)
        }
    }

    // Minimise animations finish after the call returns, so "who started
    // it" is decided against the guest's last reported state, not a flag:
    // only a Mac-side change the guest has not made yet becomes a command.
    func windowDidDeminiaturize(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow, w.info.state == .minimized else { return }
        command(w.guestID, .restore)           // restored from the Dock
    }

    func windowDidMiniaturize(_ notification: Notification) {
        guard let w = notification.object as? ZenWindow, w.info.state != .minimized else { return }
        command(w.guestID, .minimize)          // minimised from the Mac side
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let w = sender as? ZenWindow { requestClose(w) }
        return false                           // the guest decides; WindowRemoved closes it
    }

    /// A request to the agent on this session's connection (a host's icon, WP6.8).
    func agentRequest(_ body: Seemless_V1_Envelope.OneOf_Body) async throws -> Seemless_V1_Envelope {
        try await agent.request(body, timeout: .seconds(3))
    }

    /// The session's agent connection (the notification bridge watches on it).
    var agentClient: AgentClient { agent }

    /// Brings the front Zen window of a program forward (a notification was
    /// clicked). False when the program has no Zen window.
    @discardableResult
    func bringForward(appKey: String?) -> Bool {
        let candidates = windows.values.filter { $0.info.ownerID == 0 && (appKey == nil || $0.info.appKey.caseInsensitiveCompare(appKey!) == .orderedSame) }
        let front = NSApp.orderedWindows.compactMap { $0 as? ZenWindow }.first { w in candidates.contains { $0 === w } }
        guard let w = front ?? candidates.first else { return false }
        if w.isMiniaturized { w.deminiaturize(nil) }
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        return true
    }

    /// The session's Zen windows (a host's Dock menu and reopen, WP6.8).
    var zenWindows: [ZenWindow] { Array(windows.values) }

    /// Closes every Zen window and connection. Safe to call more than once.
    func stop() {
        guard !stopped else { return }
        stopped = true
        processFeed.end("Zen mode ended")
        if ZenDiagnostics.stats { logStats() }
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers.removeAll()
        if let m = keyUpMonitor { NSEvent.removeMonitor(m); keyUpMonitor = nil }
        for t in pendingMoves.values { t.cancel() }
        for t in hoverRetry.values { t.cancel() }
        pendingMoves.removeAll()
        hoverRetry.removeAll()
        lastWindowCheck?.cancel()
        gameModeCheck?.cancel()
        securePrompt?.stop()
        for w in windows.values { w.delegate = nil; w.close() }
        windows.removeAll()
        sendInput.yield(.releaseAll)      // after any queued key-downs
        sendInput.finish()
        for t in tasks.dropFirst() { t.cancel() }  // the input consumer drains, then ends
        let agent = agent, qmp = qmp, inputDone = tasks.first, holdsAtlas = options.holdsAtlas
        let hidesPointer = options.hidesGuestPointer
        closed = Task {
            // The overlay goes before anything shows the desktop (handover),
            // and Windows gets its pointer back for the desktop window.
            if holdsAtlas { await Self.releaseAtlas(agent) }
            if hidesPointer { await ZenPointerLease.release(agent) }
            await inputDone?.value
            await qmp.close()
            await agent.close()
        }
        display.close()
    }

    private func end(_ reason: String?) {
        guard !stopped else { return }
        stop()
        onEnd?(self, reason)
    }

    // MARK: ZenInputSink

    private func enqueue(_ events: [GuestInputEvent]) {
        guard !events.isEmpty else { return }
        sendInput.yield(.events(events))
    }

    /// The guest pixel under a Mac point of `window`, through its offset.
    private func guestPoint(_ p: CGPoint, in window: ZenWindow) -> CGPoint {
        if window.gameMode {
            // Through the letterbox: the view's point, origin top-left.
            let v = window.view.convert(window.convertPoint(fromScreen: p), from: nil)
            let topLeft = CGPoint(x: v.x, y: window.view.bounds.height - v.y)
            return window.view.letterbox.guestPoint(fromView: topLeft)
        }
        return geometry.guestPoint(fromMac: p, offset: window.offset)
    }

    private func absolute(_ p: CGPoint, in window: ZenWindow) -> GuestInputEvent {
        let a = geometry.absoluteAxes(guestPoint(p, in: window))
        return .absolute(x: a.x, y: a.y)
    }

    func pointer(atMac point: CGPoint, in window: ZenWindow, hover: Bool) {
        guard !inputHeld else { return }
        enqueue([absolute(point, in: window)])
        if hover { hoverHitTest(window, atMac: point) }
    }

    private var now: Double {
        let d = clock.now - clockStart
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    /// Ask the guest what is under the pointer, so a mouse-down on the title
    /// bar can start a native drag without waiting. Paced by
    /// `HoverHitTestThrottle`: at most one request in flight per window, ten
    /// a second while moving, and one for the point where the pointer rests.
    private func hoverHitTest(_ window: ZenWindow, atMac point: CGPoint) {
        guard hitTestSupported, !stopped, !window.gameMode, !window.transient else { return }
        let id = window.guestID
        lastHover[id] = point
        var throttle = hoverThrottle[id] ?? HoverHitTestThrottle()
        let g = guestPoint(point, in: window)
        let decision = throttle.pointerMoved(to: g, now: now, cachedAt: lastHit[id]?.point)
        hoverThrottle[id] = throttle
        switch decision {
        case .skip:
            hoverRetry.removeValue(forKey: id)?.cancel()
        case .retry(let after):
            guard hoverRetry[id] == nil else { return }   // one retry pending is enough
            hoverRetry[id] = Task { [weak self] in
                try? await Task.sleep(for: .seconds(after))
                guard !Task.isCancelled, let self else { return }
                self.hoverRetry[id] = nil
                if let p = self.lastHover[id], let w = self.windows[id] { self.hoverHitTest(w, atMac: p) }
            }
        case .sendNow:
            hoverRetry.removeValue(forKey: id)?.cancel()
            hitTestsSent += 1
            let agent = agent
            Task { [weak self] in
                let reply: Seemless_V1_Envelope?
                do {
                    reply = try await agent.request(.hitTest(.with {
                        $0.id = id
                        $0.point = .with { $0.x = Int32(clamping: Int(g.x.rounded())); $0.y = Int32(clamping: Int(g.y.rounded())) }
                    }), timeout: .milliseconds(250))
                } catch AgentError.remote(.unsupported, _) {
                    reply = nil
                    self?.hitTestSupported = false     // this agent cannot hit-test
                } catch {
                    reply = nil
                }
                guard let self else { return }
                self.hoverThrottle[id]?.requestFinished()
                if case .hitTestResult(let r)? = reply?.body, self.windows[id] != nil {
                    self.lastHit[id] = (g, ZenHitArea(hitTestCode: r.code))
                    if Self.stats { NSLog("Zen %@: hit test window %llu at guest (%.0f, %.0f) → %d", self.vm, id, g.x, g.y, r.code) }
                } else if Self.stats {
                    NSLog("Zen %@: hit test window %llu at guest (%.0f, %.0f) got no answer", self.vm, id, g.x, g.y)
                }
            }
        }
    }

    func hitArea(atMac point: CGPoint, in window: ZenWindow) -> ZenHitArea {
        if window.gameMode || window.transient { return .passThrough }   // every click is the game's / the menu's
        let g = guestPoint(point, in: window)
        let (area, why) = hitAreaDecision(g, window)
        if Self.stats { NSLog("Zen %@: mouse-down at guest (%.0f, %.0f) on window %llu: %@ (%@)", vm, g.x, g.y, window.guestID, String(describing: area), why) }
        return area
    }

    private func hitAreaDecision(_ g: CGPoint, _ window: ZenWindow) -> (ZenHitArea, String) {
        // No agent hit test: assume a standard Windows 11 caption, so the
        // window can still be dragged on the Mac.
        guard hitTestSupported else { return (.standardFrame(at: g, window: window.info.rect), "no agent hit test: standard frame") }
        guard let last = lastHit[window.guestID] else { return (.passThrough, "no hover hit test yet") }
        // Only trust an answer taken close to where the button went down.
        guard HoverHitTestThrottle.trusts(last.point, for: g) else {
            return (.passThrough, String(format: "last answer at (%.0f, %.0f) is too far", last.point.x, last.point.y))
        }
        return (last.area, "hover answer")
    }

    nonisolated private static var stats: Bool { ZenDiagnostics.stats }

    func button(_ number: Int, down: Bool, atMac point: CGPoint, in window: ZenWindow) {
        guard let name = GuestInputEvent.buttonName(number), !stopped else { return }
        let events = [absolute(point, in: window), .button(name, down: down)]
        guard down else {
            sendInput.yield(.release(button: name, events: events))
            return
        }
        guard !inputHeld else { NSLog("Zen %@: click dropped: the secure desktop is up", vm); return }
        if Self.stats {
            let g = guestPoint(point, in: window)
            NSLog("Zen %@: %@ button down at guest (%.1f, %.1f)", vm, name, g.x, g.y)
        }
        // A menu or popup: straight to the guest, its owner stays the
        // window keys go to.
        let transient = window.transient
        if !transient {
            stack.raise(window.guestID)
            lastPressed = window
        }
        // The click's own modifiers (Shift-click, Ctrl-click), whatever the
        // guest saw before.
        if let flags = NSApp.currentEvent?.modifierFlags.rawValue { sendInput.yield(.syncModifiers(flags)) }
        if Self.stats, transient { NSLog("Zen %@: press on transient window %llu (no Activate)", vm, window.guestID) }
        sendInput.yield(.press(window.guestID, button: name, events: events, transient: transient))
    }

    func scroll(deltaX: Double, deltaY: Double, precise: Bool, newGesture: Bool) {
        guard !inputHeld else { return }
        if newGesture { scrollAccumulator.reset() }
        let c = scrollAccumulator.clicks(deltaX: deltaX, deltaY: deltaY, precise: precise)
        enqueue(GuestInputEvent.wheel(clicksY: c.y, clicksX: c.x))
    }

    /// Keys are gated like clicks: a key-down first makes sure its window
    /// is the guest's foreground window (Windows may have moved it, or the
    /// activation on becoming key may have failed), and is dropped with its
    /// key-up if Windows refuses, so typing never lands in another program.
    /// Keys go through the VM's keyboard translator (Mac style: ⌘V is
    /// Ctrl-V, docs/07 "Keyboard"); the gate keys on the Mac key.
    func key(code: UInt16, down: Bool) {
        guard let q = GuestKeyMap.qcode(forKeyCode: Int(code)), !stopped else { return }
        let name = "key:" + q
        if !down {
            let events = translator.keyUp(keyCode: Int(code))
            if !events.isEmpty { sendInput.yield(.release(button: name, events: events)) }
            return
        }
        guard !inputHeld else { return }
        let events = translator.keyDown(keyCode: Int(code))
        guard !events.isEmpty else { return }
        guard let id = ((NSApp.keyWindow as? ZenWindow) ?? lastPressed)?.guestID, windows[id] != nil else { enqueue(events); return }
        sendInput.yield(.press(id, button: name, events: events))
    }

    func modifiers(code: UInt16, flags: NSEvent.ModifierFlags) {
        guard !inputHeld else { return }
        enqueue(translator.flagsChanged(keyCode: Int(code), flags: flags.rawValue))
    }

    /// ⌘ shortcuts: macOS's own (⌘Q, ⌘H, ⌘M, ⌘`, ⌃⌘F, …) and ⌘W (close
    /// the window) stay with the menus; with the Mac keyboard the rest go
    /// to Windows as Ctrl shortcuts. With the PC keyboard ⌘ is the Windows key and the
    /// shortcut goes to Windows as it is.
    func keyEquivalent(_ e: NSEvent) -> Bool {
        if KeyboardTranslator.isReservedForMacInZen(keyCode: Int(e.keyCode), flags: e.modifierFlags.rawValue) {
            translator.noteReservedShortcut()
            return false
        }
        if !e.isARepeat { key(code: e.keyCode, down: true) }
        return true
    }

    /// Keys held in the guest are released when the Mac focus leaves Zen
    /// (another app, another window), so no modifier sticks (docs/05).
    func lostFocus() {
        guard !stopped else { return }
        translator.reset()
        sendInput.yield(.releaseAll)
    }

    #if SEEMLESS_INPUT_AUTOMATION   // developer builds only: docs/spikes/real-input-only.md §5
    // MARK: Developer switch (checks without UI automation)

    /// Settings ▸ Developer ▸ Zen test script (`DeveloperSettings.zenTestScript`): drives Zen windows with synthetic events sent
    /// through the windows as the mouse and keyboard would (window → view
    /// → this session → agent and QMP), for the WP5.3 test script
    /// (docs/testing/seamless.md). Steps separated by `;`:
    /// `click:<title part>@x,y` clicks a window at a guest point relative to
    /// its top-left (activating the app and the window as a real click does),
    /// `type:<text>` types lowercase letters, digits and spaces into the key
    /// window, `wait:<ms>`. Each step is logged.
    func runTestScript(_ script: String) async {
        try? await Task.sleep(for: .seconds(2))          // the snapshot and first frames
        for step in script.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) where !stopped {
            NSLog("Zen %@: script: %@", vm, step)
            if step.hasPrefix("wait:"), let ms = Int(step.dropFirst(5)) {
                try? await Task.sleep(for: .milliseconds(ms))
            } else if step.hasPrefix("click:") {
                let body = step.dropFirst(6)
                guard let at = body.lastIndex(of: "@") else { continue }
                let title = String(body[..<at])
                let xy = body[body.index(after: at)...].split(separator: ",").compactMap { Double($0) }
                guard xy.count == 2, let w = windows.values.first(where: { $0.info.title.localizedCaseInsensitiveContains(title) && $0.isVisible }) else {
                    NSLog("Zen %@: script: no window like %@", vm, title)
                    continue
                }
                let s = geometry.pointsPerPixel
                let p = CGPoint(x: xy[0] * s, y: w.frame.height - xy[1] * s)
                NSApp.activate()
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                  pressure: type == .leftMouseDown ? 1 : 0) {
                        w.sendEvent(e)
                    }
                    try? await Task.sleep(for: .milliseconds(60))
                }
            } else if step.hasPrefix("type:") {
                guard let w = (NSApp.keyWindow as? ZenWindow) ?? lastPressed else { NSLog("Zen %@: script: no Zen window to type into", vm); continue }
                // A window that never became key (the app launched in the
                // background) has no first responder for key events yet.
                if w.firstResponder !== w.view { w.makeFirstResponder(w.view) }
                for ch in step.dropFirst(5) {
                    guard let code = Self.testKeyCodes[ch] else { continue }
                    for type in [NSEvent.EventType.keyDown, .keyUp] {
                        if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                    context: nil, characters: String(ch), charactersIgnoringModifiers: String(ch),
                                                    isARepeat: false, keyCode: UInt16(code)) {
                            w.sendEvent(e)
                        }
                        try? await Task.sleep(for: .milliseconds(30))
                    }
                }
            }
        }
        NSLog("Zen %@: script done", vm)
    }

    private static let testKeyCodes: [Character: Int] = {
        var m: [Character: Int] = [" ": kVK_Space]
        let letters: [Int] = [kVK_ANSI_A, kVK_ANSI_B, kVK_ANSI_C, kVK_ANSI_D, kVK_ANSI_E, kVK_ANSI_F, kVK_ANSI_G, kVK_ANSI_H,
                              kVK_ANSI_I, kVK_ANSI_J, kVK_ANSI_K, kVK_ANSI_L, kVK_ANSI_M, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P,
                              kVK_ANSI_Q, kVK_ANSI_R, kVK_ANSI_S, kVK_ANSI_T, kVK_ANSI_U, kVK_ANSI_V, kVK_ANSI_W, kVK_ANSI_X,
                              kVK_ANSI_Y, kVK_ANSI_Z]
        for (i, c) in "abcdefghijklmnopqrstuvwxyz".enumerated() { m[c] = letters[i] }
        let digits: [Int] = [kVK_ANSI_0, kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5, kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        for (i, c) in "0123456789".enumerated() { m[c] = digits[i] }
        return m
    }()
    #endif
}
