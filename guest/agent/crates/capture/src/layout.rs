//! Where each captured window goes in the atlas (sans-IO, tested on the Mac).
//!
//! The atlas is the overlay's swapchain, the size of the guest display
//! (docs/05, S5). Each window gets a slot at least as large as its captured
//! content, rounded up so that small resizes keep the slot. Placement is
//! "lowest, then leftmost free position" over the corners of the slots
//! already placed. A window that no longer fits its slot is placed again
//! without moving the others; only when something does not fit at all is the
//! whole atlas repacked (tallest first), and the repack is kept only if it
//! fits more windows (exact sizes, no rounding). What still does not fit is
//! `dropped`.

use std::collections::BTreeMap;

/// Gap between slots and around the edge, in pixels (keeps bilinear
/// sampling on the Mac from bleeding a neighbour in).
pub const PAD: u32 = 2;
/// Slots are rounded up to this many pixels in each direction.
pub const GRAIN: u32 = 32;
/// Most windows captured at once. More are dropped (the host keeps their
/// last picture); far above what fits on a display anyway.
pub const MAX_SLOTS: usize = 64;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Slot {
    pub x: u32,
    pub y: u32,
    pub w: u32,
    pub h: u32,
}

impl Slot {
    fn overlaps(&self, o: &Slot) -> bool {
        // With the pad between them.
        self.x < o.x + o.w + PAD && o.x < self.x + self.w + PAD && self.y < o.y + o.h + PAD && o.y < self.y + self.h + PAD
    }
    pub fn fits(&self, w: u32, h: u32) -> bool {
        w <= self.w && h <= self.h
    }
}

#[derive(Debug, Default)]
pub struct Layout {
    width: u32,
    height: u32,
    slots: BTreeMap<u64, Slot>,
    dropped: Vec<u64>,
}

fn round_up(v: u32, limit: u32) -> u32 {
    v.div_ceil(GRAIN).saturating_mul(GRAIN).min(limit).max(v)
}

impl Layout {
    pub fn new(width: u32, height: u32) -> Self {
        Self { width, height, ..Default::default() }
    }

    pub fn size(&self) -> (u32, u32) {
        (self.width, self.height)
    }

    /// The atlas changed size: every slot is placed again on the next
    /// [`Layout::arrange`].
    pub fn resize(&mut self, width: u32, height: u32) {
        if (width, height) != (self.width, self.height) {
            self.width = width;
            self.height = height;
            self.slots.clear();
        }
    }

    pub fn slot(&self, id: u64) -> Option<Slot> {
        self.slots.get(&id).copied()
    }

    pub fn slots(&self) -> impl Iterator<Item = (u64, Slot)> + '_ {
        self.slots.iter().map(|(id, s)| (*id, *s))
    }

    /// Windows that wanted a slot in the last arrange and did not get one.
    pub fn dropped(&self) -> &[u64] {
        &self.dropped
    }

    /// Give every `(id, width, height)` a slot, keeping slots that still fit.
    /// Windows not listed lose theirs. Zero sizes get no slot and are not
    /// counted as dropped (nothing to show yet).
    pub fn arrange(&mut self, wants: &[(u64, u32, u32)]) {
        let wants: Vec<(u64, u32, u32)> = {
            let mut seen = std::collections::HashSet::new();
            wants.iter().copied().filter(|(id, w, h)| *w > 0 && *h > 0 && seen.insert(*id)).collect()
        };
        self.slots.retain(|id, s| wants.iter().any(|(i, w, h)| i == id && s.fits(*w, *h)));
        let mut over: Vec<u64> = wants.iter().skip(MAX_SLOTS).map(|(id, _, _)| *id).collect();
        let wants = &wants[..wants.len().min(MAX_SLOTS)];
        for &(id, w, h) in wants {
            if self.slots.contains_key(&id) {
                continue;
            }
            if let Some(s) = self.find(w, h, &self.slots, true) {
                self.slots.insert(id, s);
            }
        }
        let missing = wants.iter().filter(|(id, _, _)| !self.slots.contains_key(id)).count();
        if missing > 0 {
            // Repack everything, tallest first; keep it only if it fits more.
            let mut order: Vec<&(u64, u32, u32)> = wants.iter().collect();
            order.sort_by(|a, b| b.2.cmp(&a.2).then(b.1.cmp(&a.1)).then(a.0.cmp(&b.0)));
            let mut packed = BTreeMap::new();
            for &&(id, w, h) in &order {
                if let Some(s) = self.find(w, h, &packed, false) {
                    packed.insert(id, s);
                }
            }
            if packed.len() > self.slots.len() {
                self.slots = packed;
            }
        }
        let mut dropped: Vec<u64> = wants.iter().filter(|(id, _, _)| !self.slots.contains_key(id)).map(|(id, _, _)| *id).collect();
        dropped.append(&mut over);
        self.dropped = dropped;
    }

    /// The lowest, then leftmost, free spot for a `w`×`h` window; `round`:
    /// prefer a slot rounded up to [`GRAIN`] (not in a repack, which is
    /// for fitting as much as possible).
    fn find(&self, w: u32, h: u32, placed: &BTreeMap<u64, Slot>, round: bool) -> Option<Slot> {
        if w + 2 * PAD > self.width || h + 2 * PAD > self.height {
            return None;
        }
        let (sw, sh) = if round { (round_up(w, self.width - 2 * PAD), round_up(h, self.height - 2 * PAD)) } else { (w, h) };
        let mut candidates = vec![(PAD, PAD)];
        for s in placed.values() {
            candidates.push((s.x + s.w + PAD, s.y));
            candidates.push((s.x, s.y + s.h + PAD));
            candidates.push((PAD, s.y + s.h + PAD));
        }
        candidates.sort_by_key(|&(x, y)| (y, x));
        candidates.dedup();
        for (x, y) in candidates {
            // Try the rounded slot first, then the exact size.
            for (cw, ch) in [(sw, sh), (w, h)] {
                let s = Slot { x, y, w: cw, h: ch };
                if x + cw + PAD <= self.width && y + ch + PAD <= self.height && !placed.values().any(|p| p.overlaps(&s)) {
                    return Some(s);
                }
            }
        }
        None
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn no_overlaps(l: &Layout) {
        let v: Vec<Slot> = l.slots().map(|(_, s)| s).collect();
        for (i, a) in v.iter().enumerate() {
            assert!(a.x >= PAD && a.y >= PAD && a.x + a.w + PAD <= l.width && a.y + a.h + PAD <= l.height, "{a:?} outside");
            for b in &v[i + 1..] {
                assert!(!a.overlaps(b), "{a:?} overlaps {b:?}");
            }
        }
    }

    #[test]
    fn places_side_by_side_then_below() {
        let mut l = Layout::new(1920, 1080);
        l.arrange(&[(1, 800, 600), (2, 800, 600), (3, 800, 300)]);
        assert_eq!(l.slot(1).map(|s| (s.x, s.y)), Some((PAD, PAD)));
        assert_eq!(l.slot(2).map(|s| s.y), Some(PAD));
        assert!(l.slot(3).unwrap().y > 600);
        assert!(l.slot(1).unwrap().fits(800, 600));
        assert!(l.dropped().is_empty());
        no_overlaps(&l);
    }

    #[test]
    fn small_resizes_keep_the_slot_and_others_never_move() {
        let mut l = Layout::new(1920, 1080);
        l.arrange(&[(1, 790, 590), (2, 400, 300)]);
        let (a, b) = (l.slot(1).unwrap(), l.slot(2).unwrap());
        l.arrange(&[(1, 800, 600), (2, 400, 300)]);
        assert_eq!(l.slot(1), Some(a), "grew within the rounding");
        // Much bigger: window 1 moves, window 2 stays.
        l.arrange(&[(1, 1000, 700), (2, 400, 300)]);
        assert_eq!(l.slot(2), Some(b));
        assert!(l.slot(1).unwrap().fits(1000, 700));
        no_overlaps(&l);
    }

    #[test]
    fn gone_windows_free_their_slot() {
        let mut l = Layout::new(1000, 700);
        l.arrange(&[(1, 900, 600)]);
        l.arrange(&[(2, 900, 600)]);
        assert_eq!(l.slot(1), None);
        assert!(l.slot(2).is_some());
    }

    #[test]
    fn repacks_when_needed_and_drops_what_cannot_fit() {
        let mut l = Layout::new(1000, 1000);
        // Window 1 sits where window 3 needs to go once window 2 is gone.
        l.arrange(&[(2, 400, 400), (1, 300, 300)]);
        let kept = l.slot(1).unwrap();
        assert!(kept.x > PAD);
        l.arrange(&[(1, 300, 300), (3, 990, 690)]);
        assert!(l.slot(3).is_some(), "repack fitted both: {:?}", l.dropped());
        assert_ne!(l.slot(1), Some(kept), "moved by the repack");
        no_overlaps(&l);
        l.arrange(&[(1, 300, 300), (3, 990, 690), (4, 2000, 10), (5, 0, 0)]);
        assert_eq!(l.dropped(), [4]);
        assert_eq!(l.slot(5), None);
        assert_eq!(l.slot(4), None);
    }

    #[test]
    fn a_window_as_big_as_the_atlas_fits_alone() {
        let mut l = Layout::new(1280, 720);
        l.arrange(&[(1, 1280 - 2 * PAD, 720 - 2 * PAD)]);
        assert_eq!(l.slot(1), Some(Slot { x: PAD, y: PAD, w: 1276, h: 716 }));
        l.arrange(&[(1, 1280, 720)]);
        assert_eq!(l.dropped(), [1]);
    }

    #[test]
    fn resize_replaces_everything_and_caps_the_count() {
        let mut l = Layout::new(4000, 4000);
        let many: Vec<_> = (1..=70).map(|i| (i, 100, 100)).collect();
        l.arrange(&many);
        assert_eq!(l.slots().count(), MAX_SLOTS);
        assert_eq!(l.dropped().len(), 6);
        l.resize(500, 500);
        assert_eq!(l.slots().count(), 0);
        l.arrange(&many);
        no_overlaps(&l);
        assert_eq!(l.slots().count(), 16, "4x4 of 100+pad (rounded to 128) in 500");
    }
}
