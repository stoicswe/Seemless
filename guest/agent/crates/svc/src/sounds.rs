//! Windows' own sounds (owner, 2026-12-14): off by default, so the only
//! sound from the VM is the programs' audio. Sans-IO: the Windows side
//! (`win/sounds.rs`) reads the registry into a [`UserReading`] /
//! [`MachineReading`], [`plan_user`] / [`plan_machine`] say what to write,
//! and the Windows side writes it. Re-applied at every service start and
//! session agent start, because Windows updates and theme changes reset the
//! scheme (like the power plan, `power.rs`).
//!
//! Silent:
//! - user (HKCU, `HKU\.DEFAULT` for the logon screen, the default profile
//!   for new users): scheme `AppEvents\Schemes` = `.None` and every
//!   `AppEvents\Schemes\Apps\<app>\<event>\.Current` empty (logon, logoff,
//!   unlock, errors, UAC, notifications, …); `Control Panel\Sound` `Beep` and
//!   `ExtendedSounds` = `no` (the default beep); notification sounds off
//!   (`NOC_GLOBAL_SETTING_ALLOW_NOTIFICATION_SOUND` = 0);
//! - machine (HKLM): the startup sound off (`BootAnimation` and the policy
//!   `DisableStartupSound` = 1).
//!
//! Windows' default (the setting turned on): scheme `.Default`, each
//! `.Current` set back to its `.Default`, beeps `yes`, the notification
//! value and the policy removed, `BootAnimation` 0.
//!
//! Volume, endpoints and per-app volume are never touched.

/// The scheme key's default value names the active scheme.
pub const SCHEMES_KEY: &str = r"AppEvents\Schemes";
pub const APPS_KEY: &str = r"AppEvents\Schemes\Apps";
pub const SOUND_KEY: &str = r"Control Panel\Sound";
pub const NOTIFY_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Notifications\Settings";
pub const NOTIFY_SOUND: &str = "NOC_GLOBAL_SETTING_ALLOW_NOTIFICATION_SOUND";
pub const BOOT_ANIMATION_KEY: &str = r"SOFTWARE\Microsoft\Windows\CurrentVersion\Authentication\LogonUI\BootAnimation";
pub const POLICY_KEY: &str = r"SOFTWARE\Microsoft\Windows\CurrentVersion\Policies\System";
pub const STARTUP_SOUND: &str = "DisableStartupSound";
/// `HKLM\SOFTWARE\Seemless\Agent` `SystemSounds`: 1 = Windows' sounds on.
/// Absent = off (the default). Written when the host sends the setting.
pub const SETTING_VALUE: &str = "SystemSounds";
/// `HKLM\SOFTWARE\Seemless\Agent` `MuteToastSounds`: 0 = toasts may sound
/// (only with system sounds on). Absent = muted: the Mac shows the toasts
/// with its own sound, Mac notifications being on by default.
pub const MUTE_TOASTS_VALUE: &str = "MuteToastSounds";

/// From the stored `MuteToastSounds` DWORD (None = absent = muted).
pub fn toasts_muted_from_setting(v: Option<u32>) -> bool {
    v != Some(0)
}

/// What the VM should sound like.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Want {
    /// No Windows sounds (default).
    Silent,
    /// Windows' default scheme.
    WindowsDefault,
}

impl Want {
    /// From the stored setting (`SystemSounds` DWORD; None = absent).
    pub fn from_setting(v: Option<u32>) -> Want {
        if v == Some(1) { Want::WindowsDefault } else { Want::Silent }
    }
    pub fn name(self) -> &'static str {
        match self {
            Want::Silent => "off",
            Want::WindowsDefault => "on (Windows default)",
        }
    }
}

/// One sound event, e.g. `.Default\WindowsLogon` (path under [`APPS_KEY`]).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Event {
    pub path: String,
    /// The `.Current` subkey's default value; None if the subkey is missing.
    pub current: Option<String>,
    /// The `.Default` subkey's default value; None if missing.
    pub default: Option<String>,
}

/// One user hive as read (values that are absent are None).
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct UserReading {
    pub scheme: Option<String>,
    pub events: Vec<Event>,
    pub beep: Option<String>,
    pub extended_sounds: Option<String>,
    pub notification_sound: Option<u32>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct MachineReading {
    pub boot_animation: Option<u32>,
    pub policy: Option<u32>,
}

/// One registry change, relative to the hive being planned for.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Write {
    /// `name` "" is the key's default value; the key is created if missing.
    String { key: String, name: &'static str, value: String },
    Dword { key: String, name: &'static str, value: u32 },
    DeleteValue { key: String, name: &'static str },
}

impl Write {
    pub fn describe(&self) -> String {
        let shown = |n: &str| if n.is_empty() { "(default)".to_string() } else { n.to_string() };
        match self {
            Write::String { key, name, value } => format!(r"{key}\{} = {value:?}", shown(name)),
            Write::Dword { key, name, value } => format!(r"{key}\{} = {value}", shown(name)),
            Write::DeleteValue { key, name } => format!(r"{key}\{} deleted", shown(name)),
        }
    }
}

fn set_string(out: &mut Vec<Write>, key: &str, name: &'static str, have: &Option<String>, want: &str) {
    if have.as_deref() != Some(want) {
        out.push(Write::String { key: key.into(), name, value: want.into() });
    }
}

fn set_dword(out: &mut Vec<Write>, key: &str, name: &'static str, have: Option<u32>, want: u32) {
    if have != Some(want) {
        out.push(Write::Dword { key: key.into(), name, value: want });
    }
}

/// The writes that bring one user hive to `want`; empty when it is there.
/// `mute_toasts`: the toast sound stays off even with Windows' sounds on.
pub fn plan_user(r: &UserReading, want: Want, mute_toasts: bool) -> Vec<Write> {
    let mut out = Vec::new();
    let silent = want == Want::Silent;
    set_string(&mut out, SCHEMES_KEY, "", &r.scheme, if silent { ".None" } else { ".Default" });
    for e in &r.events {
        let target = if silent {
            Some(String::new())
        } else {
            // An event with no `.Default` has no Windows sound: leave it.
            e.default.clone()
        };
        if let Some(t) = target {
            // A missing `.Current` plays nothing; only create it to restore.
            if e.current.is_none() && t.is_empty() {
                continue;
            }
            set_string(&mut out, &format!(r"{APPS_KEY}\{}\.Current", e.path), "", &e.current, &t);
        }
    }
    // Windows writes "No"/"Yes" itself (SPI_SETBEEP from the session agent).
    let yes_no = if silent { "no" } else { "yes" };
    for (name, have) in [("Beep", &r.beep), ("ExtendedSounds", &r.extended_sounds)] {
        if !have.as_deref().is_some_and(|h| h.eq_ignore_ascii_case(yes_no)) {
            out.push(Write::String { key: SOUND_KEY.into(), name, value: yes_no.into() });
        }
    }
    if silent || mute_toasts {
        set_dword(&mut out, NOTIFY_KEY, NOTIFY_SOUND, r.notification_sound, 0);
    } else if r.notification_sound.is_some() {
        out.push(Write::DeleteValue { key: NOTIFY_KEY.into(), name: NOTIFY_SOUND });
    }
    out
}

/// The machine-wide writes (the startup sound).
pub fn plan_machine(r: &MachineReading, want: Want) -> Vec<Write> {
    let mut out = Vec::new();
    match want {
        Want::Silent => {
            set_dword(&mut out, BOOT_ANIMATION_KEY, STARTUP_SOUND, r.boot_animation, 1);
            set_dword(&mut out, POLICY_KEY, STARTUP_SOUND, r.policy, 1);
        }
        Want::WindowsDefault => {
            set_dword(&mut out, BOOT_ANIMATION_KEY, STARTUP_SOUND, r.boot_animation, 0);
            if r.policy.is_some() {
                out.push(Write::DeleteValue { key: POLICY_KEY.into(), name: STARTUP_SOUND });
            }
        }
    }
    out
}

/// One log line for a pass over hive `what`.
pub fn summary(what: &str, want: Want, writes: &[Write], failed: &[String]) -> String {
    let mut s = if writes.is_empty() {
        format!("sounds {}: {what} already set", want.name())
    } else {
        format!("sounds {}: {what}: {} value(s) set", want.name(), writes.len() - failed.len())
    };
    if !failed.is_empty() {
        s.push_str(&format!("; {} failed: {}", failed.len(), failed.join("; ")));
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ev(path: &str, current: Option<&str>, default: Option<&str>) -> Event {
        Event { path: path.into(), current: current.map(Into::into), default: default.map(Into::into) }
    }

    /// A user hive as Windows sets it up (Windows Default scheme).
    fn windows_default() -> UserReading {
        UserReading {
            scheme: Some(".Default".into()),
            events: vec![
                ev(r".Default\WindowsLogon", Some(r"C:\Windows\media\Windows Logon.wav"), Some(r"C:\Windows\media\Windows Logon.wav")),
                ev(r".Default\WindowsUAC", Some(r"C:\Windows\media\Windows User Account Control.wav"), Some(r"C:\Windows\media\Windows User Account Control.wav")),
                ev(r".Default\Notification.Default", Some(r"C:\Windows\media\Windows Notify System Generic.wav"), Some(r"C:\Windows\media\Windows Notify System Generic.wav")),
                ev(r".Default\Close", Some(""), Some("")),
                ev(r"Explorer\Navigating", None, None),
            ],
            beep: Some("yes".into()),
            extended_sounds: Some("yes".into()),
            notification_sound: None,
        }
    }

    fn apply(r: &mut UserReading, writes: &[Write]) {
        for w in writes {
            match w {
                Write::String { key, name, value } => {
                    if key == SCHEMES_KEY {
                        r.scheme = Some(value.clone());
                    } else if key == SOUND_KEY && *name == "Beep" {
                        r.beep = Some(value.clone());
                    } else if key == SOUND_KEY {
                        r.extended_sounds = Some(value.clone());
                    } else {
                        let path = key.strip_prefix(&format!(r"{APPS_KEY}\")).unwrap().strip_suffix(r"\.Current").unwrap();
                        r.events.iter_mut().find(|e| e.path == path).unwrap().current = Some(value.clone());
                    }
                }
                Write::Dword { value, .. } => r.notification_sound = Some(*value),
                Write::DeleteValue { .. } => r.notification_sound = None,
            }
        }
    }

    #[test]
    fn silent_empties_every_sound_and_turns_beeps_and_toasts_off() {
        let r = windows_default();
        let w = plan_user(&r, Want::Silent, true);
        assert!(w.contains(&Write::String { key: SCHEMES_KEY.into(), name: "", value: ".None".into() }));
        for e in [r".Default\WindowsLogon", r".Default\WindowsUAC", r".Default\Notification.Default"] {
            assert!(w.contains(&Write::String { key: format!(r"{APPS_KEY}\{e}\.Current"), name: "", value: String::new() }), "{e}");
        }
        assert!(!w.iter().any(|x| x.describe().contains("Close")), "already empty: no write");
        assert!(!w.iter().any(|x| x.describe().contains("Navigating")), "no .Current key: nothing to silence");
        assert!(w.contains(&Write::String { key: SOUND_KEY.into(), name: "Beep", value: "no".into() }));
        assert!(w.contains(&Write::String { key: SOUND_KEY.into(), name: "ExtendedSounds", value: "no".into() }));
        assert!(w.contains(&Write::Dword { key: NOTIFY_KEY.into(), name: NOTIFY_SOUND, value: 0 }));
        assert_eq!(w.len(), 7);
    }

    #[test]
    fn a_second_pass_changes_nothing() {
        let mut r = windows_default();
        let w = plan_user(&r, Want::Silent, true);
        apply(&mut r, &w);
        assert_eq!(plan_user(&r, Want::Silent, true), vec![]);
        assert_eq!(summary("HKCU", Want::Silent, &[], &[]), "sounds off: HKCU already set");
    }

    #[test]
    fn windows_default_restores_each_current_from_its_default() {
        let mut r = windows_default();
        let silence = plan_user(&r, Want::Silent, true);
        apply(&mut r, &silence);
        // Theme or update reset part of it meanwhile: nothing special needed.
        let w = plan_user(&r, Want::WindowsDefault, false);
        assert!(w.contains(&Write::String { key: SCHEMES_KEY.into(), name: "", value: ".Default".into() }));
        assert!(w.contains(&Write::String {
            key: format!(r"{APPS_KEY}\.Default\WindowsUAC\.Current"),
            name: "",
            value: r"C:\Windows\media\Windows User Account Control.wav".into()
        }));
        assert!(w.contains(&Write::DeleteValue { key: NOTIFY_KEY.into(), name: NOTIFY_SOUND }));
        apply(&mut r, &w);
        assert_eq!(r, windows_default());
        assert_eq!(plan_user(&r, Want::WindowsDefault, false), vec![]);
    }

    #[test]
    fn restoring_leaves_events_without_a_default_alone() {
        let r = UserReading {
            scheme: Some(".None".into()),
            events: vec![ev(r"Custom\Thing", Some(r"C:\mine.wav"), None)],
            ..Default::default()
        };
        let w = plan_user(&r, Want::WindowsDefault, false);
        assert!(!w.iter().any(|x| x.describe().contains("Custom")));
        // ...but silence empties it.
        assert!(plan_user(&r, Want::Silent, true).iter().any(|x| x.describe().contains(r"Custom\Thing")));
    }

    #[test]
    fn machine_plan_sets_and_clears_the_startup_sound() {
        let fresh = MachineReading::default();
        assert_eq!(
            plan_machine(&fresh, Want::Silent),
            vec![
                Write::Dword { key: BOOT_ANIMATION_KEY.into(), name: STARTUP_SOUND, value: 1 },
                Write::Dword { key: POLICY_KEY.into(), name: STARTUP_SOUND, value: 1 },
            ]
        );
        let silent = MachineReading { boot_animation: Some(1), policy: Some(1) };
        assert_eq!(plan_machine(&silent, Want::Silent), vec![]);
        assert_eq!(
            plan_machine(&silent, Want::WindowsDefault),
            vec![
                Write::Dword { key: BOOT_ANIMATION_KEY.into(), name: STARTUP_SOUND, value: 0 },
                Write::DeleteValue { key: POLICY_KEY.into(), name: STARTUP_SOUND },
            ]
        );
    }

    #[test]
    fn beep_values_compare_without_case() {
        let r = UserReading { scheme: Some(".None".into()), beep: Some("No".into()), extended_sounds: Some("no".into()), notification_sound: Some(0), ..Default::default() };
        assert_eq!(plan_user(&r, Want::Silent, true), vec![]);
        let r = UserReading { scheme: Some(".Default".into()), beep: Some("Yes".into()), extended_sounds: Some("YES".into()), ..Default::default() };
        assert_eq!(plan_user(&r, Want::WindowsDefault, false), vec![]);
    }

    #[test]
    fn toast_sound_stays_off_with_mac_notifications() {
        let mut r = windows_default();
        let silence = plan_user(&r, Want::Silent, false);
        apply(&mut r, &silence);
        // Windows' sounds on, toasts muted: everything back but the toast sound.
        let w = plan_user(&r, Want::WindowsDefault, true);
        assert!(!w.iter().any(|x| x.describe().contains(NOTIFY_SOUND)));
        apply(&mut r, &w);
        assert_eq!(r.notification_sound, Some(0));
        assert_eq!(r.scheme.as_deref(), Some(".Default"));
        // Unmuted later: the value goes.
        assert_eq!(plan_user(&r, Want::WindowsDefault, false), vec![Write::DeleteValue { key: NOTIFY_KEY.into(), name: NOTIFY_SOUND }]);
        // Silent ignores the flag.
        assert_eq!(plan_user(&windows_default(), Want::Silent, false), plan_user(&windows_default(), Want::Silent, true));
        assert!(toasts_muted_from_setting(None) && toasts_muted_from_setting(Some(1)) && !toasts_muted_from_setting(Some(0)));
    }

    #[test]
    fn setting_defaults_to_silent() {
        assert_eq!(Want::from_setting(None), Want::Silent);
        assert_eq!(Want::from_setting(Some(0)), Want::Silent);
        assert_eq!(Want::from_setting(Some(1)), Want::WindowsDefault);
        assert_eq!(Want::from_setting(Some(7)), Want::Silent);
    }

    #[test]
    fn summary_reports_failures() {
        let w = vec![Write::Dword { key: "K".into(), name: "V", value: 1 }, Write::Dword { key: "L".into(), name: "W", value: 1 }];
        assert_eq!(summary("HKLM", Want::Silent, &w, &["L\\W: access denied".into()]), "sounds off: HKLM: 1 value(s) set; 1 failed: L\\W: access denied");
    }
}
