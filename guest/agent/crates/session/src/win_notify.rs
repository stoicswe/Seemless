//! The toast thread (notifications.v1): reads Windows' notification centre
//! with WinRT's `UserNotificationListener` and hands each read to the main
//! loop as a [`Poll`] (docs/06 "Session agent: notifications").
//!
//! Why polling: the listener's `NotificationChanged` event needs package
//! identity (an MSIX or sparse package), which the agent does not have, so
//! the thread reads the whole list (`GetNotificationsAsync`) once a second
//! while the host watches, and [`crate::notifications::Notifications`]
//! works out what changed. Reading a few dozen toasts takes milliseconds.
//!
//! Access: `RequestAccessAsync` for an unpackaged program shows no prompt;
//! it reports what Windows' privacy setting "Notification access" (with
//! "Let desktop apps access your notifications") allows. Denied is
//! reported to the host as such, never worked around.

use std::collections::HashMap;
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::Duration;

use windows::ApplicationModel::AppInfo;
use windows::Foundation::Size;
use windows::Storage::Streams::DataReader;
use windows::UI::Notifications::Management::{UserNotificationListener, UserNotificationListenerAccessStatus};
use windows::UI::Notifications::{KnownNotificationBindings, NotificationKinds, UserNotification};
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

use crate::notifications::{Poll, RawToast, ToastCommand, MAX_IMAGE_BYTES};

/// How often the list is read while the host watches.
const POLL: Duration = Duration::from_secs(1);
/// Logo size asked for (pixels); the PNG Windows returns may differ.
const LOGO_SIZE: f32 = 64.0;
/// Logos remembered per AUMID.
const MAX_LOGOS: usize = 128;
/// Text elements read per toast.
const MAX_TEXTS: usize = 8;

/// The running toast thread.
pub struct Toasts {
    tx: Sender<ToastCommand>,
}

impl Toasts {
    pub fn send(&self, cmd: ToastCommand) {
        let _ = self.tx.send(cmd);
    }
}

/// Starts the thread. Polls go to `out` wrapped by `msg`; `log` lines too.
pub fn spawn<T: Send + 'static>(out: Sender<T>, msg: fn(Poll) -> T, log: fn(&str)) -> std::io::Result<Toasts> {
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new().name("toasts".into()).spawn(move || run(rx, out, msg, log))?;
    Ok(Toasts { tx })
}

fn run<T>(rx: Receiver<ToastCommand>, out: Sender<T>, msg: fn(Poll) -> T, log: fn(&str)) {
    // WinRT needs COM; MTA, so the blocking `join()`s are allowed here.
    let _ = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let mut reader = Reader::default();
    let mut watching = false;
    loop {
        let cmd = if watching { rx.recv_timeout(POLL) } else { rx.recv().map_err(|_| RecvTimeoutError::Disconnected) };
        let poll_now = match cmd {
            Ok(ToastCommand::Watch(on)) => {
                watching = on;
                false
            }
            Ok(ToastCommand::PollNow) => true,
            Ok(ToastCommand::Remove(id)) => {
                match reader.listener().and_then(|l| l.RemoveNotification(id).map_err(|e| e.message())) {
                    Ok(()) => log(&format!("notification {id} removed")),
                    Err(e) => log(&format!("notification {id} not removed: {e}")),
                }
                false
            }
            Err(RecvTimeoutError::Timeout) => true,
            Err(RecvTimeoutError::Disconnected) => return,
        };
        if poll_now && watching {
            let poll = reader.read(log);
            if out.send(msg(poll)).is_err() {
                return;
            }
        }
    }
}

#[derive(Default)]
struct Reader {
    listener: Option<UserNotificationListener>,
    /// The access status last logged.
    logged: Option<UserNotificationListenerAccessStatus>,
    /// AUMID → logo PNG (None: Windows had none we could use).
    logos: HashMap<String, Option<Vec<u8>>>,
}

impl Reader {
    fn listener(&mut self) -> Result<UserNotificationListener, String> {
        if let Some(l) = &self.listener {
            return Ok(l.clone());
        }
        let l = UserNotificationListener::Current().map_err(|e| format!("UserNotificationListener: {}", e.message()))?;
        self.listener = Some(l.clone());
        Ok(l)
    }

    fn read(&mut self, log: fn(&str)) -> Poll {
        let l = match self.listener() {
            Ok(l) => l,
            Err(e) => return Poll::Unavailable(e),
        };
        let status = match l.GetAccessStatus() {
            Ok(UserNotificationListenerAccessStatus::Allowed) => UserNotificationListenerAccessStatus::Allowed,
            _ => match l.RequestAccessAsync().and_then(|op| op.join()) {
                Ok(s) => s,
                Err(e) => return Poll::Unavailable(format!("RequestAccessAsync: {}", e.message())),
            },
        };
        if self.logged != Some(status) {
            self.logged = Some(status);
            log(&format!("notification access: {status:?}"));
        }
        if status != UserNotificationListenerAccessStatus::Allowed {
            let why = if status == UserNotificationListenerAccessStatus::Denied {
                "Windows denies notification access (Settings > Privacy & security > Notifications)"
            } else {
                "notification access not granted"
            };
            return Poll::Denied(why.into());
        }
        let list = match l.GetNotificationsAsync(NotificationKinds::Toast).and_then(|op| op.join()) {
            Ok(list) => list,
            Err(e) => return Poll::Unavailable(format!("GetNotificationsAsync: {}", e.message())),
        };
        let mut toasts = Vec::new();
        for n in list {
            match self.toast(&n) {
                Ok(t) => toasts.push(t),
                Err(e) => log(&format!("a notification could not be read: {e}")),
            }
        }
        if self.logos.len() > MAX_LOGOS {
            self.logos.clear();
        }
        Poll::Toasts(toasts)
    }

    fn toast(&mut self, n: &UserNotification) -> windows::core::Result<RawToast> {
        let id = n.Id()?;
        // 100 ns ticks since 1601 → Unix milliseconds.
        let created_unix_ms = n.CreationTime().map(|t| (t.UniversalTime - 116_444_736_000_000_000) / 10_000).unwrap_or(0);
        // AppInfo fails for some senders (an app that has been removed).
        let (aumid, app_name, info) = match n.AppInfo() {
            Ok(info) => {
                let aumid = info.AppUserModelId().map(|s| s.to_string()).unwrap_or_default();
                let name = info.DisplayInfo().and_then(|d| d.DisplayName()).map(|s| s.to_string()).unwrap_or_default();
                (aumid, name, Some(info))
            }
            Err(_) => (String::new(), String::new(), None),
        };
        let mut texts = Vec::new();
        let binding = n.Notification()?.Visual()?.GetBinding(&KnownNotificationBindings::ToastGeneric()?);
        if let Ok(binding) = binding {
            for t in binding.GetTextElements()? {
                if texts.len() >= MAX_TEXTS {
                    break;
                }
                texts.push(t.Text().map(|s| s.to_string()).unwrap_or_default());
            }
        }
        let logo = match (&info, aumid.is_empty()) {
            (Some(info), false) => {
                if !self.logos.contains_key(&aumid) {
                    self.logos.insert(aumid.clone(), logo(info));
                }
                self.logos.get(&aumid).cloned().flatten()
            }
            _ => None,
        };
        Ok(RawToast { id, aumid, app_name, texts, created_unix_ms, logo })
    }
}

/// The sender's logo as Windows gives it (usually a PNG); None if it
/// can't be read or is too big to send.
fn logo(info: &AppInfo) -> Option<Vec<u8>> {
    let stream = info.DisplayInfo().ok()?.GetLogo(Size { Width: LOGO_SIZE, Height: LOGO_SIZE }).ok()?.OpenReadAsync().ok()?.join().ok()?;
    let size = stream.Size().ok()?;
    if size == 0 || size > MAX_IMAGE_BYTES as u64 {
        return None;
    }
    let reader = DataReader::CreateDataReader(&stream).ok()?;
    let got = reader.LoadAsync(size as u32).ok()?.join().ok()? as usize;
    let mut buf = vec![0u8; got];
    reader.ReadBytes(&mut buf).ok()?;
    Some(buf)
}
