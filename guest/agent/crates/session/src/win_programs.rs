//! The Win32 side of `ListApps` and `Launch` ([`crate::programs`]).
//!
//! The list is the shell's Apps folder (`FOLDERID_AppsFolder`), enumerated
//! with `IEnumShellItems`: each item's parent-relative parsing name is its
//! id and its normal display name its name. Shell extensions run in-process
//! and may hang, so this runs on its own STA thread and the agent waits at
//! most [`TIMEOUT`] (as for icons, `win_icon`).
//!
//! Launching: the session agent runs with the user's elevated token (D16),
//! and anything it started itself would run as administrator. So the
//! running shell starts the program: `IShellDispatch2::ShellExecute` on the
//! desktop's shell view (the desktop window's `IShellWindows` entry →
//! top-level browser → active view → its `Application`), which runs inside
//! Explorer with the user's normal token, like a click in Start; packaged
//! apps get their normal activation. If that fails, a new `explorer.exe`
//! with `shell:AppsFolder\<id>` hands the request to the running shell.

use std::process::Command;
use std::sync::mpsc;
use std::time::Duration;

use windows::core::{Interface, BSTR};
use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoTaskMemFree, CoUninitialize, IDispatch, IServiceProvider, CLSCTX_LOCAL_SERVER, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE};
use windows::Win32::System::Variant::VARIANT;
use windows::Win32::UI::Shell::{
    IEnumShellItems, IShellBrowser, IShellDispatch2, IShellFolderViewDual, IShellItem, IShellWindows, SHGetKnownFolderItem, ShellWindows, BHID_EnumItems, CSIDL_DESKTOP, FOLDERID_AppsFolder, KF_FLAG_DEFAULT, SID_STopLevelBrowser, SIGDN,
    SIGDN_NORMALDISPLAY, SIGDN_PARENTRELATIVEPARSING, SVGIO_BACKGROUND, SWC_DESKTOP, SWFO_NEEDDISPATCH,
};

use crate::programs::{keep, shell_name, RawProgram, MAX_PROGRAMS};

/// Longest wait for the shell's list.
pub const TIMEOUT: Duration = Duration::from_secs(10);
/// Items read at most (before filtering).
const MAX_ITEMS: usize = MAX_PROGRAMS * 4;

pub fn programs() -> Result<Vec<RawProgram>, String> {
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("programs".into())
        .spawn(move || {
            let _ = tx.send(on_sta());
        })
        .map_err(|e| format!("programs thread: {e}"))?;
    rx.recv_timeout(TIMEOUT).map_err(|_| "the shell did not list the programs in time".to_string())?
}

fn on_sta() -> Result<Vec<RawProgram>, String> {
    sta(enumerate)
}

fn sta<T>(work: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) };
    if hr.is_err() {
        return Err(format!("CoInitializeEx: {hr:?}"));
    }
    let result = work();
    unsafe { CoUninitialize() };
    result
}

fn enumerate() -> Result<Vec<RawProgram>, String> {
    let folder: IShellItem = unsafe { SHGetKnownFolderItem(&FOLDERID_AppsFolder, KF_FLAG_DEFAULT, None) }.map_err(|e| format!("no Apps folder: {e}"))?;
    let items: IEnumShellItems = unsafe { folder.BindToHandler(None, &BHID_EnumItems) }.map_err(|e| format!("Apps folder: {e}"))?;
    let mut out = Vec::new();
    while out.len() < MAX_ITEMS {
        let mut one = [None];
        let mut fetched = 0u32;
        if unsafe { items.Next(&mut one, Some(&mut fetched)) }.is_err() || fetched == 0 {
            break;
        }
        let Some(item) = one[0].take() else { break };
        let (Some(id), Some(name)) = (display_name(&item, SIGDN_PARENTRELATIVEPARSING), display_name(&item, SIGDN_NORMALDISPLAY)) else { continue };
        out.push(RawProgram { id, name, exe: String::new() });
    }
    Ok(out)
}

fn display_name(item: &IShellItem, kind: SIGDN) -> Option<String> {
    let p = unsafe { item.GetDisplayName(kind) }.ok()?;
    let s = unsafe { p.to_string() }.ok();
    unsafe { CoTaskMemFree(Some(p.0 as *const _)) };
    s
}

/// How [`launch`] got the program started, for the agent's log.
#[derive(Debug)]
pub enum Launched {
    /// Inside Explorer (`IShellDispatch2::ShellExecute`).
    Shell,
    /// Through a new `explorer.exe`, after the shell path failed (why).
    Explorer(String),
}

/// Starts a listed program through the shell (see the module comment).
pub fn launch(id: &str) -> Result<Launched, String> {
    // The id came from our own list; check it again anyway (one argument).
    keep(&RawProgram { id: id.into(), name: "x".into(), exe: String::new() }).map_err(|why| format!("not launchable: {why}"))?;
    let name = shell_name(id);
    let (tx, rx) = mpsc::channel();
    let target = name.clone();
    std::thread::Builder::new()
        .name("launch".into())
        .spawn(move || {
            let _ = tx.send(sta(|| shell_execute(&target)));
        })
        .map_err(|e| format!("launch thread: {e}"))?;
    let why = match rx.recv_timeout(Duration::from_secs(5)) {
        Ok(Ok(())) => return Ok(Launched::Shell),
        Ok(Err(why)) => why,
        Err(_) => "the shell did not answer in time".to_string(),
    };
    explorer(&name).map(|()| Launched::Explorer(why))
}

/// `ShellExecute` in Explorer's process, through the desktop's shell view.
fn shell_execute(name: &str) -> Result<(), String> {
    let e = |what: &str| { let what = what.to_string(); move |err: windows::core::Error| format!("{what}: {err}") };
    unsafe {
        let windows: IShellWindows = CoCreateInstance(&ShellWindows, None, CLSCTX_LOCAL_SERVER).map_err(e("ShellWindows"))?;
        let desktop = VARIANT::from(CSIDL_DESKTOP as i32);
        let root = VARIANT::default();
        let mut hwnd = 0i32;
        let found: IDispatch = windows.FindWindowSW(&desktop, &root, SWC_DESKTOP, &mut hwnd, SWFO_NEEDDISPATCH).map_err(e("desktop window"))?;
        let provider: IServiceProvider = found.cast().map_err(e("IServiceProvider"))?;
        let browser: IShellBrowser = provider.QueryService(&SID_STopLevelBrowser).map_err(e("top-level browser"))?;
        let view = browser.QueryActiveShellView().map_err(e("shell view"))?;
        let background: IDispatch = view.GetItemObject(SVGIO_BACKGROUND).map_err(e("view background"))?;
        let folder: IShellFolderViewDual = background.cast().map_err(e("IShellFolderViewDual"))?;
        let shell: IShellDispatch2 = folder.Application().map_err(e("Application"))?.cast().map_err(e("IShellDispatch2"))?;
        let none = VARIANT::from("");
        let open = VARIANT::from("open");
        let show = VARIANT::from(1i32); // SW_SHOWNORMAL
        shell.ShellExecute(&BSTR::from(name), &none, &none, &open, &show).map_err(e("ShellExecute"))
    }
}

/// The fallback: a new Explorer passes the request to the running shell.
fn explorer(name: &str) -> Result<(), String> {
    let windir = std::env::var("SystemRoot").unwrap_or_else(|_| r"C:\Windows".into());
    Command::new(format!(r"{windir}\explorer.exe"))
        .arg(name)
        .spawn()
        .map(drop)
        .map_err(|e| format!("explorer.exe: {e}"))
}
