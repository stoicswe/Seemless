//! The service's message router (docs/06 "Agent processes").
//!
//! Sans-IO: [`Router::handle`] takes one [`Input`] and returns what to send
//! where. The Windows I/O loop (`run.rs`) and the Mac tests drive the same
//! code.
//!
//! - **Host link** (virtio-serial). The service is the only guest endpoint
//!   the host ever sees. It answers `Hello`, `Ping` and `GetGuestInfo`
//!   itself, replies `UNSUPPORTED` to system requests that are not built
//!   yet, and forwards every other host request to the session agent.
//! - **Session link** (named pipe). Same framing and `Envelope`s. The
//!   session agent opens with `Hello` (role `GUEST_SERVICE`); the service
//!   answers with a `Hello` of role `HOST`, then forwards the host's
//!   current `Hello` so the agent knows the host is there and what it
//!   negotiated. Each host (re)connect is forwarded the same way: the
//!   session agent then sends its full state (`WindowSnapshot`).
//!
//! Sequence numbers are per link. A host request forwarded to the session
//! gets a pipe seq; the reply is mapped back to the host's seq. A session
//! request to the host (`OpenOnHost`, `ClipboardRequest`) is mapped the
//! other way. Mappings die with either link.
//!
//! The service advertises `core.v1` plus the capabilities of the connected
//! session agent. When that set changes, it sends the host a fresh `Hello`,
//! which the host treats as an agent restart (docs/06 "Handshake").

use std::collections::HashMap;

use proto::handshake::{self, capability, Negotiated};
use proto::v1::envelope::Body;
use proto::v1::{
    error, set_host_info, shutdown, Ack, Envelope, Error as ProtoError, GuestInfo, Hello, Pong, Role, SessionState, SetHostInfo, TimeSync,
    UpdateTools,
};

/// Requests in flight across the service, per direction.
pub const MAX_PENDING: usize = 1024;

/// Longest `UpdateTools.iso_volume_label` accepted (ISO 9660 allows 32).
pub const MAX_VOLUME_LABEL: usize = 32;
/// Longest `UpdateTools.version` accepted.
pub const MAX_TOOLS_VERSION: usize = 64;

/// What the router asks of the machine: the registry and processes on
/// Windows, fixtures in tests. Every method gets arguments the router has
/// already validated, and must return quickly (start work, don't wait).
pub trait System {
    fn guest_info(&self) -> GuestInfo;

    /// Starts the tools update from the volume labelled `label`, whose
    /// `version.txt` must read `version` (docs/06 "Guest tools ISO").
    /// `Err` is the reason the update did not start.
    fn update_tools(&mut self, label: &str, version: &str) -> Result<(), String> {
        let _ = (label, version);
        Err("tools updates are not supported here".into())
    }

    /// Sets the system clock to `unix_nanos` (already range-checked).
    fn set_time(&mut self, unix_nanos: i64) -> Result<(), String> {
        let _ = unix_nanos;
        Err("setting the clock is not supported here".into())
    }

    /// Starts a shutdown, restart or sign-out a moment from now (so the
    /// `Ack` can leave first). Hibernate never reaches this (docs/06).
    fn shutdown(&mut self, mode: shutdown::Mode) -> Result<(), String> {
        let _ = mode;
        Err("shutdown is not supported here".into())
    }

    /// Windows' own sounds on (Windows' default scheme) or off; with
    /// `mute_toasts` the toast sound stays off either way. Returns log
    /// lines; nothing when the settings did not change.
    fn set_system_sounds(&mut self, on: bool, mute_toasts: bool) -> Vec<String> {
        let _ = (on, mute_toasts);
        Vec::new()
    }
}

/// A closure that returns `GuestInfo` is a `System` with nothing else (tests).
impl<F: Fn() -> GuestInfo> System for F {
    fn guest_info(&self) -> GuestInfo {
        self()
    }
}

/// Earliest and latest clock a `TimeSync` may set (2020-01-01, 2200-01-01).
pub const MIN_TIME_NANOS: i64 = 1_577_836_800 * 1_000_000_000;
pub const MAX_TIME_NANOS: i64 = 7_258_118_400 * 1_000_000_000;
/// Bounds on `SetHostInfo` (host data, but bounded like everything else).
pub const MAX_HOST_DISPLAYS: usize = 16;
pub const MAX_HOST_INFO_TEXT: usize = 128;

pub fn validate_time_sync(t: &TimeSync) -> Result<(), String> {
    if (MIN_TIME_NANOS..=MAX_TIME_NANOS).contains(&t.unix_nanos) {
        Ok(())
    } else {
        Err(format!("time {} ns is outside 2020-2200", t.unix_nanos))
    }
}

pub fn validate_host_info(h: &SetHostInfo) -> Result<(), String> {
    if h.displays.len() > MAX_HOST_DISPLAYS {
        return Err(format!("at most {MAX_HOST_DISPLAYS} displays"));
    }
    for (what, text) in [("locale", &h.locale), ("keyboard_layout", &h.keyboard_layout), ("timezone", &h.timezone)] {
        if text.len() > MAX_HOST_INFO_TEXT || text.chars().any(char::is_control) {
            return Err(format!("{what} must be at most {MAX_HOST_INFO_TEXT} printable characters"));
        }
    }
    if !(h.scale == 0.0 || (0.5..=8.0).contains(&h.scale)) {
        return Err("scale must be 0 (unknown) or 0.5-8".into());
    }
    if set_host_info::SystemSounds::try_from(h.system_sounds).is_err() {
        return Err(format!("unknown system_sounds {}", h.system_sounds));
    }
    Ok(())
}

/// Checks a host `UpdateTools` before anything touches the disk.
pub fn validate_update_tools(u: &UpdateTools) -> Result<(), String> {
    let label = &u.iso_volume_label;
    if label.is_empty() || label.len() > MAX_VOLUME_LABEL {
        return Err(format!("volume label must be 1-{MAX_VOLUME_LABEL} characters"));
    }
    if !label.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-') {
        return Err("volume label may only hold A-Z, a-z, 0-9, '_' and '-'".into());
    }
    let v = &u.version;
    if v.is_empty() || v.len() > MAX_TOOLS_VERSION {
        return Err(format!("version must be 1-{MAX_TOOLS_VERSION} characters"));
    }
    if !v.bytes().all(|b| (0x20..0x7f).contains(&b)) {
        return Err("version must be printable ASCII".into());
    }
    Ok(())
}

#[derive(Debug)]
pub enum Input {
    /// A decoded envelope from the host.
    Host(Envelope),
    /// The host link was reset (framing error, port reopened).
    HostReset,
    /// A session agent connected to the pipe (its process was checked).
    SessionConnected,
    Session(Envelope),
    SessionClosed,
    /// The console session now (polled by the service every few seconds).
    SessionState(SessionState),
    /// A `PrepareChannel` the loop ran on a worker thread finished.
    ChannelPrepared { seq: u64, epoch: u64, result: Result<(), String> },
    /// A game disk job (`Output::GameDisk`) finished.
    /// `Some(code)`: a dependency installer's exit code.
    GameDiskDone { seq: u64, epoch: u64, result: Result<Option<u32>, String> },
    /// Events the event log reader (`Output::WatchEvents`) read.
    GuestEvents { epoch: u64, events: Vec<crate::events::RawEvent>, backlog_done: bool },
}

/// Game disk work for a worker thread (gamedisk.v1).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GameDiskOp {
    Mount { serial: u32, mount_at: String },
    Unmount { serial: u32, mount_at: String },
    /// Run a game's dependency installer (path checked against the mounts by the service).
    InstallDependency { path: String, command_line: String },
}

/// Longest dependency installer command line.
pub const MAX_DEPENDENCY_ARGS: usize = 4096;

/// A dependency installer path: `C:\…\x.exe|.msi|.bat|.cmd`, no `.`/`..`/empty
/// components, no control or wildcard characters (and for a batch file
/// no `%`, `!`, `^`, which cmd.exe expands even inside quotes). Whether it
/// is below a game disk mount is the service's check.
pub fn validate_dependency_path(path: &str) -> Result<(), String> {
    if path.encode_utf16().count() > 400 {
        return Err("installer path too long".into());
    }
    let lower = path.to_ascii_lowercase();
    let batch = is_batch(&lower);
    if !lower.starts_with("c:\\") || !(lower.ends_with(".exe") || lower.ends_with(".msi") || batch) {
        return Err("installer must be an .exe, .msi, .bat or .cmd on C:".into());
    }
    for c in lower[3..].split('\\') {
        if c.is_empty() || c == "." || c == ".." || c.chars().any(|ch| (ch as u32) < 0x20 || "<>:\"/|?*".contains(ch)) {
            return Err(format!("bad installer path component {c:?}"));
        }
    }
    if batch && lower.chars().any(|ch| matches!(ch, '%' | '!' | '^')) {
        return Err("batch installer path may not contain %, ! or ^".into());
    }
    Ok(())
}

/// A batch-file installer (`.bat`, `.cmd`): run through `cmd.exe`.
pub fn is_batch(lower_path: &str) -> bool {
    lower_path.ends_with(".bat") || lower_path.ends_with(".cmd")
}

/// A dependency installer's command line: at most `MAX_DEPENDENCY_ARGS`
/// bytes, no NUL; for a batch file none of cmd.exe's metacharacters (it
/// would run them: refused rather than escaped, as `LaunchProcess` does).
pub fn validate_dependency_command_line(path: &str, command_line: &str) -> Result<(), String> {
    if command_line.len() > MAX_DEPENDENCY_ARGS || command_line.contains('\0') {
        return Err("bad installer command line".into());
    }
    if is_batch(&path.to_ascii_lowercase())
        && command_line.chars().any(|c| matches!(c, '&' | '|' | '<' | '>' | '^' | '%' | '!' | '(' | ')' | '"' | '\n' | '\r'))
    {
        return Err("batch installer arguments may not contain cmd.exe metacharacters".into());
    }
    Ok(())
}

#[derive(Debug, PartialEq)]
pub enum Output {
    Host(Envelope),
    Session(Envelope),
    /// Drop the session agent's pipe connection (protocol violation).
    CloseSession(String),
    /// Something worth a line in the service log.
    Log(String),
    /// Make byte channel `name` usable by the user's programs, on a worker
    /// thread (it waits for Windows to publish the port), then hand back
    /// `Input::ChannelPrepared` with the same seq and epoch.
    PrepareChannel { seq: u64, epoch: u64, name: String },
    /// Mount or unmount a game disk on a worker thread, then hand back
    /// `Input::GameDiskDone` with the same seq and epoch.
    GameDisk { seq: u64, epoch: u64, op: GameDiskOp },
    /// Start reading the event log for `spec` (None: stop the reader),
    /// handing back `Input::GuestEvents` with this epoch (events.v1).
    WatchEvents { epoch: u64, spec: Option<crate::events::Spec> },
}

/// Longest `mount_at`, UTF-16 units (runner contract §2A.11).
pub const MAX_MOUNT_AT: usize = 200;
/// Game disk jobs at once.
pub const MAX_GAME_DISK_JOBS: usize = 4;

/// A game disk's mount folder: `C:\a\b…` (at least two folders), no `.`,
/// `..`, empty or Windows-invalid components, no trailing dot or space, and
/// not inside Windows' own folders. Returns the path as given, minus a
/// trailing backslash.
pub fn validate_mount_at(path: &str) -> Result<String, String> {
    let p = path.strip_suffix('\\').unwrap_or(path);
    if p.encode_utf16().count() > MAX_MOUNT_AT {
        return Err(format!("mount folder longer than {MAX_MOUNT_AT} characters"));
    }
    let lower = p.to_ascii_lowercase();
    let Some(rest) = lower.strip_prefix("c:\\") else { return Err("mount folder must be an absolute path on C:".into()) };
    let parts: Vec<&str> = rest.split('\\').collect();
    if parts.len() < 2 {
        return Err("mount folder must be at least two folders deep".into());
    }
    for c in &parts {
        if c.is_empty() || *c == "." || *c == ".." || c.ends_with('.') || c.ends_with(' ') {
            return Err(format!("bad folder name {c:?}"));
        }
        if c.chars().any(|ch| (ch as u32) < 0x20 || "<>:\"/|?*".contains(ch)) {
            return Err(format!("bad character in {c:?}"));
        }
    }
    let first = parts[0];
    let refused = matches!(first, "windows" | "program files" | "program files (x86)" | "programdata" | "$recycle.bin" | "system volume information" | "recovery" | "boot" | "efi")
        || (first == "users" && parts.len() >= 3 && parts[2] == "appdata")
        || first.starts_with("program files");
    if refused {
        return Err("mount folder is inside a Windows system folder".into());
    }
    Ok(p.to_string())
}

/// Longest byte channel name (runner contract §2A.9).
pub const MAX_CHANNEL_NAME: usize = 32;
/// `PrepareChannel`s on worker threads at once.
pub const MAX_CHANNEL_JOBS: usize = 4;

/// Port-name prefix of byte channels; the agent's own ports
/// (`app.seemless.agent.0`, `app.seemless.bulk.0`) never match it.
pub const CHANNEL_PORT_PREFIX: &str = "app.seemless.chan.";

/// The device path `PrepareChannel` may change: only
/// `\\.\Global\app.seemless.chan.<name>` for a valid name. Nothing
/// else (no other port, no path components) can come out of it.
pub fn channel_port_path(name: &str) -> Result<String, String> {
    validate_channel_name(name)?;
    let port = format!("{CHANNEL_PORT_PREFIX}{name}");
    Ok(format!(r"\\.\Global\{port}"))
}

/// A byte channel name: `[a-z0-9-]{1,32}` (the port is `app.seemless.chan.<name>`).
pub fn validate_channel_name(name: &str) -> Result<(), String> {
    if name.is_empty() || name.len() > MAX_CHANNEL_NAME {
        return Err(format!("channel name must be 1-{MAX_CHANNEL_NAME} characters"));
    }
    if !name.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-') {
        return Err("channel name may only hold a-z, 0-9 and '-'".into());
    }
    Ok(())
}

#[derive(Debug)]
enum SessionLink {
    None,
    AwaitingHello,
    Ready,
}

pub struct Router {
    build: String,
    system: Box<dyn System + Send>,
    host_seq: u64,
    /// The host's Hello on the current connection, once received.
    host_hello: Option<Hello>,
    host_negotiated: Option<Negotiated>,
    /// Capabilities in the last Hello we sent the host.
    advertised: Vec<String>,
    /// The console session as last reported by the machine.
    session_state: Option<SessionState>,
    /// The host's last `SetHostInfo`, replayed to each new session agent.
    host_info: Option<SetHostInfo>,
    session: SessionLink,
    session_seq: u64,
    /// pipe seq of a forwarded host request → host seq.
    to_session: HashMap<u64, u64>,
    /// host seq of a forwarded session request → pipe seq.
    to_host: HashMap<u64, u64>,
    /// Counts host connections: a finished `PrepareChannel` of an older
    /// connection is not answered.
    host_epoch: u64,
    /// `PrepareChannel`s still running.
    channel_jobs: usize,
    /// Game disk jobs still running.
    game_disk_jobs: usize,
    /// The host's event log watch (events.v1), if any.
    events: Option<EventsWatch>,
    /// Counts watches: a reader's events carry its watch's number.
    events_serial: u64,
}

/// A running `WatchEvents`.
#[derive(Debug)]
struct EventsWatch {
    epoch: u64,
    spec: crate::events::Spec,
    pacer: crate::events::Pacer,
}

impl Router {
    pub fn new(build: impl Into<String>, system: impl System + Send + 'static) -> Self {
        Self {
            build: build.into(),
            system: Box::new(system),
            host_seq: 0,
            host_hello: None,
            host_negotiated: None,
            advertised: base_capabilities(),
            session_state: None,
            host_info: None,
            session: SessionLink::None,
            session_seq: 0,
            to_session: HashMap::new(),
            to_host: HashMap::new(),
            host_epoch: 0,
            channel_jobs: 0,
            game_disk_jobs: 0,
            events: None,
            events_serial: 0,
        }
    }

    /// The host's side of the handshake on the current connection.
    pub fn host(&self) -> Option<&Negotiated> {
        self.host_negotiated.as_ref()
    }

    pub fn session_ready(&self) -> bool {
        matches!(self.session, SessionLink::Ready)
    }

    /// What to send when the host port opens: our Hello. virtio-serial drops
    /// it if the host is not connected; the host's own Hello then gets one.
    pub fn start(&mut self) -> Vec<Output> {
        self.host_seq = 0;
        vec![Output::Host(self.host_envelope(0, Body::Hello(self.local_hello())))]
    }

    pub fn handle(&mut self, input: Input) -> Vec<Output> {
        let mut out = self.handle_input(input);
        self.own_log_events(&mut out);
        out
    }

    /// The service's log lines of this step as `Seemless` events, for a
    /// host watching that channel (events.v1).
    fn own_log_events(&mut self, out: &mut Vec<Output>) {
        let Some(w) = self.events.as_mut().filter(|w| w.spec.own_log) else { return };
        let now_ms = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map_or(0, |d| d.as_millis() as i64);
        let lines: Vec<crate::events::RawEvent> =
            out.iter().filter_map(|o| if let Output::Log(l) = o { Some(crate::events::own_log_event(l, now_ms)) } else { None }).collect();
        if lines.is_empty() || self.host_negotiated.is_none() {
            return;
        }
        let batches = w.pacer.admit(lines, false, std::time::Instant::now());
        for b in batches {
            let env = self.host_envelope(0, Body::GuestEvents(b));
            out.push(Output::Host(env));
        }
    }

    fn handle_input(&mut self, input: Input) -> Vec<Output> {
        let mut out = Vec::new();
        match input {
            Input::Host(env) => self.on_host(env, &mut out),
            Input::HostReset => {
                self.drop_host_connection(&mut out);
                out.extend(self.start());
            }
            Input::SessionConnected => {
                self.drop_session(&mut out, "replaced by a new session agent");
                self.session = SessionLink::AwaitingHello;
                self.session_seq = 0;
            }
            Input::ChannelPrepared { seq, epoch, result } => {
                self.channel_jobs = self.channel_jobs.saturating_sub(1);
                match &result {
                    Ok(()) => out.push(Output::Log(format!("channel ready (request {seq})"))),
                    Err(why) => out.push(Output::Log(format!("channel not ready (request {seq}): {why}"))),
                }
                if epoch == self.host_epoch && self.host_negotiated.is_some() {
                    let body = match result {
                        Ok(()) => Body::Ack(Ack {}),
                        Err(why) => Body::Error(ProtoError { code: error::Code::Internal as i32, message: why }),
                    };
                    self.reply_host(&mut out, seq, body);
                }
            }
            Input::GameDiskDone { seq, epoch, result } => {
                self.game_disk_jobs = self.game_disk_jobs.saturating_sub(1);
                match &result {
                    Ok(_) => out.push(Output::Log(format!("game disk job done (request {seq})"))),
                    Err(why) => out.push(Output::Log(format!("game disk job failed (request {seq}): {why}"))),
                }
                if epoch == self.host_epoch && self.host_negotiated.is_some() {
                    let body = match result {
                        Ok(None) => Body::Ack(Ack {}),
                        Ok(Some(exit_code)) => Body::DependencyResult(proto::v1::DependencyResult { exit_code }),
                        Err(why) => Body::Error(ProtoError { code: error::Code::Internal as i32, message: why }),
                    };
                    self.reply_host(&mut out, seq, body);
                }
            }
            Input::GuestEvents { epoch, events, backlog_done } => {
                let now = std::time::Instant::now();
                let Some(w) = self.events.as_mut().filter(|w| w.epoch == epoch) else { return out };
                let min = w.spec.min_level;
                let events: Vec<_> = events.into_iter().filter(|e| crate::events::wanted(e.level, min)).collect();
                let batches = w.pacer.admit(events, backlog_done, now);
                if self.host_negotiated.is_some() {
                    for b in batches {
                        let env = self.host_envelope(0, Body::GuestEvents(b));
                        out.push(Output::Host(env));
                    }
                }
            }
            Input::Session(env) => self.on_session(env, &mut out),
            Input::SessionClosed => self.drop_session(&mut out, "session agent exited"),
            Input::SessionState(state) => {
                if self.session_state.as_ref() != Some(&state) {
                    out.push(Output::Log(format!(
                        "console session: logged_on={} locked={} user={:?} secure_desktop={} prompt={:?}",
                        state.logged_on, state.locked, state.user, state.secure_desktop,
                        state.secure_prompt.as_ref().map(|r| (r.x, r.y, r.width, r.height))
                    )));
                    self.session_state = Some(state);
                    self.send_session_state(&mut out);
                }
            }
        }
        out
    }

    // MARK: host link

    fn local_hello(&self) -> Hello {
        let caps: Vec<&str> = self.advertised.iter().map(String::as_str).collect();
        handshake::hello(Role::GuestService, &self.build, &caps)
    }

    fn next_host_seq(&mut self) -> u64 {
        self.host_seq += 1;
        self.host_seq
    }

    fn host_envelope(&mut self, reply_to: u64, body: Body) -> Envelope {
        let seq = self.next_host_seq();
        Envelope { seq, reply_to, body: Some(body) }
    }

    /// Checks a game disk request and hands it to a worker thread.
    fn game_disk(&mut self, seq: u64, mount_at: String, op: impl FnOnce(String) -> GameDiskOp, out: &mut Vec<Output>) {
        let negotiated = self.host_negotiated.as_ref().is_some_and(|n| n.capabilities.iter().any(|c| c == capability::GAME_DISK));
        if !negotiated {
            self.reply_host(out, seq, Self::unsupported("game disks without gamedisk.v1"));
            return;
        }
        let path = match validate_mount_at(&mount_at) {
            Ok(p) => p,
            Err(why) => {
                self.reply_host(out, seq, Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why }));
                return;
            }
        };
        self.game_disk_checked(seq, op(path), out);
    }

    /// Capability and job-count checks, then the worker.
    fn game_disk_checked(&mut self, seq: u64, op: GameDiskOp, out: &mut Vec<Output>) {
        let negotiated = self.host_negotiated.as_ref().is_some_and(|n| n.capabilities.iter().any(|c| c == capability::GAME_DISK));
        if !negotiated {
            self.reply_host(out, seq, Self::unsupported("game disks without gamedisk.v1"));
            return;
        }
        if self.game_disk_jobs >= MAX_GAME_DISK_JOBS {
            let e = Body::Error(ProtoError { code: error::Code::Busy as i32, message: "too many game disk jobs".into() });
            self.reply_host(out, seq, e);
            return;
        }
        self.game_disk_jobs += 1;
        out.push(Output::Log(format!("game disk: {op:?} (request {seq})")));
        out.push(Output::GameDisk { seq, epoch: self.host_epoch, op });
    }

    fn reply_host(&mut self, out: &mut Vec<Output>, request: u64, body: Body) {
        let env = self.host_envelope(request, body);
        out.push(Output::Host(env));
    }

    fn unsupported(what: &str) -> Body {
        Body::Error(ProtoError { code: error::Code::Unsupported as i32, message: format!("{what} is not supported by this agent") })
    }

    /// Forgets everything tied to the host connection (seqs, mappings).
    fn drop_host_connection(&mut self, out: &mut Vec<Output>) {
        if let Some(w) = self.events.take() {
            out.push(Output::Log("event log watch stopped (host gone)".into()));
            out.push(Output::WatchEvents { epoch: w.epoch, spec: None });
        }
        self.host_epoch += 1;
        self.host_hello = None;
        self.host_negotiated = None;
        // Host requests the session is still working on: their replies have
        // nowhere to go. Session requests to the host: fail them.
        self.to_session.clear();
        let waiting: Vec<u64> = self.to_host.drain().map(|(_, s)| s).collect();
        for pipe_seq in waiting {
            let body = Body::Error(ProtoError { code: error::Code::Internal as i32, message: "host disconnected".into() });
            self.reply_session(out, pipe_seq, body);
        }
    }

    fn on_host(&mut self, env: Envelope, out: &mut Vec<Output>) {
        let Some(body) = env.body else {
            // A body this build does not know (newer minor): ignored (docs/06).
            return;
        };
        if let Body::Hello(hello) = body {
            if env.reply_to == 0 {
                // A new host connection (or the host restarted): fresh seqs.
                self.drop_host_connection(out);
                self.host_seq = 0;
                let ours = self.local_hello();
                self.reply_host(out, env.seq, Body::Hello(ours));
            }
            self.accept_host_hello(hello, out);
            return;
        }
        if self.host_negotiated.is_none() {
            out.push(Output::Log(format!("host message before a valid Hello dropped (seq {})", env.seq)));
            return;
        }
        if env.reply_to != 0 {
            // A reply to one of the session's requests; anything else is dropped.
            if let Some(pipe_seq) = self.to_host.remove(&env.reply_to) {
                self.reply_session(out, pipe_seq, body);
            }
            return;
        }
        match body {
            Body::Ping(p) => self.reply_host(out, env.seq, Body::Pong(Pong { nonce: p.nonce })),
            Body::GetGuestInfo(_) => {
                let info = self.system.guest_info();
                self.reply_host(out, env.seq, Body::GuestInfo(info));
            }
            Body::UpdateTools(u) => {
                let reply = match validate_update_tools(&u) {
                    Err(why) => Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why }),
                    Ok(()) => match self.system.update_tools(&u.iso_volume_label, &u.version) {
                        Ok(()) => {
                            out.push(Output::Log(format!("tools update to {} started from volume {}", u.version, u.iso_volume_label)));
                            Body::Ack(Ack {})
                        }
                        Err(why) => {
                            out.push(Output::Log(format!("tools update to {} not started: {why}", u.version)));
                            Body::Error(ProtoError { code: error::Code::Internal as i32, message: why })
                        }
                    },
                };
                self.reply_host(out, env.seq, reply);
            }
            Body::TimeSync(t) => {
                let reply = match validate_time_sync(&t) {
                    Err(why) => Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why }),
                    Ok(()) => match self.system.set_time(t.unix_nanos) {
                        Ok(()) => Body::Ack(Ack {}),
                        Err(why) => Body::Error(ProtoError { code: error::Code::Internal as i32, message: why }),
                    },
                };
                self.reply_host(out, env.seq, reply);
            }
            Body::Shutdown(sd) => {
                let reply = match shutdown::Mode::try_from(sd.mode) {
                    Ok(shutdown::Mode::Hibernate) => Self::unsupported("Shutdown HIBERNATE"),
                    Ok(mode @ (shutdown::Mode::Shutdown | shutdown::Mode::Restart | shutdown::Mode::Logoff)) => {
                        match self.system.shutdown(mode) {
                            Ok(()) => {
                                out.push(Output::Log(format!("host asked for {}", mode.as_str_name())));
                                Body::Ack(Ack {})
                            }
                            Err(why) => Body::Error(ProtoError { code: error::Code::Internal as i32, message: why }),
                        }
                    }
                    _ => Body::Error(ProtoError { code: error::Code::Invalid as i32, message: format!("unknown shutdown mode {}", sd.mode) }),
                };
                self.reply_host(out, env.seq, reply);
            }
            Body::SetHostInfo(h) => {
                let reply = match validate_host_info(&h) {
                    Ok(()) => {
                        // Windows' sounds: the service's (machine-wide and
                        // every user), stored for the next start.
                        let sounds = match set_host_info::SystemSounds::try_from(h.system_sounds) {
                            Ok(set_host_info::SystemSounds::Off) => Some(false),
                            Ok(set_host_info::SystemSounds::On) => Some(true),
                            _ => None,
                        };
                        if let Some(on) = sounds {
                            out.extend(self.system.set_system_sounds(on, h.mute_toast_sounds).into_iter().map(Output::Log));
                        }
                        // The rest is applied by the session agent (theme is
                        // per user); kept for the next one if none is running.
                        self.host_info = Some(h);
                        self.send_host_info(out);
                        Body::Ack(Ack {})
                    }
                    Err(why) => Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why }),
                };
                self.reply_host(out, env.seq, reply);
            }
            Body::RunCommand(_) => self.reply_host(out, env.seq, Self::unsupported("RunCommand")),
            Body::WatchEvents(w) => {
                let negotiated = self.host_negotiated.as_ref().is_some_and(|n| n.capabilities.iter().any(|c| c == capability::EVENTS));
                if !negotiated {
                    self.reply_host(out, env.seq, Self::unsupported("WatchEvents without events.v1"));
                    return;
                }
                match crate::events::validate(&w) {
                    Err(why) => self.reply_host(out, env.seq, Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why })),
                    Ok(spec) => {
                        // A new watch replaces the old one (its reader stops).
                        self.events = None;
                        // Distinct from earlier watches of this connection.
                        self.events_serial += 1;
                        let epoch = self.events_serial;
                        match &spec {
                            Some(s) => out.push(Output::Log(format!(
                                "event log watch: {} level <= {}{}{}",
                                s.channels.join("+"),
                                s.min_level,
                                if s.own_log { ", agent log" } else { "" },
                                if s.since_boot { format!(", since boot (newest {})", s.backlog) } else { String::new() }
                            ))),
                            None => out.push(Output::Log("event log watch stopped".into())),
                        }
                        out.push(Output::WatchEvents { epoch, spec: spec.clone() });
                        if let Some(spec) = spec {
                            self.events = Some(EventsWatch { epoch, spec, pacer: crate::events::Pacer::new(std::time::Instant::now()) });
                        }
                        self.reply_host(out, env.seq, Body::Ack(Ack {}));
                    }
                }
            }
            Body::PrepareChannel(p) => {
                let negotiated = self.host_negotiated.as_ref().is_some_and(|n| n.capabilities.iter().any(|c| c == capability::CHANNEL));
                if !negotiated {
                    self.reply_host(out, env.seq, Self::unsupported("PrepareChannel without channel.v1"));
                } else if let Err(why) = validate_channel_name(&p.name) {
                    self.reply_host(out, env.seq, Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why }));
                } else if self.channel_jobs >= MAX_CHANNEL_JOBS {
                    let e = Body::Error(ProtoError { code: error::Code::Busy as i32, message: "too many channels being prepared".into() });
                    self.reply_host(out, env.seq, e);
                } else {
                    self.channel_jobs += 1;
                    out.push(Output::Log(format!("preparing channel {} (request {})", p.name, env.seq)));
                    out.push(Output::PrepareChannel { seq: env.seq, epoch: self.host_epoch, name: p.name });
                }
            }
            Body::MountGameDisk(m) => self.game_disk(env.seq, m.mount_at, |mount_at| GameDiskOp::Mount { serial: m.serial, mount_at }, out),
            Body::UnmountGameDisk(m) => self.game_disk(env.seq, m.mount_at, |mount_at| GameDiskOp::Unmount { serial: m.serial, mount_at }, out),
            Body::InstallDependency(d) => {
                let bad = validate_dependency_path(&d.path)
                    .and_then(|_| validate_dependency_command_line(&d.path, &d.command_line))
                    .err();
                if let Some(why) = bad {
                    self.reply_host(out, env.seq, Body::Error(ProtoError { code: error::Code::Invalid as i32, message: why }));
                } else {
                    // The path stands in for mount_at in the shared checks
                    // (capability, job count); it is validated above.
                    self.game_disk_checked(env.seq, GameDiskOp::InstallDependency { path: d.path, command_line: d.command_line }, out);
                }
            }
            body if is_session_request(&body) => self.forward_to_session(env.seq, body, out),
            // Pong, or a guest→host message sent the wrong way.
            _ => {}
        }
    }

    fn accept_host_hello(&mut self, hello: Hello, out: &mut Vec<Output>) {
        match handshake::negotiate(&self.local_hello(), &hello) {
            Ok(n) => {
                out.push(Output::Log(format!(
                    "host {} (protocol {}.{}), capabilities [{}]",
                    n.peer_build,
                    n.peer_major,
                    n.peer_minor,
                    n.capabilities.join(", ")
                )));
                self.host_negotiated = Some(n);
                self.host_hello = Some(hello);
                self.announce_host_to_session(out);
                // A new host learns the console session right away (the
                // offline first setup waits for a signed-in desktop).
                self.send_session_state(out);
            }
            Err(e) => {
                // Our Hello still went out, so the host sees the mismatch too
                // and can offer a tools update.
                out.push(Output::Log(format!("host Hello rejected: {e}")));
                self.host_negotiated = None;
                self.host_hello = None;
            }
        }
    }

    fn send_session_state(&mut self, out: &mut Vec<Output>) {
        if self.host_negotiated.is_none() {
            return;
        }
        if let Some(state) = self.session_state.clone() {
            let env = self.host_envelope(0, Body::SessionState(state));
            out.push(Output::Host(env));
        }
    }

    /// Sends the stored `SetHostInfo` to the session agent as a request of
    /// the service's own; its reply matches no host request and is dropped.
    fn send_host_info(&mut self, out: &mut Vec<Output>) {
        if !self.session_ready() {
            return;
        }
        if let Some(h) = self.host_info.clone() {
            let seq = self.next_session_seq();
            out.push(Output::Session(Envelope { seq, reply_to: 0, body: Some(Body::SetHostInfo(h)) }));
        }
    }

    fn forward_to_session(&mut self, host_seq: u64, body: Body, out: &mut Vec<Output>) {
        if !self.session_ready() {
            self.reply_host(out, host_seq, Self::unsupported("this request (no session agent is running)"));
            return;
        }
        if self.to_session.len() >= MAX_PENDING {
            let busy = Body::Error(ProtoError { code: error::Code::Busy as i32, message: "too many requests in flight".into() });
            self.reply_host(out, host_seq, busy);
            return;
        }
        let pipe_seq = self.next_session_seq();
        self.to_session.insert(pipe_seq, host_seq);
        out.push(Output::Session(Envelope { seq: pipe_seq, reply_to: 0, body: Some(body) }));
    }

    // MARK: session link

    fn next_session_seq(&mut self) -> u64 {
        self.session_seq += 1;
        self.session_seq
    }

    fn reply_session(&mut self, out: &mut Vec<Output>, request: u64, body: Body) {
        let seq = self.next_session_seq();
        out.push(Output::Session(Envelope { seq, reply_to: request, body: Some(body) }));
    }

    fn pipe_hello(&self) -> Hello {
        handshake::hello(Role::Host, &self.build, &session_capabilities())
    }

    fn announce_host_to_session(&mut self, out: &mut Vec<Output>) {
        if !self.session_ready() {
            return;
        }
        if let Some(hello) = self.host_hello.clone() {
            let seq = self.next_session_seq();
            out.push(Output::Session(Envelope { seq, reply_to: 0, body: Some(Body::Hello(hello)) }));
        }
    }

    fn drop_session(&mut self, out: &mut Vec<Output>, why: &str) {
        let was_ready = self.session_ready();
        if matches!(self.session, SessionLink::None) {
            return;
        }
        self.session = SessionLink::None;
        self.to_host.clear();
        let waiting: Vec<u64> = self.to_session.drain().map(|(_, h)| h).collect();
        for host_seq in waiting {
            let body = Body::Error(ProtoError { code: error::Code::Internal as i32, message: why.to_owned() });
            self.reply_host(out, host_seq, body);
        }
        out.push(Output::Log(why.to_owned()));
        if was_ready {
            self.set_advertised(base_capabilities(), out);
        }
    }

    /// Sends the host a fresh Hello when the advertised set changes.
    fn set_advertised(&mut self, mut caps: Vec<String>, out: &mut Vec<Output>) {
        caps.sort();
        caps.dedup();
        if caps == self.advertised {
            return;
        }
        self.advertised = caps;
        if self.host_negotiated.is_some() {
            let hello = self.local_hello();
            let env = self.host_envelope(0, Body::Hello(hello));
            out.push(Output::Host(env));
        }
    }

    fn on_session(&mut self, env: Envelope, out: &mut Vec<Output>) {
        match &self.session {
            SessionLink::None => {}
            SessionLink::AwaitingHello => match env.body {
                Some(Body::Hello(hello)) if env.reply_to == 0 => match handshake::negotiate(&self.pipe_hello(), &hello) {
                    Ok(n) if n.peer_major == handshake::PROTOCOL_MAJOR && n.peer_minor == handshake::PROTOCOL_MINOR => {
                        let caps = n.capabilities.clone();
                        out.push(Output::Log(format!("session agent {} ready, capabilities [{}]", n.peer_build, caps.join(", "))));
                        self.session = SessionLink::Ready;
                        let ours = self.pipe_hello();
                        self.reply_session(out, env.seq, Body::Hello(ours));
                        let mut all = base_capabilities();
                        all.extend(caps);
                        self.set_advertised(all, out);
                        self.announce_host_to_session(out);
                        self.send_host_info(out);
                    }
                    Ok(n) => out.push(Output::CloseSession(format!(
                        "session agent speaks {}.{}, the service {}.{}: install matching guest tools",
                        n.peer_major,
                        n.peer_minor,
                        handshake::PROTOCOL_MAJOR,
                        handshake::PROTOCOL_MINOR
                    ))),
                    Err(e) => out.push(Output::CloseSession(format!("session Hello rejected: {e}"))),
                },
                _ => out.push(Output::CloseSession("session agent must start with Hello".into())),
            },
            SessionLink::Ready => {
                let Some(body) = env.body else { return };
                if env.reply_to != 0 {
                    let Some(host_seq) = self.to_session.remove(&env.reply_to) else { return };
                    if is_session_reply(&body) {
                        self.reply_host(out, host_seq, body);
                    } else {
                        let bad = Body::Error(ProtoError { code: error::Code::Internal as i32, message: "bad reply from the session agent".into() });
                        self.reply_host(out, host_seq, bad);
                        out.push(Output::Log("session agent sent a non-reply message as a reply".into()));
                    }
                    return;
                }
                if self.host_negotiated.is_none() {
                    // No host: events are lost, the agent resends its state on
                    // the next host Hello. Requests fail now.
                    if is_session_host_request(&body) {
                        let e = Body::Error(ProtoError { code: error::Code::Unsupported as i32, message: "host not connected".into() });
                        self.reply_session(out, env.seq, e);
                    }
                    return;
                }
                if is_session_host_request(&body) {
                    if self.to_host.len() >= MAX_PENDING {
                        let e = Body::Error(ProtoError { code: error::Code::Busy as i32, message: "too many requests in flight".into() });
                        self.reply_session(out, env.seq, e);
                        return;
                    }
                    let host_env = self.host_envelope(0, body);
                    self.to_host.insert(host_env.seq, env.seq);
                    out.push(Output::Host(host_env));
                } else if is_session_event(&body) {
                    let host_env = self.host_envelope(0, body);
                    out.push(Output::Host(host_env));
                } else {
                    out.push(Output::Log(format!("session agent message not allowed: {}", body_name(&body))));
                }
            }
        }
    }
}

/// What the service itself implements: core and the system family
/// (GuestInfo, UpdateTools, TimeSync, Shutdown, SetHostInfo, SessionState).
fn base_capabilities() -> Vec<String> {
    let mut caps = vec![
        capability::CORE.to_owned(),
        capability::SYSTEM.to_owned(),
        capability::CHANNEL.to_owned(),
        capability::GAME_DISK.to_owned(),
        capability::EVENTS.to_owned(),
    ];
    caps.sort();
    caps
}

/// Capabilities the session agent may claim. Others are not forwarded.
fn session_capabilities() -> Vec<&'static str> {
    vec![capability::WINDOWS, capability::APPS, capability::CLIPBOARD, capability::DRAG_DROP, capability::ATLAS, capability::NOTIFICATIONS, capability::PROCESS, capability::SHELL]
}

/// Host requests the session agent answers.
fn is_session_request(body: &Body) -> bool {
    matches!(
        body,
        Body::PointerFocus(_)
            | Body::Activate(_)
            | Body::Deactivate(_)
            | Body::SetWindowRect(_)
            | Body::WindowCommand(_)
            | Body::HitTest(_)
            | Body::SetAtlas(_)
            | Body::SetPointerHidden(_)
            | Body::ListApps(_)
            | Body::GetIcon(_)
            | Body::Launch(_)
            | Body::TrayInvoke(_)
            | Body::WatchNotifications(_)
            | Body::ActivateNotification(_)
            | Body::DismissNotification(_)
            | Body::LaunchProcess(_)
            | Body::TerminateProcess(_)
            | Body::ProcessInput(_)
            | Body::AdoptProcess(_)
            | Body::ClipboardOffer(_)
            | Body::ClipboardRequest(_)
            | Body::ClipboardData(_)
            | Body::DragEnter(_)
            | Body::DragMove(_)
            | Body::DragLeave(_)
            | Body::Drop(_)
    )
}

/// What the session agent may send as a reply to a forwarded request.
fn is_session_reply(body: &Body) -> bool {
    matches!(
        body,
        Body::Ack(_)
            | Body::Error(_)
            | Body::HitTestResult(_)
            | Body::AppList(_)
            | Body::BulkOffer(_)
            | Body::Activated(_)
            | Body::IconImage(_)
            | Body::NotificationList(_)
            | Body::ProcessStarted(_)
    )
}

/// Session → host events.
fn is_session_event(body: &Body) -> bool {
    matches!(
        body,
        Body::WindowSnapshot(_)
            | Body::WindowAdded(_)
            | Body::WindowUpdated(_)
            | Body::WindowRemoved(_)
            | Body::AtlasFrame(_)
            | Body::ForegroundChanged(_)
            | Body::CursorState(_)
            | Body::CursorShape(_)
            | Body::FullscreenState(_)
            | Body::AppsChanged(_)
            | Body::Notification(_)
            | Body::NotificationRemoved(_)
            | Body::ProcessOutput(_)
            | Body::ProcessExited(_)
            | Body::TrayItems(_)
            | Body::ClipboardOffer(_)
            | Body::DragStart(_)
    )
}

/// Session → host requests (the host replies).
fn is_session_host_request(body: &Body) -> bool {
    matches!(body, Body::OpenOnHost(_) | Body::ClipboardRequest(_))
}

fn body_name(body: &Body) -> &'static str {
    match body {
        Body::Hello(_) => "Hello",
        Body::Ping(_) => "Ping",
        Body::Pong(_) => "Pong",
        Body::SessionState(_) => "SessionState",
        Body::GuestInfo(_) => "GuestInfo",
        _ => "message",
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proto::v1::{Ack, Appearance, GetGuestInfo, GuestEvents, ListApps, OpenOnHost, Ping, Shutdown, WatchEvents, WindowSnapshot};

    fn info() -> GuestInfo {
        GuestInfo { os_build: "10.0.26300.1".into(), agent_version: "test".into(), ..Default::default() }
    }

    fn router() -> Router {
        Router::new("seemless-agent-svc test", info)
    }

    fn host_hello() -> Hello {
        handshake::hello(Role::Host, "host", &[capability::CORE, capability::WINDOWS, capability::APPS])
    }

    fn session_hello(caps: &[&str]) -> Hello {
        handshake::hello(Role::GuestService, "seemless-agent test", caps)
    }

    fn env(seq: u64, reply_to: u64, body: Body) -> Envelope {
        Envelope { seq, reply_to, body: Some(body) }
    }

    fn to_host(out: &[Output]) -> Vec<&Envelope> {
        out.iter().filter_map(|o| if let Output::Host(e) = o { Some(e) } else { None }).collect()
    }

    fn to_session(out: &[Output]) -> Vec<&Envelope> {
        out.iter().filter_map(|o| if let Output::Session(e) = o { Some(e) } else { None }).collect()
    }

    fn connected() -> Router {
        let mut r = router();
        r.start();
        r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        r
    }

    fn with_session(caps: &[&str]) -> Router {
        let mut r = connected();
        r.handle(Input::SessionConnected);
        r.handle(Input::Session(env(1, 0, Body::Hello(session_hello(caps)))));
        r
    }

    #[test]
    fn answers_host_hello_and_negotiates() {
        let mut r = router();
        let start = r.start();
        let first = to_host(&start);
        assert_eq!((first[0].seq, first[0].reply_to), (1, 0));
        let out = r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        let h = to_host(&out);
        assert_eq!(h.len(), 1);
        // New host connection: our seqs start again at 1.
        assert_eq!((h[0].seq, h[0].reply_to), (1, 1));
        let Some(Body::Hello(ours)) = &h[0].body else { panic!() };
        assert_eq!(ours.role, Role::GuestService as i32);
        assert_eq!(ours.capabilities, ["channel.v1", "core.v1", "events.v1", "gamedisk.v1", "system.v1"]);
        assert_eq!(r.host().unwrap().capabilities, ["core.v1"]);
    }

    #[test]
    fn hello_reply_is_not_answered() {
        let mut r = router();
        r.start();
        let out = r.handle(Input::Host(env(1, 1, Body::Hello(host_hello()))));
        assert!(to_host(&out).is_empty());
        assert!(r.host().is_some());
    }

    #[test]
    fn pings_and_guest_info() {
        let mut r = connected();
        let out = r.handle(Input::Host(env(2, 0, Body::Ping(Ping { nonce: 42 }))));
        assert_eq!(to_host(&out)[0].body, Some(Body::Pong(Pong { nonce: 42 })));
        assert_eq!(to_host(&out)[0].reply_to, 2);
        let out = r.handle(Input::Host(env(3, 0, Body::GetGuestInfo(GetGuestInfo {}))));
        assert_eq!(to_host(&out)[0].body, Some(Body::GuestInfo(info())));
        assert_eq!(to_host(&out)[0].reply_to, 3);
    }

    #[test]
    fn nothing_before_hello_and_bad_hello_still_answered() {
        let mut r = router();
        r.start();
        assert!(to_host(&r.handle(Input::Host(env(1, 0, Body::Ping(Ping { nonce: 1 }))))).is_empty());
        let mut bad = host_hello();
        bad.protocol_major = 9;
        let out = r.handle(Input::Host(env(2, 0, Body::Hello(bad))));
        assert_eq!(to_host(&out).len(), 1, "our Hello goes out so the host sees the mismatch");
        assert!(r.host().is_none());
        assert!(to_host(&r.handle(Input::Host(env(3, 0, Body::GetGuestInfo(GetGuestInfo {}))))).is_empty());
    }

    #[test]
    fn run_command_is_unsupported_for_now() {
        let mut r = connected();
        let out = r.handle(Input::Host(env(5, 0, Body::RunCommand(Default::default()))));
        let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!() };
        assert_eq!(e.code, error::Code::Unsupported as i32);
        assert_eq!(to_host(&out)[0].reply_to, 5);
    }

    #[derive(Default, Clone)]
    struct Calls(std::sync::Arc<std::sync::Mutex<Vec<String>>>);
    impl System for Calls {
        fn guest_info(&self) -> GuestInfo {
            info()
        }
        fn set_time(&mut self, unix_nanos: i64) -> Result<(), String> {
            self.0.lock().unwrap().push(format!("time {unix_nanos}"));
            Ok(())
        }
        fn shutdown(&mut self, mode: shutdown::Mode) -> Result<(), String> {
            self.0.lock().unwrap().push(format!("shutdown {}", mode.as_str_name()));
            Ok(())
        }
        fn set_system_sounds(&mut self, on: bool, mute_toasts: bool) -> Vec<String> {
            self.0.lock().unwrap().push(if mute_toasts { format!("sounds {on} toasts muted") } else { format!("sounds {on}") });
            vec![format!("sounds set {on}")]
        }
    }

    #[test]
    fn host_info_system_sounds_reach_the_system() {
        use proto::v1::set_host_info::SystemSounds;
        let (mut r, calls) = with_calls();
        // Unspecified (an older host): nothing.
        r.handle(Input::Host(env(2, 0, Body::SetHostInfo(SetHostInfo::default()))));
        assert!(calls.0.lock().unwrap().is_empty());
        let out = r.handle(Input::Host(env(3, 0, Body::SetHostInfo(SetHostInfo { system_sounds: SystemSounds::Off as i32, ..Default::default() }))));
        assert!(matches!(to_host(&out)[0].body, Some(Body::Ack(_))));
        assert!(out.iter().any(|o| matches!(o, Output::Log(l) if l == "sounds set false")));
        r.handle(Input::Host(env(4, 0, Body::SetHostInfo(SetHostInfo { system_sounds: SystemSounds::On as i32, mute_toast_sounds: true, ..Default::default() }))));
        assert_eq!(*calls.0.lock().unwrap(), vec!["sounds false".to_string(), "sounds true toasts muted".to_string()]);
        // An unknown value is refused and not applied.
        let out = r.handle(Input::Host(env(5, 0, Body::SetHostInfo(SetHostInfo { system_sounds: 9, ..Default::default() }))));
        assert_eq!(error_code(&out), Some(error::Code::Invalid as i32));
        assert_eq!(calls.0.lock().unwrap().len(), 2);
    }

    fn with_calls() -> (Router, Calls) {
        let calls = Calls::default();
        let mut r = Router::new("svc test", calls.clone());
        r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        (r, calls)
    }

    fn error_code(out: &[Output]) -> Option<i32> {
        match &to_host(out).last()?.body {
            Some(Body::Error(e)) => Some(e.code),
            _ => None,
        }
    }

    #[test]
    fn advertises_the_system_family() {
        let mut r = router();
        let out = r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        let Some(Body::Hello(h)) = &to_host(&out)[0].body else { panic!() };
        assert_eq!(h.capabilities, vec!["channel.v1".to_owned(), "core.v1".to_owned(), "events.v1".to_owned(), "gamedisk.v1".to_owned(), "system.v1".to_owned()]);
    }

    fn events_host() -> Router {
        let mut r = router();
        let hello = handshake::hello(Role::Host, "host", &[capability::CORE, capability::EVENTS]);
        r.handle(Input::Host(env(1, 0, Body::Hello(hello))));
        r
    }

    fn watch_outputs(out: &[Output]) -> Vec<(u64, Option<crate::events::Spec>)> {
        out.iter().filter_map(|o| if let Output::WatchEvents { epoch, spec } = o { Some((*epoch, spec.clone())) } else { None }).collect()
    }

    fn raw_event(id: u64, level: u8) -> crate::events::RawEvent {
        crate::events::RawEvent { record_id: id, channel: "System".into(), provider: "P".into(), event_id: 1, level, time_unix_ms: 0, message: "m".into(), backlog: false }
    }

    #[test]
    fn event_watch_starts_filters_and_stops() {
        let mut r = events_host();
        let w = WatchEvents { watch: true, min_level: proto::v1::EventLevel::Warning as i32, channels: vec![], since_boot: true, backlog: 0 };
        let out = r.handle(Input::Host(env(2, 0, Body::WatchEvents(w))));
        let started = watch_outputs(&out);
        assert_eq!(started.len(), 1);
        let (epoch, spec) = started[0].clone();
        assert_eq!(spec.unwrap().min_level, 3);
        assert!(matches!(to_host(&out).last().unwrap().body, Some(Body::Ack(_))));
        // Events of this watch go out, too verbose ones are dropped.
        let out = r.handle(Input::GuestEvents { epoch, events: vec![raw_event(1, 2), raw_event(2, 4), raw_event(3, 0)], backlog_done: true });
        let sent: Vec<&GuestEvents> = to_host(&out).iter().filter_map(|e| if let Some(Body::GuestEvents(g)) = &e.body { Some(g) } else { None }).collect();
        assert_eq!(sent.len(), 1);
        assert_eq!(sent[0].events.iter().map(|e| e.record_id).collect::<Vec<_>>(), vec![1]);
        assert!(sent[0].backlog_done);
        // An old watch's events are ignored.
        assert!(to_host(&r.handle(Input::GuestEvents { epoch: epoch + 9, events: vec![raw_event(4, 1)], backlog_done: false })).is_empty());
        // A new host connection stops the reader.
        let out = r.handle(Input::HostReset);
        assert_eq!(watch_outputs(&out), vec![(epoch, None)]);
    }

    #[test]
    fn event_watch_needs_the_capability_and_valid_channels() {
        let mut r = router();
        r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        let w = WatchEvents { watch: true, ..Default::default() };
        let out = r.handle(Input::Host(env(2, 0, Body::WatchEvents(w))));
        assert!(matches!(&to_host(&out)[0].body, Some(Body::Error(e)) if e.code == error::Code::Unsupported as i32));
        let mut r = events_host();
        let w = WatchEvents { watch: true, channels: vec!["Security".into()], ..Default::default() };
        let out = r.handle(Input::Host(env(2, 0, Body::WatchEvents(w))));
        assert!(matches!(&to_host(&out)[0].body, Some(Body::Error(e)) if e.code == error::Code::Invalid as i32));
        assert!(watch_outputs(&out).is_empty());
    }

    #[test]
    fn own_log_lines_become_events() {
        let mut r = events_host();
        let w = WatchEvents { watch: true, channels: vec!["Seemless".into()], ..Default::default() };
        let out = r.handle(Input::Host(env(2, 0, Body::WatchEvents(w))));
        // The watch's own "event log watch" line comes back as an event.
        let g: Vec<&GuestEvents> = to_host(&out).iter().filter_map(|e| if let Some(Body::GuestEvents(g)) = &e.body { Some(g) } else { None }).collect();
        assert_eq!(g.len(), 1);
        assert_eq!(g[0].events[0].channel, "Seemless");
        assert!(g[0].events[0].message.starts_with("event log watch"));
    }

    #[test]
    fn time_sync_is_range_checked() {
        let (mut r, calls) = with_calls();
        for bad in [0, -1, MIN_TIME_NANOS - 1, MAX_TIME_NANOS + 1, i64::MAX] {
            let out = r.handle(Input::Host(env(2, 0, Body::TimeSync(TimeSync { unix_nanos: bad }))));
            assert_eq!(error_code(&out), Some(error::Code::Invalid as i32), "{bad}");
        }
        let now = 1_795_000_000 * 1_000_000_000;
        let out = r.handle(Input::Host(env(3, 0, Body::TimeSync(TimeSync { unix_nanos: now }))));
        assert!(matches!(to_host(&out)[0].body, Some(Body::Ack(_))));
        assert_eq!(calls.0.lock().unwrap().as_slice(), &[format!("time {now}")]);
        // A machine that cannot set the clock says so.
        let mut plain = connected();
        let out = plain.handle(Input::Host(env(4, 0, Body::TimeSync(TimeSync { unix_nanos: now }))));
        assert_eq!(error_code(&out), Some(error::Code::Internal as i32));
    }

    #[test]
    fn shutdown_modes() {
        let (mut r, calls) = with_calls();
        let sd = |m: shutdown::Mode| Body::Shutdown(Shutdown { mode: m as i32 });
        for (seq, m) in [(2, shutdown::Mode::Shutdown), (3, shutdown::Mode::Restart), (4, shutdown::Mode::Logoff)] {
            let out = r.handle(Input::Host(env(seq, 0, sd(m))));
            assert!(matches!(to_host(&out)[0].body, Some(Body::Ack(_))));
        }
        let out = r.handle(Input::Host(env(5, 0, sd(shutdown::Mode::Hibernate))));
        assert_eq!(error_code(&out), Some(error::Code::Unsupported as i32));
        for bad in [0, 99, -3] {
            let out = r.handle(Input::Host(env(6, 0, Body::Shutdown(Shutdown { mode: bad }))));
            assert_eq!(error_code(&out), Some(error::Code::Invalid as i32), "{bad}");
        }
        assert_eq!(calls.0.lock().unwrap().as_slice(), &["shutdown MODE_SHUTDOWN", "shutdown MODE_RESTART", "shutdown MODE_LOGOFF"]);
    }

    #[test]
    fn host_info_is_kept_and_replayed_to_each_session_agent() {
        let mut r = connected();
        let info = SetHostInfo { appearance: Appearance::Dark as i32, scale: 2.0, ..Default::default() };
        // No session agent: acked and kept.
        let out = r.handle(Input::Host(env(2, 0, Body::SetHostInfo(info.clone()))));
        assert!(matches!(to_host(&out)[0].body, Some(Body::Ack(_))));
        assert!(to_session(&out).is_empty());
        // A session agent connects: it gets the stored info after the handshake.
        r.handle(Input::SessionConnected);
        let out = r.handle(Input::Session(env(1, 0, Body::Hello(session_hello(&[])))));
        assert!(to_session(&out).iter().any(|e| e.body == Some(Body::SetHostInfo(info.clone())) && e.reply_to == 0));
        // Its reply matches no host request and is dropped.
        let sent = to_session(&out).iter().find(|e| matches!(e.body, Some(Body::SetHostInfo(_)))).unwrap().seq;
        let out = r.handle(Input::Session(env(2, sent, Body::Ack(Ack {}))));
        assert!(to_host(&out).is_empty());
        // A new SetHostInfo goes straight to the running agent.
        let light = SetHostInfo { appearance: Appearance::Light as i32, ..Default::default() };
        let out = r.handle(Input::Host(env(3, 0, Body::SetHostInfo(light.clone()))));
        assert!(to_session(&out).iter().any(|e| e.body == Some(Body::SetHostInfo(light.clone()))));
        // Bad input is refused.
        for bad in [
            SetHostInfo { locale: "x".repeat(129), ..Default::default() },
            SetHostInfo { timezone: "Europe/\nBerlin".into(), ..Default::default() },
            SetHostInfo { scale: 100.0, ..Default::default() },
            SetHostInfo { displays: vec![Default::default(); 17], ..Default::default() },
        ] {
            let out = r.handle(Input::Host(env(4, 0, Body::SetHostInfo(bad))));
            assert_eq!(error_code(&out), Some(error::Code::Invalid as i32));
        }
    }

    #[test]
    fn session_state_reaches_each_host_and_changes_are_sent_once() {
        let mut r = router();
        let state = SessionState { logged_on: true, locked: false, user: "Seemless".into(), ..Default::default() };
        // Before any host: kept, nothing sent.
        let out = r.handle(Input::SessionState(state.clone()));
        assert!(to_host(&out).is_empty());
        // A host says Hello: our Hello reply, then the current state.
        let out = r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        let sent = to_host(&out);
        assert!(matches!(sent[0].body, Some(Body::Hello(_))));
        assert_eq!(sent[1].body, Some(Body::SessionState(state.clone())));
        assert_eq!(sent[1].reply_to, 0);
        // Same state again: nothing. A change: one event.
        assert!(to_host(&r.handle(Input::SessionState(state.clone()))).is_empty());
        let locked = SessionState { locked: true, ..state };
        let out = r.handle(Input::SessionState(locked.clone()));
        assert_eq!(to_host(&out)[0].body, Some(Body::SessionState(locked.clone())));
        // A UAC prompt on the secure desktop, then it moves: each is sent.
        let uac = SessionState { secure_desktop: true, secure_prompt: Some(proto::v1::Rect { x: 660, y: 290, width: 600, height: 500 }), ..locked };
        assert_eq!(to_host(&r.handle(Input::SessionState(uac.clone())))[0].body, Some(Body::SessionState(uac.clone())));
        let moved = SessionState { secure_prompt: Some(proto::v1::Rect { x: 600, y: 290, width: 600, height: 500 }), ..uac };
        assert_eq!(to_host(&r.handle(Input::SessionState(moved.clone())))[0].body, Some(Body::SessionState(moved)));
    }

    struct Updater(std::sync::Arc<std::sync::Mutex<Vec<(String, String)>>>, Result<(), String>);
    impl System for Updater {
        fn guest_info(&self) -> GuestInfo {
            info()
        }
        fn update_tools(&mut self, label: &str, version: &str) -> Result<(), String> {
            self.0.lock().unwrap().push((label.into(), version.into()));
            self.1.clone()
        }
    }

    #[test]
    fn dependency_installers_are_exe_msi_or_batch_on_c() {
        assert!(validate_dependency_path(r"C:\FineWine\steam\games\620\_CommonRedist\vcredist\2019\VC_redist.x64.exe").is_ok());
        assert!(validate_dependency_path(r"C:\G\x\dotNetFx40_Full_x86_x64.MSI").is_ok());
        // Rainbow Six Siege's Easy Anti-Cheat entry
        assert!(validate_dependency_path(r"C:\FineWine\steam\games\359550\EasyAntiCheat\install.bat").is_ok());
        assert!(validate_dependency_path(r"C:\G\x\setup.CMD").is_ok());
        for bad in [
            r"C:\G\x\..\..\Windows\System32\cmd.exe", r"D:\x\a.exe", r"C:\G\x\a.ps1", r"C:\G\.\a.exe", r"\\srv\s\a.exe",
            r"C:\G\a*.exe", r"C:\G\\a.exe", r"C:\G\%TEMP%\a.bat", r"C:\G\a!b\a.cmd", r"C:\G\a^b.bat",
        ] {
            assert!(validate_dependency_path(bad).is_err(), "{bad:?} accepted");
        }
        // % in an .exe path is only a file name character
        assert!(validate_dependency_path(r"C:\G\100%\a.exe").is_ok());
    }

    #[test]
    fn batch_installer_arguments_have_no_cmd_metacharacters() {
        let bat = r"C:\G\EasyAntiCheat\install.bat";
        assert!(validate_dependency_command_line(bat, "").is_ok());
        assert!(validate_dependency_command_line(bat, "/S verify-and-install prod-carnation").is_ok());
        for bad in ["a & calc", "a|b", "> x", "%PATH%", "!x!", "^", "(a)", "\"q\"", "a\nb"] {
            assert!(validate_dependency_command_line(bat, bad).is_err(), "{bad:?} accepted");
        }
        // an .exe gets its command line as is
        assert!(validate_dependency_command_line(r"C:\G\setup.exe", "/q \"a b\" & x").is_ok());
        assert!(validate_dependency_command_line(r"C:\G\setup.exe", &"a".repeat(MAX_DEPENDENCY_ARGS + 1)).is_err());
    }

    #[test]
    fn mount_folders_stay_out_of_windows_folders() {
        assert_eq!(validate_mount_at(r"C:\FineWine\steam\games\620").unwrap(), r"C:\FineWine\steam\games\620");
        assert_eq!(validate_mount_at(r"c:\Games\x\").unwrap(), r"c:\Games\x");
        for bad in [
            r"C:\", r"C:\Games", r"D:\Games\x", r"\\server\share\x", r"\\?\C:\a\b", r"C:\a\..\Windows\x", r"C:\a\.\b",
            r"C:\Windows\Temp", r"C:\windows\system32\x", r"C:\Program Files\x", r"C:\Program Files (x86)\x",
            r"C:\ProgramData\x", r"C:\Users\bob\AppData\Roaming", r"C:\a\b:c", r"C:\a\b.", r"C:\a\b ", r"C:\a\\b",
            r"C:\a\b*", r"C:/a/b", "C:\\a\\b\u{1}",
        ] {
            assert!(validate_mount_at(bad).is_err(), "{bad:?} accepted");
        }
        assert!(validate_mount_at(&format!(r"C:\a\{}", "x".repeat(200))).is_err());
    }

    #[test]
    fn channel_names_map_only_to_channel_ports() {
        assert_eq!(channel_port_path("steam").unwrap(), r"\\.\Global\app.seemless.chan.steam");
        assert_eq!(channel_port_path("a-9").unwrap(), r"\\.\Global\app.seemless.chan.a-9");
        let x32 = "x".repeat(32);
        assert!(channel_port_path(&x32).is_ok());
        for bad in ["", "Steam", "agent.0", "..\\..\\app.seemless.agent.0", "../agent", "a/b", "a\\b", "a.b", "a:b", "a b",
                    "a\0b", "ä", "x\u{202e}", &"x".repeat(33)] {
            assert!(channel_port_path(bad).is_err(), "{bad:?} accepted");
        }
        // Whatever is accepted is a channel port, never one of the agent's.
        for ok in ["agent", "bulk", "0", "-", "agent-0"] {
            let p = channel_port_path(ok).unwrap();
            assert!(p.starts_with(r"\\.\Global\app.seemless.chan."), "{p}");
            assert_eq!(p.matches('\\').count(), 4, "{p}");
            assert!(!p.contains("app.seemless.agent.") && !p.contains("app.seemless.bulk."), "{p}");
        }
    }

    #[test]
    fn prepare_channel_is_checked_then_run_and_answered_on_the_same_connection() {
        use proto::v1::PrepareChannel;
        let prep = |n: &str| Body::PrepareChannel(PrepareChannel { name: n.into() });
        // A host that did not ask for channel.v1 is refused.
        let mut r = router();
        r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        let out = r.handle(Input::Host(env(2, 0, prep("steam"))));
        let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!("{out:?}") };
        assert_eq!(e.code, error::Code::Unsupported as i32);

        let mut r = router();
        let hello = handshake::hello(Role::Host, "host", &[capability::CORE, capability::CHANNEL]);
        r.handle(Input::Host(env(1, 0, Body::Hello(hello.clone()))));
        for (seq, bad) in [(2, ""), (3, "Steam"), (4, "a.b"), (5, "../x"), (6, &"x".repeat(33))] {
            let out = r.handle(Input::Host(env(seq, 0, prep(bad))));
            let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!("{bad:?} accepted") };
            assert_eq!(e.code, error::Code::Invalid as i32, "{bad:?}");
            assert!(!out.iter().any(|o| matches!(o, Output::PrepareChannel { .. })));
        }
        // Valid: handed to a worker, nothing sent yet.
        let out = r.handle(Input::Host(env(10, 0, prep("steam"))));
        assert!(to_host(&out).is_empty());
        let Some(Output::PrepareChannel { seq, epoch, name }) = out.iter().find(|o| matches!(o, Output::PrepareChannel { .. })) else { panic!() };
        assert_eq!((*seq, name.as_str()), (10, "steam"));
        let out = r.handle(Input::ChannelPrepared { seq: 10, epoch: *epoch, result: Ok(()) });
        let h = to_host(&out);
        assert_eq!((h[0].reply_to, h[0].body.clone()), (10, Some(Body::Ack(Ack {}))));

        // At most MAX_CHANNEL_JOBS at once.
        let mut epochs = Vec::new();
        for i in 0..MAX_CHANNEL_JOBS as u64 {
            let out = r.handle(Input::Host(env(20 + i, 0, prep("files"))));
            if let Some(Output::PrepareChannel { epoch, .. }) = out.iter().find(|o| matches!(o, Output::PrepareChannel { .. })) { epochs.push(*epoch) }
        }
        let out = r.handle(Input::Host(env(30, 0, prep("files"))));
        let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!() };
        assert_eq!(e.code, error::Code::Busy as i32);

        // The host reconnects: an old job's result goes nowhere.
        r.handle(Input::HostReset);
        r.handle(Input::Host(env(1, 0, Body::Hello(hello))));
        let out = r.handle(Input::ChannelPrepared { seq: 20, epoch: epochs[0], result: Err("late".into()) });
        assert!(to_host(&out).is_empty(), "{out:?}");
    }

    fn update(label: &str, version: &str) -> Body {
        Body::UpdateTools(UpdateTools { iso_volume_label: label.into(), version: version.into() })
    }

    #[test]
    fn update_tools_is_validated_then_started() {
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut r = Router::new("svc test", Updater(calls.clone(), Ok(())));
        r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        for (seq, label, version) in [(2, "", "1"), (3, "SEEMLESS TOOLS", "1"), (4, "X:\\..", "1"), (5, "SEEMLESS_TOOLS", ""),
                                      (6, "SEEMLESS_TOOLS", "1\n2"), (7, &"L".repeat(33), "1"), (8, "SEEMLESS_TOOLS", &"9".repeat(65))] {
            let out = r.handle(Input::Host(env(seq, 0, update(label, version))));
            let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!("{label:?} {version:?} accepted") };
            assert_eq!(e.code, error::Code::Invalid as i32);
        }
        assert!(calls.lock().unwrap().is_empty(), "nothing invalid reaches the system");
        let out = r.handle(Input::Host(env(9, 0, update("SEEMLESS_TOOLS", "0.0.2 (abc)"))));
        assert!(matches!(to_host(&out)[0].body, Some(Body::Ack(_))));
        assert_eq!(to_host(&out)[0].reply_to, 9);
        assert_eq!(calls.lock().unwrap().as_slice(), &[("SEEMLESS_TOOLS".to_owned(), "0.0.2 (abc)".to_owned())]);
    }

    #[test]
    fn update_tools_failure_is_reported() {
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let mut r = Router::new("svc test", Updater(calls, Err("no volume labelled SEEMLESS_TOOLS".into())));
        r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        let out = r.handle(Input::Host(env(2, 0, update("SEEMLESS_TOOLS", "1"))));
        let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!() };
        assert_eq!(e.code, error::Code::Internal as i32);
        assert!(e.message.contains("no volume"));
        // The default System (a closure) has no updater.
        let mut r = connected();
        let out = r.handle(Input::Host(env(3, 0, update("SEEMLESS_TOOLS", "1"))));
        assert!(matches!(&to_host(&out)[0].body, Some(Body::Error(e)) if e.code == error::Code::Internal as i32));
    }

    #[test]
    fn unknown_bodies_are_ignored() {
        let mut r = connected();
        let out = r.handle(Input::Host(Envelope { seq: 9, reply_to: 0, body: None }));
        assert!(out.is_empty());
    }

    #[test]
    fn session_requests_without_a_session_are_unsupported() {
        let mut r = connected();
        let out = r.handle(Input::Host(env(4, 0, Body::ListApps(ListApps {}))));
        let Some(Body::Error(e)) = &to_host(&out)[0].body else { panic!() };
        assert_eq!(e.code, error::Code::Unsupported as i32);
    }

    #[test]
    fn session_handshake_rehellos_the_host_and_announces_it() {
        let mut r = connected();
        assert!(r.handle(Input::SessionConnected).is_empty());
        let out = r.handle(Input::Session(env(1, 0, Body::Hello(session_hello(&[capability::WINDOWS, "bogus.v1"])))));
        let s = to_session(&out);
        // Our pipe Hello (a reply), then the host's Hello.
        assert_eq!(s[0].reply_to, 1);
        let Some(Body::Hello(pipe)) = &s[0].body else { panic!() };
        assert_eq!(pipe.role, Role::Host as i32);
        assert_eq!(s[1].body, Some(Body::Hello(host_hello())));
        // The host gets a fresh Hello with the session's capabilities.
        let h = to_host(&out);
        assert_eq!(h.len(), 1);
        assert_eq!(h[0].reply_to, 0);
        let Some(Body::Hello(again)) = &h[0].body else { panic!() };
        assert_eq!(again.capabilities, ["channel.v1", "core.v1", "events.v1", "gamedisk.v1", "system.v1", "windows.v1"]);
    }

    #[test]
    fn session_must_start_with_a_valid_hello() {
        let mut r = connected();
        r.handle(Input::SessionConnected);
        let out = r.handle(Input::Session(env(1, 0, Body::Ping(Ping { nonce: 1 }))));
        assert!(matches!(out[0], Output::CloseSession(_)));
        r.handle(Input::SessionConnected);
        let out = r.handle(Input::Session(env(1, 0, Body::Hello(handshake::hello(Role::Host, "x", &[])))));
        assert!(matches!(out[0], Output::CloseSession(_)));
        r.handle(Input::SessionConnected);
        let mut newer = session_hello(&[]);
        newer.protocol_minor = 1;
        let out = r.handle(Input::Session(env(1, 0, Body::Hello(newer))));
        assert!(matches!(out[0], Output::CloseSession(_)), "service and session agent ship together");
    }

    #[test]
    fn forwards_requests_and_maps_replies() {
        let mut r = with_session(&[capability::APPS]);
        let out = r.handle(Input::Host(env(7, 0, Body::ListApps(ListApps {}))));
        let fwd = to_session(&out)[0].clone();
        assert_eq!(fwd.reply_to, 0);
        assert_eq!(fwd.body, Some(Body::ListApps(ListApps {})));
        let out = r.handle(Input::Session(env(5, fwd.seq, Body::AppList(Default::default()))));
        let h = to_host(&out);
        assert_eq!(h[0].reply_to, 7);
        assert_eq!(h[0].body, Some(Body::AppList(Default::default())));
        // A second reply to the same request is dropped.
        assert!(r.handle(Input::Session(env(6, fwd.seq, Body::Ack(Ack {})))).is_empty());
    }

    #[test]
    fn set_pointer_hidden_reaches_the_session_agent() {
        use proto::v1::SetPointerHidden;
        let mut r = with_session(&[capability::WINDOWS]);
        let body = Body::SetPointerHidden(SetPointerHidden { hidden: true });
        let out = r.handle(Input::Host(env(4, 0, body.clone())));
        let fwd = to_session(&out)[0].clone();
        assert_eq!(fwd.body, Some(body));
        let out = r.handle(Input::Session(env(2, fwd.seq, Body::Ack(Ack {}))));
        assert_eq!(to_host(&out)[0].reply_to, 4);
    }

    #[test]
    fn clipboard_data_reaches_the_session_agent() {
        use proto::v1::{ClipboardData, ClipboardItem};
        let mut r = with_session(&[capability::CLIPBOARD]);
        let data = Body::ClipboardData(ClipboardData { serial: 1, items: vec![ClipboardItem { format: 1, data: b"hi".to_vec() }] });
        let out = r.handle(Input::Host(env(9, 0, data.clone())));
        let fwd = to_session(&out)[0].clone();
        assert_eq!(fwd.body, Some(data));
        let out = r.handle(Input::Session(env(4, fwd.seq, Body::Ack(Ack {}))));
        assert_eq!(to_host(&out)[0].reply_to, 9);
        // The session agent may not push clipboard data at the host (WP4.5b decides how).
        let out = r.handle(Input::Session(env(5, 0, Body::ClipboardData(ClipboardData::default()))));
        assert!(to_host(&out).is_empty());
    }

    #[test]
    fn notifications_pass_both_ways() {
        use proto::v1::{ActivateNotification, Notification, NotificationList, NotificationRemoved, WatchNotifications};
        let mut r = with_session(&[capability::NOTIFICATIONS]);
        let out = r.handle(Input::Host(env(3, 0, Body::Hello(host_hello()))));
        let caps: Vec<String> = to_host(&out).iter().filter_map(|e| if let Some(Body::Hello(h)) = &e.body { Some(h.capabilities.clone()) } else { None }).flatten().collect();
        assert!(caps.iter().any(|c| c == "notifications.v1"), "{out:?}");
        for (seq, body) in [
            (7, Body::WatchNotifications(WatchNotifications { enabled: true })),
            (8, Body::ActivateNotification(ActivateNotification { id: 5 })),
            (9, Body::DismissNotification(Default::default())),
        ] {
            let out = r.handle(Input::Host(env(seq, 0, body.clone())));
            let fwd = to_session(&out)[0].clone();
            assert_eq!(fwd.body, Some(body));
            let reply = if seq == 7 { Body::NotificationList(NotificationList::default()) } else { Body::Ack(Ack {}) };
            let out = r.handle(Input::Session(env(20 + seq, fwd.seq, reply.clone())));
            assert_eq!(to_host(&out)[0].reply_to, seq);
            assert_eq!(to_host(&out)[0].body, Some(reply));
        }
        for body in [Body::Notification(Notification { id: 5, ..Default::default() }), Body::NotificationRemoved(NotificationRemoved { id: 5 })] {
            let out = r.handle(Input::Session(env(40, 0, body.clone())));
            assert_eq!(to_host(&out)[0].body, Some(body));
        }
    }

    #[test]
    fn processes_pass_both_ways() {
        use proto::v1::{AdoptProcess, LaunchProcess, ProcessExited, ProcessOutput, ProcessStarted, TerminateProcess};
        let mut r = with_session(&[capability::PROCESS]);
        let out = r.handle(Input::Host(env(3, 0, Body::Hello(host_hello()))));
        let caps: Vec<String> = to_host(&out).iter().filter_map(|e| if let Some(Body::Hello(h)) = &e.body { Some(h.capabilities.clone()) } else { None }).flatten().collect();
        assert!(caps.iter().any(|c| c == "process.v1"), "{out:?}");
        for (seq, body, reply) in [
            (7, Body::LaunchProcess(LaunchProcess { launch_id: 1, ..Default::default() }), Body::ProcessStarted(ProcessStarted { launch_id: 1, pid: 9, ..Default::default() })),
            (8, Body::TerminateProcess(TerminateProcess { launch_id: 1, force: true, grace_ms: 0 }), Body::Ack(Ack {})),
            (9, Body::AdoptProcess(AdoptProcess { launch_id: 1 }), Body::ProcessStarted(ProcessStarted { launch_id: 1, pid: 9, ..Default::default() })),
        ] {
            let out = r.handle(Input::Host(env(seq, 0, body.clone())));
            let fwd = to_session(&out)[0].clone();
            assert_eq!(fwd.body, Some(body));
            let out = r.handle(Input::Session(env(20 + seq, fwd.seq, reply.clone())));
            assert_eq!(to_host(&out)[0].reply_to, seq);
            assert_eq!(to_host(&out)[0].body, Some(reply));
        }
        for body in [Body::ProcessOutput(ProcessOutput { launch_id: 1, stderr: false, data: b"hi".to_vec(), dropped: 0 }), Body::ProcessExited(ProcessExited { launch_id: 1, exit_code: 7, ..Default::default() })] {
            let out = r.handle(Input::Session(env(40, 0, body.clone())));
            assert_eq!(to_host(&out)[0].body, Some(body));
        }
        // ProcessStarted is only a reply, never an unsolicited event.
        let out = r.handle(Input::Session(env(41, 0, Body::ProcessStarted(ProcessStarted::default()))));
        assert!(to_host(&out).is_empty());
    }

    #[test]
    fn session_exit_fails_pending_requests_and_drops_capabilities() {
        let mut r = with_session(&[capability::APPS]);
        r.handle(Input::Host(env(7, 0, Body::ListApps(ListApps {}))));
        let out = r.handle(Input::SessionClosed);
        let h = to_host(&out);
        assert_eq!(h[0].reply_to, 7);
        assert!(matches!(&h[0].body, Some(Body::Error(e)) if e.code == error::Code::Internal as i32));
        let Some(Body::Hello(hello)) = &h[1].body else { panic!("capabilities changed: fresh Hello") };
        assert_eq!(hello.capabilities, ["channel.v1", "core.v1", "events.v1", "gamedisk.v1", "system.v1"]);
    }

    #[test]
    fn session_events_and_requests_reach_the_host() {
        let mut r = with_session(&[capability::WINDOWS]);
        let out = r.handle(Input::Session(env(2, 0, Body::WindowSnapshot(WindowSnapshot::default()))));
        assert_eq!(to_host(&out)[0].reply_to, 0);
        let open = Body::OpenOnHost(OpenOnHost::default());
        let out = r.handle(Input::Session(env(3, 0, open)));
        let req = to_host(&out)[0].seq;
        let out = r.handle(Input::Host(env(20, req, Body::Ack(Ack {}))));
        assert_eq!(to_session(&out)[0].reply_to, 3);
        // Spoofing service messages is refused.
        let out = r.handle(Input::Session(env(4, 0, Body::GuestInfo(info()))));
        assert!(to_host(&out).is_empty());
        let out = r.handle(Input::Session(env(5, 0, Body::Hello(session_hello(&[])))));
        assert!(to_host(&out).is_empty());
    }

    #[test]
    fn host_reconnect_is_announced_and_old_mappings_die() {
        let mut r = with_session(&[capability::APPS]);
        let out = r.handle(Input::Host(env(7, 0, Body::ListApps(ListApps {}))));
        let fwd = to_session(&out)[0].seq;
        let out = r.handle(Input::Host(env(1, 0, Body::Hello(host_hello()))));
        assert_eq!(to_host(&out)[0].seq, 1);
        assert!(matches!(to_session(&out)[0].body, Some(Body::Hello(_))));
        // The old request's reply goes nowhere.
        assert!(to_host(&r.handle(Input::Session(env(9, fwd, Body::AppList(Default::default()))))).is_empty());
    }

    #[test]
    fn host_reset_sends_hello_again() {
        let mut r = connected();
        let out = r.handle(Input::HostReset);
        assert!(r.host().is_none());
        assert!(matches!(to_host(&out)[0].body, Some(Body::Hello(_))));
    }

    #[test]
    fn events_without_host_are_dropped_requests_fail() {
        let mut r = router();
        r.start();
        r.handle(Input::SessionConnected);
        r.handle(Input::Session(env(1, 0, Body::Hello(session_hello(&[])))));
        assert!(to_host(&r.handle(Input::Session(env(2, 0, Body::WindowSnapshot(Default::default()))))).is_empty());
        let out = r.handle(Input::Session(env(3, 0, Body::OpenOnHost(OpenOnHost::default()))));
        assert_eq!(to_session(&out)[0].reply_to, 3);
    }
}
