import Foundation
import Testing
@testable import SeemlessKit

/// docs/05 "Elevated windows (UAC)": the secure desktop's prompt in Zen.
@Suite struct ZenSecurePromptTests {
    private func state(secure: Bool, locked: Bool = false, prompt: (Int32, Int32, UInt32, UInt32)? = nil) -> Seemless_V1_SessionState {
        .with {
            $0.loggedOn = true
            $0.user = "Seemless"
            $0.locked = locked
            $0.secureDesktop = secure
            if let p = prompt { $0.securePrompt = .with { $0.x = p.0; $0.y = p.1; $0.width = p.2; $0.height = p.3 } }
        }
    }

    @Test func thePromptsRectangleIsShown() {
        let p = ZenSecurePrompt(state(secure: true, prompt: (660, 290, 600, 500)), displayWidth: 1920, displayHeight: 1080)
        #expect(p == .prompt(GuestRect(x: 660, y: 290, width: 600, height: 500)))
        #expect(p.rect(displayWidth: 1920, displayHeight: 1080) == GuestRect(x: 660, y: 290, width: 600, height: 500))
    }

    @Test func notSecureOrLockedShowsNothing() {
        #expect(ZenSecurePrompt(state(secure: false, prompt: (0, 0, 600, 500)), displayWidth: 1920, displayHeight: 1080) == .none)
        #expect(ZenSecurePrompt(state(secure: true, locked: true, prompt: (10, 10, 600, 500)), displayWidth: 1920, displayHeight: 1080) == .none)
        #expect(ZenSecurePrompt(state(secure: true, prompt: (10, 10, 600, 500)), displayWidth: 0, displayHeight: 0) == .none)
    }

    @Test func untrustedRectanglesAreClippedOrReplacedByTheDisplay() {
        let d = (w: 1280, h: 800)
        // Partly off the display: clipped.
        #expect(ZenSecurePrompt(state(secure: true, prompt: (-100, 700, 500, 400)), displayWidth: d.w, displayHeight: d.h)
                == .prompt(GuestRect(x: 0, y: 700, width: 400, height: 100)))
        // No rectangle (Ctrl+Alt+Del), too small, outside, huge, nearly the display: the display.
        for p: (Int32, Int32, UInt32, UInt32)? in [nil, (10, 10, 50, 40), (5000, 5000, 600, 500), (0, 0, .max, .max),
                                                    (10, 10, 1260, 780), (-2_000_000_000, -2_000_000_000, 600, 500)] {
            let s = ZenSecurePrompt(state(secure: true, prompt: p), displayWidth: d.w, displayHeight: d.h)
            #expect(s == .wholeDisplay, "\(String(describing: p))")
            #expect(s.rect(displayWidth: d.w, displayHeight: d.h) == GuestRect(x: 0, y: 0, width: d.w, height: d.h))
        }
    }

    @Test func theWindowInfoIsATopmostDialogNoGuestWindowCanCollideWith() {
        let info = ZenSecurePrompt.windowInfo(rect: GuestRect(x: 1, y: 2, width: 300, height: 200))
        #expect(info.id > UInt64(UInt32.max))
        #expect(info.kind == .dialog && info.topmost && !info.resizable && info.isMirrored)
        #expect(info.title == "User Account Control")
    }

    @Test func trackerShowsMovesAndCloses() {
        var t = ZenSecurePromptTracker()
        let d = (w: 1920, h: 1080)
        #expect(t.update(state(secure: false), displayWidth: d.w, displayHeight: d.h, now: 0) == nil)
        #expect(!t.holdsWindows)
        #expect(t.update(state(secure: true, prompt: (660, 290, 600, 500)), displayWidth: d.w, displayHeight: d.h, now: 1)
                == .show(GuestRect(x: 660, y: 290, width: 600, height: 500)))
        #expect(t.holdsWindows)
        #expect(t.update(state(secure: true, prompt: (660, 290, 600, 500)), displayWidth: d.w, displayHeight: d.h, now: 2) == nil)
        // A display change: the same rectangle, clipped again.
        #expect(t.displayChanged(width: 1000, height: 700, now: 3) == .move(GuestRect(x: 660, y: 290, width: 340, height: 410)))
        #expect(t.update(state(secure: false), displayWidth: 1000, displayHeight: 700, now: 4) == .close)
        #expect(!t.holdsWindows)
        #expect(t.update(state(secure: false), displayWidth: 1000, displayHeight: 700, now: 5) == nil)
        #expect(t.reset() == nil)
    }

    /// 'Windows 11', 2026-12-19: the secure desktop 0.3 s before the prompt.
    @Test func noWholeDisplayFlashBeforeThePrompt() {
        var t = ZenSecurePromptTracker()
        guard case .checkAfter(let wait)? = t.update(state(secure: true), displayWidth: 1512, displayHeight: 982, now: 10) else {
            Issue.record("no grace"); return
        }
        #expect(abs(wait - ZenSecurePromptTracker.wholeDisplayGrace) < 1e-9)
        #expect(t.holdsWindows && t.shown == nil)       // held at once, nothing shown
        #expect(t.update(state(secure: true, prompt: (528, 303, 456, 376)), displayWidth: 1512, displayHeight: 982, now: 10.3)
                == .show(GuestRect(x: 528, y: 303, width: 456, height: 376)))
        #expect(t.tick(now: 10.6) == nil)               // the timer finds the prompt shown
        #expect(t.update(state(secure: false), displayWidth: 1512, displayHeight: 982, now: 12) == .close)
    }

    @Test func wholeDisplayAfterTheGraceAndItsSizeFollowsTheDisplay() {
        var t = ZenSecurePromptTracker()
        _ = t.update(state(secure: true), displayWidth: 800, displayHeight: 600, now: 0)
        if case .checkAfter(let left)? = t.tick(now: 0.4) { #expect(abs(left - 0.2) < 1e-9) } else { Issue.record("shown early") }
        #expect(t.tick(now: 0.6) == .show(GuestRect(x: 0, y: 0, width: 800, height: 600)))
        #expect(t.displayChanged(width: 1024, height: 768, now: 1) == .move(GuestRect(x: 0, y: 0, width: 1024, height: 768)))
        // The prompt found later moves the window to it.
        #expect(t.update(state(secure: true, prompt: (100, 100, 400, 300)), displayWidth: 1024, displayHeight: 768, now: 2)
                == .move(GuestRect(x: 100, y: 100, width: 400, height: 300)))
        // Gone during a grace: nothing was shown, nothing to close.
        #expect(t.update(state(secure: false), displayWidth: 1024, displayHeight: 768, now: 3) == .close)
        _ = t.update(state(secure: true), displayWidth: 1024, displayHeight: 768, now: 4)
        #expect(t.update(state(secure: false), displayWidth: 1024, displayHeight: 768, now: 4.2) == nil)
        #expect(t.tick(now: 4.6) == nil)
        #expect(!t.holdsWindows)
        _ = t.update(state(secure: true), displayWidth: 1024, displayHeight: 768, now: 5)
        #expect(t.reset() == nil)
        #expect(!t.holdsWindows)
    }

    /// Quitting Seemless on 'Windows 11' showed the whole-display window for
    /// Windows' "Shutting down" screen.
    @Test func noWindowWhileTheHostStopsTheVM() {
        var t = ZenSecurePromptTracker()
        _ = t.update(state(secure: true, prompt: (528, 303, 456, 376)), displayWidth: 1512, displayHeight: 982, now: 0)
        #expect(t.stopping() == .close)
        #expect(t.update(state(secure: true), displayWidth: 1512, displayHeight: 982, now: 1) == nil)
        #expect(t.tick(now: 2) == nil)
        #expect(t.update(state(secure: true, prompt: (528, 303, 456, 376)), displayWidth: 1512, displayHeight: 982, now: 3) == nil)
        #expect(t.shown == nil)
        // A restarted agent: prompts show again.
        _ = t.reset()
        #expect(t.update(state(secure: true, prompt: (528, 303, 456, 376)), displayWidth: 1512, displayHeight: 982, now: 4)
                == .show(GuestRect(x: 528, y: 303, width: 456, height: 376)))
    }
}
