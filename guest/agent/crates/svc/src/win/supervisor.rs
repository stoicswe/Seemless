//! Starts the session agent in the interactive session and keeps it running
//! (docs/06 "Agent processes").
//!
//! Every 2 s: if no session agent runs and a user is logged on at the
//! console (`WTSGetActiveConsoleSessionId` + `WTSQueryUserToken`), start
//! `seemless-agent.exe --pipe <path>` as that user on `winsta0\default`.
//! An agent that exits is restarted with a backoff of 1 s doubling to 30 s,
//! reset once it has run for a minute. Logoff ends the agent with the
//! session; the next logon starts a new one.
//!
//! The pid of the running agent is published so the pipe accepts only it.
//!
//! Token: the user's elevated linked token when they are an administrator
//! (`crate::launch`), so Zen can reach programs run as administrator.

use std::path::{Path, PathBuf};
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicU32, AtomicBool, Ordering};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, HANDLE, WAIT_OBJECT_0, WAIT_TIMEOUT};
use windows_sys::Win32::Security::{GetTokenInformation, TokenElevationType, TokenLinkedToken, TOKEN_LINKED_TOKEN};
use windows_sys::Win32::System::Registry::{RegGetValueW, HKEY_LOCAL_MACHINE, RRF_RT_REG_DWORD};
use windows_sys::Win32::System::Environment::{CreateEnvironmentBlock, DestroyEnvironmentBlock};
use windows_sys::Win32::System::RemoteDesktop::{WTSGetActiveConsoleSessionId, WTSQueryUserToken};
use windows_sys::Win32::System::Threading::{
    CreateProcessAsUserW, GetExitCodeProcess, TerminateProcess, WaitForSingleObject, CREATE_NO_WINDOW, CREATE_UNICODE_ENVIRONMENT,
    PROCESS_INFORMATION, STARTUPINFOW,
};

use crate::launch::{Elevation, LaunchPolicy, TokenChoice};
use transport::win::wide;

pub struct Supervisor {
    pub pid: Arc<AtomicU32>,
    stop: Arc<AtomicBool>,
}

impl Supervisor {
    pub fn spawn(exe: PathBuf, pipe: String) -> std::io::Result<Self> {
        let pid = Arc::new(AtomicU32::new(0));
        let stop = Arc::new(AtomicBool::new(false));
        let (p, s) = (pid.clone(), stop.clone());
        thread::Builder::new().name("supervisor".into()).spawn(move || supervise(exe, pipe, p, s))?;
        Ok(Self { pid, stop })
    }

    /// Ends the session agent (service stop).
    pub fn stop(&self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

struct Child {
    process: HANDLE,
    started: Instant,
    elevated: bool,
}

/// `HKLM\SOFTWARE\Seemless\Agent` `ElevateSession` (DWORD); absent = on.
fn elevate_setting() -> bool {
    let key = wide(r"SOFTWARE\Seemless\Agent");
    let name = wide("ElevateSession");
    let mut v = 1u32;
    let mut len = 4u32;
    let err = unsafe {
        RegGetValueW(HKEY_LOCAL_MACHINE, key.as_ptr(), name.as_ptr(), RRF_RT_REG_DWORD, null_mut(), (&mut v as *mut u32).cast(), &mut len)
    };
    err != 0 || v != 0
}

fn supervise(exe: PathBuf, pipe: String, pid: Arc<AtomicU32>, stop: Arc<AtomicBool>) {
    let mut backoff = Duration::from_secs(1);
    let mut child: Option<Child> = None;
    let mut last_error = String::new();
    let mut last_note = "";
    let mut policy = LaunchPolicy::new(elevate_setting());
    loop {
        if stop.load(Ordering::SeqCst) {
            if let Some(c) = child.take() {
                unsafe {
                    TerminateProcess(c.process, 0);
                    CloseHandle(c.process);
                }
            }
            pid.store(0, Ordering::SeqCst);
            return;
        }
        if let Some(c) = &child {
            match unsafe { WaitForSingleObject(c.process, 500) } {
                WAIT_TIMEOUT => continue,
                WAIT_OBJECT_0 => {
                    let mut code = 0u32;
                    unsafe { GetExitCodeProcess(c.process, &mut code) };
                    let ran = c.started.elapsed();
                    crate::log(&format!("session agent exited with {code:#x} after {}s", ran.as_secs()));
                    if let Some(line) = policy.exited(c.elevated, ran) {
                        crate::log(&line);
                    }
                    unsafe { CloseHandle(c.process) };
                    child = None;
                    pid.store(0, Ordering::SeqCst);
                    backoff = if ran > Duration::from_secs(60) { Duration::from_secs(1) } else { (backoff * 2).min(Duration::from_secs(30)) };
                    sleep_unless_stopped(backoff, &stop);
                    continue;
                }
                _ => {
                    thread::sleep(Duration::from_millis(500));
                    continue;
                }
            }
        }
        match start(&exe, &pipe, &policy) {
            Ok(Started { process, id, elevated, note }) => {
                if let Some(n) = note.filter(|n| *n != last_note) {
                    crate::log(&format!("session agent unelevated: {n}"));
                    last_note = n;
                }
                crate::log(&format!("session agent started (pid {id}, {})", if elevated { "elevated" } else { "not elevated" }));
                last_error.clear();
                pid.store(id, Ordering::SeqCst);
                child = Some(Child { process, started: Instant::now(), elevated });
            }
            Err(e) => {
                if e != last_error {
                    crate::log(&format!("session agent not started: {e}"));
                    last_error = e;
                }
                sleep_unless_stopped(Duration::from_secs(2), &stop);
            }
        }
    }
}

fn sleep_unless_stopped(d: Duration, stop: &AtomicBool) {
    let end = Instant::now() + d;
    while Instant::now() < end && !stop.load(Ordering::SeqCst) {
        thread::sleep(Duration::from_millis(100));
    }
}

struct Started {
    process: HANDLE,
    id: u32,
    elevated: bool,
    /// Why it runs unelevated (logged when it changes).
    note: Option<&'static str>,
}

fn elevation_of(token: HANDLE) -> Elevation {
    let mut v = 0i32;
    let mut len = 0u32;
    let ok = unsafe { GetTokenInformation(token, TokenElevationType, (&mut v as *mut i32).cast(), 4, &mut len) } != 0;
    if ok { Elevation::from_raw(v) } else { Elevation::Unknown(u32::MAX) }
}

/// The user's full token (primary: the service holds SeTcbPrivilege).
fn linked_token(token: HANDLE) -> Result<HANDLE, u32> {
    let mut linked = TOKEN_LINKED_TOKEN { LinkedToken: null_mut() };
    let mut len = 0u32;
    let ok = unsafe {
        GetTokenInformation(token, TokenLinkedToken, (&mut linked as *mut TOKEN_LINKED_TOKEN).cast(), size_of::<TOKEN_LINKED_TOKEN>() as u32, &mut len)
    } != 0;
    if ok && !linked.LinkedToken.is_null() { Ok(linked.LinkedToken) } else { Err(unsafe { GetLastError() }) }
}

/// Starts the agent in the console session as its user.
fn start(exe: &Path, pipe: &str, policy: &LaunchPolicy) -> Result<Started, String> {
    let session = unsafe { WTSGetActiveConsoleSessionId() };
    if session == u32::MAX {
        return Err("no console session".into());
    }
    let mut token: HANDLE = null_mut();
    if unsafe { WTSQueryUserToken(session, &mut token) } == 0 {
        // ERROR_NO_TOKEN (1008): nobody is logged on yet.
        return Err(format!("no user logged on in session {session} (error {})", unsafe { GetLastError() }));
    }
    let elevation = elevation_of(token);
    let mut choice = policy.choose(elevation);
    if choice == TokenChoice::Linked {
        match linked_token(token) {
            Ok(full) => {
                unsafe { CloseHandle(token) };
                token = full;
            }
            Err(e) => {
                crate::log(&format!("TokenLinkedToken failed ({e})"));
                choice = policy.linked_failed();
            }
        }
    }
    let elevated = choice == TokenChoice::Linked || elevation == Elevation::Full;
    let note = match choice {
        TokenChoice::AsIs(r) if !elevated => Some(r),
        _ => None,
    };
    // Nothing may blank the session (owner, 2026-12-14): the user's screen
    // saver off, per user, before each start.
    if let Err(e) = super::power::screen_saver_off(token) {
        crate::log(&format!("screen saver: {e}"));
    }
    // Windows' own sounds for this user (HKCU), as the VM's setting says.
    crate::log(&super::sounds::apply_for_user(token, super::sounds::setting()));
    // Game capture for this user (HKCU), off without the Game Bar.
    crate::log(&super::gamedvr::apply_for_user(token));
    let mut env: *mut core::ffi::c_void = null_mut();
    let have_env = unsafe { CreateEnvironmentBlock(&mut env, token, 0) } != 0;
    let mut cmd = wide(format!("\"{}\" --pipe {pipe}", exe.display()));
    let app = wide(exe.as_os_str());
    let mut desktop = wide(r"winsta0\default");
    let mut si: STARTUPINFOW = unsafe { std::mem::zeroed() };
    si.cb = size_of::<STARTUPINFOW>() as u32;
    si.lpDesktop = desktop.as_mut_ptr();
    let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
    let ok = unsafe {
        CreateProcessAsUserW(
            token,
            app.as_ptr(),
            cmd.as_mut_ptr(),
            null(),
            null(),
            0,
            CREATE_UNICODE_ENVIRONMENT | CREATE_NO_WINDOW,
            if have_env { env } else { null() },
            null(),
            &si,
            &mut pi,
        )
    } != 0;
    let err = unsafe { GetLastError() };
    unsafe {
        if have_env {
            DestroyEnvironmentBlock(env);
        }
        CloseHandle(token);
    }
    if !ok {
        return Err(format!("CreateProcessAsUser failed (error {err})"));
    }
    unsafe { CloseHandle(pi.hThread) };
    Ok(Started { process: pi.hProcess, id: pi.dwProcessId, elevated, note })
}
