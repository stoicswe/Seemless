import CoreGraphics
import Foundation
import Testing
@testable import SeemlessKit

/// WP7.1: game mode enter/leave (docs/05 "Mode transitions").
@Suite struct ZenGameModeTests {
    typealias A = ZenGameMode.Action

    @Test func entersAfterHalfASecondInFront() {
        var g = ZenGameMode()
        #expect(g.foregroundChanged(id: 7, now: 0).isEmpty)
        #expect(g.fullscreenChanged(id: 7, exclusive: false, now: 1) == [.checkAfter(0.5)])
        guard case .checkAfter(let wait)? = g.tick(now: 1.3).first else { Issue.record("no timer"); return }
        #expect(abs(wait - 0.2) < 1e-9)
        #expect(g.tick(now: 1.5) == [.enter(id: 7, resize: true)])
        #expect(g.isActive)
        #expect(g.tick(now: 2).isEmpty)
    }

    @Test func aFullscreenWindowBehindDoesNotEnter() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 3, now: 0)
        #expect(g.fullscreenChanged(id: 7, exclusive: false, now: 0).isEmpty)
        #expect(g.tick(now: 5).isEmpty)
        // Brought to the front: the 500 ms start then.
        #expect(g.foregroundChanged(id: 7, now: 6) == [.checkAfter(0.5)])
        // Away again before it fires: no entry.
        _ = g.foregroundChanged(id: 3, now: 6.2)
        #expect(g.tick(now: 6.5).isEmpty)
        #expect(!g.isActive)
    }

    @Test func exclusiveModeIsNeverResized() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: true, now: 0)
        #expect(g.tick(now: 0.5) == [.enter(id: 7, resize: false)])
        // The game quits: back to Seamless, nothing to restore.
        #expect(g.fullscreenChanged(id: 0, exclusive: false, now: 3) == [.leave(id: 7, restoreDisplay: false)])
    }

    @Test func leavesWhenTheWindowClosesOrGoesWindowed() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: true, now: 0)
        _ = g.tick(now: 0.5)
        #expect(g.windowRemoved(id: 7, now: 1) == [.leave(id: 7, restoreDisplay: false)])
        #expect(!g.isActive)

        var w = ZenGameMode()
        _ = w.foregroundChanged(id: 8, now: 0)
        _ = w.fullscreenChanged(id: 8, exclusive: true, now: 0)
        _ = w.tick(now: 0.5)
        #expect(w.fullscreenChanged(id: 0, exclusive: false, now: 2) == [.leave(id: 8, restoreDisplay: false)])
    }

    @Test func switchingAwayKeepsTheGameFullScreen() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: true, now: 0)
        _ = g.tick(now: 0.5)
        #expect(g.foregroundChanged(id: 0, now: 1).isEmpty, "Cmd-Tab away: Zen's focus sink in front")
        #expect(g.foregroundChanged(id: 4, now: 2).isEmpty, "another program in front")
        #expect(g.active == 7)
    }

    @Test func aResizeTheGameFollowsStaysInGameMode() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: false, now: 0)
        #expect(g.tick(now: 0.5) == [.enter(id: 7, resize: true)])
        // The display changes size: briefly not covering it…
        #expect(g.fullscreenChanged(id: 0, exclusive: false, now: 1) == [.checkAfter(2.5)])
        // …then the game resizes to the new display.
        #expect(g.fullscreenChanged(id: 7, exclusive: false, now: 1.4).isEmpty)
        #expect(g.tick(now: 3.5).isEmpty)
        #expect(g.active == 7)
        // Later losses leave at once (the grace was for the resize only).
        #expect(g.fullscreenChanged(id: 0, exclusive: false, now: 10) == [.leave(id: 7, restoreDisplay: true)])
    }

    @Test func aGameThatDoesNotFollowTheResizeIsLeftAlone() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: false, now: 0)
        _ = g.tick(now: 0.5)
        #expect(g.fullscreenChanged(id: 0, exclusive: false, now: 1) == [.checkAfter(2.5)])
        #expect(g.tick(now: 3.5) == [.leave(id: 7, restoreDisplay: true)])
        #expect(g.keepsDisplay == [7])
        // The display goes back, the window covers it again: game mode
        // without a resize this time.
        #expect(g.fullscreenChanged(id: 7, exclusive: false, now: 4) == [.checkAfter(0.5)])
        #expect(g.tick(now: 4.5) == [.enter(id: 7, resize: false)])
    }

    @Test func theUserLeavingFullScreenIsRespected() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: false, now: 0)
        _ = g.tick(now: 0.5)
        // The game keeps the screen-sized display (as in FineWine): putting
        // it back would resize the game, which would count as the game
        // resizing and enter again.
        #expect(g.userLeftFullScreen(id: 7, now: 2) == [.leave(id: 7, restoreDisplay: false)])
        #expect(g.owesDisplay)
        #expect(g.tick(now: 5).isEmpty, "no automatic re-entry")
        #expect(g.foregroundChanged(id: 7, now: 6).isEmpty)
        // The user enters full screen on it again (Control-Command-F): the
        // display still has the game's size, so leaving later restores it.
        #expect(g.userEnteredFullScreen(id: 7, now: 7).isEmpty)
        #expect(g.active == 7 && g.resized && !g.owesDisplay)
        #expect(g.userLeftFullScreen(id: 7, now: 8) == [.leave(id: 7, restoreDisplay: false)])
        // The game leaves full screen: the display goes back now; when it
        // comes back it is automatic again.
        #expect(g.fullscreenChanged(id: 0, exclusive: false, now: 9) == [.restoreDisplay])
        #expect(!g.owesDisplay)
        #expect(g.fullscreenChanged(id: 7, exclusive: false, now: 10) == [.checkAfter(0.5)])
        #expect(g.tick(now: 10.5) == [.enter(id: 7, resize: true)])
    }

    @Test func aGameInFrontWithoutTheForegroundEnters() {
        // A launcher started the game while the Mac had another app in
        // front: Windows' foreground stayed elsewhere (or on the agent's
        // sink), but the agent reports the game front-most (agent 0.0.32).
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 3, now: 0)
        #expect(g.fullscreenChanged(id: 7, exclusive: false, inFront: true, now: 1) == [.checkAfter(0.5)])
        #expect(g.tick(now: 1.5) == [.enter(id: 7, resize: true)])
        // Older agents never say so: the foreground alone decides.
        var old = ZenGameMode()
        _ = old.foregroundChanged(id: 3, now: 0)
        #expect(old.fullscreenChanged(id: 7, exclusive: false, now: 1).isEmpty)
        #expect(old.tick(now: 3).isEmpty)
        // Something else goes on top before 500 ms: no entry.
        var away = ZenGameMode()
        _ = away.fullscreenChanged(id: 7, exclusive: false, inFront: true, now: 0)
        #expect(away.fullscreenChanged(id: 7, exclusive: false, inFront: false, now: 0.3).isEmpty)
        #expect(away.tick(now: 0.5).isEmpty)
        #expect(!away.isActive)
    }

    @Test func afterTheUserLeftTheGameResizingEntersAgain() {
        var g = ZenGameMode()
        _ = g.fullscreenChanged(id: 7, exclusive: false, inFront: true, now: 0)
        _ = g.tick(now: 0.5)
        _ = g.userLeftFullScreen(id: 7, now: 2)
        // Another window's resize changes nothing.
        #expect(g.windowResized(id: 9, now: 3).isEmpty)
        #expect(g.tick(now: 4).isEmpty)
        // The game resizes its window: the 500 ms start again, no new resize
        // asked for (the display has the game's size), restored on leaving.
        #expect(g.windowResized(id: 7, now: 5) == [.checkAfter(0.5)])
        #expect(g.tick(now: 5.5) == [.enter(id: 7, resize: true)])
        #expect(g.resized)
        // Its own display mode change counts as a resize too.
        var e = ZenGameMode()
        _ = e.fullscreenChanged(id: 7, exclusive: false, inFront: true, now: 0)
        _ = e.tick(now: 0.5)
        _ = e.userLeftFullScreen(id: 7, now: 1)
        #expect(e.fullscreenChanged(id: 7, exclusive: true, inFront: true, now: 2) == [.checkAfter(0.5)])
        #expect(e.tick(now: 2.5) == [.enter(id: 7, resize: false)])
        #expect(e.resized, "the display still has the size asked for first: leaving restores it")
        #expect(e.fullscreenChanged(id: 0, exclusive: false, now: 3) == [.leave(id: 7, restoreDisplay: true)])
    }

    @Test func aGameClosedAfterTheUserLeftGivesTheDisplayBack() {
        var g = ZenGameMode()
        _ = g.fullscreenChanged(id: 7, exclusive: false, inFront: true, now: 0)
        _ = g.tick(now: 0.5)
        _ = g.userLeftFullScreen(id: 7, now: 1)
        #expect(g.windowRemoved(id: 7, now: 2) == [.restoreDisplay])
        // An exclusive game never resized: nothing owed.
        var x = ZenGameMode()
        _ = x.fullscreenChanged(id: 7, exclusive: true, inFront: true, now: 0)
        _ = x.tick(now: 0.5)
        _ = x.userLeftFullScreen(id: 7, now: 1)
        #expect(!x.owesDisplay)
        #expect(x.windowRemoved(id: 7, now: 2).isEmpty)
    }

    @Test func theFullScreenAreaEndsBelowTheCameraHousing() {
        // 14-inch MacBook Pro, measured 2026-12-20: menu bar 33 pt, safe
        // area 32 pt, full-screen windows 1512x949 at y 33; Dock on the left.
        let notch = ZenLetterbox.fullScreenArea(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                                visibleFrame: CGRect(x: 45, y: 0, width: 1467, height: 949), safeAreaTop: 32)
        #expect(notch == CGSize(width: 1512, height: 949))
        // Dock at the bottom: only the top band counts.
        let dockBottom = ZenLetterbox.fullScreenArea(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                                     visibleFrame: CGRect(x: 0, y: 70, width: 1512, height: 879), safeAreaTop: 32)
        #expect(dockBottom == CGSize(width: 1512, height: 949))
        // Menu bar hidden on the desktop: from the safe area.
        let hidden = ZenLetterbox.fullScreenArea(frame: CGRect(x: 0, y: 0, width: 1512, height: 982),
                                                 visibleFrame: CGRect(x: 0, y: 0, width: 1512, height: 982), safeAreaTop: 32)
        #expect(hidden == CGSize(width: 1512, height: 949))
        // No housing (external display, older Macs): the whole screen.
        let plain = ZenLetterbox.fullScreenArea(frame: CGRect(x: 0, y: 0, width: 2560, height: 1440),
                                                visibleFrame: CGRect(x: 0, y: 0, width: 2560, height: 1415), safeAreaTop: 0)
        #expect(plain == CGSize(width: 2560, height: 1440))
        // Windows sees the Space's size, so the letterbox is the identity:
        // a click maps to the same guest pixel, none lands low.
        let s = ZenLetterbox.guestDisplaySize(forScreen: notch, pointsPerPixel: 0.5)
        #expect(s.width == 3024 && s.height == 1898)
        let box = ZenLetterbox(guestWidth: s.width, guestHeight: s.height, view: notch)
        #expect(box.picture == CGRect(origin: .zero, size: notch))
        #expect(box.guestPoint(fromView: CGPoint(x: 756, y: 900)) == CGPoint(x: 1512, y: 1800))
    }

    @Test func aNewSnapshotForgetsAndTheStateIsSentAgain() {
        var g = ZenGameMode()
        _ = g.foregroundChanged(id: 7, now: 0)
        _ = g.fullscreenChanged(id: 7, exclusive: true, now: 0)
        _ = g.tick(now: 0.5)
        // The agent restarted: its snapshot has new ids; game mode ends.
        #expect(g.snapshot(now: 1) == [.leave(id: 7, restoreDisplay: false)])
        #expect(g.fullscreenChanged(id: 2, exclusive: true, now: 1.1).isEmpty, "not in front yet")
        #expect(g.foregroundChanged(id: 2, now: 1.2) == [.checkAfter(0.5)])
        #expect(g.tick(now: 1.7) == [.enter(id: 2, resize: false)])
    }

    @Test func userEnteringFullScreenOnAnOrdinaryWindowIsNotGameMode() {
        var g = ZenGameMode()
        #expect(g.userEnteredFullScreen(id: 3, now: 0).isEmpty)
        #expect(!g.isActive)
    }

    // MARK: Letterbox

    @Test func letterboxKeepsTheAspectRatio() {
        // 800×600 (4:3) on a 1512×982 pt screen: bars left and right.
        let l = ZenLetterbox(guestWidth: 800, guestHeight: 600, view: CGSize(width: 1512, height: 982))
        let r = l.picture
        #expect(abs(r.height - 982) < 0.001)
        #expect(abs(r.width - 1309.333) < 0.01)
        #expect(abs(r.minX - (1512 - r.width) / 2) < 0.001 && r.minY == 0)
        // Wide game on a 16:10 screen: bars top and bottom.
        let wide = ZenLetterbox(guestWidth: 1920, guestHeight: 1080, view: CGSize(width: 1440, height: 900)).picture
        #expect(wide.width == 1440 && abs(wide.height - 810) < 0.001 && abs(wide.minY - 45) < 0.001)
    }

    @Test func letterboxMapsPointsBackToGuestPixels() {
        let l = ZenLetterbox(guestWidth: 800, guestHeight: 600, view: CGSize(width: 1512, height: 982))
        let r = l.picture
        let centre = l.guestPoint(fromView: CGPoint(x: r.midX, y: r.midY))
        #expect(abs(centre.x - 400) < 0.01 && abs(centre.y - 300) < 0.01)
        let topLeft = l.guestPoint(fromView: CGPoint(x: r.minX, y: r.minY))
        #expect(topLeft == .zero)
        // On the bar: clamped to the edge.
        let bar = l.guestPoint(fromView: CGPoint(x: 5, y: 491))
        #expect(bar.x == 0 && abs(bar.y - 300) < 0.5)
        let far = l.guestPoint(fromView: CGPoint(x: 1511, y: 981))
        #expect(far.x == 799 && far.y == 599)
        // Degenerate sizes don't crash.
        #expect(ZenLetterbox(guestWidth: 0, guestHeight: 0, view: .zero).guestPoint(fromView: .zero) == .zero)
    }

    @Test func lowResolutionGamesAreUpscaledWithMetalFX() {
        // 800×600 on a Retina 1512×982 pt screen: 2619×1964 screen pixels.
        let l = ZenLetterbox(guestWidth: 800, guestHeight: 600, view: CGSize(width: 1512, height: 982))
        #expect(l.scaling(backingScale: 2) == .metalFX(width: 2619, height: 1964))
        // The game at the screen's own size: drawn directly.
        let native = ZenLetterbox(guestWidth: 3024, guestHeight: 1964, view: CGSize(width: 1512, height: 982))
        #expect(native.scaling(backingScale: 2) == .direct)
        // Nearly the same size (under 10 % more): directly too.
        let close = ZenLetterbox(guestWidth: 1440, guestHeight: 900, view: CGSize(width: 1512, height: 945))
        #expect(close.scaling(backingScale: 1) == .direct)
        // Larger than the screen: sampled down, never through MetalFX.
        let big = ZenLetterbox(guestWidth: 3840, guestHeight: 2160, view: CGSize(width: 1512, height: 982))
        #expect(big.scaling(backingScale: 2) == .direct)
        #expect(ZenLetterbox(guestWidth: 0, guestHeight: 0, view: .zero).scaling(backingScale: 2) == .direct)
    }

    @Test func gameDisplaySizeIsTheWholeScreen() {
        let std = ZenLetterbox.guestDisplaySize(forScreen: CGSize(width: 1512, height: 982), pointsPerPixel: 1)
        #expect(std.width == 1512 && std.height == 982)
        let retina = ZenLetterbox.guestDisplaySize(forScreen: CGSize(width: 1512, height: 982), pointsPerPixel: 0.5)
        #expect(retina.width == 3024 && retina.height == 1964)
    }
}
