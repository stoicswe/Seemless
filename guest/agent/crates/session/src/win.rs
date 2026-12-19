//! The Win32 side of the window feed (WP5.2): [`Win32Desktop`] reads the
//! top-level windows as `windows_model::RawWindow`s and applies host
//! requests; [`spawn_event_hook`] watches WinEvents and wakes the main loop.
//!
//! Coordinates are physical guest pixels: the agent declares itself
//! per-monitor DPI aware ([`set_dpi_aware`]) before it reads anything, or
//! Windows would scale every rectangle for a scaled display.

use std::mem::{size_of, zeroed};
use std::ptr::null_mut;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::Sender;
use std::sync::OnceLock;

use windows_model::{Display, RawWindow, Rect, WinEvent, WindowSource};
use windows_sys::core::BOOL;
use windows_sys::Win32::Foundation::{CloseHandle, HWND, LPARAM, POINT, RECT};
use windows_sys::Win32::Graphics::Gdi::{EnumDisplaySettingsW, ScreenToClient, DEVMODEW, ENUM_CURRENT_SETTINGS, ENUM_REGISTRY_SETTINGS};
use windows_sys::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
use windows_sys::Win32::Graphics::Dwm::{DwmFlush, DwmGetWindowAttribute, DWMWA_CLOAKED, DWMWA_EXTENDED_FRAME_BOUNDS};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Threading::{AttachThreadInput, GetCurrentProcessId, GetCurrentThreadId, OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION};
use windows_sys::Win32::UI::Input::KeyboardAndMouse::{SendInput, INPUT, INPUT_0, INPUT_MOUSE, MOUSEINPUT};
use windows_sys::Win32::UI::Accessibility::{SetWinEventHook, HWINEVENTHOOK};
use windows_sys::Win32::UI::HiDpi::{SetProcessDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    BringWindowToTop, ChildWindowFromPointEx, FindWindowExW, CreateWindowExW, DefWindowProcW, DispatchMessageW, GetCursorInfo, GetForegroundWindow,
    GetGUIThreadInfo, LoadCursorW, PeekMessageW, GUITHREADINFO, RegisterClassExW, SetForegroundWindow, CURSORINFO, CURSOR_SHOWING, PM_NOREMOVE, WNDCLASSEXW,
    WS_POPUP, EnumWindows, CWP_SKIPDISABLED, CWP_SKIPINVISIBLE, GetAncestor, GetClassNameW, GetDesktopWindow, GetMessageW, GetSystemMetrics, GetWindow,
    GetWindowLongPtrW, GetWindowPlacement, GetWindowRect, GetWindowThreadProcessId, InternalGetWindowText, IsWindow,
    PostMessageW, SendMessageTimeoutW, SetWindowPos, SystemParametersInfoW, TranslateMessage, GA_PARENT, GWL_EXSTYLE,
    GWL_STYLE, GW_OWNER, HWND_TOP, MSG, SC_CLOSE, SC_MAXIMIZE, SC_MINIMIZE, SC_RESTORE, SMTO_ABORTIFHUNG, SM_CXSCREEN,
    SM_CYSCREEN, SPI_GETWORKAREA, SWP_NOACTIVATE, SWP_NOMOVE, SWP_NOOWNERZORDER, SWP_NOSIZE, SWP_NOZORDER, WINDOWPLACEMENT,
    WINEVENT_OUTOFCONTEXT, WINEVENT_SKIPOWNPROCESS, WM_NCHITTEST, WM_SYSCOMMAND, WS_EX_TOOLWINDOW,
};

use crate::windows::{attribute_frames, fronts, Activation, Command, CursorKind, Desktop, CORE_CLASS as FRAME_CHILD, FRAME_CLASS, STANDARD_CURSORS};

/// Physical pixels everywhere. Must run before any window is read.
pub fn set_dpi_aware() -> bool {
    unsafe { SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2) != 0 }
}

/// Longest class name, title and image path read (characters).
const MAX_TEXT: usize = 512;
/// How long a hit test waits for a busy app (per window asked).
const HIT_TEST_TIMEOUT_MS: u32 = 100;
/// Nested child windows followed when hit-testing.
const MAX_CHILD_DEPTH: usize = 16;

fn hwnd(h: u64) -> HWND {
    h as usize as HWND
}

fn rect_of(r: RECT) -> Rect {
    Rect::new(r.left, r.top, r.right.saturating_sub(r.left), r.bottom.saturating_sub(r.top))
}

fn text(read: impl FnOnce(*mut u16, i32) -> i32) -> String {
    let mut buf = [0u16; MAX_TEXT];
    let n = read(buf.as_mut_ptr(), buf.len() as i32).clamp(0, buf.len() as i32) as usize;
    String::from_utf16_lossy(&buf[..n])
}

/// The visible frame (without the invisible resize borders), else the
/// window rectangle.
fn frame_bounds(h: HWND) -> Option<RECT> {
    let mut r: RECT = unsafe { zeroed() };
    let hr = unsafe { DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS as u32, (&mut r as *mut RECT).cast(), size_of::<RECT>() as u32) };
    if hr >= 0 {
        return Some(r);
    }
    let mut w: RECT = unsafe { zeroed() };
    (unsafe { GetWindowRect(h, &mut w) } != 0).then_some(w)
}

fn process_image(pid: u32) -> String {
    if pid == 0 {
        return String::new();
    }
    let p = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if p.is_null() {
        return String::new();
    }
    let mut buf = [0u16; MAX_TEXT];
    let mut len = buf.len() as u32;
    let ok = unsafe { QueryFullProcessImageNameW(p, PROCESS_NAME_WIN32, buf.as_mut_ptr(), &mut len) } != 0;
    unsafe { CloseHandle(p) };
    if ok { String::from_utf16_lossy(&buf[..len as usize]) } else { String::new() }
}

/// A packaged process's AppUserModelID (`GetApplicationUserModelId`);
/// None for a desktop program or when it can't be read.
fn process_aumid(pid: u32) -> Option<String> {
    let p = unsafe { OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid) };
    if p.is_null() {
        return None;
    }
    let mut buf = [0u16; 256]; // APPLICATION_USER_MODEL_ID_MAX_LENGTH is 130
    let mut len = buf.len() as u32;
    let rc = unsafe { GetApplicationUserModelId(p, &mut len, buf.as_mut_ptr()) };
    unsafe { CloseHandle(p) };
    if rc != 0 || len == 0 {
        return None;
    }
    let n = (len as usize).min(buf.len()).saturating_sub(1); // without the NUL
    let s = String::from_utf16_lossy(&buf[..n]);
    (!s.is_empty() && s.contains('!')).then_some(s)
}

pub struct Win32Desktop {
    /// pid → image path; pids are reused, so the cache is dropped whenever
    /// it grows past a bound (process names are cheap to read again).
    images: std::collections::HashMap<u32, String>,
    /// Store app frames → the hosted app's image ([`attribute_frames`]).
    frames: std::collections::HashMap<u64, String>,
    /// pid → the packaged app's AppUserModelID (None: not packaged).
    pid_aumids: std::collections::HashMap<u32, Option<String>>,
    /// App key (lowercase image path) → AUMID, for `GetIcon`: a Store
    /// app's exe often has no icon of its own; its package logo does.
    key_aumids: std::collections::HashMap<String, String>,
    /// process.v1 (set by the agent's main after the event channel exists).
    pub spawner: Option<crate::win_process::Win32Spawner>,
}

impl Default for Win32Desktop {
    fn default() -> Self {
        Self::new()
    }
}

impl Win32Desktop {
    pub fn new() -> Self {
        // AttachThreadInput needs a message queue on this (the main) thread.
        let mut msg: MSG = unsafe { zeroed() };
        unsafe { PeekMessageW(&mut msg, null_mut(), 0, 0, PM_NOREMOVE) };
        Self { images: Default::default(), frames: Default::default(), pid_aumids: Default::default(), key_aumids: Default::default(), spawner: None }
    }

    fn read(&mut self, h: HWND, work_area: &Rect) -> RawWindow {
        let mut pid = 0u32;
        unsafe { GetWindowThreadProcessId(h, &mut pid) };
        if self.images.len() > 1024 {
            self.images.clear();
        }
        let process = self.images.entry(pid).or_insert_with(|| process_image(pid)).clone();
        let style = unsafe { GetWindowLongPtrW(h, GWL_STYLE) } as u32;
        let ex_style = unsafe { GetWindowLongPtrW(h, GWL_EXSTYLE) } as u32;
        let mut cloaked = 0u32;
        unsafe { DwmGetWindowAttribute(h, DWMWA_CLOAKED as u32, (&mut cloaked as *mut u32).cast(), 4) };
        let rect = frame_bounds(h).map(rect_of).unwrap_or_default();
        let raw = RawWindow {
            hwnd: h as usize as u64,
            owner: unsafe { GetWindow(h, GW_OWNER) } as usize as u64,
            class: text(|p, n| unsafe { GetClassNameW(h, p, n) }),
            // Never sends a message, so a hung app cannot block the agent.
            title: text(|p, n| unsafe { InternalGetWindowText(h, p, n) }),
            style,
            ex_style,
            pid,
            process,
            // The AppUserModelID (shell property store) is not read yet:
            // app_key falls back to the process image (docs/05).
            aumid: None,
            cloaked,
            rect,
            restore_rect: None,
        };
        if !raw.minimized() {
            return raw;
        }
        // rcNormalPosition is in workspace coordinates (relative to the work
        // area) unless the window is a tool window.
        let mut wp: WINDOWPLACEMENT = unsafe { zeroed() };
        wp.length = size_of::<WINDOWPLACEMENT>() as u32;
        if unsafe { GetWindowPlacement(h, &mut wp) } == 0 {
            return raw;
        }
        let mut r = rect_of(wp.rcNormalPosition);
        if ex_style & WS_EX_TOOLWINDOW == 0 {
            r.x = r.x.saturating_add(work_area.x);
            r.y = r.y.saturating_add(work_area.y);
        }
        RawWindow { restore_rect: Some(r), ..raw }
    }

    /// Remembers the AUMID of a packaged process's image (read once per pid).
    fn note_aumid(&mut self, pid: u32, image: &str) {
        if pid == 0 || image.is_empty() {
            return;
        }
        if self.pid_aumids.len() > 1024 {
            self.pid_aumids.clear();
        }
        let aumid = self.pid_aumids.entry(pid).or_insert_with(|| process_aumid(pid)).clone();
        if let Some(aumid) = aumid {
            if self.key_aumids.len() > 1024 {
                self.key_aumids.clear();
            }
            self.key_aumids.insert(image.to_lowercase(), aumid);
        }
    }

    fn live(h: u64) -> Result<HWND, String> {
        let w = hwnd(h);
        if unsafe { IsWindow(w) } == 0 {
            return Err("the window is gone".into());
        }
        Ok(w)
    }
}

unsafe extern "system" fn collect(h: HWND, out: LPARAM) -> BOOL {
    let list = unsafe { &mut *(out as *mut Vec<HWND>) };
    if list.len() < 4096 {
        list.push(h);
    }
    1
}

/// True when display 1's current mode differs in size from the one Windows
/// stores for it: a program changed the mode for itself
/// (`ChangeDisplaySettings` with `CDS_FULLSCREEN`, which DXGI's exclusive
/// full screen also uses), and Windows puts the stored one back when the
/// program leaves or ends (WP7.1, `FullscreenState.exclusive`).
fn temporary_display_mode() -> bool {
    fn mode(which: u32) -> Option<(u32, u32)> {
        let mut m: DEVMODEW = unsafe { zeroed() };
        m.dmSize = size_of::<DEVMODEW>() as u16;
        let ok = unsafe { EnumDisplaySettingsW(std::ptr::null(), which, &mut m) } != 0;
        (ok && m.dmPelsWidth > 0 && m.dmPelsHeight > 0).then_some((m.dmPelsWidth, m.dmPelsHeight))
    }
    match (mode(ENUM_CURRENT_SETTINGS), mode(ENUM_REGISTRY_SETTINGS)) {
        (Some(now), Some(stored)) => now != stored,
        _ => false,
    }
}

impl WindowSource for Win32Desktop {
    fn display(&self) -> Display {
        let (w, h) = unsafe { (GetSystemMetrics(SM_CXSCREEN), GetSystemMetrics(SM_CYSCREEN)) };
        let rect = Rect::new(0, 0, w, h);
        let mut wa: RECT = unsafe { zeroed() };
        let ok = unsafe { SystemParametersInfoW(SPI_GETWORKAREA, 0, (&mut wa as *mut RECT).cast(), 0) } != 0;
        Display { rect, work_area: if ok { rect_of(wa) } else { rect }, temporary_mode: temporary_display_mode() }
    }

    fn windows(&mut self) -> Vec<RawWindow> {
        let mut handles: Vec<HWND> = Vec::new();
        unsafe { EnumWindows(Some(collect), &mut handles as *mut Vec<HWND> as LPARAM) };
        let work_area = self.display().work_area;
        // The agent's own windows (focus sink, atlas overlay) are never
        // reported: the overlay covers the whole display (WP5.4).
        let me = unsafe { GetCurrentProcessId() };
        let mut list: Vec<RawWindow> = handles.into_iter().map(|h| self.read(h, &work_area)).filter(|w| w.pid != me).collect();
        // A running Store app's CoreWindow is a child of its frame.
        let core: Vec<u16> = FRAME_CHILD.encode_utf16().chain(Some(0)).collect();
        let mut hosted = std::collections::HashMap::new();
        for w in list.iter().filter(|w| w.class == FRAME_CLASS) {
            let child = unsafe { FindWindowExW(hwnd(w.hwnd), null_mut(), core.as_ptr(), std::ptr::null()) };
            if child.is_null() {
                continue;
            }
            let mut pid = 0u32;
            unsafe { GetWindowThreadProcessId(child, &mut pid) };
            if pid != 0 && pid != w.pid {
                let image = self.images.entry(pid).or_insert_with(|| process_image(pid)).clone();
                self.note_aumid(pid, &image);
                hosted.insert(w.hwnd, image);
            }
        }
        attribute_frames(&mut list, &|h| hosted.get(&h).cloned(), &mut self.frames);
        let pids: Vec<(u32, String)> = list.iter().filter(|w| w.class != FRAME_CLASS).map(|w| (w.pid, w.process.clone())).collect();
        for (pid, image) in pids {
            self.note_aumid(pid, &image);
        }
        list
    }
}

impl Desktop for Win32Desktop {
    fn set_frame(&mut self, h: u64, frame: Rect) -> Result<(), String> {
        let w = Self::live(h)?;
        // SetWindowPos takes the outer rectangle, which has invisible resize
        // borders around the visible frame (same as zen-guest-helper.ps1).
        let mut outer: RECT = unsafe { zeroed() };
        if unsafe { GetWindowRect(w, &mut outer) } == 0 {
            return Err("GetWindowRect failed".into());
        }
        let vis = frame_bounds(w).unwrap_or(outer);
        let (l, t) = (vis.left - outer.left, vis.top - outer.top);
        let (r, b) = (outer.right - vis.right, outer.bottom - vis.bottom);
        let ok = unsafe {
            SetWindowPos(w, null_mut(), frame.x - l, frame.y - t, frame.w + l + r, frame.h + t + b,
                SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_NOACTIVATE)
        };
        if ok == 0 { Err("SetWindowPos failed".into()) } else { Ok(()) }
    }

    fn command(&mut self, h: u64, cmd: Command) -> Result<(), String> {
        let w = Self::live(h)?;
        // As if the title bar's button was used: the app may still ask
        // (unsaved changes) or refuse.
        let sc = match cmd {
            Command::Close => SC_CLOSE,
            Command::Minimize => SC_MINIMIZE,
            Command::Restore => SC_RESTORE,
            Command::Maximize => SC_MAXIMIZE,
        };
        if unsafe { PostMessageW(w, WM_SYSCOMMAND, sc as usize, 0) } == 0 {
            return Err("PostMessage failed".into());
        }
        Ok(())
    }

    fn hit_test(&mut self, h: u64, x: i32, y: i32) -> Result<i32, String> {
        let w = Self::live(h)?;
        // The child windows of this window under the point, deepest first,
        // then the window itself; only this window's own tree, whatever
        // overlaps it on the guest screen (tier 2 crops show the top window).
        let mut chain = vec![w as usize as u64];
        let mut cur = w;
        for _ in 0..MAX_CHILD_DEPTH {
            let mut p = POINT { x, y };
            if unsafe { ScreenToClient(cur, &mut p) } == 0 {
                break;
            }
            let child = unsafe { ChildWindowFromPointEx(cur, p, CWP_SKIPINVISIBLE | CWP_SKIPDISABLED) };
            if child.is_null() || child == cur {
                break;
            }
            chain.push(child as usize as u64);
            cur = child;
        }
        chain.reverse();
        // MAKELPARAM: signed 16-bit screen coordinates.
        let lparam = ((y as u16 as u32) << 16 | (x as u16 as u32)) as i32 as isize;
        let ask = |h: u64| {
            let mut result: usize = 0;
            let ok = unsafe { SendMessageTimeoutW(hwnd(h), WM_NCHITTEST, 0, lparam, SMTO_ABORTIFHUNG, HIT_TEST_TIMEOUT_MS, &mut result) };
            (ok != 0).then_some(result as isize as i32)
        };
        crate::windows::resolve_hit_test(&chain, ask).ok_or_else(|| "the window did not answer the hit test".into())
    }

    fn raise(&mut self, h: u64) -> Result<(), String> {
        let w = Self::live(h)?;
        let ok = unsafe { SetWindowPos(w, HWND_TOP, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE) };
        if ok == 0 { Err("SetWindowPos failed".into()) } else { Ok(()) }
    }

    fn foreground(&self) -> u64 {
        unsafe { GetForegroundWindow() as usize as u64 }
    }

    fn owner(&self, h: u64) -> u64 {
        unsafe { GetWindow(hwnd(h), GW_OWNER) as usize as u64 }
    }

    fn try_activate(&mut self, h: u64, how: Activation) {
        let Ok(w) = Self::live(h) else { return };
        match how {
            Activation::Direct => unsafe {
                SetForegroundWindow(w);
            },
            Activation::InputGrant => {
                // An empty mouse event: nothing moves or clicks, but this
                // process now sent the last input event. The secret lets it
                // past the agent's own injected-input hook (input_guard).
                let extra = crate::win_input_guard::secret();
                let input = INPUT { r#type: INPUT_MOUSE, Anonymous: INPUT_0 { mi: MOUSEINPUT { dx: 0, dy: 0, mouseData: 0, dwFlags: 0, time: 0, dwExtraInfo: extra } } };
                unsafe {
                    SendInput(1, &input, size_of::<INPUT>() as i32);
                    SetForegroundWindow(w);
                }
            }
            Activation::AttachInput => unsafe {
                let fg_thread = GetWindowThreadProcessId(GetForegroundWindow(), null_mut());
                let me = GetCurrentThreadId();
                let attached = fg_thread != 0 && fg_thread != me && AttachThreadInput(me, fg_thread, 1) != 0;
                BringWindowToTop(w);
                SetForegroundWindow(w);
                if attached {
                    AttachThreadInput(me, fg_thread, 0);
                }
            },
        }
        // The switch completes asynchronously: give Windows a moment.
        for _ in 0..ACTIVATE_WAIT_STEPS {
            if fronts(self, h, self.foreground()) {
                return;
            }
            std::thread::sleep(std::time::Duration::from_millis(5));
        }
    }

    fn thread_active(&self, h: u64) -> u64 {
        let tid = unsafe { GetWindowThreadProcessId(hwnd(h), null_mut()) };
        if tid == 0 {
            return 0;
        }
        let mut gui: GUITHREADINFO = unsafe { zeroed() };
        gui.cbSize = size_of::<GUITHREADINFO>() as u32;
        if unsafe { GetGUIThreadInfo(tid, &mut gui) } == 0 {
            return 0;
        }
        gui.hwndActive as usize as u64
    }

    fn pause(&mut self) {
        std::thread::sleep(std::time::Duration::from_millis(5));
    }

    fn composed(&mut self) {
        // DwmFlush returns after the next present. Without composition (it
        // fails), wait about one 60 Hz frame instead.
        if unsafe { DwmFlush() } < 0 {
            std::thread::sleep(std::time::Duration::from_millis(17));
        }
    }

    fn sink(&self) -> Option<u64> {
        match SINK.load(Ordering::Acquire) {
            0 => None,
            h => Some(h as u64),
        }
    }

    fn icon(&mut self, app_key: &str, size: u32) -> Result<Vec<u8>, String> {
        // A Store app: its package logo first, then whatever its exe has.
        if let Some(aumid) = self.key_aumids.get(&app_key.to_lowercase()).cloned() {
            if let Ok(png) = crate::win_icon::icon_png(&aumid, size) {
                return Ok(png);
            }
        }
        crate::win_icon::icon_png(app_key, size)
    }

    fn programs(&mut self) -> Result<Vec<crate::programs::RawProgram>, String> {
        crate::win_programs::programs()
    }

    fn launch(&mut self, id: &str) -> Result<String, String> {
        crate::win_programs::launch(id).map(|how| format!("{how:?}"))
    }

    fn program_for_aumid(&mut self, aumid: &str) -> Option<String> {
        // A packaged app whose window the agent has seen.
        if let Some((key, _)) = self.key_aumids.iter().find(|(_, a)| a.eq_ignore_ascii_case(aumid)) {
            return Some(key.clone());
        }
        // A desktop program's AUMID is often its known-folder path
        // (`{1AC14E77-…}\WindowsPowerShell\v1.0\powershell.exe`).
        known_folder_path(aumid).map(|p| p.to_lowercase())
    }

    fn spawner(&mut self) -> Option<&mut dyn crate::process::Spawner> {
        self.spawner.as_mut().map(|s| s as &mut dyn crate::process::Spawner)
    }
}

/// `{GUID}\rest` → `<known folder>\rest`; None for anything else.
fn known_folder_path(id: &str) -> Option<String> {
    use windows::Win32::UI::Shell::{SHGetKnownFolderPath, KNOWN_FOLDER_FLAG};
    let rest = id.strip_prefix('{')?;
    let (guid, path) = rest.split_once("}\\")?;
    let hex: String = guid.chars().filter(|c| *c != '-').collect();
    if hex.len() != 32 || path.is_empty() || path.contains("..") {
        return None;
    }
    let guid = windows::core::GUID::from_u128(u128::from_str_radix(&hex, 16).ok()?);
    let folder = unsafe { SHGetKnownFolderPath(&guid, KNOWN_FOLDER_FLAG(0), None) }.ok()?;
    let base = unsafe { folder.to_string() }.ok();
    unsafe { windows::Win32::System::Com::CoTaskMemFree(Some(folder.0 as *const _)) };
    Some(format!("{}\\{path}", base?))
}

/// 5 ms polls after an activation step before trying the next one.
const ACTIVATE_WAIT_STEPS: usize = 10;

// MARK: Foreground sink (Deactivate)

/// The agent's hidden top-level window, made by [`spawn_sink_window`].
static SINK: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

unsafe extern "system" fn sink_proc(h: HWND, msg: u32, wp: usize, lp: isize) -> isize {
    unsafe { DefWindowProcW(h, msg, wp, lp) }
}

/// Starts a thread owning an invisible, untitled tool window that can hold
/// the guest's foreground while a Mac app has focus (`Deactivate`). It is
/// never shown, so the window feed never reports it.
pub fn spawn_sink_window() -> std::io::Result<()> {
    std::thread::Builder::new().name("focus-sink".into()).spawn(|| {
        let class: Vec<u16> = "SeemlessFocusSink\0".encode_utf16().collect();
        let instance = unsafe { GetModuleHandleW(null_mut()) };
        let mut wc: WNDCLASSEXW = unsafe { zeroed() };
        wc.cbSize = size_of::<WNDCLASSEXW>() as u32;
        wc.lpfnWndProc = Some(sink_proc);
        wc.hInstance = instance;
        wc.lpszClassName = class.as_ptr();
        unsafe { RegisterClassExW(&wc) };
        let h = unsafe { CreateWindowExW(WS_EX_TOOLWINDOW, class.as_ptr(), null_mut(), WS_POPUP, 0, 0, 1, 1, null_mut(), null_mut(), instance, null_mut()) };
        if h.is_null() {
            transport::log::log("could not create the focus sink window: Deactivate will fail");
            return;
        }
        SINK.store(h as usize, Ordering::Release);
        let mut msg: MSG = unsafe { zeroed() };
        while unsafe { GetMessageW(&mut msg, null_mut(), 0, 0) } > 0 {
            unsafe {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    })?;
    Ok(())
}

// MARK: Hiding Windows' pointer (SetPointerHidden)

/// Blanks (`true`) or restores (`false`) Windows' system cursors (docs/05
/// "Pointer"). UTM's viogpu3d draws a software cursor into the scanout, so
/// the host cannot leave it out of Zen's pixels; transparent system cursors
/// draw nothing. `SetSystemCursor` swaps the image behind the shared handle
/// (the handles the cursor watch compares stay valid), so `CursorShape`
/// keeps working. Restoring reloads the user's scheme (`SPI_SETCURSORS`).
/// Returns a line for the log.
pub fn hide_system_cursors(hidden: bool) -> String {
    use windows_sys::Win32::UI::WindowsAndMessaging::{CreateCursor, SetSystemCursor, SM_CXCURSOR, SM_CYCURSOR};
    if !hidden {
        return restore_system_cursors();
    }
    let w = unsafe { GetSystemMetrics(SM_CXCURSOR) }.clamp(16, 256);
    let h = unsafe { GetSystemMetrics(SM_CYCURSOR) }.clamp(16, 256);
    // Monochrome masks, rows padded to 16 bits: AND all ones keeps the
    // screen, XOR all zeros changes nothing.
    let row = ((w as usize + 15) / 16) * 2;
    let and_mask = vec![0xFFu8; row * h as usize];
    let xor_mask = vec![0u8; row * h as usize];
    let instance = unsafe { GetModuleHandleW(null_mut()) };
    let (mut done, mut failed) = (0, Vec::new());
    for id in crate::windows::blanked_cursor_ids() {
        // SetSystemCursor takes ownership of (destroys) the handle: one each.
        let cur = unsafe { CreateCursor(instance, 0, 0, w, h, and_mask.as_ptr().cast(), xor_mask.as_ptr().cast()) };
        if cur.is_null() || unsafe { SetSystemCursor(cur, id) } == 0 {
            failed.push(id);
        } else {
            done += 1;
        }
    }
    if failed.is_empty() {
        format!("pointer: Windows' cursors hidden ({done})")
    } else {
        format!("pointer: Windows' cursors hidden ({done}), not {failed:?}: {}", std::io::Error::last_os_error())
    }
}

/// Gives Windows its cursors back (the user's scheme from the registry).
/// Harmless when nothing was blanked: run at agent start (after a crash
/// left them blank), on exit and on a panic.
pub fn restore_system_cursors() -> String {
    use windows_sys::Win32::UI::WindowsAndMessaging::SPI_SETCURSORS;
    if unsafe { SystemParametersInfoW(SPI_SETCURSORS, 0, null_mut(), 0) } != 0 {
        "pointer: Windows' cursors restored".into()
    } else {
        format!("pointer: restoring Windows' cursors failed: {}", std::io::Error::last_os_error())
    }
}

// MARK: Cursor shape

/// How often the pointer's shape is read (once a frame).
const CURSOR_POLL: std::time::Duration = std::time::Duration::from_millis(16);

/// Starts a thread that reads the global cursor (`GetCursorInfo`) once a
/// frame and sends `msg(kind)` to `tx` whenever its kind changes.
pub fn spawn_cursor_watch<T: Send + 'static>(tx: Sender<T>, msg: fn(CursorKind) -> T) -> std::io::Result<()> {
    std::thread::Builder::new().name("cursor".into()).spawn(move || {
        // System cursors are shared handles: loaded once, compared by value.
        let standard: Vec<(u64, CursorKind)> = STANDARD_CURSORS
            .iter()
            .map(|&(idc, k)| (unsafe { LoadCursorW(null_mut(), idc as usize as *const u16) } as usize as u64, k))
            .filter(|(h, _)| *h != 0)
            .collect();
        let mut last = None;
        loop {
            let mut ci: CURSORINFO = unsafe { zeroed() };
            ci.cbSize = size_of::<CURSORINFO>() as u32;
            if unsafe { GetCursorInfo(&mut ci) } != 0 {
                let kind = crate::windows::cursor_kind(ci.hCursor as usize as u64, ci.flags & CURSOR_SHOWING != 0, &standard);
                if last != Some(kind) {
                    last = Some(kind);
                    if tx.send(msg(kind)).is_err() {
                        return;
                    }
                }
            }
            std::thread::sleep(CURSOR_POLL);
        }
    })?;
    Ok(())
}

// MARK: WinEvents

static WAKE: OnceLock<Box<dyn Fn() + Send + Sync>> = OnceLock::new();
/// Set by the hook, cleared by the main loop before it re-reads the list,
/// so a storm of events (LOCATIONCHANGE during a drag) wakes it once.
static DIRTY: AtomicBool = AtomicBool::new(false);

/// Clears the dirty flag; call right before re-reading the window list.
pub fn take_dirty() -> bool {
    DIRTY.swap(false, Ordering::AcqRel)
}

unsafe extern "system" fn on_event(_: HWINEVENTHOOK, event: u32, h: HWND, id_object: i32, id_child: i32, _: u32, _: u32) {
    if h.is_null() || WinEvent::from_code(event).is_none() || !WinEvent::is_window_level(id_object, id_child) {
        return;
    }
    // Top-level windows only: child controls fire CREATE/SHOW constantly.
    if unsafe { GetAncestor(h, GA_PARENT) } != unsafe { GetDesktopWindow() } {
        return;
    }
    if !DIRTY.swap(true, Ordering::AcqRel)
        && let Some(wake) = WAKE.get()
    {
        wake();
    }
}

/// Starts a thread that hooks the WinEvents `windows_model::WinEvent`
/// lists (out of context, so no DLL is injected) and sends a message to `tx`
/// (made by `msg`) when the window list may have changed. At most one hook
/// per process.
pub fn spawn_event_hook<T: Send + 'static>(tx: Sender<T>, msg: fn() -> T) -> std::io::Result<()> {
    let tx = std::sync::Mutex::new(tx);
    if WAKE.set(Box::new(move || {
        let _ = tx.lock().map(|t| t.send(msg()));
    })).is_err() {
        return Err(std::io::Error::other("the WinEvent hook is already running"));
    }
    std::thread::Builder::new().name("winevents".into()).spawn(|| {
        // Two ranges: EVENT_SYSTEM_FOREGROUND..MINIMIZEEND, EVENT_OBJECT_CREATE..UNCLOAKED.
        let flags = WINEVENT_OUTOFCONTEXT | WINEVENT_SKIPOWNPROCESS;
        for (lo, hi) in [(0x0003, 0x0017), (0x8000, 0x8018)] {
            let hook = unsafe { SetWinEventHook(lo, hi, null_mut(), Some(on_event), 0, 0, flags) };
            if hook.is_null() {
                transport::log::log(&format!("SetWinEventHook({lo:#x}..{hi:#x}) failed"));
            }
        }
        // Out-of-context hooks are delivered through this thread's queue.
        let mut msg: MSG = unsafe { zeroed() };
        while unsafe { GetMessageW(&mut msg, null_mut(), 0, 0) } > 0 {
            unsafe {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    })?;
    Ok(())
}
