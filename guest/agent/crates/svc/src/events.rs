//! Windows' event log for the host (events.v1, agent 0.0.30; docs/06
//! "Service: Windows event log"). Sans-IO: request checks, the XPath query,
//! level mapping, cutting and cleaning text, batching and the live rate cap.
//! The Windows side (`win/eventlog.rs`) reads the log and hands back
//! [`RawEvent`]s.

use std::time::{Duration, Instant};

use proto::v1::{EventLevel, GuestEvent, GuestEvents, WatchEvents};

/// Channels a host may ask for. `Seemless` is the service's own log lines;
/// the others are Windows event log channels. Never `Security`.
pub const CHANNELS: [&str; 4] = ["System", "Application", "Setup", "Seemless"];
/// The service's own log lines as a channel.
pub const OWN_LOG: &str = "Seemless";
/// Channels when the host names none.
pub const DEFAULT_CHANNELS: [&str; 2] = ["System", "Application"];
pub const DEFAULT_BACKLOG: u32 = 1000;
pub const MAX_BACKLOG: u32 = 5000;
/// Events per `GuestEvents`.
pub const MAX_BATCH: usize = 64;
/// Bytes of text per `GuestEvents` (a rough sum of the strings).
pub const MAX_BATCH_BYTES: usize = 256 * 1024;
pub const MAX_MESSAGE: usize = 2048;
pub const MAX_NAME: usize = 128;
/// Live events per second; the backlog is not counted.
pub const LIVE_RATE: u32 = 200;
/// How often the Windows side looks for new events.
pub const POLL: Duration = Duration::from_millis(500);
/// Providers whose metadata the Windows side keeps open.
pub const MAX_PUBLISHERS: usize = 256;

/// A checked `WatchEvents` with `watch` set.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Spec {
    /// The most verbose level wanted, 1 (critical) … 5 (verbose).
    pub min_level: u8,
    /// Windows channels to read (without `Seemless`), in the order asked.
    pub channels: Vec<String>,
    /// Send the service's own log lines (channel `Seemless`).
    pub own_log: bool,
    pub since_boot: bool,
    pub backlog: u32,
}

/// Checks a request. `Ok(None)`: stop watching.
pub fn validate(w: &WatchEvents) -> Result<Option<Spec>, String> {
    if !w.watch {
        return Ok(None);
    }
    let min_level = match EventLevel::try_from(w.min_level) {
        Ok(EventLevel::Unspecified) => 4,
        Ok(l) => l as u8,
        Err(_) => return Err(format!("unknown level {}", w.min_level)),
    };
    if w.channels.len() > CHANNELS.len() {
        return Err("too many channels".into());
    }
    let mut channels = Vec::new();
    let mut own_log = false;
    let asked: Vec<&str> = if w.channels.is_empty() { DEFAULT_CHANNELS.to_vec() } else { w.channels.iter().map(String::as_str).collect() };
    for c in asked {
        let Some(known) = CHANNELS.iter().find(|k| k.eq_ignore_ascii_case(c)) else {
            return Err(format!("channel {:?} is not one of {}", c.chars().take(64).collect::<String>(), CHANNELS.join(", ")));
        };
        if *known == OWN_LOG {
            own_log = true;
        } else if !channels.iter().any(|x: &String| x == known) {
            channels.push((*known).to_string());
        }
    }
    if w.backlog > MAX_BACKLOG {
        return Err(format!("backlog over {MAX_BACKLOG}"));
    }
    let backlog = if w.backlog == 0 { DEFAULT_BACKLOG } else { w.backlog };
    Ok(Some(Spec { min_level, channels, own_log, since_boot: w.since_boot, backlog }))
}

/// The XPath filter for `EvtQuery`: levels up to `min_level` (Windows'
/// level 0, LogAlways, with information), then optionally records after
/// `after` and events no older than `within_ms`.
pub fn query(min_level: u8, after: Option<u64>, within_ms: Option<u64>) -> String {
    let mut levels: Vec<String> = (1..=min_level.clamp(1, 5)).map(|l| format!("Level={l}")).collect();
    if min_level >= 4 {
        levels.push("Level=0".into());
    }
    let mut parts = vec![format!("({})", levels.join(" or "))];
    if let Some(a) = after {
        parts.push(format!("EventRecordID>{a}"));
    }
    if let Some(ms) = within_ms {
        parts.push(format!("TimeCreated[timediff(@SystemTime) <= {ms}]"));
    }
    format!("*[System[{}]]", parts.join(" and "))
}

/// Windows' level byte → the protocol's (0 LogAlways = information; above
/// 5 are provider-defined and count as verbose).
pub fn level(windows: u8) -> EventLevel {
    match windows {
        1 => EventLevel::Critical,
        2 => EventLevel::Error,
        3 => EventLevel::Warning,
        0 | 4 => EventLevel::Information,
        _ => EventLevel::Verbose,
    }
}

/// Whether an event of Windows level `windows` is wanted at `min_level`.
pub fn wanted(windows: u8, min_level: u8) -> bool {
    (level(windows) as u8) <= min_level
}

/// Cuts at `max` bytes on a character boundary (adding `…` when cut) and
/// replaces control characters by spaces (line breaks and tabs kept when
/// `lines`). Trailing white space goes.
pub fn clean(s: &str, max: usize, lines: bool) -> String {
    let mapped: String = s
        .chars()
        .filter(|&c| c != '\r')
        .map(|c| match c {
            '\n' | '\t' if lines => c,
            c if c.is_control() => ' ',
            c => c,
        })
        .collect();
    let mapped = mapped.trim_end();
    if mapped.len() <= max {
        return mapped.to_string();
    }
    let mut end = max.saturating_sub('…'.len_utf8());
    while !mapped.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}…", mapped[..end].trim_end())
}

/// The message for an event whose provider has no message text: the
/// values of its `<Data>` elements from the event's XML, `Name=value`,
/// joined by "; " (entities decoded; empty when there are none).
pub fn data_text(xml: &str) -> String {
    let mut parts = Vec::new();
    let mut rest = xml;
    while let Some(start) = rest.find("<Data") {
        rest = &rest[start + 5..];
        let Some(gt) = rest.find('>') else { break };
        let attrs = &rest[..gt];
        if attrs.ends_with('/') {
            rest = &rest[gt + 1..];
            continue;
        }
        let body_start = gt + 1;
        let Some(end) = rest[body_start..].find("</Data>") else { break };
        let value = unescape(rest[body_start..body_start + end].trim());
        let name = attrs.split("Name=").nth(1).and_then(|n| n.trim_start().strip_prefix(['\'', '"'])).and_then(|n| n.split(['\'', '"']).next()).unwrap_or("");
        if !value.is_empty() {
            parts.push(if name.is_empty() { value } else { format!("{name}={value}") });
        }
        rest = &rest[body_start + end + 7..];
        if parts.len() >= 32 {
            break;
        }
    }
    parts.join("; ")
}

fn unescape(s: &str) -> String {
    s.replace("&lt;", "<").replace("&gt;", ">").replace("&quot;", "\"").replace("&apos;", "'").replace("&amp;", "&")
}

/// Windows FILETIME (100 ns since 1601) → Unix milliseconds.
pub fn filetime_to_unix_ms(ft: u64) -> i64 {
    (ft as i64 - 116_444_736_000_000_000) / 10_000
}

/// One event as the Windows side read it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RawEvent {
    pub record_id: u64,
    pub channel: String,
    pub provider: String,
    pub event_id: u32,
    /// Windows' level byte.
    pub level: u8,
    pub time_unix_ms: i64,
    pub message: String,
    pub backlog: bool,
}

impl RawEvent {
    fn to_proto(&self) -> GuestEvent {
        GuestEvent {
            record_id: self.record_id,
            channel: clean(&self.channel, MAX_NAME, false),
            provider: clean(&self.provider, MAX_NAME, false),
            event_id: self.event_id,
            level: level(self.level) as i32,
            time_unix_ms: self.time_unix_ms,
            message: clean(&self.message, MAX_MESSAGE, true),
            backlog: self.backlog,
        }
    }
}

/// Keeps the newest `n` events of a backlog read newest first, returned
/// oldest first.
pub fn trim_backlog(mut newest_first: Vec<RawEvent>, n: u32) -> Vec<RawEvent> {
    newest_first.truncate(n as usize);
    newest_first.reverse();
    newest_first
}

/// Merges per-channel backlogs (each oldest first) by time, keeping the
/// newest `n` overall.
pub fn merge_backlogs(lists: Vec<Vec<RawEvent>>, n: u32) -> Vec<RawEvent> {
    let mut all: Vec<RawEvent> = lists.into_iter().flatten().collect();
    all.sort_by_key(|e| (e.time_unix_ms, e.record_id));
    let skip = all.len().saturating_sub(n as usize);
    all.drain(..skip);
    all
}

/// Cleans, rate-caps and batches events for the host.
#[derive(Debug)]
pub struct Pacer {
    window_start: Instant,
    window_count: u32,
    dropped: u32,
    backlog_done_sent: bool,
}

impl Pacer {
    pub fn new(now: Instant) -> Self {
        Self { window_start: now, window_count: 0, dropped: 0, backlog_done_sent: false }
    }

    /// Live events dropped and not reported yet.
    pub fn pending_dropped(&self) -> u32 {
        self.dropped
    }

    /// The messages for `events` (backlog events are never dropped; live
    /// ones over [`LIVE_RATE`] per second are counted in the next
    /// message's `dropped`). `backlog_done` marks the end of the backlog
    /// (sent once).
    pub fn admit(&mut self, events: Vec<RawEvent>, backlog_done: bool, now: Instant) -> Vec<GuestEvents> {
        if now.duration_since(self.window_start) >= Duration::from_secs(1) {
            self.window_start = now;
            self.window_count = 0;
        }
        let mut kept = Vec::new();
        for e in events {
            if !e.backlog {
                if self.window_count >= LIVE_RATE {
                    self.dropped = self.dropped.saturating_add(1);
                    continue;
                }
                self.window_count += 1;
            }
            kept.push(e.to_proto());
        }
        let done = backlog_done && !self.backlog_done_sent;
        if done {
            self.backlog_done_sent = true;
        }
        let mut out = Vec::new();
        let mut batch = GuestEvents::default();
        let mut bytes = 0usize;
        for e in kept {
            let size = e.message.len() + e.provider.len() + e.channel.len() + 32;
            if !batch.events.is_empty() && (batch.events.len() >= MAX_BATCH || bytes + size > MAX_BATCH_BYTES) {
                out.push(std::mem::take(&mut batch));
                bytes = 0;
            }
            bytes += size;
            batch.events.push(e);
        }
        if !batch.events.is_empty() || done || (self.dropped > 0 && !out.is_empty()) {
            out.push(batch);
        }
        if let Some(first) = out.first_mut() {
            first.dropped = std::mem::take(&mut self.dropped);
        }
        if done {
            if let Some(last) = out.last_mut() {
                last.backlog_done = true;
            }
        }
        out
    }
}

/// The service's own log line as an event (channel `Seemless`): failures
/// and refusals as warnings, the rest information.
pub fn own_log_event(line: &str, time_unix_ms: i64) -> RawEvent {
    let lower = line.to_ascii_lowercase();
    let warn = ["fail", "error", "refused", "denied", "not allowed", "can't", "cannot"].iter().any(|w| lower.contains(w));
    RawEvent {
        record_id: 0,
        channel: OWN_LOG.into(),
        provider: "seemless-agent-svc".into(),
        event_id: 0,
        level: if warn { 3 } else { 4 },
        time_unix_ms,
        message: line.to_string(),
        backlog: false,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn watch(level: EventLevel, channels: &[&str]) -> WatchEvents {
        WatchEvents { watch: true, min_level: level as i32, channels: channels.iter().map(|s| s.to_string()).collect(), since_boot: true, backlog: 0 }
    }

    fn raw(id: u64, level: u8, backlog: bool) -> RawEvent {
        RawEvent { record_id: id, channel: "System".into(), provider: "Kernel-General".into(), event_id: 12, level, time_unix_ms: id as i64, message: format!("event {id}"), backlog }
    }

    #[test]
    fn requests_are_checked() {
        let s = validate(&watch(EventLevel::Unspecified, &[])).unwrap().unwrap();
        assert_eq!(s, Spec { min_level: 4, channels: vec!["System".into(), "Application".into()], own_log: false, since_boot: true, backlog: DEFAULT_BACKLOG });
        let s = validate(&watch(EventLevel::Verbose, &["setup", "Seemless", "System", "system"])).unwrap().unwrap();
        assert_eq!(s.channels, vec!["Setup".to_string(), "System".to_string()]);
        assert!(s.own_log);
        assert_eq!(s.min_level, 5);
        assert!(validate(&watch(EventLevel::Error, &["Security"])).is_err());
        assert!(validate(&watch(EventLevel::Error, &["Microsoft-Windows-Sysmon/Operational"])).is_err());
        assert!(validate(&watch(EventLevel::Error, &["System", "System", "System", "System", "System"])).is_err());
        let mut w = watch(EventLevel::Error, &[]);
        w.min_level = 9;
        assert!(validate(&w).is_err());
        w.min_level = 2;
        w.backlog = MAX_BACKLOG + 1;
        assert!(validate(&w).is_err());
        assert_eq!(validate(&WatchEvents::default()).unwrap(), None);
    }

    #[test]
    fn query_text() {
        assert_eq!(query(2, None, None), "*[System[(Level=1 or Level=2)]]");
        assert_eq!(query(4, Some(77), None), "*[System[(Level=1 or Level=2 or Level=3 or Level=4 or Level=0) and EventRecordID>77]]");
        assert_eq!(query(1, None, Some(5000)), "*[System[(Level=1) and TimeCreated[timediff(@SystemTime) <= 5000]]]");
    }

    #[test]
    fn levels() {
        assert_eq!(level(0), EventLevel::Information);
        assert_eq!(level(1), EventLevel::Critical);
        assert_eq!(level(5), EventLevel::Verbose);
        assert_eq!(level(200), EventLevel::Verbose);
        assert!(wanted(0, 4));
        assert!(!wanted(0, 3));
        assert!(wanted(3, 3));
        assert!(!wanted(5, 4));
    }

    #[test]
    fn text_is_cut_and_cleaned() {
        assert_eq!(clean("a\u{1b}[31mb\r\nc\td\u{7}", 100, true), "a [31mb\nc\td");
        assert_eq!(clean("a\nb\tc", 100, false), "a b c");
        let long = "é".repeat(2000); // 4000 bytes
        let c = clean(&long, MAX_MESSAGE, true);
        assert!(c.len() <= MAX_MESSAGE, "{}", c.len());
        assert!(c.ends_with('…'));
        assert_eq!(clean("abc", 3, true), "abc");
        assert_eq!(clean("abcd", 3, true), "…");
    }

    #[test]
    fn backlog_merge_keeps_the_newest() {
        let sys = trim_backlog(vec![raw(9, 4, true), raw(5, 4, true), raw(1, 4, true)], 2);
        assert_eq!(sys.iter().map(|e| e.record_id).collect::<Vec<_>>(), vec![5, 9]);
        let app = vec![raw(3, 2, true), raw(7, 2, true)];
        let m = merge_backlogs(vec![sys, app], 3);
        assert_eq!(m.iter().map(|e| e.record_id).collect::<Vec<_>>(), vec![5, 7, 9]);
    }

    #[test]
    fn batches_and_rate_cap() {
        let t = Instant::now();
        let mut p = Pacer::new(t);
        // A big backlog is all sent, in batches of 64, done on the last.
        let backlog: Vec<RawEvent> = (1..=150).map(|i| raw(i, 4, true)).collect();
        let out = p.admit(backlog, true, t);
        assert_eq!(out.iter().map(|b| b.events.len()).collect::<Vec<_>>(), vec![64, 64, 22]);
        assert!(out[2].backlog_done && !out[0].backlog_done);
        // Done is sent once.
        assert!(p.admit(Vec::new(), true, t).is_empty());
        // Live: 200 a second, the rest counted in the next message.
        let live: Vec<RawEvent> = (1..=250).map(|i| raw(1000 + i, 2, false)).collect();
        let out = p.admit(live, false, t);
        assert_eq!(out.iter().map(|b| b.events.len()).sum::<usize>(), 200);
        assert_eq!(out[0].dropped, 50);
        // Still over in the same second: counted, and reported with the
        // next message.
        assert!(p.admit(vec![raw(1999, 2, false)], false, t).is_empty());
        assert_eq!(p.pending_dropped(), 1);
        let out = p.admit(vec![raw(2000, 2, false)], false, t + Duration::from_millis(1100));
        assert_eq!(out.len(), 1);
        assert_eq!(out[0].dropped, 1);
        assert_eq!(out[0].events.len(), 1);
        assert_eq!(p.pending_dropped(), 0);
    }

    #[test]
    fn empty_backlog_still_says_done() {
        let t = Instant::now();
        let mut p = Pacer::new(t);
        let out = p.admit(Vec::new(), true, t);
        assert_eq!(out.len(), 1);
        assert!(out[0].backlog_done && out[0].events.is_empty());
    }

    #[test]
    fn events_are_cleaned_for_the_host() {
        let t = Instant::now();
        let mut p = Pacer::new(t);
        let mut e = raw(1, 1, false);
        e.provider = "P\u{0}x".repeat(100);
        e.message = "m".repeat(5000);
        let out = p.admit(vec![e], false, t);
        let g = &out[0].events[0];
        assert!(g.provider.len() <= MAX_NAME && !g.provider.contains('\0'));
        assert!(g.message.len() <= MAX_MESSAGE);
        assert_eq!(g.level, EventLevel::Critical as i32);
    }

    #[test]
    fn data_fallback() {
        let xml = r#"<Event><System><Provider Name='x'/></System><EventData><Data Name='param1'>Windows Update</Data><Data Name="param2">running &amp; ok</Data><Data/><Data>bare</Data></EventData></Event>"#;
        assert_eq!(data_text(xml), "param1=Windows Update; param2=running & ok; bare");
        assert_eq!(data_text("<Event/>"), "");
        assert_eq!(filetime_to_unix_ms(116_444_736_000_000_000 + 10_000), 1);
    }

    #[test]
    fn own_log_levels() {
        assert_eq!(own_log_event("tools update to 0.0.30 not started: failed to open", 0).level, 3);
        assert_eq!(own_log_event("host seemless-host (protocol 1.0)", 0).level, 4);
    }
}
