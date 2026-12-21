# 06 — Guest agent and host↔guest protocol

## Agent processes

| Binary | Runs as | Started by | Responsibilities |
|--------|---------|------------|------------------|
| `seemless-agent-svc.exe` | LocalSystem Windows service, auto-start | SCM | Owns the virtio-serial ports; launches and supervises the session agent in the interactive session (`WTSQueryUserToken` + `CreateProcessAsUser`); self-update; power, time sync, shutdown; driver updates; survives logoff |
| `seemless-agent.exe` | The logged-on user (elevated, with their linked token, when they are an administrator: D16), interactive desktop | Service | Window tracking, capture/atlas, input assist, clipboard, drag and drop, app catalogue, notifications, file open, DPI/display settings |

The service is the single owner of the serial ports and multiplexes for the
session agent over a local named pipe. This keeps the link alive across
logoff, session agent crashes and updates. The pipe is
`\\.\pipe\seemless-agent-<32 random hex>`: a new name each time the service
starts, created with `FILE_FLAG_FIRST_PIPE_INSTANCE` and passed to the session
agent on its command line, so no other process can create it first and pose
as the service. Its DACL admits SYSTEM and interactive users, it rejects
remote clients, and the service accepts only the process id of the session
agent it started.

Rust workspace layout (`guest/agent/`):

```
crates/
  proto/        # prost-generated types from /proto, framing, version negotiation
  transport/    # vioserial port discovery + overlapped I/O; named pipe
  svc/          # service binary
  session/      # session agent binary
  windows-model/# window enumeration, classification, rules.toml (pure logic, unit-testable with recorded dumps)
  capture/      # WGC + D3D11 atlas
  shell/        # app catalogue, icons, jump lists, file associations (notifications are in session/)
  clip/         # clipboard + drag and drop
  protogen/     # host dev tool: runs protoc-gen-swift via protox (scripts/gen-proto.sh)
```

Build from macOS with `guest/tools/build-agent.sh`, or by hand from inside
`guest/agent` (rustup picks the pinned toolchain, which has the Windows
target, from the current directory, not from `--manifest-path`):
set `CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER` to LLVM-MinGW's
`aarch64-w64-mingw32-clang`, then `cd guest/agent && ~/.cargo/bin/cargo build
--target aarch64-pc-windows-gnullvm --release`. Published agents use
LLVM-MinGW (`aarch64-pc-windows-gnullvm`, docs/10 Q12); the MSVC target with
cargo-xwin (`build-agent.sh --msvc`) is a local developer option only. Unit tests for pure-logic crates run on the Mac host
(`cargo test -p windows-model`); Windows-API crates are tested in the VM via
`seemlessctl guest test` (copies a test binary through the bulk channel and
runs it).

## Transport and framing

- Two virtio-serial ports (02). The guest opens them by port name: the
  vioserial driver publishes each named port as `\\.\Global\<name>` (the
  same path qemu-guest-agent uses), so no SetupAPI enumeration is needed
  (WP4.2). Handles are overlapped, so a pending read never blocks a write.
- Frame: `u32 length (LE) | u8 kind | payload`, where `length` is the payload
  length (the kind byte is not counted). `kind` 0 = Protobuf `Envelope`,
  1 = raw bulk chunk (bulk port only). Max payload 1 MiB on control, 4 MiB on
  bulk; the length is checked as soon as the 5-byte header arrives. A
  receiver that sees an oversized or malformed frame, an unknown kind or an
  undecodable `Envelope` resets the channel (close, reopen, renegotiate).
  Frames that arrived complete before the bad one are still delivered.
- `Envelope { uint64 seq; uint64 reply_to; oneof body {...} }`. `seq` starts
  at 1 per connection and increases. Responses set `reply_to` to the
  request's `seq`; events and requests have `reply_to = 0`. A reply to an
  unknown or timed-out `seq` is dropped. A body this build does not know
  (newer minor) decodes as empty and is ignored.
- **Requests and replies**: every H→G message other than `Hello`/`Ping` is a
  request and gets exactly one reply: its data reply (`GuestInfo`,
  `HitTestResult`, `AppList`, `BulkOffer`, `IconImage`, `RunCommandResult`, `Activated`),
  `Ack`, or `Error { code, message }` (`UNSUPPORTED` for anything the agent
  cannot do). G→H messages are events, except `OpenOnHost` and
  `ClipboardRequest`, which the host answers the same way.
- **Handshake**: both sides send `Hello { protocol_major, protocol_minor,
  build, capabilities[], role }` on connect with `reply_to = 0`, and answer
  every `Hello` that has `reply_to = 0` with their own (`reply_to` = its seq).
  virtio-serial drops bytes written while the other end has the port closed,
  so this guarantees each side sees the other's Hello whoever starts first.
  Major mismatch → host offers to update guest tools; minor only informs.
  Features are gated on capability strings (`core.v1`, `system.v1`,
  `windows.v1`, `apps.v1`, `clipboard.v1`, `dragdrop.v1`, `atlas.v1`,
  `notifications.v1`, `process.v1`, `channel.v1`, `events.v1`, `shell.v1`), used only when
  both sides list them. Hello limits (the guest is untrusted): build ≤ 256
  bytes, ≤ 64 capabilities, each 1–64 bytes of `[a-z0-9._-]`; the role must
  be the opposite of ours.
- **Heartbeat**: `Ping`/`Pong` every 1 s; 3 missed → "agent lost" (05).
  The host reports `unresponsive` and `responsive` again when Pongs return;
  the connection stays open.
- virtio-serial gives no connect/disconnect framing guarantee beyond
  open/close events, so after any reconnect the agent sends a full
  `WindowSnapshot` and the host discards prior state. A `Hello` with
  `reply_to = 0` after the session is up means the agent restarted: pending
  requests fail and the host treats it the same way.

Implementation (WP4.1): schema `proto/seemless.proto`; Rust types generated
at build time (`crates/proto/build.rs`, protox + prost, no `protoc`), Swift
types checked in at `kit/Sources/SeemlessKit/Agent/Generated/` and
regenerated by `scripts/gen-proto.sh` (`--check` runs in `check.sh`).
Framing and handshake exist twice (`crates/proto/src/{frame,handshake}.rs`,
`SeemlessKit/Agent/Agent{Frame,Handshake}.swift`). The golden frames in
`proto/testdata/` keep the two byte-identical, and both test suites check
them. Regenerate them with `SEEMLESS_BLESS=1 cargo test -p proto` after a
deliberate change.

## Agent implementation (WP4.2)

Crates: `transport` (`link`: framed reader/writer threads over any byte
stream, with a bounded write queue that drops when full; `win`: vioserial
port and pipe), `svc` (`router`: sans-IO routing; `serve`: event loop; `win`:
SCM, supervisor, GuestInfo), `session` (`Core`: sans-IO; `main`: pipe
client). `router`, `serve`, `link` and `session::Core` are tested on the Mac
over unix sockets; only the `win` modules are Windows-only.

- **Service** (`seemless-agent-svc.exe`, service `SeemlessAgent`, LocalSystem,
  auto-start, restarted by the SCM on failure). `console [--supervise]` runs
  the same loop in a console; `info` prints GuestInfo. Log:
  `%ProgramData%\Seemless\logs\agent-svc.log` (one `.1` kept past 1 MiB).
- **Host link.** The service opens the control port, sends `Hello`, and
  reopens the port 1 s after it fails (missing driver, read error). It answers
  `Hello`, `Ping`, `GetGuestInfo`, `UpdateTools` (WP4.3), `TimeSync`,
  `Shutdown` and `SetHostInfo` (WP4.4, "Session and system" below)
  itself and advertises `core.v1` + `system.v1`; `RunCommand` gets `Error
  UNSUPPORTED`; window, app, clipboard and drag requests
  are forwarded to the session agent (`UNSUPPORTED` when none is running).
  A host `Hello` with `reply_to = 0` starts a new host connection: seqs
  restart at 1 and requests in flight across the service are dropped.
  After a framing error the decoder restarts with the next read; bytes that
  arrived in the same read as the bad frame are discarded.
- **GuestInfo** (registry): `os_build` = product name (corrected to
  "Windows 11" from build 22000), display version and `10.0.<build>.<UBR>`;
  `gpu_adapter` = Display-class `DriverDesc`s; `driver_versions` = Display
  devices plus VirtIO/Red Hat drivers in the System, Net and SCSI classes.
  Strings capped at 128 characters, at most 32 drivers.
- **Session pipe.** Same framing and `Envelope`s. The session agent sends
  `Hello` (role `GUEST_SERVICE`); the service answers with role `HOST`
  (service and session agent ship together, so their versions must match
  exactly), then forwards the host's current `Hello` and every later one
  (a host (re)connect: the session agent resends its state). Pipe seqs are
  separate; the service maps request and reply seqs between the links. The
  session agent may send only window/app/clipboard/drag events, `OpenOnHost`
  and `ClipboardRequest` (requests), and replies to forwarded requests;
  anything else is dropped. It may claim only `windows.v1`, `apps.v1`,
  `clipboard.v1`, `dragdrop.v1`, `atlas.v1` (WP5.4: `SetAtlas` is
  forwarded, `AtlasFrame` passed up) and `notifications.v1`
  (`WatchNotifications`, `ActivateNotification`, `DismissNotification`
  forwarded; `NotificationList` replies, `Notification` and
  `NotificationRemoved` events passed up).
- **Capabilities.** The service advertises `core.v1` plus the session
  agent's capabilities. When that set changes (agent connects or exits) it
  sends the host a fresh `Hello`, which the host treats as an agent restart.
- **Supervision.** Every 2 s, if no session agent runs and a user is logged
  on at the console, the service starts `seemless-agent.exe --pipe <path>`
  as that user on `winsta0\default` (`WTSQueryUserToken` +
  `CreateProcessAsUser`). An exit is restarted with a backoff of 1 s doubling
  to 30 s, reset after a minute of running. The session agent exits when the
  pipe closes. Not yet: session-change notifications (polling covers them).
- **Elevation (0.0.12, D16).** For a UAC-filtered administrator the service
  launches the agent with the linked token (`GetTokenInformation(
  TokenLinkedToken)`; LocalSystem holds SeTcbPrivilege, so it is a primary
  token), so `SetWindowPos`/activation reach programs run as administrator
  (UIPI blocks a medium agent: `SetWindowPos failed`). The decisions are
  sans-IO in `svc/src/launch.rs`: standard users and a full token run as
  they are; after 3 elevated agents in a row exit within 20 s the service
  stops elevating until it restarts; `HKLM\SOFTWARE\Seemless\Agent`
  `ElevateSession` (DWORD) = 0 turns it off. The log says `session agent
  started (pid N, elevated)` or why not. The pipe still admits it
  (interactive users, pid check). The elevated agent sees, activates and
  resizes normal windows as before; it starts no programs, so nothing
  inherits the token. The clipboard (Mac → Windows, 0.0.29) is set
  directly, not by delayed rendering, so UIPI does not get in its way. Drag
  and drop is not built yet; when it is, note that an elevated window cannot receive OLE drops from
  Explorer. Input goes through QEMU's USB devices, not the agent.
  Checked on "Windows 11" (2026-12-14): an elevated console and an elevated
  Notepad resized with `agent atlas --resize`; with `ElevateSession` = 0
  the same resize fails (`SetWindowPos failed`).
- **Runtimes (0.0.14, Q7).** Owner, 2026-12-14: the guest downloads
  Microsoft's runtimes itself; Seemless ships no Microsoft file. A
  background thread of the service (`svc/src/runtimes.rs` sans-IO,
  `svc/src/win/runtimes.rs`) at every start:
  - detects WebView2 Evergreen (EdgeUpdate client `pv`, machine-wide), the
    VC++ 2015–2022 redistributable ARM64 and x64 (`VC\Runtimes\<arch>`
    `Installed`/`Version`) and the DirectX End-User Runtime (`SysWOW64\
    d3dx9_43.dll` + `d3dcompiler_43.dll`); installed ones are skipped;
  - 60 s after start, one at a time, downloads the missing installer from
    Microsoft's URL (`go.microsoft.com` fwlink 2124703, `aka.ms/vs/17/
    release/vc_redist.{arm64,x64}.exe`, `download.microsoft.com/…/
    dxwebsetup.exe`) with Windows' `curl.exe`, HTTPS only (redirects too),
    into a new folder only SYSTEM and Administrators can open; the final
    URL must still be one of those Microsoft hosts;
  - runs it only if `Get-AuthenticodeSignature` reports `Valid` with
    `O=Microsoft Corporation`, silently (`/silent /install`, `/install
    /quiet /norestart`, `/Q`), at most 30 min; deletes the folder;
  - no network (curl 5/6/7/28/35/55/56) or another installer running
    (1618): retry after 2 min, doubling to 6 h, forever. Other failures:
    retry after 30 min, 1 h; given up after 3 until the next service
    start. A bad signature or a redirect off Microsoft's hosts: never run,
    not retried. 3010 = installed, restart pending (never forced);
  - logs `runtimes: …` when the state changes and reports it in
    `GuestInfo.runtimes` (`RuntimeStatus` name/state/version/detail).
    The host keeps only the four known names, each once, caps the text and
    maps unknown states to unspecified (`AgentClient.sanitized`);
    `seemlessctl agent info` prints `runtime:` lines.
  `seemless-agent-svc runtimes [install]` prints (and installs) by hand.
  New VMs get them at their first boot with a network (firstboot itself
  has none); existing VMs at the next service start, e.g. `tools update`.
  - Checked on wp42 (2026-12-14, 0.0.14): with the DirectX marker file
    renamed and the VC++ ARM64 key deleted, the service reported both
    pending; with the VM's link down both went `pending (download failed
    (curl 6); no network? retry in 2 min)` and the agent kept answering;
    with the link back the retry downloaded `dxwebsetup.exe`, checked its
    signature and installed the DirectX runtime on ARM64 in 19 s
    (`directx installed June 2010`). VC++ ARM64 ran in 7 s but stayed
    "installer finished but not detected": the runtime was still installed
    (only its registry key was gone), so the installer had nothing to do.
    Detection trusts only that key; the service now logs each installer's
    exit code.
- **Power (0.0.12, D15).** At every start, before anything else, the
  service reads each setting of `svc/src/power.rs` `PLAN` from the active
  scheme (powrprof, AC and DC), writes those not at 0 and re-activates the
  scheme, and runs `powercfg /hibernate off` while a hibernation file
  exists. Settings: STANDBYIDLE, HIBERNATEIDLE, HYBRIDSLEEP, UNATTENDSLEEP,
  VIDEOIDLE, VIDEODIM, VIDEOCONLOCK, DISKIDLE, ASPM, USB selective suspend.
  Before each session agent start it sets the user's `ScreenSaveActive` to
  0. One log line per start (`power: set VIDEOIDLE ac 300->0, …`).
  `seemless-agent-svc power [apply]` prints the values; `install.cmd` runs
  `power apply` too.
  - Finding (2026-12-14): the "agent stopped answering after 6.5 h idle,
    black screen" was not the guest sleeping. The VM offers no sleep state
    but hibernate (`powercfg /a`), the hibernate timeout was 0, and the
    service and session agent logged and answered the host's `Hello` every
    5 min through the whole 8.5 h night. The display turned off after
    5 min (Balanced: VIDEOIDLE 300 s AC), which blanks the exported
    scanout. With D15 it never turns off.
  - Finding: in the hang "right after `tools update`" (2026-12-14 01:36Z)
    the new service logged `cannot open the host port: Access is denied`
    once and nothing more until the VM was reset: the port admits one
    opener, and the old file object was still open. Cause found later
    (QEMU never completed a write buffer; "Tools update hang" below,
    `patches/qemu/0003`). The service now repeats that error every minute
    with how long it has lasted, logs when the port opens again, and
    closes the port (cancelling its pending read) when it stops. A first
    0.0.12 build reproduced the hang every time: its stop-closer kept the
    port handle alive, so the reopen after the usual `os error 1450` at
    start failed. Fixed (a weak reference); 4 later service starts
    reopened fine.
- **Session agent** (`seemless-agent.exe`, GUI subsystem): claims
  `windows.v1` (WP5.2/5.3) and `atlas.v1` (WP5.4, 0.0.9: an "atlas" thread
  in the `capture` crate owns WGC, D3D11 and the overlay window). Its own
  windows (focus sink, atlas overlay) are never reported. Other forwarded
  requests get `Error UNSUPPORTED`. Log: `%LOCALAPPDATA%\Seemless\logs\agent.log`.
- **Install.** `guest/tools/build-agent.sh` builds both binaries
  (LLVM-MinGW, `aarch64-pc-windows-gnullvm`; `--msvc` for the optional
  cargo-xwin build) and stages `build/guest-tools/agent/` (binaries,
  `install.cmd`, `uninstall.cmd`, `version.txt`). The runtime is linked
  statically (`guest/agent/.cargo/config.toml`, `+crt-static`): a clean
  Windows has no `libunwind.dll` (gnullvm without it) or `VCRUNTIME140.dll`
  (MSVC; the first dynamically linked build never started there). The exes
  import only Windows' own DLLs, with the C library from the UCRT API sets
  (`api-ms-win-crt-*`, part of Windows 10/11); `build-agent.sh` fails
  otherwise (`llvm-objdump -p <exe> | grep "DLL Name"`). The `windows` and
  `windows-sys` crates link through raw-dylib (`windows-link`), so no import
  libraries are needed and the agent has no C dependencies. Redistribution:
  docs/10 Q12. `seemlessctl image build
  --agent build/guest-tools/agent` copies it to `%ProgramFiles%\Seemless`
  (apply.cmd) and `firstboot.cmd` runs `install.cmd` (`sc create`, failure
  restarts, `sc start`). The vioserial driver comes from `--drivers`. In-place
  updates: "Guest tools ISO" below.

- **Writes to the host port** (WP4.4 finding). After a host disconnects,
  a write the service sends unprompted (a `SessionState` change) could
  stay queued in the virtio-serial path forever on this QEMU + vioserial
  build, blocking every later write, including the Hello reply to the next
  host (the agent looked dead for minutes). The serial writer therefore asks
  the driver first (`IOCTL_GET_INFORMATION` → `VIRTIO_PORT_INFO.HostConnected`)
  and drops the frame while no host is connected; treats `STATUS_CANT_WAIT`
  (554) the same; and cancels and drops a write that makes no progress for
  5 s. Dropped frames are logged (1st, 2nd, 4th, …). A reconnecting host
  always starts with Hello, so nothing it needs is lost.

### Session agent: windows.v1 (WP5.2)

- `session::windows::Windows` (sans-IO, tested with recorded dumps) runs
  the family on WP5.1's `Tracker`; `session::win` is the Win32 side
  (`EnumWindows`, the `RawWindow` field table, `SetWinEventHook` out of
  context on its own thread). The main loop re-reads the window list 16 ms
  after the first WinEvent of a burst, and every second while a host is
  connected.
- The host's Hello (forwarded by the service) starts the feed with a
  `WindowSnapshot`. A new pipe connection stops it until the next Hello.
- Requests act only on windows the agent currently reports:
  `SetWindowRect` (visible frame, converted to `SetWindowPos`'s outer
  rectangle, no z-order or activation change), `WindowCommand`
  (`WM_SYSCOMMAND` `SC_CLOSE/MINIMIZE/RESTORE/MAXIMIZE`, so apps can still
  ask about unsaved work), `HitTest` (`WM_NCHITTEST` from the deepest child
  under the point upwards, skipping `HTTRANSPARENT` and hung windows,
  100 ms each), `PointerFocus` (`SetWindowPos(HWND_TOP, SWP_NOACTIVATE)`).
  Bad ids, sizes outside 1–16384, rects off the display and hit-test points
  off the display get `Error INVALID`.
- `rules.toml` next to the agent executable overrides the built-in
  classification rules.

### Session agent: focus and pointer shape (WP5.3)

The host's clicks and keys reach Windows through QEMU's virtual tablet and
keyboard, so they go to whatever Windows has in front, not to the window
under the Mac pointer. Before a click, the host makes the clicked window the
guest's foreground window (docs/05 "Input model").

- **`Activate { id }` → `Activated { id }`** (or `Error INTERNAL` with the
  reason, `Error INVALID` for an unknown id). Logic:
  `session::windows::activate`, tested on the Mac with a fake desktop.
  1. Already in front (the foreground window is it or a window it owns,
     such as its modal dialog): nothing to do.
  2. Otherwise, try each step until `GetForegroundWindow` agrees, waiting up
     to 50 ms after each (the switch is asynchronous):
     - `Direct`: `SetForegroundWindow` alone;
     - `InputGrant`: an empty `SendInput` mouse event first. Windows lets a
       background process take the foreground only if it "received the
       last input event"; the host's input never passes through the agent,
       so the agent sends one that moves and clicks nothing;
     - `AttachInput`: `AttachThreadInput` to the foreground window's
       thread, `BringWindowToTop` + `SetForegroundWindow`, detach at once.
       This is last: an attached agent can stall behind a hung foreground
       thread.
  3. **Wait until the window's own thread has processed the activation**
     (`GetGUIThreadInfo(thread).hwndActive` is the window) **and** no other
     shown window overlapping it is above it in the z-order (`EnumWindows`
     order; its owned windows, the always-on-top band and invisible,
     minimised or cloaked windows don't count), up to 150 ms, raising it
     (`SetWindowPos HWND_TOP`) once after 20 ms. Otherwise: refused.
     Found on wp42: `GetForegroundWindow` changes at once, but the
     window's thread activates and raises it later. A click sent in between
     landed in Explorer (still on top), which took the foreground back. A
     click sent after the raise but before Explorer's activation opened its
     View menu, which the activation then closed.
  4. **Wait for one composed frame** (`DwmFlush`, or 17 ms without
     composition) whenever step 2 or 3 changed anything, then answer.
     Windows hit-tests the pointer against the frame DWM last composed. On
     wp42, 3 of 8 clicks sent straight after `Activated` still hit
     Explorer even with step 3. None of 13 did with a 20 ms wait, and none
     of 10 with `DwmFlush` (docs/testing/seamless.md round 4).
  - Measured on wp42 (no 3D driver, 800×600, tools 0.0.8): 30–48 ms, the first
    one 99 ms, with `seemlessctl agent activate`; about 1–2 ms when already
    in front. The agent
    logs the step that worked (`activate N: InputGrant`) in `agent.log`.
  - Not used: UIAccess (needs a signed binary in Program Files, docs/05
    item 7; the agent runs elevated instead, D16), a synthetic Alt key press (it opens menus in the old foreground
    app) and `LockSetForegroundWindow` (it only stops others).
- **`Deactivate {}` → `Ack`**: the foreground moves to an invisible,
  untitled tool window the session agent owns (thread `focus-sink`, steps 1–2
  only). Windows apps get `WM_ACTIVATE(WA_INACTIVE)`: carets stop, title bars
  draw inactive. The feed never reports this window (not visible).
- **`ForegroundChanged { id }`**: after each window-list refresh, when the
  foreground window (or its nearest reported owner) changed; `id = 0` for a
  window the agent doesn't report (taskbar, desktop, the sink). Sent once
  after every snapshot. Not echoed after the host's own `Activate` or
  `Deactivate`, whose replies say it.
- **`CursorShape { kind }`** (new in this WP, tag 56): a thread reads
  `GetCursorInfo` every 16 ms and compares the handle with the shared
  `IDC_*` system cursors (`STANDARD_CURSORS`); other cursors are `ARROW`,
  a cursor not showing (`CURSOR_SHOWING` clear, e.g. while typing) is
  `HIDDEN`. Sent on change while a host is connected, and the current shape
  to every new host after its snapshot. Replacing the system cursors with
  blank ones while Zen runs (docs/05 "Pointer", `SetPointerHidden`) keeps
  the handles, so the kinds still match.
- **`SetPointerHidden { hidden }` → `Ack`** (agent 0.0.26, tag 58,
  windows.v1, no new capability): Windows' pointer out of Zen's pixels.
  A lease like `SetAtlas`: the host renews `hidden: true` every 2 s; the
  session agent blanks the standard system cursors (`SetSystemCursor`
  with transparent `CreateCursor` images) and restores the user's scheme
  (`SystemParametersInfo(SPI_SETCURSORS)`) on `hidden: false`, 6 s after
  the last renewal, on a new host `Hello`, on a new service pipe, on exit
  or panic, and unconditionally at every start (a killed agent may have
  left them blank). The service forwards it like `SetAtlas`; while no
  session agent runs it answers `Error UNSUPPORTED` ("no session agent is
  running"), as older agents do. The host then asks again after 5 s (at
  once if the agent's build changed).
- `PointerFocus` stays as it was (raise without activating). It did not
  bring a window above the active one on wp42; the host uses it only for
  agents without `Activate`.

### Session agent: programs (apps.v1, agent 0.0.13)

The session agent claims `apps.v1` and answers `ListApps` and `Launch`
(`session/src/programs.rs`, sans-IO with tests; `win_programs.rs`). The
service forwards them like the other session requests.

- **List:** the shell's Apps folder (`FOLDERID_AppsFolder`, what Start's
  "All apps" shows), read with `IEnumShellItems` on its own STA thread (the
  agent waits at most 10 s). That covers Start menu shortcuts for all users
  and the current user, and packaged (Store) apps. An item's
  parent-relative parsing name is its id: an AUMID (`Family!App`, source
  `uwp`), `Microsoft.Windows.Explorer`, or a known-folder path such as
  `{1AC14E77-…}\notepad.exe` (source `start_menu`). Dropped: names or ids
  that are empty, too long (256 / 1024 bytes) or hold control characters,
  ids with `"`, web links, documents (`.url`, `.txt`, `.chm`, `.pdf`, `.htm`
  …), names starting "Uninstall"; one entry per id and per name+source;
  sorted by name; at most 1000 entries and 768 KiB encoded. `exe` is empty
  for now.
- **Icons:** `icon_id` is FNV-1a of `shell:AppsFolder\<id>` (never equal
  to a window's icon id); `GetIcon` resolves window icon ids first, then
  the latest list's, and asks the shell for that name (WP6.8b's path).
- **Launch:** only an id from the latest list (case-insensitive). The
  session agent is elevated (D16), so it never starts the program itself:
  `IShellDispatch2::ShellExecute("shell:AppsFolder\<id>")` on the desktop's
  shell view (`IShellWindows::FindWindowSW(SWC_DESKTOP)` → top-level
  browser → active view → `Application`) runs it inside Explorer with the
  user's normal token, as from Start, and Store apps get their normal
  activation. If that fails (5 s at most), a new `explorer.exe
  shell:AppsFolder\<id>` hands it to the running shell. The agent log says
  which (`launch <id>: Shell` or `Explorer(<why>)`). No host path or command
  line is ever run.


### Session agent: notifications (notifications.v1, agent 0.0.15)

Windows toasts for the host (owner request, 2026-12-14; docs/05
"Notifications"). `session/src/notifications.rs` is sans-IO with tests;
`win_notify.rs` reads Windows on its own thread.

- **Source: WinRT `UserNotificationListener`** (chosen over a UI
  Automation watch of toast windows, which would miss text and ids, and
  over reading `wpndatabase.db`, an undocumented SQLite file). It gives
  each toast's id (stable while it is in the notification centre), the
  sender's AUMID and display name, its logo (`GetLogo`), the ToastGeneric
  text lines and the creation time.
- **Polling, not events:** `NotificationChanged` needs package identity
  (MSIX or a sparse package), which the agent does not have. While a host
  watches, the thread reads `GetNotificationsAsync(Toast)` once a second
  (milliseconds for a few dozen toasts) and the sans-IO part works out
  what changed. Nobody watching: no polling.
- **Access:** for an unpackaged program `RequestAccessAsync` shows no
  prompt; it returns what Windows' privacy setting allows (Settings ▸
  Privacy & security ▸ Notifications: "Notification access" and "Let desktop
  apps access your notifications"). The elevated session agent (D16) uses
  the same setting. Denied is reported (`NOTIFICATION_ACCESS_DENIED`,
  with a detail line), never worked around.
- **Watch:** `WatchNotifications{enabled}` → after the next read,
  `NotificationList{access, notifications ≤ 64 oldest first, detail}`; then
  `Notification` (new id) and `NotificationRemoved` (id gone) events. A new
  host Hello or pipe reconnect stops the watch; each host connection has to
  ask again (so a short connection can just watch, read the list and close).
- **Toasts as sent:** title = first text line (one line, ≤ 512 bytes), body
  = the other lines joined with `\n` (≤ 2048 bytes), app name ≤ 256 bytes;
  control characters (one line break kept in the body), bidi controls and
  zero-width characters removed; text cut at a character boundary. AUMIDs
  over 1024 bytes or with `"` are sent empty. Logos only when they are a
  PNG of ≤ 64 KiB. `icon_id` = FNV-1a of `shell:AppsFolder\<AUMID>` (as in
  `AppList`); `GetIcon` resolves it (the 128 newest senders).
  `program_key` = the sender's `Window.app_key` when known: a packaged app
  whose window the agent has seen (its process AUMID), or a desktop AUMID
  that is a known-folder path (`{1AC14E77-…}\…\powershell.exe` → the
  lowercase exe path).
- **Activate / Dismiss:** only for an id listed to the current host
  connection (else `INVALID`). Both remove the toast
  (`RemoveNotification`). Activate also opens the sender: its front window
  comes forward (the `Activate` path) if it has one, else
  `shell:AppsFolder\<AUMID>` through Explorer, as from Start (the
  agent is elevated and starts nothing itself). **Not the toast's own
  action:** Windows offers no API to invoke another app's toast (its
  `launch` arguments are not exposed to listeners), so a toast whose click
  would open a specific document opens the app instead. Possible later:
  invoke the toast in the notification centre with UI Automation.
  The removal happens on the toast thread, so the next read may still
  list the toast: the agent hides ids the host acted on until Windows
  stops listing them (no second `Notification`, not in a new watcher's
  list). A console program running inside Windows Terminal has no window
  of its own exe (the window is Terminal's), so Activate opens a new
  window of the program instead (seen with PowerShell on 'Windows 11').
- **System senders** such as `Windows.SystemToast.AutoPlay` or
  `Windows.Defender.SecurityCenter` are not in `shell:AppsFolder`: `GetIcon`
  for their `icon_id` answers `INTERNAL` ("no shell item"); the host uses
  the toast's logo or no image.

### Session agent: injected input (agent 0.0.19)

Real peripherals only (owner, 2026-12-15; docs/spikes/real-input-only.md
§7). The session agent installs `WH_KEYBOARD_LL` and `WH_MOUSE_LL` hooks
on a time-critical thread and drops every event marked
`LLKHF_INJECTED`/`LLMHF_INJECTED` (and the lower-IL variants):
`SendInput`, `keybd_event`, `mouse_event`, AutoHotkey, macro and
autoclicker tools, the On-Screen Keyboard. QEMU's USB keyboard and tablet
are device input and pass (checked on wp42). The agent's own empty mouse
event for foreground rights (WP5.3) carries a per-run random
`dwExtraInfo`; only a button-less move with it passes. Hooks are
reinstalled every 30 s (new before old) because Windows drops a hook that
timed out; drops are logged once per 30 s ("real input: dropped N
injected key event(s) …"). No protocol message; logic in
`session/src/input_guard.rs` (Mac tests), hooks in `win_input_guard.rs`.
Limits: a kernel driver injects without the flag; the secure desktop is
not hooked; a guest administrator can stop the agent.

### Session agent: processes (process.v1, agent 0.0.17)

Programs started for a host and followed to their end: FineWine's runner
(WP6.9, D18, `docs/spikes/finewine-runner.md`) and `seemlessctl agent
launch`. `session/src/process.rs` is sans-IO with tests (path and argument
rules, quoting, the launch table, output caps); `win_process.rs` is the
Win32 side. Envelope 140–144.

- **Unelevated, Explorer as parent** (checked on 'Windows 11', agent
  0.0.17): the elevated session agent (D16) calls `CreateProcessW` with
  `PROC_THREAD_ATTRIBUTE_PARENT_PROCESS` = the shell's process
  (`GetShellWindow`). The program gets Explorer's filtered token: PowerShell
  started this way reported parent `explorer.exe`, `Medium Mandatory Level`
  and no Administrators role. The process and thread objects also get the
  shell token's default DACL, user as owner and integrity label: without
  that they carry the elevated creator's DACL and a High label (no
  write-up), and the user's own Task Manager or `taskkill` gets "Access is
  denied" (seen on the first 0.0.17 build).
- **Packaged apps** (an AUMID) are always activated by the unelevated
  helper `seemless-agent.exe --activate <aumid>` (same parent technique; its
  exit code is the pid), never by the elevated agent itself: a full-trust
  package such as the new Notepad takes the caller's token and ran
  elevated. The activated process often starts the real instance and exits
  at once (Notepad does), so package launches are followed by identity:
  every session process whose AppUserModelID matches is followed and put
  in the job when possible; the launch ends when none is left (checked
  twice, a second apart, not in the first 3 s), with the last one's exit
  code. Both wait modes behave this way for packages.
- **Targets:** `LaunchProcess.app_key` must be in the agent's latest
  `AppList` (as `Launch`), or `path` is a drive-absolute path on a fixed or
  removable local drive (no UNC, `\\?\`, `..`, device names, forbidden
  characters, trailing dots or spaces; ≤ 1024 UTF-16 units). `.exe` runs
  directly, `.msi` through `msiexec.exe /i`, `.bat`/`.cmd` through
  `cmd.exe /d /s /c` (arguments with cmd metacharacters refused). At most 64
  arguments of ≤ 4 KiB, a command line ≤ 32 KiB, quoted by the
  `CommandLineToArgvW` rules. Error 740 (needs elevation) → `DENIED`: the
  agent never elevates for a host.
- **One job object per launch** (no kill-on-close), created before the
  suspended process runs, with a completion port: `WAIT_TREE` (default)
  ends when the job is empty, `WAIT_PROCESS` when the first process exits.
  Processes started for it through COM or DDE are outside the job (except
  package processes, above), and so is a child started with
  `CREATE_BREAKAWAY_FROM_JOB`: the job has `JOB_OBJECT_LIMIT_BREAKAWAY_OK`
  (agent 0.0.25; without it Windows refuses that start with error 5, which
  stopped Ubisoft's game starter from starting Ubisoft Connect). At most 32
  launches at once.
- **Output** (`capture_output`, console programs only): pipes duplicated
  into Explorer and handed over with `PROC_THREAD_ATTRIBUTE_HANDLE_LIST`;
  `ProcessOutput` chunks ≤ 4 KiB, ≤ 64 KiB/s and ≤ 4 MiB per launch, then
  dropped and counted (`ProcessExited.output_dropped`).
- **Terminate:** graceful = `WM_CLOSE` to the job's (and followed package
  processes') visible top-level windows, `TerminateJobObject` when
  `grace_ms` (default 10 s, at most 60 s) runs out; force = at once.
  `ProcessExited{terminated, forced}` says which. A document with unsaved
  changes asks to save, so the graceful end becomes forced after the grace.
- **Host changes:** a new host Hello detaches every launch: the programs
  keep running, their exits are no longer reported. The host's
  `GuestProcesses` (SeemlessKit) ends its streams with `.lost` when the
  agent restarts or the connection closes.
- **Held launches (agent 0.0.31, envelope 153):** a launch started with
  `LaunchProcess.hold_ms` is *held* instead at the next host Hello, for at
  most that long (≤ 600 s): its output is dropped, its exit kept, and its
  id stays in use. Another connection takes it over with `AdoptProcess
  { launch_id }` → `ProcessStarted` (then the kept `ProcessExited` at once
  if it ended meanwhile). Not adopted in time, its job is ended (graceful,
  10 s). The service tells the session agent nothing when a host goes, so
  an exit sent then may have reached nobody: an exited hold launch is kept
  for adoption for its hold time too. FineWine's runner launches use
  120 s (`RunnerBroker.launchHold`): Zen handing over to the desktop
  window (its last per-app host quit) dropped the launch's connection and
  left fwsteam, Ubisoft's starter and Ubisoft Connect running unfollowed
  (Siege attempt #21, 2026-12-20), and the next Play failed (exit 91, the
  channel still held). Now the broker adopts the launch on whatever holds
  the channel next (Zen, the desktop window's return watcher, the Log
  page; `AppModel.runnerFollowAgent`, else entering Zen after 20 s) and
  keeps doing so across Zen ⇄ desktop switches. Host launch ids start at
  a random base per `GuestProcesses`, so held ids never collide.

### Service: game disks (gamedisk.v1, agent 0.0.21)

Runner `play` (contract §2A.11; design and tests in
[spikes/S7-shared-folders.md](spikes/S7-shared-folders.md)) hot-plugs a
Mac game folder as an exFAT USB disk (Seemless serves it over NBD) and asks
the service, as SYSTEM, to show it at a folder on C:.

- `MountGameDisk`: the router checks `mount_at` (`validate_mount_at`:
  `C:\` plus at least two folders, no `.`/`..`/empty/invalid names, not
  under `Windows`, `Program Files*`, `ProgramData`, `Users\*\AppData`,
  `$Recycle.Bin`, `System Volume Information`, `Recovery`, `Boot`, `EFI`;
  ≤ 200 UTF-16 units). On a worker thread the service waits up to 30 s for
  an exFAT volume with that serial; repairs it with `chkdsk /f /x` if it is
  marked dirty (a session the VM died in comes back this way); makes the
  folder (refusing a link or junction on the way, a file, or a non-empty
  folder; a stale *volume* mount point at the folder itself is removed);
  records it under `HKLM\SOFTWARE\Seemless\Agent\GameDisks` (flushed to
  disk first); `SetVolumeMountPointW`; removes the drive letter Windows gave.
- `UnmountGameDisk`: `FlushFileBuffers`, `FSCTL_LOCK_VOLUME` (10 tries,
  then a forced dismount, logged), `FSCTL_DISMOUNT_VOLUME`, removes the
  mount point and its empty folder, forgets the record.
- At every service start, every recorded mount point is removed.
- `InstallDependency { path, command_line }` (runner `--deps auto`): runs
  a game's dependency installer as SYSTEM, hidden, and waits (20 min at
  most) → `DependencyResult { exit_code }`. The path must be `C:\…\x.exe`,
  `.msi`, `.bat` or `.cmd` without `.`/`..` components (router) and below a
  mount folder the service recorded, a regular file (no reparse point); an
  `.msi` runs as `msiexec /i "<path>" /qn <command_line>`, a batch file
  (agent 0.0.31) as `cmd.exe /d /v:off /s /c ""<path>" <command_line>"`,
  with `%`, `!`, `^` refused in its path and cmd's metacharacters
  (`& | < > ^ % ! ( ) "`, line breaks) in its command line. Counts against
  the 4 game disk jobs.
- The host gives each disk its own USB serial (`SLGD<serial>`) and waits
  3 s after an unplug before the next plug: Windows missed a disk plugged
  within about a second of the previous one's unplug.

### Service: byte channels (channel.v1, agent 0.0.20)

FineWine's runner can ask for named byte channels (runner contract §2A.9,
`docs/spikes/finewine-runner.md`). The host hot-adds a virtio-serial port
`app.seemless.chan.<name>` over QMP (`GuestChannels`); the bytes go between
QEMU's socket and the guest program, past the agent. The agent's only part:

- **Why:** vioserial publishes each port as `\\.\Global\<name>` with a
  device ACL that admits only SYSTEM and elevated administrators, so an
  unelevated program (one started by `LaunchProcess`) gets
  `ERROR_ACCESS_DENIED`, even when it asks for no access at all (seen on wp42, agent 0.0.19).
- **`PrepareChannel { name } → Ack`**, answered by the service itself
  (capability `channel.v1`, advertised by the service with or without a
  session agent):
  - The name is checked again (`[a-z0-9-]{1,32}`), at most 4 run at once
    (`BUSY`), and each runs on its own thread; the router stays free.
  - The thread waits up to 15 s for Windows to publish the port. It opens
    it as SYSTEM with only `READ_CONTROL | WRITE_DAC` and sets the DACL
    `D:P(A;;GA;;;SY)(A;;GA;;;BA)(A;;GRGW;;;IU)` (protected; interactive
    users read/write, as for the session pipe). Then it closes the port.
  - A port already open in a program is left alone and answered `Ack`.
  - A result for an earlier host connection is dropped.
- **Lifetime:** the ACL lives on the device object. A Windows restart puts
  vioserial's back (the port itself stays while QEMU runs), so the host
  sends `PrepareChannel` on every runner `channel` call.
- **Never:** the service doesn't read, write or log channel bytes, and
  channels have nothing to do with guest input (patch 0006 checks monitors,
  not serial ports).

### Service: Windows event log (events.v1, agent 0.0.30)

For the VM page's Log/Terminal view (docs/05 "Log/Terminal page"; owner
2026-12-19) and `seemlessctl agent events`. The **service** reads the log,
not the session agent: it runs from early in boot, before anyone signs in,
which is when the log matters most. Read-only; nothing is written to the
log or cleared. Envelope 150–151. `svc/src/events.rs` is sans-IO with
tests (request checks, query text, level mapping, cutting, batching, the
rate cap); `svc/src/win/eventlog.rs` is the Windows side.

- **`WatchEvents { watch, min_level, channels[], since_boot, backlog }`**
  (H→G, reply `Ack`, or `Error INVALID`): `watch` false stops. Channels
  from a fixed list only: `System`, `Application`, `Setup`, and
  `Seemless` (the service's own log lines); empty = `System` +
  `Application`. Never `Security` (audit records of the user's sign-ins and
  processes). `min_level` is the most verbose level wanted (`CRITICAL` 1 …
  `VERBOSE` 5; 0 = `INFORMATION`). `since_boot`: first the events since
  Windows started, newest `backlog` of them (default 1000, at most 5000),
  then live ones. A new `WatchEvents` replaces the old watch; a new host
  Hello or a host reset stops it.
- **Reading** (`win/eventlog.rs`, a thread per watch): `EvtQuery` per
  channel with an XPath filter on `Level` and `TimeCreated` (backlog,
  reverse direction, newest first, then reordered), then every 500 ms a
  forward query for `EventRecordID` greater than the last seen. Values by
  `EvtRender` with the system context (provider, id, level, time, record
  id, channel); the text by `EvtFormatMessage` with the provider's
  metadata (cached per provider, at most 256), falling back to the event's
  data strings. Windows level 0 (LogAlways) counts as `INFORMATION`.
- **`GuestEvents { events[], dropped, backlog_done }`** (G→H): batches of
  at most 64 events and 256 KiB. Per event: channel and provider ≤ 128
  bytes, message ≤ 2048 bytes (cut on a character boundary, `…` added),
  control characters other than line breaks and tabs replaced by spaces.
  Live events are capped at 200 per second (the backlog is not); the rest
  are counted in `dropped` of the next batch. `backlog_done` marks the end
  of the backlog (sent once, also when it was empty).
- **Host checks** (`GuestEventLog.validate`): the same caps again, levels
  outside 1–5 read as `INFORMATION`, times more than a day in the future
  read as now, channels outside the list dropped, bidi and zero-width
  characters removed, at most 64 events per message. Shown as plain text.

### Session agent: interactive programs (shell.v1, agent 0.0.30)

The Log/Terminal view's PowerShell (docs/05 "Log/Terminal page"). An
extension of `process.v1`, so the shell gets the same start as every host
launch: **unelevated**, Explorer as parent, in its own job (D20). Envelope
152 and two new fields.

- **`LaunchProcess.interactive`** (field 8): the program also gets a stdin
  pipe (handed over with the stdout/stderr pipes) and its output is
  captured (`capture_output` implied). Console programs only (`INVALID`
  otherwise); at most 4 interactive launches at once (`BUSY`). The 4 MiB
  total output cap does not apply; the rate cap (64 KiB/s) does, and
  **`ProcessOutput.dropped`** (field 4) says how many bytes were dropped
  just before that chunk, so the terminal can say so where it happened.
- **`ProcessInput { launch_id, data, close }`** (H→G, reply `Ack`, or
  `Error`: `INVALID` for an unknown, ended or non-interactive launch or
  data over 4 KiB; `BUSY` when more than 64 KiB is still waiting to be
  written). Bytes go to the program's stdin in order; `close` closes stdin
  after them (PowerShell exits at end of input). Input after `close` is
  `INVALID`.
- **Host gone:** a new host Hello ends interactive launches at once
  (forced), unlike other launches, which are detached and keep running: a
  shell without its terminal would wait on stdin forever.
- **This is not input to Windows windows.** The bytes go to one pipe of a
  process the host started; nothing is typed, posted or injected, so the
  real-input-only rule (docs/spikes/real-input-only.md) is untouched. The
  agent never elevates for a host: `Start-Process -Verb RunAs` inside the
  shell brings up Windows' own UAC prompt, which the user answers.
- **The host runs PowerShell this way** (`GuestShell`, SeemlessKit):
  `%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe -NoLogo
  -NoProfile -NonInteractive -Command -`, then sets UTF-8 output once.
  Each command the user enters goes over as one line,
  `. ([ScriptBlock]::Create([Text.Encoding]::UTF8.GetString([Convert]::FromBase64String('<base64 of the UTF-8 command>'))))`
  plus a prompt line that prints `\x01SLP:<nonce>:<location>` (the current
  location). Base64 keeps any character and multi-line input intact
  whatever Windows' console input code page is; dot-sourcing keeps
  variables and `cd` between commands; the marker ends the command and
  gives the prompt (`PS C:\Users\…>`). The guest can forge markers: they
  only change what the terminal shows. Errors come on stderr. There is no
  Ctrl+C over pipes: Stop ends the shell (forced) and starts a new one.
- **Host checks** (`TerminalText`): output is decoded as UTF-8 (invalid
  bytes → U+FFFD) and shown as plain text: escape sequences (CSI, OSC, DCS,
  others) and C0/C1 controls other than tab and line feed are removed,
  carriage return rewinds the current line, backspace and bidi or
  zero-width characters are dropped, lines are cut at 4096 characters and
  the scrollback keeps the last 5000 lines.

## Message catalogue (v1)

Direction: H→G host to guest, G→H guest to host. This table is the contract;
`proto/seemless.proto` implements it.

### Session and system

| Message | Dir | Purpose |
|---------|-----|---------|
| `Hello`, `Ping`, `Pong` | both | Handshake, liveness |
| `SessionState { logged_on, locked, user, secure_desktop, secure_prompt }` | G→H | Zen shows only the UAC prompt (`secure_prompt`, agent 0.0.28) while on the secure desktop |
| `SetHostInfo { displays[], scale, work_area, locale, keyboard_layout, timezone, appearance(dark/light), system_sounds(off/on) }` | H→G | Agent applies resolution/DPI/work area/theme; the service applies Windows' own sounds |
| `TimeSync { unix_nanos }` | H→G | After start and resume |
| `Shutdown { mode: shutdown|restart|logoff|hibernate }` | H→G | Graceful power |
| `GuestInfo { os_build, driver_versions, agent_version, gpu_adapter }` | G→H | Diagnostics |
| `UpdateTools { iso_volume_label, version }` | H→G | Service installs from attached tools ISO |

**Built (WP4.4, capability `system.v1`, all in the service):**

- `SessionState`: the service polls the console session every 2 s
  (`WTSGetActiveConsoleSessionId` + `WTSQuerySessionInformationW
  (WTSSessionInfoEx)`: user name, lock flag) and sends it right after each
  host Hello and on every change. `logged_on` is true for any user,
  including OOBE's temporary `defaultuser0`; the host decides what counts
  as a desktop.
- `secure_desktop` and `secure_prompt` (agent 0.0.28, D19, docs/05
  "Elevated windows (UAC)"): session 0 cannot see the console's input
  desktop, so the service starts a watcher in the console session,
  `seemless-agent-svc desktop-watch`, as LocalSystem (its own token
  duplicated, `SetTokenInformation(TokenSessionId)` with SeTcbPrivilege,
  `CreateProcessAsUser` on `winsta0\default`; only SYSTEM may open the
  `Winlogon` desktop). Every 150 ms it opens the input desktop
  (`OpenInputDesktop`, read/enumerate only) and reads its name; on
  `Winlogon` it lists that desktop's top-level windows
  (`EnumDesktopWindows`; per-monitor DPI aware, so physical pixels; DWM's
  frame bounds, else `GetWindowRect`) and picks the prompt: a visible
  window of `consent.exe`, class `Credential Dialog Xaml Host` first, never
  a `$$$Secure UAP…` window or one covering ≥ 90 % of the display (on
  'Windows 11' consent.exe showed a 1512×934 window on a 1512×982 display
  for 0.15 s before the prompt), at least 120×80.
  While `GetSystemMetrics(SM_SHUTTINGDOWN)` is set it reports `secure 0`
  (the shutdown/sign-out screen is not a prompt).
  It prints `secure 0`, `secure 1` or `secure 1 x y w h` on every change
  and every 2 s, takes no input, and ends when its pipe breaks (it is also
  in a kill-on-close job). The service parses each line (lines over 128
  bytes and anything else are dropped), keeps the latest, and sends a fresh
  `SessionState` at once when it changes; the watcher is restarted when it
  exits (backoff 1–30 s) or the console session changes. Sans-IO:
  `svc/src/secure_desktop.rs` (tests). `secure_desktop` is also true on
  Ctrl+Alt+Del and the lock or sign-in screen (no `secure_prompt` then).
  Host validation: `ZenSecurePrompt` clips the rectangle to the display and
  falls back to the whole display; `AgentLink` already treats the secure
  desktop as not a signed-in desktop.
- `TimeSync`: range-checked (2020–2200), then `SetSystemTime` with
  SeSystemtimePrivilege. `Ack`, or `Error INTERNAL` if Windows refused.
- `Shutdown`: shutdown/restart via `InitiateSystemShutdownExW` (apps asked
  first; planned reason), logoff via `WTSLogoffSession` on the console
  session; started 1 s after the `Ack`. `HIBERNATE` → `UNSUPPORTED` (S6b).
  Agent 0.0.22 (owner: a clean stop must work every time): if the service
  is still running 15 s later (`svc/src/shutdown.rs` `FORCE_AFTER`), a
  program is holding shutdown up, and it forces programs closed, trying
  in order until one is accepted: `AbortSystemShutdownW` (lets a forced
  request replace a pending one; failing is normal), then
  `InitiateSystemShutdownExW` with bForceAppsClosed, `InitiateShutdownW`
  with `SHUTDOWN_FORCE_OTHERS|SHUTDOWN_FORCE_SELF`, `ExitWindowsEx` with
  `EWX_FORCE`; each logged (`shutdown: <step> accepted|failed (<error>)`).
  On wp42 Windows itself ended a test program that cancels shutdown and
  holds a `ShutdownBlockReasonCreate` reason within 6 s (`vm stop` 5–6 s),
  so the forced steps never ran there; they are checked by unit test
  only.
- `SetHostInfo`: bounds-checked, `Ack`ed and stored by the service, sent to
  the session agent (and replayed to each new one). The session agent
  applies only `appearance` so far: `AppsUseLightTheme` +
  `SystemUsesLightTheme` under `HKCU\…\Themes\Personalize`, then a
  `WM_SETTINGCHANGE "ImmersiveColorSet"` broadcast. Resolution follows the
  display path (docs/04); DPI, work area, locale, keyboard layout and time
  zone are not applied yet. `system_sounds` (field 8, agent 0.0.16; an
  unknown value is `INVALID`) is the service's: see "Windows system sounds".

**Windows system sounds** (owner, 2026-12-14: off by default; the only
sound from the VM is the programs' audio). Per-VM setting "Windows system
sounds" (`VMConfig.systemSounds`, VM Settings ▸ Sound, `seemlessctl vm set
--system-sounds on|off`; can change while the VM runs: the link reads
config.json every tick and sends it in the next `SetHostInfo`).
- Plan (sans-IO, `svc/src/sounds.rs`), Windows side `svc/src/win/sounds.rs`.
  Off: `AppEvents\Schemes` = `.None`, every `Schemes\Apps\*\*\.Current`
  empty (logon, logoff, unlock, UAC, errors, device, notification events),
  `Control Panel\Sound` `Beep`/`ExtendedSounds` = `no`,
  `NOC_GLOBAL_SETTING_ALLOW_NOTIFICATION_SOUND` = 0 (toast sounds), and in
  HKLM `LogonUI\BootAnimation` + the `Policies\System` `DisableStartupSound`
  = 1. On: scheme `.Default`, each `.Current` from its `.Default` (kept
  `REG_EXPAND_SZ`), beeps `yes`, the notification value and the policy
  removed. Volume, endpoints and per-app volume are never touched.
- Toast sounds (owner, 2026-12-14: no Windows notification sounds on top of
  the Mac's): `SetHostInfo.mute_toast_sounds` (field 9) keeps
  `NOC_GLOBAL_SETTING_ALLOW_NOTIFICATION_SOUND` = 0 even with system sounds
  on. The host sets it while the VM's Mac notifications are on
  (`display.json` `notifications`, `zen --notifications`, default on; read
  every tick), so toasts sound in Windows only with system sounds on and
  Mac notifications off. Stored as `MuteToastSounds` next to `SystemSounds`
  (absent = muted). Checked on 'Windows 11': on + Mac notifications on →
  value 0; Mac notifications off → value removed; off → 0.
- Where: the user's hive before each session-agent start (impersonated, like
  the screen saver), `HKU\.DEFAULT` (logon screen), the default profile
  `C:\Users\Default\NTUSER.DAT` (new users; `RegLoadKey` with
  SeBackup/SeRestore) and HKLM at every service start, and all of them plus
  the console user when the host changes the setting. Stored in
  `HKLM\SOFTWARE\Seemless\Agent` `SystemSounds` (absent = off); only
  differences are written, and each pass logs one line.
- The session agent calls `SystemParametersInfo(SPI_SETBEEP)` at start (to
  match the registry) and on the setting: `MessageBeep` and error dialogs
  use a copy of the beep switch Windows takes at sign-in, so the registry
  alone leaves them silent after "on" until the next sign-in (found on
  'Windows 11'). Windows then writes `Beep` = `No`/`Yes`; the plan compares
  yes/no without case.
- New installs are silent from the first boot: `registry/sounds.reg` in the
  `seemless-default` and `seemless-gaming` recipes (offline hives). The
  `stock` recipe has none; the agent silences it at its first start.
- In the guest: `seemless-agent-svc sounds` prints the setting, HKLM and the
  calling user's events that still have a sound; `sounds off|on` stores and
  applies.
- Checked (agent 0.0.16, 'Windows 11', 2026-12-14; QMP `wavcapture` of the
  guest's audio output, analysed for samples above peak 300; **not heard**,
  only measured, and not visually checked). Before: scheme `.Default`, 43
  events with a sound, `Beep` yes; the app's wav and the system events
  (`SystemSounds` + `MessageBeep`) both produced audio. Off: 0 of 72
  events with a sound, no audio from four system events, `PlaySound`
  `SystemExclamation` returns false, `MessageBeep` silent; an app's wav
  (`SoundPlayer` Alarm01, `PlaySound` with a file) still plays at the same
  level (5.0 s, peak ~11000). On (while running): 49 events with a sound,
  all four events and `MessageBeep` audible; off again: silent again. A cold
  boot with off logs "already set" for HKLM, `.DEFAULT`, the default profile
  and the user.

**Game capture** (agent 0.0.24, owner 2026-12-15). The Lean profile
(`seemless-default`) removes the Xbox Game Bar, but Windows' game capture
(Game DVR) still calls `ms-gamingoverlay:` when it recognises a game, and
Windows then shows "Get an app to open this 'ms-gamingoverlay' link" (the
owner's Rainbow Six Siege start drew only that prompt).
- Plan (sans-IO, `svc/src/gamedvr.rs`), Windows side `svc/src/win/gamedvr.rs`
  (shares the registry helpers and default-profile loading of
  `win/sounds.rs`; `svc/src/registry.rs` is the shared `Write`).
- Game Bar detection: a subkey starting `Microsoft.XboxGamingOverlay_` under
  `HKLM\SOFTWARE\Classes\Local Settings\Software\Microsoft\Windows\
  CurrentVersion\AppModel\PackageRepository\Packages` (installed for any
  user). Read at every pass, so a Store install later is noticed.
- No Game Bar: user hives `System\GameConfigStore` `GameDVR_Enabled` = 0 and
  `Software\Microsoft\Windows\CurrentVersion\GameDVR` `AppCaptureEnabled`
  = 0; HKLM policy `SOFTWARE\Policies\Microsoft\Windows\GameDVR`
  `AllowGameDVR` = 0 plus the marker `HKLM\SOFTWARE\Seemless\Agent`
  `GameDvrPolicy` = 1 (the agent wrote it).
- Game Bar installed (Lean with Xbox, Fat, or installed later): nothing is
  forced; the user values are the person's Game Bar switches. The policy is
  removed only if the marker is there (an administrator's policy stays).
- Where: HKLM and the default profile `C:\Users\Default\NTUSER.DAT` at
  every service start; the user's hive (impersonated) before each
  session-agent start. Only differences are written; one log line per hive
  (`game dvr (no Game Bar, capture off): user: …` / `… already set`).
- New Lean installs have it from the first boot: `registry/game-dvr.reg` in
  `seemless-default` only (offline hives). `seemless-gaming` and `stock` have
  no such file and keep the Game Bar; a manual install with no recipe gets the
  values from the agent when the Game Bar is absent.
- In the guest: `seemless-agent-svc gamedvr` prints detection, policy, marker
  and the calling user's values; `gamedvr apply` applies first.
- A direct `start ms-gamingoverlay:` still prompts (nothing handles the link);
  only game capture's call is stopped.
- Checked (wp42, Lean, 2026-12-15; seen in `vm screendump` images): agent
  0.0.23 with Windows' defaults (`GameDVR_Enabled` = 1, the others absent):
  `build/guest-tests/fullscreentest.exe` copied as `RainbowSix.exe` and run
  borderless through `agent launch` brought up the prompt (`OpenWith.exe`
  absent before, running after; twice). Updated to 0.0.24 by `vm run
  --tools`: all four values set, log lines for HKLM, default profile and
  user with no failures; the same run twice: no prompt, no `OpenWith.exe`.
  After `vm restart` all three hives log "already set". A plainly named
  program was not tried (Windows recognises games by its list; the renamed
  copy stood in for the real game).

**Host side: `AgentLink`** (`kit/Sources/SeemlessKit/Agent/AgentLink.swift`),
run by whoever owns the VM process (`VMManager.start` for the app, `vm run`
for the CLI) unless quarantine has the agent connection off. QEMU's agent
chardev serves one client at a time, so the link never holds it: each sync
is a short connection (Hello → the service's `SessionState` → `TimeSync` →
`SetHostInfo` → close). It syncs at start, every 5 min (every 5 s while an
offline first setup is pending), when the Mac's appearance changes
(`AppleInterfaceStyle`, checked every 2 s) and after resume. When a sync
sees a signed-in desktop (`logged_on`, not locked, not secure desktop, user
not `defaultuser*`), it calls `VMManager.finishOfflineSetup` once (docs/02
"Network link"). No agent, an old agent without `system.v1`, or no agent
channel at all is normal: syncs fail quietly. `seemlessctl agent sync`
runs one sync by hand; `vm run --agent-link-skip time|hostinfo|all`
(debugging, repeatable) leaves parts out.

**Graceful stop:** `VMManager.stop`, `seemlessctl vm stop` and Ctrl-C in
`vm run` first send `Shutdown` through the agent, then fall back to the
ACPI power button and finally a forced stop. `seemlessctl agent shutdown
--mode shutdown|restart|logoff` sends it alone.

### Windows (seamless)

| Message | Dir | Purpose |
|---------|-----|---------|
| `WindowSnapshot { windows[] }` | G→H | Full state after connect |
| `WindowAdded/Updated { id, owner_id, class(kind), rect, title, app_key, pid, state(min/max/normal), flags(resizable, topmost, has_alpha), icon_id }` | G→H | Incremental; `Updated` is field-masked and coalesced to at most one per window per frame |
| `WindowRemoved { id }` | G→H | |
| `AtlasFrame { serial, entries[{ id, atlas_rect, content_size }], dropped[], atlas_size, shown }` | G→H | `atlas.v1` (WP5.4): the full atlas layout, sent when it or `shown` changes; `serial` only grows. A window is listed once its pixels are in both swapchain buffers, and stays valid until a newer frame: before a present that moves, resizes or clears it the agent sends a frame without it (agent 0.0.10), and `shown: false` before the overlay goes; `dropped`: captured windows that did not fit; `shown: false` (overlay down, entries empty): the scanout shows the desktop again (tier 2) |
| `SetPointerHidden { hidden }` → `Ack` | H→G | windows.v1 (agent 0.0.26): blank Windows' system cursors while Zen holds the lease (renew every 2 s; restored 6 s after the last, on `hidden: false`, a new host `Hello`, agent start/exit). `Error UNSUPPORTED`: older agent (docs/05 "Pointer") |
| `SetAtlas { enabled }` → `Ack` | H→G | `atlas.v1`: the atlas overlay on/off. On is a lease: the host renews it every 2 s; the agent takes the overlay down 6 s after the last renewal, on a new host `Hello` or on `enabled: false` (sent before the desktop window shows the scanout). `Error UNSUPPORTED`: no atlas in this guest |
| `ForegroundChanged { id }` | G→H | Guest-initiated focus change → host orders that `NSWindow` front (subject to focus-stealing policy) |
| `PointerFocus { id }` | H→G | Raise without activate |
| `Activate { id }` / `Activated { id }` | H→G / G→H | Key focus handshake |
| `CursorShape { kind }` | G→H | Guest pointer shape as a standard kind; the Mac shows the native cursor (WP5.3) |
| `Deactivate {}` | H→G | Mac app took focus |
| `SetWindowRect { id, rect, flags }` | H→G | Host-driven move, zoom, tiling |
| `WindowCommand { id, cmd: close|minimize|restore|maximize }` | H→G | Title-bar-equivalent actions from Mac menus/Dock |
| `HitTest { id, point } → HitTestResult { code }` | H→G | For host-driven move (v2) |
| `CursorState { visible, clipped, clip_rect }` | G→H | Game-mode detection (08) |
| `FullscreenState { id, exclusive, in_front }` | G→H | Game-mode trigger (docs/05 "Game mode"). `id` = the fullscreen-class window, 0 for none; `exclusive` = the display mode differs from the registry's (a game changed it; always false before 0.0.23); `in_front` (0.0.32) = that window is the foreground window or the front-most reported window in Windows' z-order (the same rule that takes the atlas overlay down), so a game a launcher started without the foreground still counts. Since 0.0.23 it is re-sent after every snapshot and when `exclusive` changes; since 0.0.32 also when `in_front` changes. Older agents leave `in_front` false and hosts go by `ForegroundChanged`. The host checks `id` against its window list. Fullscreen-class since 0.0.32: also a borderless window reaching past display 1 on every side |

Window ids are agent-assigned `u64`s, not raw HWNDs (HWNDs get reused).

### Apps and shell

| Message | Dir | Purpose |
|---------|-----|---------|
| `ListApps → AppList { apps[{ app_key, name, exe, args, icon_id, source: start_menu|uwp|running }] }` | H→G | Installed programs for the Programs grid (agent 0.0.13, see "Session agent: programs"). `app_key` is the program's id in the shell's Apps folder, opaque to the host; `icon_id` works with `GetIcon` while this list is the agent's latest |
| `AppsChanged` | G→H | Start menu folders changed (install/uninstall) |
| `GetIcon { icon_id, size } → IconImage { icon_id, size, png }` (≤ 256), bulk transfer (512) | H→G | Icons at 32/64/256 inline on control (WP6.8: a host checks ≤ 512 KiB, PNG, ≤ 1024 px with ImageIO), 512 over bulk once it exists (until then `UNSUPPORTED`; other sizes and ids the agent never reported are `INVALID_ARGUMENT`). Agent 0.0.11 (WP6.8b): the shell's icon-only image, the package logo for packaged apps, as an unfiltered RGBA PNG (stored deflate, ~257 KiB at 256 px); the agent keeps the last 32. The per-app hosts ask through their relay for their own app's `icon_id` only (docs/05 "Per-app host processes") |
| `Launch { app_key | path, args, files[], verb } → Ack` | H→G | Start a program. Agent 0.0.13: `app_key` from its latest `AppList` only (else `INVALID_ARGUMENT`); `path` is refused (`INVALID_ARGUMENT`), and `args`, `files`, `verb` are `UNSUPPORTED` until document opening is designed. The window arrives in the window feed |
| `OpenOnHost { kind: url|path, value }` | G→H | Guest asks host to open a link/file with a Mac app (policy-checked) |
| `Notification { id, app_key, app_name, title, body, icon_id, created_unix_ms, image_png, program_key }` | G→H | A Windows toast (notifications.v1, agent 0.0.15; see "Session agent: notifications"). `tag` (5) unused |
| `WatchNotifications { enabled } → NotificationList { access, notifications[], detail }` / `Ack` | H→G | Start (reply: the toasts listed now) or stop watching; events follow while watching |
| `NotificationRemoved { id }` | G→H | The toast left Windows' notification centre |
| `ActivateNotification { id } → Ack` | H→G | Clicked on the Mac: open the sender, remove the toast |
| `DismissNotification { id } → Ack` | H→G | Dismissed on the Mac: remove the toast |
| `TrayItems { items[] }`, `TrayInvoke { id, action }` | G→H / H→G | Notification-area icons surfaced in the Mac menu bar extra (M6) |
| `RunCommand { exe, args, elevated, capture_output }` | H→G | Diagnostics and scripted setup only; never exposed to untrusted input |
| `LaunchProcess { launch_id, app_key | path, args[], working_dir, wait: tree|process, capture_output } → ProcessStarted { launch_id, pid, exe, capturing }` | H→G | Start a program unelevated and follow it (process.v1, agent 0.0.17; see "Session agent: processes"). `launch_id` is the host's, ≠ 0, unused |
| `ProcessOutput { launch_id, stderr, data }` | G→H | Captured console output, ≤ 4 KiB per chunk |
| `ProcessExited { launch_id, exit_code, terminated, output_dropped, forced }` | G→H | The launch ended (exit code as Windows reports it, `u32`) |
| `TerminateProcess { launch_id, force, grace_ms } → Ack` | H→G | End a launch: graceful (`WM_CLOSE`, forced after `grace_ms`, default 10 s) or forced |
| `AdoptProcess { launch_id } → ProcessStarted` | H→G | Agent 0.0.31: follow a launch started with `hold_ms` whose connection went (see "Session agent: processes"); `INVALID` when not held |
| `PrepareChannel { name } → Ack` | H→G | Service (channel.v1, agent 0.0.20): let interactive users open the hot-added port `app.seemless.chan.<name>` (see "Service: byte channels"); `INTERNAL` if it never appeared |
| `MountGameDisk { serial, mount_at } → Ack` | H→G | Service (gamedisk.v1, agent 0.0.21): show the hot-plugged exFAT game disk with that volume serial at folder `mount_at` (see "Service: game disks"); `INVALID` for a refused folder |
| `UnmountGameDisk { serial, mount_at } → Ack` | H→G | Service (gamedisk.v1): flush and dismount the game disk, remove the mount point; Ack also when it is already gone |
| `InstallDependency { path, command_line } → DependencyResult { exit_code }` | H→G | Service (gamedisk.v1): run a game's dependency installer from a mounted game disk as SYSTEM and wait |

### Clipboard and drag and drop

| Message | Dir | Purpose |
|---------|-----|---------|
| `ClipboardData { serial, items[] { format, data } } → Ack` | H→G | Mac → Windows (clipboard.v1, agent 0.0.29, WP4.5a): the Mac clipboard's text and image, sent whole; the agent puts them on the Windows clipboard. See "Session agent: clipboard" |
| `ClipboardOffer { serial, formats[] }` | G→H | Windows → Mac, later (WP4.5b): announce formats on change |
| `ClipboardRequest { serial, format } → ClipboardData` or bulk transfer | H→G | Windows → Mac, later: fetch on paste (promised data on macOS) |
| `DragEnter/Move/Leave/Drop { window_id, point, formats[] }` | H→G | Mac → Windows drag; agent runs an OLE drag source proxy |
| `DragStart { formats[], preview_icon }` … | G→H | Windows → Mac drag (M6, harder) |

Formats in v1: plain text (UTF-8 ↔ `CF_UNICODETEXT`), RTF, HTML, PNG image
(↔ `CF_DIB` + the registered `PNG` format), file lists (via the shared
folder: files are staged in a host temp directory that is visible to the
guest, and vice versa). WP4.5a sends text and PNG; RTF, HTML and file
lists come later.

### Session agent: clipboard (clipboard.v1, agent 0.0.29, WP4.5a)

Owner, 2026-12-19: "we also need to be able to bridge the clipboard from
macOS to the Windows VM, so we can copy-paste from macOS into Windows".

**Mac → Windows is a push, not a lazy fetch.** The earlier design
announced formats and let Windows fetch on paste (delayed rendering). That
cannot work: QEMU's agent chardev serves one client at a time, and a VM in
its desktop window has no long connection, only the short ones the agent
link and the notification bridge open every few seconds. At paste time
there is often no host to answer `WM_RENDERFORMAT`. The elevated session
agent (D16) would also need UIPI exceptions for the render messages. So the
host sends the data:

- **When.** The host watches `NSPasteboard.changeCount` every 250 ms while a
  Seemless guest window is frontmost: the VM's desktop window, one of its
  Zen windows, or one of its per-app host apps. It sends when the count
  differs from the last one it sent to that VM: on a copy while the guest
  window is frontmost, or when a guest window comes to the front after a
  copy on the Mac. An unchanged Mac clipboard is never sent again, so
  something copied in Windows is not overwritten when you come back from
  the Mac. A send that failed (agent busy, no channel) is tried again on
  the next tick while the window stays in front.
- **What.** `ClipboardItem`s, each format at most once, at most 4:
  `TEXT` = UTF-8 (`public.utf8-plain-text`), ≤ 512 KiB; `PNG` = a whole PNG
  (signature to `IEND`), ≤ 768 KiB, from `public.png`, or `public.tiff`
  converted with ImageIO, ≤ 16384 px a side. All items together ≤ 960 KiB,
  so `ClipboardData` fits one control frame (1 MiB) until the bulk port
  exists. Text that is too long is not sent, never cut. An image that is
  too big is left out and the text still goes. A clipboard with neither
  is not sent.
- **Never sent.** Anything marked `org.nspasteboard.ConcealedType` or
  `org.nspasteboard.TransientType` (password managers,
  nspasteboard.org), when the VM's setting is off
  (`display.json` `clipboard`, default on: `seemlessctl zen --clipboard
  on|off`, VM ▸ Share Mac Clipboard with Windows), or when the VM is
  quarantined without Clipboard Mac → Windows (`VMConfig.allows`). Kit:
  `GuestClipboard` (rules, message), `ClipboardWatch` (when), `MacPasteboard`
  (reads `NSPasteboard`); app: `ClipboardBridge`.
- **Connection.** On the VM's long connection when one is open (Zen, the
  per-app host broker, the return watcher), else a short one (Hello,
  `ClipboardData`, close), like the notification bridge. Only agents that
  list `clipboard.v1` get it.
- **Agent (session agent).** `crates/clip` checks the message (sans-IO,
  tested on the Mac): serial ≠ 0, 1–4 items, no format twice, only `TEXT`
  and `PNG`, the size caps above, text valid UTF-8, a PNG signature and
  `IEND` at the end; anything else is `Error INVALID` and the clipboard is
  left alone. Text: cut at the first NUL, line endings normalised to CRLF
  (lone `\n` and lone `\r`), stored as `CF_UNICODETEXT`. PNG: the bytes as
  the registered format `PNG` (Office, browsers, Paint.NET read it), and
  decoded with WIC into a 32-bit `CF_DIB` (Windows makes `CF_DIBV5` and
  `CF_BITMAP` from it); an image WIC cannot decode is `Error INVALID`.
  The agent owns a hidden message window for the clipboard
  (`OpenClipboard` retried for 500 ms when another program holds it:
  `Error BUSY`), and replies `Ack` when the clipboard is set.
- **Echo.** The agent remembers `GetClipboardSequenceNumber` after its own
  write. Windows → Mac (WP4.5b) will skip that sequence number, and the host
  will skip the `changeCount` it wrote itself, so the two directions never
  bounce one copy back and forth.
- **Checks.** `seemlessctl agent clipboard --name <vm> --text '…' |
  --png <file> | --from-pasteboard` sends once; `mock-agent` prints what it
  got. In the guest, `seemless-agent-svc` is not involved: `Get-Clipboard`
  in a program started by `seemlessctl agent launch` reads it back.

Windows → Mac (WP4.5b, later): the session agent watches
`AddClipboardFormatListener`, skips its own writes, and offers or sends the
data to the host, which writes `NSPasteboard` only while a guest window is
frontmost and marks what it wrote so `ClipboardWatch` does not send it back.

## Host-side validation rules (the guest is untrusted)

- Rectangles are clamped to display/atlas bounds; atlas rects outside the
  atlas texture are rejected; window count capped (e.g. 512). An
  `AtlasFrame` is checked whole (`ZenAtlas.apply`): atlas size 1…16384,
  every slot inside it, content no larger than its slot, no duplicate ids,
  ≤ 512 entries, serials never going back; a bad frame is dropped and the
  previous layout kept. The host reads a slot only while the atlas size
  equals the display size, and only for windows it knows.
- Strings are length-capped and treated as plain text everywhere they are
  shown (titles, notifications). No rich text, no markup.
- `AppList` (`GuestPrograms.validate`): at most 1000 programs; a name must
  be 1…256 UTF-8 bytes with no control characters (bidi overrides,
  isolates and zero-width characters are removed); a key 1…1024 bytes, no
  control characters or outer spaces; one per key (case ignored). Program
  icons pass `AppHostIcon.decode` before they are cached
  (`<vm>/program-icons/<icon id>.png`) and again when read back.
- Notifications (`GuestNotifications.validate`): id ≠ 0; title ≤ 512
  bytes with no control characters; body ≤ 2048 bytes, line breaks only;
  app name ≤ 256; AUMID and program key ≤ 1024 bytes without control,
  bidi or zero-width characters; anything over is refused (the agent cuts
  before sending). Creation times in the future read as now. A logo must
  be a whole PNG (ends with `IEND`) of ≤ 64 KiB and ≤ 256 px that ImageIO
  decodes, else it is dropped. At most 64 per list and live at once; one
  Mac notification per Windows id (1024 remembered); the same sender, title
  and body within 5 s posts once; posting is rate limited (5, then one per
  2 s); the first list only posts toasts younger than 60 s. Per-app hosts
  may activate or dismiss only toasts delivered to them
  (`ZenHostPolicy.checkNotification`).
- Processes (`GuestProcesses`, process.v1): events only for launch ids the
  host started and has not seen end; output chunks over 4 KiB are cut and a
  launch's output stops at 4 MiB; `ProcessStarted` must answer the launch
  it was asked for. Paths, arguments and app keys are checked on the host
  before they are sent (`GuestProcessRules`), and the agent checks them
  again. The runner broker (WP6.9) re-validates every runner request and
  only launches app keys from the agent's latest `AppList`.
- Event log (`GuestEventLog`, events.v1) and the terminal (`TerminalText`,
  shell.v1): see those sections; everything is plain text, escape
  sequences never reach a view.
- Byte channels (`GuestChannels`, channel.v1): names are `[a-z0-9-]{1,32}`
  on the runner, in the broker and in the agent; at most 4 per VM; the
  socket folder must be the user's own, 0700 and no symlink; a quarantined
  VM needs both the agent and Files on. The host never reads channel bytes.
- `OpenOnHost`: `http/https/mailto` URLs only by default, and only when the
  guest is foreground due to recent user input (within 2 s), otherwise ask.
  Paths must resolve inside a shared folder after symlink resolution.
- Bulk transfers have a declared size up front, a per-transfer cap, and
  a rate limit. Clipboard data is only sent to the guest while a guest window
  is key (and the reverse), unless the user disables that in settings.
- `ForegroundChanged` may not steal focus from a non-Seemless Mac app; it
  bounces the Dock icon instead.
- Icons are decoded with ImageIO in-process only after a size/format check.

## Guest tools ISO

`seemless-tools.iso` (volume label `SEEMLESS_TOOLS`), built by
`guest/tools/build.sh` into `build/guest-tools/` (WP4.3):

```
/install.cmd    installs or updates everything below (guest/tools/install.cmd); /update = started by the service
/uninstall.cmd  removes the agent service
/version.txt    tools version, e.g. "0.0.2 (8bc3fb59e430)"
/agent/         seemless-agent-svc.exe, seemless-agent.exe, seemless-tools-setup.exe, install.cmd, uninstall.cmd, version.txt
/drivers/       only with build.sh --drivers <dir>, or on the CD the Mac builds (below) (pnputil /add-driver /subdirs /install)
```

Not on it yet: `rules.toml` (Z2), redistributables (VC++, DirectX legacy,
WebView2: docs/10 Q7). The ISO in the app never carries drivers (Q13); the
CD for VMs without an agent gets the drivers downloaded on the user's Mac
("Installing tools without an agent").

**In the release app** (since 2026-12-15): `scripts/package-release.sh`
runs `build.sh` (LLVM-MinGW agent, docs/10 Q12) and copies `agent/`,
`install.cmd` and `seemless-tools.iso` into
`Contents/Resources/guest-tools`; the audit fails if one is missing, if the
ISO carries drivers, or if the agent is an `--msvc` build. Before that the
release had no guest tools, so new VMs got no agent.

**Version.** The tools version is the agent's Hello build without the
binary name: `seemless-agent-svc 0.0.2 (8bc3fb59e430)` → `0.0.2
(8bc3fb59e430)` (workspace version + git rev, `+dirty` for an uncommitted
tree). `build-agent.sh` writes it to `version.txt`; the host compares it
with the running agent's Hello (`seemlessctl tools info`).

**Every new VM** gets the agent: `image build` (CLI and app) copies the
guest tools' `agent/` folder into Windows unless `--no-agent`, and
`firstboot.cmd` runs its `install.cmd`. The folder is found by
`GuestTools.locate()`: an explicit folder (`seemlessctl tools --tools`), the app bundle's
`Resources/guest-tools`, or `build/guest-tools`; `--agent <dir>` overrides.

**Update flow** (`seemlessctl tools update --name <vm>`,
`VMManager.updateTools`):

1. Connect, read the installed version from the Hello; stop if it matches
   (unless `--force`).
2. Hot-plug the ISO over QMP as a USB CD-ROM (`usb-bot` + `scsi-cd`, ids
   `sltoolsbot`/`sltoolsdev`, node `sltools`), so Windows mounts it as a CD.
3. Send `UpdateTools { iso_volume_label: "SEEMLESS_TOOLS", version }`. The
   service validates both fields (label 1–32 of `A-Z a-z 0-9 _ -`, version
   1–64 printable ASCII), finds the drive by label, checks that its
   `version.txt` equals `version` and that `install.cmd` exists, then starts
   `cmd /c install.cmd /update` in its own process group (log:
   `%ProgramData%\Seemless\logs\tools-update.log`) and replies `Ack`.
   Until Windows has mounted the CD the reply is `Error INTERNAL "no volume
   labelled …"`; the host retries that for 30 s.
4. `install.cmd /update` waits 2 s (so the `Ack` reaches the host), stops
   the service (waiting up to 30 s for STOPPED; the service ends the
   session agent), renames the running `.exe`s to `.old` and copies the new
   ones (a rename works on a running image, so a slow session agent cannot
   block it; the copy is rolled back if it fails), then starts the service.
   The SCM does not kill a stopped service's child, so the script outlives
   the service it stops.
5. The host keeps the connection that got the `Ack` and asks it for
   `GetGuestInfo` every 0.5 s until it stops answering (the old service
   has stopped; at most 60 s, else "kept answering"). Only then does it
   reconnect until a Hello carries the new version (default 180 s), and
   unplug the CD (`ToolsUpdateWatch`, tested). Until 2026-12-14, with
   `--force` the old service's Hello (same version) ended the wait about
   5 s in, while `install.cmd` was still running. A fresh Hello during the
   `UpdateTools` request (`peerRestarted`: the service's session agent
   joined, e.g. right after an earlier update) is retried after 5 s.

**Tools update hang (fixed 2026-12-14, `patches/qemu/0003`).** "The agent
does not answer after `tools update` until `vm restart`" was a QEMU bug,
not the agent. When the guest writes while the host socket is closing,
virtio-console's `flush_buf()` gets -1 and throttles the port with the
buffer half sent. The close then *detached* that buffer
(`discard_throttle_data()`) instead of returning it, so vioserial's write
IRP never completed. The service's writer thread waited on it for good
(replies stopped; host `Hello`s still arrived), and after a service
restart the old file object could not close with its IRP pending, so the
exclusive port answered `Access is denied` until a VM reset. QEMU trace
of the hang: `virtio_console_flush_buf port 1, in_len 22, out_len -1`,
`virtio_serial_throttle_port port 1, throttle 1`, `chr_event 4`, then no
guest output again. The patch returns the buffer as used (length 0). It
was easy to hit with `tools update --force` loops: the early return
above put the next command's connections into the restart window. On
wp42 the old stack hung at cycle 3 twice; the results with the fix are
in STATUS.

The same bug hit any client that closed while the agent was writing to
it: the Zen bench saw the agent stop answering after about 3
`agent windows` clients (a windows.v1 client gets a pushed snapshot and
events) on a fresh boot, so quitting and reopening Zen a few times would
have done it too (notes: `zen-bench-agent-hang.md`).

A driver update that needs a reboot is logged (pnputil exit 3010), not
forced. A quarantined VM with its agent connection off refuses updates.

### Installing tools without an agent

Owner, 2026-12-15: "This tools disc should be in the Seemless VM software
and mounted at first start + triggered to be installed." A VM installed
without tools (the release app had no guest tools before 0.0.18, or an
image built `--no-agent`) has no agent, so `UpdateTools` cannot work.
`VMManager.installTools` (kit `ToolsInstall.swift`) installs them without
one:

1. **Tools CD on the Mac** (`ToolsMedia.make`): `install.cmd`,
   `uninstall.cmd`, `version.txt`, `agent/` from the guest tools plus
   `drivers/` (each driver folder of the downloaded drivers, never their
   records), the same layout as `build.sh --drivers`, written with
   `hdiutil makehybrid` (ISO 9660 + Joliet, volume `SEEMLESS_TOOLS`) into
   `<root>/cache/tools-media/<key>/`. The key hashes the tools version and
   every driver file's path and size, so a new tools build or driver release
   builds a new CD; older ones are deleted.
2. **Two hot-plugs:** the CD (as for updates: `sltoolsbot`/`sltoolsdev`)
   and a launch drive (`GuestLaunch`, `SLRUN`) holding only
   `seemless-tools-setup.exe` and its request file.
3. **The trigger** is the existing elevated logon task `\Seemless\Launcher`
   (`image/guest/SeemlessLauncher.ps1`, in every image since M2): it runs
   one `.exe`/`.msi` per request id from an `SLRUN` drive. It needs a
   signed-in user, so the Mac waits (default 15 minutes) and says so.
4. **`seemless-tools-setup.exe`** (crate `guest/agent/crates/tools-setup`,
   built with the agent, in `agent/`): asks for elevation if it was started
   unelevated, waits up to 120 s for a volume labelled `SEEMLESS_TOOLS`,
   checks `version.txt` (≤ 256 bytes, 1–64 printable ASCII) and
   `install.cmd`, then runs `cmd /d /s /c "X:\install.cmd" >> log` hidden
   and waits (log: `%ProgramData%\Seemless\logs\tools-setup.log`; the
   command line refuses paths holding `" % ^ & | < >`). `install.cmd` adds
   the drivers with pnputil (vioserial first gives the agent its channel;
   viogpu3d replaces Basic Display), then installs and starts the service.
5. **The Mac** polls for a Hello reporting the CD's version, then unplugs
   both drives and records the result. The only thing it reads from the
   guest is that Hello, validated by `AgentClient`; the drives are
   read-only to the guest.

With an agent answering, `installTools` is `updateTools` instead.

**Automatic, at VM start** (the app; `VMManager.start` with a
`ToolsSource`): if no agent answers within 120 s, and this tools version
was never installed automatically in this VM, it runs the steps above with
the app's drivers (downloaded first if needed). So it happens once per
tools version; a failed attempt is retried by hand. Each VM keeps
`vms/<name>/tools-install.json`: `agentVersion` (last Hello seen),
`autoAttempt` (tools version installed automatically), `lastResult`,
`updated` (and the update fields below). `seemlessctl vm run` does not
install by itself; it does update ("Automatic tools updates").

**By hand:** the VM page's Actions ▸ Install Seemless Tools (progress on
the page under the VM's state) and `seemlessctl tools install --name <vm>
[--guest-drivers <dir> | --no-drivers] [--force] [--timeout <min>]`
(downloads missing drivers first, like `image build`). `seemlessctl tools
info` shows whether the tools can install without an agent and the VM's
record. Quarantined VMs with the agent or files connection off refuse it.

### Automatic tools updates

Owner, 2026-12-15: "Guest tools should always auto update, we should not
need to manually be doing this ever." Whoever owns a running VM updates an
agent older than its guest tools in place (`UpdateTools`, above), with no
user action (kit `ToolsAutoUpdate.swift`):

- **Who:** the app (`VMManager.start` → `startToolsAutomation`, the same
  task as the install without an agent) and `seemlessctl vm run` (`--tools
  <dir>`, default the bundle's or `build/guest-tools`; `--agent-link-skip
  tools` turns it off for debugging). `vm run` never installs into a VM
  without an agent: it may be installing Windows. FineWine's runner path
  updates first and then goes on, rather than failing "too old": the app's
  `RunnerHost` before a launch, `channel` or `run-file`, and `seemlessctl
  finewine broker [--tools <dir>]` when it connects. `VMManager.ensureToolsCurrent` is that
  call.
- **When:** at the first Hello after VM start, normally the service's at
  boot, before anyone signs in, before Zen or programs show. After that,
  every Hello this process sees (an `AgentLink` sync every 5 min, Zen's
  reconnects, `AgentPresence`) is checked again. **The version rule**
  (`ToolsUpdatePolicy`, numbers only): older → update; the same number
  (another build, or a `+dirty` developer build) → nothing (`tools update
  --force` reinstalls); newer in the guest → never downgrade; a version
  that does not parse → leave it alone. A manual `tools update` without
  `--force` installs another build of the same number but never downgrades.
- **Running programs and Zen:** the agent channel serves one client, so
  when this process holds it (Zen, the runner: `AgentClient.Options.
  holdsChannel`), the update goes over that connection. Every open client
  of this process on that socket is told to expect the restart
  (`AgentPresence.expectRestart`, not only the one the update uses), and
  the expectation keeps a 15 s tail after the first fresh Hello
  (`AgentClient.restartTail`; the agent can come back in steps): missed
  pongs do not end Zen, and the fresh Hello (`peerRestarted`) resyncs
  windows as after any agent restart. Before 2026-12-15 only the update's
  client was told and only until the first Hello: on the owner's first
  real Play Zen ended "unresponsive" under a `run-file` right after the
  0.0.20 → 0.0.21 update. Windows' own programs keep running, because only the agent
  restarts. Zen keeps drawing, but window changes (new, moved, closed)
  pause for the ~5–10 s the agent needs. While programs
  started from FineWine run in that VM (their exit codes would be lost),
  the update waits (`ToolsSource.isBusy`, checked every minute). A runner
  call that needs the newer agent then fails with "waits until the
  programs started from FineWine have ended".
- **Safety:** one install or update per VM at a time, across processes
  (`flock` on `vms/<name>/tools-update.lock`; a second caller gets "another
  tools update … is running", and the runner waits for the running one).
  A failure keeps the old agent (agent\install.cmd moves each running
  binary to `*.old` and puts it back if the copy fails; the SCM restarts
  the service; the CD is unplugged) and backs off per target
  version: 2, 4, 8 … minutes, at most 2 h, never a loop. A newer tools
  version starts again at once.
- **Status:** the app shows "Updating Seemless Tools 0.0.18 → 0.0.20…" in
  the VM's header and Info (non-blocking; a success fades after 15 s, a
  failure stays with the retry time). Info also shows the record's last
  change and error. `seemlessctl tools info` prints `error:` and `retry:`
  lines.
- **The record:** every install and update, automatic or by hand (`tools
  update`, `tools install`, the app), writes `tools-install.json`:
  `agentVersion`, `lastResult` ("updated 0.0.18 (…) → 0.0.20 (…)"),
  `lastError`, `updateFailures`, `updateTarget`, `nextUpdateAttempt`,
  `updated`. Older files still load.
- **Drivers are not part of it** (decision, 2026-12-15): the update ISO
  never carries drivers (Q13), and swapping viogpu3d under a running
  session resets the display (and NetKVM drops the network), so it is not
  something to do silently mid-session. New VMs and the no-agent CD get the
  pinned drivers. Updating installed drivers when a newer pinned release
  ships is a separate work item: at VM start, before Zen, comparing
  `GuestInfo` driver versions.

## Host side: `AgentClient` (SeemlessKit)

- `AgentClient` (WP4.1): an actor that owns the control socket. It does
  framing, the Hello exchange, request/response correlation with timeouts
  (`request`, `guestInfo`), the heartbeat, and replies to guest requests
  (`reply(to:with:)`). It exposes two streams: `events` (guest events and
  guest requests, in order) and `states` (`ready`, `unresponsive`,
  `responsive`, `peerRestarted`, `closed`). Splitting events per family is
  left to the consumers (`WindowModel` etc.). The bulk socket comes with
  the first bulk user (icons/clipboard).
- `seemlessctl agent windows [--follow <s>]` prints the guest's window list
  (`*` = a window Zen shows) and follows changes; `agent hittest --id <n>
  <x> <y>` asks one `HitTest` (WP5.2). Both hold the agent channel while
  they run, so Zen can't connect meanwhile.
- `seemlessctl agent hello|info [--socket <path> | --name <vm>]` talks to a
  VM's `agent.sock` or any socket.
- `WindowModel` (pure Swift, unit-tested): applies snapshot/add/update/remove
  into an ordered collection, resolves owner chains, emits diffs for the UI.
  The same recorded window dumps used for the Rust classifier tests should
  drive `WindowModel` tests.
- A **mock agent** (`seemlessctl mock-agent --socket <path> [--script
  file.json] [--once]`, `MockAgent` in SeemlessKit) speaks the protocol over
  a unix socket, so the whole window bridge can be developed and UI-tested
  on the Mac with no VM running. It follows the Hello rules and answers
  Pings and requests: a scripted reply, `Ack` for commands, or `Error
  UNSUPPORTED` for queries. Script steps:
  - `send` (an Envelope body in protobuf JSON),
  - `expect` (wait for a host message by name),
  - `sleepMs`,
  - `pings` (on/off, to test "agent lost"),
  - `hello` (simulate an agent restart),
  - `raw` (base64 bytes, to test hostile input),
  - `disconnect`.

  The format is on `MockAgentScript`; there is an example in
  `proto/mock/notepad.json`.
