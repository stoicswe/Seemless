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
  shell/        # app catalogue, icons, jump lists, file associations, notifications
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
  `windows.v1`, `apps.v1`, `clipboard.v1`, `dragdrop.v1`, `atlas.v1`), used only when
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
  `clipboard.v1`, `dragdrop.v1` and `atlas.v1` (WP5.4: `SetAtlas` is
  forwarded, `AtlasFrame` passed up).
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
  inherits the token. Clipboard and drag and drop are not built yet; when
  they are, note that an elevated window cannot receive OLE drops from
  Explorer. Input goes through QEMU's USB devices, not the agent.
  Checked on "Windows 11" (2026-12-14): an elevated console and an elevated
  Notepad resized with `agent atlas --resize`; with `ElevateSession` = 0
  the same resize fails (`SetWindowPos failed`).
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
    opener, and something still held it (the old process or a handle of
    its own; not proven). The service now repeats that error every minute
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
  blank ones while Zen runs (docs/05 "Pointer") keeps the handles, so the
  kinds still match.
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


## Message catalogue (v1)

Direction: H→G host to guest, G→H guest to host. This table is the contract;
`proto/seemless.proto` implements it.

### Session and system

| Message | Dir | Purpose |
|---------|-----|---------|
| `Hello`, `Ping`, `Pong` | both | Handshake, liveness |
| `SessionState { logged_on, locked, user, secure_desktop }` | G→H | Host shows desktop mode when locked or on secure desktop |
| `SetHostInfo { displays[], scale, work_area, locale, keyboard_layout, timezone, appearance(dark/light) }` | H→G | Agent applies resolution/DPI/work area/theme |
| `TimeSync { unix_nanos }` | H→G | After start and resume |
| `Shutdown { mode: shutdown|restart|logoff|hibernate }` | H→G | Graceful power |
| `GuestInfo { os_build, driver_versions, agent_version, gpu_adapter }` | G→H | Diagnostics |
| `UpdateTools { iso_volume_label, version }` | H→G | Service installs from attached tools ISO |

**Built (WP4.4, capability `system.v1`, all in the service):**

- `SessionState`: the service polls the console session every 2 s
  (`WTSGetActiveConsoleSessionId` + `WTSQuerySessionInformationW
  (WTSSessionInfoEx)`: user name, lock flag) and sends it right after each
  host Hello and on every change. `secure_desktop` is not detected yet
  (always false). `logged_on` is true for any user, including OOBE's
  temporary `defaultuser0`; the host decides what counts as a desktop.
- `TimeSync`: range-checked (2020–2200), then `SetSystemTime` with
  SeSystemtimePrivilege. `Ack`, or `Error INTERNAL` if Windows refused.
- `Shutdown`: shutdown/restart via `InitiateSystemShutdownExW` (apps asked,
  not forced; planned reason), logoff via `WTSLogoffSession` on the console
  session; started 1 s after the `Ack`. `HIBERNATE` → `UNSUPPORTED` (S6b).
- `SetHostInfo`: bounds-checked, `Ack`ed and stored by the service, sent to
  the session agent (and replayed to each new one). The session agent
  applies only `appearance` so far: `AppsUseLightTheme` +
  `SystemUsesLightTheme` under `HKCU\…\Themes\Personalize`, then a
  `WM_SETTINGCHANGE "ImmersiveColorSet"` broadcast. Resolution follows the
  display path (docs/04); DPI, work area, locale, keyboard layout and time
  zone are not applied yet.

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
| `FullscreenState { id, exclusive }` | G→H | Game-mode trigger |

Window ids are agent-assigned `u64`s, not raw HWNDs (HWNDs get reused).

### Apps and shell

| Message | Dir | Purpose |
|---------|-----|---------|
| `ListApps → AppList { apps[{ app_key, name, exe, args, icon_id, source: start_menu|uwp|running }] }` | H→G | Installed programs for the Programs grid (agent 0.0.13, see "Session agent: programs"). `app_key` is the program's id in the shell's Apps folder, opaque to the host; `icon_id` works with `GetIcon` while this list is the agent's latest |
| `AppsChanged` | G→H | Start menu folders changed (install/uninstall) |
| `GetIcon { icon_id, size } → IconImage { icon_id, size, png }` (≤ 256), bulk transfer (512) | H→G | Icons at 32/64/256 inline on control (WP6.8: a host checks ≤ 512 KiB, PNG, ≤ 1024 px with ImageIO), 512 over bulk once it exists (until then `UNSUPPORTED`; other sizes and ids the agent never reported are `INVALID_ARGUMENT`). Agent 0.0.11 (WP6.8b): the shell's icon-only image, the package logo for packaged apps, as an unfiltered RGBA PNG (stored deflate, ~257 KiB at 256 px); the agent keeps the last 32. The per-app hosts ask through their relay for their own app's `icon_id` only (docs/05 "Per-app host processes") |
| `Launch { app_key | path, args, files[], verb } → Ack` | H→G | Start a program. Agent 0.0.13: `app_key` from its latest `AppList` only (else `INVALID_ARGUMENT`); `path` is refused (`INVALID_ARGUMENT`), and `args`, `files`, `verb` are `UNSUPPORTED` until document opening is designed. The window arrives in the window feed |
| `OpenOnHost { kind: url|path, value }` | G→H | Guest asks host to open a link/file with a Mac app (policy-checked) |
| `Notification { app_key, title, body, icon_id, tag }` | G→H | Toast forwarding |
| `TrayItems { items[] }`, `TrayInvoke { id, action }` | G→H / H→G | Notification-area icons surfaced in the Mac menu bar extra (M6) |
| `RunCommand { exe, args, elevated, capture_output }` | H→G | Diagnostics and scripted setup only; never exposed to untrusted input |

### Clipboard and drag and drop

| Message | Dir | Purpose |
|---------|-----|---------|
| `ClipboardOffer { serial, formats[] }` | both | Lazy: announce formats on change, do not send data |
| `ClipboardRequest { serial, format } → bulk transfer` | both | Fetch on paste (delayed rendering on Windows, promised data on macOS) |
| `DragEnter/Move/Leave/Drop { window_id, point, formats[] }` | H→G | Mac → Windows drag; agent runs an OLE drag source proxy |
| `DragStart { formats[], preview_icon }` … | G→H | Windows → Mac drag (M6, harder) |

Formats in v1: plain text (UTF-8 ↔ `CF_UNICODETEXT`), RTF, HTML, PNG image
(↔ `CF_DIBV5`), file lists (via the shared folder: files are staged in a
host temp directory that is visible to the guest, and vice versa).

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
/agent/         seemless-agent-svc.exe, seemless-agent.exe, install.cmd, uninstall.cmd, version.txt
/drivers/       only with build.sh --drivers <dir> (pnputil /add-driver /subdirs /install)
```

Not on it yet: `rules.toml` (Z2), redistributables (VC++, DirectX legacy,
WebView2: docs/10 Q7). Drivers stay opt-in until Q1/Q13 settle what may be
redistributed.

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
5. The new service sends `Hello`; the host reconnects until the Hello
   carries the new version (default 180 s), then unplugs the CD.

A driver update that needs a reboot is logged (pnputil exit 3010), not
forced. A quarantined VM with its agent connection off refuses updates.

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
