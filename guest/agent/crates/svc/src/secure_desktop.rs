//! Windows' secure desktop and the UAC prompt on it (agent 0.0.28,
//! owner 2026-12-19: keep `PromptOnSecureDesktop` on; Zen shows only the
//! prompt, cropped from the display, docs/05 "Elevated windows (UAC)").
//!
//! The service runs in session 0, where `OpenInputDesktop` sees session 0's
//! window station, not the console's. So the service starts a watcher in
//! the console session (`seemless-agent-svc desktop-watch`, LocalSystem's
//! token moved to that session; only SYSTEM may open the `Winlogon`
//! desktop). The watcher prints one line on every change and every
//! [`HEARTBEAT`]; the service parses it ([`parse_line`]) and puts it into
//! `SessionState.secure_desktop` / `secure_prompt`.
//!
//! Sans-IO: `win::secure_desktop` reads Windows (the input desktop's name,
//! that desktop's windows) and this module decides ([`watch_for`]).

use std::time::Duration;

use proto::v1::Rect;

/// The watcher's poll interval: a UAC prompt should appear in Zen at once.
pub const POLL: Duration = Duration::from_millis(150);
/// The watcher prints its state at least this often, so a dead pipe is
/// noticed and a missed line repaired.
pub const HEARTBEAT: Duration = Duration::from_secs(2);
/// The name of the secure desktop in `WinSta0`.
pub const SECURE_DESKTOP: &str = "Winlogon";
/// The UAC prompt's process.
pub const CONSENT_EXE: &str = "consent.exe";
/// The prompt's window class (Windows 10 1903 and later, Windows 11).
pub const PROMPT_CLASS: &str = "Credential Dialog Xaml Host";
/// consent.exe's other windows on the secure desktop (the dimmed
/// background and helper windows) start with this.
pub const BACKGROUND_CLASS_PREFIX: &str = "$$$Secure UAP";
/// The smallest believable prompt, in pixels.
pub const MIN_PROMPT: (u32, u32) = (120, 80);

/// What the watcher sees.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct Watch {
    /// The input desktop is the secure desktop.
    pub secure: bool,
    /// The UAC prompt's rectangle, if one is on it.
    pub prompt: Option<PromptRect>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PromptRect {
    pub x: i32,
    pub y: i32,
    pub width: u32,
    pub height: u32,
}

impl PromptRect {
    pub fn to_proto(self) -> Rect {
        Rect { x: self.x, y: self.y, width: self.width, height: self.height }
    }
}

/// One top-level window on the secure desktop, as read.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DesktopWindow {
    /// The process image's file name, e.g. `consent.exe`.
    pub exe: String,
    pub class: String,
    pub visible: bool,
    /// Left, top, right, bottom in physical pixels.
    pub rect: (i32, i32, i32, i32),
}

/// The watcher's decision from the input desktop's name and that desktop's
/// windows (`screen`: the primary display in pixels). `shutting_down`
/// (`GetSystemMetrics(SM_SHUTTINGDOWN)`): Windows' "Shutting down" or
/// "Signing out" screen is on the secure desktop too, and is not reported
/// (Zen showed it as a whole-display window when Seemless quit, 2026-12-19).
pub fn watch_for(desktop_name: &str, windows: &[DesktopWindow], screen: (u32, u32), shutting_down: bool) -> Watch {
    if shutting_down || !desktop_name.eq_ignore_ascii_case(SECURE_DESKTOP) {
        return Watch::default();
    }
    Watch { secure: true, prompt: prompt_rect(windows, screen) }
}

/// The UAC prompt among the secure desktop's windows: a visible window of
/// consent.exe, its dialog class first, never its full-screen background.
pub fn prompt_rect(windows: &[DesktopWindow], screen: (u32, u32)) -> Option<PromptRect> {
    let candidates = windows.iter().filter(|w| {
        w.visible && w.exe.eq_ignore_ascii_case(CONSENT_EXE) && !w.class.starts_with(BACKGROUND_CLASS_PREFIX)
    });
    let mut best: Option<(bool, u64, PromptRect)> = None;
    for w in candidates {
        let Some(r) = rect_of(w.rect) else { continue };
        if r.width < MIN_PROMPT.0 || r.height < MIN_PROMPT.1 {
            continue;
        }
        // Covering (nearly) the whole display: a background, whatever its
        // class. On 'Windows 11' (2026-12-19) consent.exe showed a 1512×934
        // window on a 1512×982 display for 0.15 s before the prompt.
        if screen.0 > 0 && screen.1 > 0 {
            let screen_area = screen.0 as u64 * screen.1 as u64;
            if (r.width as u64 * r.height as u64) * 10 >= screen_area * 9 {
                continue;
            }
        }
        let dialog = w.class == PROMPT_CLASS;
        let area = r.width as u64 * r.height as u64;
        if best.map_or(true, |(d, a, _)| (dialog, area) > (d, a)) {
            best = Some((dialog, area, r));
        }
    }
    best.map(|(_, _, r)| r)
}

fn rect_of((l, t, r, b): (i32, i32, i32, i32)) -> Option<PromptRect> {
    let w = r.checked_sub(l)?;
    let h = b.checked_sub(t)?;
    if w <= 0 || h <= 0 {
        return None;
    }
    Some(PromptRect { x: l, y: t, width: w as u32, height: h as u32 })
}

/// The watcher's line: `secure 0`, `secure 1`, or `secure 1 x y w h`.
pub fn format_line(w: &Watch) -> String {
    match (w.secure, w.prompt) {
        (false, _) => "secure 0".to_owned(),
        (true, None) => "secure 1".to_owned(),
        (true, Some(r)) => format!("secure 1 {} {} {} {}", r.x, r.y, r.width, r.height),
    }
}

/// Reads a watcher line; None for anything else (the service ignores it).
pub fn parse_line(line: &str) -> Option<Watch> {
    let mut parts = line.split_ascii_whitespace();
    if parts.next()? != "secure" {
        return None;
    }
    let secure = match parts.next()? {
        "0" => false,
        "1" => true,
        _ => return None,
    };
    let rest: Vec<&str> = parts.collect();
    let prompt = match rest.as_slice() {
        [] => None,
        [x, y, w, h] if secure => {
            let r = PromptRect { x: x.parse().ok()?, y: y.parse().ok()?, width: w.parse().ok()?, height: h.parse().ok()? };
            if r.width == 0 || r.height == 0 || r.width > 16384 || r.height > 16384 {
                return None;
            }
            Some(r)
        }
        _ => return None,
    };
    Some(Watch { secure, prompt })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn win(exe: &str, class: &str, rect: (i32, i32, i32, i32)) -> DesktopWindow {
        DesktopWindow { exe: exe.into(), class: class.into(), visible: true, rect }
    }

    #[test]
    fn default_desktop_is_not_secure() {
        let w = watch_for("Default", &[win("consent.exe", PROMPT_CLASS, (100, 100, 600, 500))], (1920, 1080), false);
        assert_eq!(w, Watch::default());
    }

    #[test]
    fn the_prompt_is_consents_dialog_not_its_background() {
        let windows = [
            win("consent.exe", "$$$Secure UAP Background Window", (0, 0, 1920, 1080)),
            win("consent.exe", "$$$Secure UAP Dummy Window Class For Interim Dialog", (0, 0, 1920, 1080)),
            win("LogonUI.exe", "Windows.UI.Core.CoreWindow", (0, 0, 1920, 1080)),
            win("consent.exe", "Unknown", (0, 0, 1920, 1030)),
            win("consent.exe", PROMPT_CLASS, (660, 290, 1260, 790)),
        ];
        let w = watch_for("winlogon", &windows, (1920, 1080), false);
        assert!(w.secure);
        assert_eq!(w.prompt, Some(PromptRect { x: 660, y: 290, width: 600, height: 500 }));
    }

    #[test]
    fn nearly_full_screen_consent_windows_are_backgrounds() {
        // Seen on 'Windows 11' before the prompt appeared.
        let w = watch_for("Winlogon", &[win("consent.exe", "Whatever", (0, 0, 1512, 934))], (1512, 982), false);
        assert_eq!(w, Watch { secure: true, prompt: None });
        let w = watch_for("Winlogon", &[win("consent.exe", PROMPT_CLASS, (528, 303, 984, 679))], (1512, 982), false);
        assert_eq!(w.prompt, Some(PromptRect { x: 528, y: 303, width: 456, height: 376 }));
    }

    #[test]
    fn nothing_is_reported_while_windows_shuts_down() {
        let w = watch_for("Winlogon", &[win("consent.exe", PROMPT_CLASS, (528, 303, 984, 679))], (1512, 982), true);
        assert_eq!(w, Watch::default());
    }

    #[test]
    fn secure_without_a_prompt_has_no_rect() {
        // Ctrl+Alt+Del or the lock screen: LogonUI, no consent.exe.
        let w = watch_for("Winlogon", &[win("LogonUI.exe", "Windows.UI.Core.CoreWindow", (0, 0, 800, 600))], (800, 600), false);
        assert_eq!(w, Watch { secure: true, prompt: None });
    }

    #[test]
    fn hidden_tiny_and_full_screen_windows_are_skipped() {
        let mut hidden = win("consent.exe", PROMPT_CLASS, (10, 10, 500, 400));
        hidden.visible = false;
        let windows = [
            hidden,
            win("consent.exe", PROMPT_CLASS, (10, 10, 50, 40)),
            win("consent.exe", "Other", (0, 0, 800, 600)),
            win("consent.exe", PROMPT_CLASS, (300, 300, 200, 200)), // inverted
        ];
        assert_eq!(prompt_rect(&windows, (800, 600)), None);
    }

    #[test]
    fn any_consent_window_will_do_without_the_dialog_class() {
        let windows = [win("Consent.EXE", "SomeFutureClass", (100, 50, 600, 450)), win("consent.exe", "Small", (0, 0, 200, 100))];
        assert_eq!(prompt_rect(&windows, (800, 600)), Some(PromptRect { x: 100, y: 50, width: 500, height: 400 }));
    }

    #[test]
    fn lines_round_trip_and_junk_is_ignored() {
        for w in [
            Watch::default(),
            Watch { secure: true, prompt: None },
            Watch { secure: true, prompt: Some(PromptRect { x: -4, y: 7, width: 600, height: 480 }) },
        ] {
            assert_eq!(parse_line(&format_line(&w)), Some(w));
        }
        for junk in ["", "secure", "secure 2", "secure 0 1 2 3 4", "secure 1 1 2 3", "secure 1 a b c d", "secure 1 0 0 0 10",
                     "secure 1 0 0 99999 10", "hello 1", "secure 1 0 0 10 10 extra"] {
            assert_eq!(parse_line(junk), None, "{junk:?}");
        }
    }
}
