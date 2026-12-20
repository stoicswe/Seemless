//! Per-user session agent: windows, capture, input assist, clipboard, shell integration (docs/06).
//!
//! Started by the service as `seemless-agent.exe --pipe <path>`. Exits when
//! the pipe closes; the service starts a new one.
#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    use std::sync::mpsc::{self, RecvTimeoutError};
    use std::time::Instant;
    use proto::frame::Channel;
    use session::{Action, Core};
    use transport::link::{self, Received, Writer};
    use transport::log::{log, log_to_file};

    if let Some(dir) = std::env::var_os("LOCALAPPDATA") {
        let _ = log_to_file(&std::path::Path::new(&dir).join(r"Seemless\logs\agent.log"));
    }
    let args: Vec<String> = std::env::args().collect();
    // The unelevated activation helper (process.v1): exit code = pid.
    if args.iter().any(|a| a == "--activate") {
        std::process::exit(session::win_process::activation_helper(&args) as i32);
    }
    let Some(pipe) = args.iter().position(|a| a == "--pipe").and_then(|i| args.get(i + 1)) else {
        log("usage: seemless-agent --pipe <path> (the service starts this)");
        std::process::exit(2);
    };
    let mut build = format!("seemless-agent {}", env!("CARGO_PKG_VERSION"));
    if let Some(rev) = option_env!("SEEMLESS_AGENT_REV") {
        build.push_str(&format!(" ({rev})"));
    }
    let d = match transport::win::pipe_connect(pipe) {
        Ok(d) => d,
        Err(e) => {
            log(&format!("cannot open {pipe}: {e}"));
            std::process::exit(1);
        }
    };
    if !session::win::set_dpi_aware() {
        log("could not make the agent per-monitor DPI aware: window rectangles may be scaled");
    }
    // A crashed or killed agent may have left Windows' cursors blank
    // (SetPointerHidden): give them back before anything else, and on any
    // panic. Desktop mode needs Windows' pointer.
    log(&session::win::restore_system_cursors());
    let default_hook = std::panic::take_hook();
    std::panic::set_hook(Box::new(move |info| {
        let _ = session::win::restore_system_cursors();
        default_hook(info);
    }));
    let rules = load_rules();
    let mut desk = session::win::Win32Desktop::new();

    let (tx, rx) = mpsc::channel::<Msg>();
    let writer = Writer::spawn("pipe", d.writer, |e| log(&format!("pipe write failed: {e}"))).expect("writer thread");
    link::spawn_reader("pipe", d.reader, Channel::Control, tx.clone(), Msg::Pipe).expect("reader thread");
    if let Err(e) = session::win::spawn_cursor_watch(tx.clone(), Msg::Cursor) {
        log(&format!("no cursor watch ({e}): the Mac pointer stays an arrow"));
    }
    if let Err(e) = session::win::spawn_sink_window() {
        log(&format!("no focus sink window ({e}): Deactivate will fail"));
    }
    // Real input only (docs/spikes/real-input-only.md §7): injected keyboard
    // and mouse events (SendInput, macro tools, autoclickers) are dropped.
    match session::win_input_guard::spawn(log) {
        Ok(()) => log("real input: injected keyboard and mouse input is dropped"),
        Err(e) => log(&format!("real input: could not install the input hooks ({e}): injected input is NOT blocked")),
    }
    let atlas = match capture::win::spawn(tx.clone(), Msg::Atlas) {
        Ok(h) => Some(h),
        Err(e) => {
            log(&format!("no atlas thread ({e}): Zen falls back to desktop crops"));
            None
        }
    };
    {
        let tx = tx.clone();
        desk.spawner = Some(session::win_process::Win32Spawner::new(move |e| {
            let _ = tx.send(Msg::Process(e));
        }));
    }
    let clipboard = {
        let tx = tx.clone();
        match session::win_clipboard::spawn(move |reply_to, outcome| {
            let _ = tx.send(Msg::Clipboard(reply_to, outcome));
        }) {
            Ok(c) => Some(c),
            Err(e) => {
                log(&format!("no clipboard thread ({e}): Mac copies do not reach Windows"));
                None
            }
        }
    };
    let toasts = match session::win_notify::spawn(tx.clone(), Msg::Toasts, log) {
        Ok(t) => Some(t),
        Err(e) => {
            log(&format!("no toast thread ({e}): no notifications for the host"));
            None
        }
    };
    if let Err(e) = session::win::spawn_event_hook(tx, || Msg::WindowsDirty) {
        log(&format!("no WinEvent hook ({e}): windows are re-read every {} ms only", POLL.as_millis()));
    }
    // Windows' own sounds: the service set this user's registry before
    // starting us; Windows' copy of the beep switch follows it now.
    log(&theme::sync_beep());
    let mut core = Core::new(build.clone(), rules);
    log(&format!("{build} connected to {pipe}"));
    let mut actions = core.connected();
    let mut next_refresh: Option<Instant> = None;
    loop {
        // Replies made while acting (a job the clipboard thread could not take).
        let mut later = Vec::new();
        for a in actions.drain(..) {
            match a {
                Action::Send(env) => {
                    writer.send(&env);
                }
                Action::Log(line) => log(&line),
                Action::SetAppearance(a) => match theme::set(a == proto::v1::Appearance::Dark) {
                    Ok(()) => log(&format!("appearance: {}", a.as_str_name())),
                    Err(e) => log(&format!("appearance not set: {e}")),
                },
                Action::SetBeep(on) => log(&theme::set_beep(on)),
                Action::HidePointer(hidden) => log(&session::win::hide_system_cursors(hidden)),
                Action::Atlas(c) => {
                    if let Some(a) = &atlas {
                        a.send(c);
                    }
                }
                Action::Toasts(c) => {
                    if let Some(t) = &toasts {
                        t.send(c);
                    }
                }
                Action::Clipboard { reply_to, content } => {
                    if !clipboard.as_ref().is_some_and(|c| c.set(reply_to, content)) {
                        let why = (proto::v1::error::Code::Unsupported, "no clipboard thread".to_owned());
                        later.extend(core.clipboard_done(reply_to, Err(why)));
                    }
                }
                Action::Disconnect(why) => {
                    log(&format!("disconnecting: {why}"));
                    restore_cursors_if(&core);
                    (d.close)();
                    std::process::exit(1);
                }
            }
        }
        // While a host is connected: re-read the window list once per frame
        // after WinEvents (they only mark it dirty), and every POLL anyway,
        // since a missed event must not leave the host out of date.
        let timeout = match (core.tracking_windows(), next_refresh) {
            // A blanked pointer must come back when its lease runs out.
            // ...and held launches be ended when nobody adopts them.
            (false, _) if core.pointer_hidden() || core.holding_launches() => Some(POLL),
            (false, _) => None,
            (true, Some(t)) => Some(t.saturating_duration_since(Instant::now())),
            (true, None) => Some(POLL),
        };
        let msg = match timeout {
            None => rx.recv().map_err(|_| RecvTimeoutError::Disconnected),
            Some(t) => rx.recv_timeout(t),
        };
        actions = core.tick(Instant::now());
        actions.extend(core.tick_processes(Instant::now(), &mut desk));
        actions.append(&mut later);
        match msg {
            Ok(Msg::Pipe(Received::Envelope(env))) => actions.extend(core.handle(env, &mut desk)),
            Ok(Msg::Pipe(Received::Reset(why))) | Ok(Msg::Pipe(Received::Closed(why))) => {
                log(&format!("pipe closed: {why}"));
                restore_cursors_if(&core);
                std::process::exit(0);
            }
            Ok(Msg::Cursor(kind)) => actions.extend(core.cursor_changed(kind)),
            Ok(Msg::Atlas(e)) => actions.extend(core.atlas_event(e)),
            Ok(Msg::Toasts(p)) => actions.extend(core.toasts_polled(p, &mut desk)),
            Ok(Msg::Process(e)) => actions.extend(core.process_event(e, Instant::now())),
            Ok(Msg::Clipboard(reply_to, outcome)) => actions.extend(core.clipboard_done(reply_to, outcome)),
            Ok(Msg::WindowsDirty) => {
                if next_refresh.is_none() {
                    next_refresh = Some(Instant::now() + FRAME);
                }
            }
            Err(RecvTimeoutError::Timeout) => {
                next_refresh = None;
                session::win::take_dirty();
                actions.extend(core.windows_changed(&mut desk));
            }
            Err(RecvTimeoutError::Disconnected) => {
                restore_cursors_if(&core);
                std::process::exit(0)
            }
        }
    }
}

/// On the way out: Windows gets its cursors back if Zen had them blanked.
#[cfg(windows)]
fn restore_cursors_if(core: &session::Core) {
    if core.pointer_hidden() {
        transport::log::log(&session::win::restore_system_cursors());
    }
}

/// What wakes the session agent's loop.
#[cfg(windows)]
#[derive(Debug)]
enum Msg {
    Pipe(transport::link::Received),
    /// A WinEvent hit a top-level window.
    WindowsDirty,
    /// The pointer's shape changed.
    Cursor(session::windows::CursorKind),
    /// From the atlas thread (WP5.4).
    Atlas(capture::Event),
    /// From the toast thread (notifications.v1).
    Toasts(session::notifications::Poll),
    /// From the process watchers (process.v1).
    Process(session::process::Event),
    /// The clipboard thread finished a job (clipboard.v1).
    Clipboard(u64, session::win_clipboard::Outcome),
}

/// Coalescing delay after a WinEvent: one window-list read per frame.
#[cfg(windows)]
const FRAME: std::time::Duration = std::time::Duration::from_millis(16);
/// Re-read the list this often even without WinEvents.
#[cfg(windows)]
const POLL: std::time::Duration = std::time::Duration::from_millis(1000);

/// The classification rules: `rules.toml` beside the agent (copied from the
/// tools ISO's `agent/` folder by install.cmd) over the built-in defaults.
#[cfg(windows)]
fn load_rules() -> windows_model::Rules {
    use transport::log::log;
    let path = std::env::current_exe().ok().and_then(|p| p.parent().map(|d| d.join("rules.toml")));
    let Some(text) = path.as_ref().and_then(|p| std::fs::read_to_string(p).ok()) else {
        return windows_model::Rules::defaults();
    };
    match windows_model::Rules::with_overrides(&text) {
        Ok(r) => {
            log(&format!("rules: {} with overrides from {}", r.len(), path.unwrap().display()));
            r
        }
        Err(e) => {
            log(&format!("ignoring {}: {e}", path.unwrap().display()));
            windows_model::Rules::defaults()
        }
    }
}

/// Windows' light/dark setting for the signed-in user (WP4.4).
#[cfg(windows)]
mod theme {
    use std::ptr::null_mut;
    use transport::win::wide;
    use windows_sys::Win32::System::Registry::{RegGetValueW, RegSetKeyValueW, HKEY_CURRENT_USER, REG_DWORD, RRF_RT_REG_SZ};
    use windows_sys::Win32::UI::WindowsAndMessaging::{
        SendMessageTimeoutW, SystemParametersInfoW, HWND_BROADCAST, SMTO_ABORTIFHUNG, SPIF_SENDCHANGE, SPIF_UPDATEINIFILE,
        SPI_GETBEEP, SPI_SETBEEP, WM_SETTINGCHANGE,
    };

    const KEY: &str = r"Software\Microsoft\Windows\CurrentVersion\Themes\Personalize";

    /// Writes AppsUseLightTheme and SystemUsesLightTheme, then tells every
    /// window ("ImmersiveColorSet") so Explorer and apps switch at once.
    pub fn set(dark: bool) -> Result<(), String> {
        let light: u32 = u32::from(!dark);
        let key = wide(KEY);
        for name in ["AppsUseLightTheme", "SystemUsesLightTheme"] {
            let n = wide(name);
            let r = unsafe {
                RegSetKeyValueW(HKEY_CURRENT_USER, key.as_ptr(), n.as_ptr(), REG_DWORD, (&light as *const u32).cast(), 4)
            };
            if r != 0 {
                return Err(format!("{name}: registry error {r}"));
            }
        }
        let topic = wide("ImmersiveColorSet");
        unsafe {
            SendMessageTimeoutW(HWND_BROADCAST, WM_SETTINGCHANGE, 0, topic.as_ptr() as isize, SMTO_ABORTIFHUNG, 2000, null_mut());
        }
        Ok(())
    }

    /// Windows' beep switch for this session (error dialogs, `MessageBeep`).
    /// Also writes `Control Panel\Sound` `Beep` (SPIF_UPDATEINIFILE).
    pub fn set_beep(on: bool) -> String {
        let ok = unsafe {
            SystemParametersInfoW(SPI_SETBEEP, u32::from(on), null_mut(), SPIF_UPDATEINIFILE | SPIF_SENDCHANGE)
        } != 0;
        if ok {
            format!("system sounds: beep {}", if on { "on" } else { "off" })
        } else {
            format!("system sounds: SPI_SETBEEP failed ({})", std::io::Error::last_os_error())
        }
    }

    /// Makes the session's beep switch match the registry (`Beep` "no" = off).
    pub fn sync_beep() -> String {
        let (k, v) = (wide(r"Control Panel\Sound"), wide("Beep"));
        let mut buf = [0u16; 16];
        let mut bytes = (buf.len() * 2) as u32;
        let r = unsafe {
            RegGetValueW(HKEY_CURRENT_USER, k.as_ptr(), v.as_ptr(), RRF_RT_REG_SZ, null_mut(), buf.as_mut_ptr().cast(), &mut bytes)
        };
        if r != 0 {
            return "system sounds: no Beep value; beep switch left as is".into();
        }
        let len = (bytes as usize / 2).saturating_sub(1).min(buf.len());
        let on = !String::from_utf16_lossy(&buf[..len]).eq_ignore_ascii_case("no");
        let mut cur: i32 = 0;
        unsafe { SystemParametersInfoW(SPI_GETBEEP, 0, (&mut cur as *mut i32).cast(), 0) };
        if (cur != 0) == on { format!("system sounds: beep already {}", if on { "on" } else { "off" }) } else { set_beep(on) }
    }
}

#[cfg(not(windows))]
fn main() {
    eprintln!("seemless-agent runs only on Windows (build with --target aarch64-pc-windows-msvc)");
    std::process::exit(1);
}
