import AppKit
import SeemlessKit

/// The "User Account Control" window (docs/05 "Elevated windows (UAC)"):
/// while Windows shows its secure desktop, one small Zen window that draws
/// only the UAC prompt's rectangle from the scanout (kit
/// `ZenSecurePromptTracker` decides), above every other window. Input from
/// real devices (`ZenCropView`'s `RealInputGate` check) goes straight to the
/// guest at the prompt's position: nothing on the secure desktop can be
/// activated, so there is no focus handshake. Owned by single-process Zen
/// (`ZenSession`) or, with per-app hosts, by the main app (`ZenBroker`).
@MainActor
final class ZenSecurePromptWindow: NSObject, ZenInputSink, ZenWindowBehavior {
    private let vm: String
    private let display: DisplayClient
    private let renderer: ZenRenderer
    /// Guest input in order with the owner's other input (QMP).
    private let send: ([GuestInputEvent]) -> Void
    private let releaseAll: () -> Void
    /// The owner's geometry now (guest display size, top-left, scaling).
    private let geometry: () -> ZenGeometry
    private var tracker = ZenSecurePromptTracker()
    private(set) var window: ZenWindow?
    private var frames: Task<Void, Never>?
    private var scroll = ScrollAccumulator()
    private var stopped = false
    private var check: Task<Void, Never>?
    private let clockStart = ContinuousClock.now
    private var now: Double {
        let d = ContinuousClock.now - clockStart
        return Double(d.components.seconds) + Double(d.components.attoseconds) / 1e18
    }

    init(vm: String, display: DisplayClient, renderer: ZenRenderer, geometry: @escaping () -> ZenGeometry,
         send: @escaping ([GuestInputEvent]) -> Void, releaseAll: @escaping () -> Void) {
        self.vm = vm
        self.display = display
        self.renderer = renderer
        self.geometry = geometry
        self.send = send
        self.releaseAll = releaseAll
    }

    /// True while program windows keep their last picture and get no input.
    var holdsWindows: Bool { tracker.holdsWindows }

    func sessionState(_ s: Seemless_V1_SessionState) {
        guard !stopped else { return }
        let g = geometry()
        let before = tracker.state
        let action = tracker.update(s, displayWidth: g.guestWidth, displayHeight: g.guestHeight, now: now)
        if tracker.state != before {
            NSLog("Zen %@: secure desktop %@ (reported %@)", vm, String(describing: tracker.state),
                  s.hasSecurePrompt ? "\(s.securePrompt.width)x\(s.securePrompt.height)+\(s.securePrompt.x)+\(s.securePrompt.y)" : "no prompt")
        }
        perform(action)
    }

    func displayChanged() {
        guard !stopped else { return }
        let g = geometry()
        perform(tracker.displayChanged(width: g.guestWidth, height: g.guestHeight, now: now))
    }

    /// The host asked Windows to shut down or restart: its shutdown screen
    /// is on the secure desktop, and is not a prompt.
    func guestStopping() {
        guard !stopped else { return }
        perform(tracker.stopping())
    }

    /// The agent restarted: its next `SessionState` says again.
    func reset() { perform(tracker.reset()) }

    func stop() {
        guard !stopped else { return }
        perform(tracker.reset())
        stopped = true
    }

    private func perform(_ action: ZenSecurePromptTracker.Action?) {
        switch action {
        case nil: return
        case .checkAfter(let delay):
            check?.cancel()
            check = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, !self.stopped else { return }
                self.perform(self.tracker.tick(now: self.now))
            }
        case .show(let r): show(r)
        case .move(let r):
            guard let w = window else { show(r); return }
            place(w, r)
            NSLog("Zen %@: User Account Control window now shows %@", vm, r.description)
        case .close:
            check?.cancel()
            frames?.cancel()
            frames = nil
            releaseAll()
            if let w = window {
                window = nil
                w.close()
                NSLog("Zen %@: User Account Control window closed", vm)
            }
        }
    }

    private func show(_ r: GuestRect) {
        // Keys held for a program must not reach the secure desktop.
        releaseAll()
        let g = geometry()
        let info = ZenSecurePrompt.windowInfo(rect: r)
        let w = ZenWindow(info: info, frame: g.macFrame(for: r), renderer: renderer, input: self)
        w.behavior = self
        w.styleMask.remove([.resizable, .miniaturizable])
        w.level = .modalPanel
        w.animationBehavior = .none            // appears and goes with the prompt
        w.collectionBehavior = [.managed, .fullScreenAuxiliary, .moveToActiveSpace]
        w.view.cropProvider = { [weak self, weak w] in
            guard let self, let w, let r = self.tracker.shown, w.info.rect == r else { return nil }
            return self.geometry().textureRect(for: r)
        }
        window = w
        place(w, r)
        NSApp.activate()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(w.view)
        NSLog("Zen %@: User Account Control window shows %@ of %dx%d at Mac %@", vm, r.description,
              g.guestWidth, g.guestHeight, NSStringFromRect(w.frame))
        startFrames()
    }

    private func place(_ w: ZenWindow, _ r: GuestRect) {
        let g = geometry()
        w.apply(ZenSecurePrompt.windowInfo(rect: r), geometry: g)
        w.title = ZenSecurePrompt.title
        w.maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        w.setFrame(g.macFrame(for: r), display: true, animate: false)
        w.level = .modalPanel
        w.view.render()
    }

    /// Draws each new display frame (the owner's frame loop draws only its
    /// own windows).
    private func startFrames() {
        frames?.cancel()
        let display = display
        frames = Task { [weak self] in
            var after: UInt64 = display.latestFrame()?.serial ?? 0
            while !Task.isCancelled {
                do {
                    after = try await display.nextFrame(after: after, timeout: .seconds(1)).serial
                } catch DisplayError.closed {
                    return
                } catch {
                    continue
                }
                guard let self, let w = self.window else { return }
                w.view.render()
            }
        }
    }

    // MARK: ZenInputSink

    private func guestPoint(_ p: CGPoint, in window: ZenWindow) -> CGPoint {
        geometry().guestPoint(fromMac: p, offset: window.offset)
    }

    private func absolute(_ p: CGPoint, in window: ZenWindow) -> GuestInputEvent {
        let a = geometry().absoluteAxes(guestPoint(p, in: window))
        return .absolute(x: a.x, y: a.y)
    }

    func pointer(atMac point: CGPoint, in window: ZenWindow, hover: Bool) {
        guard !stopped, self.window === window else { return }
        send([absolute(point, in: window)])
    }

    func button(_ number: Int, down: Bool, atMac point: CGPoint, in window: ZenWindow) {
        guard !stopped, self.window === window, let name = GuestInputEvent.buttonName(number) else { return }
        if down, ZenDiagnostics.stats {
            let g = guestPoint(point, in: window)
            NSLog("Zen %@: %@ button down on the User Account Control window at guest (%.0f, %.0f)", vm, name, g.x, g.y)
        }
        send([absolute(point, in: window), .button(name, down: down)])
    }

    func scroll(deltaX: Double, deltaY: Double, precise: Bool, newGesture: Bool) {
        guard !stopped, window != nil else { return }
        if newGesture { scroll.reset() }
        let c = scroll.clicks(deltaX: deltaX, deltaY: deltaY, precise: precise)
        let events = GuestInputEvent.wheel(clicksY: c.y, clicksX: c.x)
        if !events.isEmpty { send(events) }
    }

    func key(code: UInt16, down: Bool) {
        guard !stopped, window != nil, let q = GuestKeyMap.qcode(forKeyCode: Int(code)) else { return }
        send([.key(qcode: q, down: down)])
    }

    func modifiers(code: UInt16, flags: NSEvent.ModifierFlags) {
        guard !stopped, window != nil else { return }
        let events = GuestKeyMap.modifierEvents(keyCode: Int(code), flags: flags.rawValue)
        if !events.isEmpty { send(events) }
    }

    func lostFocus() { releaseAll() }

    /// Every click is the prompt's: no title-bar drag on the Mac.
    func hitArea(atMac point: CGPoint, in window: ZenWindow) -> ZenHitArea { .passThrough }

    func applyCursor() { NSCursor.arrow.set() }

    // MARK: ZenWindowBehavior: Yes and No are the user's clicks in the
    // prompt; the Mac's Close, Minimise and Zoom do nothing to it.

    func requestClose(_ window: ZenWindow) { NSSound.beep() }
    func requestMinimize(_ window: ZenWindow) {}
    func requestToggleMaximize(_ window: ZenWindow) {}
}
