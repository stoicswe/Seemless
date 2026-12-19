//! Windows side of `crate::secure_desktop`: the watcher process in the
//! console session (`seemless-agent-svc desktop-watch`) and the service
//! thread that starts it and reads its lines.
//!
//! The watcher runs as LocalSystem with its token's session moved to the
//! console session (`SetTokenInformation(TokenSessionId)`, SeTcbPrivilege),
//! on `winsta0\default`: only SYSTEM may open the `Winlogon` desktop to
//! list its windows. It reads Windows and prints; it takes no input. It
//! ends when its output pipe breaks (the service is gone) and is in a
//! kill-on-close job of the service's.

use std::io::{BufRead, BufReader, Write};
use std::os::windows::io::FromRawHandle;
use std::ptr::{null, null_mut};
use std::sync::mpsc::Sender;
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Foundation::{
    CloseHandle, GetLastError, SetHandleInformation, HANDLE, HANDLE_FLAG_INHERIT, HWND, LPARAM, RECT, WAIT_TIMEOUT,
};
use windows_sys::Win32::Graphics::Dwm::{DwmGetWindowAttribute, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows_sys::Win32::Security::{
    DuplicateTokenEx, SecurityImpersonation, SetTokenInformation, TokenPrimary, TokenSessionId, SECURITY_ATTRIBUTES,
    TOKEN_ADJUST_DEFAULT, TOKEN_ADJUST_SESSIONID, TOKEN_ALL_ACCESS, TOKEN_ASSIGN_PRIMARY, TOKEN_DUPLICATE, TOKEN_QUERY,
};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectExtendedLimitInformation, SetInformationJobObject,
    JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
};
use windows_sys::Win32::System::Pipes::CreatePipe;
use windows_sys::Win32::System::RemoteDesktop::WTSGetActiveConsoleSessionId;
use windows_sys::Win32::System::StationsAndDesktops::{
    CloseDesktop, EnumDesktopWindows, GetUserObjectInformationW, OpenInputDesktop, DESKTOP_ENUMERATE, DESKTOP_READOBJECTS, UOI_NAME,
};
use windows_sys::Win32::System::Threading::{
    CreateProcessAsUserW, GetCurrentProcess, OpenProcess, OpenProcessToken, QueryFullProcessImageNameW, TerminateProcess,
    WaitForSingleObject, CREATE_NO_WINDOW, PROCESS_INFORMATION, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
    STARTF_USESTDHANDLES, STARTUPINFOW,
};
use windows_sys::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    GetClassNameW, GetSystemMetrics, GetWindowRect, GetWindowThreadProcessId, IsWindowVisible, SM_CXSCREEN, SM_CYSCREEN, SM_SHUTTINGDOWN,
};

use crate::secure_desktop::{self as logic, DesktopWindow, Watch};
use crate::serve::Event;
use transport::win::wide;

/// The watcher's latest line, read by `system::console_session_state`.
static LATEST: Mutex<Watch> = Mutex::new(Watch { secure: false, prompt: None });

pub fn latest() -> Watch {
    LATEST.lock().map(|g| *g).unwrap_or_default()
}

fn set_latest(w: Watch) -> bool {
    match LATEST.lock() {
        Ok(mut g) if *g != w => {
            *g = w;
            true
        }
        _ => false,
    }
}

// MARK: the watcher (`desktop-watch`)

/// `seemless-agent-svc desktop-watch`: prints the secure desktop state on
/// every change and every `HEARTBEAT` until stdout breaks.
pub fn run_watcher() -> i32 {
    unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) };
    let mut out = std::io::stdout().lock();
    let mut last: Option<Watch> = None;
    let mut printed = Instant::now();
    loop {
        if let Some(w) = read_watch() {
            if last != Some(w) || printed.elapsed() >= logic::HEARTBEAT {
                if writeln!(out, "{}", logic::format_line(&w)).and_then(|_| out.flush()).is_err() {
                    return 0;
                }
                last = Some(w);
                printed = Instant::now();
            }
        }
        thread::sleep(logic::POLL);
    }
}

/// The input desktop now; None if it can't be opened (left unchanged).
fn read_watch() -> Option<Watch> {
    let desk = unsafe { OpenInputDesktop(0, 0, DESKTOP_READOBJECTS | DESKTOP_ENUMERATE) };
    if desk.is_null() {
        return None;
    }
    let mut name = [0u16; 64];
    let mut needed = 0u32;
    let ok = unsafe { GetUserObjectInformationW(desk as HANDLE, UOI_NAME, name.as_mut_ptr().cast(), (name.len() * 2) as u32, &mut needed) } != 0;
    let name = if ok {
        let end = name.iter().position(|&c| c == 0).unwrap_or(name.len());
        String::from_utf16_lossy(&name[..end])
    } else {
        String::new()
    };
    let mut windows: Vec<DesktopWindow> = Vec::new();
    if name.eq_ignore_ascii_case(logic::SECURE_DESKTOP) {
        let mut hwnds: Vec<HWND> = Vec::new();
        unsafe { EnumDesktopWindows(desk, Some(collect), &mut hwnds as *mut Vec<HWND> as LPARAM) };
        windows = hwnds.into_iter().take(256).map(describe).collect();
    }
    unsafe { CloseDesktop(desk) };
    if !ok {
        return None;
    }
    let screen = unsafe { (GetSystemMetrics(SM_CXSCREEN).max(0) as u32, GetSystemMetrics(SM_CYSCREEN).max(0) as u32) };
    let shutting_down = unsafe { GetSystemMetrics(SM_SHUTTINGDOWN) } != 0;
    Some(logic::watch_for(&name, &windows, screen, shutting_down))
}

unsafe extern "system" fn collect(hwnd: HWND, lparam: LPARAM) -> windows_sys::core::BOOL {
    let v = unsafe { &mut *(lparam as *mut Vec<HWND>) };
    v.push(hwnd);
    1
}

fn describe(hwnd: HWND) -> DesktopWindow {
    let visible = unsafe { IsWindowVisible(hwnd) } != 0;
    let mut class = [0u16; 128];
    let n = unsafe { GetClassNameW(hwnd, class.as_mut_ptr(), class.len() as i32) }.max(0) as usize;
    let class = String::from_utf16_lossy(&class[..n]);
    let mut pid = 0u32;
    unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
    let exe = process_name(pid);
    let mut r = RECT { left: 0, top: 0, right: 0, bottom: 0 };
    // The visible frame (no invisible resize borders); GetWindowRect if DWM
    // doesn't answer for this desktop.
    let dwm = unsafe { DwmGetWindowAttribute(hwnd, DWMWA_EXTENDED_FRAME_BOUNDS as u32, (&mut r as *mut RECT).cast(), size_of::<RECT>() as u32) };
    if dwm != 0 {
        unsafe { GetWindowRect(hwnd, &mut r) };
    }
    DesktopWindow { exe, class, visible, rect: (r.left, r.top, r.right, r.bottom) }
}

fn process_name(pid: u32) -> String {
    let h = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if h.is_null() {
        return String::new();
    }
    let mut buf = [0u16; 520];
    let mut len = buf.len() as u32;
    let ok = unsafe { QueryFullProcessImageNameW(h, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut len) } != 0;
    unsafe { CloseHandle(h) };
    if !ok {
        return String::new();
    }
    let path = String::from_utf16_lossy(&buf[..len as usize]);
    path.rsplit(['\\', '/']).next().unwrap_or("").to_owned()
}

// MARK: the service side

/// Starts the thread that keeps a watcher running in the console session
/// and sends a fresh `SessionState` whenever its state changes.
pub fn spawn(tx: Sender<Event>) -> std::io::Result<()> {
    thread::Builder::new().name("secure-desktop".into()).spawn(move || supervise(tx))?;
    Ok(())
}

fn supervise(tx: Sender<Event>) {
    let job = kill_on_close_job();
    let mut backoff = Duration::from_secs(1);
    let mut last_error = String::new();
    loop {
        let session = unsafe { WTSGetActiveConsoleSessionId() };
        if session == u32::MAX {
            thread::sleep(Duration::from_secs(2));
            continue;
        }
        match start_watcher(session, job) {
            Ok((process, reader)) => {
                last_error.clear();
                crate::log(&format!("secure desktop watcher started in session {session}"));
                let started = Instant::now();
                watch(&tx, process, reader, session);
                unsafe {
                    TerminateProcess(process, 0);
                    CloseHandle(process);
                }
                if set_latest(Watch::default()) && tx.send(Event::SessionState(super::system::console_session_state())).is_err() {
                    return;
                }
                backoff = if started.elapsed() > Duration::from_secs(60) { Duration::from_secs(1) } else { (backoff * 2).min(Duration::from_secs(30)) };
            }
            Err(e) => {
                if e != last_error {
                    crate::log(&format!("secure desktop watcher not started: {e}"));
                    last_error = e;
                }
                backoff = Duration::from_secs(5);
            }
        }
        thread::sleep(backoff);
    }
}

/// Reads the watcher until it ends, the pipe breaks, or the console
/// session changes (the watcher stays in its old session).
fn watch(tx: &Sender<Event>, process: HANDLE, reader: std::fs::File, session: u32) {
    let (lines_tx, lines_rx) = std::sync::mpsc::channel::<String>();
    let _ = thread::Builder::new().name("secure-desktop-read".into()).spawn(move || {
        let mut r = BufReader::new(reader);
        let mut line = String::new();
        loop {
            line.clear();
            match r.read_line(&mut line) {
                Ok(0) | Err(_) => return,
                Ok(_) => {
                    // A line is short; anything longer is not the watcher's.
                    if line.len() > 128 || lines_tx.send(line.trim().to_owned()).is_err() {
                        return;
                    }
                }
            }
        }
    });
    loop {
        match lines_rx.recv_timeout(Duration::from_secs(1)) {
            Ok(line) => {
                if let Some(w) = logic::parse_line(&line) {
                    if set_latest(w) {
                        crate::log(&format!("secure desktop: {}", logic::format_line(&w)));
                        if tx.send(Event::SessionState(super::system::console_session_state())).is_err() {
                            return;
                        }
                    }
                }
            }
            Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {}
            Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => {
                crate::log("secure desktop watcher ended");
                return;
            }
        }
        if unsafe { WaitForSingleObject(process, 0) } != WAIT_TIMEOUT {
            crate::log("secure desktop watcher exited");
            return;
        }
        if unsafe { WTSGetActiveConsoleSessionId() } != session {
            crate::log("console session changed: restarting the secure desktop watcher");
            return;
        }
    }
}

fn kill_on_close_job() -> HANDLE {
    let job = unsafe { CreateJobObjectW(null(), null()) };
    if job.is_null() {
        return job;
    }
    let mut info: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
    info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    unsafe {
        SetInformationJobObject(job, JobObjectExtendedLimitInformation, (&info as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(),
                                size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32)
    };
    job
}

/// This executable's `desktop-watch` as LocalSystem in `session`, its
/// stdout a pipe whose read end is returned.
fn start_watcher(session: u32, job: HANDLE) -> Result<(HANDLE, std::fs::File), String> {
    super::system::enable_privilege("SeTcbPrivilege")?;
    let exe = std::env::current_exe().map_err(|e| e.to_string())?;
    let mut own: HANDLE = null_mut();
    if unsafe {
        OpenProcessToken(GetCurrentProcess(), TOKEN_DUPLICATE | TOKEN_QUERY | TOKEN_ASSIGN_PRIMARY | TOKEN_ADJUST_DEFAULT | TOKEN_ADJUST_SESSIONID, &mut own)
    } == 0
    {
        return Err(format!("OpenProcessToken failed ({})", unsafe { GetLastError() }));
    }
    let mut token: HANDLE = null_mut();
    let dup = unsafe { DuplicateTokenEx(own, TOKEN_ALL_ACCESS, null(), SecurityImpersonation, TokenPrimary, &mut token) } != 0;
    let dup_err = unsafe { GetLastError() };
    unsafe { CloseHandle(own) };
    if !dup {
        return Err(format!("DuplicateTokenEx failed ({dup_err})"));
    }
    let close_token = |t: HANDLE| unsafe { CloseHandle(t) };
    if unsafe { SetTokenInformation(token, TokenSessionId, (&session as *const u32).cast(), 4) } == 0 {
        let e = unsafe { GetLastError() };
        close_token(token);
        return Err(format!("SetTokenInformation(TokenSessionId) failed ({e})"));
    }
    // The pipe: only the write end is inherited.
    let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: null_mut(), bInheritHandle: 1 };
    let (mut read, mut write): (HANDLE, HANDLE) = (null_mut(), null_mut());
    if unsafe { CreatePipe(&mut read, &mut write, &sa, 0) } == 0 {
        let e = unsafe { GetLastError() };
        close_token(token);
        return Err(format!("CreatePipe failed ({e})"));
    }
    unsafe { SetHandleInformation(read, HANDLE_FLAG_INHERIT, 0) };
    let mut cmd = wide(format!("\"{}\" desktop-watch", exe.display()));
    let app = wide(exe.as_os_str());
    let mut desktop = wide(r"winsta0\default");
    let mut si: STARTUPINFOW = unsafe { std::mem::zeroed() };
    si.cb = size_of::<STARTUPINFOW>() as u32;
    si.lpDesktop = desktop.as_mut_ptr();
    si.dwFlags = STARTF_USESTDHANDLES;
    si.hStdOutput = write;
    let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
    let ok = unsafe {
        CreateProcessAsUserW(token, app.as_ptr(), cmd.as_mut_ptr(), null(), null(), 1, CREATE_NO_WINDOW, null(), null(), &si, &mut pi)
    } != 0;
    let err = unsafe { GetLastError() };
    unsafe {
        CloseHandle(write);
        CloseHandle(token);
    }
    if !ok {
        unsafe { CloseHandle(read) };
        return Err(format!("CreateProcessAsUser failed (error {err})"));
    }
    if !job.is_null() {
        unsafe { AssignProcessToJobObject(job, pi.hProcess) };
    }
    unsafe { CloseHandle(pi.hThread) };
    Ok((pi.hProcess, unsafe { std::fs::File::from_raw_handle(read as _) }))
}
