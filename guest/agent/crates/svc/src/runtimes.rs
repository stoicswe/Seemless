//! Microsoft runtimes, downloaded in the guest (owner, Q7 2026-12-14):
//! WebView2 Evergreen, the VC++ 2015–2022 redistributable (ARM64 and x64)
//! and the DirectX End-User Runtime. Seemless never ships Microsoft files:
//! the service fetches Microsoft's own installers from Microsoft's URLs,
//! runs one only if it carries a valid Authenticode signature from
//! Microsoft Corporation, and runs it silently.
//!
//! The service starts this in the background at every start, so new VMs
//! get the runtimes at their first boot with a network and existing VMs at
//! their next service start (`tools update` restarts it). Installed
//! runtimes are detected and skipped. No network (or another installer
//! running) means "retry later"; nothing waits for it.
//!
//! This module is the catalogue and the decisions, with no I/O (tested on
//! the Mac); `win::runtimes` detects, downloads, checks and runs.

use proto::v1::{runtime_status::State, RuntimeStatus};

/// One runtime and how to install it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Runtime {
    /// The name the host sees (`RuntimeStatus.name`).
    pub key: &'static str,
    pub display: &'static str,
    /// Microsoft's own download URL (HTTPS, a Microsoft host).
    pub url: &'static str,
    /// File name for the download.
    pub file: &'static str,
    /// Silent-install arguments.
    pub args: &'static [&'static str],
}

pub const WEBVIEW2: &str = "webview2";
pub const VCREDIST_ARM64: &str = "vcredist-arm64";
pub const VCREDIST_X64: &str = "vcredist-x64";
pub const DIRECTX: &str = "directx";

pub const CATALOG: &[Runtime] = &[
    // Evergreen bootstrapper; picks the ARM64 runtime itself.
    Runtime {
        key: WEBVIEW2,
        display: "Microsoft Edge WebView2 Runtime",
        url: "https://go.microsoft.com/fwlink/p/?LinkId=2124703",
        file: "MicrosoftEdgeWebview2Setup.exe",
        args: &["/silent", "/install"],
    },
    Runtime {
        key: VCREDIST_ARM64,
        display: "Microsoft Visual C++ 2015-2022 Redistributable (ARM64)",
        url: "https://aka.ms/vs/17/release/vc_redist.arm64.exe",
        file: "vc_redist.arm64.exe",
        args: &["/install", "/quiet", "/norestart"],
    },
    Runtime {
        key: VCREDIST_X64,
        display: "Microsoft Visual C++ 2015-2022 Redistributable (x64)",
        url: "https://aka.ms/vs/17/release/vc_redist.x64.exe",
        file: "vc_redist.x64.exe",
        args: &["/install", "/quiet", "/norestart"],
    },
    // The web installer of the DirectX End-User Runtime (June 2010):
    // D3DX9/10/11, XAudio 2.7, XInput 1.3 for older games.
    Runtime {
        key: DIRECTX,
        display: "DirectX End-User Runtime",
        url: "https://download.microsoft.com/download/1/7/1/1718CCC4-6315-4D8E-9543-8E28A4E18C4C/dxwebsetup.exe",
        file: "dxwebsetup.exe",
        args: &["/Q"],
    },
];

pub fn find(key: &str) -> Option<&'static Runtime> {
    CATALOG.iter().find(|r| r.key == key)
}

/// Hosts the downloads may come from, redirects included (curl is run
/// HTTPS-only; the signature check is what makes a file trusted).
pub const ALLOWED_HOSTS: &[&str] = &["go.microsoft.com", "aka.ms", "download.microsoft.com", "download.visualstudio.microsoft.com"];

/// `https://<allowed host>/...` and nothing else.
pub fn url_allowed(url: &str) -> bool {
    let Some(rest) = url.strip_prefix("https://") else { return false };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("");
    !host.contains(['@', ':']) && ALLOWED_HOSTS.iter().any(|h| host.eq_ignore_ascii_case(h))
}

/// What one install attempt came to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Outcome {
    Installed,
    /// Installed; Windows wants a restart to finish (not forced).
    RestartNeeded,
    /// The download could not reach the server: try again later.
    NoNetwork(String),
    /// Another installer holds the Windows Installer mutex (1618).
    Busy,
    /// The file is not validly signed by Microsoft: never run, not retried.
    BadSignature(String),
    Failed(String),
}

/// curl exit codes that mean "no network (yet)": resolve, connect,
/// timeout, TLS connect, "couldn't resolve proxy", send/recv errors.
pub fn classify_download(curl_exit: i32) -> Option<Outcome> {
    match curl_exit {
        0 => None,
        5 | 6 | 7 | 28 | 35 | 55 | 56 => Some(Outcome::NoNetwork(format!("download failed (curl {curl_exit})"))),
        22 => Some(Outcome::Failed("download refused by the server (HTTP error)".into())),
        other => Some(Outcome::Failed(format!("download failed (curl {other})"))),
    }
}

/// An installer's exit code. VC++: 1638 = this or a newer version is
/// already there; 3010/1641 = restart needed.
pub fn classify_install(code: i32) -> Outcome {
    match code {
        0 | 1638 => Outcome::Installed,
        3010 | 1641 => Outcome::RestartNeeded,
        1618 => Outcome::Busy,
        other => Outcome::Failed(format!("installer exited with {other} ({other:#x})")),
    }
}

/// Checks `Get-AuthenticodeSignature` output, printed as
/// `<Status>|<SignerCertificate.Subject>`: the status must be `Valid` and
/// the subject's organisation exactly `Microsoft Corporation`.
pub fn signature_ok(output: &str) -> Result<(), String> {
    let line = output.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or("");
    let (status, subject) = line.split_once('|').unwrap_or((line, ""));
    if status != "Valid" {
        return Err(format!("signature status {:?}", status.chars().take(40).collect::<String>()));
    }
    let org = subject.split(',').map(str::trim).find_map(|part| part.strip_prefix("O="));
    match org {
        Some("Microsoft Corporation") => Ok(()),
        _ => Err(format!("signed by {:?}, not Microsoft Corporation", subject.chars().take(120).collect::<String>())),
    }
}

/// First try after the service starts (let the network come up; never
/// slow the boot).
pub const START_DELAY: u64 = 60;
/// Retry delays: no network / busy start at 2 min, other failures at
/// 30 min; both double, up to 6 h.
pub const RETRY_OFFLINE: u64 = 120;
pub const RETRY_FAILED: u64 = 30 * 60;
pub const RETRY_MAX: u64 = 6 * 3600;
/// Failed installs (not network) after which a runtime is given up for
/// this service run.
pub const MAX_FAILURES: u32 = 3;

#[derive(Debug, Clone, PartialEq, Eq)]
struct Entry {
    runtime: &'static Runtime,
    state: State,
    version: String,
    detail: String,
    /// Seconds (the caller's clock) of the next attempt.
    next: u64,
    offline_tries: u32,
    failures: u32,
}

/// The plan for one service run. Time is seconds on the caller's
/// monotonic clock.
#[derive(Debug, Clone)]
pub struct Scheduler {
    entries: Vec<Entry>,
}

fn backoff(base: u64, tries: u32) -> u64 {
    base.saturating_mul(1u64 << tries.saturating_sub(1).min(16)).min(RETRY_MAX)
}

fn minutes(secs: u64) -> String {
    if secs >= 3600 && secs % 3600 == 0 { format!("{} h", secs / 3600) } else { format!("{} min", secs.div_ceil(60)) }
}

impl Scheduler {
    pub fn new(now: u64) -> Self {
        let entries = CATALOG
            .iter()
            .map(|r| Entry {
                runtime: r,
                state: State::Pending,
                version: String::new(),
                detail: "not checked yet".into(),
                next: now + START_DELAY,
                offline_tries: 0,
                failures: 0,
            })
            .collect();
        Self { entries }
    }

    fn entry(&mut self, key: &str) -> Option<&mut Entry> {
        self.entries.iter_mut().find(|e| e.runtime.key == key)
    }

    /// A detection: `Some(version)` if installed.
    pub fn detected(&mut self, key: &str, installed: Option<String>) {
        let Some(e) = self.entry(key) else { return };
        match installed {
            Some(v) => {
                e.state = State::Installed;
                e.version = v;
                e.detail.clear();
            }
            None if e.state == State::Installed => {
                // Removed since: install it again.
                e.state = State::Pending;
                e.version.clear();
                e.detail = "not installed".into();
            }
            None => {
                if e.detail == "not checked yet" {
                    e.detail = "not installed".into();
                }
            }
        }
    }

    /// The runtime to install now, if one is due (one at a time). Marks it
    /// installing.
    pub fn due(&mut self, now: u64) -> Option<&'static Runtime> {
        let e = self.entries.iter_mut().find(|e| e.state == State::Pending && e.next <= now)?;
        e.state = State::Installing;
        e.detail = "downloading".into();
        Some(e.runtime)
    }

    /// The outcome of the attempt [`Self::due`] returned. `installed` is a
    /// fresh detection after the installer finished.
    pub fn finished(&mut self, key: &str, outcome: Outcome, installed: Option<String>, now: u64) {
        let Some(e) = self.entry(key) else { return };
        match outcome {
            Outcome::Installed | Outcome::RestartNeeded => {
                e.failures = 0;
                e.offline_tries = 0;
                match installed {
                    Some(v) => {
                        e.state = State::Installed;
                        e.version = v;
                        e.detail = if outcome == Outcome::RestartNeeded { "a Windows restart finishes the install".into() } else { String::new() };
                    }
                    None => {
                        // The installer said yes but the runtime is not there.
                        e.failures += 1;
                        Self::retry_after_failure(e, "the installer finished but the runtime is not detected".into(), now);
                    }
                }
            }
            Outcome::NoNetwork(why) => {
                e.offline_tries += 1;
                let wait = backoff(RETRY_OFFLINE, e.offline_tries);
                e.state = State::Pending;
                e.next = now + wait;
                e.detail = format!("{why}; no network? retry in {}", minutes(wait));
            }
            Outcome::Busy => {
                e.offline_tries += 1;
                let wait = backoff(RETRY_OFFLINE, e.offline_tries);
                e.state = State::Pending;
                e.next = now + wait;
                e.detail = format!("another installer is running; retry in {}", minutes(wait));
            }
            Outcome::BadSignature(why) => {
                e.state = State::Failed;
                e.detail = format!("not run: {why}");
            }
            Outcome::Failed(why) => {
                e.failures += 1;
                Self::retry_after_failure(e, why, now);
            }
        }
    }

    fn retry_after_failure(e: &mut Entry, why: String, now: u64) {
        if e.failures >= MAX_FAILURES {
            e.state = State::Failed;
            e.detail = format!("{why}; gave up after {} tries until the service restarts", e.failures);
        } else {
            let wait = backoff(RETRY_FAILED, e.failures);
            e.state = State::Pending;
            e.next = now + wait;
            e.detail = format!("{why}; retry in {}", minutes(wait));
        }
    }

    /// When to look again (`None`: nothing left to do this run).
    pub fn next_wake(&self) -> Option<u64> {
        self.entries.iter().filter(|e| e.state == State::Pending).map(|e| e.next).min()
    }

    pub fn statuses(&self) -> Vec<RuntimeStatus> {
        self.entries
            .iter()
            .map(|e| RuntimeStatus {
                name: e.runtime.key.into(),
                state: e.state as i32,
                version: e.version.chars().take(64).collect(),
                detail: e.detail.chars().take(200).collect(),
            })
            .collect()
    }

    /// One log line: `runtimes: webview2 installed 131.0…, vcredist-x64 pending (…)`.
    pub fn summary(&self) -> String {
        let parts: Vec<String> = self
            .entries
            .iter()
            .map(|e| {
                let state = match e.state {
                    State::Installed => format!("installed {}", e.version),
                    State::Pending => "pending".into(),
                    State::Installing => "installing".into(),
                    State::Failed => "FAILED".into(),
                    State::Unspecified => "?".into(),
                };
                if e.detail.is_empty() { format!("{} {state}", e.runtime.key) } else { format!("{} {state} ({})", e.runtime.key, e.detail) }
            })
            .collect();
        format!("runtimes: {}", parts.join(", "))
    }
}

/// `pv` of WebView2's EdgeUpdate client key: a version, not empty and not
/// `0.0.0.0` (left behind by an uninstall).
pub fn webview2_version(pv: Option<&str>) -> Option<String> {
    let pv = pv?.trim();
    let valid = !pv.is_empty() && pv != "0.0.0.0" && pv.split('.').all(|p| !p.is_empty() && p.chars().all(|c| c.is_ascii_digit()));
    valid.then(|| pv.to_string())
}

/// VC++ runtime key: `Installed` = 1, with its `Version` (e.g. "v14.44.35211.00").
pub fn vcredist_version(installed: Option<u32>, version: Option<&str>) -> Option<String> {
    (installed == Some(1)).then(|| version.unwrap_or("").trim().trim_start_matches('v').to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn catalogue_urls_are_https_microsoft_and_cover_the_four_runtimes() {
        let keys: Vec<&str> = CATALOG.iter().map(|r| r.key).collect();
        assert_eq!(keys, [WEBVIEW2, VCREDIST_ARM64, VCREDIST_X64, DIRECTX]);
        for r in CATALOG {
            assert!(url_allowed(r.url), "{}", r.url);
            assert!(r.file.ends_with(".exe") && !r.file.contains(['\\', '/']));
        }
    }

    #[test]
    fn url_allowlist_rejects_lookalikes() {
        assert!(url_allowed("https://aka.ms/vs/17/release/vc_redist.x64.exe"));
        assert!(url_allowed("https://DOWNLOAD.microsoft.com/x"));
        for bad in [
            "http://aka.ms/x",
            "https://aka.ms.evil.example/x",
            "https://evil.example/aka.ms",
            "https://aka.ms@evil.example/x",
            "https://aka.ms:8443/x",
            "https://microsoft.com.evil/x",
            "ftp://download.microsoft.com/x",
        ] {
            assert!(!url_allowed(bad), "{bad}");
        }
    }

    #[test]
    fn signature_must_be_valid_and_from_microsoft_corporation() {
        let ms = "Valid|CN=Microsoft Corporation, O=Microsoft Corporation, L=Redmond, S=Washington, C=US";
        assert_eq!(signature_ok(ms), Ok(()));
        assert_eq!(signature_ok(&format!("\r\n{ms}\r\n")), Ok(()));
        assert!(signature_ok("NotSigned|").unwrap_err().contains("NotSigned"));
        assert!(signature_ok("HashMismatch|CN=Microsoft Corporation, O=Microsoft Corporation").is_err());
        let other = signature_ok("Valid|CN=Microsoft Corporation, O=Evil Microsoft Corporation Ltd, C=US").unwrap_err();
        assert!(other.contains("not Microsoft"), "{other}");
        assert!(signature_ok("Valid|CN=O=Microsoft Corporation").is_err());
        assert!(signature_ok("").is_err());
    }

    #[test]
    fn exit_codes() {
        assert_eq!(classify_install(0), Outcome::Installed);
        assert_eq!(classify_install(1638), Outcome::Installed);
        assert_eq!(classify_install(3010), Outcome::RestartNeeded);
        assert_eq!(classify_install(1618), Outcome::Busy);
        assert!(matches!(classify_install(-2147023293), Outcome::Failed(_)));
        assert_eq!(classify_download(0), None);
        assert!(matches!(classify_download(6), Some(Outcome::NoNetwork(_))));
        assert!(matches!(classify_download(28), Some(Outcome::NoNetwork(_))));
        assert!(matches!(classify_download(22), Some(Outcome::Failed(_))));
    }

    #[test]
    fn detection_parsers() {
        assert_eq!(webview2_version(Some("131.0.2903.112")), Some("131.0.2903.112".into()));
        assert_eq!(webview2_version(Some("0.0.0.0")), None);
        assert_eq!(webview2_version(Some("")), None);
        assert_eq!(webview2_version(Some("1.2.x")), None);
        assert_eq!(webview2_version(None), None);
        assert_eq!(vcredist_version(Some(1), Some("v14.44.35211.00")), Some("14.44.35211.00".into()));
        assert_eq!(vcredist_version(Some(0), Some("v14.44")), None);
        assert_eq!(vcredist_version(None, None), None);
    }

    #[test]
    fn installed_runtimes_are_skipped_and_missing_ones_wait_for_the_start_delay() {
        let mut s = Scheduler::new(1000);
        s.detected(WEBVIEW2, Some("131.0.1.2".into()));
        s.detected(VCREDIST_ARM64, Some("14.44".into()));
        s.detected(VCREDIST_X64, None);
        s.detected(DIRECTX, None);
        assert_eq!(s.due(1000 + START_DELAY - 1), None);
        assert_eq!(s.next_wake(), Some(1000 + START_DELAY));
        assert_eq!(s.due(1000 + START_DELAY).map(|r| r.key), Some(VCREDIST_X64));
        assert_eq!(s.due(1000 + START_DELAY).map(|r| r.key), Some(DIRECTX), "one call, one runtime");
        let st = s.statuses();
        assert_eq!(st[0].state, State::Installed as i32);
        assert_eq!(st[2].state, State::Installing as i32);
    }

    #[test]
    fn everything_installed_means_nothing_to_do() {
        let mut s = Scheduler::new(0);
        for r in CATALOG {
            s.detected(r.key, Some("1".into()));
        }
        assert_eq!(s.next_wake(), None);
        assert_eq!(s.due(u64::MAX), None);
    }

    #[test]
    fn no_network_retries_with_doubling_delay_and_never_gives_up() {
        let mut s = Scheduler::new(0);
        let mut now = START_DELAY;
        let mut waits = Vec::new();
        for _ in 0..12 {
            for r in CATALOG {
                if r.key != WEBVIEW2 {
                    s.detected(r.key, Some("1".into()));
                }
            }
            let r = s.due(now).expect("due");
            s.finished(r.key, Outcome::NoNetwork("download failed (curl 6)".into()), None, now);
            let next = s.next_wake().unwrap();
            waits.push(next - now);
            now = next;
        }
        assert_eq!(&waits[..4], &[120, 240, 480, 960]);
        assert_eq!(*waits.last().unwrap(), RETRY_MAX);
        assert_eq!(s.statuses()[0].state, State::Pending as i32);
        assert!(s.statuses()[0].detail.contains("retry in 6 h"), "{}", s.statuses()[0].detail);
    }

    #[test]
    fn failures_give_up_after_three_and_bad_signatures_at_once() {
        let mut s = Scheduler::new(0);
        let mut now = START_DELAY;
        for i in 1..=MAX_FAILURES {
            let r = s.due(now).expect("due");
            assert_eq!(r.key, WEBVIEW2);
            s.finished(WEBVIEW2, Outcome::Failed("installer exited with 5".into()), None, now);
            if i < MAX_FAILURES {
                now = s.entries[0].next;
            }
        }
        assert_eq!(s.statuses()[0].state, State::Failed as i32);
        assert!(s.statuses()[0].detail.contains("gave up after 3"));

        let r = s.due(now).expect("next runtime");
        assert_eq!(r.key, VCREDIST_ARM64);
        s.finished(VCREDIST_ARM64, Outcome::BadSignature("signed by \"CN=x\"".into()), None, now);
        assert_eq!(s.statuses()[1].state, State::Failed as i32);
        assert!(s.statuses()[1].detail.starts_with("not run:"));
    }

    #[test]
    fn success_needs_a_detection_and_restart_is_reported() {
        let mut s = Scheduler::new(0);
        let r = s.due(START_DELAY).unwrap();
        s.finished(r.key, Outcome::Installed, None, START_DELAY);
        assert_eq!(s.statuses()[0].state, State::Pending as i32, "installer said yes but nothing is there");
        let r = s.due(START_DELAY + 1).unwrap();
        assert_eq!(r.key, VCREDIST_ARM64);
        s.finished(r.key, Outcome::RestartNeeded, Some("14.44".into()), START_DELAY + 1);
        let st = &s.statuses()[1];
        assert_eq!((st.state, st.version.as_str()), (State::Installed as i32, "14.44"));
        assert!(st.detail.contains("restart"));
        assert!(s.summary().contains("vcredist-arm64 installed 14.44"), "{}", s.summary());
    }

    #[test]
    fn a_removed_runtime_is_installed_again() {
        let mut s = Scheduler::new(0);
        s.detected(DIRECTX, Some("June 2010".into()));
        s.detected(DIRECTX, None);
        assert_eq!(s.statuses()[3].state, State::Pending as i32);
    }
}
