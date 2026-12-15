//! Windows toasts for the host (notifications.v1, docs/06 "Session agent:
//! notifications"): the platform-neutral parts.
//!
//! The Win32 side (`win_notify`) reads the notification centre with WinRT's
//! `UserNotificationListener` on its own thread and hands this module a
//! full list each poll ([`Poll`]). This module turns raw toasts into
//! capped, plain-text [`Notification`]s ([`convert`]), answers
//! `WatchNotifications` with the list, sends the host what changed
//! (`Notification` for a new id, `NotificationRemoved` for one that left)
//! and remembers which ids it listed, so `ActivateNotification` and
//! `DismissNotification` only ever act on a toast the agent itself reported.

use std::collections::{BTreeMap, BTreeSet};

use proto::v1::envelope::Body;
use proto::v1::{Notification, NotificationAccess, NotificationList, NotificationRemoved};

/// Toasts listed at most (the newest).
pub const MAX_LISTED: usize = 64;
/// Text limits in UTF-8 bytes; longer text is cut at a character boundary.
pub const MAX_TITLE_BYTES: usize = 512;
pub const MAX_BODY_BYTES: usize = 2048;
pub const MAX_APP_NAME_BYTES: usize = 256;
/// AUMIDs and program keys longer than this are dropped (left empty).
pub const MAX_KEY_BYTES: usize = 1024;
/// A sender logo larger than this is left out.
pub const MAX_IMAGE_BYTES: usize = 64 * 1024;
pub const MAX_DETAIL_BYTES: usize = 256;
/// `WatchNotifications` requests waiting for the first poll at most.
pub const MAX_PENDING: usize = 8;

const PNG_MAGIC: &[u8] = b"\x89PNG\r\n\x1a\n";

/// One toast as Windows reports it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RawToast {
    /// `UserNotification.Id`.
    pub id: u32,
    /// `AppInfo.AppUserModelId` (may be empty: AppInfo can fail).
    pub aumid: String,
    /// `AppInfo.DisplayInfo.DisplayName`.
    pub app_name: String,
    /// The ToastGeneric binding's text elements, in order.
    pub texts: Vec<String>,
    /// `CreationTime` as Unix milliseconds.
    pub created_unix_ms: i64,
    /// `AppInfo.DisplayInfo.GetLogo`, if it could be read.
    pub logo: Option<Vec<u8>>,
}

/// One read of the notification centre.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Poll {
    Toasts(Vec<RawToast>),
    /// The user or policy denied notification access.
    Denied(String),
    /// The listener could not be used.
    Unavailable(String),
}

/// What the toast thread is asked to do.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ToastCommand {
    /// Start or stop polling.
    Watch(bool),
    /// Read the list now (a host is waiting for it).
    PollNow,
    /// Take a toast out of the notification centre.
    Remove(u32),
}

/// Plain text: no control characters (line breaks kept when `lines`, at
/// most one in a row), no bidi overrides or zero-width characters, trimmed,
/// at most `max` bytes.
pub fn plain(s: &str, max: usize, lines: bool) -> String {
    let mut out = String::new();
    for c in s.chars() {
        let c = match c {
            '\r' => '\n',
            '\t' => ' ',
            c => c,
        };
        let c = if c == '\n' {
            let sep = if lines { '\n' } else { ' ' };
            if out.is_empty() || out.ends_with(sep) {
                continue;
            }
            sep
        } else if c.is_control() || is_invisible(c) {
            continue;
        } else {
            c
        };
        if out.len() + c.len_utf8() > max {
            break;
        }
        out.push(c);
    }
    out.trim().to_owned()
}

/// Bidi embeddings, overrides and isolates, and zero-width characters:
/// they can make shown text read differently from what it is.
fn is_invisible(c: char) -> bool {
    matches!(c, '\u{200B}'..='\u{200F}' | '\u{202A}'..='\u{202E}' | '\u{2060}'..='\u{2069}' | '\u{FEFF}')
}

/// A key (AUMID, program key) as sent: unchanged, or empty when it is too
/// long or holds characters no real key has.
pub fn key(s: &str) -> String {
    let s = s.trim();
    if s.len() > MAX_KEY_BYTES || s.chars().any(|c| c.is_control() || c == '"' || is_invisible(c)) {
        return String::new();
    }
    s.to_owned()
}

/// A raw toast as the host gets it, or None when it has nothing to show
/// (no id, no text).
pub fn convert(raw: &RawToast) -> Option<Notification> {
    if raw.id == 0 {
        return None;
    }
    let mut texts = raw.texts.iter().map(|t| plain(t, MAX_BODY_BYTES, true)).filter(|t| !t.is_empty());
    let title = plain(&texts.next().unwrap_or_default(), MAX_TITLE_BYTES, false);
    let body = plain(&texts.collect::<Vec<_>>().join("\n"), MAX_BODY_BYTES, true);
    if title.is_empty() && body.is_empty() {
        return None;
    }
    let image_png = raw
        .logo
        .as_ref()
        .filter(|png| png.len() <= MAX_IMAGE_BYTES && png.starts_with(PNG_MAGIC))
        .cloned()
        .unwrap_or_default();
    Some(Notification {
        id: u64::from(raw.id),
        app_key: key(&raw.aumid),
        app_name: plain(&raw.app_name, MAX_APP_NAME_BYTES, false),
        title,
        body,
        created_unix_ms: raw.created_unix_ms.max(0),
        image_png,
        ..Default::default()
    })
}

/// The host's watch and the toasts last reported to it.
#[derive(Debug, Default)]
pub struct Notifications {
    watching: bool,
    /// By id: what the host was told about.
    listed: BTreeMap<u64, Notification>,
    /// Seqs of `WatchNotifications` waiting for a poll.
    pending: Vec<u64>,
    access: NotificationAccess,
    detail: String,
    /// Ids the host activated or dismissed: Windows removes them on the toast
    /// thread, so a poll may still list them. Skipped until Windows stops.
    taken: BTreeSet<u64>,
}

impl Notifications {
    pub fn watching(&self) -> bool {
        self.watching
    }

    pub fn access(&self) -> NotificationAccess {
        self.access
    }

    /// The host went away (pipe reconnect, or a new host's Hello): stop.
    pub fn reset(&mut self) -> Option<ToastCommand> {
        self.pending.clear();
        self.listed.clear();
        self.taken.clear();
        std::mem::take(&mut self.watching).then_some(ToastCommand::Watch(false))
    }

    /// `WatchNotifications` with seq `seq`. Returns replies to send now
    /// (`(reply_to, body)`) and commands for the toast thread. Enabling
    /// replies after the next poll ([`Self::polled`]).
    pub fn watch(&mut self, seq: u64, enabled: bool) -> (Vec<(u64, Body)>, Vec<ToastCommand>) {
        if enabled {
            if self.pending.len() >= MAX_PENDING {
                let busy = proto::v1::Error { code: proto::v1::error::Code::Busy as i32, message: "too many WatchNotifications waiting".into() };
                return (vec![(seq, Body::Error(busy))], Vec::new());
            }
            self.pending.push(seq);
            let mut cmds = Vec::new();
            if !self.watching {
                self.watching = true;
                cmds.push(ToastCommand::Watch(true));
            }
            cmds.push(ToastCommand::PollNow);
            return (Vec::new(), cmds);
        }
        // Stopping: anyone still waiting gets what is known, then the Ack.
        let mut replies: Vec<(u64, Body)> = std::mem::take(&mut self.pending).into_iter().map(|p| (p, Body::NotificationList(self.list()))).collect();
        replies.push((seq, Body::Ack(proto::v1::Ack {})));
        self.listed.clear();
        self.taken.clear();
        let cmds = if std::mem::take(&mut self.watching) { vec![ToastCommand::Watch(false)] } else { Vec::new() };
        (replies, cmds)
    }

    fn list(&self) -> NotificationList {
        let mut notifications: Vec<Notification> = self.listed.values().cloned().collect();
        notifications.sort_by_key(|n| (n.created_unix_ms, n.id));
        NotificationList { access: self.access as i32, notifications, detail: self.detail.clone() }
    }

    /// A poll's result. `enrich` fills in what needs the rest of the agent
    /// (icon id, program key) for toasts the host has not heard of. Returns
    /// `(reply_to, body)` pairs: replies to waiting `WatchNotifications`
    /// (reply_to ≠ 0) or events (reply_to = 0).
    pub fn polled(&mut self, poll: Poll, mut enrich: impl FnMut(&mut Notification)) -> Vec<(u64, Body)> {
        if !self.watching {
            return Vec::new();
        }
        let mut now: BTreeMap<u64, Notification> = match poll {
            Poll::Toasts(raw) => {
                self.access = NotificationAccess::Allowed;
                self.detail.clear();
                let mut all: Vec<Notification> = raw.iter().filter_map(convert).collect();
                all.sort_by_key(|n| std::cmp::Reverse((n.created_unix_ms, n.id)));
                all.dedup_by_key(|n| n.id);
                let mut kept = BTreeMap::new();
                for n in all {
                    if kept.len() >= MAX_LISTED {
                        break;
                    }
                    kept.entry(n.id).or_insert(n);
                }
                kept
            }
            Poll::Denied(why) => {
                self.access = NotificationAccess::Denied;
                self.detail = plain(&why, MAX_DETAIL_BYTES, false);
                BTreeMap::new()
            }
            Poll::Unavailable(why) => {
                self.access = NotificationAccess::Unavailable;
                self.detail = plain(&why, MAX_DETAIL_BYTES, false);
                BTreeMap::new()
            }
        };
        // Taken ids Windows still lists stay hidden; the rest are gone for good.
        self.taken.retain(|id| now.remove(id).is_some());
        let mut out = Vec::new();
        let mut next = BTreeMap::new();
        let mut added = Vec::new();
        for (id, mut n) in now {
            match self.listed.remove(&id) {
                Some(old) => {
                    next.insert(id, old);
                }
                None => {
                    enrich(&mut n);
                    added.push(n.clone());
                    next.insert(id, n);
                }
            }
        }
        let removed: Vec<u64> = std::mem::take(&mut self.listed).into_keys().collect();
        self.listed = next;
        if !self.pending.is_empty() {
            // The waiting hosts get the whole list; it covers the changes.
            let list = self.list();
            return std::mem::take(&mut self.pending).into_iter().map(|p| (p, Body::NotificationList(list.clone()))).collect();
        }
        for id in removed {
            out.push((0, Body::NotificationRemoved(NotificationRemoved { id })));
        }
        added.sort_by_key(|n| (n.created_unix_ms, n.id));
        out.extend(added.into_iter().map(|n| (0, Body::Notification(n))));
        out
    }

    /// For `ActivateNotification` / `DismissNotification`: the toast, now
    /// forgotten (Windows removes it; the host already knows), or None for
    /// an id the agent never listed.
    pub fn take(&mut self, id: u64) -> Option<Notification> {
        if !self.watching {
            return None;
        }
        let n = self.listed.remove(&id)?;
        if self.taken.len() < MAX_LISTED {
            self.taken.insert(id);
        }
        Some(n)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn toast(id: u32, created: i64, texts: &[&str]) -> RawToast {
        RawToast {
            id,
            aumid: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App".into(),
            app_name: "Notepad".into(),
            texts: texts.iter().map(|t| t.to_string()).collect(),
            created_unix_ms: created,
            logo: None,
        }
    }

    fn ids(out: &[(u64, Body)]) -> Vec<String> {
        out.iter()
            .map(|(r, b)| match b {
                Body::Notification(n) => format!("+{}", n.id),
                Body::NotificationRemoved(n) => format!("-{}", n.id),
                Body::NotificationList(l) => format!("list@{r}:{:?}", l.notifications.iter().map(|n| n.id).collect::<Vec<_>>()),
                Body::Ack(_) => format!("ack@{r}"),
                other => format!("{other:?}"),
            })
            .collect()
    }

    #[test]
    fn converts_to_capped_plain_text() {
        let n = convert(&toast(7, 1_000, &["Saved\u{202E}txt.exe", "line one\r\n\r\n\u{0007}line two", "", "three"])).unwrap();
        assert_eq!(n.id, 7);
        assert_eq!(n.title, "Savedtxt.exe");
        assert_eq!(n.body, "line one\nline two\nthree");
        assert_eq!(n.app_name, "Notepad");
        assert_eq!(n.app_key, "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App");
        assert_eq!(n.created_unix_ms, 1_000);

        let long = "é".repeat(600); // 1200 bytes
        let n = convert(&toast(8, -5, &[&long, &"x".repeat(5000)])).unwrap();
        assert_eq!(n.title.len(), 512, "cut at a character boundary");
        assert!(n.title.chars().all(|c| c == 'é'));
        assert_eq!(n.body.len(), MAX_BODY_BYTES);
        assert_eq!(n.created_unix_ms, 0, "no negative times");

        assert!(convert(&toast(0, 1, &["no id"])).is_none());
        assert!(convert(&toast(9, 1, &["  ", "\u{200B}"])).is_none(), "nothing to show");
        let title_only = convert(&toast(9, 1, &["Title\nwith a break"])).unwrap();
        assert_eq!(title_only.title, "Title with a break");
    }

    #[test]
    fn keys_and_images_are_dropped_when_odd() {
        let mut t = toast(1, 1, &["hi"]);
        t.aumid = "evil\"key".into();
        t.logo = Some(b"GIF89a".to_vec());
        let n = convert(&t).unwrap();
        assert_eq!(n.app_key, "");
        assert!(n.image_png.is_empty());
        t.aumid = "a".repeat(MAX_KEY_BYTES + 1);
        let mut png = PNG_MAGIC.to_vec();
        png.extend([0u8; 16]);
        t.logo = Some(png.clone());
        let n = convert(&t).unwrap();
        assert_eq!(n.app_key, "");
        assert_eq!(n.image_png, png);
        png.resize(MAX_IMAGE_BYTES + 1, 0);
        t.logo = Some(png);
        assert!(convert(&t).unwrap().image_png.is_empty());
    }

    #[test]
    fn taken_toasts_stay_hidden_until_windows_drops_them() {
        let mut n = Notifications::default();
        n.watch(1, true);
        n.polled(Poll::Toasts(vec![toast(1, 10, &["a"]), toast(2, 20, &["b"])]), |_| {});
        assert!(n.take(1).is_some());
        assert!(n.take(1).is_none(), "once");
        // The toast thread polled before it removed toast 1: no re-announce.
        assert!(n.polled(Poll::Toasts(vec![toast(1, 10, &["a"]), toast(2, 20, &["b"])]), |_| {}).is_empty());
        n.watch(2, true);
        let out = n.polled(Poll::Toasts(vec![toast(1, 10, &["a"]), toast(2, 20, &["b"])]), |_| {});
        assert_eq!(ids(&out), ["list@2:[2]"], "a new watcher does not see it either");
        // Windows dropped it; if the id ever came back it would be a new toast.
        assert!(n.polled(Poll::Toasts(vec![toast(2, 20, &["b"])]), |_| {}).is_empty());
        assert_eq!(ids(&n.polled(Poll::Toasts(vec![toast(2, 20, &["b"]), toast(1, 30, &["a2"])]), |_| {})), ["+1"]);
    }

    #[test]
    fn watch_replies_after_the_first_poll_then_sends_changes() {
        let mut n = Notifications::default();
        assert!(n.polled(Poll::Toasts(vec![toast(1, 1, &["a"])]), |_| {}).is_empty(), "not watching");
        let (now, cmds) = n.watch(5, true);
        assert!(now.is_empty());
        assert_eq!(cmds, vec![ToastCommand::Watch(true), ToastCommand::PollNow]);
        let mut enriched = 0;
        let out = n.polled(Poll::Toasts(vec![toast(2, 20, &["b"]), toast(1, 10, &["a"])]), |x| {
            x.icon_id = 99;
            enriched += 1;
        });
        assert_eq!(ids(&out), ["list@5:[1, 2]"], "oldest first");
        assert_eq!(enriched, 2);
        let Body::NotificationList(l) = &out[0].1 else { panic!() };
        assert_eq!(l.access, NotificationAccess::Allowed as i32);
        assert!(l.notifications.iter().all(|x| x.icon_id == 99));

        // Unchanged: nothing. One gone, one new: removal first, then the toast.
        assert!(n.polled(Poll::Toasts(vec![toast(1, 10, &["a"]), toast(2, 20, &["b"])]), |_| {}).is_empty());
        let out = n.polled(Poll::Toasts(vec![toast(2, 20, &["b"]), toast(3, 30, &["c"])]), |_| enriched += 1);
        assert_eq!(ids(&out), ["-1", "+3"]);
        assert_eq!(enriched, 3, "only new toasts are enriched");

        // Watching again (a second short connection): the list again, no events.
        let (_, cmds) = n.watch(6, true);
        assert_eq!(cmds, vec![ToastCommand::PollNow]);
        let out = n.polled(Poll::Toasts(vec![toast(3, 30, &["c"]), toast(4, 40, &["d"])]), |_| {});
        assert_eq!(ids(&out), ["list@6:[3, 4]"]);
    }

    #[test]
    fn denied_access_empties_the_list() {
        let mut n = Notifications::default();
        n.watch(1, true);
        n.polled(Poll::Toasts(vec![toast(1, 1, &["a"])]), |_| {});
        let out = n.polled(Poll::Denied("Access denied by the user".into()), |_| {});
        assert_eq!(ids(&out), ["-1"]);
        assert_eq!(n.access(), NotificationAccess::Denied);
        n.watch(2, true);
        let out = n.polled(Poll::Unavailable("Class not registered\u{0}".into()), |_| {});
        let Body::NotificationList(l) = &out[0].1 else { panic!() };
        assert_eq!(l.access, NotificationAccess::Unavailable as i32);
        assert_eq!(l.detail, "Class not registered");
        assert!(l.notifications.is_empty());
    }

    #[test]
    fn caps_the_list_at_the_newest() {
        let mut n = Notifications::default();
        n.watch(1, true);
        let many: Vec<RawToast> = (1..=100).map(|i| toast(i, i64::from(i), &["t"])).collect();
        let out = n.polled(Poll::Toasts(many), |_| {});
        let Body::NotificationList(l) = &out[0].1 else { panic!() };
        assert_eq!(l.notifications.len(), MAX_LISTED);
        assert_eq!(l.notifications[0].id, 37);
        assert_eq!(l.notifications.last().unwrap().id, 100);
    }

    #[test]
    fn stop_reset_and_take() {
        let mut n = Notifications::default();
        let (replies, cmds) = n.watch(1, false);
        assert_eq!(ids(&replies), ["ack@1"]);
        assert!(cmds.is_empty(), "was not watching");
        n.watch(2, true);
        // Stopping while a watch waits: it gets the (empty) list first.
        let (replies, cmds) = n.watch(3, false);
        assert_eq!(ids(&replies), ["list@2:[]", "ack@3"]);
        assert_eq!(cmds, vec![ToastCommand::Watch(false)]);

        n.watch(4, true);
        n.polled(Poll::Toasts(vec![toast(1, 1, &["a"]), toast(2, 2, &["b"])]), |_| {});
        assert_eq!(n.take(1).map(|x| x.id), Some(1));
        assert!(n.take(1).is_none(), "once");
        assert!(n.take(77).is_none(), "never listed");
        // Windows removed it: no NotificationRemoved for the host, which acted on it.
        assert!(n.polled(Poll::Toasts(vec![toast(2, 2, &["b"])]), |_| {}).is_empty());
        assert_eq!(n.reset(), Some(ToastCommand::Watch(false)));
        assert!(n.take(2).is_none(), "forgotten with the host");
        assert_eq!(n.reset(), None);
    }

    #[test]
    fn too_many_waiting_watches_are_refused() {
        let mut n = Notifications::default();
        for seq in 0..MAX_PENDING as u64 {
            assert!(n.watch(seq + 1, true).0.is_empty());
        }
        let (replies, cmds) = n.watch(99, true);
        assert!(matches!(&replies[..], [(99, Body::Error(e))] if e.code == proto::v1::error::Code::Busy as i32));
        assert!(cmds.is_empty());
    }
}
