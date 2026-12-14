//! Applies [`crate::power`] to the active power scheme (powrprof), turns
//! hibernation off (`powercfg /hibernate off`) and the user's screen saver
//! off. Run at every service start; `seemless-agent-svc power` prints the
//! values (the acceptance dump).

use std::os::windows::process::CommandExt;
use std::path::PathBuf;
use std::process::{Command, Stdio};
use std::ptr::null_mut;

use windows_sys::core::GUID;
use windows_sys::Win32::Foundation::{HANDLE, LocalFree};
use windows_sys::Win32::Security::{ImpersonateLoggedOnUser, RevertToSelf};
use windows_sys::Win32::System::Power::{
    GetPwrCapabilities, PowerGetActiveScheme, PowerReadACValueIndex, PowerReadDCValueIndex, PowerSetActiveScheme,
    PowerWriteACValueIndex, PowerWriteDCValueIndex, SYSTEM_POWER_CAPABILITIES,
};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegOpenCurrentUser, RegSetKeyValueW, HKEY, KEY_SET_VALUE, REG_SZ,
};
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

use crate::power::{self, Guid, Reading, Setting, Source};
use transport::win::wide;

fn guid(g: Guid) -> GUID {
    GUID { data1: g.0, data2: g.1, data3: g.2, data4: g.3 }
}

struct Scheme(*mut GUID);

impl Scheme {
    fn active() -> Result<Self, String> {
        let mut p: *mut GUID = null_mut();
        let err = unsafe { PowerGetActiveScheme(null_mut(), &mut p) };
        if err != 0 || p.is_null() {
            return Err(format!("PowerGetActiveScheme failed ({err})"));
        }
        Ok(Scheme(p))
    }

    fn read(&self, s: &Setting, source: Source) -> Reading {
        let (sub, set) = (guid(s.subgroup), guid(s.setting));
        let mut v = 0u32;
        let err = unsafe {
            match source {
                Source::Ac => PowerReadACValueIndex(null_mut(), self.0, &sub, &set, &mut v),
                Source::Dc => PowerReadDCValueIndex(null_mut(), self.0, &sub, &set, &mut v),
            }
        };
        if err == 0 { Reading::Value(v) } else { Reading::Missing(err) }
    }

    fn write(&self, s: &Setting, source: Source) -> u32 {
        let (sub, set) = (guid(s.subgroup), guid(s.setting));
        unsafe {
            match source {
                Source::Ac => PowerWriteACValueIndex(null_mut(), self.0, &sub, &set, s.target),
                Source::Dc => PowerWriteDCValueIndex(null_mut(), self.0, &sub, &set, s.target),
            }
        }
    }

    fn id(&self) -> String {
        let g = unsafe { *self.0 };
        Guid(g.data1, g.data2, g.data3, g.data4).to_string()
    }
}

impl Drop for Scheme {
    fn drop(&mut self) {
        unsafe { LocalFree(self.0.cast()) };
    }
}

fn hibernate_available() -> bool {
    let mut caps: SYSTEM_POWER_CAPABILITIES = unsafe { std::mem::zeroed() };
    if !unsafe { GetPwrCapabilities(&mut caps) } {
        return false;
    }
    // SystemS4 says the platform can hibernate and stays true after
    // `powercfg /hibernate off`; HiberFilePresent is whether it is on.
    caps.HiberFilePresent
}

fn powercfg(args: &[&str]) -> Result<(), String> {
    let windir = std::env::var_os("SystemRoot").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
    let status = Command::new(windir.join(r"System32\powercfg.exe"))
        .args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .status()
        .map_err(|e| format!("powercfg: {e}"))?;
    if status.success() { Ok(()) } else { Err(format!("powercfg {} exited with {status}", args.join(" "))) }
}

/// One pass: read, write what differs, re-activate the scheme, hibernate
/// off. Returns the log line.
pub fn apply() -> String {
    let scheme = match Scheme::active() {
        Ok(s) => s,
        Err(e) => return format!("power: {e}; settings not checked"),
    };
    let pass = power::plan(|s, src| scheme.read(s, src), hibernate_available());
    let mut line = pass.summary();
    let mut failed = Vec::new();
    for w in &pass.writes {
        let err = scheme.write(&w.setting, w.source);
        if err != 0 {
            failed.push(format!("{} {} (error {err})", w.setting.name, power::source_name(w.source)));
        }
    }
    if !pass.writes.is_empty() {
        // Writes to the active scheme take effect once it is set active again.
        let err = unsafe { PowerSetActiveScheme(null_mut(), scheme.0) };
        if err != 0 {
            failed.push(format!("PowerSetActiveScheme (error {err})"));
        }
    }
    if pass.hibernate_off {
        if let Err(e) = powercfg(&["/hibernate", "off"]) {
            failed.push(e);
        }
    }
    if !failed.is_empty() {
        line.push_str(&format!("; FAILED: {}", failed.join(", ")));
    }
    line
}

/// The acceptance dump: every planned value on AC and DC, and hibernation.
pub fn dump() -> String {
    let mut out = String::new();
    match Scheme::active() {
        Ok(scheme) => {
            out.push_str(&format!("scheme {}\n", scheme.id()));
            for s in power::PLAN {
                let show = |r: Reading| match r {
                    Reading::Value(v) => v.to_string(),
                    Reading::Missing(e) => format!("missing({e})"),
                };
                let (ac, dc) = (scheme.read(s, Source::Ac), scheme.read(s, Source::Dc));
                let ok = ac == Reading::Value(s.target) && dc == Reading::Value(s.target);
                out.push_str(&format!(
                    "{:<20} ac {:>6}  dc {:>6}  target {}  {}\n",
                    s.name,
                    show(ac),
                    show(dc),
                    s.target,
                    if ok { "ok" } else { "DIFFERS" }
                ));
            }
        }
        Err(e) => out.push_str(&format!("{e}\n")),
    }
    let mut caps: SYSTEM_POWER_CAPABILITIES = unsafe { std::mem::zeroed() };
    if unsafe { GetPwrCapabilities(&mut caps) } {
        out.push_str(&format!(
            "hibernate: S4 {} hiberfile {}  sleep states: S1 {} S2 {} S3 {} AoAc {}\n",
            caps.SystemS4, caps.HiberFilePresent, caps.SystemS1, caps.SystemS2, caps.SystemS3, caps.AoAc
        ));
    }
    out
}

/// Turns the screen saver off for the user of `token` (their HKCU), so it
/// cannot blank the session either. Windows 11 ships without one; this
/// keeps a user's or a policy-free reset from bringing one back.
pub fn screen_saver_off(token: HANDLE) -> Result<(), String> {
    if unsafe { ImpersonateLoggedOnUser(token) } == 0 {
        return Err(format!("ImpersonateLoggedOnUser failed ({})", std::io::Error::last_os_error()));
    }
    let mut key: HKEY = null_mut();
    let err = unsafe { RegOpenCurrentUser(KEY_SET_VALUE, &mut key) };
    let result = if err != 0 {
        Err(format!("RegOpenCurrentUser failed ({err})"))
    } else {
        let sub = wide(r"Control Panel\Desktop");
        let name = wide("ScreenSaveActive");
        let value = wide("0");
        let err = unsafe {
            RegSetKeyValueW(key, sub.as_ptr(), name.as_ptr(), REG_SZ, value.as_ptr().cast(), (value.len() * 2) as u32)
        };
        unsafe { RegCloseKey(key) };
        if err != 0 { Err(format!("ScreenSaveActive not set ({err})")) } else { Ok(()) }
    };
    unsafe { RevertToSelf() };
    result
}
