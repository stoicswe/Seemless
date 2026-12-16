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
        #expect(g.userLeftFullScreen(id: 7, now: 2) == [.leave(id: 7, restoreDisplay: true)])
        #expect(g.tick(now: 5).isEmpty, "no automatic re-entry")
        #expect(g.foregroundChanged(id: 7, now: 6).isEmpty)
        // The user enters full screen on it again (Control-Command-F).
        #expect(g.userEnteredFullScreen(id: 7, now: 7).isEmpty)
        #expect(g.active == 7 && !g.resized)
        _ = g.userLeftFullScreen(id: 7, now: 8)
        // The game leaves full screen and comes back: automatic again.
        _ = g.fullscreenChanged(id: 0, exclusive: false, now: 9)
        #expect(g.fullscreenChanged(id: 7, exclusive: false, now: 10) == [.checkAfter(0.5)])
        #expect(g.tick(now: 10.5) == [.enter(id: 7, resize: true)])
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
