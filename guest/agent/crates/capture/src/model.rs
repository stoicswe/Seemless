//! The atlas's rules that need no Windows (sans-IO, tested on the Mac):
//! the host's lease, when a window counts as ready, how to nudge one that
//! is not, and the `AtlasFrame` reports.

use std::collections::BTreeMap;
use std::time::{Duration, Instant};

use proto::v1::{AtlasEntry, AtlasFrame, Rect, Size};

use crate::layout::{Layout, Slot};

/// The host renews `SetAtlas{enabled: true}` at least this often…
pub const RENEW: Duration = Duration::from_secs(2);
/// …and the agent takes the overlay down this long after the last renewal.
pub const LEASE: Duration = Duration::from_secs(6);

/// Whether the host still wants the atlas.
#[derive(Debug, Default)]
pub struct Lease {
    until: Option<Instant>,
}

impl Lease {
    pub fn renew(&mut self, now: Instant) {
        self.until = Some(now + LEASE);
    }
    pub fn end(&mut self) {
        self.until = None;
    }
    pub fn held(&self, now: Instant) -> bool {
        self.until.is_some_and(|t| now < t)
    }
    /// Held before but expired now: ends it and says so once.
    pub fn expired(&mut self, now: Instant) -> bool {
        if self.until.is_some_and(|t| now >= t) {
            self.until = None;
            return true;
        }
        false
    }
}

/// After this long without a real (not all-transparent) frame, ask the
/// window to repaint…
pub const NUDGE_AFTER: Duration = Duration::from_millis(500);
/// …and after this long, start its capture again (S5: a first frame can be
/// all zeros and a window that does not repaint sends nothing more).
pub const RESTART_AFTER: Duration = Duration::from_secs(2);
/// Restarts before giving up on a window until it changes size.
pub const MAX_RESTARTS: u32 = 3;

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub enum Nudge {
    /// `RedrawWindow` the window.
    Repaint,
    /// Close and recreate its capture session.
    Restart,
}

/// Readiness of one window's capture: ready once a frame with any opaque
/// pixel arrived.
#[derive(Debug, Clone)]
pub struct Readiness {
    ready: bool,
    since: Instant,
    repainted: bool,
    restarts: u32,
}

impl Readiness {
    pub fn new(now: Instant) -> Self {
        Self { ready: false, since: now, repainted: false, restarts: 0 }
    }
    pub fn ready(&self) -> bool {
        self.ready
    }
    /// A frame arrived; `transparent`: every sampled pixel had alpha 0.
    pub fn frame(&mut self, transparent: bool) {
        if !transparent {
            self.ready = true;
        }
    }
    /// The capture starts over (resize, restart): not ready until a new frame.
    pub fn reset(&mut self, now: Instant) {
        self.ready = false;
        self.since = now;
        self.repainted = false;
    }
    /// Repaints and every restart came to nothing: its WGC frames stay
    /// transparent (a per-pixel-alpha layered window, Ubisoft Connect's
    /// `uplay_start`, 2026-12-20), so it is drawn with `PrintWindow`.
    pub fn stuck(&self, now: Instant) -> bool {
        !self.ready && self.restarts >= MAX_RESTARTS && now.saturating_duration_since(self.since) >= RESTART_AFTER
    }
    /// What to do now for a window that is not ready yet.
    pub fn nudge(&mut self, now: Instant) -> Option<Nudge> {
        if self.ready {
            return None;
        }
        let waited = now.saturating_duration_since(self.since);
        if waited >= RESTART_AFTER && self.restarts < MAX_RESTARTS {
            self.restarts += 1;
            self.since = now;
            self.repainted = false;
            return Some(Nudge::Restart);
        }
        if waited >= NUDGE_AFTER && !self.repainted {
            self.repainted = true;
            return Some(Nudge::Repaint);
        }
        None
    }
}

/// First wait before WGC is asked again for a window it refused.
pub const RETRY_FIRST: Duration = Duration::from_millis(500);
/// Longest wait between tries.
pub const RETRY_MAX: Duration = Duration::from_secs(5);

/// A window WGC refused to capture (`E_INVALIDARG` for a window not shown
/// yet: Ubisoft Connect's, 2026-12-20, stayed black in Zen for good). It is
/// asked again with backoff while it stays listed with the same HWND.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Refused {
    pub hwnd: u64,
    tries: u32,
    next: Instant,
}

impl Refused {
    pub fn new(hwnd: u64, now: Instant) -> Self {
        Self { hwnd, tries: 1, next: now + RETRY_FIRST }
    }
    /// Time to ask again.
    pub fn due(&self, now: Instant) -> bool {
        now >= self.next
    }
    /// Refused again: wait twice as long (at most [`RETRY_MAX`]).
    pub fn again(&mut self, now: Instant) {
        self.tries += 1;
        let wait = RETRY_FIRST.saturating_mul(1 << (self.tries - 1).min(8)).min(RETRY_MAX);
        self.next = now + wait;
    }
    pub fn tries(&self) -> u32 {
        self.tries
    }
    /// Refused this often: drawn with `PrintWindow` instead.
    pub fn give_up(&self) -> bool {
        self.tries >= GDI_AFTER_TRIES
    }
}

/// WGC refusals (about 3.5 s) before a window is drawn with `PrintWindow`.
pub const GDI_AFTER_TRIES: u32 = 4;
/// A `PrintWindow`-drawn window is drawn again this often.
pub const GDI_INTERVAL: Duration = Duration::from_millis(100);
/// Largest window drawn with `PrintWindow` (each side).
pub const GDI_MAX_SIDE: u32 = 8192;

/// `PrintWindow` leaves alpha undefined (often 0). The atlas swapchain
/// ignores alpha today; every pixel is made opaque so nothing that reads
/// it later takes the window for empty.
pub fn make_opaque(bgra: &mut [u8]) {
    for p in bgra.chunks_exact_mut(4) {
        p[3] = 255;
    }
}

/// What the atlas shows, as last reported to the host.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
struct Report {
    shown: bool,
    size: (u32, u32),
    entries: BTreeMap<u64, (u32, u32, u32, u32, u32, u32)>,
    dropped: Vec<u64>,
}

/// Builds `AtlasFrame`s: one whenever what the host must know changed.
#[derive(Debug, Default)]
pub struct Reporter {
    serial: u64,
    last: Option<Report>,
}

impl Reporter {
    /// Forget what was sent (a new host): the next call reports in full.
    pub fn reset(&mut self) {
        self.last = None;
    }

    /// After a present. `content`: each ready window's content size, whose
    /// pixels are in the presented buffer (and the other buffer too: the
    /// caller reports a window only once both buffers have it, see
    /// [`settled`]). `shown == false` is sent before the overlay goes away,
    /// so no host samples the desktop as the atlas.
    pub fn after_present(&mut self, shown: bool, layout: &Layout, content: &BTreeMap<u64, (u32, u32)>) -> Option<AtlasFrame> {
        self.serial += 1;
        let r = Self::build(shown, layout, content);
        self.emit(r)
    }

    /// Before a present that may move windows or clear the atlas (WP5.4,
    /// docs/05 "What per-app hosts need from tier 1", item 3). Withdraws
    /// every reported window whose pixels the present will not keep in
    /// place: windows whose slot or size changed (not in `content`, see
    /// [`settled`]), and all of them when `clearing`. Never adds a window:
    /// its pixels are not there yet. Send the frame before presenting, so
    /// the host holds those windows' last picture instead of sampling a
    /// rectangle that is about to hold another window.
    pub fn before_present(&mut self, layout: &Layout, content: &BTreeMap<u64, (u32, u32)>, clearing: bool) -> Option<AtlasFrame> {
        let last = self.last.clone()?;
        if !last.shown {
            return None;
        }
        let none = BTreeMap::new();
        let now = Self::build(true, layout, if clearing { &none } else { content });
        let mut r = last.clone();
        r.entries.retain(|id, e| now.entries.get(id) == Some(e));
        if r == last {
            return None;
        }
        self.serial += 1;
        self.emit(r)
    }

    fn build(shown: bool, layout: &Layout, content: &BTreeMap<u64, (u32, u32)>) -> Report {
        let mut r = Report { shown, size: layout.size(), dropped: layout.dropped().to_vec(), ..Default::default() };
        if shown {
            for (id, s) in layout.slots() {
                if let Some(&(w, h)) = content.get(&id)
                    && s.fits(w, h)
                {
                    r.entries.insert(id, (s.x, s.y, s.w, s.h, w, h));
                }
            }
        } else {
            r.dropped.clear();
        }
        r
    }

    fn emit(&mut self, r: Report) -> Option<AtlasFrame> {
        if self.last.as_ref() == Some(&r) {
            return None;
        }
        let frame = AtlasFrame {
            serial: self.serial,
            entries: r
                .entries
                .iter()
                .map(|(&id, &(x, y, w, h, cw, ch))| AtlasEntry {
                    id,
                    atlas_rect: Some(Rect { x: x as i32, y: y as i32, width: w, height: h }),
                    content_size: Some(Size { width: cw, height: ch }),
                })
                .collect(),
            dropped: r.dropped.clone(),
            atlas_size: Some(Size { width: r.size.0, height: r.size.1 }),
            shown: r.shown,
        };
        self.last = Some(r);
        Some(frame)
    }
}

/// The windows whose pixels sit in both swapchain buffers at their current
/// slot and size. `held`: per window, the slot and content size both
/// buffers hold (set once a copy reached the second buffer).
pub fn settled(layout: &Layout, held: &BTreeMap<u64, (Slot, (u32, u32))>, content: &BTreeMap<u64, (u32, u32)>) -> BTreeMap<u64, (u32, u32)> {
    content
        .iter()
        .filter(|(id, c)| layout.slot(**id).is_some_and(|s| held.get(id) == Some(&(s, **c))))
        .map(|(id, c)| (*id, *c))
        .collect()
}

/// Whether a sampled BGRA block counts as "nothing drawn yet".
pub fn all_transparent(bgra: &[u8]) -> bool {
    bgra.chunks_exact(4).all(|p| p[3] == 0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn lease_expires_once() {
        let t0 = Instant::now();
        let mut l = Lease::default();
        assert!(!l.held(t0) && !l.expired(t0));
        l.renew(t0);
        assert!(l.held(t0 + RENEW));
        assert!(!l.expired(t0 + LEASE - Duration::from_millis(1)));
        assert!(l.expired(t0 + LEASE));
        assert!(!l.expired(t0 + LEASE * 2));
        l.renew(t0);
        l.end();
        assert!(!l.held(t0) && !l.expired(t0 + LEASE));
    }

    #[test]
    fn readiness_repaints_then_restarts_then_gives_up() {
        let t0 = Instant::now();
        let mut r = Readiness::new(t0);
        r.frame(true);
        assert!(!r.ready());
        assert_eq!(r.nudge(t0 + Duration::from_millis(100)), None);
        assert_eq!(r.nudge(t0 + NUDGE_AFTER), Some(Nudge::Repaint));
        assert_eq!(r.nudge(t0 + NUDGE_AFTER), None, "one repaint per wait");
        let mut t = t0;
        for _ in 0..MAX_RESTARTS {
            t += RESTART_AFTER;
            assert_eq!(r.nudge(t), Some(Nudge::Restart));
        }
        t += RESTART_AFTER;
        assert_eq!(r.nudge(t), Some(Nudge::Repaint));
        assert_eq!(r.nudge(t + RESTART_AFTER), None);
        r.frame(false);
        assert!(r.ready());
        assert_eq!(r.nudge(t + RESTART_AFTER * 9), None);
        r.reset(t);
        assert!(!r.ready());
    }

    #[test]
    fn readiness_is_stuck_after_the_last_restart() {
        let t0 = Instant::now();
        let mut r = Readiness::new(t0);
        r.frame(true);
        let mut t = t0;
        for _ in 0..MAX_RESTARTS {
            assert!(!r.stuck(t));
            t += RESTART_AFTER;
            r.nudge(t);
        }
        assert!(!r.stuck(t + RESTART_AFTER - Duration::from_millis(1)));
        assert!(r.stuck(t + RESTART_AFTER));
        r.frame(false);
        assert!(!r.stuck(t + RESTART_AFTER * 5));
    }

    #[test]
    fn refused_windows_go_to_print_window_after_a_few_tries() {
        let t0 = Instant::now();
        let mut r = Refused::new(1, t0);
        let mut t = t0;
        while !r.give_up() {
            t += Duration::from_secs(5);
            r.again(t);
        }
        assert_eq!(r.tries(), GDI_AFTER_TRIES);
        let mut px = vec![1, 2, 3, 0, 4, 5, 6, 7];
        make_opaque(&mut px);
        assert_eq!(px, [1, 2, 3, 255, 4, 5, 6, 255]);
    }

    /// Ask 3: a window that moves is withdrawn before the present that moves
    /// it, and comes back only after both buffers hold it at the new slot.
    #[test]
    fn moving_windows_are_withdrawn_before_the_present() {
        let mut l = Layout::new(2560, 1440);
        l.arrange(&[(1, 800, 600), (2, 800, 600)]);
        let mut content = BTreeMap::from([(1, (800, 600)), (2, (800, 600))]);
        let mut held: BTreeMap<u64, (Slot, (u32, u32))> =
            l.slots().map(|(id, s)| (id, (s, content[&id]))).collect();
        let mut rep = Reporter::default();
        assert_eq!(rep.before_present(&l, &settled(&l, &held, &content), false), None, "nothing reported yet");
        let f1 = rep.after_present(true, &l, &settled(&l, &held, &content)).unwrap();
        assert_eq!(f1.entries.len(), 2);
        assert_eq!(rep.before_present(&l, &settled(&l, &held, &content), false), None, "nothing moves");

        // Window 1 grows: its slot changes, window 2 keeps its own.
        let old = l.slot(1).unwrap();
        content.insert(1, (1000, 700));
        l.arrange(&[(1, 1000, 700), (2, 800, 600)]);
        assert_ne!(l.slot(1), Some(old));
        assert_eq!(l.slot(2), Some(held[&2].0), "window 2 keeps its slot");
        let pre = rep.before_present(&l, &settled(&l, &held, &content), false).expect("withdrawal first");
        assert!(pre.serial > f1.serial);
        assert_eq!(pre.entries.iter().map(|e| e.id).collect::<Vec<_>>(), [2]);
        // The present after it: window 1 is in one buffer only, still withheld.
        assert_eq!(rep.after_present(true, &l, &settled(&l, &held, &content)), None);
        // Second buffer done: window 1 is back at its new slot.
        held.insert(1, (l.slot(1).unwrap(), (1000, 700)));
        let back = rep.after_present(true, &l, &settled(&l, &held, &content)).unwrap();
        assert!(back.serial > pre.serial);
        let e1 = back.entries.iter().find(|e| e.id == 1).unwrap();
        assert_eq!(e1.atlas_rect.unwrap().x as u32, l.slot(1).unwrap().x);

        // A clear (display resize) withdraws everyone first; never adds.
        let clear = rep.before_present(&l, &settled(&l, &held, &content), true).unwrap();
        assert!(clear.shown && clear.entries.is_empty());
        assert_eq!(rep.before_present(&l, &settled(&l, &held, &content), true), None);
    }

    #[test]
    fn transparency_check() {
        assert!(all_transparent(&[1, 2, 3, 0, 9, 9, 9, 0]));
        assert!(!all_transparent(&[0, 0, 0, 0, 0, 0, 0, 255]));
    }

    #[test]
    fn reports_only_changes_and_only_ready_windows() {
        let mut l = Layout::new(1920, 1080);
        l.arrange(&[(1, 800, 600), (2, 400, 300), (3, 5000, 10)]);
        let mut rep = Reporter::default();
        let mut content = BTreeMap::new();
        content.insert(1, (800, 600));
        let f = rep.after_present(true, &l, &content).expect("first report");
        assert!(f.shown);
        assert_eq!(f.entries.len(), 1);
        assert_eq!(f.entries[0].id, 1);
        assert_eq!(f.entries[0].content_size, Some(Size { width: 800, height: 600 }));
        assert_eq!(f.dropped, [3]);
        assert_eq!(f.atlas_size, Some(Size { width: 1920, height: 1080 }));
        assert_eq!(rep.after_present(true, &l, &content), None, "nothing changed");
        content.insert(2, (400, 300));
        let f2 = rep.after_present(true, &l, &content).unwrap();
        assert!(f2.serial > f.serial);
        assert_eq!(f2.entries.len(), 2);
        // Content bigger than the slot (resize not placed yet) is not reported.
        content.insert(2, (900, 300));
        assert_eq!(rep.after_present(true, &l, &content).unwrap().entries.len(), 1);
        let hidden = rep.after_present(false, &l, &content).unwrap();
        assert!(!hidden.shown && hidden.entries.is_empty() && hidden.dropped.is_empty());
        rep.reset();
        assert!(rep.after_present(false, &l, &content).is_some(), "a new host gets a full report");
    }

    #[test]
    fn refused_windows_are_asked_again_with_backoff() {
        let t0 = Instant::now();
        let mut r = Refused::new(0x1234, t0);
        assert!(!r.due(t0));
        assert!(r.due(t0 + RETRY_FIRST));
        let mut t = t0 + RETRY_FIRST;
        let mut waits = Vec::new();
        for _ in 0..6 {
            r.again(t);
            let mut w = Duration::ZERO;
            while !r.due(t + w) {
                w += Duration::from_millis(250);
            }
            waits.push(w);
            t += w;
        }
        assert_eq!(waits, [1000, 2000, 4000, 5000, 5000, 5000].map(Duration::from_millis));
        assert_eq!(r.tries(), 7);
    }
}
