//! Game capture (Game DVR) off where the Xbox Game Bar is not installed
//! (owner, 2026-12-15). The Lean profile removes the Game Bar package, but
//! Windows' game capture still calls `ms-gamingoverlay:` when a game starts,
//! and Windows then asks "Get an app to open this 'ms-gamingoverlay' link".
//!
//! Off:
//! - user (HKCU, and the default profile for new users):
//!   `System\GameConfigStore` `GameDVR_Enabled` = 0 and
//!   `Software\Microsoft\Windows\CurrentVersion\GameDVR` `AppCaptureEnabled` = 0;
//! - machine (HKLM): the policy `SOFTWARE\Policies\Microsoft\Windows\GameDVR`
//!   `AllowGameDVR` = 0, and the marker `SOFTWARE\Seemless\Agent`
//!   `GameDvrPolicy` = 1 saying the agent wrote it.
//!
//! With the Game Bar installed (Lean with Xbox, Fat, or the person installed
//! it from the Store) nothing is forced: the user values are the person's
//! own switches in the Game Bar, and the policy is removed only if the
//! marker says the agent wrote it.
//!
//! Sans-IO like `sounds.rs`: `win::gamedvr` reads the registry, [`plan_user`]
//! / [`plan_machine`] say what to write. Re-applied at every service start
//! and before every session agent start (existing VMs get it too; the Lean
//! recipe's `registry/game-dvr.reg` sets the same values at install).

pub use crate::registry::Write;

/// Installed packages (all users), one subkey per package full name.
pub const PACKAGES_KEY: &str =
    r"SOFTWARE\Classes\Local Settings\Software\Microsoft\Windows\CurrentVersion\AppModel\PackageRepository\Packages";
/// The Xbox Game Bar's package family name prefix (full names are
/// `Microsoft.XboxGamingOverlay_<version>_<arch>__8wekyb3d8bbwe`).
pub const GAME_BAR_PACKAGE: &str = "Microsoft.XboxGamingOverlay_";

pub const CONFIG_STORE_KEY: &str = r"System\GameConfigStore";
pub const DVR_ENABLED: &str = "GameDVR_Enabled";
pub const CAPTURE_KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\GameDVR";
pub const APP_CAPTURE: &str = "AppCaptureEnabled";
pub const POLICY_KEY: &str = r"SOFTWARE\Policies\Microsoft\Windows\GameDVR";
pub const ALLOW_DVR: &str = "AllowGameDVR";
pub const AGENT_KEY: &str = r"SOFTWARE\Seemless\Agent";
/// 1 = the agent wrote `AllowGameDVR` = 0 (so it may remove it again).
pub const MARKER: &str = "GameDvrPolicy";

/// True if any installed package is the Game Bar (`packages`: subkey names
/// of [`PACKAGES_KEY`]).
pub fn game_bar_installed<S: AsRef<str>>(packages: &[S]) -> bool {
    let prefix = GAME_BAR_PACKAGE.to_ascii_lowercase();
    packages.iter().any(|p| p.as_ref().to_ascii_lowercase().starts_with(&prefix))
}

/// One user hive as read (absent values are None).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct UserReading {
    pub dvr_enabled: Option<u32>,
    pub app_capture: Option<u32>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct MachineReading {
    pub policy: Option<u32>,
    pub marker: Option<u32>,
}

fn set_zero(out: &mut Vec<Write>, key: &str, name: &'static str, have: Option<u32>) {
    if have != Some(0) {
        out.push(Write::Dword { key: key.into(), name, value: 0 });
    }
}

/// The writes for one user hive; empty when it is there or the Game Bar is
/// installed (then the values are the person's).
pub fn plan_user(r: &UserReading, game_bar: bool) -> Vec<Write> {
    let mut out = Vec::new();
    if !game_bar {
        set_zero(&mut out, CONFIG_STORE_KEY, DVR_ENABLED, r.dvr_enabled);
        set_zero(&mut out, CAPTURE_KEY, APP_CAPTURE, r.app_capture);
    }
    out
}

/// The machine-wide writes (the policy and its marker).
pub fn plan_machine(r: &MachineReading, game_bar: bool) -> Vec<Write> {
    let mut out = Vec::new();
    if !game_bar {
        set_zero(&mut out, POLICY_KEY, ALLOW_DVR, r.policy);
        if r.marker != Some(1) {
            out.push(Write::Dword { key: AGENT_KEY.into(), name: MARKER, value: 1 });
        }
    } else if r.marker == Some(1) {
        // Ours: give the Game Bar its capture back. A policy someone else
        // set (marker absent) stays.
        if r.policy == Some(0) {
            out.push(Write::DeleteValue { key: POLICY_KEY.into(), name: ALLOW_DVR });
        }
        out.push(Write::DeleteValue { key: AGENT_KEY.into(), name: MARKER });
    }
    out
}

/// One log line for a pass over hive `what`.
pub fn summary(what: &str, game_bar: bool, writes: &[Write], failed: &[String]) -> String {
    let state = if game_bar { "Game Bar installed, left alone" } else { "no Game Bar, capture off" };
    let mut s = if writes.is_empty() {
        format!("game dvr ({state}): {what} already set")
    } else {
        let w: Vec<String> = writes.iter().map(Write::describe).collect();
        format!("game dvr ({state}): {what}: {}", w.join(", "))
    };
    if !failed.is_empty() {
        s.push_str(&format!("; {} failed: {}", failed.len(), failed.join("; ")));
    }
    s
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn game_bar_is_found_by_package_family_case_insensitively() {
        let lean = ["Microsoft.WindowsStore_22409.1401.5.0_arm64__8wekyb3d8bbwe", "Microsoft.Xbox.TCUI_1.24.10001.0_arm64__8wekyb3d8bbwe"];
        assert!(!game_bar_installed(&lean));
        assert!(!game_bar_installed::<&str>(&[]));
        assert!(game_bar_installed(&["microsoft.xboxgamingoverlay_7.325.7221.0_arm64__8wekyb3d8bbwe"]));
        // Not the Game Bar: the speech overlay and the callable UI.
        assert!(!game_bar_installed(&["Microsoft.XboxSpeechToTextOverlay_1.97.17002.0_arm64__8wekyb3d8bbwe", "Microsoft.XboxGameCallableUI_1000.26100.1.0_neutral_neutral_cw5n1h2txyewy"]));
    }

    #[test]
    fn without_game_bar_both_user_values_go_to_zero_once() {
        // Windows' defaults: GameDVR_Enabled 1, AppCaptureEnabled absent.
        let r = UserReading { dvr_enabled: Some(1), app_capture: None };
        let w = plan_user(&r, false);
        assert_eq!(
            w,
            vec![
                Write::Dword { key: CONFIG_STORE_KEY.into(), name: DVR_ENABLED, value: 0 },
                Write::Dword { key: CAPTURE_KEY.into(), name: APP_CAPTURE, value: 0 },
            ]
        );
        assert!(plan_user(&UserReading { dvr_enabled: Some(0), app_capture: Some(0) }, false).is_empty());
        assert!(summary("user", false, &w, &[]).contains(r"System\GameConfigStore\GameDVR_Enabled = 0"));
    }

    #[test]
    fn with_game_bar_user_values_are_the_persons() {
        assert!(plan_user(&UserReading { dvr_enabled: Some(1), app_capture: Some(1) }, true).is_empty());
        assert!(plan_user(&UserReading { dvr_enabled: Some(0), app_capture: None }, true).is_empty());
    }

    #[test]
    fn without_game_bar_the_policy_is_set_and_marked() {
        let w = plan_machine(&MachineReading::default(), false);
        assert_eq!(
            w,
            vec![
                Write::Dword { key: POLICY_KEY.into(), name: ALLOW_DVR, value: 0 },
                Write::Dword { key: AGENT_KEY.into(), name: MARKER, value: 1 },
            ]
        );
        assert!(plan_machine(&MachineReading { policy: Some(0), marker: Some(1) }, false).is_empty());
        // The image recipe sets the policy without the marker: only the marker is added.
        assert_eq!(plan_machine(&MachineReading { policy: Some(0), marker: None }, false), vec![Write::Dword { key: AGENT_KEY.into(), name: MARKER, value: 1 }]);
        assert_eq!(summary("HKLM", false, &[], &[]), "game dvr (no Game Bar, capture off): HKLM already set");
    }

    #[test]
    fn game_bar_installed_later_gets_our_policy_removed_but_not_someone_elses() {
        let ours = MachineReading { policy: Some(0), marker: Some(1) };
        assert_eq!(
            plan_machine(&ours, true),
            vec![Write::DeleteValue { key: POLICY_KEY.into(), name: ALLOW_DVR }, Write::DeleteValue { key: AGENT_KEY.into(), name: MARKER }]
        );
        assert!(plan_machine(&MachineReading { policy: Some(0), marker: None }, true).is_empty(), "an admin's policy stays");
        // Someone turned it back on after us: keep their value, drop our marker.
        assert_eq!(plan_machine(&MachineReading { policy: Some(1), marker: Some(1) }, true), vec![Write::DeleteValue { key: AGENT_KEY.into(), name: MARKER }]);
        assert!(plan_machine(&MachineReading::default(), true).is_empty());
    }

    #[test]
    fn second_pass_after_writing_changes_nothing() {
        let mut m = MachineReading { policy: Some(1), marker: None };
        for w in plan_machine(&m, false) {
            match w {
                Write::Dword { name: ALLOW_DVR, value, .. } => m.policy = Some(value),
                Write::Dword { name: MARKER, value, .. } => m.marker = Some(value),
                other => panic!("{other:?}"),
            }
        }
        assert_eq!(m, MachineReading { policy: Some(0), marker: Some(1) });
        assert!(plan_machine(&m, false).is_empty());
    }
}
