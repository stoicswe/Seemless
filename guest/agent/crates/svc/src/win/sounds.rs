//! Windows' own sounds on the registry (plan: `crate::sounds`).
//!
//! - [`apply_machine_wide`] at every service start and on a setting change:
//!   HKLM (startup sound), `HKU\.DEFAULT` (logon screen) and the default
//!   profile `C:\Users\Default\NTUSER.DAT` (new users), loaded for a moment.
//! - [`apply_for_user`] with the console user's token before the session
//!   agent starts, and on a setting change.
//! - The setting lives in `HKLM\SOFTWARE\Seemless\Agent` `SystemSounds`
//!   (absent = off), written when the host's `SetHostInfo` carries it.

use std::ptr::{null, null_mut};

use windows_sys::Win32::Foundation::{CloseHandle, ERROR_SUCCESS, HANDLE};
use windows_sys::Win32::Security::{ImpersonateLoggedOnUser, RevertToSelf};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegCreateKeyExW, RegDeleteKeyValueW, RegEnumKeyExW, RegGetValueW, RegLoadKeyW, RegOpenCurrentUser,
    RegOpenKeyExW, RegSetValueExW, RegUnLoadKeyW, HKEY, HKEY_LOCAL_MACHINE, HKEY_USERS, KEY_READ, KEY_WRITE, REG_DWORD,
    REG_EXPAND_SZ, REG_OPTION_NON_VOLATILE, REG_SZ, RRF_NOEXPAND, RRF_RT_REG_DWORD, RRF_RT_REG_EXPAND_SZ, RRF_RT_REG_SZ,
};
use windows_sys::Win32::System::RemoteDesktop::{WTSGetActiveConsoleSessionId, WTSQueryUserToken};

use crate::sounds::{self, Event, MachineReading, UserReading, Want, Write};
use transport::win::wide;

const AGENT_KEY: &str = r"SOFTWARE\Seemless\Agent";
/// Where the default profile is loaded while it is changed.
const DEFAULT_MOUNT: &str = "SeemlessDefaultUser";

fn get_string(root: HKEY, key: &str, name: &str) -> Option<String> {
    let (k, v) = (wide(key), wide(name));
    let mut buf = vec![0u16; 1024];
    let mut bytes = (buf.len() * 2) as u32;
    // Unexpanded: `.Default` sounds are `%SystemRoot%\media\...` (REG_EXPAND_SZ).
    let flags = RRF_RT_REG_SZ | RRF_RT_REG_EXPAND_SZ | RRF_NOEXPAND;
    let r = unsafe { RegGetValueW(root, k.as_ptr(), v.as_ptr(), flags, null_mut(), buf.as_mut_ptr().cast(), &mut bytes) };
    if r != ERROR_SUCCESS {
        return None;
    }
    let len = (bytes as usize / 2).saturating_sub(1);
    Some(String::from_utf16_lossy(&buf[..len.min(buf.len())]))
}

pub(super) fn get_dword(root: HKEY, key: &str, name: &str) -> Option<u32> {
    let (k, v) = (wide(key), wide(name));
    let mut out = 0u32;
    let mut bytes = 4u32;
    let r = unsafe { RegGetValueW(root, k.as_ptr(), v.as_ptr(), RRF_RT_REG_DWORD, null_mut(), (&mut out as *mut u32).cast(), &mut bytes) };
    (r == ERROR_SUCCESS).then_some(out)
}

pub(super) fn subkeys(root: HKEY, key: &str) -> Vec<String> {
    let k = wide(key);
    let mut h: HKEY = null_mut();
    if unsafe { RegOpenKeyExW(root, k.as_ptr(), 0, KEY_READ, &mut h) } != ERROR_SUCCESS {
        return Vec::new();
    }
    let mut names = Vec::new();
    for i in 0..4096u32 {
        let mut buf = [0u16; 256];
        let mut len = buf.len() as u32;
        let r = unsafe { RegEnumKeyExW(h, i, buf.as_mut_ptr(), &mut len, null_mut(), null_mut(), null_mut(), null_mut()) };
        if r != ERROR_SUCCESS {
            break;
        }
        names.push(String::from_utf16_lossy(&buf[..len as usize]));
    }
    unsafe { RegCloseKey(h) };
    names
}

pub(super) fn write(root: HKEY, w: &Write) -> Result<(), String> {
    let set = |key: &str, name: &str, kind: u32, data: &[u8]| -> Result<(), String> {
        let k = wide(key);
        let mut h: HKEY = null_mut();
        let r = unsafe { RegCreateKeyExW(root, k.as_ptr(), 0, null(), REG_OPTION_NON_VOLATILE, KEY_WRITE, null(), &mut h, null_mut()) };
        if r != ERROR_SUCCESS {
            return Err(format!("{key}: open failed ({r})"));
        }
        let n = wide(name);
        let r = unsafe { RegSetValueExW(h, n.as_ptr(), 0, kind, data.as_ptr(), data.len() as u32) };
        unsafe { RegCloseKey(h) };
        if r == ERROR_SUCCESS { Ok(()) } else { Err(format!("{key}\\{name}: set failed ({r})")) }
    };
    match w {
        Write::String { key, name, value } => {
            let data: Vec<u8> = wide(value).iter().flat_map(|c| c.to_le_bytes()).collect();
            let kind = if value.contains('%') { REG_EXPAND_SZ } else { REG_SZ };
            set(key, name, kind, &data)
        }
        Write::Dword { key, name, value } => set(key, name, REG_DWORD, &value.to_le_bytes()),
        Write::DeleteValue { key, name } => {
            let (k, n) = (wide(key), wide(name));
            let r = unsafe { RegDeleteKeyValueW(root, k.as_ptr(), n.as_ptr()) };
            // 2 = already gone.
            if r == ERROR_SUCCESS || r == 2 { Ok(()) } else { Err(format!("{key}\\{name}: delete failed ({r})")) }
        }
    }
}

/// One user hive (HKCU, `HKU\.DEFAULT`, the loaded default profile).
pub fn read_user(root: HKEY) -> UserReading {
    let mut events = Vec::new();
    for app in subkeys(root, sounds::APPS_KEY) {
        for event in subkeys(root, &format!(r"{}\{app}", sounds::APPS_KEY)) {
            let base = format!(r"{}\{app}\{event}", sounds::APPS_KEY);
            events.push(Event {
                path: format!(r"{app}\{event}"),
                current: get_string(root, &format!(r"{base}\.Current"), ""),
                default: get_string(root, &format!(r"{base}\.Default"), ""),
            });
        }
    }
    UserReading {
        scheme: get_string(root, sounds::SCHEMES_KEY, ""),
        events,
        beep: get_string(root, sounds::SOUND_KEY, "Beep"),
        extended_sounds: get_string(root, sounds::SOUND_KEY, "ExtendedSounds"),
        notification_sound: get_dword(root, sounds::NOTIFY_KEY, sounds::NOTIFY_SOUND),
    }
}

fn run(root: HKEY, what: &str, want: Want, writes: Vec<Write>) -> String {
    let failed: Vec<String> = writes.iter().filter_map(|w| write(root, w).err()).collect();
    sounds::summary(what, want, &writes, &failed)
}

fn apply_user_root(root: HKEY, what: &str, want: Want) -> String {
    let writes = sounds::plan_user(&read_user(root), want, toasts_muted());
    run(root, what, want, writes)
}

pub fn read_machine() -> MachineReading {
    MachineReading {
        boot_animation: get_dword(HKEY_LOCAL_MACHINE, sounds::BOOT_ANIMATION_KEY, sounds::STARTUP_SOUND),
        policy: get_dword(HKEY_LOCAL_MACHINE, sounds::POLICY_KEY, sounds::STARTUP_SOUND),
    }
}

/// The stored setting.
pub fn setting() -> Want {
    Want::from_setting(get_dword(HKEY_LOCAL_MACHINE, AGENT_KEY, sounds::SETTING_VALUE))
}

/// The toast sound stays off (the Mac's notifications sound instead).
pub fn toasts_muted() -> bool {
    sounds::toasts_muted_from_setting(get_dword(HKEY_LOCAL_MACHINE, AGENT_KEY, sounds::MUTE_TOASTS_VALUE))
}

/// Stores the host's settings; true if either changed.
pub fn store_setting(want: Want, mute_toasts: bool) -> Result<bool, String> {
    let have = get_dword(HKEY_LOCAL_MACHINE, AGENT_KEY, sounds::SETTING_VALUE);
    let have_mute = get_dword(HKEY_LOCAL_MACHINE, AGENT_KEY, sounds::MUTE_TOASTS_VALUE);
    let value = if want == Want::WindowsDefault { 1 } else { 0 };
    let mute = u32::from(mute_toasts);
    if have == Some(value) && have_mute == Some(mute) {
        return Ok(false);
    }
    write(HKEY_LOCAL_MACHINE, &Write::Dword { key: AGENT_KEY.into(), name: sounds::SETTING_VALUE, value })?;
    write(HKEY_LOCAL_MACHINE, &Write::Dword { key: AGENT_KEY.into(), name: sounds::MUTE_TOASTS_VALUE, value: mute })?;
    Ok(true)
}

/// HKLM, the logon screen's hive and the default profile. One line each.
pub fn apply_machine_wide(want: Want) -> Vec<String> {
    let mut lines = vec![run(HKEY_LOCAL_MACHINE, "HKLM", want, sounds::plan_machine(&read_machine(), want))];
    let mut h: HKEY = null_mut();
    let k = wide(".DEFAULT");
    if unsafe { RegOpenKeyExW(HKEY_USERS, k.as_ptr(), 0, KEY_READ | KEY_WRITE, &mut h) } == ERROR_SUCCESS {
        lines.push(apply_user_root(h, r"HKU\.DEFAULT", want));
        unsafe { RegCloseKey(h) };
    } else {
        lines.push(r"sounds: HKU\.DEFAULT not opened".into());
    }
    lines.push(apply_default_profile(want));
    lines
}

/// `C:\Users\Default\NTUSER.DAT`, the template for users created later.
fn apply_default_profile(want: Want) -> String {
    with_default_profile("sounds", |h| apply_user_root(h, "default profile", want))
}

/// Loads the default profile for a moment and runs `f` on it (`what`
/// prefixes the lines when it can't be loaded).
pub(super) fn with_default_profile(what: &str, f: impl FnOnce(HKEY) -> String) -> String {
    for p in ["SeBackupPrivilege", "SeRestorePrivilege"] {
        if let Err(e) = super::system::enable_privilege(p) {
            return format!("{what}: default profile skipped: {e}");
        }
    }
    let drive = std::env::var("SystemDrive").unwrap_or_else(|_| "C:".into());
    let file = format!(r"{drive}\Users\Default\NTUSER.DAT");
    let (mount, path) = (wide(DEFAULT_MOUNT), wide(&file));
    let r = unsafe { RegLoadKeyW(HKEY_USERS, mount.as_ptr(), path.as_ptr()) };
    if r != ERROR_SUCCESS {
        return format!("{what}: default profile {file} not loaded ({r})");
    }
    let mut h: HKEY = null_mut();
    let line = if unsafe { RegOpenKeyExW(HKEY_USERS, mount.as_ptr(), 0, KEY_READ | KEY_WRITE, &mut h) } == ERROR_SUCCESS {
        let line = f(h);
        unsafe { RegCloseKey(h) };
        line
    } else {
        format!("{what}: default profile not opened")
    };
    let r = unsafe { RegUnLoadKeyW(HKEY_USERS, mount.as_ptr()) };
    if r != ERROR_SUCCESS { format!("{line} (unload failed: {r})") } else { line }
}

/// Runs `f` on the HKCU of the user behind `token`, as that user.
pub(super) fn with_user(what: &str, token: HANDLE, f: impl FnOnce(HKEY) -> String) -> String {
    if unsafe { ImpersonateLoggedOnUser(token) } == 0 {
        return format!("{what}: ImpersonateLoggedOnUser failed ({})", std::io::Error::last_os_error());
    }
    let mut key: HKEY = null_mut();
    let err = unsafe { RegOpenCurrentUser(KEY_READ | KEY_WRITE, &mut key) };
    let line = if err != 0 {
        format!("{what}: RegOpenCurrentUser failed ({err})")
    } else {
        let line = f(key);
        unsafe { RegCloseKey(key) };
        line
    };
    unsafe { RevertToSelf() };
    line
}

/// The user behind `token` (their HKCU), as that user.
pub fn apply_for_user(token: HANDLE, want: Want) -> String {
    with_user("sounds", token, |key| apply_user_root(key, "user", want))
}

/// The signed-in console user, if any (after a setting change).
pub fn apply_for_console_user(want: Want) -> Option<String> {
    let session = unsafe { WTSGetActiveConsoleSessionId() };
    let mut token: HANDLE = null_mut();
    if session == u32::MAX || unsafe { WTSQueryUserToken(session, &mut token) } == 0 {
        return None;
    }
    let line = apply_for_user(token, want);
    unsafe { CloseHandle(token) };
    Some(line)
}

/// A host `SetHostInfo` carried the setting: store it and apply it now.
pub fn host_setting(want: Want, mute_toasts: bool) -> Vec<String> {
    match store_setting(want, mute_toasts) {
        Ok(false) => Vec::new(),
        Ok(true) => {
            let toasts = if mute_toasts { "muted (Mac notifications on)" } else { "with system sounds" };
            let mut lines = vec![format!("sounds: the host set Windows system sounds {}, toast sound {toasts}", want.name())];
            lines.extend(apply_machine_wide(want));
            lines.extend(apply_for_console_user(want));
            lines
        }
        Err(e) => vec![format!("sounds: setting not stored: {e}")],
    }
}

/// `seemless-agent-svc sounds [off|on]`: prints the state of HKLM and the
/// calling user's HKCU (and applies `off`/`on` to both first).
pub fn cli(apply: Option<Want>) {
    if let Some(want) = apply {
        match store_setting(want, toasts_muted()) {
            Ok(_) => {}
            Err(e) => eprintln!("setting not stored: {e}"),
        }
        for l in apply_machine_wide(want) {
            println!("{l}");
        }
        let mut key: HKEY = null_mut();
        if unsafe { RegOpenCurrentUser(KEY_READ | KEY_WRITE, &mut key) } == 0 {
            println!("{}", apply_user_root(key, "HKCU", want));
            unsafe { RegCloseKey(key) };
        }
    }
    println!("setting: {} ({}\\{} = {:?}); toast sound muted: {}", setting().name(), AGENT_KEY, sounds::SETTING_VALUE, get_dword(HKEY_LOCAL_MACHINE, AGENT_KEY, sounds::SETTING_VALUE), toasts_muted());
    let m = read_machine();
    println!("HKLM startup sound: BootAnimation {:?}, policy {:?}", m.boot_animation, m.policy);
    let mut key: HKEY = null_mut();
    if unsafe { RegOpenCurrentUser(KEY_READ, &mut key) } == 0 {
        let u = read_user(key);
        unsafe { RegCloseKey(key) };
        let sounding: Vec<&Event> = u.events.iter().filter(|e| e.current.as_deref().is_some_and(|c| !c.is_empty())).collect();
        println!(
            "HKCU scheme {:?}; {} events, {} with a sound; Beep {:?}, ExtendedSounds {:?}; notification sound {:?}",
            u.scheme,
            u.events.len(),
            sounding.len(),
            u.beep,
            u.extended_sounds,
            u.notification_sound
        );
        for e in sounding {
            println!("  {} = {}", e.path, e.current.as_deref().unwrap_or(""));
        }
    }
}
