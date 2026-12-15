//! Low-level keyboard and mouse hooks that drop injected input
//! ([`crate::input_guard`]; docs/spikes/real-input-only.md §7).
//!
//! One time-critical thread owns both hooks and their message loop (Windows
//! calls low-level hooks on the installing thread). Every 30 s it installs
//! fresh hooks before removing the old ones: Windows silently removes a
//! hook that timed out repeatedly, and this bounds such a gap to 30 s. The
//! same tick logs what was dropped.

use crate::input_guard::{self, Counts, Verdict};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};
use windows_sys::Win32::Foundation::{LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Threading::{GetCurrentThread, SetThreadPriority, THREAD_PRIORITY_TIME_CRITICAL};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, DispatchMessageW, GetMessageW, SetTimer, SetWindowsHookExW, UnhookWindowsHookEx, HC_ACTION, HHOOK,
    KBDLLHOOKSTRUCT, MSG, MSLLHOOKSTRUCT, WH_KEYBOARD_LL, WH_MOUSE_LL, WM_TIMER,
};

static SECRET: AtomicUsize = AtomicUsize::new(0);
static DEVICE: AtomicU64 = AtomicU64::new(0);
static OWN: AtomicU64 = AtomicU64::new(0);
static DROPPED_KEYS: AtomicU64 = AtomicU64::new(0);
static DROPPED_MOUSE: AtomicU64 = AtomicU64::new(0);

const REINSTALL_MS: u32 = 30_000;

/// The value the agent puts in `dwExtraInfo` of its own foreground grant.
pub fn secret() -> usize {
    let s = SECRET.load(Ordering::Acquire);
    if s != 0 {
        return s;
    }
    let new = input_guard::new_secret();
    match SECRET.compare_exchange(0, new, Ordering::AcqRel, Ordering::Acquire) {
        Ok(_) => new,
        Err(existing) => existing,
    }
}

fn note(v: Verdict, keyboard: bool) {
    let counter = match v {
        Verdict::Device => &DEVICE,
        Verdict::OwnGrant => &OWN,
        Verdict::Injected if keyboard => &DROPPED_KEYS,
        Verdict::Injected => &DROPPED_MOUSE,
    };
    counter.fetch_add(1, Ordering::Relaxed);
}

/// Totals so far (for the log and `seemless-agent --input-guard-test`).
pub fn counts() -> Counts {
    Counts {
        device: DEVICE.load(Ordering::Relaxed),
        own: OWN.load(Ordering::Relaxed),
        dropped_keys: DROPPED_KEYS.load(Ordering::Relaxed),
        dropped_mouse: DROPPED_MOUSE.load(Ordering::Relaxed),
    }
}

unsafe extern "system" fn keyboard_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 && lparam != 0 {
        let k = unsafe { &*(lparam as *const KBDLLHOOKSTRUCT) };
        let v = input_guard::keyboard(k.flags);
        note(v, true);
        if !v.passes() {
            return 1;
        }
    }
    unsafe { CallNextHookEx(null_mut(), code, wparam, lparam) }
}

unsafe extern "system" fn mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 && lparam != 0 {
        let m = unsafe { &*(lparam as *const MSLLHOOKSTRUCT) };
        let v = input_guard::mouse(wparam as u32, m.flags, m.mouseData, m.dwExtraInfo, SECRET.load(Ordering::Relaxed));
        note(v, false);
        if !v.passes() {
            return 1;
        }
    }
    unsafe { CallNextHookEx(null_mut(), code, wparam, lparam) }
}

fn install() -> Option<(HHOOK, HHOOK)> {
    let module = unsafe { GetModuleHandleW(null_mut()) };
    let k = unsafe { SetWindowsHookExW(WH_KEYBOARD_LL, Some(keyboard_proc), module, 0) };
    let m = unsafe { SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_proc), module, 0) };
    if k.is_null() || m.is_null() {
        unsafe {
            if !k.is_null() {
                UnhookWindowsHookEx(k);
            }
            if !m.is_null() {
                UnhookWindowsHookEx(m);
            }
        }
        return None;
    }
    Some((k, m))
}

/// Starts the hook thread. `log` gets one line per 30 s in which injected
/// input was dropped.
pub fn spawn(log: fn(&str)) -> std::io::Result<()> {
    secret();
    let (ready_tx, ready_rx) = std::sync::mpsc::channel();
    std::thread::Builder::new().name("input-guard".into()).spawn(move || {
        unsafe { SetThreadPriority(GetCurrentThread(), THREAD_PRIORITY_TIME_CRITICAL) };
        let Some(mut hooks) = install() else {
            let _ = ready_tx.send(Err(std::io::Error::last_os_error()));
            return;
        };
        let _ = ready_tx.send(Ok(()));
        unsafe { SetTimer(null_mut(), 0, REINSTALL_MS, None) };
        let mut reported = counts();
        let mut msg: MSG = unsafe { std::mem::zeroed() };
        while unsafe { GetMessageW(&mut msg, null_mut(), 0, 0) } > 0 {
            if msg.message == WM_TIMER {
                // New hooks first, so there is no moment without one.
                if let Some(fresh) = install() {
                    unsafe {
                        UnhookWindowsHookEx(hooks.0);
                        UnhookWindowsHookEx(hooks.1);
                    }
                    hooks = fresh;
                } else {
                    log("real input: could not reinstall the input hooks; keeping the old ones");
                }
                let now = counts();
                if let Some(line) = now.report(&reported) {
                    log(&line);
                }
                reported = now;
                continue;
            }
            unsafe { DispatchMessageW(&msg) };
        }
    })?;
    ready_rx.recv().unwrap_or_else(|_| Err(std::io::Error::other("input guard thread ended")))
}
