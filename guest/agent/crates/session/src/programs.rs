//! The installed-programs catalogue for `ListApps` and `Launch` (apps.v1,
//! docs/06 "Apps and shell"): the platform-neutral parts.
//!
//! The Win32 side (`win_programs`) reads the shell's Apps folder
//! (`shell:AppsFolder`, what Start's "All apps" shows): Start menu shortcuts
//! for all users and the current user, and packaged (Store) apps by their
//! AppUserModelID. Each item has a parsing name, its *id*: an AUMID
//! (`Package_publisher!App`), a known-folder path such as
//! `{1AC14E77-…}\notepad.exe`, or a shortcut's target path. This module
//! filters and sorts the raw items ([`catalogue`]) and remembers the last
//! list ([`Programs`]), so `Launch` only ever starts an id the agent itself
//! listed: the host never hands the agent a path or a command line.

use std::collections::HashMap;

use proto::v1::{app, App, AppList};
use proto::Message;

/// Programs listed at most.
pub const MAX_PROGRAMS: usize = 1000;
/// Longest display name and id (UTF-8 bytes); longer items are dropped.
pub const MAX_NAME_BYTES: usize = 256;
pub const MAX_ID_BYTES: usize = 1024;
/// The encoded `AppList` stays under this, well inside the 1 MiB frame.
pub const MAX_LIST_BYTES: usize = 768 * 1024;

/// The shell's folder that every id is relative to.
pub const APPS_FOLDER: &str = "shell:AppsFolder\\";

/// One item of the Apps folder as the shell reports it.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct RawProgram {
    /// Parsing name relative to the Apps folder.
    pub id: String,
    pub name: String,
    /// The shortcut's target path, if the shell gave one (may be empty).
    pub exe: String,
}

/// Targets that are documents or web links, not programs (readme
/// shortcuts, help files, a vendor's website).
const DOCUMENT_SUFFIXES: [&str; 14] = [".url", ".chm", ".txt", ".pdf", ".htm", ".html", ".rtf", ".md", ".log", ".ini", ".xml", ".ico", ".hlp", ".website"];

fn clean(s: &str, max: usize) -> Option<&str> {
    let s = s.trim();
    (!s.is_empty() && s.len() <= max && !s.chars().any(|c| c.is_control())).then_some(s)
}

/// Whether an item is a program worth listing; the reason when not.
pub fn keep(p: &RawProgram) -> Result<(), &'static str> {
    clean(&p.name, MAX_NAME_BYTES).ok_or("bad name")?;
    let id = clean(&p.id, MAX_ID_BYTES).ok_or("bad id")?;
    // Launch passes the id as one argument: no quotes.
    if id.contains('"') {
        return Err("quote in id");
    }
    let lower = id.to_lowercase();
    if lower.contains("://") || lower.starts_with("mailto:") {
        return Err("web link");
    }
    if DOCUMENT_SUFFIXES.iter().any(|s| lower.ends_with(s)) {
        return Err("document");
    }
    if p.name.trim().to_lowercase().starts_with("uninstall") {
        return Err("uninstaller");
    }
    Ok(())
}

/// The `icon_id` of a listed program: like windows' ids (FNV-1a of the
/// key), over the shell name, so it never equals a window's icon id for an
/// exe path or AUMID.
pub fn icon_id(id: &str) -> u64 {
    windows_model::tracker::icon_id(&shell_name(id))
}

/// The name the shell resolves for an id (icons, launching).
pub fn shell_name(id: &str) -> String {
    format!("{APPS_FOLDER}{id}")
}

/// Packaged apps' ids are AUMIDs (`Family!App`); everything else came from
/// a Start menu shortcut or a registered desktop program.
pub fn source(id: &str) -> app::Source {
    if id.contains('!') && !id.contains('\\') { app::Source::Uwp } else { app::Source::StartMenu }
}

/// The items to list: kept ([`keep`]), one per id (case-insensitive) and
/// one per name+source (Start shows a program once even when two shortcuts
/// name it), sorted by name, at most [`MAX_PROGRAMS`] and [`MAX_LIST_BYTES`].
pub fn catalogue(raw: Vec<RawProgram>) -> AppList {
    let mut items: Vec<RawProgram> = raw.into_iter().filter(|p| keep(p).is_ok()).collect();
    items.sort_by(|a, b| a.name.trim().to_lowercase().cmp(&b.name.trim().to_lowercase()).then_with(|| a.id.cmp(&b.id)));
    let mut ids = std::collections::HashSet::new();
    let mut names = std::collections::HashSet::new();
    let mut list = AppList::default();
    for p in items {
        let id = p.id.trim().to_string();
        let name = p.name.trim().to_string();
        let src = source(&id);
        if !ids.insert(id.to_lowercase()) || !names.insert((name.to_lowercase(), src)) {
            continue;
        }
        let exe = clean(&p.exe, MAX_ID_BYTES).unwrap_or("").to_string();
        let app = App { icon_id: icon_id(&id), app_key: id, name, exe, args: Vec::new(), source: src as i32 };
        if list.apps.len() >= MAX_PROGRAMS || list.encoded_len() + app.encoded_len() + 8 > MAX_LIST_BYTES {
            break;
        }
        list.apps.push(app);
    }
    list
}

/// The last list sent, for `Launch` and `GetIcon`.
#[derive(Default)]
pub struct Programs {
    /// Lowercased id → id as listed.
    ids: HashMap<String, String>,
    /// icon_id → shell name.
    icons: HashMap<u64, String>,
    /// Icons of toast senders (notifications.v1): icon_id → shell name,
    /// kept apart from the list so a new ListApps does not drop them.
    senders: HashMap<u64, String>,
}

/// Most toast senders whose icons `GetIcon` resolves.
pub const MAX_SENDER_ICONS: usize = 128;

impl Programs {
    /// Builds the list and remembers it (replacing the previous one).
    pub fn list(&mut self, raw: Vec<RawProgram>) -> AppList {
        let list = catalogue(raw);
        self.ids = list.apps.iter().map(|a| (a.app_key.to_lowercase(), a.app_key.clone())).collect();
        self.icons = list.apps.iter().map(|a| (a.icon_id, shell_name(&a.app_key))).collect();
        list
    }

    /// The listed id for an `app_key` the host sent back (case-insensitive).
    pub fn listed(&self, app_key: &str) -> Option<&str> {
        self.ids.get(&app_key.trim().to_lowercase()).map(String::as_str)
    }

    /// The shell name for a listed program's `icon_id`.
    pub fn icon_key(&self, icon_id: u64) -> Option<&str> {
        self.icons.get(&icon_id).or_else(|| self.senders.get(&icon_id)).map(String::as_str)
    }

    /// Lets `GetIcon` resolve a toast sender's icon id (an AUMID, as in
    /// the list). Bounded: the oldest set is dropped when full.
    pub fn note_sender(&mut self, aumid: &str) -> u64 {
        let id = icon_id(aumid);
        if !self.senders.contains_key(&id) && self.senders.len() >= MAX_SENDER_ICONS {
            self.senders.clear();
        }
        self.senders.insert(id, shell_name(aumid));
        id
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn p(id: &str, name: &str) -> RawProgram {
        RawProgram { id: id.into(), name: name.into(), exe: String::new() }
    }

    const NOTEPAD: &str = "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App";

    fn sample() -> Vec<RawProgram> {
        vec![
            p(NOTEPAD, "Notepad"),
            p("Microsoft.Windows.Explorer", "File Explorer"),
            p("{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\\cmd.exe", "Command Prompt"),
            p("{7C5A40EF-A0FB-4BFC-874A-C0F2E0B9FA8E}\\App\\Uninstall.exe", "Uninstall App"),
            p("https://example.com/", "Example website"),
            p("{6D809377-6AF0-444B-8957-A3773F02200E}\\App\\readme.txt", "Read me"),
            p("", "No id"),
            p("x", "  "),
            p("bad\"id", "Quote"),
            p("ctl\u{7}", "Bell"),
        ]
    }

    #[test]
    fn keeps_programs_and_drops_the_rest() {
        let list = catalogue(sample());
        let names: Vec<_> = list.apps.iter().map(|a| a.name.as_str()).collect();
        assert_eq!(names, ["Command Prompt", "File Explorer", "Notepad"]);
        let notepad = &list.apps[2];
        assert_eq!(notepad.app_key, NOTEPAD);
        assert_eq!(notepad.source, app::Source::Uwp as i32);
        assert_eq!(list.apps[0].source, app::Source::StartMenu as i32);
        assert_eq!(notepad.icon_id, icon_id(NOTEPAD));
        assert_ne!(notepad.icon_id, windows_model::tracker::icon_id(&NOTEPAD.to_lowercase()));
    }

    #[test]
    fn reasons() {
        assert_eq!(keep(&p("a.url", "Site")), Err("document"));
        assert_eq!(keep(&p("a.exe", "Uninstall A")), Err("uninstaller"));
        assert_eq!(keep(&p(&"x".repeat(MAX_ID_BYTES + 1), "Long")), Err("bad id"));
        assert_eq!(keep(&p("a.exe", &"n".repeat(MAX_NAME_BYTES + 1))), Err("bad name"));
        assert_eq!(keep(&p("mailto:a@b", "Mail us")), Err("web link"));
        assert_eq!(keep(&p("C:\\Tools\\a.exe", "A")), Ok(()));
    }

    #[test]
    fn duplicates_collapse() {
        let list = catalogue(vec![p("a.exe", "A"), p("A.EXE", "A again"), p("b.exe", "a"), p("X!App", "A")]);
        // Same id (any case) once; same name and source once; a Store app of the same name stays.
        let got: Vec<_> = list.apps.iter().map(|a| (a.name.as_str(), a.app_key.as_str())).collect();
        assert_eq!(got, [("A", "X!App"), ("A", "a.exe")]);
    }

    #[test]
    fn list_is_bounded() {
        let many: Vec<_> = (0..MAX_PROGRAMS + 50).map(|i| p(&format!("app{i:05}.exe"), &format!("App {i:05}"))).collect();
        assert_eq!(catalogue(many).apps.len(), MAX_PROGRAMS);
        let big: Vec<_> = (0..MAX_PROGRAMS).map(|i| RawProgram { id: format!("{i:04}{}", "i".repeat(1000)), name: format!("{i:04}{}", "n".repeat(250)), exe: String::new() }).collect();
        let list = catalogue(big);
        assert!(list.encoded_len() <= MAX_LIST_BYTES, "{}", list.encoded_len());
        assert!(list.apps.len() < MAX_PROGRAMS);
    }

    #[test]
    fn remembers_the_last_list_only() {
        let mut progs = Programs::default();
        progs.list(sample());
        assert_eq!(progs.listed(&NOTEPAD.to_uppercase()), Some(NOTEPAD));
        assert_eq!(progs.listed("C:\\Windows\\System32\\cmd.exe"), None);
        assert_eq!(progs.icon_key(icon_id(NOTEPAD)), Some(format!("shell:AppsFolder\\{NOTEPAD}").as_str()));
        progs.list(vec![p("other.exe", "Other")]);
        assert_eq!(progs.listed(NOTEPAD), None);
        assert_eq!(progs.icon_key(icon_id(NOTEPAD)), None);
    }
}
