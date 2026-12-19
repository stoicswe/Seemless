//! The Win32 side of `process.v1` ([`crate::process`]).
//!
//! **Unelevated, with Explorer as the parent.** The session agent runs with
//! the user's elevated token (D16) and nothing it starts may inherit it. So
//! `CreateProcessW` gets `PROC_THREAD_ATTRIBUTE_PARENT_PROCESS` = the
//! session's shell (`GetShellWindow`'s process, normally `explorer.exe`):
//! the child takes the parent's (filtered, medium) token and shows Explorer
//! as its parent, and the agent still gets the process handle. Handles a
//! child inherits must then be handles *of the parent*, so captured output
//! pipes are duplicated into Explorer, listed with
//! `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`, and closed there after the start.
//!
//! **Packaged apps** (an AUMID): the agent starts itself unelevated
//! (`seemless-agent.exe --activate <aumid>`, by the same parent technique);
//! that helper calls `IApplicationActivationManager` and exits with the
//! pid. Never activated from the elevated agent itself: full-trust packages
//! take the caller's token and would run elevated.
//!
//! **One job object per launch**, created before the process runs (it is
//! started suspended), with a completion port: `WAIT_TREE` ends on
//! `JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO`, `WAIT_PROCESS` on the first
//! process's `JOB_OBJECT_MSG_EXIT_PROCESS`. The job has no
//! kill-on-close: detaching (the host left) leaves the programs running.
//! Processes another process starts for it through COM or DDE are not in
//! the job (a Store app activated by `notepad.exe`'s stub, say): accepted.
//! When a process cannot be put in a job (some Store apps), only that
//! process is followed.
//!
//! **Terminate:** graceful = `WM_CLOSE` to every visible top-level window of
//! the job's processes, then `TerminateJobObject` after the grace; force =
//! `TerminateJobObject` at once.

use std::collections::HashMap;
use std::ptr::{null, null_mut};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use transport::win::wide;
use windows_sys::Win32::Foundation::{CloseHandle, DUPLICATE_CLOSE_SOURCE, DUPLICATE_SAME_ACCESS, FALSE, HANDLE, HWND, INVALID_HANDLE_VALUE, LPARAM, STILL_ACTIVE, TRUE, WAIT_OBJECT_0};
use windows_sys::Win32::Security::{
    AddMandatoryAce, GetLengthSid, GetTokenInformation, InitializeAcl, InitializeSecurityDescriptor, SetSecurityDescriptorDacl, SetSecurityDescriptorOwner, SetSecurityDescriptorSacl,
    TokenDefaultDacl, TokenIntegrityLevel, TokenUser, ACL, PSECURITY_DESCRIPTOR, SECURITY_ATTRIBUTES, SECURITY_DESCRIPTOR, TOKEN_DEFAULT_DACL, TOKEN_MANDATORY_LABEL, TOKEN_QUERY, TOKEN_USER,
};
use windows_sys::Win32::Storage::FileSystem::{GetDriveTypeW, GetFileAttributesW, ReadFile, WriteFile, FILE_ATTRIBUTE_DIRECTORY, INVALID_FILE_ATTRIBUTES};
use windows_sys::Win32::Storage::Packaging::Appx::GetApplicationUserModelId;
use windows_sys::Win32::System::Diagnostics::ToolHelp::{CreateToolhelp32Snapshot, Process32FirstW, Process32NextW, PROCESSENTRY32W, TH32CS_SNAPPROCESS};
use windows_sys::Win32::System::IO::{CreateIoCompletionPort, GetQueuedCompletionStatus, PostQueuedCompletionStatus, OVERLAPPED};
use windows_sys::Win32::System::JobObjects::{
    AssignProcessToJobObject, CreateJobObjectW, JobObjectAssociateCompletionPortInformation, JobObjectBasicProcessIdList, JobObjectExtendedLimitInformation, QueryInformationJobObject,
    SetInformationJobObject, TerminateJobObject, JOBOBJECT_ASSOCIATE_COMPLETION_PORT, JOBOBJECT_BASIC_PROCESS_ID_LIST, JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JOB_OBJECT_LIMIT_BREAKAWAY_OK,
};
use windows_sys::Win32::System::Pipes::CreatePipe;
use windows_sys::Win32::System::SystemInformation::GetSystemDirectoryW;
use windows_sys::Win32::System::Threading::{
    CreateProcessW, DeleteProcThreadAttributeList, GetCurrentProcess, OpenProcessToken, GetExitCodeProcess, InitializeProcThreadAttributeList, OpenProcess, ResumeThread, TerminateProcess, UpdateProcThreadAttribute,
    WaitForSingleObject, CREATE_NEW_CONSOLE, CREATE_NO_WINDOW, CREATE_SUSPENDED, CREATE_UNICODE_ENVIRONMENT, EXTENDED_STARTUPINFO_PRESENT, LPPROC_THREAD_ATTRIBUTE_LIST, PROCESS_CREATE_PROCESS,
    PROCESS_DUP_HANDLE, PROCESS_INFORMATION, PROCESS_QUERY_LIMITED_INFORMATION, PROCESS_SET_QUOTA, PROCESS_SYNCHRONIZE, PROCESS_TERMINATE, PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
    PROC_THREAD_ATTRIBUTE_PARENT_PROCESS, STARTF_USESHOWWINDOW, STARTF_USESTDHANDLES, STARTUPINFOEXW,
};
use windows_sys::Win32::UI::Shell::{SHGetFileInfoW, SHFILEINFOW, SHGFI_EXETYPE};
use windows_sys::Win32::UI::WindowsAndMessaging::{EnumWindows, GetShellWindow, GetWindow, GetWindowThreadProcessId, IsWindowVisible, PostMessageW, GW_OWNER, SW_SHOWNORMAL, WM_CLOSE};

use crate::process::{Event, Plan, Program, Refusal, Resolved, Spawner, Started};

const JOB_OBJECT_MSG_EXIT_PROCESS: u32 = 7;
const JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS: u32 = 8;
const JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO: u32 = 4;
/// Posted to a launch's port to end its watcher without an event.
const DETACH: u32 = 0xD37A_C400;
/// Exit code given to processes the agent ends.
const TERMINATED_CODE: u32 = 1;
/// `DRIVE_REMOVABLE`, `DRIVE_FIXED`: the drives programs may start from
/// (the SLRUN USB drive is removable).
const DRIVE_REMOVABLE: u32 = 2;
const DRIVE_FIXED: u32 = 3;

/// A Win32 handle closed on drop.
struct Owned(HANDLE);
unsafe impl Send for Owned {}
unsafe impl Sync for Owned {}
impl Drop for Owned {
    fn drop(&mut self) {
        if !self.0.is_null() && self.0 != INVALID_HANDLE_VALUE {
            unsafe { CloseHandle(self.0) };
        }
    }
}

fn last_error(what: &str) -> String {
    format!("{what}: {}", std::io::Error::last_os_error())
}

/// One launch's state, shared by its watcher and terminate threads.
struct Shared {
    id: u64,
    pid: u32,
    process: Owned,
    /// None: the process could not be put in a job.
    job: Option<Owned>,
    port: Owned,
    terminated: AtomicBool,
    forced: AtomicBool,
    ended: AtomicBool,
    /// A packaged app's AUMID: its processes are followed by identity
    /// (`follow_package`), because the activated process often starts the
    /// real instance and exits before it can be put in the job.
    aumid: Option<String>,
    followed: Mutex<HashMap<u32, Owned>>,
}

impl Shared {
    fn pids(&self) -> Vec<u32> {
        let mut out = self.job_pids();
        for p in self.followed.lock().unwrap().keys() {
            if !out.contains(p) {
                out.push(*p);
            }
        }
        out
    }

    fn job_pids(&self) -> Vec<u32> {
        let Some(job) = &self.job else { return vec![self.pid] };
        #[repr(C)]
        struct List {
            head: JOBOBJECT_BASIC_PROCESS_ID_LIST,
            more: [usize; 255],
        }
        let mut list: List = unsafe { std::mem::zeroed() };
        let ok = unsafe { QueryInformationJobObject(job.0, JobObjectBasicProcessIdList, (&mut list as *mut List).cast(), size_of::<List>() as u32, null_mut()) };
        if ok == 0 {
            return vec![self.pid];
        }
        let n = (list.head.NumberOfProcessIdsInList as usize).min(256);
        let ids: &[usize] = unsafe { std::slice::from_raw_parts(list.head.ProcessIdList.as_ptr(), n) };
        ids.iter().map(|&p| p as u32).collect()
    }

    fn kill(&self) {
        self.forced.store(true, Ordering::SeqCst);
        self.terminated.store(true, Ordering::SeqCst);
        match &self.job {
            Some(job) => unsafe { TerminateJobObject(job.0, TERMINATED_CODE) },
            None => unsafe { TerminateProcess(self.process.0, TERMINATED_CODE) },
        };
        for h in self.followed.lock().unwrap().values() {
            unsafe { TerminateProcess(h.0, TERMINATED_CODE) };
        }
    }

    /// Adds every running process of the package app (same AUMID, opened
    /// with the rights a follower needs; elevated or foreign ones fail to
    /// open and are skipped), puts each in the job when possible, drops the
    /// ones that ended. Returns how many are alive and the last exit code.
    fn follow_package(&self, last_code: &mut u32) -> usize {
        let Some(aumid) = &self.aumid else { return 0 };
        let mut followed = self.followed.lock().unwrap();
        for (pid, h) in package_processes(aumid) {
            if let std::collections::hash_map::Entry::Vacant(e) = followed.entry(pid) {
                if let Some(job) = &self.job {
                    unsafe { AssignProcessToJobObject(job.0, h.0) };
                }
                e.insert(h);
            }
        }
        followed.retain(|_, h| {
            if unsafe { WaitForSingleObject(h.0, 0) } == WAIT_OBJECT_0 {
                unsafe { GetExitCodeProcess(h.0, last_code) };
                false
            } else {
                true
            }
        });
        followed.len()
    }
}

/// Processes in this session whose AppUserModelID is `aumid`.
fn package_processes(aumid: &str) -> Vec<(u32, Owned)> {
    let snap = unsafe { CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0) };
    if snap == INVALID_HANDLE_VALUE {
        return Vec::new();
    }
    let snap = Owned(snap);
    let mut out = Vec::new();
    let mut e: PROCESSENTRY32W = unsafe { std::mem::zeroed() };
    e.dwSize = size_of::<PROCESSENTRY32W>() as u32;
    let mut ok = unsafe { Process32FirstW(snap.0, &mut e) };
    while ok != 0 {
        let pid = e.th32ProcessID;
        if pid != 0 {
            let h = unsafe { OpenProcess(PROCESS_SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE, pid) };
            if !h.is_null() {
                let h = Owned(h);
                let mut buf = [0u16; 512];
                let mut len = buf.len() as u32;
                if unsafe { GetApplicationUserModelId(h.0, &mut len, buf.as_mut_ptr()) } == 0 {
                    let n = (len as usize).saturating_sub(1).min(buf.len());
                    if String::from_utf16_lossy(&buf[..n]).eq_ignore_ascii_case(aumid) {
                        out.push((pid, h));
                    }
                }
            }
        }
        ok = unsafe { Process32NextW(snap.0, &mut e) };
    }
    out
}

type Sink = Arc<dyn Fn(Event) + Send + Sync>;

pub struct Win32Spawner {
    sink: Sink,
    launches: Arc<Mutex<HashMap<u64, Arc<Shared>>>>,
    /// Interactive launches' stdin writers (shell.v1).
    inputs: HashMap<u64, Input>,
    system32: String,
}

/// An interactive launch's stdin: a queue drained by a writer thread.
struct Input {
    tx: std::sync::mpsc::Sender<Option<Vec<u8>>>,
    queued: Arc<std::sync::atomic::AtomicUsize>,
    done: Arc<AtomicBool>,
}

/// Writes queued bytes to `pipe` until a `None` (close), a write error, or
/// the launch's end.
fn spawn_writer(id: u64, pipe: Owned, shared: Arc<Shared>, sink: Sink) -> Input {
    let (tx, rx) = std::sync::mpsc::channel::<Option<Vec<u8>>>();
    let queued = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let done = Arc::new(AtomicBool::new(false));
    let (q, d) = (queued.clone(), done.clone());
    let spawned = std::thread::Builder::new().name(format!("launch {id} stdin")).spawn(move || {
        let pipe = pipe;
        loop {
            match rx.recv_timeout(Duration::from_millis(500)) {
                Ok(Some(data)) => {
                    let mut off = 0;
                    while off < data.len() {
                        let mut n = 0u32;
                        let ok = unsafe { WriteFile(pipe.0, data[off..].as_ptr(), (data.len() - off) as u32, &mut n, null_mut()) };
                        if ok == 0 || n == 0 {
                            sink(Event::Log(format!("launch {id}: stdin closed by the program ({})", std::io::Error::last_os_error())));
                            d.store(true, Ordering::SeqCst);
                            return;
                        }
                        off += n as usize;
                    }
                    q.fetch_sub(data.len(), Ordering::SeqCst);
                }
                Ok(None) | Err(std::sync::mpsc::RecvTimeoutError::Disconnected) => break,
                Err(std::sync::mpsc::RecvTimeoutError::Timeout) => {
                    if shared.ended.load(Ordering::SeqCst) {
                        break;
                    }
                }
            }
        }
        d.store(true, Ordering::SeqCst);
    });
    if spawned.is_err() {
        done.store(true, Ordering::SeqCst);
    }
    Input { tx, queued, done }
}

impl Win32Spawner {
    pub fn new(sink: impl Fn(Event) + Send + Sync + 'static) -> Self {
        let mut buf = [0u16; 260];
        let n = unsafe { GetSystemDirectoryW(buf.as_mut_ptr(), buf.len() as u32) } as usize;
        let system32 = if n > 0 && n < buf.len() { String::from_utf16_lossy(&buf[..n]) } else { r"C:\Windows\System32".into() };
        Self { sink: Arc::new(sink), launches: Arc::new(Mutex::new(HashMap::new())), inputs: HashMap::new(), system32 }
    }
}

/// The session's shell process (Explorer), opened for use as a parent.
fn shell_process() -> Result<(Owned, u32), Refusal> {
    let hwnd = unsafe { GetShellWindow() };
    if hwnd.is_null() {
        return Err(Refusal::unsupported("no shell (Explorer) in this session"));
    }
    let mut pid = 0u32;
    unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
    if pid == 0 {
        return Err(Refusal::unsupported("the shell's process is unknown"));
    }
    let h = unsafe { OpenProcess(PROCESS_CREATE_PROCESS | PROCESS_DUP_HANDLE | PROCESS_QUERY_LIMITED_INFORMATION, FALSE, pid) };
    if h.is_null() {
        return Err(Refusal { code: proto::v1::error::Code::Internal, message: last_error("opening the shell's process") });
    }
    Ok((Owned(h), pid))
}

/// Whether `path` is an existing file on a fixed or removable local drive.
fn check_file(path: &str) -> Result<(), Refusal> {
    let root = wide(&path[..3]);
    let t = unsafe { GetDriveTypeW(root.as_ptr()) };
    if t != DRIVE_FIXED && t != DRIVE_REMOVABLE {
        return Err(Refusal::denied(format!("{} is not a local drive", &path[..2])));
    }
    let a = unsafe { GetFileAttributesW(wide(path).as_ptr()) };
    if a == INVALID_FILE_ATTRIBUTES {
        return Err(Refusal::invalid(format!("not found: {path}")));
    }
    if a & FILE_ATTRIBUTE_DIRECTORY != 0 {
        return Err(Refusal::invalid(format!("a folder, not a program: {path}")));
    }
    Ok(())
}

fn check_dir(path: &str) -> Result<(), Refusal> {
    let a = unsafe { GetFileAttributesW(wide(path).as_ptr()) };
    if a == INVALID_FILE_ATTRIBUTES || a & FILE_ATTRIBUTE_DIRECTORY == 0 {
        return Err(Refusal::invalid(format!("working folder not found: {path}")));
    }
    Ok(())
}

/// Whether an exe is a console program (`SHGFI_EXETYPE`: PE with a zero
/// high word).
fn is_console(exe: &str) -> bool {
    let mut info: SHFILEINFOW = unsafe { std::mem::zeroed() };
    let r = unsafe { SHGetFileInfoW(wide(exe).as_ptr(), 0, &mut info, size_of::<SHFILEINFOW>() as u32, SHGFI_EXETYPE) };
    (r & 0xFFFF) as u16 == 0x4550 && (r >> 16) & 0xFFFF == 0
}

/// A pipe whose write end lives in `parent` (inheritable there).
struct Capture {
    read: Owned,
    /// The write end's value in the parent's handle table.
    remote: HANDLE,
}

fn capture_pipe(parent: HANDLE) -> Result<Capture, String> {
    let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: null_mut(), bInheritHandle: FALSE };
    let (mut r, mut w) = (null_mut(), null_mut());
    if unsafe { CreatePipe(&mut r, &mut w, &sa, 64 * 1024) } == 0 {
        return Err(last_error("CreatePipe"));
    }
    let read = Owned(r);
    let write = Owned(w);
    let mut remote: HANDLE = null_mut();
    if unsafe { windows_sys::Win32::Foundation::DuplicateHandle(GetCurrentProcess(), write.0, parent, &mut remote, 0, TRUE, DUPLICATE_SAME_ACCESS) } == 0 {
        return Err(last_error("duplicating the pipe into the shell"));
    }
    Ok(Capture { read, remote })
}

/// A pipe whose read end lives in `parent` (inheritable there): a child's stdin.
struct Feed {
    write: Owned,
    /// The read end's value in the parent's handle table.
    remote: HANDLE,
}

fn input_pipe(parent: HANDLE) -> Result<Feed, String> {
    let sa = SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: null_mut(), bInheritHandle: FALSE };
    let (mut r, mut w) = (null_mut(), null_mut());
    if unsafe { CreatePipe(&mut r, &mut w, &sa, 64 * 1024) } == 0 {
        return Err(last_error("CreatePipe"));
    }
    let read = Owned(r);
    let write = Owned(w);
    let mut remote: HANDLE = null_mut();
    if unsafe { windows_sys::Win32::Foundation::DuplicateHandle(GetCurrentProcess(), read.0, parent, &mut remote, 0, TRUE, DUPLICATE_SAME_ACCESS) } == 0 {
        return Err(last_error("duplicating the stdin pipe into the shell"));
    }
    Ok(Feed { write, remote })
}

fn close_remote(parent: HANDLE, h: HANDLE) {
    if !h.is_null() {
        unsafe { windows_sys::Win32::Foundation::DuplicateHandle(parent, h, null_mut(), null_mut(), 0, FALSE, DUPLICATE_CLOSE_SOURCE) };
    }
}

/// The security of a process started for the shell: the shell token's
/// default DACL, its user as owner and its integrity level as the mandatory
/// label. Without it the process and thread objects get the *elevated*
/// agent's default DACL and a High label (no write-up), and the user's own
/// Task Manager or `taskkill` gets "Access is denied" (seen on 0.0.17's
/// first builds). The buffers back the descriptor and must live as long as
/// it is used.
struct ShellSecurity {
    _dacl: Vec<u64>,
    _user: Vec<u64>,
    _label: Vec<u64>,
    _sacl: Vec<u64>,
    sd: Box<SECURITY_DESCRIPTOR>,
}

impl ShellSecurity {
    fn of(process: HANDLE) -> Result<Self, String> {
        let mut token: HANDLE = null_mut();
        if unsafe { OpenProcessToken(process, TOKEN_QUERY, &mut token) } == 0 {
            return Err(last_error("opening the shell's token"));
        }
        let token = Owned(token);
        let info = |class, what: &str| -> Result<Vec<u64>, String> {
            let mut len = 0u32;
            unsafe { GetTokenInformation(token.0, class, null_mut(), 0, &mut len) };
            if len == 0 || len > 64 * 1024 {
                return Err(last_error(what));
            }
            let mut buf = vec![0u64; (len as usize).div_ceil(8)];
            if unsafe { GetTokenInformation(token.0, class, buf.as_mut_ptr().cast(), (buf.len() * 8) as u32, &mut len) } == 0 {
                return Err(last_error(what));
            }
            Ok(buf)
        };
        let dacl = info(TokenDefaultDacl, "the shell token's default DACL")?;
        let user = info(TokenUser, "the shell token's user")?;
        let label = info(TokenIntegrityLevel, "the shell token's integrity level")?;
        let label_sid = unsafe { (*(label.as_ptr() as *const TOKEN_MANDATORY_LABEL)).Label.Sid };
        // ACL header (8) + SYSTEM_MANDATORY_LABEL_ACE header and mask (8) + the SID.
        let sacl_len = 16 + unsafe { GetLengthSid(label_sid) } as usize;
        let mut sacl = vec![0u64; sacl_len.div_ceil(8) + 1];
        let acl = sacl.as_mut_ptr() as *mut ACL;
        const ACL_REVISION: u32 = 2;
        const SYSTEM_MANDATORY_LABEL_NO_WRITE_UP: u32 = 1;
        if unsafe { InitializeAcl(acl, (sacl.len() * 8) as u32, ACL_REVISION) } == 0
            || unsafe { AddMandatoryAce(acl, ACL_REVISION, 0, SYSTEM_MANDATORY_LABEL_NO_WRITE_UP, label_sid) } == 0
        {
            return Err(last_error("building the integrity label"));
        }
        let mut sd: Box<SECURITY_DESCRIPTOR> = Box::new(unsafe { std::mem::zeroed() });
        let psd: PSECURITY_DESCRIPTOR = (&mut *sd as *mut SECURITY_DESCRIPTOR).cast();
        unsafe {
            let d = &*(dacl.as_ptr() as *const TOKEN_DEFAULT_DACL);
            let u = &*(user.as_ptr() as *const TOKEN_USER);
            if InitializeSecurityDescriptor(psd, 1) == 0
                || SetSecurityDescriptorDacl(psd, TRUE, d.DefaultDacl, FALSE) == 0
                || SetSecurityDescriptorOwner(psd, u.User.Sid, FALSE) == 0
                || SetSecurityDescriptorSacl(psd, TRUE, acl, FALSE) == 0
            {
                return Err(last_error("building the process security descriptor"));
            }
        }
        Ok(Self { _dacl: dacl, _user: user, _label: label, _sacl: sacl, sd })
    }

    fn attributes(&mut self) -> SECURITY_ATTRIBUTES {
        SECURITY_ATTRIBUTES { nLength: size_of::<SECURITY_ATTRIBUTES>() as u32, lpSecurityDescriptor: (&mut *self.sd as *mut SECURITY_DESCRIPTOR).cast(), bInheritHandle: FALSE }
    }
}

/// `CreateProcessW` with `parent` as the parent process, suspended.
fn create_as_child_of(parent: HANDLE, exe: &str, command_line: &str, cwd: &str, stdio: Option<(HANDLE, HANDLE)>, stdin: Option<HANDLE>, console: bool) -> Result<PROCESS_INFORMATION, String> {
    let count = if stdio.is_some() { 2 } else { 1 };
    let mut size = 0usize;
    unsafe { InitializeProcThreadAttributeList(null_mut(), count, 0, &mut size) };
    let mut buf = vec![0u8; size];
    let list = buf.as_mut_ptr() as LPPROC_THREAD_ATTRIBUTE_LIST;
    if unsafe { InitializeProcThreadAttributeList(list, count, 0, &mut size) } == 0 {
        return Err(last_error("InitializeProcThreadAttributeList"));
    }
    struct List(LPPROC_THREAD_ATTRIBUTE_LIST);
    impl Drop for List {
        fn drop(&mut self) {
            unsafe { DeleteProcThreadAttributeList(self.0) };
        }
    }
    let _guard = List(list);
    let parent_value = parent;
    if unsafe { UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_PARENT_PROCESS as usize, (&parent_value as *const HANDLE).cast(), size_of::<HANDLE>(), null_mut(), null()) } == 0 {
        return Err(last_error("parent process attribute"));
    }
    let mut handles: Vec<HANDLE> = stdio.map_or(Vec::new(), |(o, e)| vec![o, e]);
    if stdio.is_some() {
        handles.extend(stdin);
    }
    if stdio.is_some() && unsafe { UpdateProcThreadAttribute(list, 0, PROC_THREAD_ATTRIBUTE_HANDLE_LIST as usize, handles.as_ptr().cast(), handles.len() * size_of::<HANDLE>(), null_mut(), null()) } == 0 {
        return Err(last_error("handle list attribute"));
    }
    let mut si: STARTUPINFOEXW = unsafe { std::mem::zeroed() };
    si.StartupInfo.cb = size_of::<STARTUPINFOEXW>() as u32;
    si.lpAttributeList = list;
    si.StartupInfo.dwFlags = STARTF_USESHOWWINDOW;
    si.StartupInfo.wShowWindow = SW_SHOWNORMAL as u16;
    if let Some((o, e)) = stdio {
        si.StartupInfo.dwFlags |= STARTF_USESTDHANDLES;
        si.StartupInfo.hStdOutput = o;
        si.StartupInfo.hStdError = e;
        si.StartupInfo.hStdInput = stdin.unwrap_or(null_mut());
    }
    let mut flags = EXTENDED_STARTUPINFO_PRESENT | CREATE_SUSPENDED | CREATE_UNICODE_ENVIRONMENT;
    if console {
        flags |= if stdio.is_some() { CREATE_NO_WINDOW } else { CREATE_NEW_CONSOLE };
    }
    let app = wide(exe);
    let mut line = wide(command_line);
    let dir = if cwd.is_empty() { exe.rsplit_once('\\').map(|(d, _)| if d.len() == 2 { format!("{d}\\") } else { d.to_string() }).unwrap_or_default() } else { cwd.to_string() };
    let dir_w = wide(&dir);
    let mut security = ShellSecurity::of(parent)?;
    let process_sa = security.attributes();
    let thread_sa = security.attributes();
    let mut pi: PROCESS_INFORMATION = unsafe { std::mem::zeroed() };
    let ok = unsafe {
        CreateProcessW(app.as_ptr(), line.as_mut_ptr(), &process_sa, &thread_sa, if stdio.is_some() { TRUE } else { FALSE }, flags, null(), if dir.is_empty() { null() } else { dir_w.as_ptr() }, &si.StartupInfo, &mut pi)
    };
    if ok == 0 {
        return Err(last_error("CreateProcess"));
    }
    Ok(pi)
}

/// A job with a completion port, keyed by the launch id.
fn new_job(id: u64) -> Result<(Owned, Owned), String> {
    let port = unsafe { CreateIoCompletionPort(INVALID_HANDLE_VALUE, null_mut(), 0, 1) };
    if port.is_null() {
        return Err(last_error("CreateIoCompletionPort"));
    }
    let port = Owned(port);
    let job = unsafe { CreateJobObjectW(null(), null()) };
    if job.is_null() {
        return Err(last_error("CreateJobObject"));
    }
    let job = Owned(job);
    let assoc = JOBOBJECT_ASSOCIATE_COMPLETION_PORT { CompletionKey: id as usize as *mut _, CompletionPort: port.0 };
    if unsafe { SetInformationJobObject(job.0, JobObjectAssociateCompletionPortInformation, (&assoc as *const JOBOBJECT_ASSOCIATE_COMPLETION_PORT).cast(), size_of::<JOBOBJECT_ASSOCIATE_COMPLETION_PORT>() as u32) } == 0 {
        return Err(last_error("job completion port"));
    }
    // A child may leave the job when it asks to (`CREATE_BREAKAWAY_FROM_JOB`),
    // as it can on Windows outside a job. Without this Windows refuses such a
    // CreateProcess with ERROR_ACCESS_DENIED: Ubisoft's game starter starts
    // Ubisoft Connect that way, so Rainbow Six Siege quit with 42 (0.0.25).
    // Children that don't ask stay in the job and `WAIT_TREE` still waits.
    let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_BREAKAWAY_OK;
    if unsafe { SetInformationJobObject(job.0, JobObjectExtendedLimitInformation, (&limits as *const JOBOBJECT_EXTENDED_LIMIT_INFORMATION).cast(), size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32) } == 0 {
        return Err(last_error("job limits"));
    }
    Ok((job, port))
}

/// Follows a launch to its end (per `wait_tree`), then reports the exit.
fn watch(shared: Arc<Shared>, wait_tree: bool, outputs: Vec<std::thread::JoinHandle<()>>, sink: Sink, table: Arc<Mutex<HashMap<u64, Arc<Shared>>>>) {
    let id = shared.id;
    let _ = std::thread::Builder::new().name(format!("launch {id}")).spawn(move || {
        let started = Instant::now();
        let mut package_code = 0u32;
        let mut empty_scans = 0;
        let detached = loop {
            if shared.aumid.is_some() {
                // Packaged app (either wait mode): until no process of the
                // app is left, checked twice a second apart, and not in the
                // first 3 s (the activated process may hand over first).
                let (mut msg, mut key, mut ov): (u32, usize, *mut OVERLAPPED) = (0, 0, null_mut());
                if unsafe { GetQueuedCompletionStatus(shared.port.0, &mut msg, &mut key, &mut ov, 1000) } != 0 && msg == DETACH {
                    break true;
                }
                let alive = shared.follow_package(&mut package_code);
                let first_alive = unsafe { WaitForSingleObject(shared.process.0, 0) } != WAIT_OBJECT_0;
                empty_scans = if alive == 0 && !first_alive { empty_scans + 1 } else { 0 };
                if empty_scans >= 2 && started.elapsed() >= Duration::from_secs(3) {
                    break false;
                }
            } else if shared.job.is_some() {
                let (mut msg, mut key, mut ov): (u32, usize, *mut OVERLAPPED) = (0, 0, null_mut());
                let ok = unsafe { GetQueuedCompletionStatus(shared.port.0, &mut msg, &mut key, &mut ov, 1000) };
                if ok == 0 {
                    // Timeout: a job whose last process ended before the port
                    // was set never reports; check the first process.
                    if !wait_tree && unsafe { WaitForSingleObject(shared.process.0, 0) } == WAIT_OBJECT_0 {
                        break false;
                    }
                    continue;
                }
                match msg {
                    DETACH => break true,
                    JOB_OBJECT_MSG_ACTIVE_PROCESS_ZERO if wait_tree => break false,
                    JOB_OBJECT_MSG_EXIT_PROCESS | JOB_OBJECT_MSG_ABNORMAL_EXIT_PROCESS if !wait_tree && ov as usize as u32 == shared.pid => break false,
                    _ => {}
                }
            } else {
                let (mut msg, mut key, mut ov): (u32, usize, *mut OVERLAPPED) = (0, 0, null_mut());
                if unsafe { GetQueuedCompletionStatus(shared.port.0, &mut msg, &mut key, &mut ov, 0) } != 0 && msg == DETACH {
                    break true;
                }
                if unsafe { WaitForSingleObject(shared.process.0, 500) } == WAIT_OBJECT_0 {
                    break false;
                }
            }
        };
        shared.ended.store(true, Ordering::SeqCst);
        table.lock().unwrap().remove(&id);
        if detached {
            return;
        }
        // Let the readers drain what the program wrote last (they end when
        // every write end is closed, i.e. the tree is gone).
        let deadline = Instant::now() + Duration::from_secs(2);
        for h in outputs {
            while !h.is_finished() && Instant::now() < deadline {
                std::thread::sleep(Duration::from_millis(20));
            }
        }
        let mut code = 0u32;
        unsafe { GetExitCodeProcess(shared.process.0, &mut code) };
        if shared.aumid.is_some() {
            // The app's last process to end decides.
            code = package_code;
        }
        if code == STILL_ACTIVE as u32 && wait_tree {
            // The first process's exit was not seen yet; the job is empty, so
            // it has ended: ask again shortly.
            std::thread::sleep(Duration::from_millis(50));
            unsafe { GetExitCodeProcess(shared.process.0, &mut code) };
        }
        sink(Event::Exited { launch_id: id, exit_code: code, terminated: shared.terminated.load(Ordering::SeqCst), forced: shared.forced.load(Ordering::SeqCst) });
    });
}

/// Starts the agent itself unelevated to activate a packaged app; its exit
/// code is the pid (0: failed).
fn activate_unelevated(parent: HANDLE, aumid: &str, args: &str) -> Result<u32, String> {
    let me = std::env::current_exe().map_err(|e| format!("own path: {e}"))?;
    let me = me.to_string_lossy().to_string();
    let mut line = String::new();
    line.push('"');
    line.push_str(&me);
    line.push_str("\" --activate ");
    crate::process::quote(aumid, &mut line);
    if !args.is_empty() {
        line.push_str(" --args ");
        crate::process::quote(args, &mut line);
    }
    let pi = create_as_child_of(parent, &me, &line, "", None, None, false)?;
    let process = Owned(pi.hProcess);
    let _thread = Owned(pi.hThread);
    unsafe { ResumeThread(pi.hThread) };
    if unsafe { WaitForSingleObject(process.0, 20_000) } != WAIT_OBJECT_0 {
        unsafe { TerminateProcess(process.0, 0) };
        return Err("the activation helper did not finish in 20 s".into());
    }
    let mut code = 0u32;
    unsafe { GetExitCodeProcess(process.0, &mut code) };
    if code == 0 || code == STILL_ACTIVE as u32 {
        return Err("the activation helper could not start the app".into());
    }
    Ok(code)
}

/// `IApplicationActivationManager::ActivateApplication` on an MTA thread.
pub fn activate(aumid: &str, args: &str) -> Result<u32, String> {
    use windows::core::HSTRING;
    use windows::Win32::System::Com::{CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_LOCAL_SERVER, COINIT_MULTITHREADED};
    use windows::Win32::UI::Shell::{ApplicationActivationManager, IApplicationActivationManager, AO_NONE};
    let (aumid, args) = (aumid.to_string(), args.to_string());
    std::thread::spawn(move || unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let r = (|| {
            let m: IApplicationActivationManager = CoCreateInstance(&ApplicationActivationManager, None, CLSCTX_LOCAL_SERVER).map_err(|e| format!("ApplicationActivationManager: {e}"))?;
            m.ActivateApplication(&HSTRING::from(aumid.as_str()), &HSTRING::from(args.as_str()), AO_NONE).map_err(|e| format!("ActivateApplication: {e}"))
        })();
        CoUninitialize();
        r
    })
    .join()
    .map_err(|_| "activation thread panicked".to_string())?
}

/// Resolves an Apps-folder id that is not an AUMID to its exe path and the
/// shortcut's arguments (`{KnownFolder}\rest`, an absolute path, or the
/// shell item's link target).
fn resolve_id(id: &str) -> Result<Resolved, Refusal> {
    use windows::core::{GUID, HSTRING, PCWSTR};
    use windows::Win32::System::Com::{CoInitializeEx, CoTaskMemFree, CoUninitialize, COINIT_MULTITHREADED};
    use windows::Win32::UI::Shell::{IShellItem2, SHCreateItemFromParsingName, SHGetKnownFolderPath, KF_FLAG_DEFAULT};
    use windows::Win32::Storage::EnhancedStorage::{PKEY_Link_Arguments, PKEY_Link_TargetParsingPath};
    let b = id.as_bytes();
    if b.len() > 3 && b[0].is_ascii_alphabetic() && b[1] == b':' && b[2] == b'\\' {
        return Ok(Resolved::Exe { path: id.to_string(), args: Vec::new() });
    }
    let id = id.to_string();
    std::thread::spawn(move || unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
        let r = (|| -> Result<Resolved, Refusal> {
            if id.starts_with('{') && let Some((guid, rest)) = id.split_once("}\\") {
                let guid = GUID::try_from(&guid[1..]).map_err(|_| Refusal::invalid("bad known-folder id"))?;
                let p = SHGetKnownFolderPath(&guid, KF_FLAG_DEFAULT, None).map_err(|e| Refusal::unsupported(format!("known folder: {e}")))?;
                let base = p.to_string().unwrap_or_default();
                CoTaskMemFree(Some(p.0 as *const _));
                return Ok(Resolved::Exe { path: format!("{base}\\{rest}"), args: Vec::new() });
            }
            let name = HSTRING::from(format!("shell:AppsFolder\\{id}"));
            let item: IShellItem2 = SHCreateItemFromParsingName(PCWSTR(name.as_ptr()), None).map_err(|e| Refusal::unsupported(format!("shell item: {e}")))?;
            let target = item.GetString(&PKEY_Link_TargetParsingPath).ok().and_then(|p| {
                let s = p.to_string().ok();
                CoTaskMemFree(Some(p.0 as *const _));
                s
            });
            let Some(target) = target.filter(|t| t.len() > 3 && t.as_bytes()[1] == b':') else {
                return Err(Refusal::unsupported(format!("{id} names no program file (start it from the Programs grid, or pass its path)")));
            };
            let args = item.GetString(&PKEY_Link_Arguments).ok().and_then(|p| {
                let s = p.to_string().ok();
                CoTaskMemFree(Some(p.0 as *const _));
                s
            });
            let args = args.map(|a| split_args(&a)).unwrap_or_default();
            Ok(Resolved::Exe { path: target, args })
        })();
        CoUninitialize();
        r
    })
    .join()
    .unwrap_or_else(|_| Err(Refusal::unsupported("resolver panicked")))
}

/// A shortcut's argument string as argv (`CommandLineToArgvW`).
fn split_args(s: &str) -> Vec<String> {
    use windows_sys::Win32::UI::Shell::CommandLineToArgvW;
    if s.trim().is_empty() {
        return Vec::new();
    }
    // CommandLineToArgvW treats the first item as the program: give it one.
    let with_program = format!("x {s}");
    let line = wide(&with_program);
    let mut n = 0i32;
    let argv = unsafe { CommandLineToArgvW(line.as_ptr(), &mut n) };
    if argv.is_null() {
        return Vec::new();
    }
    let mut out = Vec::new();
    for i in 1..n as usize {
        let p = unsafe { *argv.add(i) };
        let len = (0..).take_while(|&k| unsafe { *p.add(k) } != 0).count();
        out.push(String::from_utf16_lossy(unsafe { std::slice::from_raw_parts(p, len) }));
    }
    unsafe { windows_sys::Win32::Foundation::LocalFree(argv.cast()) };
    out
}

impl Spawner for Win32Spawner {
    fn system32(&self) -> String {
        self.system32.clone()
    }

    fn resolve(&mut self, id: &str) -> Result<Resolved, Refusal> {
        if id.contains('!') && !id.contains('\\') {
            return Ok(Resolved::Package(id.to_string()));
        }
        resolve_id(id)
    }

    fn start(&mut self, plan: &Plan) -> Result<Started, Refusal> {
        let internal = |m: String| Refusal { code: proto::v1::error::Code::Internal, message: m };
        let (parent, _shell_pid) = shell_process()?;
        let id = plan.launch_id;
        let (job, port) = new_job(id).map_err(internal)?;
        let mut outputs = Vec::new();
        let mut feed_write: Option<Owned> = None;
        let (pid, process, exe, capturing, how, job) = match &plan.program {
            Program::Exe { exe, command_line, cwd } => {
                check_file(exe)?;
                if !cwd.is_empty() {
                    check_dir(cwd)?;
                }
                let console = is_console(exe);
                if plan.interactive && !console {
                    return Err(Refusal::invalid("interactive launches need a console program"));
                }
                let capturing = plan.capture_output && console;
                let (out, err) = if capturing { (Some(capture_pipe(parent.0).map_err(internal)?), Some(capture_pipe(parent.0).map_err(internal)?)) } else { (None, None) };
                let feed = if plan.interactive { Some(input_pipe(parent.0).map_err(internal)?) } else { None };
                let stdio = out.as_ref().zip(err.as_ref()).map(|(o, e)| (o.remote, e.remote));
                let made = create_as_child_of(parent.0, exe, command_line, cwd, stdio, feed.as_ref().map(|f| f.remote), console);
                if let Some((o, e)) = stdio {
                    close_remote(parent.0, o);
                    close_remote(parent.0, e);
                }
                if let Some(f) = &feed {
                    close_remote(parent.0, f.remote);
                }
                feed_write = feed.map(|f| f.write);
                let pi = made.map_err(|e| {
                    // ERROR_ELEVATION_REQUIRED (740): the exe asks for admin.
                    if e.contains("(os error 740)") { Refusal::denied(format!("{e}: the program asks to run as administrator")) } else { internal(e) }
                })?;
                let process = Owned(pi.hProcess);
                let thread = Owned(pi.hThread);
                let in_job = unsafe { AssignProcessToJobObject(job.0, process.0) } != 0;
                let why = if in_job { String::new() } else { last_error(", not in a job") };
                unsafe { ResumeThread(thread.0) };
                if let (Some(o), Some(e)) = (out, err) {
                    outputs.push(spawn_reader(id, false, o.read, self.sink.clone()));
                    outputs.push(spawn_reader(id, true, e.read, self.sink.clone()));
                }
                (pi.dwProcessId, process, exe.clone(), capturing, format!("explorer as parent{why}"), in_job.then_some(job))
            }
            Program::Package { aumid, args } => {
                // Never `activate` from here: a full-trust packaged app (the
                // new Notepad, say) takes the caller's token, so activating
                // from the elevated agent starts it elevated (0.0.17's first
                // build did; the user then can't end it). The helper runs
                // with the shell's token.
                let (pid, how) = match activate_unelevated(parent.0, aumid, args) {
                    Ok(pid) => (pid, "activated unelevated".to_string()),
                    Err(e) => return Err(internal(e)),
                };
                let h = unsafe { OpenProcess(PROCESS_SYNCHRONIZE | PROCESS_QUERY_LIMITED_INFORMATION | PROCESS_SET_QUOTA | PROCESS_TERMINATE, FALSE, pid) };
                if h.is_null() {
                    return Err(internal(last_error(&format!("opening pid {pid}"))));
                }
                let process = Owned(h);
                let in_job = unsafe { AssignProcessToJobObject(job.0, process.0) } != 0;
                let how = if in_job { how } else { format!("{how}, {}", last_error("not in a job")) };
                (pid, process, aumid.clone(), false, how, in_job.then_some(job))
            }
        };
        let aumid = match &plan.program {
            Program::Package { aumid, .. } => Some(aumid.clone()),
            _ => None,
        };
        let shared = Arc::new(Shared {
            id,
            pid,
            process,
            job,
            port,
            terminated: AtomicBool::new(false),
            forced: AtomicBool::new(false),
            ended: AtomicBool::new(false),
            aumid,
            followed: Mutex::new(HashMap::new()),
        });
        self.launches.lock().unwrap().insert(id, shared.clone());
        self.inputs.retain(|_, i| !i.done.load(Ordering::SeqCst));
        if let Some(w) = feed_write {
            self.inputs.insert(id, spawn_writer(id, w, shared.clone(), self.sink.clone()));
        }
        watch(shared, plan.wait_tree, outputs, self.sink.clone(), self.launches.clone());
        Ok(Started { pid, exe, capturing, how })
    }

    fn terminate(&mut self, id: u64, force: bool, grace: Duration) -> Result<(), String> {
        let Some(shared) = self.launches.lock().unwrap().get(&id).cloned() else {
            // Already ended; its exit is on the way.
            return Ok(());
        };
        if force {
            shared.kill();
            return Ok(());
        }
        shared.terminated.store(true, Ordering::SeqCst);
        let sink = self.sink.clone();
        std::thread::Builder::new()
            .name(format!("terminate {id}"))
            .spawn(move || {
                let windows = close_windows(&shared.pids());
                sink(Event::Log(format!("launch {id}: WM_CLOSE to {windows} window(s), job ended in {} s unless it exits", grace.as_secs())));
                let deadline = Instant::now() + grace;
                while Instant::now() < deadline {
                    if shared.ended.load(Ordering::SeqCst) {
                        return;
                    }
                    std::thread::sleep(Duration::from_millis(100));
                }
                if !shared.ended.load(Ordering::SeqCst) {
                    shared.kill();
                }
            })
            .map(drop)
            .map_err(|e| format!("terminate thread: {e}"))
    }

    fn write_input(&mut self, id: u64, data: Vec<u8>, close: bool) -> Result<(), Refusal> {
        let Some(input) = self.inputs.get(&id) else { return Err(Refusal::invalid(format!("launch {id} has no stdin"))) };
        if input.done.load(Ordering::SeqCst) {
            self.inputs.remove(&id);
            return Err(Refusal::invalid(format!("launch {id}: stdin is closed")));
        }
        if input.queued.load(Ordering::SeqCst) + data.len() > crate::process::MAX_INPUT_QUEUED {
            return Err(Refusal { code: proto::v1::error::Code::Busy, message: "input queue full".into() });
        }
        if !data.is_empty() {
            input.queued.fetch_add(data.len(), Ordering::SeqCst);
            if input.tx.send(Some(data)).is_err() {
                self.inputs.remove(&id);
                return Err(Refusal::invalid(format!("launch {id}: stdin is closed")));
            }
        }
        if close {
            let _ = input.tx.send(None);
            self.inputs.remove(&id);
        }
        Ok(())
    }

    fn detach(&mut self, id: u64) {
        self.inputs.remove(&id);
        if let Some(shared) = self.launches.lock().unwrap().remove(&id) {
            unsafe { PostQueuedCompletionStatus(shared.port.0, DETACH, 0, null()) };
        }
    }
}

fn spawn_reader(id: u64, stderr: bool, pipe: Owned, sink: Sink) -> std::thread::JoinHandle<()> {
    std::thread::Builder::new()
        .name(format!("launch {id} {}", if stderr { "stderr" } else { "stdout" }))
        .spawn(move || {
            let pipe = pipe; // the whole Owned, not its raw handle (edition 2024 captures)
            let mut buf = vec![0u8; 4096];
            loop {
                let mut n = 0u32;
                let ok = unsafe { ReadFile(pipe.0, buf.as_mut_ptr(), buf.len() as u32, &mut n, null_mut()) };
                if ok == 0 || n == 0 {
                    break;
                }
                sink(Event::Output { launch_id: id, stderr, data: buf[..n as usize].to_vec() });
            }
        })
        .expect("reader thread")
}

/// Posts `WM_CLOSE` to every visible, unowned top-level window of `pids`.
fn close_windows(pids: &[u32]) -> usize {
    struct Ctx<'a> {
        pids: &'a [u32],
        hwnds: Vec<HWND>,
    }
    unsafe extern "system" fn each(hwnd: HWND, l: LPARAM) -> windows_sys::core::BOOL {
        let ctx = unsafe { &mut *(l as *mut Ctx) };
        let mut pid = 0u32;
        unsafe { GetWindowThreadProcessId(hwnd, &mut pid) };
        if ctx.pids.contains(&pid) && unsafe { IsWindowVisible(hwnd) } != 0 && unsafe { GetWindow(hwnd, GW_OWNER) }.is_null() {
            ctx.hwnds.push(hwnd);
        }
        TRUE
    }
    let mut ctx = Ctx { pids, hwnds: Vec::new() };
    unsafe { EnumWindows(Some(each), &mut ctx as *mut Ctx as LPARAM) };
    for h in &ctx.hwnds {
        unsafe { PostMessageW(*h, WM_CLOSE, 0, 0) };
    }
    ctx.hwnds.len()
}

/// `seemless-agent.exe --activate <aumid> [--args <s>]`: the unelevated
/// activation helper (see the module comment). Returns the exit code: the
/// pid, or 0.
pub fn activation_helper(args: &[String]) -> u32 {
    let Some(aumid) = args.iter().position(|a| a == "--activate").and_then(|i| args.get(i + 1)) else { return 0 };
    let extra = args.iter().position(|a| a == "--args").and_then(|i| args.get(i + 1)).cloned().unwrap_or_default();
    activate(aumid, &extra).unwrap_or(0)
}
