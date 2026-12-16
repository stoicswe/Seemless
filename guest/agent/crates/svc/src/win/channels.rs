//! Byte channels (channel.v1; runner contract §2A.9, docs/06 "Service: byte
//! channels"). The host hot-adds a virtio-serial port
//! `app.seemless.chan.<name>`; vioserial publishes it as
//! `\\.\Global\app.seemless.chan.<name>` with a device ACL that admits only
//! SYSTEM and elevated administrators, so the user's own (unelevated)
//! programs get "Access is denied". The service, as SYSTEM, replaces that
//! ACL: SYSTEM and Administrators full, interactive users read/write (the
//! same grant as the session pipe). The change lives on the device object,
//! so it lasts until the port goes (QEMU stops) or Windows restarts; the
//! host asks again before every use.
//!
//! The service never reads or writes the port: it opens it only with
//! READ_CONTROL | WRITE_DAC and closes it at once.

use std::ptr::null_mut;
use std::thread;
use std::time::{Duration, Instant};

use windows_sys::Win32::Foundation::{CloseHandle, GetLastError, LocalFree, INVALID_HANDLE_VALUE};
use windows_sys::Win32::Security::Authorization::{
    ConvertStringSecurityDescriptorToSecurityDescriptorW, SetSecurityInfo, SDDL_REVISION_1, SE_FILE_OBJECT,
};
use windows_sys::Win32::Security::{
    GetSecurityDescriptorDacl, ACL, DACL_SECURITY_INFORMATION, PROTECTED_DACL_SECURITY_INFORMATION, PSECURITY_DESCRIPTOR,
};
use windows_sys::Win32::Storage::FileSystem::{CreateFileW, FILE_SHARE_READ, FILE_SHARE_WRITE, OPEN_EXISTING};

use crate::router::channel_port_path;
use transport::win::wide;

/// The port's new DACL (protected: nothing inherited).
pub const PORT_SDDL: &str = "D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)";
/// How long Windows gets to publish a port the host just added (S9 E5: ~4 s).
pub const PUBLISH_WAIT: Duration = Duration::from_secs(15);

const READ_CONTROL: u32 = 0x0002_0000;
const WRITE_DAC: u32 = 0x0004_0000;
const ERROR_FILE_NOT_FOUND: u32 = 2;
/// The port's name exists but its device isn't started yet (seen on wp42
/// right after a hot-add, 2026-12-15): wait as for not-found.
const ERROR_NO_SUCH_DEVICE: u32 = 433;
const ERROR_PATH_NOT_FOUND: u32 = 3;
const ERROR_ACCESS_DENIED: u32 = 5;
const ERROR_SHARING_VIOLATION: u32 = 32;
const ERROR_ALREADY_EXISTS: u32 = 183;

/// Makes channel `name` openable by interactive users. Blocks up to
/// [`PUBLISH_WAIT`]; run it on a worker thread.
pub fn prepare(name: &str) -> Result<(), String> {
    // Only `app.seemless.chan.<valid name>`: never the agent's own ports.
    let path = channel_port_path(name)?;
    let w = wide(&path);
    let start = Instant::now();
    let handle = loop {
        let h = unsafe {
            CreateFileW(w.as_ptr(), READ_CONTROL | WRITE_DAC, FILE_SHARE_READ | FILE_SHARE_WRITE, null_mut(), OPEN_EXISTING, 0, null_mut())
        };
        if h != INVALID_HANDLE_VALUE {
            break h;
        }
        let err = unsafe { GetLastError() };
        match err {
            ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND | ERROR_NO_SUCH_DEVICE if start.elapsed() < PUBLISH_WAIT => {
                thread::sleep(Duration::from_millis(250))
            }
            ERROR_FILE_NOT_FOUND | ERROR_PATH_NOT_FOUND | ERROR_NO_SUCH_DEVICE => {
                return Err(format!("{path} did not appear within {} s", PUBLISH_WAIT.as_secs()));
            }
            // vioserial admits one opener: a program has the port open, so
            // it was prepared before (SYSTEM is never denied by the ACL).
            ERROR_ACCESS_DENIED | ERROR_SHARING_VIOLATION | ERROR_ALREADY_EXISTS => {
                crate::log(&format!("{path} is open in a program (error {err}); its security is left as it is"));
                return Ok(());
            }
            _ => return Err(format!("opening {path}: {}", std::io::Error::from_raw_os_error(err as i32))),
        }
    };
    let result = set_dacl(handle);
    unsafe { CloseHandle(handle) };
    result.map_err(|e| format!("setting the security of {path}: {e}"))?;
    crate::log(&format!("{path} ready for interactive users after {} ms", start.elapsed().as_millis()));
    Ok(())
}

fn set_dacl(handle: windows_sys::Win32::Foundation::HANDLE) -> Result<(), std::io::Error> {
    let sddl = wide(PORT_SDDL);
    let mut sd: PSECURITY_DESCRIPTOR = null_mut();
    if unsafe { ConvertStringSecurityDescriptorToSecurityDescriptorW(sddl.as_ptr(), SDDL_REVISION_1, &mut sd, null_mut()) } == 0 {
        return Err(std::io::Error::last_os_error());
    }
    let mut present = 0;
    let mut defaulted = 0;
    let mut dacl: *mut ACL = null_mut();
    let result = if unsafe { GetSecurityDescriptorDacl(sd, &mut present, &mut dacl, &mut defaulted) } == 0 {
        Err(std::io::Error::last_os_error())
    } else {
        let rc = unsafe {
            SetSecurityInfo(
                handle,
                SE_FILE_OBJECT,
                DACL_SECURITY_INFORMATION | PROTECTED_DACL_SECURITY_INFORMATION,
                null_mut(),
                null_mut(),
                dacl,
                null_mut(),
            )
        };
        if rc == 0 { Ok(()) } else { Err(std::io::Error::from_raw_os_error(rc as i32)) }
    };
    unsafe { LocalFree(sd) };
    result
}
