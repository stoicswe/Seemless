//! The per-user session agent (docs/06 "Agent processes").
//!
//! It connects to the service's pipe, does the Hello exchange (the service
//! plays the host role on the pipe), applies `SetHostInfo`'s appearance
//! (WP4.4) and runs the `windows.v1` family ([`windows`], WP5.2; focus and
//! cursor shapes, WP5.3) and `atlas.v1` (WP5.4: the lease and capture
//! targets here, the pixels in the `capture` crate's thread) and the
//! installed-programs part of `apps.v1` ([`programs`]: `ListApps`,
//! `Launch`) and `notifications.v1` ([`notifications`]: Windows toasts).
//! Other
//! forwarded requests get `Error UNSUPPORTED`; clipboard (WP4.5) and the
//! rest plug in here as they are built.
//!
//! [`Core`] is sans-IO and tested on the Mac: the desktop is reached through
//! [`windows::Desktop`].

pub mod icon;
pub mod input_guard;
pub mod notifications;
pub mod process;
pub mod programs;
pub mod windows;
#[cfg(windows)]
pub mod win;
#[cfg(windows)]
pub mod win_clipboard;
#[cfg(windows)]
pub mod win_icon;
#[cfg(windows)]
pub mod win_input_guard;
#[cfg(windows)]
pub mod win_notify;
#[cfg(windows)]
pub mod win_process;
#[cfg(windows)]
pub mod win_programs;

use proto::handshake::{self, capability, Negotiated};
use proto::v1::envelope::Body;
use std::time::Instant;

use capture::model::Lease;
use capture::Target;
use proto::v1::{error, set_host_info, Ack, Appearance, AtlasFrame, Envelope, Error as ProtoError, Hello, Role};
use notifications::{Notifications, Poll, ToastCommand};
use windows::{CursorKind, CursorReporter, Desktop, Windows};
use windows_model::Rules;

/// Capabilities this build of the session agent implements.
pub const CAPABILITIES: &[&str] = &[capability::WINDOWS, capability::APPS, capability::ATLAS, capability::NOTIFICATIONS, capability::PROCESS, capability::CLIPBOARD, capability::SHELL];

#[derive(Debug, PartialEq)]
pub enum Action {
    Send(Envelope),
    /// The service rejected us or broke protocol: reconnect later.
    Disconnect(String),
    Log(String),
    /// Switch Windows' light/dark theme for this user (SetHostInfo, WP4.4).
    SetAppearance(Appearance),
    /// Windows' beep switch for this session (`SPI_SETBEEP`): error dialogs
    /// and `MessageBeep` read a copy Windows takes at sign-in, so the
    /// service's registry write alone does not reach them (system sounds).
    SetBeep(bool),
    /// For the atlas thread (WP5.4).
    Atlas(capture::Command),
    /// For the toast thread (notifications.v1).
    Toasts(ToastCommand),
    /// Blank (true) or restore (false) Windows' system cursors
    /// (`SetPointerHidden`, docs/05 "Pointer"): Zen shows only the Mac pointer.
    HidePointer(bool),
    /// Put this on the Windows clipboard (clipboard.v1, WP4.5a), then
    /// report with [`Core::clipboard_done`] so the host gets its reply.
    Clipboard { reply_to: u64, content: clip::Content },
}

/// The host's atlas lease and what the atlas captures.
#[derive(Debug, Default)]
struct AtlasState {
    lease: Lease,
    /// The host holds the lease.
    on: bool,
    /// A full-screen window is in front (WP7.1): the overlay stays down
    /// although the lease is held.
    game: bool,
    /// The overlay is up (`Show` sent, no `Hide` since): `on && !game`.
    up: bool,
    targets: Vec<Target>,
}

pub struct Core {
    build: String,
    seq: u64,
    service: Option<Negotiated>,
    /// The host's Hello as forwarded by the service, if a host is connected.
    pub host: Option<Hello>,
    /// The appearance last applied, so repeats do not rebroadcast.
    appearance: Option<Appearance>,
    /// The beep switch last applied (system sounds).
    beep: Option<bool>,
    windows: Windows,
    cursor: CursorReporter,
    /// The pointer's shape as last read, for hosts that connect later.
    cursor_now: Option<CursorKind>,
    atlas: AtlasState,
    notifications: Notifications,
    /// The connected host's launches (process.v1).
    processes: process::Processes,
    /// The host's `SetPointerHidden` lease (same timing as the atlas's).
    pointer_lease: Lease,
    /// Windows' cursors are blanked now (`HidePointer(true)` sent last).
    pointer_hidden: bool,
}

impl Core {
    pub fn new(build: impl Into<String>, rules: Rules) -> Self {
        Self { build: build.into(), seq: 0, service: None, host: None, appearance: None, beep: None, windows: Windows::new(rules), cursor: CursorReporter::default(), cursor_now: None, atlas: AtlasState::default(), notifications: Notifications::default(), processes: process::Processes::default(), pointer_lease: Lease::default(), pointer_hidden: false }
    }

    fn hello(&self) -> Hello {
        handshake::hello(Role::GuestService, &self.build, CAPABILITIES)
    }

    fn envelope(&mut self, reply_to: u64, body: Body) -> Envelope {
        self.seq += 1;
        Envelope { seq: self.seq, reply_to, body: Some(body) }
    }

    pub fn ready(&self) -> bool {
        self.service.is_some()
    }

    /// The first message on a new pipe connection.
    pub fn connected(&mut self) -> Vec<Action> {
        self.seq = 0;
        self.service = None;
        self.host = None;
        self.windows.host_gone();
        self.atlas.lease.end();
        self.atlas.on = false;
        let mut out = self.sync_atlas();
        out.extend(self.set_pointer_hidden(false));
        out.extend(self.notifications.reset().map(Action::Toasts));
        let hello = self.hello();
        out.insert(0, Action::Send(self.envelope(0, Body::Hello(hello))));
        out
    }

    /// The window list may have changed (WinEvents, or the slow timer):
    /// the events that bring the host up to date, if one is connected.
    pub fn windows_changed(&mut self, desk: &mut dyn Desktop) -> Vec<Action> {
        if self.service.is_none() {
            return Vec::new();
        }
        let bodies = self.windows.refresh(desk);
        let mut out: Vec<Action> = bodies.into_iter().map(|b| Action::Send(self.envelope(0, b))).collect();
        self.atlas.game = self.windows.game_in_front();
        out.extend(self.sync_atlas());
        if self.atlas.up {
            let targets = self.targets();
            if targets != self.atlas.targets {
                self.atlas.targets = targets.clone();
                out.push(Action::Atlas(capture::Command::Targets(targets)));
            }
        }
        out
    }

    /// Puts the overlay up or down to match the lease and game mode.
    fn sync_atlas(&mut self) -> Vec<Action> {
        let want = self.atlas.on && !self.atlas.game;
        if want == self.atlas.up {
            return Vec::new();
        }
        self.atlas.up = want;
        if want {
            self.atlas.targets = self.targets();
            vec![Action::Atlas(capture::Command::Show(self.atlas.targets.clone()))]
        } else {
            let why = if self.atlas.on { "game in front: overlay down" } else { "overlay down" };
            vec![Action::Atlas(capture::Command::Hide), Action::Log(why.into())]
        }
    }

    fn targets(&self) -> Vec<Target> {
        self.windows.on_screen().into_iter().map(|(id, hwnd)| Target { id, hwnd }).collect()
    }

    /// Time passed: takes the atlas down and gives Windows its pointer back
    /// when the host stopped renewing their leases.
    pub fn tick(&mut self, now: Instant) -> Vec<Action> {
        let mut out = Vec::new();
        if self.atlas.lease.expired(now) && std::mem::take(&mut self.atlas.on) {
            out.push(Action::Log("atlas lease expired".into()));
            out.extend(self.sync_atlas());
        }
        if self.pointer_lease.expired(now) && self.pointer_hidden {
            out.push(Action::Log("pointer lease expired".into()));
            out.extend(self.set_pointer_hidden(false));
        }
        out
    }

    /// Held launches nobody adopted in time are ended (process.v1, agent
    /// 0.0.31).
    pub fn tick_processes(&mut self, now: Instant, desk: &mut dyn Desktop) -> Vec<Action> {
        if !self.processes.holding() {
            return Vec::new();
        }
        let Some(sp) = desk.spawner() else { return Vec::new() };
        self.processes.tick(now, sp).into_iter().map(Action::Log).collect()
    }

    /// Launches are held for another connection (the loop must keep
    /// ticking so they are ended in time).
    pub fn holding_launches(&self) -> bool {
        self.processes.holding()
    }

    /// Whether Windows' cursors are blanked now (the loop must keep ticking
    /// so an expired lease restores them).
    pub fn pointer_hidden(&self) -> bool {
        self.pointer_hidden
    }

    fn set_pointer_hidden(&mut self, hidden: bool) -> Vec<Action> {
        if !hidden {
            self.pointer_lease.end();
        }
        if hidden == self.pointer_hidden {
            return Vec::new();
        }
        self.pointer_hidden = hidden;
        vec![Action::HidePointer(hidden)]
    }

    /// Whether the atlas is on (the host holds the lease).
    pub fn atlas_on(&self) -> bool {
        self.atlas.on
    }

    /// The clipboard thread finished an [`Action::Clipboard`]: `Ok` with a
    /// line for the log, or the error code and why.
    pub fn clipboard_done(&mut self, reply_to: u64, result: Result<String, (error::Code, String)>) -> Vec<Action> {
        match result {
            Ok(line) => vec![Action::Log(line), Action::Send(self.envelope(reply_to, Body::Ack(Ack {})))],
            Err((code, message)) => {
                let line = format!("clipboard not set: {message}");
                let e = ProtoError { code: code as i32, message };
                vec![Action::Log(line), Action::Send(self.envelope(reply_to, Body::Error(e)))]
            }
        }
    }

    /// From the atlas thread: a layout report for the host.
    pub fn atlas_event(&mut self, event: capture::Event) -> Vec<Action> {
        match event {
            capture::Event::Log(line) => vec![Action::Log(line)],
            capture::Event::Frame(f) => self.atlas_frame(f),
        }
    }

    fn atlas_frame(&mut self, f: AtlasFrame) -> Vec<Action> {
        if !self.tracking_windows() || (!self.atlas.up && f.shown) {
            return Vec::new();
        }
        vec![Action::Send(self.envelope(0, Body::AtlasFrame(f)))]
    }

    /// The guest pointer's shape now (polled by the Win32 side): a
    /// `CursorShape` for the host when it changed.
    pub fn cursor_changed(&mut self, kind: CursorKind) -> Vec<Action> {
        self.cursor_now = Some(kind);
        if !self.tracking_windows() {
            return Vec::new();
        }
        match self.cursor.update(kind) {
            Some(b) => vec![Action::Send(self.envelope(0, b))],
            None => Vec::new(),
        }
    }

    /// Whether window events are being sent (a host is connected).
    pub fn tracking_windows(&self) -> bool {
        self.service.is_some() && self.windows.active()
    }

    /// Whether the host watches notifications (the toast thread polls then).
    pub fn watching_notifications(&self) -> bool {
        self.notifications.watching()
    }

    /// From the toast thread: the notification centre as read now.
    pub fn toasts_polled(&mut self, poll: Poll, desk: &mut dyn Desktop) -> Vec<Action> {
        if self.service.is_none() {
            return Vec::new();
        }
        let windows = &mut self.windows;
        let sends = self.notifications.polled(poll, |n| {
            if !n.app_key.is_empty() {
                n.icon_id = windows.note_sender_icon(&n.app_key);
                n.program_key = desk.program_for_aumid(&n.app_key).map(|k| notifications::key(&k)).unwrap_or_default();
            }
        });
        sends.into_iter().map(|(r, b)| Action::Send(self.envelope(r, b))).collect()
    }

    /// `ActivateNotification` (`open`) or `DismissNotification`: only for a
    /// toast this agent listed. Opening brings the sender's front window
    /// forward (as `Activate` does) or starts the sender through the shell
    /// by its AUMID, as a click on the toast in Windows opens its app;
    /// either way Windows then drops the toast.
    fn act_on_toast(&mut self, seq: u64, id: u64, open: bool, desk: &mut dyn Desktop) -> Vec<Action> {
        let Some(n) = self.notifications.take(id) else {
            let e = ProtoError { code: error::Code::Invalid as i32, message: format!("no notification {id}") };
            return vec![Action::Send(self.envelope(seq, Body::Error(e)))];
        };
        let mut out = Vec::new();
        if let Ok(windows_id) = u32::try_from(n.id) {
            out.push(Action::Toasts(ToastCommand::Remove(windows_id)));
        }
        if open {
            let window = (!n.program_key.is_empty()).then(|| self.windows.front_window_of(&n.program_key)).flatten();
            let line = if let Some(w) = window {
                let reply = self.windows.request(&Body::Activate(proto::v1::Activate { id: w }), desk);
                let how = self.windows.last_activation.take().unwrap_or_default();
                match reply {
                    Some(Body::Activated(_)) => format!("notification {id}: window {w} ({how})"),
                    other => format!("notification {id}: activating window {w} failed: {other:?}"),
                }
            } else if !n.app_key.is_empty() {
                match desk.launch(&n.app_key) {
                    Ok(how) => format!("notification {id}: opened {} ({how})", n.app_key),
                    Err(e) => format!("notification {id}: opening {} failed: {e}", n.app_key),
                }
            } else {
                format!("notification {id}: no sender to open")
            };
            out.push(Action::Log(line));
        }
        out.push(Action::Send(self.envelope(seq, Body::Ack(Ack {}))));
        out
    }

    /// From the process watchers (process.v1): output and exits for the
    /// host. Sent only while a host is connected (else they are lost; the
    /// launches were detached when it left).
    pub fn process_event(&mut self, event: process::Event, now: Instant) -> Vec<Action> {
        let (bodies, log) = self.processes.event(event, now);
        let mut out: Vec<Action> = log.into_iter().map(Action::Log).collect();
        if self.service.is_some() {
            out.extend(bodies.into_iter().map(|b| Action::Send(self.envelope(0, b))));
        }
        out
    }

    pub fn handle(&mut self, env: Envelope, desk: &mut dyn Desktop) -> Vec<Action> {
        self.handle_at(env, desk, Instant::now())
    }

    pub fn handle_at(&mut self, env: Envelope, desk: &mut dyn Desktop, now: Instant) -> Vec<Action> {
        let Some(body) = env.body else { return Vec::new() };
        if self.service.is_none() {
            return match body {
                Body::Hello(h) if env.reply_to != 0 => {
                    match handshake::negotiate(&handshake::hello(Role::GuestService, &self.build, CAPABILITIES), &h) {
                        Ok(n) => {
                            let line = format!("service {} ready", n.peer_build);
                            self.service = Some(n);
                            vec![Action::Log(line)]
                        }
                        Err(e) => vec![Action::Disconnect(format!("service Hello rejected: {e}"))],
                    }
                }
                _ => vec![Action::Disconnect("service did not answer Hello first".into())],
            };
        }
        match body {
            // The host's Hello, forwarded: a host (re)connected and gets the
            // full window state. (The service forwards no "host gone"; the
            // next host's Hello resets the baseline.)
            Body::Hello(h) if env.reply_to == 0 => {
                let line = format!("host {} connected", h.build.chars().take(80).collect::<String>());
                self.host = Some(h);
                let snapshot = self.windows.host_connected(desk);
                self.cursor.reset();
                let mut out = vec![Action::Log(line), Action::Send(self.envelope(0, snapshot))];
                if let Some(b) = self.cursor_now.and_then(|k| self.cursor.update(k)) {
                    out.push(Action::Send(self.envelope(0, b)));
                }
                // A new host starts without the atlas until it asks.
                self.atlas.lease.end();
                self.atlas.on = false;
                out.extend(self.sync_atlas());
                // ...and with Windows' pointer drawn until it asks.
                out.extend(self.set_pointer_hidden(false));
                out.push(Action::Atlas(capture::Command::Resend));
                // ...and without notifications until it asks.
                out.extend(self.notifications.reset().map(Action::Toasts));
                // Launch ids belong to one host connection: the old host's
                // programs go on running, unfollowed.
                if let Some(sp) = desk.spawner() {
                    out.extend(self.processes.detach_all(sp, now).into_iter().map(Action::Log));
                }
                out
            }
            _ if env.reply_to != 0 => Vec::new(),
            // From the service (stored host info) or the host. Only the
            // appearance is applied so far: resolution follows the display
            // path (docs/04), DPI, locale, keyboard and time zone are later.
            Body::SetHostInfo(info) => {
                let mut actions = Vec::new();
                if let Ok(a @ (Appearance::Light | Appearance::Dark)) = Appearance::try_from(info.appearance)
                    && self.appearance != Some(a)
                {
                    self.appearance = Some(a);
                    actions.push(Action::SetAppearance(a));
                }
                // Windows' own sounds: the service has set the registry.
                let beep = match set_host_info::SystemSounds::try_from(info.system_sounds) {
                    Ok(set_host_info::SystemSounds::On) => Some(true),
                    Ok(set_host_info::SystemSounds::Off) => Some(false),
                    _ => None,
                };
                if let Some(b) = beep
                    && self.beep != Some(b)
                {
                    self.beep = Some(b);
                    actions.push(Action::SetBeep(b));
                }
                actions.push(Action::Send(self.envelope(env.seq, Body::Ack(Ack {}))));
                actions
            }
            Body::SetAtlas(s) => {
                let mut out = Vec::new();
                if s.enabled {
                    self.atlas.lease.renew(now);
                    self.atlas.on = true;
                } else {
                    self.atlas.lease.end();
                    self.atlas.on = false;
                }
                out.extend(self.sync_atlas());
                out.push(Action::Send(self.envelope(env.seq, Body::Ack(Ack {}))));
                out
            }
            Body::SetPointerHidden(p) => {
                if p.hidden {
                    self.pointer_lease.renew(now);
                }
                let mut out = self.set_pointer_hidden(p.hidden);
                out.push(Action::Send(self.envelope(env.seq, Body::Ack(Ack {}))));
                out
            }
            Body::WatchNotifications(w) => {
                let (replies, cmds) = self.notifications.watch(env.seq, w.enabled);
                let mut out: Vec<Action> = cmds.into_iter().map(Action::Toasts).collect();
                out.extend(replies.into_iter().map(|(r, b)| Action::Send(self.envelope(r, b))));
                out
            }
            Body::LaunchProcess(req) => {
                let Some(sp) = desk.spawner() else {
                    let e = ProtoError { code: error::Code::Unsupported as i32, message: "no process starter".into() };
                    return vec![Action::Send(self.envelope(env.seq, Body::Error(e)))];
                };
                let windows = &self.windows;
                let r = self.processes.launch(&req, |k| windows.listed_program(k), sp, now);
                let mut out: Vec<Action> = r.log.into_iter().map(Action::Log).collect();
                out.push(Action::Send(self.envelope(env.seq, r.body)));
                out
            }
            Body::AdoptProcess(a) => {
                let (r, then) = self.processes.adopt(&a);
                let mut out: Vec<Action> = r.log.into_iter().map(Action::Log).collect();
                out.push(Action::Send(self.envelope(env.seq, r.body)));
                if let Some(b) = then {
                    out.push(Action::Send(self.envelope(0, b)));
                }
                out
            }
            Body::ProcessInput(i) => {
                let Some(sp) = desk.spawner() else {
                    let e = ProtoError { code: error::Code::Unsupported as i32, message: "no process starter".into() };
                    return vec![Action::Send(self.envelope(env.seq, Body::Error(e)))];
                };
                let r = self.processes.input(i, sp);
                let mut out: Vec<Action> = r.log.into_iter().map(Action::Log).collect();
                out.push(Action::Send(self.envelope(env.seq, r.body)));
                out
            }
            Body::TerminateProcess(t) => {
                let Some(sp) = desk.spawner() else {
                    let e = ProtoError { code: error::Code::Unsupported as i32, message: "no process starter".into() };
                    return vec![Action::Send(self.envelope(env.seq, Body::Error(e)))];
                };
                let r = self.processes.terminate(t.launch_id, t.force, t.grace_ms, sp);
                let mut out: Vec<Action> = r.log.into_iter().map(Action::Log).collect();
                out.push(Action::Send(self.envelope(env.seq, r.body)));
                out
            }
            Body::ClipboardData(data) => match clip::check(&data) {
                Ok(content) => vec![Action::Clipboard { reply_to: env.seq, content }],
                Err(why) => {
                    let e = ProtoError { code: error::Code::Invalid as i32, message: format!("clipboard refused: {why}") };
                    vec![Action::Log(e.message.clone()), Action::Send(self.envelope(env.seq, Body::Error(e)))]
                }
            },
            Body::ActivateNotification(a) => self.act_on_toast(env.seq, a.id, true, desk),
            Body::DismissNotification(d) => self.act_on_toast(env.seq, d.id, false, desk),
            body if Windows::handles(&body) => {
                let reply = self.windows.request(&body, desk).expect("handled by windows");
                let mut out = vec![Action::Send(self.envelope(env.seq, reply))];
                if let Some(line) = self.windows.last_activation.take() {
                    out.push(Action::Log(line));
                }
                out
            }
            _ => {
                let e = ProtoError { code: error::Code::Unsupported as i32, message: "not implemented by the session agent yet".into() };
                vec![Action::Send(self.envelope(env.seq, Body::Error(e)))]
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::windows::fake::FakeDesktop;
    use proto::v1::SetWindowRect;

    const NOTEPAD: &str = include_str!("../../windows-model/tests/data/notepad.json");

    fn desk() -> FakeDesktop {
        FakeDesktop::from_dump(NOTEPAD)
    }

    fn service_hello() -> Hello {
        handshake::hello(Role::Host, "svc", &["windows.v1"])
    }

    #[test]
    fn hello_then_unsupported() {
        let mut c = Core::new("session test", Rules::defaults());
        let mut d = desk();
        let Action::Send(first) = &c.connected()[0] else { panic!() };
        assert_eq!((first.seq, first.reply_to), (1, 0));
        assert!(matches!(&first.body, Some(Body::Hello(h)) if h.role == Role::GuestService as i32));
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        assert!(c.ready());
        let host = handshake::hello(Role::Host, "host", &[]);
        c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host.clone())) }, &mut d);
        assert_eq!(c.host, Some(host));
        let out = c.handle(Envelope { seq: 3, reply_to: 0, body: Some(Body::TrayInvoke(Default::default())) }, &mut d);
        let Action::Send(reply) = &out[0] else { panic!() };
        assert_eq!(reply.reply_to, 3);
        assert!(matches!(&reply.body, Some(Body::Error(e)) if e.code == error::Code::Unsupported as i32));
    }

    #[test]
    fn host_info_sets_the_appearance_once() {
        use proto::v1::SetHostInfo;
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let info = |a: Appearance| Some(Body::SetHostInfo(SetHostInfo { appearance: a as i32, ..Default::default() }));
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: info(Appearance::Dark) }, &mut d);
        assert_eq!(out[0], Action::SetAppearance(Appearance::Dark));
        assert!(matches!(&out[1], Action::Send(e) if e.reply_to == 2 && matches!(e.body, Some(Body::Ack(_)))));
        // Same again: only the Ack. Unspecified: only the Ack. Light: applied.
        assert_eq!(c.handle(Envelope { seq: 3, reply_to: 0, body: info(Appearance::Dark) }, &mut d).len(), 1);
        assert_eq!(c.handle(Envelope { seq: 4, reply_to: 0, body: info(Appearance::Unspecified) }, &mut d).len(), 1);
        let out = c.handle(Envelope { seq: 5, reply_to: 0, body: info(Appearance::Light) }, &mut d);
        assert_eq!(out[0], Action::SetAppearance(Appearance::Light));
    }

    #[test]
    fn host_info_sets_the_beep_switch_once() {
        use proto::v1::{set_host_info::SystemSounds, SetHostInfo};
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let info = |s: SystemSounds| Some(Body::SetHostInfo(SetHostInfo { system_sounds: s as i32, ..Default::default() }));
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: info(SystemSounds::Off) }, &mut d);
        assert_eq!(out[0], Action::SetBeep(false));
        assert_eq!(c.handle(Envelope { seq: 3, reply_to: 0, body: info(SystemSounds::Off) }, &mut d).len(), 1);
        assert_eq!(c.handle(Envelope { seq: 4, reply_to: 0, body: info(SystemSounds::Unspecified) }, &mut d).len(), 1);
        let out = c.handle(Envelope { seq: 5, reply_to: 0, body: info(SystemSounds::On) }, &mut d);
        assert_eq!(out[0], Action::SetBeep(true));
    }

    #[test]
    fn disconnects_on_a_bad_service() {
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        let out = c.handle(Envelope { seq: 1, reply_to: 0, body: Some(Body::Ack(Default::default())) }, &mut d);
        assert!(matches!(out[0], Action::Disconnect(_)));
        c.connected();
        let wrong = handshake::hello(Role::GuestService, "svc", &[]);
        let out = c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(wrong)) }, &mut d);
        assert!(matches!(out[0], Action::Disconnect(_)));
    }

    #[test]
    fn host_hello_brings_the_window_feed() {
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        assert!(c.windows_changed(&mut d).is_empty(), "no service yet");
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        assert!(c.windows_changed(&mut d).is_empty(), "no host yet");
        assert!(!c.tracking_windows());

        let host = handshake::hello(Role::Host, "host", &["windows.v1"]);
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        let snapshot = out.iter().find_map(|a| match a {
            Action::Send(Envelope { reply_to: 0, body: Some(Body::WindowSnapshot(s)), .. }) => Some(s.clone()),
            _ => None,
        });
        let snapshot = snapshot.expect("a WindowSnapshot after the host's Hello");
        assert!(c.tracking_windows());
        let id = snapshot.windows.iter().find(|w| w.title.ends_with("- Notepad")).expect("a Notepad window").id;

        d.windows.retain(|w| !w.class.eq_ignore_ascii_case("Notepad"));
        let out = c.windows_changed(&mut d);
        assert!(out.iter().any(|a| matches!(a, Action::Send(Envelope { body: Some(Body::WindowRemoved(_)), .. }))), "{out:?}");

        // A request for a window that is gone: Invalid, reply_to = its seq.
        let r = proto::v1::Rect { x: 0, y: 0, width: 100, height: 100 };
        let out = c.handle(Envelope { seq: 9, reply_to: 0, body: Some(Body::SetWindowRect(SetWindowRect { id, rect: Some(r), flags: 0 })) }, &mut d);
        let Action::Send(reply) = &out[0] else { panic!() };
        assert_eq!(reply.reply_to, 9);
        assert!(matches!(&reply.body, Some(Body::Error(e)) if e.code == error::Code::Invalid as i32));

        // The pipe reconnects: no events until a host says Hello again.
        c.connected();
        assert!(!c.tracking_windows());
    }

    #[test]
    fn claims_windows_apps_atlas_notifications_process_and_clipboard() {
        let c = Core::new("s", Rules::defaults());
        assert_eq!(c.hello().capabilities, vec!["windows.v1".to_owned(), "apps.v1".to_owned(), "atlas.v1".to_owned(), "notifications.v1".to_owned(), "process.v1".to_owned(), "clipboard.v1".to_owned(), "shell.v1".to_owned()]);
    }

    #[test]
    fn launches_report_exit_and_detach_when_the_host_changes() {
        use proto::v1::{launch_process, LaunchProcess, ProcessExited, TerminateProcess};
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(handshake::hello(Role::Host, "host", &[]))) }, &mut d);
        let req = LaunchProcess { launch_id: 9, target: Some(launch_process::Target::Path(r"C:\Windows\System32\cmd.exe".into())), args: vec!["/c".into(), "exit 7".into()], ..Default::default() };
        let out = c.handle(Envelope { seq: 3, reply_to: 0, body: Some(Body::LaunchProcess(req)) }, &mut d);
        let sent: Vec<_> = out.iter().filter_map(|a| if let Action::Send(e) = a { Some(e) } else { None }).collect();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0].reply_to, 3);
        assert!(matches!(&sent[0].body, Some(Body::ProcessStarted(s)) if s.launch_id == 9 && s.pid == 4242));
        assert_eq!(d.spawner.started.len(), 1);
        let out = c.handle(Envelope { seq: 4, reply_to: 0, body: Some(Body::TerminateProcess(TerminateProcess { launch_id: 9, force: false, grace_ms: 0 })) }, &mut d);
        assert!(out.iter().any(|a| matches!(a, Action::Send(e) if e.reply_to == 4 && matches!(e.body, Some(Body::Ack(_))))));
        let out = c.process_event(process::Event::Exited { launch_id: 9, exit_code: 7, terminated: true, forced: false }, Instant::now());
        assert!(out.iter().any(|a| matches!(a, Action::Send(e) if e.reply_to == 0 && e.body == Some(Body::ProcessExited(ProcessExited { launch_id: 9, exit_code: 7, terminated: true, output_dropped: 0, forced: false })))));
        // A second launch, then a new host: it is detached, its exit not sent.
        let req = LaunchProcess { launch_id: 10, target: Some(launch_process::Target::Path(r"C:\x.exe".into())), ..Default::default() };
        c.handle(Envelope { seq: 5, reply_to: 0, body: Some(Body::LaunchProcess(req)) }, &mut d);
        c.handle(Envelope { seq: 6, reply_to: 0, body: Some(Body::Hello(handshake::hello(Role::Host, "host 2", &[]))) }, &mut d);
        assert_eq!(d.spawner.detached, vec![10]);
        let out = c.process_event(process::Event::Exited { launch_id: 10, exit_code: 0, terminated: false, forced: false }, Instant::now());
        assert!(!out.iter().any(|a| matches!(a, Action::Send(_))));
    }

    #[test]
    fn atlas_lease_targets_and_frames() {
        use capture::Command;
        use proto::v1::SetAtlas;
        use std::time::Duration;
        let t0 = Instant::now();
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let host = handshake::hello(Role::Host, "host", &["windows.v1", "atlas.v1"]);
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host.clone())) }, &mut d);
        assert!(out.contains(&Action::Atlas(Command::Resend)));
        let frame = |shown| capture::Event::Frame(AtlasFrame { serial: 1, shown, ..Default::default() });
        assert!(c.atlas_event(frame(true)).is_empty(), "not on: a stale shown frame is not forwarded");

        let set = |c: &mut Core, d: &mut FakeDesktop, seq, enabled, now| {
            c.handle_at(Envelope { seq, reply_to: 0, body: Some(Body::SetAtlas(SetAtlas { enabled })) }, d, now)
        };
        let out = set(&mut c, &mut d, 3, true, t0);
        let Some(Action::Atlas(Command::Show(targets))) = out.first() else { panic!("{out:?}") };
        assert!(!targets.is_empty(), "Notepad is on screen");
        assert!(matches!(&out[1], Action::Send(e) if e.reply_to == 3 && matches!(e.body, Some(Body::Ack(_)))));
        assert!(c.atlas_on());
        // Renewals only Ack.
        let out = set(&mut c, &mut d, 4, true, t0 + Duration::from_secs(2));
        assert_eq!(out.len(), 1);
        assert!(matches!(&c.atlas_event(frame(true))[..], [Action::Send(Envelope { body: Some(Body::AtlasFrame(_)), .. })]));

        // A window closes: new targets.
        let n = targets.len();
        d.windows.retain(|w| !w.class.eq_ignore_ascii_case("Notepad"));
        let out = c.windows_changed(&mut d);
        assert!(out.iter().any(|a| matches!(a, Action::Atlas(Command::Targets(t)) if t.len() == n - 1)), "{out:?}");
        assert!(!c.windows_changed(&mut d).iter().any(|a| matches!(a, Action::Atlas(_))), "unchanged: nothing");

        // The lease runs out 6 s after the last renewal.
        assert!(c.tick(t0 + Duration::from_secs(7)).is_empty());
        let out = c.tick(t0 + Duration::from_secs(8));
        assert!(out.contains(&Action::Atlas(Command::Hide)));
        assert!(!c.atlas_on());
        assert!(c.tick(t0 + Duration::from_secs(9)).is_empty());
        // The hidden report still reaches the host.
        assert_eq!(c.atlas_event(frame(false)).len(), 1);

        // Off by request, and by a new host's Hello.
        set(&mut c, &mut d, 5, true, t0);
        let out = set(&mut c, &mut d, 6, false, t0);
        assert_eq!(out[0], Action::Atlas(Command::Hide));
        set(&mut c, &mut d, 7, true, t0);
        let out = c.handle(Envelope { seq: 8, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        assert!(out.contains(&Action::Atlas(Command::Hide)));
        assert!(!c.atlas_on());
    }

    #[test]
    fn pointer_hidden_is_a_lease_and_restored_on_every_way_out() {
        use proto::v1::SetPointerHidden;
        use std::time::Duration;
        let t0 = Instant::now();
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        assert!(!c.connected().contains(&Action::HidePointer(false)), "nothing to restore yet");
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let host = handshake::hello(Role::Host, "host", &["windows.v1"]);
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host.clone())) }, &mut d);
        assert!(!out.iter().any(|a| matches!(a, Action::HidePointer(_))), "a host alone (desktop mode) keeps the pointer");
        let hides = |out: &[Action]| out.iter().filter_map(|a| if let Action::HidePointer(h) = a { Some(*h) } else { None }).collect::<Vec<_>>();
        let set = |c: &mut Core, d: &mut FakeDesktop, seq, hidden, now| {
            c.handle_at(Envelope { seq, reply_to: 0, body: Some(Body::SetPointerHidden(SetPointerHidden { hidden })) }, d, now)
        };

        // On: blank once, Ack every time.
        let out = set(&mut c, &mut d, 3, true, t0);
        assert_eq!(hides(&out), [true]);
        assert!(matches!(out.last(), Some(Action::Send(e)) if e.reply_to == 3 && matches!(e.body, Some(Body::Ack(_)))));
        assert!(c.pointer_hidden());
        let out = set(&mut c, &mut d, 4, true, t0 + Duration::from_secs(2));
        assert!(hides(&out).is_empty(), "renewal: {out:?}");
        assert_eq!(out.len(), 1);

        // The lease runs out 6 s after the last renewal (Zen quit or crashed).
        assert!(hides(&c.tick(t0 + Duration::from_secs(7))).is_empty());
        assert_eq!(hides(&c.tick(t0 + Duration::from_secs(8))), [false]);
        assert!(!c.pointer_hidden());
        assert!(c.tick(t0 + Duration::from_secs(9)).is_empty());

        // Off by request (Zen exit, desktop window), twice is a no-op.
        set(&mut c, &mut d, 5, true, t0);
        assert_eq!(hides(&set(&mut c, &mut d, 6, false, t0)), [false]);
        assert!(hides(&set(&mut c, &mut d, 7, false, t0)).is_empty());
        // A later tick does not fire a stale lease.
        assert!(c.tick(t0 + Duration::from_secs(30)).is_empty());

        // A new host's Hello, and a new service pipe, restore it.
        set(&mut c, &mut d, 8, true, t0);
        let out = c.handle(Envelope { seq: 9, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        assert_eq!(hides(&out), [false]);
        set(&mut c, &mut d, 10, true, t0);
        assert_eq!(hides(&c.connected()), [false]);
        assert!(!c.pointer_hidden());
    }

    #[test]
    fn a_fullscreen_window_in_front_takes_the_overlay_down() {
        use capture::Command;
        use proto::v1::SetAtlas;
        use windows_model::RawWindow;
        let t0 = Instant::now();
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let host = handshake::hello(Role::Host, "host", &["windows.v1", "atlas.v1"]);
        c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        c.windows_changed(&mut d);
        let out = c.handle_at(Envelope { seq: 3, reply_to: 0, body: Some(Body::SetAtlas(SetAtlas { enabled: true })) }, &mut d, t0);
        assert!(matches!(out.first(), Some(Action::Atlas(Command::Show(_)))), "{out:?}");

        // A borderless game covers the display and takes the foreground.
        let game = RawWindow {
            hwnd: 0x9000,
            class: "UnityWndClass".into(),
            style: windows_model::raw::style::VISIBLE | windows_model::raw::style::POPUP,
            pid: 4242,
            process: r"C:\Games\Game.exe".into(),
            rect: d.display.rect,
            ..Default::default()
        };
        d.windows.insert(0, game);
        d.fg = 0x9000;
        let out = c.windows_changed(&mut d);
        assert!(out.contains(&Action::Atlas(Command::Hide)), "{out:?}");
        assert!(out.iter().any(|a| matches!(a, Action::Send(Envelope { body: Some(Body::FullscreenState(f)), .. }) if f.id != 0)), "{out:?}");
        assert!(c.atlas_on(), "the lease is still held");
        // The Mac switches away from Zen: the agent's sink takes the
        // foreground (no ForegroundChanged); the game is still on top.
        let out = c.handle_at(Envelope { seq: 10, reply_to: 0, body: Some(Body::Deactivate(proto::v1::Deactivate {})) }, &mut d, t0);
        assert!(!out.iter().any(|a| matches!(a, Action::Atlas(Command::Show(_)))), "{out:?}");
        let out = c.windows_changed(&mut d);
        assert!(!out.iter().any(|a| matches!(a, Action::Atlas(Command::Show(_)))), "still down after Deactivate: {out:?}");
        // Renewals keep it down; a shown frame from before is not forwarded.
        let out = c.handle_at(Envelope { seq: 4, reply_to: 0, body: Some(Body::SetAtlas(SetAtlas { enabled: true })) }, &mut d, t0);
        assert!(!out.iter().any(|a| matches!(a, Action::Atlas(_))), "{out:?}");
        assert!(c.atlas_event(capture::Event::Frame(AtlasFrame { serial: 9, shown: true, ..Default::default() })).is_empty());

        // The game goes: the overlay comes back without the host asking.
        d.windows.retain(|w| w.hwnd != 0x9000);
        d.fg = 0;
        let out = c.windows_changed(&mut d);
        assert!(out.iter().any(|a| matches!(a, Action::Atlas(Command::Show(_)))), "{out:?}");
    }

    #[test]
    fn cursor_shapes_go_to_a_connected_host_only() {
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        assert!(c.cursor_changed(CursorKind::Ibeam).is_empty(), "no host yet");
        let host = handshake::hello(Role::Host, "host", &["windows.v1"]);
        let shape = |out: &[Action]| out.iter().filter(|a| matches!(a, Action::Send(Envelope { body: Some(Body::CursorShape(_)), .. }))).count();
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host.clone())) }, &mut d);
        assert_eq!(shape(&out), 1, "the shape read before the host came: {out:?}");
        assert!(c.cursor_changed(CursorKind::Ibeam).is_empty());
        let out = c.cursor_changed(CursorKind::Arrow);
        assert!(matches!(&out[..], [Action::Send(Envelope { reply_to: 0, body: Some(Body::CursorShape(_)), .. })]), "{out:?}");
        let out = c.handle(Envelope { seq: 3, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        assert_eq!(shape(&out), 1, "a reconnected host hears it again");
    }

    #[test]
    fn notifications_watch_activate_and_dismiss() {
        use notifications::RawToast;
        use proto::v1::{ActivateNotification, DismissNotification, WatchNotifications};
        const NOTEPAD_AUMID: &str = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App";
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        let key = windows_model::tracker::app_key(d.windows.iter().find(|w| w.class == "Notepad").unwrap());
        d.aumid_programs.push((NOTEPAD_AUMID.into(), key.clone()));
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let host = handshake::hello(Role::Host, "host", &["windows.v1", "notifications.v1"]);
        c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host.clone())) }, &mut d);
        let toast = |id, aumid: &str| RawToast { id, aumid: aumid.into(), app_name: "Notepad".into(), texts: vec!["Saved".into(), "notes.txt".into()], created_unix_ms: 5, logo: None };

        let out = c.handle(Envelope { seq: 3, reply_to: 0, body: Some(Body::WatchNotifications(WatchNotifications { enabled: true })) }, &mut d);
        assert_eq!(out, vec![Action::Toasts(ToastCommand::Watch(true)), Action::Toasts(ToastCommand::PollNow)]);
        assert!(c.watching_notifications());
        let out = c.toasts_polled(Poll::Toasts(vec![toast(11, NOTEPAD_AUMID), toast(12, "Some.Desktop.App")]), &mut d);
        let Action::Send(Envelope { reply_to: 3, body: Some(Body::NotificationList(l)), .. }) = &out[0] else { panic!("{out:?}") };
        assert_eq!(l.notifications.len(), 2);
        let np = &l.notifications[0];
        assert_eq!((np.id, np.title.as_str(), np.body.as_str()), (11, "Saved", "notes.txt"));
        assert_eq!(np.program_key, key);
        assert_eq!(np.icon_id, programs::icon_id(NOTEPAD_AUMID));
        assert_eq!(l.notifications[1].program_key, "", "unknown program");
        // GetIcon now resolves the sender's icon id.
        let out = c.handle(Envelope { seq: 4, reply_to: 0, body: Some(Body::GetIcon(proto::v1::GetIcon { icon_id: np.icon_id, size: 64 })) }, &mut d);
        assert!(matches!(&out[0], Action::Send(Envelope { reply_to: 4, body: Some(Body::Error(_)), .. })), "the fake has no icon, but it was asked");
        assert!(d.calls.contains(&format!("icon shell:AppsFolder\\{NOTEPAD_AUMID} 64")), "{:?}", d.calls);

        // Clicked on the Mac: Notepad has a window, so it comes forward; the toast goes.
        let out = c.handle(Envelope { seq: 5, reply_to: 0, body: Some(Body::ActivateNotification(ActivateNotification { id: 11 })) }, &mut d);
        assert_eq!(out[0], Action::Toasts(ToastCommand::Remove(11)));
        assert!(matches!(&out[1], Action::Log(l) if l.starts_with("notification 11: window")), "{out:?}");
        assert!(matches!(&out[2], Action::Send(Envelope { reply_to: 5, body: Some(Body::Ack(_)), .. })));
        // A sender without windows starts through the shell.
        let out = c.handle(Envelope { seq: 6, reply_to: 0, body: Some(Body::ActivateNotification(ActivateNotification { id: 12 })) }, &mut d);
        assert!(d.calls.contains(&"launch Some.Desktop.App".to_owned()), "{out:?}");
        // Gone, or never listed: Invalid.
        for (seq, body) in [(7, Body::ActivateNotification(ActivateNotification { id: 11 })), (8, Body::DismissNotification(DismissNotification { id: 99 }))] {
            let out = c.handle(Envelope { seq, reply_to: 0, body: Some(body) }, &mut d);
            assert!(matches!(&out[0], Action::Send(Envelope { body: Some(Body::Error(e)), .. }) if e.code == error::Code::Invalid as i32));
        }
        // A new toast arrives as an event, and Dismiss removes it.
        let out = c.toasts_polled(Poll::Toasts(vec![toast(13, NOTEPAD_AUMID)]), &mut d);
        assert!(matches!(&out[..], [Action::Send(Envelope { reply_to: 0, body: Some(Body::Notification(n)), .. })] if n.id == 13), "{out:?}");
        let out = c.handle(Envelope { seq: 9, reply_to: 0, body: Some(Body::DismissNotification(DismissNotification { id: 13 })) }, &mut d);
        assert_eq!(out[0], Action::Toasts(ToastCommand::Remove(13)));
        assert_eq!(out.len(), 2, "no window activation for a dismissal: {out:?}");

        // A new host stops the watch.
        let out = c.handle(Envelope { seq: 10, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        assert!(out.contains(&Action::Toasts(ToastCommand::Watch(false))));
        assert!(!c.watching_notifications());
    }

    #[test]
    fn activate_is_answered_and_logged() {
        use proto::v1::Activate;
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        let host = handshake::hello(Role::Host, "host", &["windows.v1"]);
        let out = c.handle(Envelope { seq: 2, reply_to: 0, body: Some(Body::Hello(host)) }, &mut d);
        let id = out.iter().find_map(|a| match a {
            Action::Send(Envelope { body: Some(Body::WindowSnapshot(s)), .. }) => s.windows.iter().find(|w| w.title.ends_with("- Notepad")).map(|w| w.id),
            _ => None,
        }).unwrap();
        d.fg = 0x9999;
        let out = c.handle(Envelope { seq: 7, reply_to: 0, body: Some(Body::Activate(Activate { id })) }, &mut d);
        assert!(matches!(&out[0], Action::Send(e) if e.reply_to == 7 && matches!(e.body, Some(Body::Activated(_)))), "{out:?}");
        assert_eq!(out[1], Action::Log(format!("activate {id}: Direct")));
    }

    #[test]
    fn clipboard_data_is_checked_then_set_and_answered() {
        use proto::v1::{ClipboardData, ClipboardItem, DataFormat};
        let mut c = Core::new("s", Rules::defaults());
        let mut d = desk();
        c.connected();
        c.handle(Envelope { seq: 1, reply_to: 1, body: Some(Body::Hello(service_hello())) }, &mut d);
        assert!(CAPABILITIES.contains(&capability::CLIPBOARD));
        let data = |serial, text: &[u8]| {
            Some(Body::ClipboardData(ClipboardData { serial, items: vec![ClipboardItem { format: DataFormat::Text as i32, data: text.to_vec() }] }))
        };
        let out = c.handle(Envelope { seq: 5, reply_to: 0, body: data(3, b"a
b") }, &mut d);
        let [Action::Clipboard { reply_to: 5, content }] = &out[..] else { panic!("{out:?}") };
        assert_eq!(content.text.as_deref(), Some(&[0x61, 0x0D, 0x0A, 0x62, 0][..]));
        let out = c.clipboard_done(5, Ok("clipboard 3: text".into()));
        assert!(matches!(&out[1], Action::Send(e) if e.reply_to == 5 && matches!(e.body, Some(Body::Ack(_)))));
        let out = c.clipboard_done(6, Err((error::Code::Busy, "held by another program".into())));
        assert!(matches!(&out[1], Action::Send(e) if e.reply_to == 6 && matches!(&e.body, Some(Body::Error(x)) if x.code == error::Code::Busy as i32)));
        // Refused: an Error, and nothing for the clipboard thread.
        let out = c.handle(Envelope { seq: 7, reply_to: 0, body: data(0, b"x") }, &mut d);
        assert!(!out.iter().any(|a| matches!(a, Action::Clipboard { .. })));
        assert!(out.iter().any(|a| matches!(a, Action::Send(e) if e.reply_to == 7 && matches!(&e.body, Some(Body::Error(x)) if x.code == error::Code::Invalid as i32))));
    }
}
