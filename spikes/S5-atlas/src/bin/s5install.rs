//! WP5.4 helper (throwaway, like the rest of this spike): installs the guest
//! agent on a VM that has none, through the SLRUN launcher (which runs a
//! plain .exe elevated). Finds a volume with `agent\install.cmd` (the S5OUT
//! USB disk attached with `vm run --usb`), runs it, and writes the output to
//! `<volume>\install-log.txt`.
#![windows_subsystem = "windows"]

fn main() {
    for letter in b'D'..=b'Z' {
        let root = format!("{}:\\", letter as char);
        let cmd = format!("{root}agent\\install.cmd");
        if !std::path::Path::new(&cmd).exists() {
            continue;
        }
        let out = std::process::Command::new("cmd.exe").args(["/c", &cmd]).output();
        let text = match out {
            Ok(o) => format!("exit {:?}\n{}\n{}", o.status.code(), String::from_utf8_lossy(&o.stdout), String::from_utf8_lossy(&o.stderr)),
            Err(e) => format!("could not run {cmd}: {e}"),
        };
        let _ = std::fs::write(format!("{root}install-log.txt"), text);
        return;
    }
}
