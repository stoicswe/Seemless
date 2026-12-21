//! The `windows.v1` family in the session agent (docs/05, docs/06
//! "Windows (seamless)", WP5.2).
//!
//! [`Windows`] is sans-IO: it reads the desktop and applies host requests
//! through the [`Desktop`] trait, which the Win32 side implements
//! (`win::desktop`) and tests fake with recorded dumps.
//!
//! - After the host's Hello (forwarded by the service) it sends a
//!   `WindowSnapshot`, then `WindowAdded/Updated/Removed` and
//!   `FullscreenState` from [`Windows::refresh`], which the main loop calls
//!   at most once per frame while WinEvents arrive, and on a slow timer.
//! - Host requests name windows by the agent's ids. Only windows the agent
//!   currently reports can be moved, commanded, raised or hit-tested: the
//!   host is not trusted with arbitrary HWNDs (the service forwards whatever
//!   the host sends).
//! - Focus (WP5.3): `Activate` makes a window the guest's foreground window
//!   despite Windows' foreground lock ([`activate`], the steps in
//!   [`Activation`]), `Deactivate` parks the foreground on a hidden agent
//!   window, and [`Windows::refresh`] reports `ForegroundChanged`.
//! - The pointer's shape ([`cursor_kind`], [`CursorReporter`]) goes to the
//!   host as `CursorShape`, so the Mac shows the matching native cursor.
//! - Icons (WP6.8b): `GetIcon` names an `icon_id` the agent reported; the
//!   reply is the program's icon as a PNG in `IconImage` (sizes 32, 64 and
//!   256; [`crate::icon`]).
//! - Store apps run inside `ApplicationFrameHost.exe`'s frame window;
//!   [`attribute_frames`] reports the hosted app's own exe instead, so each
//!   app is its own program (and its own Mac app, WP6.8).

use proto::v1::envelope::Body;
pub use proto::v1::cursor_shape::Kind as CursorKind;
use proto::v1::{error, launch, window_command, Ack, Activated, CursorShape, Error as ProtoError, ForegroundChanged, FullscreenState, HitTestResult, IconImage, Point};

use crate::icon::{IconCache, INLINE_SIZES, MAX_ICON_PNG};
use crate::programs::{Programs, RawProgram};
use windows_model::raw::ex_style;
use windows_model::{RawWindow, Rect, Rules, Tracker, WindowSource};

/// Largest width or height a host may ask for, in guest pixels.
pub const MAX_RECT_SIDE: u32 = 16_384;

/// `WM_SYSCOMMAND` actions (the title bar's buttons).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Command {
    Close,
    Minimize,
    Restore,
    Maximize,
}

/// The Win32 side: the window list plus the few actions the host may ask
/// for. Every method gets an HWND the tracker reported.
pub trait Desktop: WindowSource {
    /// Moves and sizes the window so its *visible* frame
    /// (`DWMWA_EXTENDED_FRAME_BOUNDS`, as reported) becomes `frame`, without
    /// activating it or changing the z-order.
    fn set_frame(&mut self, hwnd: u64, frame: Rect) -> Result<(), String>;
    fn command(&mut self, hwnd: u64, cmd: Command) -> Result<(), String>;
    /// `WM_NCHITTEST` at a guest screen point.
    fn hit_test(&mut self, hwnd: u64, x: i32, y: i32) -> Result<i32, String>;
    /// Raises the window (and Windows raises its owned windows) to the top
    /// without activating it (`PointerFocus`).
    fn raise(&mut self, hwnd: u64) -> Result<(), String>;
    /// `GetForegroundWindow` (0: none).
    fn foreground(&self) -> u64;
    /// `GetWindow(GW_OWNER)` (0: none).
    fn owner(&self, hwnd: u64) -> u64;
    /// One way of asking Windows to make `hwnd` the foreground window. Windows
    /// switches asynchronously: implementations wait a moment for it, and
    /// [`activate`] checks [`Self::foreground`] afterwards.
    fn try_activate(&mut self, hwnd: u64, how: Activation);
    /// A short wait (5 ms) while Windows finishes an activation.
    fn pause(&mut self);
    /// The active window as `hwnd`'s own thread sees it
    /// (`GetGUIThreadInfo(..).hwndActive`; 0: none). Windows sets it only once
    /// that thread has processed the activation.
    fn thread_active(&self, hwnd: u64) -> u64;
    /// Waits until the compositor has presented a frame (`DwmFlush`). Windows
    /// hit-tests the pointer against what DWM last composed, so for about a
    /// frame after a raise a click still lands on the window that was on top.
    fn composed(&mut self);
    /// The agent's own hidden window, which takes the foreground on
    /// `Deactivate` (None: it could not be created).
    fn sink(&self) -> Option<u64>;
    /// The program's icon for an app key the tracker reported, as a PNG of
    /// `size`×`size` pixels.
    fn icon(&mut self, app_key: &str, size: u32) -> Result<Vec<u8>, String> {
        let _ = (app_key, size);
        Err("icons are not available here".into())
    }
    /// The shell's Apps folder (`ListApps`, [`crate::programs`]).
    fn programs(&mut self) -> Result<Vec<RawProgram>, String> {
        Err("the program list is not available here".into())
    }
    /// Starts a program by an id [`Self::programs`] returned, as the signed-in
    /// user would from Start. `Ok`: how, for the agent's log.
    fn launch(&mut self, id: &str) -> Result<String, String> {
        let _ = id;
        Err("launching is not available here".into())
    }
    /// The `Window.app_key` (lowercase exe path) of the program an AUMID
    /// names, for matching a toast to its program's windows; None when
    /// unknown.
    fn program_for_aumid(&mut self, aumid: &str) -> Option<String> {
        let _ = aumid;
        None
    }
    /// The process starter (`process.v1`); None where there is none.
    fn spawner(&mut self) -> Option<&mut dyn crate::process::Spawner> {
        None
    }
}

/// `ApplicationFrameWindow`: the frame `ApplicationFrameHost.exe` draws
/// around a Store (UWP) app.
pub const FRAME_CLASS: &str = "ApplicationFrameWindow";
/// The app's own window inside that frame.
pub const CORE_CLASS: &str = "Windows.UI.Core.CoreWindow";
/// Frames remembered (pid reuse aside, a frame keeps its app).
const MAX_FRAMES: usize = 256;

/// Store apps' frames belong to `ApplicationFrameHost.exe`, which hosts
/// every such app: grouping by its exe would make Settings, Calculator and
/// Photos one program. This gives each frame the image of the app inside
/// it (`process` only; `pid` and everything else stay the frame's):
///
/// 1. `hosted`: the image of the frame's child `CoreWindow` (a running app);
/// 2. else what this frame had before (`known`, a suspended or minimised
///    app's `CoreWindow` moves back to the top level);
/// 3. else a top-level `CoreWindow` with the same non-empty title.
///
/// A frame with no app found keeps `ApplicationFrameHost.exe`.
pub fn attribute_frames(windows: &mut [RawWindow], hosted: &dyn Fn(u64) -> Option<String>, known: &mut std::collections::HashMap<u64, String>) {
    let cores: Vec<(String, String)> = windows
        .iter()
        .filter(|w| w.class == CORE_CLASS && !w.title.is_empty() && !w.process.is_empty())
        .map(|w| (w.title.clone(), w.process.clone()))
        .collect();
    known.retain(|h, _| windows.iter().any(|w| w.hwnd == *h));
    for w in windows.iter_mut().filter(|w| w.class == FRAME_CLASS) {
        let image = hosted(w.hwnd)
            .filter(|s| !s.is_empty())
            .or_else(|| known.get(&w.hwnd).cloned())
            .or_else(|| (!w.title.is_empty()).then(|| cores.iter().find(|(t, _)| *t == w.title).map(|(_, p)| p.clone())).flatten());
        if let Some(image) = image {
            if known.len() < MAX_FRAMES || known.contains_key(&w.hwnd) {
                known.insert(w.hwnd, image.clone());
            }
            w.process = image;
        }
    }
}

/// The ways the agent asks for the foreground, cheapest first (docs/06
/// "Focus"). `SetForegroundWindow` from a background process is refused
/// unless it "received the last input event"; the host's input arrives
/// through QEMU's virtual tablet and keyboard, never through the agent.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Activation {
    /// `SetForegroundWindow` alone: works when the lock is not engaged.
    Direct,
    /// An empty `SendInput` mouse event first, so the agent sent the last
    /// input event, then `SetForegroundWindow`.
    InputGrant,
    /// `AttachThreadInput` to the foreground window's thread, then
    /// `BringWindowToTop` + `SetForegroundWindow`, detached at once
    /// (last: a hung foreground thread can stall the attached agent).
    AttachInput,
}

pub const ACTIVATION_STEPS: [Activation; 3] = [Activation::Direct, Activation::InputGrant, Activation::AttachInput];

/// Owner links followed when deciding what counts as "this window in front".
const MAX_OWNER_DEPTH: usize = 8;

/// True if `fg` is `hwnd` or one of its owned windows (a modal dialog in
/// front of its owner counts: Windows itself sends activation there).
pub fn fronts(desk: &dyn Desktop, hwnd: u64, fg: u64) -> bool {
    let mut cur = fg;
    for _ in 0..=MAX_OWNER_DEPTH {
        if cur == 0 {
            return false;
        }
        if cur == hwnd {
            return true;
        }
        cur = desk.owner(cur);
    }
    false
}

/// The foreground part of [`activate`] only, for the agent's invisible sink
/// window (`Deactivate`), which is never "on top" of anything.
pub fn take_foreground(desk: &mut dyn Desktop, hwnd: u64) -> Result<Option<Activation>, String> {
    if fronts(desk, hwnd, desk.foreground()) {
        return Ok(None);
    }
    match ACTIVATION_STEPS.into_iter().find(|&step| {
        desk.try_activate(hwnd, step);
        fronts(desk, hwnd, desk.foreground())
    }) {
        Some(step) => Ok(Some(step)),
        None => Err(format!("Windows kept window {:#x} in the foreground", desk.foreground())),
    }
}

/// True when no other shown window that overlaps `hwnd` is above it in the
/// z-order. `windows` is top to bottom, as `EnumWindows` lists them.
/// Windows owned by `hwnd` (its dialogs), the always-on-top band (the
/// taskbar), and invisible, minimised, cloaked or empty windows don't count.
pub fn on_top(windows: &[RawWindow], hwnd: u64) -> bool {
    let Some(target) = windows.iter().find(|w| w.hwnd == hwnd) else { return false };
    let owned = |mut w: u64| {
        for _ in 0..=MAX_OWNER_DEPTH {
            if w == 0 {
                return false;
            }
            if w == hwnd {
                return true;
            }
            w = windows.iter().find(|r| r.hwnd == w).map_or(0, |r| r.owner);
        }
        false
    };
    for w in windows {
        if w.hwnd == hwnd {
            return true;
        }
        let counts = w.visible() && !w.minimized() && w.cloaked == 0 && !w.has_ex(ex_style::TOPMOST) && !w.rect.is_empty();
        if counts && w.rect.intersects(&target.rect) && !owned(w.owner) {
            return false;
        }
    }
    false
}

/// [`pause`](Desktop::pause)s waited for an activated window to be active
/// on its own thread and on top of the z-order (5 ms each), and the one
/// after which it is raised.
const ON_TOP_POLLS: usize = 30;
const RAISE_AFTER: usize = 4;

/// Makes `hwnd` the foreground window, trying each of [`ACTIVATION_STEPS`]
/// until Windows agrees, then waits until its own thread has processed the
/// activation and it is on top of the z-order.
/// `Ok(None)`: it already was in front; `Ok(Some(step))`: the step that
/// worked; `Err`: why not.
///
/// The wait matters (wp42, 2026-12-13): Windows switches the foreground at
/// once, but the window's own thread activates and raises it later, and the
/// pointer is hit-tested against the last frame DWM composed. A click sent
/// in between hit the window that was on top (Explorer), which took the
/// foreground back: about half of activate-then-click pairs without the
/// final [`Desktop::composed`], none with a 20 ms wait.
pub fn activate(desk: &mut dyn Desktop, hwnd: u64) -> Result<Option<Activation>, String> {
    let how = take_foreground(desk, hwnd)?;
    for i in 0..ON_TOP_POLLS {
        if fronts(desk, hwnd, desk.thread_active(hwnd)) && on_top(&desk.windows(), hwnd) {
            if how.is_some() || i > 0 {
                desk.composed();
            }
            return Ok(how);
        }
        if i == RAISE_AFTER {
            let _ = desk.raise(hwnd);
        }
        desk.pause();
    }
    Err("the window is in the foreground but not yet active on its thread, or another window stays above it".into())
}

/// Sends `CursorShape` when the guest pointer's kind changes, and once to
/// every newly connected host.
#[derive(Default)]
pub struct CursorReporter {
    last: Option<CursorKind>,
}

impl CursorReporter {
    /// A host connected: the next [`Self::update`] reports whatever it sees.
    pub fn reset(&mut self) {
        self.last = None;
    }

    pub fn update(&mut self, kind: CursorKind) -> Option<Body> {
        if self.last == Some(kind) {
            return None;
        }
        self.last = Some(kind);
        Some(Body::CursorShape(CursorShape { kind: kind as i32 }))
    }
}

/// Standard cursor resource ids (`IDC_*`, winuser.h) and their kinds. The
/// Win32 side loads each shared handle once and compares `GetCursorInfo`'s
/// handle against them; anything else (an app's own cursor) is an arrow.
pub const STANDARD_CURSORS: [(u16, CursorKind); 14] = [
    (32512, CursorKind::Arrow),
    (32513, CursorKind::Ibeam),
    (32514, CursorKind::Wait),
    (32515, CursorKind::Cross),
    (32516, CursorKind::UpArrow),
    (32642, CursorKind::SizeNwse),
    (32643, CursorKind::SizeNesw),
    (32644, CursorKind::SizeWe),
    (32645, CursorKind::SizeNs),
    (32646, CursorKind::SizeAll),
    (32648, CursorKind::No),
    (32649, CursorKind::Hand),
    (32650, CursorKind::AppStarting),
    (32651, CursorKind::Help),
];

/// The system cursors (`OCR_*` = `IDC_*` ids) blanked while Zen holds the
/// `SetPointerHidden` lease (docs/05 "Pointer"): every standard kind, plus
/// pen, pin and person. Apps' own cursors cannot be blanked this way.
pub fn blanked_cursor_ids() -> impl Iterator<Item = u32> {
    STANDARD_CURSORS.iter().map(|&(id, _)| id as u32).chain([32631, 32671, 32672])
}

/// The kind for a cursor handle, given the loaded standard handles
/// (`(handle, kind)`); `showing` false (`CURSOR_SHOWING` clear) is hidden.
pub fn cursor_kind(handle: u64, showing: bool, standard: &[(u64, CursorKind)]) -> CursorKind {
    if !showing || handle == 0 {
        return CursorKind::Hidden;
    }
    standard.iter().find(|(h, _)| *h == handle).map_or(CursorKind::Arrow, |(_, k)| *k)
}

pub struct Windows {
    tracker: Tracker,
    /// Whether a host is connected: events are only sent then.
    active: bool,
    /// The id last sent in `ForegroundChanged` (0: none of ours).
    foreground: Option<u64>,
    /// How the last `Activate` or `Launch` went, for the agent's log.
    pub last_activation: Option<String>,
    /// The `FullscreenState` last sent (id, exclusive, in front); `None`
    /// after a snapshot, so a new host hears about a game already in front.
    fullscreen_sent: Option<(u64, bool, bool)>,
    icons: IconCache,
    programs: Programs,
}

fn err(code: error::Code, message: impl Into<String>) -> Body {
    Body::Error(ProtoError { code: code as i32, message: message.into() })
}

impl Windows {
    pub fn new(rules: Rules) -> Self {
        Self { tracker: Tracker::new(rules), active: false, foreground: None, last_activation: None, fullscreen_sent: None, icons: IconCache::default(), programs: Programs::default() }
    }

    pub fn active(&self) -> bool {
        self.active
    }

    /// The front-most window of a program, by `Window.app_key`.
    pub fn front_window_of(&self, app_key: &str) -> Option<u64> {
        self.tracker.front_window_of(app_key)
    }

    /// Makes a toast sender's icon id resolvable by `GetIcon`; returns it.
    pub fn note_sender_icon(&mut self, aumid: &str) -> u64 {
        self.programs.note_sender(aumid)
    }

    /// A host (re)connected: its full state, the baseline for [`Self::refresh`].
    pub fn host_connected(&mut self, desk: &mut dyn Desktop) -> Body {
        self.active = true;
        let display = desk.display();
        let windows = desk.windows();
        // The snapshot is followed by the current foreground and fullscreen
        // state (next refresh).
        self.foreground = None;
        self.fullscreen_sent = None;
        Body::WindowSnapshot(self.tracker.snapshot(&display, &windows))
    }

    /// The id of the reported window in front: the foreground window, or
    /// the nearest owner of it that the agent reports; 0 for none.
    fn foreground_id(&self, desk: &dyn Desktop) -> u64 {
        let mut cur = desk.foreground();
        for _ in 0..=MAX_OWNER_DEPTH {
            if cur == 0 {
                return 0;
            }
            if let Some(id) = self.tracker.id_for_hwnd(cur) {
                return id;
            }
            cur = desk.owner(cur);
        }
        0
    }

    /// The events since the last snapshot or refresh; nothing without a host.
    pub fn refresh(&mut self, desk: &mut dyn Desktop) -> Vec<Body> {
        if !self.active {
            return Vec::new();
        }
        let display = desk.display();
        let windows = desk.windows();
        let mut out = self.tracker.update(&display, &windows);
        let fg = self.foreground_id(desk);
        if self.foreground != Some(fg) {
            self.foreground = Some(fg);
            out.push(Body::ForegroundChanged(ForegroundChanged { id: fg }));
        }
        // `FullscreenState` carries `in_front` (0.0.32), which also changes
        // with the foreground and the z-order: sent from here, whenever any
        // of its fields changes, instead of the tracker's.
        out.retain(|b| !matches!(b, Body::FullscreenState(_)));
        if let Some(f) = self.fullscreen_update() {
            out.push(Body::FullscreenState(f));
        }
        out
    }

    /// The `FullscreenState` to send, if it changed since the last one.
    fn fullscreen_update(&mut self) -> Option<FullscreenState> {
        let (id, exclusive) = self.tracker.fullscreen_state();
        let now = (id, exclusive, self.game_in_front());
        match self.fullscreen_sent {
            Some(sent) if sent == now => None,
            // After a snapshot the host assumes none: nothing to say.
            None if id == 0 => {
                self.fullscreen_sent = Some(now);
                None
            }
            _ => {
                self.fullscreen_sent = Some(now);
                Some(FullscreenState { id, exclusive, in_front: now.2 })
            }
        }
    }

    /// A full-screen window is the foreground window: game mode in the
    /// guest (WP7.1). The atlas overlay stays down meanwhile, so scanout 0
    /// shows the game itself (tier 3).
    ///
    /// The foreground alone isn't enough: when the Mac switches away from
    /// Zen, `Deactivate` gives the foreground to the agent's own sink window
    /// (no `ForegroundChanged`), and the overlay came back up over the game
    /// (wp42). A full-screen window that is still the front-most reported
    /// window counts as in front.
    pub fn game_in_front(&self) -> bool {
        let (id, _) = self.tracker.fullscreen_state();
        id != 0 && (self.foreground == Some(id) || self.tracker.front_id() == Some(id))
    }

    /// `(id, hwnd)` of the reported windows on screen, back to front (the
    /// atlas's capture targets, WP5.4).
    pub fn on_screen(&self) -> Vec<(u64, u64)> {
        self.tracker.on_screen()
    }

    /// Whether this family answers `body`.
    pub fn handles(body: &Body) -> bool {
        matches!(
            body,
            Body::SetWindowRect(_)
                | Body::WindowCommand(_)
                | Body::HitTest(_)
                | Body::PointerFocus(_)
                | Body::Activate(_)
                | Body::Deactivate(_)
                | Body::GetIcon(_)
                | Body::ListApps(_)
                | Body::Launch(_)
        )
    }

    /// The reply to a host request [`Self::handles`]; `None` for other bodies.
    pub fn request(&mut self, body: &Body, desk: &mut dyn Desktop) -> Option<Body> {
        Some(match body {
            Body::SetWindowRect(r) => {
                let Some(hwnd) = self.tracker.hwnd_for_id(r.id) else { return Some(unknown(r.id)) };
                let Some(rect) = r.rect else { return Some(err(error::Code::Invalid, "SetWindowRect without a rect")) };
                let display = desk.display();
                let frame = match checked_frame(rect, &display.rect) {
                    Ok(f) => f,
                    Err(e) => return Some(err(error::Code::Invalid, e)),
                };
                match desk.set_frame(hwnd, frame) {
                    Ok(()) => Body::Ack(Ack {}),
                    Err(e) => err(error::Code::Internal, e),
                }
            }
            Body::WindowCommand(c) => {
                let Some(hwnd) = self.tracker.hwnd_for_id(c.id) else { return Some(unknown(c.id)) };
                let cmd = match window_command::Command::try_from(c.cmd) {
                    Ok(window_command::Command::Close) => Command::Close,
                    Ok(window_command::Command::Minimize) => Command::Minimize,
                    Ok(window_command::Command::Restore) => Command::Restore,
                    Ok(window_command::Command::Maximize) => Command::Maximize,
                    _ => return Some(err(error::Code::Invalid, "unknown window command")),
                };
                match desk.command(hwnd, cmd) {
                    Ok(()) => Body::Ack(Ack {}),
                    Err(e) => err(error::Code::Internal, e),
                }
            }
            Body::HitTest(h) => {
                let Some(hwnd) = self.tracker.hwnd_for_id(h.id) else { return Some(unknown(h.id)) };
                let Some(Point { x, y }) = h.point else { return Some(err(error::Code::Invalid, "HitTest without a point")) };
                let d = desk.display().rect;
                let inside = x >= d.x && y >= d.y && (x as i64) < d.x as i64 + d.w as i64 && (y as i64) < d.y as i64 + d.h as i64;
                if !inside {
                    return Some(err(error::Code::Invalid, "HitTest point is outside the display"));
                }
                match desk.hit_test(hwnd, x, y) {
                    Ok(code) => Body::HitTestResult(HitTestResult { code }),
                    Err(e) => err(error::Code::Internal, e),
                }
            }
            Body::PointerFocus(p) => {
                let Some(hwnd) = self.tracker.hwnd_for_id(p.id) else { return Some(unknown(p.id)) };
                match desk.raise(hwnd) {
                    Ok(()) => Body::Ack(Ack {}),
                    Err(e) => err(error::Code::Internal, e),
                }
            }
            Body::Activate(a) => {
                let Some(hwnd) = self.tracker.hwnd_for_id(a.id) else { return Some(unknown(a.id)) };
                let result = activate(desk, hwnd);
                self.last_activation = Some(match &result {
                    Ok(None) => format!("activate {}: already in front", a.id),
                    Ok(Some(how)) => format!("activate {}: {how:?}", a.id),
                    Err(why) => format!("activate {}: refused: {why}", a.id),
                });
                match result {
                    Ok(_) => {
                        // The host knows: no ForegroundChanged echo for it.
                        self.foreground = Some(self.foreground_id(desk));
                        Body::Activated(Activated { id: a.id })
                    }
                    Err(why) => err(error::Code::Internal, why),
                }
            }
            // Windows apps see WM_ACTIVATE(WA_INACTIVE): carets stop
            // blinking, title bars draw inactive (docs/05 "Input model").
            Body::Deactivate(_) => {
                let Some(sink) = desk.sink() else { return Some(err(error::Code::Internal, "the agent has no window to hold the foreground")) };
                match take_foreground(desk, sink) {
                    Ok(_) => {
                        self.foreground = Some(self.foreground_id(desk));
                        Body::Ack(Ack {})
                    }
                    Err(why) => err(error::Code::Internal, why),
                }
            }
            Body::GetIcon(g) => {
                if !INLINE_SIZES.contains(&g.size) {
                    let code = if g.size == 512 { error::Code::Unsupported } else { error::Code::Invalid };
                    return Some(err(code, format!("icon size {} (inline sizes: 32, 64, 256)", g.size)));
                }
                if let Some(png) = self.icons.get(g.icon_id, g.size) {
                    return Some(Body::IconImage(IconImage { icon_id: g.icon_id, size: g.size, png: png.to_vec() }));
                }
                let key = self.tracker.app_key_for_icon(g.icon_id).or_else(|| self.programs.icon_key(g.icon_id)).map(str::to_owned);
                let Some(key) = key else {
                    return Some(err(error::Code::Invalid, format!("no icon {}", g.icon_id)));
                };
                match desk.icon(&key, g.size) {
                    Ok(png) if png.len() > MAX_ICON_PNG => err(error::Code::Internal, "icon too large"),
                    Ok(png) => {
                        self.icons.put(g.icon_id, g.size, png.clone());
                        Body::IconImage(IconImage { icon_id: g.icon_id, size: g.size, png })
                    }
                    Err(e) => err(error::Code::Internal, e),
                }
            }
            // apps.v1 (docs/06 "Apps and shell"): the Apps folder, then
            // only ids from that list may be started.
            Body::ListApps(_) => match desk.programs() {
                Ok(raw) => Body::AppList(self.programs.list(raw)),
                Err(e) => err(error::Code::Internal, e),
            },
            Body::Launch(l) => {
                let key = match &l.target {
                    Some(launch::Target::AppKey(k)) => k,
                    Some(launch::Target::Path(_)) => return Some(err(error::Code::Invalid, "Launch by path is not allowed: use an app_key from ListApps")),
                    None => return Some(err(error::Code::Invalid, "Launch without a target")),
                };
                if !l.args.is_empty() || !l.files.is_empty() || !l.verb.is_empty() {
                    return Some(err(error::Code::Unsupported, "Launch with args, files or a verb"));
                }
                let Some(id) = self.programs.listed(key).map(str::to_owned) else {
                    return Some(err(error::Code::Invalid, "not a program from the last ListApps"));
                };
                match desk.launch(&id) {
                    Ok(how) => {
                        self.last_activation = Some(format!("launch {id}: {how}"));
                        Body::Ack(Ack {})
                    }
                    Err(e) => {
                        self.last_activation = Some(format!("launch {id}: failed: {e}"));
                        err(error::Code::Internal, e)
                    }
                }
            }
            _ => return None,
        })
    }

    pub fn host_gone(&mut self) {
        self.active = false;
    }

    /// The id as listed in the last `AppList` for an `app_key` the host
    /// sent back (process.v1 starts only listed programs by key).
    pub fn listed_program(&self, app_key: &str) -> Option<String> {
        self.programs.listed(app_key).map(str::to_owned)
    }
}

/// `WM_NCHITTEST`'s "ask the window behind me" answer.
pub const HT_TRANSPARENT: i32 = -1;

/// How Windows itself resolves a hit test: start at the deepest child window
/// under the point (`chain`, deepest first, the top-level window last) and
/// walk up past windows that answer `HTTRANSPARENT` or not at all (hung).
/// Modern title bars need this: Explorer's and WinUI apps' draggable caption
/// is a child window answering `HTCAPTION`, while the top-level window says
/// `HTCLIENT` for the same point.
pub fn resolve_hit_test(chain: &[u64], mut ask: impl FnMut(u64) -> Option<i32>) -> Option<i32> {
    chain.iter().find_map(|&h| ask(h).filter(|&code| code != HT_TRANSPARENT))
}

fn unknown(id: u64) -> Body {
    err(error::Code::Invalid, format!("no window {id}"))
}

/// A host rectangle as a frame to apply: a sane size, and at least partly on
/// the display, so a window can't be sent where nobody can reach it.
fn checked_frame(r: proto::v1::Rect, display: &Rect) -> Result<Rect, String> {
    if r.width == 0 || r.height == 0 || r.width > MAX_RECT_SIDE || r.height > MAX_RECT_SIDE {
        return Err(format!("rect size {}x{} is out of range", r.width, r.height));
    }
    let frame = Rect::new(r.x, r.y, r.width as i32, r.height as i32);
    if !frame.intersects(display) {
        return Err("rect is entirely off the display".into());
    }
    Ok(frame)
}

#[cfg(test)]
pub mod fake {
    //! A [`Desktop`] over a recorded dump that records what it was asked.
    use super::*;
    use windows_model::{Display, Dump, RawWindow};

    pub struct FakeDesktop {
        pub display: Display,
        pub windows: Vec<RawWindow>,
        pub calls: Vec<String>,
        pub hit: i32,
        pub fg: u64,
        /// The activation steps Windows lets through (others leave `fg`).
        pub grants: Vec<Activation>,
        /// The agent's hidden window, for `deactivate`.
        pub sink: u64,
        /// Activation does not change the z-order (only `raise` does), as when
        /// the window's thread has not processed it yet.
        pub lazy_raise: bool,
        /// Nothing changes the z-order.
        pub stuck: bool,
        pub pauses: usize,
        /// Pauses until the window's thread processes its activation (0: at once).
        pub thread_late: usize,
        pub thread_fg: u64,
        pub composed: usize,
        /// `icon` answers: (app key, size) asked; the PNG it returns.
        pub icon_png: Result<Vec<u8>, String>,
        /// The Apps folder `programs` returns.
        pub programs: Vec<crate::programs::RawProgram>,
        /// `program_for_aumid` answers: (AUMID, program key).
        pub aumid_programs: Vec<(String, String)>,
        /// The process starter (`process.v1`).
        pub spawner: crate::process::fake::FakeSpawner,
    }

    impl FakeDesktop {
        /// Moves a window to the top of the list, which is the z-order, top first.
        pub fn bring_to_front(&mut self, hwnd: u64) {
            if let Some(i) = self.windows.iter().position(|w| w.hwnd == hwnd) {
                let w = self.windows.remove(i);
                self.windows.insert(0, w);
            }
        }

        pub fn from_dump(json: &str) -> Self {
            let d = Dump::from_json(json).expect("dump");
            Self { display: d.display, windows: d.raw_windows(), calls: Vec::new(), hit: 1, fg: 0, grants: ACTIVATION_STEPS.to_vec(), sink: 0x5151, lazy_raise: false, stuck: false, pauses: 0, thread_late: 0, thread_fg: 0, composed: 0, icon_png: Err("no icon".into()), programs: Vec::new(), aumid_programs: Vec::new(), spawner: Default::default() }
        }
    }

    impl WindowSource for FakeDesktop {
        fn display(&self) -> Display {
            self.display
        }
        fn windows(&mut self) -> Vec<RawWindow> {
            self.windows.clone()
        }
    }

    impl Desktop for FakeDesktop {
        fn set_frame(&mut self, hwnd: u64, f: Rect) -> Result<(), String> {
            self.calls.push(format!("set_frame {hwnd:#x} {} {} {} {}", f.x, f.y, f.w, f.h));
            Ok(())
        }
        fn command(&mut self, hwnd: u64, cmd: Command) -> Result<(), String> {
            self.calls.push(format!("command {hwnd:#x} {cmd:?}"));
            Ok(())
        }
        fn hit_test(&mut self, hwnd: u64, x: i32, y: i32) -> Result<i32, String> {
            self.calls.push(format!("hit_test {hwnd:#x} {x} {y}"));
            Ok(self.hit)
        }
        fn raise(&mut self, hwnd: u64) -> Result<(), String> {
            self.calls.push(format!("raise {hwnd:#x}"));
            if !self.stuck {
                self.bring_to_front(hwnd);
            }
            Ok(())
        }
        fn foreground(&self) -> u64 {
            self.fg
        }
        fn owner(&self, hwnd: u64) -> u64 {
            self.windows.iter().find(|w| w.hwnd == hwnd).map_or(0, |w| w.owner)
        }
        fn try_activate(&mut self, hwnd: u64, how: Activation) {
            self.calls.push(format!("try_activate {hwnd:#x} {how:?}"));
            if self.grants.contains(&how) {
                self.fg = hwnd;
                if !self.lazy_raise {
                    self.bring_to_front(hwnd);
                }
            }
        }
        fn pause(&mut self) {
            self.pauses += 1;
            if self.pauses >= self.thread_late {
                self.thread_fg = self.fg;
            }
        }
        fn thread_active(&self, _hwnd: u64) -> u64 {
            if self.thread_late == 0 { self.fg } else { self.thread_fg }
        }
        fn composed(&mut self) {
            self.composed += 1;
        }
        fn sink(&self) -> Option<u64> {
            Some(self.sink)
        }
        fn icon(&mut self, app_key: &str, size: u32) -> Result<Vec<u8>, String> {
            self.calls.push(format!("icon {app_key} {size}"));
            self.icon_png.clone()
        }
        fn programs(&mut self) -> Result<Vec<crate::programs::RawProgram>, String> {
            Ok(self.programs.clone())
        }
        fn launch(&mut self, id: &str) -> Result<String, String> {
            self.calls.push(format!("launch {id}"));
            Ok("fake".into())
        }
        fn program_for_aumid(&mut self, aumid: &str) -> Option<String> {
            self.aumid_programs.iter().find(|(a, _)| a.eq_ignore_ascii_case(aumid)).map(|(_, k)| k.clone())
        }
        fn spawner(&mut self) -> Option<&mut dyn crate::process::Spawner> {
            Some(&mut self.spawner)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::FakeDesktop;
    use super::*;
    use proto::v1::{Activate, Deactivate, HitTest, PointerFocus, SetWindowRect, WindowCommand};

    const NOTEPAD: &str = include_str!("../../windows-model/tests/data/notepad.json");

    fn setup() -> (Windows, FakeDesktop, u64, u64) {
        let mut desk = FakeDesktop::from_dump(NOTEPAD);
        let mut w = Windows::new(Rules::defaults());
        let Body::WindowSnapshot(s) = w.host_connected(&mut desk) else { panic!() };
        assert!(!s.windows.is_empty());
        let id = s.windows.last().unwrap().id;
        let hwnd = w.tracker.hwnd_for_id(id).unwrap();
        (w, desk, id, hwnd)
    }

    fn code(b: &Body) -> Option<i32> {
        if let Body::Error(e) = b { Some(e.code) } else { None }
    }

    #[test]
    fn no_events_before_a_host() {
        let mut desk = FakeDesktop::from_dump(NOTEPAD);
        let mut w = Windows::new(Rules::defaults());
        assert!(w.refresh(&mut desk).is_empty());
        assert!(!w.active());
    }

    #[test]
    fn refresh_sends_changes_only() {
        let (mut w, mut desk, id, hwnd) = setup();
        let first = w.refresh(&mut desk);
        assert!(matches!(&first[..], [Body::ForegroundChanged(_)]), "only the foreground after a snapshot: {first:?}");
        assert!(w.refresh(&mut desk).is_empty(), "no change, no events");
        let win = desk.windows.iter_mut().find(|r| r.hwnd == hwnd).unwrap();
        win.rect.x += 10;
        win.title = "changed".into();
        let out = w.refresh(&mut desk);
        assert_eq!(out.len(), 1);
        let Body::WindowUpdated(u) = &out[0] else { panic!("{out:?}") };
        assert_eq!(u.window.as_ref().unwrap().id, id);
        desk.windows.retain(|r| r.hwnd != hwnd);
        let out = w.refresh(&mut desk);
        assert!(out.iter().any(|b| matches!(b, Body::WindowRemoved(r) if r.id == id)), "{out:?}");
        w.host_gone();
        desk.windows.clear();
        assert!(w.refresh(&mut desk).is_empty());
    }

    #[test]
    fn set_window_rect_applies_a_checked_frame() {
        let (mut w, mut desk, id, hwnd) = setup();
        let rect = |x, y, width, height| Some(proto::v1::Rect { x, y, width, height });
        let req = |r| Body::SetWindowRect(SetWindowRect { id, rect: r, flags: 0 });
        assert!(matches!(w.request(&req(rect(100, 120, 640, 480)), &mut desk), Some(Body::Ack(_))));
        assert_eq!(desk.calls, [format!("set_frame {hwnd:#x} 100 120 640 480")]);
        for bad in [rect(0, 0, 0, 10), rect(0, 0, 10, MAX_RECT_SIDE + 1), rect(-5000, -5000, 100, 100), None] {
            assert_eq!(code(&w.request(&req(bad), &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        }
        let other = Body::SetWindowRect(SetWindowRect { id: 999_999, rect: rect(0, 0, 10, 10), flags: 0 });
        assert_eq!(code(&w.request(&other, &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        assert_eq!(desk.calls.len(), 1, "rejected requests touch nothing");
    }

    #[test]
    fn commands_hit_tests_and_raise() {
        let (mut w, mut desk, id, hwnd) = setup();
        for (c, want) in [
            (window_command::Command::Close, Command::Close),
            (window_command::Command::Minimize, Command::Minimize),
            (window_command::Command::Restore, Command::Restore),
            (window_command::Command::Maximize, Command::Maximize),
        ] {
            let r = w.request(&Body::WindowCommand(WindowCommand { id, cmd: c as i32 }), &mut desk);
            assert!(matches!(r, Some(Body::Ack(_))));
            assert_eq!(desk.calls.last().unwrap(), &format!("command {hwnd:#x} {want:?}"));
        }
        let bad = Body::WindowCommand(WindowCommand { id, cmd: 77 });
        assert_eq!(code(&w.request(&bad, &mut desk).unwrap()), Some(error::Code::Invalid as i32));

        desk.hit = 2;
        let hit = |x, y| Body::HitTest(HitTest { id, point: Some(Point { x, y }) });
        assert!(matches!(w.request(&hit(50, 40), &mut desk), Some(Body::HitTestResult(HitTestResult { code: 2 }))));
        assert_eq!(desk.calls.last().unwrap(), &format!("hit_test {hwnd:#x} 50 40"));
        assert_eq!(code(&w.request(&hit(-1, 40), &mut desk).unwrap()), Some(error::Code::Invalid as i32));

        assert!(matches!(w.request(&Body::PointerFocus(PointerFocus { id }), &mut desk), Some(Body::Ack(_))));
        assert_eq!(desk.calls.last().unwrap(), &format!("raise {hwnd:#x}"));
        assert_eq!(w.request(&Body::Ack(Ack {}), &mut desk), None);
    }

    #[test]
    fn hit_tests_walk_up_from_the_deepest_child() {
        let answers = |table: &'static [(u64, Option<i32>)]| {
            move |h: u64| table.iter().find(|(w, _)| *w == h).and_then(|(_, a)| *a)
        };
        // Explorer: the caption child says HTCAPTION, the top level HTCLIENT.
        assert_eq!(resolve_hit_test(&[3, 1], answers(&[(3, Some(2)), (1, Some(1))])), Some(2));
        // A transparent or hung child defers to its parent.
        assert_eq!(resolve_hit_test(&[3, 2, 1], answers(&[(3, Some(HT_TRANSPARENT)), (2, None), (1, Some(2))])), Some(2));
        // A classic frame: no child under the caption, so only the top level.
        assert_eq!(resolve_hit_test(&[1], answers(&[(1, Some(2))])), Some(2));
        // Nobody answers.
        assert_eq!(resolve_hit_test(&[2, 1], answers(&[(2, Some(HT_TRANSPARENT)), (1, None)])), None);
    }

    #[test]
    fn activate_tries_each_step_until_windows_agrees() {
        let (mut w, mut desk, id, hwnd) = setup();
        let act = |w: &mut Windows, desk: &mut FakeDesktop| w.request(&Body::Activate(Activate { id }), desk).unwrap();
        // The foreground lock refuses the plain call; the input grant works.
        desk.fg = 0x9999;
        desk.grants = vec![Activation::InputGrant];
        assert_eq!(act(&mut w, &mut desk), Body::Activated(Activated { id }));
        assert_eq!(desk.calls, [format!("try_activate {hwnd:#x} Direct"), format!("try_activate {hwnd:#x} InputGrant")]);
        assert_eq!(w.last_activation.as_deref(), Some(format!("activate {id}: InputGrant").as_str()));
        assert_eq!(desk.composed, 1, "answered once DWM has shown it");
        // Already in front: nothing to do, no wait.
        desk.calls.clear();
        assert_eq!(act(&mut w, &mut desk), Body::Activated(Activated { id }));
        assert!(desk.calls.is_empty());
        assert_eq!(desk.composed, 1);
        // Windows refuses every step: an error naming who stayed in front.
        desk.fg = 0x9999;
        desk.grants.clear();
        let r = act(&mut w, &mut desk);
        assert_eq!(code(&r), Some(error::Code::Internal as i32));
        assert_eq!(desk.calls.len(), 3);
        // Unknown ids touch nothing.
        desk.calls.clear();
        let r = w.request(&Body::Activate(Activate { id: 424_242 }), &mut desk).unwrap();
        assert_eq!(code(&r), Some(error::Code::Invalid as i32));
        assert!(desk.calls.is_empty());
    }

    #[test]
    fn an_owned_dialog_in_front_counts_as_its_owner() {
        let (mut w, mut desk, id, hwnd) = setup();
        let dialog = 0xd1a1;
        let mut d = desk.windows.iter().find(|r| r.hwnd == hwnd).unwrap().clone();
        d.hwnd = dialog;
        d.owner = hwnd;
        desk.windows.push(d);
        desk.fg = dialog;
        assert!(fronts(&desk, hwnd, dialog));
        assert!(!fronts(&desk, dialog, hwnd));
        assert_eq!(w.request(&Body::Activate(Activate { id }), &mut desk), Some(Body::Activated(Activated { id })));
        assert!(desk.calls.is_empty(), "the dialog keeps the foreground");
    }

    #[test]
    fn foreground_changes_are_reported_once() {
        let (mut w, mut desk, id, hwnd) = setup();
        let fg = |out: &[Body]| out.iter().filter_map(|b| if let Body::ForegroundChanged(f) = b { Some(f.id) } else { None }).collect::<Vec<_>>();
        desk.fg = hwnd;
        assert_eq!(fg(&w.refresh(&mut desk)), [id]);
        assert_eq!(fg(&w.refresh(&mut desk)), Vec::<u64>::new());
        desk.fg = 0x7777; // not a window the agent reports (taskbar, desktop)
        assert_eq!(fg(&w.refresh(&mut desk)), [0]);
        // Deactivate parks it on the agent's window; the host is told by the
        // reply, not by an event.
        assert_eq!(w.request(&Body::Deactivate(Deactivate {}), &mut desk), Some(Body::Ack(Ack {})));
        assert_eq!(desk.fg, desk.sink);
        assert_eq!(fg(&w.refresh(&mut desk)), Vec::<u64>::new());
        // Activate answers for itself too.
        w.request(&Body::Activate(Activate { id }), &mut desk);
        assert_eq!(fg(&w.refresh(&mut desk)), Vec::<u64>::new());
        // A new host gets the foreground after its snapshot.
        w.host_connected(&mut desk);
        assert_eq!(fg(&w.refresh(&mut desk)), [id]);
    }

    #[test]
    fn a_game_front_most_but_not_foreground_is_in_front() {
        // A launcher (Notepad here) keeps the foreground while the game it
        // started covers the display on top (Windows' foreground lock):
        // Rainbow Six Extraction through FineWine's Play, 2026-12-20.
        let (mut w, mut desk, _id, hwnd) = setup();
        desk.fg = hwnd;
        w.refresh(&mut desk);
        let fs = |out: &[Body]| out.iter().filter_map(|b| if let Body::FullscreenState(f) = b { Some((f.id, f.in_front)) } else { None }).collect::<Vec<_>>();
        let game = RawWindow {
            hwnd: 0x9000,
            class: "R6Extraction".into(),
            style: windows_model::raw::style::VISIBLE | windows_model::raw::style::POPUP,
            pid: 4242,
            process: r"C:\Games\Game.exe".into(),
            rect: desk.display.rect,
            ..Default::default()
        };
        desk.windows.insert(0, game);
        let out = w.refresh(&mut desk);
        let sent = fs(&out);
        assert_eq!(sent.len(), 1, "{out:?}");
        assert!(sent[0].0 != 0 && sent[0].1, "in front without the foreground: {out:?}");
        let game_id = sent[0].0;
        assert!(fs(&w.refresh(&mut desk)).is_empty(), "sent once");
        // Deactivate (the Mac switched away): still front-most, no change.
        w.request(&Body::Deactivate(Deactivate {}), &mut desk);
        assert!(fs(&w.refresh(&mut desk)).is_empty());
        // Another window comes on top of it: not in front any more.
        let mut other = desk.windows.iter().find(|r| r.hwnd == hwnd).unwrap().clone();
        other.hwnd = 0xc0c0;
        other.owner = 0;
        desk.windows.insert(0, other);
        assert_eq!(fs(&w.refresh(&mut desk)), [(game_id, false)]);
        // A new host hears the state after its snapshot.
        desk.windows.retain(|r| r.hwnd != 0xc0c0);
        w.host_connected(&mut desk);
        assert_eq!(fs(&w.refresh(&mut desk)), [(game_id, true)]);
        // The game closes.
        desk.windows.retain(|r| r.hwnd != 0x9000);
        assert_eq!(fs(&w.refresh(&mut desk)), [(0, false)]);
    }

    #[test]
    fn cursor_kinds_and_reports() {
        let standard: Vec<(u64, CursorKind)> = STANDARD_CURSORS.iter().map(|&(idc, k)| (0x10000 + idc as u64, k)).collect();
        assert_eq!(cursor_kind(0x10000 + 32513, true, &standard), CursorKind::Ibeam);
        assert_eq!(cursor_kind(0x10000 + 32644, true, &standard), CursorKind::SizeWe);
        assert_eq!(cursor_kind(0xabcdef, true, &standard), CursorKind::Arrow, "an app's own cursor");
        assert_eq!(cursor_kind(0x10000 + 32513, false, &standard), CursorKind::Hidden);
        assert_eq!(cursor_kind(0, true, &standard), CursorKind::Hidden);

        let mut r = CursorReporter::default();
        assert!(matches!(r.update(CursorKind::Arrow), Some(Body::CursorShape(CursorShape { kind: 1 }))));
        assert_eq!(r.update(CursorKind::Arrow), None);
        assert!(r.update(CursorKind::Ibeam).is_some());
        r.reset();
        assert!(r.update(CursorKind::Ibeam).is_some(), "a new host hears the current shape");
    }

    #[test]
    fn activated_only_once_on_top_of_the_z_order() {
        let (mut w, mut desk, id, hwnd) = setup();
        // Another window covers ours, above it in the z-order.
        let mut cover = desk.windows.iter().find(|r| r.hwnd == hwnd).unwrap().clone();
        cover.hwnd = 0xc0c0;
        cover.owner = 0;
        cover.style = (cover.style | windows_model::raw::style::VISIBLE) & !windows_model::raw::style::MINIMIZE;
        cover.ex_style &= !ex_style::TOPMOST;
        cover.cloaked = 0;
        assert!(!cover.rect.is_empty(), "the test needs a window with a size");
        desk.windows.insert(0, cover.clone());
        desk.fg = 0xc0c0;
        assert!(!on_top(&desk.windows, hwnd));
        // Windows grants the foreground, but its thread raises it late: the
        // agent raises it itself after a few polls, then answers.
        desk.lazy_raise = true;
        assert_eq!(w.request(&Body::Activate(Activate { id }), &mut desk), Some(Body::Activated(Activated { id })));
        assert_eq!(desk.calls.last().unwrap(), &format!("raise {hwnd:#x}"));
        assert_eq!(desk.pauses, RAISE_AFTER + 1);
        assert!(on_top(&desk.windows, hwnd));
        // Nothing ever raises it: refused, so the host drops the click.
        desk.bring_to_front(0xc0c0);
        desk.stuck = true;
        let r = w.request(&Body::Activate(Activate { id }), &mut desk).unwrap();
        assert_eq!(code(&r), Some(error::Code::Internal as i32));
        // Its own dialog above it, or an invisible window, does not count.
        let mut dialog = cover.clone();
        dialog.owner = hwnd;
        desk.windows[0] = dialog;
        assert!(on_top(&desk.windows, hwnd));
        desk.windows[0].owner = 0;
        desk.windows[0].style &= !windows_model::raw::style::VISIBLE;
        assert!(on_top(&desk.windows, hwnd));
    }

    #[test]
    fn activated_only_once_its_thread_has_processed_it() {
        let (mut w, mut desk, id, _) = setup();
        desk.fg = 0x9999;
        desk.thread_late = 7;
        assert_eq!(w.request(&Body::Activate(Activate { id }), &mut desk), Some(Body::Activated(Activated { id })));
        assert_eq!(desk.pauses, 7, "waited for the thread");
        // A thread that never gets there: refused.
        desk.fg = 0x9999;
        desk.thread_fg = 0x9999;
        desk.pauses = 0;
        desk.thread_late = usize::MAX;
        let r = w.request(&Body::Activate(Activate { id }), &mut desk).unwrap();
        assert_eq!(code(&r), Some(error::Code::Internal as i32));
    }

    #[test]
    fn get_icon_answers_only_for_reported_icons() {
        use proto::v1::GetIcon;
        let mut desk = FakeDesktop::from_dump(NOTEPAD);
        let mut w = Windows::new(Rules::defaults());
        let Body::WindowSnapshot(s) = w.host_connected(&mut desk) else { panic!() };
        let win = s.windows.iter().find(|x| x.icon_id != 0).expect("a window with an icon");
        let (icon_id, key) = (win.icon_id, win.app_key.clone());
        let png = crate::icon::png_from_bgra(1, 1, &[0, 0, 255, 255]).unwrap();
        desk.icon_png = Ok(png.clone());
        let get = |size| Body::GetIcon(GetIcon { icon_id, size });
        assert_eq!(w.request(&get(256), &mut desk), Some(Body::IconImage(IconImage { icon_id, size: 256, png: png.clone() })));
        assert_eq!(desk.calls, vec![format!("icon {key} 256")]);
        // Cached: Windows is not asked again.
        assert_eq!(w.request(&get(256), &mut desk), Some(Body::IconImage(IconImage { icon_id, size: 256, png })));
        assert_eq!(desk.calls.len(), 1);
        // Sizes: 512 needs the bulk channel; others are invalid.
        assert_eq!(code(&w.request(&get(512), &mut desk).unwrap()), Some(error::Code::Unsupported as i32));
        assert_eq!(code(&w.request(&get(100), &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        // An id the agent never reported.
        let r = w.request(&Body::GetIcon(GetIcon { icon_id: icon_id ^ 1, size: 32 }), &mut desk).unwrap();
        assert_eq!(code(&r), Some(error::Code::Invalid as i32));
        // Windows failing, or an oversized PNG, is an error, not a reply.
        desk.icon_png = Err("shell said no".into());
        assert_eq!(code(&w.request(&get(64), &mut desk).unwrap()), Some(error::Code::Internal as i32));
        desk.icon_png = Ok(vec![0; MAX_ICON_PNG + 1]);
        assert_eq!(code(&w.request(&get(32), &mut desk).unwrap()), Some(error::Code::Internal as i32));
    }

    #[test]
    fn store_app_frames_take_the_hosted_apps_exe() {
        const UWP: &str = include_str!("../../windows-model/tests/data/settings-uwp.json");
        let mut list = FakeDesktop::from_dump(UWP).windows;
        for w in &mut list {
            w.aumid = None; // the agent does not read AUMIDs
        }
        let settings = r"C:\Windows\ImmersiveControlPanel\SystemSettings.exe".to_string();
        let calc = r"C:\Program Files\WindowsApps\Microsoft.WindowsCalculator_11.2508.4.0_arm64__8wekyb3d8bbwe\CalculatorApp.exe";
        let mut known = std::collections::HashMap::new();
        let s2 = settings.clone();
        attribute_frames(&mut list, &move |h| (h == 0x0014_0210).then(|| s2.clone()), &mut known);
        let by = |l: &[RawWindow], h: u64| l.iter().find(|w| w.hwnd == h).unwrap().process.clone();
        assert_eq!(by(&list, 0x0014_0210), settings, "running app: its child CoreWindow");
        assert_eq!(by(&list, 0x0015_0220), calc, "suspended app: the top-level CoreWindow with its title");
        assert!(by(&list, 0x0016_0230).ends_with("ApplicationFrameHost.exe"), "no app found yet");
        assert_eq!(by(&list, 0x0001_0010), r"C:\Windows\explorer.exe", "other windows untouched");
        // Settings minimised: its CoreWindow left the frame, the frame keeps its app.
        let mut again = FakeDesktop::from_dump(UWP).windows;
        attribute_frames(&mut again, &|_| None, &mut known);
        assert_eq!(by(&again, 0x0014_0210), settings);
        // Frames that are gone are forgotten.
        let mut none: Vec<RawWindow> = Vec::new();
        attribute_frames(&mut none, &|_| None, &mut known);
        assert!(known.is_empty());
        // Different apps, different keys.
        let keys = windows_model::tracker::app_key(&list[0]) != windows_model::tracker::app_key(&list[1]);
        assert!(keys);
    }

    #[test]
    fn programs_list_icon_and_launch() {
        use crate::programs::{icon_id, RawProgram};
        use proto::v1::{launch, GetIcon, Launch, ListApps};
        let (mut w, mut desk, _, _) = setup();
        let np = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App";
        desk.programs = vec![
            RawProgram { id: np.into(), name: "Notepad".into(), exe: String::new() },
            RawProgram { id: "https://example.com".into(), name: "Site".into(), exe: String::new() },
        ];
        let launch_key = |k: &str| Body::Launch(Launch { target: Some(launch::Target::AppKey(k.into())), ..Default::default() });
        // Before any list, nothing may be launched.
        assert_eq!(code(&w.request(&launch_key(np), &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        let Some(Body::AppList(list)) = w.request(&Body::ListApps(ListApps {}), &mut desk) else { panic!() };
        assert_eq!(list.apps.len(), 1);
        assert_eq!(list.apps[0].icon_id, icon_id(np));
        desk.icon_png = Ok(vec![1, 2, 3]);
        let got = w.request(&Body::GetIcon(GetIcon { icon_id: icon_id(np), size: 256 }), &mut desk).unwrap();
        assert!(matches!(got, Body::IconImage(ref i) if i.png == [1, 2, 3]), "{got:?}");
        assert!(desk.calls.contains(&format!("icon shell:AppsFolder\\{np} 256")), "{:?}", desk.calls);
        assert_eq!(w.request(&launch_key(&np.to_lowercase()), &mut desk), Some(Body::Ack(Ack {})));
        assert!(desk.calls.contains(&format!("launch {np}")));
        // Paths, unlisted ids, and extras are refused without touching the desktop.
        let calls = desk.calls.len();
        let path = Body::Launch(Launch { target: Some(launch::Target::Path("C:\\Windows\\System32\\cmd.exe".into())), ..Default::default() });
        assert_eq!(code(&w.request(&path, &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        assert_eq!(code(&w.request(&launch_key("https://example.com"), &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        let with_args = Body::Launch(Launch { target: Some(launch::Target::AppKey(np.into())), args: vec!["/c".into()], ..Default::default() });
        assert_eq!(code(&w.request(&with_args, &mut desk).unwrap()), Some(error::Code::Unsupported as i32));
        assert_eq!(code(&w.request(&Body::Launch(Launch::default()), &mut desk).unwrap()), Some(error::Code::Invalid as i32));
        assert_eq!(desk.calls.len(), calls);
    }
}
