//! Game capture off where the Game Bar is not installed (plan:
//! `crate::gamedvr`).
//!
//! - [`apply_machine_wide`] at every service start: HKLM (policy and its
//!   marker) and the default profile (new users).
//! - [`apply_for_user`] with the console user's token before the session
//!   agent starts.

use windows_sys::Win32::Foundation::{ERROR_SUCCESS, HANDLE};
use windows_sys::Win32::System::Registry::{RegCloseKey, RegOpenCurrentUser, HKEY, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WRITE};

use super::sounds::{get_dword, subkeys, with_default_profile, with_user, write};
use crate::gamedvr::{self, MachineReading, UserReading, Write};

/// Is the Xbox Game Bar installed (for any user)?
pub fn game_bar_installed() -> bool {
    gamedvr::game_bar_installed(&subkeys(HKEY_LOCAL_MACHINE, gamedvr::PACKAGES_KEY))
}

pub fn read_user(root: HKEY) -> UserReading {
    UserReading {
        dvr_enabled: get_dword(root, gamedvr::CONFIG_STORE_KEY, gamedvr::DVR_ENABLED),
        app_capture: get_dword(root, gamedvr::CAPTURE_KEY, gamedvr::APP_CAPTURE),
    }
}

pub fn read_machine() -> MachineReading {
    MachineReading {
        policy: get_dword(HKEY_LOCAL_MACHINE, gamedvr::POLICY_KEY, gamedvr::ALLOW_DVR),
        marker: get_dword(HKEY_LOCAL_MACHINE, gamedvr::AGENT_KEY, gamedvr::MARKER),
    }
}

fn run(root: HKEY, what: &str, game_bar: bool, writes: Vec<Write>) -> String {
    let failed: Vec<String> = writes.iter().filter_map(|w| write(root, w).err()).collect();
    gamedvr::summary(what, game_bar, &writes, &failed)
}

fn apply_user_root(root: HKEY, what: &str, game_bar: bool) -> String {
    run(root, what, game_bar, gamedvr::plan_user(&read_user(root), game_bar))
}

/// HKLM and the default profile. One line each.
pub fn apply_machine_wide() -> Vec<String> {
    let game_bar = game_bar_installed();
    let mut lines = vec![run(HKEY_LOCAL_MACHINE, "HKLM", game_bar, gamedvr::plan_machine(&read_machine(), game_bar))];
    if !game_bar {
        lines.push(with_default_profile("game dvr", |h| apply_user_root(h, "default profile", game_bar)));
    }
    lines
}

/// The user behind `token` (their HKCU), as that user.
pub fn apply_for_user(token: HANDLE) -> String {
    let game_bar = game_bar_installed();
    with_user("game dvr", token, |key| apply_user_root(key, "user", game_bar))
}

/// `seemless-agent-svc gamedvr [apply]`: prints the state of HKLM and the
/// calling user's HKCU (applying to both first with `apply`).
pub fn cli(apply: bool) {
    let game_bar = game_bar_installed();
    if apply {
        for l in apply_machine_wide() {
            println!("{l}");
        }
        let mut key: HKEY = std::ptr::null_mut();
        if unsafe { RegOpenCurrentUser(KEY_READ | KEY_WRITE, &mut key) } == ERROR_SUCCESS {
            println!("{}", apply_user_root(key, "HKCU", game_bar));
            unsafe { RegCloseKey(key) };
        }
    }
    let m = read_machine();
    println!("Game Bar installed: {game_bar}");
    println!("HKLM {}\\{}: {:?}; marker {}\\{}: {:?}", gamedvr::POLICY_KEY, gamedvr::ALLOW_DVR, m.policy, gamedvr::AGENT_KEY, gamedvr::MARKER, m.marker);
    let mut key: HKEY = std::ptr::null_mut();
    if unsafe { RegOpenCurrentUser(KEY_READ, &mut key) } == ERROR_SUCCESS {
        let u = read_user(key);
        unsafe { RegCloseKey(key) };
        println!("HKCU {}: {:?}; {}: {:?}", gamedvr::DVR_ENABLED, u.dvr_enabled, gamedvr::APP_CAPTURE, u.app_capture);
    }
}
