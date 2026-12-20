//! Guest processes followed to their exit (`process.v1`, docs/06 "Session
//! agent: processes"; the FineWine runner, WP6.9): the platform-neutral
//! parts.
//!
//! The host sends `LaunchProcess` with an `app_key` from the agent's latest
//! `AppList` or an absolute guest path. This module checks the request
//! ([`validate_path`], [`validate_args`]), builds the command line
//! ([`command_line`], `CommandLineToArgvW` rules), keeps the table of
//! launches ([`Processes`]) and turns what the Win32 side reports
//! ([`Event`]) into `ProcessOutput`/`ProcessExited` with the output caps.
//!
//! The Win32 side (`win_process`) starts the program unelevated, with
//! Explorer as its parent process, in a job object of its own, and watches
//! the job; it is reached through [`Spawner`].

use std::collections::HashMap;
use std::time::{Duration, Instant};

use proto::v1::envelope::Body;
use proto::v1::{error, launch_process, AdoptProcess, Error as ProtoError, LaunchProcess, ProcessExited, ProcessInput, ProcessOutput, ProcessStarted};

/// Longest path, in UTF-16 units.
pub const MAX_PATH_UNITS: usize = 1024;
pub const MAX_ARGS: usize = 64;
pub const MAX_ARG_BYTES: usize = 4096;
/// The whole command line, in UTF-16 units (Windows' own limit is 32767).
pub const MAX_COMMAND_LINE: usize = 32 * 1024;
/// Launches at once per host connection.
pub const MAX_LAUNCHES: usize = 32;
/// One `ProcessOutput` at most (small messages are cheap on virtio-serial).
pub const MAX_CHUNK: usize = 4096;
/// Output sent per launch at most; the rest is counted and dropped.
pub const MAX_OUTPUT: u64 = 4 * 1024 * 1024;
/// Output rate: bytes per second, averaged over a one-second window.
pub const MAX_OUTPUT_RATE: u64 = 64 * 1024;
/// Default and longest grace before a graceful terminate ends the job.
/// Interactive launches (shell.v1) at once.
pub const MAX_INTERACTIVE: usize = 4;
/// Bytes per `ProcessInput`.
pub const MAX_INPUT: usize = 4096;
/// Bytes of stdin that may wait to be written (the Win32 side's queue).
pub const MAX_INPUT_QUEUED: usize = 64 * 1024;
pub const DEFAULT_GRACE: Duration = Duration::from_secs(10);
pub const MAX_GRACE: Duration = Duration::from_secs(60);
/// Longest `hold_ms` (agent 0.0.31): a launch kept for another connection.
pub const MAX_HOLD: Duration = Duration::from_secs(600);

/// Extensions a path may name, and how each is started.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Kind {
    Exe,
    /// `msiexec.exe /i <path>`.
    Msi,
    /// `cmd.exe /c <path> args…`.
    Batch,
}

/// Why a request cannot be started, with the protocol's error code.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Refusal {
    pub code: error::Code,
    pub message: String,
}

impl Refusal {
    pub fn invalid(m: impl Into<String>) -> Self {
        Self { code: error::Code::Invalid, message: m.into() }
    }
    pub fn unsupported(m: impl Into<String>) -> Self {
        Self { code: error::Code::Unsupported, message: m.into() }
    }
    pub fn denied(m: impl Into<String>) -> Self {
        Self { code: error::Code::Denied, message: m.into() }
    }
    fn body(&self) -> Body {
        Body::Error(ProtoError { code: self.code as i32, message: self.message.clone() })
    }
}

/// Checks an absolute guest path (`X:\…`) as text: drive letter, no
/// `\\?\`, UNC or device paths, no `..` parts, no control characters or
/// characters Windows forbids, at most [`MAX_PATH_UNITS`]. Whether the
/// drive is local and the file exists is the Win32 side's check.
pub fn validate_path(path: &str) -> Result<(), Refusal> {
    if path.encode_utf16().count() > MAX_PATH_UNITS {
        return Err(Refusal::invalid("path too long"));
    }
    if path.chars().any(|c| c.is_control()) {
        return Err(Refusal::invalid("control character in path"));
    }
    let b = path.as_bytes();
    if b.len() < 4 || !b[0].is_ascii_alphabetic() || b[1] != b':' || b[2] != b'\\' {
        return Err(Refusal::invalid("path must be absolute (X:\\…)"));
    }
    let rest = &path[3..];
    if rest.contains('/') {
        return Err(Refusal::invalid("use \\ in paths"));
    }
    if rest.chars().any(|c| matches!(c, ':' | '*' | '?' | '"' | '<' | '>' | '|')) {
        return Err(Refusal::invalid("character not allowed in a path"));
    }
    for part in rest.split('\\') {
        if part.is_empty() && !rest.ends_with('\\') {
            return Err(Refusal::invalid("empty path part"));
        }
        if part == "." || part == ".." {
            return Err(Refusal::invalid("relative path part"));
        }
        if part.ends_with(' ') || (part.ends_with('.') && !part.is_empty()) {
            return Err(Refusal::invalid("path part ends with a space or dot"));
        }
        let stem = part.split('.').next().unwrap_or("").to_ascii_uppercase();
        let device = matches!(stem.as_str(), "CON" | "PRN" | "AUX" | "NUL" | "CONIN$" | "CONOUT$")
            || ((stem.starts_with("COM") || stem.starts_with("LPT")) && stem.len() == 4 && stem.as_bytes()[3].is_ascii_digit());
        if device {
            return Err(Refusal::invalid("device name in path"));
        }
    }
    Ok(())
}

/// What a program path is, by its extension.
pub fn kind(path: &str) -> Result<Kind, Refusal> {
    let lower = path.to_ascii_lowercase();
    if lower.ends_with(".exe") {
        Ok(Kind::Exe)
    } else if lower.ends_with(".msi") {
        Ok(Kind::Msi)
    } else if lower.ends_with(".bat") || lower.ends_with(".cmd") {
        Ok(Kind::Batch)
    } else {
        Err(Refusal::invalid("not a program (.exe, .msi, .bat or .cmd)"))
    }
}

pub fn validate_args(args: &[String]) -> Result<(), Refusal> {
    if args.len() > MAX_ARGS {
        return Err(Refusal::invalid(format!("more than {MAX_ARGS} arguments")));
    }
    for a in args {
        if a.len() > MAX_ARG_BYTES {
            return Err(Refusal::invalid("argument too long"));
        }
        if a.contains('\0') {
            return Err(Refusal::invalid("NUL in an argument"));
        }
    }
    Ok(())
}

/// Quotes one argument so `CommandLineToArgvW` (and the MSVC/MinGW CRTs)
/// read it back unchanged: quotes only when needed, backslashes doubled
/// only before a quote.
pub fn quote(arg: &str, out: &mut String) {
    if !arg.is_empty() && !arg.chars().any(|c| matches!(c, ' ' | '\t' | '\n' | '\x0b' | '"')) {
        out.push_str(arg);
        return;
    }
    out.push('"');
    let mut backslashes = 0usize;
    for c in arg.chars() {
        match c {
            '\\' => backslashes += 1,
            '"' => {
                out.extend(std::iter::repeat_n('\\', backslashes * 2 + 1));
                out.push('"');
                backslashes = 0;
            }
            c => {
                out.extend(std::iter::repeat_n('\\', backslashes));
                out.push(c);
                backslashes = 0;
            }
        }
    }
    out.extend(std::iter::repeat_n('\\', backslashes * 2));
    out.push('"');
}

/// The program's own name in the command line: always quoted, never
/// escaped (Windows reads argv[0] up to the next quote; paths hold none).
fn quote_program(path: &str, out: &mut String) {
    out.push('"');
    out.push_str(path);
    out.push('"');
}

/// The exe to start and the full command line for a validated path.
/// `system32` is Windows' System32 folder (for msiexec and cmd).
pub fn command_line(path: &str, kind: Kind, args: &[String], system32: &str) -> Result<(String, String), Refusal> {
    let mut line = String::new();
    let exe = match kind {
        Kind::Exe => {
            quote_program(path, &mut line);
            path.to_string()
        }
        Kind::Msi => {
            let exe = format!("{system32}\\msiexec.exe");
            quote_program(&exe, &mut line);
            line.push_str(" /i ");
            quote_program(path, &mut line);
            exe
        }
        Kind::Batch => {
            // cmd.exe has its own rules: /s /c "<"bat" args>" keeps the
            // inner quotes. Arguments with cmd's metacharacters are refused
            // rather than escaped.
            if args.iter().any(|a| a.chars().any(|c| matches!(c, '&' | '|' | '<' | '>' | '^' | '%' | '!' | '(' | ')' | '"'))) {
                return Err(Refusal::invalid("batch-file arguments may not contain cmd.exe metacharacters"));
            }
            let exe = format!("{system32}\\cmd.exe");
            quote_program(&exe, &mut line);
            line.push_str(" /d /s /c \"");
            quote_program(path, &mut line);
            for a in args {
                line.push(' ');
                quote(a, &mut line);
            }
            line.push('"');
            return check_length(exe, line);
        }
    };
    for a in args {
        line.push(' ');
        quote(a, &mut line);
    }
    check_length(exe, line)
}

fn check_length(exe: String, line: String) -> Result<(String, String), Refusal> {
    if line.encode_utf16().count() > MAX_COMMAND_LINE {
        return Err(Refusal::invalid("command line too long"));
    }
    Ok((exe, line))
}

/// What the Win32 side is asked to start.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Program {
    /// An exe with its full command line; `cwd` empty = the exe's folder.
    Exe { exe: String, command_line: String, cwd: String },
    /// A packaged app by its AUMID (`Family!App`), with arguments.
    Package { aumid: String, args: String },
}

/// A request ready for the Win32 side.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Plan {
    pub launch_id: u64,
    pub program: Program,
    pub wait_tree: bool,
    pub capture_output: bool,
    /// shell.v1: a stdin pipe too (console programs only).
    pub interactive: bool,
}

/// How a listed program's id resolves (the Win32 side reads the shell).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Resolved {
    /// A desktop program: its exe and the shortcut's own arguments.
    Exe { path: String, args: Vec<String> },
    /// A packaged app.
    Package(String),
}

/// What the Win32 side reports after starting a plan.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Started {
    pub pid: u32,
    /// The exe as started (any case; sent lowercased).
    pub exe: String,
    pub capturing: bool,
    /// How it was started, for the agent's log.
    pub how: String,
}

/// The Win32 side of `process.v1`.
pub trait Spawner {
    /// Windows' System32 folder (msiexec, cmd).
    fn system32(&self) -> String {
        r"C:\Windows\System32".into()
    }
    /// Resolves a listed program's id (see [`Resolved`]).
    fn resolve(&mut self, id: &str) -> Result<Resolved, Refusal>;
    /// Starts the plan, unelevated, in a job; events follow as [`Event`]s.
    fn start(&mut self, plan: &Plan) -> Result<Started, Refusal>;
    /// Ends a launch: graceful (WM_CLOSE, then the job after `grace`) or now.
    fn terminate(&mut self, launch_id: u64, force: bool, grace: Duration) -> Result<(), String>;
    /// Stops watching a launch without ending it (the host went away).
    fn detach(&mut self, launch_id: u64);
    /// Queues bytes for an interactive launch's stdin (then closes it when
    /// `close`). `BUSY` when over [`MAX_INPUT_QUEUED`] waits.
    fn write_input(&mut self, launch_id: u64, data: Vec<u8>, close: bool) -> Result<(), Refusal> {
        let _ = (launch_id, data, close);
        Err(Refusal::unsupported("interactive launches"))
    }
}

/// From the Win32 side's watcher threads.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Event {
    Output { launch_id: u64, stderr: bool, data: Vec<u8> },
    /// `forced`: the job was ended (not closed when asked).
    Exited { launch_id: u64, exit_code: u32, terminated: bool, forced: bool },
    Log(String),
}

#[derive(Debug)]
struct Launch {
    sent: u64,
    dropped: u64,
    window_start: Instant,
    window_bytes: u64,
    interactive: bool,
    input_closed: bool,
    /// Bytes dropped per stream (stdout, stderr) since its last chunk.
    gap: [u64; 2],
    /// `hold_ms`: kept this long for `AdoptProcess` when its host goes.
    hold: Duration,
    /// Held (its host went, or its exit may not have reached it) until then.
    held_until: Option<Instant>,
    /// Not adopted in time: its job is being ended.
    ending: bool,
    /// Its exit, kept for an adopter.
    exited: Option<ProcessExited>,
    started: ProcessStarted,
}

/// The launches of the connected host.
#[derive(Debug, Default)]
pub struct Processes {
    launches: HashMap<u64, Launch>,
}

/// Result of a request: the reply body and lines for the agent's log.
pub struct Reply {
    pub body: Body,
    pub log: Vec<String>,
}

impl Processes {
    pub fn len(&self) -> usize {
        self.launches.len()
    }

    pub fn is_empty(&self) -> bool {
        self.launches.is_empty()
    }

    /// Launches held for another connection (the loop must keep ticking).
    pub fn holding(&self) -> bool {
        self.launches.values().any(|l| l.held_until.is_some())
    }

    /// The host changed: stop following every launch (the programs go on
    /// running in Windows; a launch id belongs to one host connection).
    /// Interactive launches are ended instead: a shell without its
    /// terminal would wait on stdin forever. Launches with `hold_ms` are
    /// held for `AdoptProcess` instead, and ended if nobody adopts them
    /// in time ([`Processes::tick`]).
    pub fn detach_all(&mut self, spawner: &mut dyn Spawner, now: Instant) -> Vec<String> {
        let mut ids: Vec<u64> = self.launches.keys().copied().collect();
        ids.sort();
        let mut log = Vec::new();
        for id in ids {
            let Some(l) = self.launches.get_mut(&id) else { continue };
            if l.interactive {
                self.launches.remove(&id);
                let r = spawner.terminate(id, true, Duration::ZERO);
                spawner.detach(id);
                log.push(format!("launch {id}: host gone, interactive program ended{}", r.err().map(|e| format!(" (failed: {e})")).unwrap_or_default()));
            } else if l.hold > Duration::ZERO {
                if l.held_until.is_none() {
                    l.held_until = Some(now + l.hold);
                    log.push(format!("launch {id}: host gone, held {} s for another connection", l.hold.as_secs()));
                }
            } else {
                self.launches.remove(&id);
                spawner.detach(id);
                log.push(format!("launch {id}: host gone, detached (the program keeps running)"));
            }
        }
        log
    }

    /// `AdoptProcess` (agent 0.0.31): the reply, then the held exit if the
    /// launch ended while held.
    pub fn adopt(&mut self, req: &AdoptProcess) -> (Reply, Option<Body>) {
        let id = req.launch_id;
        let refuse = |m: String| (Reply { body: Refusal::invalid(m).body(), log: Vec::new() }, None);
        let Some(l) = self.launches.get_mut(&id) else { return refuse(format!("no launch {id}")) };
        if l.held_until.is_none() {
            return refuse(format!("launch {id} is followed by this connection already"));
        }
        if l.ending && l.exited.is_none() {
            return refuse(format!("launch {id} was not adopted in time and is being ended"));
        }
        l.held_until = None;
        let started = l.started.clone();
        let exited = l.exited.take();
        if exited.is_some() {
            self.launches.remove(&id);
        }
        let line = format!("launch {id}: adopted{}", if exited.is_some() { " (had exited)" } else { "" });
        (Reply { body: Body::ProcessStarted(started), log: vec![line] }, exited.map(Body::ProcessExited))
    }

    /// Time passed: held launches nobody adopted in time are ended (their
    /// exit is then dropped); kept exits are forgotten.
    pub fn tick(&mut self, now: Instant, spawner: &mut dyn Spawner) -> Vec<String> {
        let mut ids: Vec<u64> = self.launches.iter().filter(|(_, l)| l.held_until.is_some_and(|t| t <= now)).map(|(id, _)| *id).collect();
        ids.sort();
        let mut log = Vec::new();
        for id in ids {
            let Some(l) = self.launches.get_mut(&id) else { continue };
            if l.exited.is_some() {
                self.launches.remove(&id);
            } else if !l.ending {
                l.ending = true;
                let r = spawner.terminate(id, false, DEFAULT_GRACE);
                log.push(format!(
                    "launch {id}: not adopted within {} s, ending its programs{}",
                    l.hold.as_secs(),
                    r.err().map(|e| format!(" (failed: {e})")).unwrap_or_default()
                ));
            }
        }
        log
    }

    /// `ProcessInput` (shell.v1).
    pub fn input(&mut self, req: ProcessInput, spawner: &mut dyn Spawner) -> Reply {
        let id = req.launch_id;
        let refuse = |m: String| Reply { body: Refusal::invalid(m).body(), log: Vec::new() };
        let Some(l) = self.launches.get_mut(&id) else { return refuse(format!("no launch {id}")) };
        if !l.interactive {
            return refuse(format!("launch {id} is not interactive"));
        }
        if l.input_closed {
            return refuse(format!("launch {id}: input already closed"));
        }
        if req.data.len() > MAX_INPUT {
            return refuse(format!("input over {MAX_INPUT} bytes"));
        }
        match spawner.write_input(id, req.data, req.close) {
            Ok(()) => {
                let mut log = Vec::new();
                if req.close {
                    l.input_closed = true;
                    log.push(format!("launch {id}: input closed"));
                }
                Reply { body: Body::Ack(proto::v1::Ack {}), log }
            }
            Err(r) => Reply { body: r.body(), log: Vec::new() },
        }
    }

    /// `LaunchProcess`. `listed` resolves an `app_key` to the id the agent
    /// listed last (None: not listed).
    pub fn launch(&mut self, req: &LaunchProcess, listed: impl FnOnce(&str) -> Option<String>, spawner: &mut dyn Spawner, now: Instant) -> Reply {
        let system32 = spawner.system32();
        match self.plan(req, listed, spawner, &system32) {
            Err(r) => Reply { log: vec![format!("launch {}: refused: {}", req.launch_id, r.message)], body: r.body() },
            Ok(plan) => match spawner.start(&plan) {
                Err(r) => Reply { log: vec![format!("launch {}: failed: {}", req.launch_id, r.message)], body: r.body() },
                Ok(s) => {
                    let interactive = plan.interactive;
                    let hold = if interactive { Duration::ZERO } else { Duration::from_millis(u64::from(req.hold_ms)).min(MAX_HOLD) };
                    let exe = s.exe.to_lowercase();
                    let started = ProcessStarted { launch_id: req.launch_id, pid: s.pid, exe: exe.clone(), capturing: s.capturing };
                    self.launches.insert(
                        req.launch_id,
                        Launch {
                            sent: 0,
                            dropped: 0,
                            window_start: now,
                            window_bytes: 0,
                            interactive,
                            input_closed: false,
                            gap: [0, 0],
                            hold,
                            held_until: None,
                            ending: false,
                            exited: None,
                            started: started.clone(),
                        },
                    );
                    Reply { log: vec![format!("launch {}: pid {} {} ({})", req.launch_id, s.pid, exe, s.how)], body: Body::ProcessStarted(started) }
                }
            },
        }
    }

    fn plan(&self, req: &LaunchProcess, listed: impl FnOnce(&str) -> Option<String>, spawner: &mut dyn Spawner, system32: &str) -> Result<Plan, Refusal> {
        if req.launch_id == 0 {
            return Err(Refusal::invalid("launch_id 0"));
        }
        if self.launches.contains_key(&req.launch_id) {
            return Err(Refusal::invalid("launch_id in use"));
        }
        if self.launches.values().filter(|l| l.exited.is_none()).count() >= MAX_LAUNCHES {
            return Err(Refusal { code: error::Code::Busy, message: format!("{MAX_LAUNCHES} launches running") });
        }
        validate_args(&req.args)?;
        if !req.working_dir.is_empty() {
            validate_path(&req.working_dir).map_err(|r| Refusal::invalid(format!("working_dir: {}", r.message)))?;
        }
        if req.interactive && self.launches.values().filter(|l| l.interactive).count() >= MAX_INTERACTIVE {
            return Err(Refusal { code: error::Code::Busy, message: format!("{MAX_INTERACTIVE} interactive launches running") });
        }
        let wait_tree = launch_process::Wait::try_from(req.wait).unwrap_or(launch_process::Wait::Tree) == launch_process::Wait::Tree;
        let (path, mut args) = match &req.target {
            None => return Err(Refusal::invalid("LaunchProcess without a target")),
            Some(launch_process::Target::Path(p)) => (p.clone(), Vec::new()),
            Some(launch_process::Target::AppKey(k)) => {
                let id = listed(k).ok_or_else(|| Refusal::invalid("not a program from the last ListApps"))?;
                match spawner.resolve(&id)? {
                    Resolved::Package(_) if req.interactive => return Err(Refusal::invalid("interactive launches need a console program, not a packaged app")),
                    Resolved::Package(aumid) => {
                        let mut line = String::new();
                        for (i, a) in req.args.iter().enumerate() {
                            if i > 0 {
                                line.push(' ');
                            }
                            quote(a, &mut line);
                        }
                        if line.encode_utf16().count() > MAX_COMMAND_LINE {
                            return Err(Refusal::invalid("command line too long"));
                        }
                        return Ok(Plan { launch_id: req.launch_id, program: Program::Package { aumid, args: line }, wait_tree, capture_output: false, interactive: false });
                    }
                    Resolved::Exe { path, args } => (path, args),
                }
            }
        };
        validate_path(&path)?;
        let kind = kind(&path)?;
        args.extend(req.args.iter().cloned());
        validate_args(&args)?;
        let (exe, command_line) = command_line(&path, kind, &args, system32)?;
        let interactive = req.interactive;
        Ok(Plan {
            launch_id: req.launch_id,
            program: Program::Exe { exe, command_line, cwd: req.working_dir.clone() },
            wait_tree,
            capture_output: req.capture_output || interactive,
            interactive,
        })
    }

    /// `TerminateProcess`.
    pub fn terminate(&mut self, id: u64, force: bool, grace_ms: u32, spawner: &mut dyn Spawner) -> Reply {
        if !self.launches.contains_key(&id) {
            return Reply { body: Refusal::invalid(format!("no launch {id}")).body(), log: Vec::new() };
        }
        let grace = if grace_ms == 0 { DEFAULT_GRACE } else { Duration::from_millis(u64::from(grace_ms)).min(MAX_GRACE) };
        match spawner.terminate(id, force, grace) {
            Ok(()) => Reply {
                body: Body::Ack(proto::v1::Ack {}),
                log: vec![format!("launch {id}: terminate ({})", if force { "force".to_string() } else { format!("graceful, {} ms", grace.as_millis()) })],
            },
            Err(e) => Reply { body: Body::Error(ProtoError { code: error::Code::Internal as i32, message: e.clone() }), log: vec![format!("launch {id}: terminate failed: {e}")] },
        }
    }

    /// A watcher event: the events for the host (none for an id that is
    /// not, or no longer, ours) and log lines.
    pub fn event(&mut self, event: Event, now: Instant) -> (Vec<Body>, Vec<String>) {
        match event {
            Event::Log(l) => (Vec::new(), vec![l]),
            Event::Output { launch_id, stderr, data } => {
                let Some(l) = self.launches.get_mut(&launch_id) else { return (Vec::new(), Vec::new()) };
                // Held: nobody to send it to.
                if l.held_until.is_some() {
                    return (Vec::new(), Vec::new());
                }
                if now.duration_since(l.window_start) >= Duration::from_secs(1) {
                    l.window_start = now;
                    l.window_bytes = 0;
                }
                // Interactive launches have no total cap (shell.v1).
                let total_room = if l.interactive { u64::MAX } else { MAX_OUTPUT.saturating_sub(l.sent) };
                let room = total_room.min(MAX_OUTPUT_RATE.saturating_sub(l.window_bytes)) as usize;
                let keep = data.len().min(room);
                let mut log = Vec::new();
                let stream = usize::from(stderr);
                if keep < data.len() {
                    if l.dropped == 0 {
                        log.push(format!("launch {launch_id}: output over the cap, dropping"));
                    }
                    l.dropped += (data.len() - keep) as u64;
                }
                l.sent += keep as u64;
                l.window_bytes += keep as u64;
                let mut bodies = Vec::new();
                for c in data[..keep].chunks(MAX_CHUNK) {
                    let dropped = std::mem::take(&mut l.gap[stream]);
                    bodies.push(Body::ProcessOutput(ProcessOutput { launch_id, stderr, data: c.to_vec(), dropped }));
                }
                l.gap[stream] += (data.len() - keep) as u64;
                (bodies, log)
            }
            Event::Exited { launch_id, exit_code, terminated, forced } => {
                let Some(l) = self.launches.get_mut(&launch_id) else { return (Vec::new(), Vec::new()) };
                let exited = ProcessExited { launch_id, exit_code, terminated, output_dropped: l.dropped, forced };
                let line = format!("launch {launch_id}: exit 0x{exit_code:08X}{}", if forced { " (terminated, forced)" } else if terminated { " (terminated)" } else { "" });
                if l.hold.is_zero() || l.ending {
                    self.launches.remove(&launch_id);
                    return (vec![Body::ProcessExited(exited)], vec![line]);
                }
                if l.held_until.is_some() {
                    l.exited = Some(exited);
                    return (Vec::new(), vec![format!("{line}, kept for an adopter")]);
                }
                // Sent; also kept a while, in case its host is already gone
                // (the service tells nobody) and another adopts it.
                l.exited = Some(exited.clone());
                l.held_until = Some(now + l.hold);
                (vec![Body::ProcessExited(exited)], vec![line])
            }
        }
    }
}

#[cfg(test)]
pub mod fake {
    use super::*;

    /// A spawner that records what it was asked.
    #[derive(Default)]
    pub struct FakeSpawner {
        pub started: Vec<Plan>,
        pub terminated: Vec<(u64, bool, Duration)>,
        pub detached: Vec<u64>,
        pub resolve_to: HashMap<String, Resolved>,
        pub fail: Option<Refusal>,
        pub input: Vec<(u64, Vec<u8>, bool)>,
        pub input_busy: bool,
    }

    impl Spawner for FakeSpawner {
        fn resolve(&mut self, id: &str) -> Result<Resolved, Refusal> {
            self.resolve_to.get(id).cloned().ok_or_else(|| Refusal::unsupported("cannot resolve"))
        }
        fn start(&mut self, plan: &Plan) -> Result<Started, Refusal> {
            if let Some(f) = self.fail.clone() {
                return Err(f);
            }
            self.started.push(plan.clone());
            let exe = match &plan.program {
                Program::Exe { exe, .. } => exe.clone(),
                Program::Package { aumid, .. } => aumid.clone(),
            };
            Ok(Started { pid: 4242, exe, capturing: plan.capture_output, how: "fake".into() })
        }
        fn terminate(&mut self, id: u64, force: bool, grace: Duration) -> Result<(), String> {
            self.terminated.push((id, force, grace));
            Ok(())
        }
        fn detach(&mut self, id: u64) {
            self.detached.push(id);
        }
        fn write_input(&mut self, id: u64, data: Vec<u8>, close: bool) -> Result<(), Refusal> {
            if self.input_busy {
                return Err(Refusal { code: error::Code::Busy, message: "busy".into() });
            }
            self.input.push((id, data, close));
            Ok(())
        }
    }
}

#[cfg(test)]
mod tests {
    use super::fake::FakeSpawner;
    use super::*;

    const SYS: &str = r"C:\Windows\System32";

    fn q(a: &str) -> String {
        let mut s = String::new();
        quote(a, &mut s);
        s
    }

    /// `CommandLineToArgvW`'s rules for arguments after the first, to check
    /// [`quote`] round-trips.
    fn parse_args(line: &str) -> Vec<String> {
        let mut out = Vec::new();
        let chars: Vec<char> = line.chars().collect();
        let mut i = 0;
        while i < chars.len() {
            while i < chars.len() && (chars[i] == ' ' || chars[i] == '\t') {
                i += 1;
            }
            if i >= chars.len() {
                break;
            }
            let mut arg = String::new();
            let mut in_quotes = false;
            while i < chars.len() {
                let c = chars[i];
                if c == '\\' {
                    let mut n = 0;
                    while i < chars.len() && chars[i] == '\\' {
                        n += 1;
                        i += 1;
                    }
                    if i < chars.len() && chars[i] == '"' {
                        arg.extend(std::iter::repeat_n('\\', n / 2));
                        if n % 2 == 1 {
                            arg.push('"');
                            i += 1;
                        }
                    } else {
                        arg.extend(std::iter::repeat_n('\\', n));
                    }
                    continue;
                }
                if c == '"' {
                    if in_quotes && i + 1 < chars.len() && chars[i + 1] == '"' {
                        arg.push('"');
                        i += 2;
                        continue;
                    }
                    in_quotes = !in_quotes;
                    i += 1;
                    continue;
                }
                if !in_quotes && (c == ' ' || c == '\t') {
                    break;
                }
                arg.push(c);
                i += 1;
            }
            out.push(arg);
        }
        out
    }

    #[test]
    fn quoting_round_trips() {
        assert_eq!(q("plain"), "plain");
        assert_eq!(q(""), "\"\"");
        assert_eq!(q("two words"), "\"two words\"");
        assert_eq!(q(r#"say "hi""#), r#""say \"hi\"""#);
        assert_eq!(q(r"C:\dir\"), r"C:\dir\");
        assert_eq!(q(r"C:\my dir\"), r#""C:\my dir\\""#);
        let cases = ["", "a", "a b", r"a\b", r"a\\b", r#"a"b"#, r#"a\"b"#, r"trailing\", r"trail space\ ", "tab\there", r#"\\""#, "ünïcode ✓", r#"""#];
        for c in cases {
            assert_eq!(parse_args(&q(c)), vec![c.to_string()], "{c:?} → {}", q(c));
        }
        let args: Vec<String> = cases.iter().map(|s| s.to_string()).collect();
        let (_, line) = command_line(r"C:\Program Files\X\x.exe", Kind::Exe, &args, SYS).unwrap();
        assert!(line.starts_with(r#""C:\Program Files\X\x.exe" "#));
        assert_eq!(parse_args(&line[r#""C:\Program Files\X\x.exe""#.len()..]), args);
    }

    #[test]
    fn paths() {
        for ok in [r"C:\Windows\System32\cmd.exe", r"D:\Games\A Game\game.exe", r"c:\x.exe", r"E:\Setup\installer.msi"] {
            assert_eq!(validate_path(ok), Ok(()), "{ok}");
        }
        for bad in [
            "cmd.exe",
            r"\\server\share\x.exe",
            r"\\?\C:\x.exe",
            r"\\.\pipe\x",
            "C:x.exe",
            r"C:\a\..\x.exe",
            r"C:\a\.\x.exe",
            "C:/x.exe",
            r"C:\a\NUL.exe",
            r"C:\COM1\x.exe",
            r"C:\x.exe:stream",
            "C:\\x\u{7}.exe",
            r"C:\x\\y.exe",
            r"C:\dir.\x.exe",
            r#"C:\a"b.exe"#,
        ] {
            assert!(validate_path(bad).is_err(), "{bad}");
        }
        assert!(validate_path(&format!(r"C:\{}.exe", "a".repeat(MAX_PATH_UNITS))).is_err());
        assert_eq!(kind(r"C:\x.EXE"), Ok(Kind::Exe));
        assert_eq!(kind(r"C:\x.msi"), Ok(Kind::Msi));
        assert_eq!(kind(r"C:\x.cmd"), Ok(Kind::Batch));
        assert!(kind(r"C:\x.txt").is_err());
        assert!(kind(r"C:\x.lnk").is_err());
    }

    #[test]
    fn msi_and_batch_lines() {
        let (exe, line) = command_line(r"E:\a b.msi", Kind::Msi, &[], SYS).unwrap();
        assert_eq!(exe, r"C:\Windows\System32\msiexec.exe");
        assert_eq!(line, r#""C:\Windows\System32\msiexec.exe" /i "E:\a b.msi""#);
        let (exe, line) = command_line(r"C:\t\run.cmd", Kind::Batch, &["7".into(), "two words".into()], SYS).unwrap();
        assert_eq!(exe, r"C:\Windows\System32\cmd.exe");
        assert_eq!(line, r#""C:\Windows\System32\cmd.exe" /d /s /c ""C:\t\run.cmd" 7 "two words"""#);
        assert!(command_line(r"C:\t\run.cmd", Kind::Batch, &["a&calc".into()], SYS).is_err());
    }

    #[test]
    fn args_are_bounded() {
        assert!(validate_args(&vec!["a".into(); MAX_ARGS + 1]).is_err());
        assert!(validate_args(&["x".repeat(MAX_ARG_BYTES + 1)]).is_err());
        assert!(validate_args(&["a\0b".into()]).is_err());
        let long: Vec<String> = vec!["y".repeat(MAX_ARG_BYTES); 9];
        assert!(command_line(r"C:\x.exe", Kind::Exe, &long, SYS).is_err());
    }

    fn by_path(id: u64, path: &str, args: &[&str]) -> LaunchProcess {
        LaunchProcess { launch_id: id, target: Some(launch_process::Target::Path(path.into())), args: args.iter().map(|s| s.to_string()).collect(), ..Default::default() }
    }

    fn code(b: &Body) -> Option<error::Code> {
        match b {
            Body::Error(e) => error::Code::try_from(e.code).ok(),
            _ => None,
        }
    }

    #[test]
    fn launch_by_path_then_exit() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        let r = p.launch(&by_path(7, r"C:\Windows\System32\cmd.exe", &["/c", "exit 7"]), |_| None, &mut s, now);
        let Body::ProcessStarted(st) = &r.body else { panic!("{:?}", r.body) };
        assert_eq!((st.launch_id, st.pid, st.exe.as_str()), (7, 4242, r"c:\windows\system32\cmd.exe"));
        let Program::Exe { command_line, .. } = &s.started[0].program else { panic!() };
        assert_eq!(command_line, r#""C:\Windows\System32\cmd.exe" /c "exit 7""#);
        assert!(s.started[0].wait_tree);
        // The same id again is refused while it runs.
        assert_eq!(code(&p.launch(&by_path(7, r"C:\x.exe", &[]), |_| None, &mut s, now).body), Some(error::Code::Invalid));
        let (bodies, _) = p.event(Event::Exited { launch_id: 7, exit_code: 7, terminated: false, forced: false }, now);
        assert_eq!(bodies, vec![Body::ProcessExited(ProcessExited { launch_id: 7, exit_code: 7, terminated: false, output_dropped: 0, forced: false })]);
        // Once: a second exit or late output is not forwarded.
        assert!(p.event(Event::Exited { launch_id: 7, exit_code: 7, terminated: false, forced: false }, now).0.is_empty());
        assert!(p.event(Event::Output { launch_id: 7, stderr: false, data: b"x".to_vec() }, now).0.is_empty());
        assert!(p.is_empty());
    }

    #[test]
    fn refusals() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        let mut check = |req: LaunchProcess, want: error::Code| {
            let r = p.launch(&req, |k| (k == "listed").then(|| "Listed!App".to_string()), &mut s, now);
            assert_eq!(code(&r.body), Some(want), "{req:?}");
        };
        check(by_path(0, r"C:\x.exe", &[]), error::Code::Invalid);
        check(LaunchProcess { launch_id: 1, ..Default::default() }, error::Code::Invalid);
        check(by_path(1, r"\\srv\x.exe", &[]), error::Code::Invalid);
        check(by_path(1, r"C:\x.txt", &[]), error::Code::Invalid);
        check(LaunchProcess { launch_id: 1, target: Some(launch_process::Target::AppKey("other".into())), ..Default::default() }, error::Code::Invalid);
        // Listed, but the fake cannot resolve it.
        check(LaunchProcess { launch_id: 1, target: Some(launch_process::Target::AppKey("listed".into())), ..Default::default() }, error::Code::Unsupported);
        check(LaunchProcess { working_dir: "relative".into(), ..by_path(1, r"C:\x.exe", &[]) }, error::Code::Invalid);
        assert!(s.started.is_empty());
        let mut s = FakeSpawner { fail: Some(Refusal::invalid("file not found")), ..Default::default() };
        assert_eq!(code(&p.launch(&by_path(2, r"C:\nope.exe", &[]), |_| None, &mut s, now).body), Some(error::Code::Invalid));
        assert!(p.is_empty());
    }

    #[test]
    fn too_many_launches() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        for id in 1..=MAX_LAUNCHES as u64 {
            assert!(matches!(p.launch(&by_path(id, r"C:\x.exe", &[]), |_| None, &mut s, now).body, Body::ProcessStarted(_)));
        }
        assert_eq!(code(&p.launch(&by_path(99, r"C:\x.exe", &[]), |_| None, &mut s, now).body), Some(error::Code::Busy));
    }

    #[test]
    fn app_keys_resolve_to_exe_or_package() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        s.resolve_to.insert("{1AC14E77}\\cmd.exe".into(), Resolved::Exe { path: r"C:\Windows\System32\cmd.exe".into(), args: vec!["/k".into()] });
        s.resolve_to.insert("Notepad!App".into(), Resolved::Package("Notepad!App".into()));
        let mut p = Processes::default();
        let req = |id: u64, key: &str| LaunchProcess { launch_id: id, target: Some(launch_process::Target::AppKey(key.into())), args: vec!["a b".into()], wait: launch_process::Wait::Process as i32, capture_output: true, ..Default::default() };
        let r = p.launch(&req(1, "cmd"), |_| Some("{1AC14E77}\\cmd.exe".into()), &mut s, now);
        assert!(matches!(r.body, Body::ProcessStarted(_)));
        assert_eq!(s.started[0].program, Program::Exe { exe: r"C:\Windows\System32\cmd.exe".into(), command_line: r#""C:\Windows\System32\cmd.exe" /k "a b""#.into(), cwd: String::new() });
        assert!(!s.started[0].wait_tree);
        assert!(s.started[0].capture_output);
        p.launch(&req(2, "np"), |_| Some("Notepad!App".into()), &mut s, now);
        assert_eq!(s.started[1].program, Program::Package { aumid: "Notepad!App".into(), args: "\"a b\"".into() });
        assert!(!s.started[1].capture_output);
        // A resolved path is checked like a host path.
        s.resolve_to.insert("evil".into(), Resolved::Exe { path: r"\\srv\x.exe".into(), args: vec![] });
        assert_eq!(code(&p.launch(&req(3, "e"), |_| Some("evil".into()), &mut s, now).body), Some(error::Code::Invalid));
    }

    #[test]
    fn output_is_chunked_and_capped() {
        let t0 = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&by_path(5, r"C:\x.exe", &[]), |_| None, &mut s, t0);
        let (bodies, _) = p.event(Event::Output { launch_id: 5, stderr: true, data: vec![b'a'; 10_000] }, t0);
        assert_eq!(bodies.len(), 3);
        assert!(matches!(&bodies[2], Body::ProcessOutput(o) if o.stderr && o.data.len() == 10_000 - 2 * MAX_CHUNK));
        // Rate: 64 KiB per second.
        let (bodies, log) = p.event(Event::Output { launch_id: 5, stderr: false, data: vec![b'b'; 100_000] }, t0);
        let sent: usize = bodies.iter().map(|b| if let Body::ProcessOutput(o) = b { o.data.len() } else { 0 }).sum();
        assert_eq!(sent as u64, MAX_OUTPUT_RATE - 10_000);
        assert_eq!(log.len(), 1);
        // A second later there is room again; the total cap holds overall.
        let mut t = t0;
        let mut total = MAX_OUTPUT_RATE;
        for _ in 0..100 {
            t += Duration::from_secs(1);
            let (b, _) = p.event(Event::Output { launch_id: 5, stderr: false, data: vec![b'c'; MAX_OUTPUT_RATE as usize] }, t);
            total += b.iter().map(|b| if let Body::ProcessOutput(o) = b { o.data.len() as u64 } else { 0 }).sum::<u64>();
        }
        assert_eq!(total, MAX_OUTPUT);
        let (b, _) = p.event(Event::Exited { launch_id: 5, exit_code: 0, terminated: false, forced: false }, t);
        let Body::ProcessExited(e) = &b[0] else { panic!() };
        assert_eq!(e.output_dropped, 10_000 + 100_000 + 100 * MAX_OUTPUT_RATE - MAX_OUTPUT);
    }

    fn interactive(id: u64) -> LaunchProcess {
        LaunchProcess { interactive: true, ..by_path(id, r"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe", &["-NoLogo", "-Command", "-"]) }
    }

    #[test]
    fn interactive_launches_take_input() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        assert!(matches!(p.launch(&interactive(1), |_| None, &mut s, now).body, Body::ProcessStarted(ref st) if st.capturing));
        assert!(s.started[0].interactive && s.started[0].capture_output);
        let input = |data: &[u8], close| ProcessInput { launch_id: 1, data: data.to_vec(), close };
        assert!(matches!(p.input(input(b"Get-Date\n", false), &mut s).body, Body::Ack(_)));
        assert_eq!(code(&p.input(input(&[b'x'; MAX_INPUT + 1], false), &mut s).body), Some(error::Code::Invalid));
        s.input_busy = true;
        assert_eq!(code(&p.input(input(b"a", false), &mut s).body), Some(error::Code::Busy));
        s.input_busy = false;
        assert!(matches!(p.input(input(b"", true), &mut s).body, Body::Ack(_)));
        assert_eq!(code(&p.input(input(b"late", false), &mut s).body), Some(error::Code::Invalid));
        assert_eq!(s.input, vec![(1, b"Get-Date\n".to_vec(), false), (1, Vec::new(), true)]);
        // Unknown and non-interactive launches refuse input.
        assert_eq!(code(&p.input(ProcessInput { launch_id: 7, data: vec![], close: false }, &mut s).body), Some(error::Code::Invalid));
        p.launch(&by_path(2, r"C:\x.exe", &[]), |_| None, &mut s, now);
        assert_eq!(code(&p.input(ProcessInput { launch_id: 2, data: b"x".to_vec(), close: false }, &mut s).body), Some(error::Code::Invalid));
    }

    #[test]
    fn interactive_limits() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        for id in 1..=MAX_INTERACTIVE as u64 {
            assert!(matches!(p.launch(&interactive(id), |_| None, &mut s, now).body, Body::ProcessStarted(_)));
        }
        assert_eq!(code(&p.launch(&interactive(99), |_| None, &mut s, now).body), Some(error::Code::Busy));
        // Packaged apps can't be interactive.
        let mut p = Processes::default();
        s.resolve_to.insert("k".into(), Resolved::Package("A!b".into()));
        let req = LaunchProcess { launch_id: 50, target: Some(launch_process::Target::AppKey("k".into())), interactive: true, ..Default::default() };
        assert_eq!(code(&p.launch(&req, |k| Some(k.to_string()), &mut s, now).body), Some(error::Code::Invalid));
    }

    #[test]
    fn interactive_output_has_no_total_cap_and_reports_gaps() {
        let t0 = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&interactive(3), |_| None, &mut s, t0);
        let mut t = t0;
        let mut total = 0u64;
        for _ in 0..80 {
            t += Duration::from_secs(1);
            let (b, _) = p.event(Event::Output { launch_id: 3, stderr: false, data: vec![b'c'; MAX_OUTPUT_RATE as usize] }, t);
            total += b.iter().map(|b| if let Body::ProcessOutput(o) = b { o.data.len() as u64 } else { 0 }).sum::<u64>();
        }
        assert_eq!(total, 80 * MAX_OUTPUT_RATE);
        assert!(total > MAX_OUTPUT);
        // Over the rate: dropped bytes are reported on the stream's next chunk.
        let (_, _) = p.event(Event::Output { launch_id: 3, stderr: false, data: vec![b'd'; 100] }, t);
        let (b, _) = p.event(Event::Output { launch_id: 3, stderr: false, data: vec![b'e'; 10] }, t + Duration::from_secs(1));
        let Body::ProcessOutput(o) = &b[0] else { panic!() };
        assert_eq!(o.dropped, 100);
        assert_eq!(o.data, vec![b'e'; 10]);
    }

    #[test]
    fn host_change_ends_interactive_launches() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&interactive(1), |_| None, &mut s, now);
        p.launch(&by_path(2, r"C:\x.exe", &[]), |_| None, &mut s, now);
        let log = p.detach_all(&mut s, now);
        assert_eq!(s.terminated, vec![(1, true, Duration::ZERO)]);
        assert!(log[0].contains("interactive program ended"));
        s.detached.sort();
        assert_eq!(s.detached, vec![1, 2]);
    }

    #[test]
    fn terminate_and_detach() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&by_path(1, r"C:\x.exe", &[]), |_| None, &mut s, now);
        p.launch(&by_path(2, r"C:\x.exe", &[]), |_| None, &mut s, now);
        assert!(matches!(p.terminate(1, false, 0, &mut s).body, Body::Ack(_)));
        assert!(matches!(p.terminate(2, true, 0, &mut s).body, Body::Ack(_)));
        assert!(matches!(p.terminate(1, false, 999_999, &mut s).body, Body::Ack(_)));
        assert_eq!(s.terminated, vec![(1, false, DEFAULT_GRACE), (2, true, DEFAULT_GRACE), (1, false, MAX_GRACE)]);
        assert_eq!(code(&p.terminate(9, true, 0, &mut s).body), Some(error::Code::Invalid));
        let log = p.detach_all(&mut s, now);
        assert_eq!(log.len(), 2);
        s.detached.sort();
        assert_eq!(s.detached, vec![1, 2]);
        assert!(p.is_empty());
    }

    fn held(id: u64, secs: u32) -> LaunchProcess {
        LaunchProcess { hold_ms: secs * 1000, ..by_path(id, r"C:\Games\x.exe", &[]) }
    }

    fn adopt(p: &mut Processes, id: u64) -> (Body, Option<Body>) {
        let (r, then) = p.adopt(&AdoptProcess { launch_id: id });
        (r.body, then)
    }

    #[test]
    fn held_launch_is_adopted_by_the_next_connection() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&held(7, 120), |_| None, &mut s, now);
        p.launch(&by_path(8, r"C:\x.exe", &[]), |_| None, &mut s, now);
        // Followed by this connection: nothing to adopt.
        assert_eq!(code(&adopt(&mut p, 7).0), Some(error::Code::Invalid));
        let log = p.detach_all(&mut s, now);
        assert!(log.iter().any(|l| l.contains("launch 7: host gone, held 120 s")), "{log:?}");
        assert_eq!(s.detached, vec![8]);
        assert!(p.holding());
        // Output while held goes nowhere; the id stays in use.
        let (b, _) = p.event(Event::Output { launch_id: 7, stderr: false, data: b"x".to_vec() }, now);
        assert!(b.is_empty());
        assert_eq!(code(&p.launch(&by_path(7, r"C:\x.exe", &[]), |_| None, &mut s, now).body), Some(error::Code::Invalid));
        let (body, then) = adopt(&mut p, 7);
        let Body::ProcessStarted(st) = body else { panic!("{body:?}") };
        assert_eq!((st.launch_id, st.pid, st.exe.as_str()), (7, 4242, r"c:\games\x.exe"));
        assert!(then.is_none());
        assert!(!p.holding());
        // Followed again: output and exit reach the host.
        let (b, _) = p.event(Event::Output { launch_id: 7, stderr: false, data: b"y".to_vec() }, now);
        assert_eq!(b.len(), 1);
        let (b, _) = p.event(Event::Exited { launch_id: 7, exit_code: 3, terminated: false, forced: false }, now);
        assert!(matches!(&b[0], Body::ProcessExited(x) if x.exit_code == 3));
        assert!(s.terminated.is_empty());
    }

    #[test]
    fn exit_while_held_is_kept_for_the_adopter() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&held(7, 120), |_| None, &mut s, now);
        p.detach_all(&mut s, now);
        let (b, log) = p.event(Event::Exited { launch_id: 7, exit_code: 42, terminated: false, forced: false }, now);
        assert!(b.is_empty());
        assert!(log[0].contains("kept for an adopter"));
        let (body, then) = adopt(&mut p, 7);
        assert!(matches!(body, Body::ProcessStarted(_)));
        assert!(matches!(then, Some(Body::ProcessExited(x)) if x.exit_code == 42 && x.launch_id == 7));
        assert!(p.is_empty());
    }

    #[test]
    fn exit_sent_to_a_gone_host_can_still_be_adopted() {
        // The service says nothing when a host goes: the exit was sent into
        // the void; the next connection adopts it and gets it.
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&held(7, 120), |_| None, &mut s, now);
        let (b, _) = p.event(Event::Exited { launch_id: 7, exit_code: 5, terminated: false, forced: false }, now);
        assert_eq!(b.len(), 1);
        p.detach_all(&mut s, now + Duration::from_secs(1));
        let (_, then) = adopt(&mut p, 7);
        assert!(matches!(then, Some(Body::ProcessExited(x)) if x.exit_code == 5));
        // Not adopted: forgotten after the hold, nothing ended.
        p.launch(&held(9, 120), |_| None, &mut s, now);
        p.event(Event::Exited { launch_id: 9, exit_code: 0, terminated: false, forced: false }, now);
        assert!(p.tick(now + Duration::from_secs(121), &mut s).is_empty());
        assert!(p.is_empty());
        assert!(s.terminated.is_empty());
    }

    #[test]
    fn held_launch_nobody_adopts_is_ended() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&held(7, 120), |_| None, &mut s, now);
        p.detach_all(&mut s, now);
        // A second host change does not restart the clock.
        p.detach_all(&mut s, now + Duration::from_secs(60));
        assert!(p.tick(now + Duration::from_secs(119), &mut s).is_empty());
        let log = p.tick(now + Duration::from_secs(120), &mut s);
        assert!(log[0].contains("not adopted within 120 s"), "{log:?}");
        assert_eq!(s.terminated, vec![(7, false, DEFAULT_GRACE)]);
        // Once: later ticks don't ask again; adopting it now is refused.
        assert!(p.tick(now + Duration::from_secs(125), &mut s).is_empty());
        assert_eq!(code(&adopt(&mut p, 7).0), Some(error::Code::Invalid));
        let (_, log) = p.event(Event::Exited { launch_id: 7, exit_code: 1, terminated: true, forced: false }, now + Duration::from_secs(126));
        assert!(!log[0].contains("kept"));
        assert!(p.is_empty());
    }

    #[test]
    fn hold_is_capped_and_ignored_for_interactive_launches() {
        let now = Instant::now();
        let mut s = FakeSpawner::default();
        let mut p = Processes::default();
        p.launch(&held(7, 100_000), |_| None, &mut s, now);
        p.launch(&LaunchProcess { hold_ms: 60_000, ..interactive(8) }, |_| None, &mut s, now);
        let log = p.detach_all(&mut s, now);
        assert!(log.iter().any(|l| l.contains("held 600 s")), "{log:?}");
        assert!(log.iter().any(|l| l.contains("launch 8: host gone, interactive program ended")), "{log:?}");
        assert_eq!(code(&adopt(&mut p, 8).0), Some(error::Code::Invalid));
    }
}
