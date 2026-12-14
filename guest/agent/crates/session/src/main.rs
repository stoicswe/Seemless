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
    let atlas = match capture::win::spawn(tx.clone(), Msg::Atlas) {
        Ok(h) => Some(h),
        Err(e) => {
            log(&format!("no atlas thread ({e}): Zen falls back to desktop crops"));
            None
        }
    };
    if let Err(e) = session::win::spawn_event_hook(tx, || Msg::WindowsDirty) {
        log(&format!("no WinEvent hook ({e}): windows are re-read every {} ms only", POLL.as_millis()));
    }
    let mut core = Core::new(build.clone(), rules);
    log(&format!("{build} connected to {pipe}"));
    let mut actions = core.connected();
    let mut next_refresh: Option<Instant> = None;
    loop {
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
                Action::Atlas(c) => {
                    if let Some(a) = &atlas {
                        a.send(c);
                    }
                }
                Action::Disconnect(why) => {
                    log(&format!("disconnecting: {why}"));
                    (d.close)();
                    std::process::exit(1);
                }
            }
        }
        // While a host is connected: re-read the window list once per frame
        // after WinEvents (they only mark it dirty), and every POLL anyway,
        // since a missed event must not leave the host out of date.
        let timeout = match (core.tracking_windows(), next_refresh) {
            (false, _) => None,
            (true, Some(t)) => Some(t.saturating_duration_since(Instant::now())),
            (true, None) => Some(POLL),
        };
        let msg = match timeout {
            None => rx.recv().map_err(|_| RecvTimeoutError::Disconnected),
            Some(t) => rx.recv_timeout(t),
        };
        actions = core.tick(Instant::now());
        match msg {
            Ok(Msg::Pipe(Received::Envelope(env))) => actions.extend(core.handle(env, &mut desk)),
            Ok(Msg::Pipe(Received::Reset(why))) | Ok(Msg::Pipe(Received::Closed(why))) => {
                log(&format!("pipe closed: {why}"));
                std::process::exit(0);
            }
            Ok(Msg::Cursor(kind)) => actions.extend(core.cursor_changed(kind)),
            Ok(Msg::Atlas(e)) => actions.extend(core.atlas_event(e)),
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
            Err(RecvTimeoutError::Disconnected) => std::process::exit(0),
        }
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
    use windows_sys::Win32::System::Registry::{RegSetKeyValueW, HKEY_CURRENT_USER, REG_DWORD};
    use windows_sys::Win32::UI::WindowsAndMessaging::{SendMessageTimeoutW, HWND_BROADCAST, SMTO_ABORTIFHUNG, WM_SETTINGCHANGE};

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
}

#[cfg(not(windows))]
fn main() {
    eprintln!("seemless-agent runs only on Windows (build with --target aarch64-pc-windows-msvc)");
    std::process::exit(1);
}
