//! Installs the Microsoft runtimes of [`crate::runtimes`] (Q7): detects
//! them, downloads Microsoft's installer with Windows' own `curl.exe`
//! (HTTPS only, redirects too; the final URL must still be a Microsoft
//! host), runs it only if `Get-AuthenticodeSignature` says it is validly
//! signed by Microsoft Corporation, and runs it silently. Downloads go to a
//! fresh folder only SYSTEM and Administrators can open, removed after.
//!
//! A background thread at every service start; `seemless-agent-svc
//! runtimes [install]` prints (and installs) by hand.

use std::os::windows::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use proto::v1::RuntimeStatus;
use windows_sys::Win32::Foundation::LocalFree;
use windows_sys::Win32::Security::Authorization::{ConvertStringSecurityDescriptorToSecurityDescriptorW, SDDL_REVISION_1};
use windows_sys::Win32::Security::{PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES};
use windows_sys::Win32::Storage::FileSystem::CreateDirectoryW;
use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

use super::info::{reg_dword, reg_string};
use crate::runtimes::{self, Outcome, Runtime, Scheduler};
use transport::win::{random_hex, wide};

pub type Shared = Arc<Mutex<Vec<RuntimeStatus>>>;

/// Longest an installer may run before it is ended.
const INSTALL_TIMEOUT: Duration = Duration::from_secs(30 * 60);
/// SYSTEM and Administrators only, not inherited from the parent.
const DIR_SDDL: &str = "D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)";

fn windir() -> PathBuf {
    std::env::var_os("SystemRoot").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\Windows"))
}

const WEBVIEW2_CLIENT: &str = r"Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";

/// The installed version, if any.
pub fn detect(key: &str) -> Option<String> {
    match key {
        runtimes::WEBVIEW2 => {
            // Machine-wide install (per-user installs do not count: the
            // service cannot see them and apps of other users would lack it).
            [format!(r"SOFTWARE\WOW6432Node\{WEBVIEW2_CLIENT}"), format!(r"SOFTWARE\{WEBVIEW2_CLIENT}")]
                .iter()
                .find_map(|k| runtimes::webview2_version(reg_string(k, "pv").as_deref()))
        }
        runtimes::VCREDIST_ARM64 | runtimes::VCREDIST_X64 => {
            let arch = if key == runtimes::VCREDIST_ARM64 { "arm64" } else { "x64" };
            [format!(r"SOFTWARE\Microsoft\VisualStudio\14.0\VC\Runtimes\{arch}"), format!(r"SOFTWARE\WOW6432Node\Microsoft\VisualStudio\14.0\VC\Runtimes\{arch}")]
                .iter()
                .find_map(|k| runtimes::vcredist_version(reg_dword(k, "Installed"), reg_string(k, "Version").as_deref()))
        }
        runtimes::DIRECTX => {
            let wow = windir().join("SysWOW64");
            (wow.join("d3dx9_43.dll").is_file() && wow.join("d3dcompiler_43.dll").is_file()).then(|| "June 2010".to_string())
        }
        _ => None,
    }
}

/// A new folder under `%ProgramData%\Seemless` that only SYSTEM and
/// Administrators can open (so no user can swap the file between the
/// signature check and the run). Fails if the name exists.
fn private_dir() -> Result<PathBuf, String> {
    let base = std::env::var_os("ProgramData").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\ProgramData")).join("Seemless");
    let _ = std::fs::create_dir_all(&base);
    let dir = base.join(format!("runtimes-{}", random_hex(8).map_err(|e| e.to_string())?));
    let sddl = wide(DIR_SDDL);
    let mut sd: PSECURITY_DESCRIPTOR = std::ptr::null_mut();
    if unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut sd, std::ptr::null_mut()) } == 0 {
        return Err(format!("security descriptor: {}", std::io::Error::last_os_error()));
    }
    let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: sd, bInheritHandle: 0 };
    let w = wide(dir.as_os_str());
    let ok = unsafe { CreateDirectoryW(w.as_ptr(), &sa) } != 0;
    let err = std::io::Error::last_os_error();
    unsafe { LocalFree(sd) };
    if !ok {
        return Err(format!("{}: {err}", dir.display()));
    }
    Ok(dir)
}

fn run_capture(cmd: &mut Command) -> Result<(i32, String), String> {
    let out = cmd.stdin(Stdio::null()).stderr(Stdio::null()).creation_flags(CREATE_NO_WINDOW).output().map_err(|e| e.to_string())?;
    Ok((out.status.code().unwrap_or(-1), String::from_utf8_lossy(&out.stdout).into_owned()))
}

fn download(r: &Runtime, to: &Path) -> Result<(), Outcome> {
    let (code, effective) = run_capture(
        Command::new(windir().join(r"System32\curl.exe"))
            .args(["--fail", "--silent", "--show-error", "--location", "--proto", "=https", "--proto-redir", "=https"])
            .args(["--connect-timeout", "30", "--max-time", "1800", "--write-out", "%{url_effective}", "--output"])
            .arg(to)
            .arg(r.url),
    )
    .map_err(|e| Outcome::Failed(format!("curl.exe: {e}")))?;
    if let Some(o) = runtimes::classify_download(code) {
        return Err(o);
    }
    let effective = effective.trim();
    if !runtimes::url_allowed(effective) {
        return Err(Outcome::BadSignature(format!("redirected to {:?}, not a Microsoft download host", effective.chars().take(120).collect::<String>())));
    }
    Ok(())
}

fn check_signature(file: &Path) -> Result<(), Outcome> {
    let script = format!(
        "$s = Get-AuthenticodeSignature -LiteralPath '{}'; '{{0}}|{{1}}' -f $s.Status, $s.SignerCertificate.Subject",
        file.display()
    );
    let (_, out) = run_capture(
        Command::new(windir().join(r"System32\WindowsPowerShell\v1.0\powershell.exe")).args(["-NoProfile", "-NonInteractive", "-Command", &script]),
    )
    .map_err(|e| Outcome::Failed(format!("powershell: {e}")))?;
    runtimes::signature_ok(&out).map_err(Outcome::BadSignature)
}

fn run_installer(r: &Runtime, file: &Path) -> Outcome {
    let mut child = match Command::new(file)
        .args(r.args)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .creation_flags(CREATE_NO_WINDOW)
        .spawn()
    {
        Ok(c) => c,
        Err(e) => return Outcome::Failed(format!("starting {}: {e}", r.file)),
    };
    let start = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                let code = status.code().unwrap_or(-1);
                crate::log(&format!("runtimes: {} exited with {code}", r.file));
                return runtimes::classify_install(code);
            }
            Ok(None) if start.elapsed() > INSTALL_TIMEOUT => {
                let _ = child.kill();
                return Outcome::Failed(format!("{} still running after {} min: ended", r.file, INSTALL_TIMEOUT.as_secs() / 60));
            }
            Ok(None) => thread::sleep(Duration::from_millis(500)),
            Err(e) => return Outcome::Failed(format!("waiting for {}: {e}", r.file)),
        }
    }
}

/// Download, check, run, clean up.
pub fn install(r: &Runtime) -> Outcome {
    if !runtimes::url_allowed(r.url) {
        return Outcome::BadSignature("catalogue URL not allowed".into());
    }
    let dir = match private_dir() {
        Ok(d) => d,
        Err(e) => return Outcome::Failed(e),
    };
    let file = dir.join(r.file);
    let outcome = match download(r, &file).and_then(|()| check_signature(&file)) {
        Ok(()) => run_installer(r, &file),
        Err(o) => o,
    };
    let _ = std::fs::remove_dir_all(&dir);
    outcome
}

fn publish(s: &Scheduler, shared: &Shared, last: &mut String) {
    if let Ok(mut g) = shared.lock() {
        *g = s.statuses();
    }
    let line = s.summary();
    if line != *last {
        crate::log(&line);
        *last = line;
    }
}

fn pass(s: &mut Scheduler) {
    for r in runtimes::CATALOG {
        s.detected(r.key, detect(r.key));
    }
}

/// The background thread: detect now (so `GuestInfo` has the state at
/// once), install what is missing after the start delay, retry as the
/// scheduler says, end when nothing is left.
pub fn spawn(shared: Shared) -> std::io::Result<()> {
    thread::Builder::new().name("runtimes".into()).spawn(move || {
        let clock = Instant::now();
        let now = || clock.elapsed().as_secs();
        let mut s = Scheduler::new(now());
        let mut last = String::new();
        pass(&mut s);
        publish(&s, &shared, &mut last);
        loop {
            while let Some(r) = s.due(now()) {
                publish(&s, &shared, &mut last);
                crate::log(&format!("runtimes: installing {} from {}", r.display, r.url));
                let outcome = install(r);
                crate::log(&format!("runtimes: {}: {outcome:?}", r.key));
                s.finished(r.key, outcome, detect(r.key), now());
                publish(&s, &shared, &mut last);
            }
            let Some(next) = s.next_wake() else { return };
            // Wake at least every 10 min to notice installs made by hand.
            let wait = next.saturating_sub(now()).clamp(1, 600);
            thread::sleep(Duration::from_secs(wait));
            pass(&mut s);
            publish(&s, &shared, &mut last);
        }
    })?;
    Ok(())
}

/// `seemless-agent-svc runtimes [install]`.
pub fn cli(install_missing: bool) {
    let mut s = Scheduler::new(0);
    pass(&mut s);
    if install_missing {
        let mut now = runtimes::START_DELAY;
        while let Some(r) = s.due(now) {
            println!("installing {} from {}", r.display, r.url);
            let outcome = install(r);
            println!("  {outcome:?}");
            s.finished(r.key, outcome, detect(r.key), now);
            now += 1; // retries are the service's job, not this command's
        }
    }
    for st in s.statuses() {
        let state = proto::v1::runtime_status::State::try_from(st.state).map(|v| v.as_str_name()).unwrap_or("?");
        println!("{:<16} {:<10} {:<20} {}", st.name, state, st.version, st.detail);
    }
}
