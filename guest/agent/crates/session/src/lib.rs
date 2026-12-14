//! The per-user session agent (docs/06 "Agent processes").
//!
//! It connects to the service's pipe, does the Hello exchange (the service
//! plays the host role on the pipe), applies `SetHostInfo`'s appearance
//! (WP4.4) and runs the `windows.v1` family ([`windows`], WP5.2; focus and
//! cursor shapes, WP5.3) and `atlas.v1` (WP5.4: the lease and capture
//! targets here, the pixels in the `capture` crate's thread) and the
//! installed-programs part of `apps.v1` ([`programs`]: `ListApps`,
//! `Launch`). Other
//! forwarded requests get `Error UNSUPPORTED`; clipboard (WP4.5) and the
//! rest plug in here as they are built.
//!
//! [`Core`] is sans-IO and tested on the Mac: the desktop is reached through
//! [`windows::Desktop`].

pub mod icon;
pub mod programs;
pub mod windows;
#[cfg(windows)]
pub mod win;
#[cfg(windows)]
pub mod win_icon;
#[cfg(windows)]
pub mod win_programs;

use proto::handshake::{self, capability, Negotiated};
use proto::v1::envelope::Body;
use std::time::Instant;

use capture::model::Lease;
use capture::Target;
use proto::v1::{error, Ack, Appearance, AtlasFrame, Envelope, Error as ProtoError, Hello, Role};
use windows::{CursorKind, CursorReporter, Desktop, Windows};
use windows_model::Rules;

/// Capabilities this build of the session agent implements.
pub const CAPABILITIES: &[&str] = &[capability::WINDOWS, capability::APPS, capability::ATLAS];

#[derive(Debug, PartialEq)]
pub enum Action {
    Send(Envelope),
    /// The service rejected us or broke protocol: reconnect later.
    Disconnect(String),
    Log(String),
    /// Switch Windows' light/dark theme for this user (SetHostInfo, WP4.4).
    SetAppearance(Appearance),
    /// For the atlas thread (WP5.4).
    Atlas(capture::Command),
}

/// The host's atlas lease and what the atlas captures.
#[derive(Debug, Default)]
struct AtlasState {
    lease: Lease,
    on: bool,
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
    windows: Windows,
    cursor: CursorReporter,
    /// The pointer's shape as last read, for hosts that connect later.
    cursor_now: Option<CursorKind>,
    atlas: AtlasState,
}

impl Core {
    pub fn new(build: impl Into<String>, rules: Rules) -> Self {
        Self { build: build.into(), seq: 0, service: None, host: None, appearance: None, windows: Windows::new(rules), cursor: CursorReporter::default(), cursor_now: None, atlas: AtlasState::default() }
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
        let mut out = Vec::new();
        if std::mem::take(&mut self.atlas.on) {
            out.push(Action::Atlas(capture::Command::Hide));
        }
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
        if self.atlas.on {
            let targets = self.targets();
            if targets != self.atlas.targets {
                self.atlas.targets = targets.clone();
                out.push(Action::Atlas(capture::Command::Targets(targets)));
            }
        }
        out
    }

    fn targets(&self) -> Vec<Target> {
        self.windows.on_screen().into_iter().map(|(id, hwnd)| Target { id, hwnd }).collect()
    }

    /// Time passed: takes the atlas down when the host stopped renewing it.
    pub fn tick(&mut self, now: Instant) -> Vec<Action> {
        if self.atlas.lease.expired(now) && std::mem::take(&mut self.atlas.on) {
            return vec![Action::Log("atlas lease expired: overlay down".into()), Action::Atlas(capture::Command::Hide)];
        }
        Vec::new()
    }

    /// Whether the atlas is on (the host holds the lease).
    pub fn atlas_on(&self) -> bool {
        self.atlas.on
    }

    /// From the atlas thread: a layout report for the host.
    pub fn atlas_event(&mut self, event: capture::Event) -> Vec<Action> {
        match event {
            capture::Event::Log(line) => vec![Action::Log(line)],
            capture::Event::Frame(f) => self.atlas_frame(f),
        }
    }

    fn atlas_frame(&mut self, f: AtlasFrame) -> Vec<Action> {
        if !self.tracking_windows() || (!self.atlas.on && f.shown) {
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
                if std::mem::take(&mut self.atlas.on) {
                    out.push(Action::Atlas(capture::Command::Hide));
                }
                out.push(Action::Atlas(capture::Command::Resend));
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
                actions.push(Action::Send(self.envelope(env.seq, Body::Ack(Ack {}))));
                actions
            }
            Body::SetAtlas(s) => {
                let mut out = Vec::new();
                if s.enabled {
                    self.atlas.lease.renew(now);
                    if !self.atlas.on {
                        self.atlas.on = true;
                        self.atlas.targets = self.targets();
                        out.push(Action::Atlas(capture::Command::Show(self.atlas.targets.clone())));
                    }
                } else {
                    self.atlas.lease.end();
                    if std::mem::take(&mut self.atlas.on) {
                        out.push(Action::Atlas(capture::Command::Hide));
                    }
                }
                out.push(Action::Send(self.envelope(env.seq, Body::Ack(Ack {}))));
                out
            }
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
    fn claims_windows_apps_and_atlas() {
        let c = Core::new("s", Rules::defaults());
        assert_eq!(c.hello().capabilities, vec!["windows.v1".to_owned(), "apps.v1".to_owned(), "atlas.v1".to_owned()]);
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
}
