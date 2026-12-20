//! Game disks (gamedisk.v1; runner contract §2A.11, docs/06 "Service: game
//! disks"). The host hot-plugs an exFAT volume built from a Mac game folder
//! and asks the service to show it at a folder on C: (an NTFS mount point),
//! and before unplugging, to flush and dismount it.
//!
//! Every mount point the service makes is recorded under
//! `HKLM\SOFTWARE\Seemless\Agent\GameDisks` (value name = the folder) and
//! removed again at the next service start, so a VM that died or a Windows
//! that restarted with a game running never keeps a stale mount.

use std::ptr::null_mut;
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, ERROR_SUCCESS, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Storage::FileSystem::{
    CreateDirectoryW, CreateFileW, DeleteVolumeMountPointW, FindClose, FindFirstFileW, FindFirstVolumeW, FindNextFileW,
    FindNextVolumeW, FindVolumeClose, FlushFileBuffers, GetFileAttributesW, GetVolumeInformationW,
    GetVolumePathNamesForVolumeNameW, RemoveDirectoryW, SetVolumeMountPointW, FILE_ATTRIBUTE_DIRECTORY,
    FILE_ATTRIBUTE_REPARSE_POINT, FILE_SHARE_READ, FILE_SHARE_WRITE, INVALID_FILE_ATTRIBUTES, OPEN_EXISTING,
    WIN32_FIND_DATAW,
};
use windows_sys::Win32::System::Ioctl::{FSCTL_DISMOUNT_VOLUME, FSCTL_IS_VOLUME_DIRTY, FSCTL_LOCK_VOLUME, FSCTL_UNLOCK_VOLUME};
use windows_sys::Win32::System::Registry::{
    RegCloseKey, RegCreateKeyExW, RegDeleteValueW, RegEnumValueW, HKEY, HKEY_LOCAL_MACHINE, KEY_READ, KEY_WRITE,
    REG_DWORD, REG_OPTION_NON_VOLATILE,
};
use windows_sys::Win32::System::IO::DeviceIoControl;

use crate::router::GameDiskOp;
use transport::win::wide;

/// How long Windows gets to mount a disk the host just plugged.
pub const MOUNT_WAIT: Duration = Duration::from_secs(30);
const RECORDS: &str = r"SOFTWARE\Seemless\Agent\GameDisks";
const GENERIC_READ: u32 = 0x8000_0000;
const GENERIC_WRITE: u32 = 0x4000_0000;

pub fn run(op: &GameDiskOp) -> Result<Option<u32>, String> {
    match op {
        GameDiskOp::Mount { serial, mount_at } => mount(*serial, mount_at).map(|_| None),
        GameDiskOp::Unmount { serial, mount_at } => unmount(*serial, mount_at).map(|_| None),
        GameDiskOp::InstallDependency { path, command_line } => install_dependency(path, command_line).map(Some),
    }
}

/// Mount folders the service has recorded (game disks mounted now).
fn recorded_mounts() -> Vec<String> {
    let Some(h) = records(false) else { return vec![] };
    let mut out = vec![];
    let mut i = 0;
    loop {
        let mut name = [0u16; 512];
        let mut len = name.len() as u32;
        let r = unsafe { RegEnumValueW(h, i, name.as_mut_ptr(), &mut len, null_mut(), null_mut(), null_mut(), null_mut()) };
        if r != ERROR_SUCCESS {
            break;
        }
        out.push(String::from_utf16_lossy(&name[..len as usize]));
        i += 1;
    }
    unsafe { RegCloseKey(h) };
    out
}

/// Longest a dependency installer may run.
const INSTALL_WAIT: Duration = Duration::from_secs(20 * 60);

/// Runs a game's dependency installer as SYSTEM, hidden (`.exe` directly,
/// `.msi` through msiexec, `.bat`/`.cmd` through cmd.exe). Only files on a
/// mounted game disk (Steam's own redistributables in the game folder);
/// the path was validated by the router (no `..`).
fn install_dependency(path: &str, command_line: &str) -> Result<u32, String> {
    use std::os::windows::process::CommandExt;
    let lower = path.to_ascii_lowercase();
    let inside = recorded_mounts().iter().any(|m| lower.starts_with(&format!("{}\\", m.to_ascii_lowercase())));
    if !inside {
        return Err(format!("{path} is not on a mounted game disk"));
    }
    match attrs(path) {
        Some(a) if a & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) == 0 => {}
        _ => return Err(format!("{path} is not a file")),
    }
    let system = std::env::var_os("SystemRoot").map(std::path::PathBuf::from).unwrap_or_else(|| r"C:\Windows".into());
    let mut cmd = if lower.ends_with(".msi") {
        let mut c = std::process::Command::new(system.join(r"System32\msiexec.exe"));
        c.raw_arg(format!("/i \"{path}\" /qn {command_line}"));
        c
    } else if crate::router::is_batch(&lower) {
        // Steam runs batch installers too (Easy Anti-Cheat's install.bat). The
        // router refused cmd metacharacters in the path and the command line;
        // /d skips AutoRun, /v:off keeps ! literal, /s /c keeps the quotes.
        let mut c = std::process::Command::new(system.join(r"System32\cmd.exe"));
        let args = if command_line.is_empty() { String::new() } else { format!(" {command_line}") };
        c.raw_arg(format!("/d /v:off /s /c \"\"{path}\"{args}\""));
        c
    } else {
        let mut c = std::process::Command::new(path);
        if !command_line.is_empty() {
            c.raw_arg(command_line);
        }
        c
    };
    const CREATE_NO_WINDOW: u32 = 0x0800_0000;
    let dir = std::path::Path::new(path).parent().map(|p| p.to_path_buf());
    if let Some(d) = dir {
        cmd.current_dir(d);
    }
    let mut child = cmd
        .creation_flags(CREATE_NO_WINDOW)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .map_err(|e| format!("can't start {path}: {e}"))?;
    crate::log(&format!("dependency: running {path} {command_line}"));
    let start = Instant::now();
    loop {
        if let Some(s) = child.try_wait().map_err(|e| format!("{path}: {e}"))? {
            let code = s.code().unwrap_or(-1) as u32;
            crate::log(&format!("dependency: {path} exited {code}"));
            return Ok(code);
        }
        if start.elapsed() > INSTALL_WAIT {
            let _ = child.kill();
            return Err(format!("{path} didn't finish within {} minutes", INSTALL_WAIT.as_secs() / 60));
        }
        thread::sleep(Duration::from_millis(250));
    }
}

fn last() -> u32 {
    unsafe { GetLastError() }
}

fn from_wide(w: &[u16]) -> String {
    let n = w.iter().position(|&c| c == 0).unwrap_or(w.len());
    String::from_utf16_lossy(&w[..n])
}

/// `\\?\Volume{…}\` of the exFAT volume with this serial, if Windows has it.
fn find_volume(serial: u32) -> Option<String> {
    let mut name = [0u16; 64];
    let h = unsafe { FindFirstVolumeW(name.as_mut_ptr(), name.len() as u32) };
    if h == INVALID_HANDLE_VALUE {
        return None;
    }
    let mut found = None;
    loop {
        let mut vs = 0u32;
        let mut fs = [0u16; 16];
        let ok = unsafe {
            GetVolumeInformationW(name.as_ptr(), null_mut(), 0, &mut vs, null_mut(), null_mut(), fs.as_mut_ptr(), fs.len() as u32)
        };
        if ok != 0 && vs == serial && from_wide(&fs).eq_ignore_ascii_case("exFAT") {
            found = Some(from_wide(&name));
            break;
        }
        if unsafe { FindNextVolumeW(h, name.as_mut_ptr(), name.len() as u32) } == 0 {
            break;
        }
    }
    unsafe { FindVolumeClose(h) };
    found
}

/// Paths (drive letters, mount folders) the volume is shown at.
fn volume_paths(volume: &str) -> Vec<String> {
    let v = wide(volume);
    let mut buf = vec![0u16; 1024];
    let mut len = 0u32;
    if unsafe { GetVolumePathNamesForVolumeNameW(v.as_ptr(), buf.as_mut_ptr(), buf.len() as u32, &mut len) } == 0 {
        return vec![];
    }
    buf.truncate(len as usize);
    buf.split(|&c| c == 0).filter(|s| !s.is_empty()).map(String::from_utf16_lossy).collect()
}

fn attrs(path: &str) -> Option<u32> {
    let a = unsafe { GetFileAttributesW(wide(path).as_ptr()) };
    (a != INVALID_FILE_ATTRIBUTES).then_some(a)
}

fn is_empty_dir(path: &str) -> bool {
    let mut fd: WIN32_FIND_DATAW = unsafe { std::mem::zeroed() };
    let h = unsafe { FindFirstFileW(wide(&format!(r"{path}\*")).as_ptr(), &mut fd) };
    if h == INVALID_HANDLE_VALUE {
        return false;
    }
    let mut empty = true;
    loop {
        let n = from_wide(&fd.cFileName);
        if n != "." && n != ".." {
            empty = false;
            break;
        }
        if unsafe { FindNextFileW(h, &mut fd) } == 0 {
            break;
        }
    }
    unsafe { FindClose(h) };
    empty
}

/// Makes every folder of `path` (validated by the router), refusing links
/// and junctions on the way. The last folder must be new or empty.
fn prepare_folder(path: &str) -> Result<(), String> {
    let parts: Vec<&str> = path.split('\\').collect();
    let mut at = parts[0].to_string(); // "C:"
    for (i, p) in parts.iter().enumerate().skip(1) {
        at.push('\\');
        at.push_str(p);
        match attrs(&at) {
            // The mount folder itself may still be a mount point of a game
            // disk whose record a killed VM never wrote out: only a volume
            // mount point goes (DeleteVolumeMountPointW refuses junctions
            // and links), then the folder is checked as usual.
            Some(a) if a & FILE_ATTRIBUTE_REPARSE_POINT != 0 && i == parts.len() - 1
                && unsafe { DeleteVolumeMountPointW(wide(&format!(r"{at}\")).as_ptr()) } != 0 =>
            {
                crate::log(&format!("game disk: removed a stale mount point at {at}"));
                match attrs(&at) {
                    Some(a) if a & (FILE_ATTRIBUTE_REPARSE_POINT) != 0 => return Err(format!("{at} is a link or junction")),
                    Some(a) if a & FILE_ATTRIBUTE_DIRECTORY == 0 => return Err(format!("{at} is a file")),
                    Some(_) if !is_empty_dir(&at) => return Err(format!("{at} is not empty")),
                    Some(_) => {}
                    None => {
                        if unsafe { CreateDirectoryW(wide(&at).as_ptr(), null_mut()) } == 0 {
                            return Err(format!("can't make {at} (error {})", last()));
                        }
                    }
                }
            }
            Some(a) if a & FILE_ATTRIBUTE_REPARSE_POINT != 0 => return Err(format!("{at} is a link or junction")),
            Some(a) if a & FILE_ATTRIBUTE_DIRECTORY == 0 => return Err(format!("{at} is a file")),
            Some(_) => {
                if i == parts.len() - 1 && !is_empty_dir(&at) {
                    return Err(format!("{at} is not empty"));
                }
            }
            None => {
                if unsafe { CreateDirectoryW(wide(&at).as_ptr(), null_mut()) } == 0 {
                    return Err(format!("can't make {at} (error {})", last()));
                }
            }
        }
    }
    Ok(())
}

fn records(write: bool) -> Option<HKEY> {
    let mut h: HKEY = null_mut();
    let access = if write { KEY_READ | KEY_WRITE } else { KEY_READ };
    let r = unsafe {
        RegCreateKeyExW(HKEY_LOCAL_MACHINE, wide(RECORDS).as_ptr(), 0, null_mut(), REG_OPTION_NON_VOLATILE, access, null_mut(), &mut h, null_mut())
    };
    (r == ERROR_SUCCESS).then_some(h)
}

fn record(path: &str, serial: u32) {
    if let Some(h) = records(true) {
        let n = wide(path);
        let d = serial.to_le_bytes();
        unsafe {
            windows_sys::Win32::System::Registry::RegSetValueExW(h, n.as_ptr(), 0, REG_DWORD, d.as_ptr(), 4);
            // On disk before the mount point exists: a VM killed mid-game
            // must still find the record at the next start (wp42: lost
            // without this).
            windows_sys::Win32::System::Registry::RegFlushKey(h);
            RegCloseKey(h);
        }
    }
}

fn forget(path: &str) {
    if let Some(h) = records(true) {
        unsafe {
            RegDeleteValueW(h, wide(path).as_ptr());
            RegCloseKey(h);
        }
    }
}

/// Removes a mount point and its (empty) folder; true if nothing is left.
fn remove_mount_point(path: &str) -> bool {
    let w = wide(&format!(r"{path}\"));
    unsafe { DeleteVolumeMountPointW(w.as_ptr()) };
    unsafe { RemoveDirectoryW(wide(path).as_ptr()) };
    attrs(path).is_none()
}

fn mount(serial: u32, mount_at: &str) -> Result<(), String> {
    let start = Instant::now();
    let volume = loop {
        if let Some(v) = find_volume(serial) {
            break v;
        }
        if start.elapsed() > MOUNT_WAIT {
            return Err(format!("Windows didn't mount the game disk within {} s", MOUNT_WAIT.as_secs()));
        }
        thread::sleep(Duration::from_millis(250));
    };
    repair_if_dirty(serial, &volume)?;
    prepare_folder(mount_at)?;
    record(mount_at, serial);
    let target = wide(&format!(r"{mount_at}\"));
    if unsafe { SetVolumeMountPointW(target.as_ptr(), wide(&volume).as_ptr()) } == 0 {
        let e = last();
        remove_mount_point(mount_at);
        forget(mount_at);
        return Err(format!("can't mount the game disk at {mount_at} (error {e})"));
    }
    // Only the folder: drop the drive letter Windows gave it.
    for p in volume_paths(&volume) {
        if p.len() == 3 && p.ends_with(":\\") {
            unsafe { DeleteVolumeMountPointW(wide(&p).as_ptr()) };
        }
    }
    crate::log(&format!("game disk {serial:08X} mounted at {mount_at}"));
    Ok(())
}

/// Longest a repair of a game disk may take.
const REPAIR_WAIT: Duration = Duration::from_secs(600);

/// A game disk the guest left dirty (the VM died mid-game; its writes were
/// kept and come back with this one) is repaired by Windows' own chkdsk
/// before anything uses it. Windows doesn't clear the mark by itself, and
/// Seemless never applies writes from a dirty volume (S7 §4b).
fn repair_if_dirty(serial: u32, volume: &str) -> Result<(), String> {
    let dev = wide(volume.trim_end_matches('\\'));
    let h = unsafe { CreateFileW(dev.as_ptr(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE, null_mut(), OPEN_EXISTING, 0, null_mut()) };
    if h == INVALID_HANDLE_VALUE {
        return Ok(()); // can't tell: the commit's own check still applies
    }
    let mut flags = 0u32;
    let mut n = 0u32;
    let ok = unsafe { DeviceIoControl(h, FSCTL_IS_VOLUME_DIRTY, null_mut(), 0, (&mut flags as *mut u32).cast(), 4, &mut n, null_mut()) };
    unsafe { CloseHandle(h) };
    if ok == 0 || flags & 1 == 0 {
        return Ok(());
    }
    crate::log(&format!("game disk {serial:08X} is marked dirty: repairing it with chkdsk"));
    let system = std::env::var_os("SystemRoot").map(std::path::PathBuf::from).unwrap_or_else(|| r"C:\Windows".into());
    let mut child = std::process::Command::new(system.join(r"System32\chkdsk.exe"))
        .arg(volume.trim_end_matches('\\'))
        .arg("/f")
        .arg("/x")
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .spawn()
        .map_err(|e| format!("can't run chkdsk: {e}"))?;
    let start = Instant::now();
    let status = loop {
        if let Some(s) = child.try_wait().map_err(|e| format!("chkdsk: {e}"))? {
            break s;
        }
        if start.elapsed() > REPAIR_WAIT {
            let _ = child.kill();
            return Err("Windows couldn't repair the game disk in time".into());
        }
        thread::sleep(Duration::from_millis(250));
    };
    // 0: no errors; 1: errors found and fixed.
    match status.code() {
        Some(0) | Some(1) => {
            crate::log(&format!("game disk {serial:08X} repaired (chkdsk {})", status.code().unwrap_or(-1)));
            Ok(())
        }
        c => Err(format!("Windows couldn't repair the game disk (chkdsk exit {c:?})")),
    }
}

fn unmount(serial: u32, mount_at: &str) -> Result<(), String> {
    if let Some(volume) = find_volume(serial) {
        // Without the trailing backslash: the volume, not its root folder.
        let dev = wide(volume.trim_end_matches('\\'));
        let h = unsafe {
            CreateFileW(dev.as_ptr(), GENERIC_READ | GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, null_mut(), OPEN_EXISTING, 0, null_mut())
        };
        if h != INVALID_HANDLE_VALUE {
            let mut n = 0u32;
            unsafe { FlushFileBuffers(h) };
            let mut locked = false;
            for _ in 0..10 {
                if unsafe { DeviceIoControl(h, FSCTL_LOCK_VOLUME, null_mut(), 0, null_mut(), 0, &mut n, null_mut()) } != 0 {
                    locked = true;
                    break;
                }
                thread::sleep(Duration::from_millis(300));
            }
            if !locked {
                crate::log(&format!("game disk {serial:08X}: files still open; dismounting anyway (error {})", last()));
            }
            // Writes everything out and marks the volume clean; handles
            // still open become invalid.
            if unsafe { DeviceIoControl(h, FSCTL_DISMOUNT_VOLUME, null_mut(), 0, null_mut(), 0, &mut n, null_mut()) } == 0 {
                let e = last();
                unsafe { CloseHandle(h) };
                return Err(format!("dismount failed (error {e})"));
            }
            if locked {
                unsafe { DeviceIoControl(h, FSCTL_UNLOCK_VOLUME, null_mut(), 0, null_mut(), 0, &mut n, null_mut()) };
            }
            unsafe { CloseHandle(h) };
        } else {
            crate::log(&format!("game disk {serial:08X}: can't open the volume (error {})", last()));
        }
    }
    if !remove_mount_point(mount_at) {
        crate::log(&format!("game disk {serial:08X}: {mount_at} still there"));
    }
    forget(mount_at);
    crate::log(&format!("game disk {serial:08X} unmounted from {mount_at}"));
    Ok(())
}

/// At service start: removes every mount point a previous run left.
pub fn clean_up() {
    let Some(h) = records(true) else { return };
    let mut left = vec![];
    let mut i = 0;
    loop {
        let mut name = [0u16; 512];
        let mut len = name.len() as u32;
        let r = unsafe { RegEnumValueW(h, i, name.as_mut_ptr(), &mut len, null_mut(), null_mut(), null_mut(), null_mut()) };
        if r != ERROR_SUCCESS {
            break;
        }
        left.push(String::from_utf16_lossy(&name[..len as usize]));
        i += 1;
    }
    for path in left {
        // Only paths the router would have accepted.
        if crate::router::validate_mount_at(&path).is_ok() {
            let gone = remove_mount_point(&path);
            crate::log(&format!("game disk mount point left from before: {path} ({})", if gone { "removed" } else { "still there" }));
        }
        unsafe { RegDeleteValueW(h, wide(&path).as_ptr()) };
    }
    unsafe { RegCloseKey(h) };
}
