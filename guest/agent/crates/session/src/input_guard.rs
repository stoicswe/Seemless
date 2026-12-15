//! Real input only, guest side (docs/spikes/real-input-only.md §7, docs/06
//! "Session agent: injected input"; owner, 2026-12-15, non-optional).
//!
//! The session agent installs low-level keyboard and mouse hooks
//! ([`crate::win_input_guard`]) and drops every event Windows marks as
//! injected (`LLKHF_INJECTED` / `LLMHF_INJECTED`, which also cover the
//! lower-integrity variants): `SendInput`, `keybd_event`, `mouse_event`,
//! AutoHotkey, guest macro and autoclicker tools, the On-Screen Keyboard.
//! Input from Seemless arrives through QEMU's USB keyboard and tablet,
//! i.e. the HID class driver, and is never marked injected.
//!
//! One exception: the agent's own empty mouse event that gives it the right
//! to bring a window to the front (WP5.3, `Activation::InputGrant`). It
//! carries a per-run secret in `dwExtraInfo` and is a pure move with no
//! button, wheel or key; anything else carrying the secret is still dropped.
//!
//! Limits (said, not hidden): a kernel driver can inject input without the
//! flag; a process that reads the agent's memory (the user is an
//! administrator in the guest) can learn the secret and pass one empty
//! move, which does nothing; Windows skips a hook that takes longer than
//! `LowLevelHooksTimeout` and removes it after repeated timeouts, so the
//! hook thread is time-critical and reinstalls its hooks periodically.
//!
//! This module is the decision, sans-IO and tested on the Mac.

use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};

/// `KBDLLHOOKSTRUCT.flags`: injected (any integrity level).
pub const LLKHF_INJECTED: u32 = 0x10;
/// `KBDLLHOOKSTRUCT.flags`: injected from a lower integrity level.
pub const LLKHF_LOWER_IL_INJECTED: u32 = 0x02;
/// `MSLLHOOKSTRUCT.flags`: injected (any integrity level).
pub const LLMHF_INJECTED: u32 = 0x01;
/// `MSLLHOOKSTRUCT.flags`: injected from a lower integrity level.
pub const LLMHF_LOWER_IL_INJECTED: u32 = 0x02;

/// `WM_MOUSEMOVE`, the only message the agent's own grant produces.
pub const WM_MOUSEMOVE: u32 = 0x0200;

/// What the hook does with one event.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Verdict {
    /// From a device (QEMU's USB keyboard or tablet): passes.
    Device,
    /// The agent's own foreground grant: passes.
    OwnGrant,
    /// Injected by software: dropped.
    Injected,
}

impl Verdict {
    pub fn passes(self) -> bool {
        self != Verdict::Injected
    }
}

/// A per-run value for `dwExtraInfo` on the agent's own grant. Seeded from
/// the OS's random source (std's `RandomState`), never zero.
pub fn new_secret() -> usize {
    let mut h = RandomState::new().build_hasher();
    h.write_u32(std::process::id());
    (h.finish() as usize) | 1
}

/// A keyboard event (`WH_KEYBOARD_LL`).
pub fn keyboard(flags: u32) -> Verdict {
    if flags & (LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED) != 0 { Verdict::Injected } else { Verdict::Device }
}

/// A mouse event (`WH_MOUSE_LL`): `message` is the hook's wParam,
/// `mouse_data` the wheel or X-button data, `extra` the event's `dwExtraInfo`.
pub fn mouse(message: u32, flags: u32, mouse_data: u32, extra: usize, secret: usize) -> Verdict {
    if flags & (LLMHF_INJECTED | LLMHF_LOWER_IL_INJECTED) == 0 {
        return Verdict::Device;
    }
    if secret != 0 && extra == secret && message == WM_MOUSEMOVE && mouse_data == 0 {
        return Verdict::OwnGrant;
    }
    Verdict::Injected
}

/// Counts for the log: how much was dropped, so a guest macro tool shows
/// up in `agent.log` without one line per event.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Counts {
    pub device: u64,
    pub own: u64,
    pub dropped_keys: u64,
    pub dropped_mouse: u64,
}

impl Counts {
    pub fn note(&mut self, v: Verdict, keyboard: bool) {
        match v {
            Verdict::Device => self.device += 1,
            Verdict::OwnGrant => self.own += 1,
            Verdict::Injected if keyboard => self.dropped_keys += 1,
            Verdict::Injected => self.dropped_mouse += 1,
        }
    }

    /// A log line if anything was dropped since `before`.
    pub fn report(&self, before: &Counts) -> Option<String> {
        let keys = self.dropped_keys - before.dropped_keys;
        let mouse = self.dropped_mouse - before.dropped_mouse;
        if keys == 0 && mouse == 0 {
            return None;
        }
        Some(format!(
            "real input: dropped {keys} injected key event(s) and {mouse} injected mouse event(s) (SendInput, macro or autoclicker tools); {} device events passed",
            self.device - before.device
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const WM_LBUTTONDOWN: u32 = 0x0201;
    const WM_MOUSEWHEEL: u32 = 0x020A;

    #[test]
    fn device_input_passes() {
        assert_eq!(keyboard(0), Verdict::Device);
        assert_eq!(keyboard(0x80), Verdict::Device); // LLKHF_UP
        assert_eq!(keyboard(0x01 | 0x20), Verdict::Device); // extended, alt down
        assert_eq!(mouse(WM_LBUTTONDOWN, 0, 0, 0, 7), Verdict::Device);
        assert_eq!(mouse(WM_MOUSEWHEEL, 0, 120 << 16, 0, 7), Verdict::Device);
    }

    #[test]
    fn injected_input_is_dropped() {
        assert_eq!(keyboard(LLKHF_INJECTED), Verdict::Injected);
        assert_eq!(keyboard(LLKHF_INJECTED | LLKHF_LOWER_IL_INJECTED), Verdict::Injected);
        assert_eq!(keyboard(LLKHF_LOWER_IL_INJECTED), Verdict::Injected);
        assert_eq!(mouse(WM_LBUTTONDOWN, LLMHF_INJECTED, 0, 0, 7), Verdict::Injected);
        assert_eq!(mouse(WM_MOUSEMOVE, LLMHF_INJECTED, 0, 0, 7), Verdict::Injected);
        assert_eq!(mouse(WM_MOUSEMOVE, LLMHF_LOWER_IL_INJECTED, 0, 0, 7), Verdict::Injected);
    }

    #[test]
    fn only_the_agents_own_empty_move_passes() {
        let s = new_secret();
        assert_eq!(mouse(WM_MOUSEMOVE, LLMHF_INJECTED, 0, s, s), Verdict::OwnGrant);
        // The secret on a click, a wheel turn or with data: dropped.
        assert_eq!(mouse(WM_LBUTTONDOWN, LLMHF_INJECTED, 0, s, s), Verdict::Injected);
        assert_eq!(mouse(WM_MOUSEWHEEL, LLMHF_INJECTED, 120 << 16, s, s), Verdict::Injected);
        assert_eq!(mouse(WM_MOUSEMOVE, LLMHF_INJECTED, 1, s, s), Verdict::Injected);
        // A wrong or missing secret.
        assert_eq!(mouse(WM_MOUSEMOVE, LLMHF_INJECTED, 0, s ^ 2, s), Verdict::Injected);
        assert_eq!(mouse(WM_MOUSEMOVE, LLMHF_INJECTED, 0, 0, 0), Verdict::Injected);
    }

    #[test]
    fn secrets_are_random_and_nonzero() {
        let a = new_secret();
        let b = new_secret();
        assert_ne!(a, 0);
        assert_ne!(a, b);
    }

    #[test]
    fn counts_report_only_drops() {
        let mut c = Counts::default();
        let start = c;
        c.note(Verdict::Device, true);
        c.note(Verdict::OwnGrant, false);
        assert_eq!(c.report(&start), None);
        c.note(Verdict::Injected, true);
        c.note(Verdict::Injected, false);
        c.note(Verdict::Injected, false);
        let line = c.report(&start).unwrap();
        assert!(line.contains("dropped 1 injected key event(s) and 2 injected mouse event(s)"), "{line}");
        assert!(line.contains("1 device events passed"), "{line}");
    }
}
