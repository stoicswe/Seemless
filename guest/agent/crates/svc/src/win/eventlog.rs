//! Reads Windows' event log for a host watch (events.v1, docs/06 "Service:
//! Windows event log"). Read-only. The rules are in `crate::events`; this
//! is the `wevtapi` side: a backlog query per channel (newest first), then
//! a forward query for newer record ids every `events::POLL`.

use std::collections::HashMap;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicBool, Ordering};

use windows_sys::Win32::Foundation::{GetLastError, ERROR_INSUFFICIENT_BUFFER};
use windows_sys::Win32::System::EventLog::{
    EvtClose, EvtCreateRenderContext, EvtFormatMessage, EvtFormatMessageEvent, EvtNext, EvtOpenPublisherMetadata, EvtQuery, EvtQueryChannelPath,
    EvtQueryForwardDirection, EvtQueryReverseDirection, EvtRender, EvtRenderContextSystem, EvtRenderEventValues, EvtRenderEventXml, EvtSystemChannel,
    EvtSystemEventID, EvtSystemEventRecordId, EvtSystemLevel, EvtSystemProviderName, EvtSystemTimeCreated, EvtVarTypeString, EVT_HANDLE, EVT_VARIANT,
};
use windows_sys::Win32::System::SystemInformation::GetTickCount64;

use crate::events::{self, RawEvent, Spec};

/// Events read per channel per poll (the rest come with the next poll).
const PER_POLL: usize = 1000;
/// Longest message or XML read, UTF-16 units.
const MAX_TEXT_UNITS: u32 = 32 * 1024;

struct Handle(EVT_HANDLE);
impl Drop for Handle {
    fn drop(&mut self) {
        if self.0 != 0 {
            unsafe { EvtClose(self.0) };
        }
    }
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain(Some(0)).collect()
}

unsafe fn pcwstr(p: *const u16) -> String {
    if p.is_null() {
        return String::new();
    }
    let mut n = 0;
    while n < 4096 && unsafe { *p.add(n) } != 0 {
        n += 1;
    }
    String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(p, n) })
}

struct Reader {
    context: Handle,
    publishers: HashMap<String, Handle>,
}

impl Reader {
    fn new() -> Option<Self> {
        let context = unsafe { EvtCreateRenderContext(0, null(), EvtRenderContextSystem) };
        (context != 0).then(|| Self { context: Handle(context), publishers: HashMap::new() })
    }

    /// Runs `query` on `channel` and renders up to `limit` events.
    fn query(&mut self, channel: &str, query: &str, reverse: bool, limit: usize, backlog: bool) -> Vec<RawEvent> {
        let flags = EvtQueryChannelPath | if reverse { EvtQueryReverseDirection } else { EvtQueryForwardDirection };
        let set = unsafe { EvtQuery(0, wide(channel).as_ptr(), wide(query).as_ptr(), flags) };
        if set == 0 {
            return Vec::new();
        }
        let set = Handle(set);
        let mut out = Vec::new();
        let mut batch = [0isize; 64];
        while out.len() < limit {
            let mut returned = 0u32;
            if unsafe { EvtNext(set.0, batch.len() as u32, batch.as_mut_ptr(), 1000, 0, &mut returned) } == 0 {
                break; // ERROR_NO_MORE_ITEMS or a failure
            }
            for &h in &batch[..returned as usize] {
                let h = Handle(h);
                if out.len() < limit {
                    if let Some(e) = self.render(&h, backlog) {
                        out.push(e);
                    }
                }
            }
        }
        out
    }

    fn render(&mut self, event: &Handle, backlog: bool) -> Option<RawEvent> {
        let mut buf: Vec<u64> = vec![0; 256];
        let (mut used, mut count) = (0u32, 0u32);
        let mut ok = unsafe { EvtRender(self.context.0, event.0, EvtRenderEventValues, (buf.len() * 8) as u32, buf.as_mut_ptr().cast(), &mut used, &mut count) };
        if ok == 0 && unsafe { GetLastError() } == ERROR_INSUFFICIENT_BUFFER && used < 1 << 20 {
            buf = vec![0; (used as usize).div_ceil(8)];
            ok = unsafe { EvtRender(self.context.0, event.0, EvtRenderEventValues, (buf.len() * 8) as u32, buf.as_mut_ptr().cast(), &mut used, &mut count) };
        }
        if ok == 0 || (count as i32) <= EvtSystemChannel {
            return None;
        }
        let values = unsafe { std::slice::from_raw_parts(buf.as_ptr() as *const EVT_VARIANT, count as usize) };
        let string = |i: i32| -> String {
            let v = &values[i as usize];
            if v.Type == EvtVarTypeString as u32 { unsafe { pcwstr(v.Anonymous.StringVal) } } else { String::new() }
        };
        let provider = string(EvtSystemProviderName);
        let channel = string(EvtSystemChannel);
        let event_id = unsafe { values[EvtSystemEventID as usize].Anonymous.UInt16Val } as u32;
        let level = unsafe { values[EvtSystemLevel as usize].Anonymous.ByteVal };
        let time = unsafe { values[EvtSystemTimeCreated as usize].Anonymous.FileTimeVal };
        let record_id = unsafe { values[EvtSystemEventRecordId as usize].Anonymous.UInt64Val };
        let mut message = self.message(&provider, event);
        if message.trim().is_empty() {
            message = events::data_text(&xml(event));
        }
        Some(RawEvent { record_id, channel, provider, event_id, level, time_unix_ms: events::filetime_to_unix_ms(time), message, backlog })
    }

    fn message(&mut self, provider: &str, event: &Handle) -> String {
        if provider.is_empty() {
            return String::new();
        }
        if !self.publishers.contains_key(provider) {
            if self.publishers.len() >= events::MAX_PUBLISHERS {
                self.publishers.clear();
            }
            let h = unsafe { EvtOpenPublisherMetadata(0, wide(provider).as_ptr(), null(), 0, 0) };
            self.publishers.insert(provider.to_string(), Handle(h));
        }
        let publisher = self.publishers[provider].0;
        if publisher == 0 {
            return String::new();
        }
        let mut used = 0u32;
        unsafe { EvtFormatMessage(publisher, event.0, 0, 0, null(), EvtFormatMessageEvent, 0, null_mut(), &mut used) };
        if used == 0 || used > MAX_TEXT_UNITS {
            return String::new();
        }
        let mut buf = vec![0u16; used as usize];
        if unsafe { EvtFormatMessage(publisher, event.0, 0, 0, null(), EvtFormatMessageEvent, used, buf.as_mut_ptr(), &mut used) } == 0 {
            return String::new();
        }
        let n = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
        String::from_utf16_lossy(&buf[..n])
    }
}

fn xml(event: &Handle) -> String {
    let (mut used, mut count) = (0u32, 0u32);
    unsafe { EvtRender(0, event.0, EvtRenderEventXml, 0, null_mut(), &mut used, &mut count) };
    if used == 0 || used > MAX_TEXT_UNITS * 2 {
        return String::new();
    }
    let mut buf = vec![0u16; (used as usize).div_ceil(2)];
    if unsafe { EvtRender(0, event.0, EvtRenderEventXml, (buf.len() * 2) as u32, buf.as_mut_ptr().cast(), &mut used, &mut count) } == 0 {
        return String::new();
    }
    let n = buf.iter().position(|&c| c == 0).unwrap_or(buf.len());
    String::from_utf16_lossy(&buf[..n])
}

/// `serve::EventReader` for Windows.
pub fn read(spec: &Spec, stop: &AtomicBool, post: &dyn Fn(Vec<RawEvent>, bool) -> bool) {
    let Some(mut r) = Reader::new() else {
        crate::log(&format!("event log: no render context: {}", std::io::Error::last_os_error()));
        if spec.since_boot {
            post(Vec::new(), true);
        }
        return;
    };
    // The newest record of each channel (any level), so the first poll
    // starts after what exists now.
    let mut last: HashMap<String, u64> = HashMap::new();
    for c in &spec.channels {
        let newest = r.query(c, "*", true, 1, false).first().map_or(0, |e| e.record_id);
        last.insert(c.clone(), newest);
    }
    if spec.since_boot {
        // A minute of slack for the clock and boot's first seconds.
        let within = unsafe { GetTickCount64() } + 60_000;
        let q = events::query(spec.min_level, None, Some(within));
        let mut lists = Vec::new();
        for c in &spec.channels {
            let newest_first = r.query(c, &q, true, spec.backlog as usize, true);
            if let Some(m) = newest_first.iter().map(|e| e.record_id).max() {
                let l = last.entry(c.clone()).or_default();
                *l = (*l).max(m);
            }
            lists.push(events::trim_backlog(newest_first, spec.backlog));
        }
        let all = events::merge_backlogs(lists, spec.backlog);
        crate::log(&format!("event log: {} backlog events", all.len()));
        if !post(all, true) {
            return;
        }
    }
    while !stop.load(Ordering::SeqCst) {
        std::thread::sleep(events::POLL);
        let mut fresh = Vec::new();
        for c in &spec.channels {
            let after = last.get(c).copied().unwrap_or(0);
            let got = r.query(c, &events::query(spec.min_level, Some(after), None), false, PER_POLL, false);
            if let Some(m) = got.iter().map(|e| e.record_id).max() {
                last.insert(c.clone(), m.max(after));
            }
            fresh.extend(got);
        }
        if !fresh.is_empty() {
            fresh.sort_by_key(|e| e.time_unix_ms);
            if !post(fresh, false) {
                return;
            }
        }
    }
}
