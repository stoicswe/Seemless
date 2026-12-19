//! Windows side of the service: SCM entry point and wiring.
//!
//! `seemless-agent-svc.exe`            run as the `SeemlessAgent` service (SCM)
//! `seemless-agent-svc.exe console`    the same loop in a console (debugging)
//! `seemless-agent-svc.exe desktop-watch` the secure desktop watcher (started by the service in the console session)
//! `seemless-agent-svc.exe gamedvr`    print the game capture settings (`gamedvr apply` applies them first)
//! `seemless-agent-svc.exe info`       print GuestInfo and exit
//! `seemless-agent-svc.exe power`      print the power settings (`power apply` applies them first)
//! `seemless-agent-svc.exe runtimes`   print the Microsoft runtimes (`runtimes install` installs missing ones)
//! `seemless-agent-svc.exe sounds`     print Windows' sound settings (`sounds off|on` stores and applies first)
//!
//! Install and remove with `guest/tools/agent/install.cmd` / `uninstall.cmd`
//! (`sc.exe`; auto-start, restart on failure).

pub mod channels;
pub mod eventlog;
pub mod gamedisk;
pub mod gamedvr;
pub mod info;
pub mod power;
pub mod runtimes;
pub mod secure_desktop;
pub mod sounds;
pub mod supervisor;
pub mod system;
pub mod tools;

use std::path::PathBuf;
use std::ptr::null_mut;
use std::sync::mpsc::Sender;
use std::sync::{Arc, Mutex, OnceLock};
use std::time::Duration;

use windows_sys::Win32::Foundation::{GetLastError, NO_ERROR};
use windows_sys::Win32::System::Services::{
    RegisterServiceCtrlHandlerExW, SetServiceStatus, StartServiceCtrlDispatcherW, SERVICE_ACCEPT_SHUTDOWN, SERVICE_ACCEPT_STOP,
    SERVICE_CONTROL_INTERROGATE, SERVICE_CONTROL_SHUTDOWN, SERVICE_CONTROL_STOP, SERVICE_RUNNING, SERVICE_START_PENDING,
    SERVICE_STATUS, SERVICE_STATUS_HANDLE, SERVICE_STOPPED, SERVICE_STOP_PENDING, SERVICE_TABLE_ENTRYW, SERVICE_WIN32_OWN_PROCESS,
};

use crate::router::Router;
use crate::serve::{self, Event};

pub const SERVICE_NAME: &str = "SeemlessAgent";
/// virtio-serial port names (docs/02; `QEMUCommand.agentPortName`).
pub const CONTROL_PORT: &str = "app.seemless.agent.0";
pub const SESSION_EXE: &str = "seemless-agent.exe";

static STOP: OnceLock<Mutex<Sender<Event>>> = OnceLock::new();
static STATUS: OnceLock<usize> = OnceLock::new();

fn exe_dir() -> PathBuf {
    std::env::current_exe().ok().and_then(|p| p.parent().map(PathBuf::from)).unwrap_or_default()
}

fn log_path() -> PathBuf {
    let base = std::env::var_os("ProgramData").map(PathBuf::from).unwrap_or_else(|| PathBuf::from(r"C:\ProgramData"));
    base.join(r"Seemless\logs\agent-svc.log")
}

/// Keeps one previous log (`.1`) once the current one passes 1 MiB.
fn open_log() {
    let path = log_path();
    if std::fs::metadata(&path).map(|m| m.len() > 1 << 20).unwrap_or(false) {
        let _ = std::fs::rename(&path, path.with_extension("log.1"));
    }
    let _ = crate::log_to_file(&path);
}

/// Runs the service loop until a stop arrives on the returned channel.
fn serve_until_stopped(supervise: bool) {
    let build = crate::build_string("seemless-agent-svc");
    let (tx, rx) = serve::channel();
    let _ = STOP.set(Mutex::new(tx.clone()));
    crate::log(&format!("{build} starting; control port {CONTROL_PORT}"));
    // The guest never sleeps (owner, 2026-12-14): re-applied at every start
    // because Windows updates can reset the scheme.
    crate::log(&power::apply());
    // Windows' own sounds (owner, 2026-12-14: off unless the VM's setting
    // turns them on): re-applied at every start, like the power plan.
    for line in sounds::apply_machine_wide(sounds::setting()) {
        crate::log(&line);
    }
    // Game capture off without the Game Bar (owner, 2026-12-15: Windows
    // asked for an app for `ms-gamingoverlay:` when a game started).
    for line in gamedvr::apply_machine_wide() {
        crate::log(&line);
    }

    // Microsoft runtimes downloaded in the guest (Q7), in the background.
    let runtime_status: runtimes::Shared = Default::default();
    if let Err(e) = runtimes::spawn(runtime_status.clone()) {
        crate::log(&format!("runtimes thread: {e}"));
    }
    let router = Router::new(build.clone(), tools::WinSystem { agent_version: build, runtimes: runtime_status });
    // The open port's closer, so a stop cancels its pending read and closes
    // it before the process exits. After an in-place update (WP4.3) the new
    // service once got "Access is denied" on the port for hours, the port
    // apparently still held by the old process.
    let host_close: Arc<Mutex<Option<Box<dyn Fn() + Send>>>> = Arc::new(Mutex::new(None));
    let slot = host_close.clone();
    let open = move || {
        let d = transport::win::open_serial(CONTROL_PORT)?;
        let shared: Arc<Mutex<Box<dyn Fn() + Send>>> = Arc::new(Mutex::new(d.close));
        // Weak: the slot must not keep the port handle open once the link
        // drops it, or the reopen gets "Access is denied" (the port admits
        // one opener).
        let mine = Arc::downgrade(&shared);
        if let Ok(mut g) = slot.lock() {
            *g = Some(Box::new(move || {
                if let Some(c) = mine.upgrade() {
                    if let Ok(c) = c.lock() {
                        c()
                    }
                }
            }));
        }
        Ok(transport::link::Duplex {
            reader: d.reader,
            writer: d.writer,
            close: Box::new(move || {
                if let Ok(c) = shared.lock() {
                    c()
                }
            }),
        })
    };
    if let Err(e) = serve::spawn_host_link(tx.clone(), open, Duration::from_secs(1)) {
        crate::log(&format!("host link thread: {e}"));
        return;
    }

    // Mount points of game disks a previous run left (VM died, Windows
    // restarted with a game running).
    gamedisk::clean_up();

    if let Err(e) = system::spawn_poller(tx.clone()) {
        crate::log(&format!("session-state thread: {e}"));
    }
    // The secure desktop and its UAC prompt (agent 0.0.28, docs/06 "System").
    if let Err(e) = secure_desktop::spawn(tx.clone()) {
        crate::log(&format!("secure desktop thread: {e}"));
    }

    let supervisor = match transport::win::PipeServer::new() {
        Ok(mut pipe) => {
            let sup = if supervise {
                match supervisor::Supervisor::spawn(exe_dir().join(SESSION_EXE), pipe.path.clone()) {
                    Ok(s) => Some(s),
                    Err(e) => {
                        crate::log(&format!("supervisor thread: {e}"));
                        None
                    }
                }
            } else {
                crate::log(&format!("console mode: start the session agent yourself with --pipe {}", pipe.path));
                None
            };
            let expected = sup.as_ref().map(|s| s.pid.clone());
            let accepted = serve::spawn_session_acceptor(tx.clone(), move || {
                let expected = expected.clone();
                pipe.accept(&move |pid| match &expected {
                    Some(p) => p.load(std::sync::atomic::Ordering::SeqCst) == pid,
                    None => true, // console mode
                })
            });
            if let Err(e) = accepted {
                crate::log(&format!("session acceptor thread: {e}"));
            }
            sup
        }
        Err(e) => {
            crate::log(&format!("session pipe not created: {e}; running without a session agent"));
            None
        }
    };

    let workers = serve::Workers { tx: tx.clone(), prepare_channel: Arc::new(channels::prepare), game_disk: Arc::new(gamedisk::run), events: Arc::new(eventlog::read) };
    serve::run(router, rx, workers);
    if let Some(close) = host_close.lock().ok().and_then(|mut g| g.take()) {
        close();
    }
    if let Some(s) = supervisor {
        s.stop();
        std::thread::sleep(Duration::from_millis(300));
    }
    crate::log("stopped");
}

fn set_status(state: u32, wait_hint_ms: u32) {
    let Some(&h) = STATUS.get() else { return };
    let status = SERVICE_STATUS {
        dwServiceType: SERVICE_WIN32_OWN_PROCESS,
        dwCurrentState: state,
        dwControlsAccepted: if state == SERVICE_RUNNING { SERVICE_ACCEPT_STOP | SERVICE_ACCEPT_SHUTDOWN } else { 0 },
        dwWin32ExitCode: NO_ERROR,
        dwServiceSpecificExitCode: 0,
        dwCheckPoint: 0,
        dwWaitHint: wait_hint_ms,
    };
    unsafe { SetServiceStatus(h as SERVICE_STATUS_HANDLE, &status) };
}

unsafe extern "system" fn control_handler(control: u32, _: u32, _: *mut core::ffi::c_void, _: *mut core::ffi::c_void) -> u32 {
    match control {
        SERVICE_CONTROL_STOP | SERVICE_CONTROL_SHUTDOWN => {
            set_status(SERVICE_STOP_PENDING, 3000);
            if let Some(Ok(t)) = STOP.get().map(|tx| tx.lock()) {
                let _ = t.send(Event::Stop);
            }
            NO_ERROR
        }
        SERVICE_CONTROL_INTERROGATE => NO_ERROR,
        _ => 120, // ERROR_CALL_NOT_IMPLEMENTED
    }
}

unsafe extern "system" fn service_main(_argc: u32, _argv: *mut *mut u16) {
    let name = transport::win::wide(SERVICE_NAME);
    let h = unsafe { RegisterServiceCtrlHandlerExW(name.as_ptr(), Some(control_handler), null_mut()) };
    if h.is_null() {
        crate::log(&format!("RegisterServiceCtrlHandlerEx failed ({})", unsafe { GetLastError() }));
        return;
    }
    let _ = STATUS.set(h as usize);
    set_status(SERVICE_START_PENDING, 3000);
    open_log();
    set_status(SERVICE_RUNNING, 0);
    serve_until_stopped(true);
    set_status(SERVICE_STOPPED, 0);
}

pub fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        None => {
            let mut name = transport::win::wide(SERVICE_NAME);
            let table = [
                SERVICE_TABLE_ENTRYW { lpServiceName: name.as_mut_ptr(), lpServiceProc: Some(service_main) },
                SERVICE_TABLE_ENTRYW { lpServiceName: null_mut(), lpServiceProc: None },
            ];
            if unsafe { StartServiceCtrlDispatcherW(table.as_ptr()) } == 0 {
                let err = unsafe { GetLastError() };
                eprintln!("seemless-agent-svc: not started by the service manager (error {err}).");
                eprintln!("Usage: seemless-agent-svc [console [--supervise] | gamedvr [apply] | info | power [apply] | runtimes [install] | sounds [off|on] | desktop-watch]  (install with install.cmd)");
                std::process::exit(2);
            }
        }
        Some("desktop-watch") => std::process::exit(secure_desktop::run_watcher()),
        Some("console") => serve_until_stopped(args.iter().any(|a| a == "--supervise")),
        Some("info") => {
            let i = info::guest_info(&crate::build_string("seemless-agent-svc"));
            println!("windows: {}\nagent:   {}\ngpu:     {}", i.os_build, i.agent_version, i.gpu_adapter);
            for d in i.driver_versions {
                println!("driver:  {} {}", d.name, d.version);
            }
        }
        Some("gamedvr") => gamedvr::cli(args.get(1).map(String::as_str) == Some("apply")),
        Some("runtimes") => runtimes::cli(args.get(1).map(String::as_str) == Some("install")),
        Some("sounds") => sounds::cli(match args.get(1).map(String::as_str) {
            Some("off") => Some(crate::sounds::Want::Silent),
            Some("on") => Some(crate::sounds::Want::WindowsDefault),
            _ => None,
        }),
        Some("power") => {
            if args.get(1).map(String::as_str) == Some("apply") {
                println!("{}", power::apply());
            }
            print!("{}", power::dump());
        }
        Some(other) => {
            eprintln!("unknown command {other:?}. Usage: seemless-agent-svc [console [--supervise] | gamedvr [apply] | info | power [apply] | runtimes [install] | sounds [off|on] | desktop-watch]");
            std::process::exit(2);
        }
    }
}
