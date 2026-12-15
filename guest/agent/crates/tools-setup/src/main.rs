//! seemless-tools-setup.exe: see lib.rs. Windows only; on other systems it
//! only prints what it is for.
#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(not(windows))]
fn main() {
    eprintln!("seemless-tools-setup runs inside the Windows guest (docs/06 \"Installing tools without an agent\")");
    std::process::exit(2);
}

#[cfg(windows)]
fn main() {
    std::process::exit(win::run());
}

#[cfg(windows)]
mod win {
    use std::io::Write;
    use std::os::windows::process::CommandExt;
    use std::path::{Path, PathBuf};
    use std::process::{Command, Stdio};
    use std::time::{Duration, Instant};

    use tools_setup::{MAX_VERSION_FILE, MOUNT_WAIT_SECS, install_command_line, is_tools_label, valid_version};
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::Security::{GetTokenInformation, TOKEN_ELEVATION, TOKEN_QUERY, TokenElevation};
    use windows_sys::Win32::Storage::FileSystem::{GetLogicalDrives, GetVolumeInformationW};
    use windows_sys::Win32::System::Threading::{CREATE_NO_WINDOW, GetCurrentProcess, OpenProcessToken};
    use windows_sys::Win32::UI::Shell::ShellExecuteW;
    use windows_sys::Win32::UI::WindowsAndMessaging::SW_SHOWNORMAL;

    fn wide(s: &str) -> Vec<u16> {
        s.encode_utf16().chain(std::iter::once(0)).collect()
    }

    fn log_path() -> PathBuf {
        let base = std::env::var_os("ProgramData").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
        base.join(r"Seemless\logs\tools-setup.log")
    }

    fn log(line: &str) {
        let path = log_path();
        if let Some(dir) = path.parent() {
            let _ = std::fs::create_dir_all(dir);
        }
        if let Ok(mut f) = std::fs::OpenOptions::new().create(true).append(true).open(&path) {
            let secs = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
            let _ = writeln!(f, "[{secs}] seemless-tools-setup {}: {line}", env!("CARGO_PKG_VERSION"));
        }
    }

    fn elevated() -> bool {
        unsafe {
            let mut token: HANDLE = std::ptr::null_mut();
            if OpenProcessToken(GetCurrentProcess(), TOKEN_QUERY, &mut token) == 0 {
                return false;
            }
            let mut e = TOKEN_ELEVATION { TokenIsElevated: 0 };
            let mut len = 0u32;
            let ok = GetTokenInformation(
                token,
                TokenElevation,
                &mut e as *mut _ as *mut _,
                std::mem::size_of::<TOKEN_ELEVATION>() as u32,
                &mut len,
            ) != 0;
            CloseHandle(token);
            ok && e.TokenIsElevated != 0
        }
    }

    /// `X:\` of the first drive labelled SEEMLESS_TOOLS.
    fn find_tools() -> Option<PathBuf> {
        let mask = unsafe { GetLogicalDrives() };
        for i in 0..26u32 {
            if mask & (1 << i) == 0 {
                continue;
            }
            let root = format!("{}:\\", (b'A' + i as u8) as char);
            let w = wide(&root);
            let mut name = [0u16; 64];
            let ok = unsafe {
                GetVolumeInformationW(
                    w.as_ptr(),
                    name.as_mut_ptr(),
                    name.len() as u32,
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    std::ptr::null_mut(),
                    0,
                )
            } != 0;
            if !ok {
                continue;
            }
            let end = name.iter().position(|&c| c == 0).unwrap_or(name.len());
            if is_tools_label(&String::from_utf16_lossy(&name[..end])) {
                return Some(PathBuf::from(root));
            }
        }
        None
    }

    fn tools_version(root: &Path) -> Result<String, String> {
        let file = root.join("version.txt");
        let len = std::fs::metadata(&file).map_err(|e| format!("{}: {e}", file.display()))?.len();
        if len > MAX_VERSION_FILE {
            return Err(format!("{} is too large", file.display()));
        }
        let text = std::fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
        valid_version(&text).map(str::to_owned).ok_or_else(|| format!("{} holds no valid version", file.display()))
    }

    /// Not elevated (started by hand): ask for elevation once, then exit.
    fn relaunch_elevated() -> i32 {
        let Ok(exe) = std::env::current_exe() else { return 1 };
        let file = wide(&exe.to_string_lossy());
        let verb = wide("runas");
        let r = unsafe {
            ShellExecuteW(std::ptr::null_mut(), verb.as_ptr(), file.as_ptr(), std::ptr::null(), std::ptr::null(), SW_SHOWNORMAL)
        };
        if r as usize > 32 {
            log("not elevated: asked Windows to run me as an administrator");
            0
        } else {
            log("not elevated, and elevation was refused or failed");
            1
        }
    }

    pub fn run() -> i32 {
        log("started");
        if !elevated() {
            return relaunch_elevated();
        }
        let deadline = Instant::now() + Duration::from_secs(MOUNT_WAIT_SECS);
        let root = loop {
            if let Some(r) = find_tools() {
                break r;
            }
            if Instant::now() >= deadline {
                log(&format!("no volume labelled {} appeared within {MOUNT_WAIT_SECS} s", tools_setup::VOLUME_LABEL));
                return 1;
            }
            std::thread::sleep(Duration::from_secs(2));
        };
        let version = match tools_version(&root) {
            Ok(v) => v,
            Err(e) => {
                log(&e);
                return 1;
            }
        };
        let script = root.join("install.cmd");
        if !script.is_file() {
            log(&format!("{} not found", script.display()));
            return 1;
        }
        let log_file = log_path();
        let line = match install_command_line(&script.to_string_lossy(), &log_file.to_string_lossy()) {
            Ok(l) => l,
            Err(e) => {
                log(&e);
                return 1;
            }
        };
        log(&format!("installing tools {version} from {}", root.display()));
        let windir = std::env::var_os("SystemRoot").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\Windows"));
        let status = Command::new(windir.join(r"System32\cmd.exe"))
            .raw_arg(line)
            .current_dir(&root)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .creation_flags(CREATE_NO_WINDOW)
            .status();
        match status {
            Ok(s) => {
                let code = s.code().unwrap_or(1);
                log(&format!("install.cmd exited with {code}"));
                code
            }
            Err(e) => {
                log(&format!("starting install.cmd: {e}"));
                1
            }
        }
    }
}
