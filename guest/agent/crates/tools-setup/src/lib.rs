//! `seemless-tools-setup.exe` (docs/06 "Installing tools without an agent"):
//! the one program the Mac sends to a VM that has no Seemless agent yet.
//!
//! The Mac hot-plugs two drives: the tools CD (volume `SEEMLESS_TOOLS`:
//! `install.cmd`, `version.txt`, `agent\`, `drivers\`) and a small `SLRUN`
//! launch drive holding only this exe. The guest's logon task
//! `\Seemless\Launcher` (image/guest/SeemlessLauncher.ps1, elevated) copies
//! the exe to %TEMP% and starts it. It waits for the tools CD, checks it,
//! runs its `install.cmd` (drivers through pnputil, then the agent service)
//! and logs to `%ProgramData%\Seemless\logs\tools-setup.log`. Once the agent
//! service runs, the Mac sees its Hello and unplugs both drives.
//!
//! This file is the platform-free part (tested on the Mac); `main.rs` is
//! the Windows side.

/// Volume label of the tools CD (kit `GuestTools.volumeLabel`).
pub const VOLUME_LABEL: &str = "SEEMLESS_TOOLS";
/// Largest `version.txt` read from the CD (the host and the service use
/// the same bound).
pub const MAX_VERSION_FILE: u64 = 256;
/// Longest tools version accepted.
pub const MAX_VERSION_LEN: usize = 64;
/// How long to wait for Windows to mount the tools CD. The launch drive and
/// the CD are plugged in together, but either may mount first.
pub const MOUNT_WAIT_SECS: u64 = 120;

/// The trimmed version if it is 1–64 printable ASCII characters.
pub fn valid_version(text: &str) -> Option<&str> {
    let v = text.trim();
    if v.is_empty() || v.len() > MAX_VERSION_LEN || !v.bytes().all(|b| (0x20..0x7f).contains(&b)) {
        return None;
    }
    Some(v)
}

/// Whether a volume label is the tools CD's (case-insensitive, as Windows
/// may report ISO 9660 labels in either case).
pub fn is_tools_label(label: &str) -> bool {
    label.trim().eq_ignore_ascii_case(VOLUME_LABEL)
}

/// The command line for `cmd.exe` that runs `script` with its output
/// appended to `log`. cmd's `/s` strips the outer quotes and keeps the rest
/// verbatim, so both paths may hold spaces; a path holding a quote or a
/// character cmd treats specially is refused.
pub fn install_command_line(script: &str, log: &str) -> Result<String, String> {
    for p in [script, log] {
        if p.is_empty() || p.chars().any(|c| matches!(c, '"' | '%' | '^' | '&' | '|' | '<' | '>' | '\r' | '\n')) {
            return Err(format!("unusable path {p:?}"));
        }
    }
    Ok(format!(r#"/d /s /c ""{script}" >> "{log}" 2>&1""#))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn versions_are_bounded_and_printable() {
        assert_eq!(valid_version("0.0.18 (5361c70b1d2e)\r\n"), Some("0.0.18 (5361c70b1d2e)"));
        assert_eq!(valid_version("   "), None);
        assert_eq!(valid_version("0.0.18\u{7}"), None);
        assert_eq!(valid_version(&"9".repeat(65)), None);
        assert_eq!(valid_version(&"9".repeat(64)).map(str::len), Some(64));
    }

    #[test]
    fn labels_compare_without_case() {
        assert!(is_tools_label("SEEMLESS_TOOLS"));
        assert!(is_tools_label("seemless_tools "));
        assert!(!is_tools_label("SLRUN"));
        assert!(!is_tools_label("SEEMLESS_TOOLS2"));
    }

    #[test]
    fn command_line_quotes_paths_and_refuses_odd_ones() {
        assert_eq!(
            install_command_line(r"D:\install.cmd", r"C:\ProgramData\Seemless\logs\tools-setup.log").unwrap(),
            r#"/d /s /c ""D:\install.cmd" >> "C:\ProgramData\Seemless\logs\tools-setup.log" 2>&1""#
        );
        assert!(install_command_line(r"D:\in stall.cmd", r"C:\x y\l.log").is_ok());
        for bad in [r#"D:\a".cmd"#, r"D:\a&b.cmd", r"D:\%x%.cmd", ""] {
            assert!(install_command_line(bad, r"C:\l.log").is_err(), "{bad}");
        }
    }
}
