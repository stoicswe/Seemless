# Real input only: no macros, autoclickers or automated input

Owner requirement (2026-12-15, **non-optional**): input to a Seemless VM
comes only from real peripherals (wired or Bluetooth keyboards and mice).
Macros, autoclickers and automated input must not work. There is no user
setting to turn this off; test automation exists only in developer builds.

This note covers the design, the signals we measured, what is enforced,
and what cannot be enforced, said plainly.

## 1. Every way input reaches the guest

| # | Path | Before | Now |
|---|------|--------|-----|
| 1 | Desktop window (`DesktopWindow.swift`): NSEvents → QMP `input-send-event` | any NSEvent, synthetic or not | every mouse, key and scroll event passes `RealInputGate` (§2–3, §6) |
| 2 | Zen windows (`ZenWindow.swift`, single process and per-app hosts) → relay → QMP | any NSEvent | same gate; the gate runs in the process that receives the event (app or app host) |
| 3 | VM menu keys (Ctrl+Alt+Del and other `GuestKeyCombo`s) | any menu activation | only when the triggering event is physical (`RealInput.currentEventIsPhysical`) |
| 4 | QMP `input-send-event` / `send-key` / HMP `sendkey`, `mouse_move`, `mouse_button` on `qmp.sock` / `ctl.sock` / the old `input.sock` | **any same-user process could type into the VM** | QEMU patch 0006: refused on every monitor except Seemless's inherited `seemless-input` channel (§4) |
| 5 | QEMU `input-barrier` object (network KVM protocol) | could be added over QMP | refused by patch 0006 |
| 6 | QEMU's own Cocoa window (`--window`, `.cocoaWindow`) | no gate | compiled out of release builds (release maps it to the exported display) |
| 7 | Seemless's own automation: `--display-type`, `--display-keys`, `developer --zen-script`, bench typing, `vm run --firmware-setup` key presses | always present | compiled in only with `SEEMLESS_INPUT_AUTOMATION` (debug builds) (§5) |
| 8 | Boot keys: `--cd-prompt` (Space at "Press any key to boot from CD") | always present | **kept in release** (owner question O3), all other boot keys debug-only |
| 9 | Inside the guest: `SendInput`, `keybd_event`, `mouse_event`, AutoHotkey, macro tools, On-Screen Keyboard | passes | agent 0.0.19 low-level hooks drop events marked injected (§7) |
| 10 | Clipboard (paste into the guest) | — | not input; unchanged. Pasting text is not typing and does not run a macro |
| 11 | FineWine runner, `agent launch` | — | starts programs; sends no keys or clicks. Unchanged |
| 12 | `developer --minimize-test` | — | Dock window operations on Mac windows, not guest input. Unchanged |
| 13 | USB passthrough | does not exist | — (if it is ever added, a passed-through device bypasses the host gate; it would need its own review) |

## 2. Host: telling real events from synthetic ones (measured)

Measured on this Mac (macOS 27.3, MacBook Pro M5) with a probe app, while
the owner clicked and typed on the built-in keyboard and trackpad and a
LOFREE Bluetooth LE keyboard, and the probe posted events itself:

| Field (CGEvent) | Real device | `CGEventPost` / `CGEventCreate*` by a process |
|---|---|---|
| `eventSourceUnixProcessID` | 0 | the poster's pid |
| `eventSourceStateID` | 1 (`hidSystemState`) | 1 or 0 (combined/private) |
| field 87 (undocumented) | the **registry ID of the sending `IOHIDEventService`** (0x100000A33 built-in keyboard, 0x100016F3B BLE keyboard) | 0 |

Rule (`InputProvenance.check`): the NSEvent must have a CGEvent, pid 0,
state `hidSystemState` and a non-zero sender. Field 87 is undocumented: if
a future macOS stops filling it, **all input is rejected** (fail closed),
and `RealInputTests.liveRegistryClassifiesThisMacsKeyboard` and the
manual test (§10) show it at once.

`IOHIDManager` was evaluated as the alternative source: it would need
Input Monitoring permission for every user, would give us raw reports to
re-implement keyboard layouts and pointer acceleration, and still could
not tell a virtual HID device from a real one without the same registry
walk. The CGEvent sender ID gives the device for each event without that
permission, so IOHIDManager is not used.

Without Accessibility permission `CGEventPost` from another process was
silently dropped on this Mac; with it, the event arrives with the poster's
pid and sender 0, and is rejected.

## 3. Host: rejecting virtual HID devices

A macro tool can avoid `CGEventPost` by creating a virtual HID device
(DriverKit `IOUserHIDEventService`, `IOHIDUserDevice`): Karabiner-Elements,
Logitech G HUB / Options+, Razer Synapse, remote-control and VNC servers,
Universal Control. Its events have pid 0 and a sender ID, so the gate
walks the sender's IORegistry ancestry (`HIDDeviceClassifier`), by
structure, never by a product name list:

1. Any node with `HIDVirtualDevice = Yes` → reject.
2. A userland device (an `IOHIDResourceDeviceUserClient` in the ancestry,
   i.e. created with `IOHIDUserDevice`) → allowed **only** if its creator
   (`IOUserClientCreator` "pid N, name") is `/usr/libexec/BTLEServer` or
   `/usr/sbin/bluetoothd`, the creator's code passes `anchor apple`
   (SecCode), and the device's `Transport` starts with "Bluetooth".
   Measured: **real Bluetooth LE keyboards and mice are `IOHIDUserDevice`s
   made by BTLEServer**, so "reject every IOHIDUserDevice" would block them.
3. Otherwise an ancestor under `IOResources`/`IOUserResources` → reject
   (DriverKit and kext virtual devices hang there).
4. Otherwise there must be an `IOPlatformDevice` ancestor (the SoC's
   `arm-io`: built-in keyboard and trackpad over FIFO/SPI, USB over XHCI)
   → allowed. No hardware parent → reject.

Classification is cached per sender ID (registry IDs are not reused while
the system runs). Cost: one dictionary lookup per event after the first.

## 4. QMP: guest input only on Seemless's channel

Before this change any process of the same user could open `qmp.sock`,
`ctl.sock` or `input.sock` and type into the VM, bypassing every host
check. Now:

- **QEMU patch `patches/qemu/0006-guest-input-only-on-seemless-input-channel.patch`**
  (monitor and UI input only, no virtio-gpu code): `input-send-event`,
  `send-key` and HMP `sendkey`, `mouse_move`, `mouse_button` are accepted
  only when the current monitor's chardev is `seemless-input`; the
  `input-barrier` object is refused.
- QEMU gets `-chardev socket,id=seemless-input,fd=0 -mon
  chardev=seemless-input,mode=control`: stdin is one end of a socketpair
  that `VMProcess` holds. There is no path on disk and no way to open it
  from another process. `input.sock` is gone.
- `VMProcess.openGuestInput()` hands out in-process leases
  (`ZenQMPRelay.openPair()`); the relay passes only `input-send-event`.
  `VMManager.guestInput(name)` refuses VMs this app did not start
  (`notOwned`).
- Per-app host relay sockets accept only the pid the broker launched
  (`LOCAL_PEERPID` checked against `authorize(port, pid:)`).
- `VMProcess.inputLocked` checks at start that an ordinary monitor refuses
  input, and warns on stderr if the QEMU lacks the patch.
- `scripts/release/audit-bundle.sh` fails a release whose QEMU lacks the
  patch's message or whose executables contain the automation banner.

## 5. Seemless's own automation: developer builds only

The Swift define `SEEMLESS_INPUT_AUTOMATION` is set for the **debug
configuration only** (`kit/Package.swift`, `app/Package.swift`); it is a
build flag, not a setting or environment variable (D17). Without it:

- `--display-type`, `--display-keys` (app launch arguments) are refused with
  "… exists only in developer builds (Seemless accepts real keyboards and
  mice only)";
- `seemlessctl developer --zen-script` and `vm run --firmware-setup` are
  refused; a stored Zen test script is ignored;
- bench d3d12's guest typing throws (bench d3d12 `--target host` and
  bench zen work: neither types into the guest);
- `RealInputGate.allowOwnProcessEventsForTesting()` does not exist, so the
  gate can never pass Seemless's own synthetic events;
- QEMU's Cocoa window is not offered.

`InputAutomation.banner` says which kind a binary is; the audit checks it.

## 6. Firmware macros and hardware autoclickers

A macro stored in a keyboard's or mouse's firmware, or a USB/BLE device
that is a microcontroller pretending to be a keyboard ("Rubber Ducky"),
**is a real HID device**. Its reports are indistinguishable from a person's
at every layer we can see. This cannot be fully enforced.

Mitigation built (the **cadence guard**, `PressCadenceGuard`, on button
and key presses; releases always pass so nothing sticks):

- a run of 20 consecutive intervals for one button or key with standard
  deviation ≤ 4 ms → that control is blocked until it rests for 1 s;
- ≥ 30 presses of one control within 1 s → blocked the same way.

Humans: tapping-test studies give a per-interval SD of 10–40 ms; the test
`humanClickingPasses` (600 clicks, ±20 ms jitter) passes, and the
probability of a human run of 20 with SD ≤ 4 ms is negligible (χ² bound in
the code). Bluetooth quantises timestamps to its connection interval
(7.5–15 ms), which a clocked clicker cannot hide behind; the test
`bluetoothQuantisedClickerIsDropped` covers it. Key auto-repeat is not
counted (repeats are not presses).

What defeats it: a firmware macro with random jitter > 4 ms, or below
30/s. That is the honest limit. Other mitigations, with their cost, are
owner question O2.

## 7. Guest: injected input (agent 0.0.19)

The session agent installs `WH_KEYBOARD_LL` and `WH_MOUSE_LL` hooks
(`session/src/win_input_guard.rs`, decision in `input_guard.rs`, tested on
the Mac) and drops every event with `LLKHF_INJECTED` /
`LLMHF_INJECTED` (or the lower-IL variants): `SendInput`, `keybd_event`,
`mouse_event`, AutoHotkey, guest autoclickers, the On-Screen Keyboard.
QEMU's USB keyboard and tablet reach Windows through the HID class driver
and are not marked injected (checked on wp42, §9).

The agent's own empty mouse event for foreground rights (WP5.3
`InputGrant`) carries a per-run random secret in `dwExtraInfo`; only a
button-less, wheel-less `WM_MOUSEMOVE` with that secret passes.

The hook thread is time-critical, reinstalls both hooks every 30 s (new
before old, so there is no gap) because Windows removes a hook that timed
out repeatedly, and logs once per 30 s how many injected events it dropped
(`agent.log`: "real input: dropped N injected key event(s) …").

Limits:

- A **kernel driver** in the guest (e.g. Interception, vJoy-style
  keyboard filters) injects below the hook without the flag. The guest's
  user is an administrator and can install one. Not enforceable from
  user mode.
- A program that reads the agent's memory can learn the secret; it gains
  one empty mouse move.
- Hooks are per desktop session: the secure desktop (UAC prompt,
  Ctrl+Alt+Del screen, logon screen) is not hooked; the agent cannot run
  there. Injection into the secure desktop needs SYSTEM anyway.
- UIPI: the agent runs elevated (D16), so its hook sees input to elevated
  and unelevated windows alike. If `ElevateSession`=0, injection from an
  elevated process into elevated windows is still seen by a low-level
  hook (low-level hooks are global), so this holds either way.
- An administrator in the guest can stop or replace the agent. Seemless
  shows the agent version; it does not attest it.

## 8. Accessibility and remote tools that stop working

These post synthetic events or use virtual HID devices, so they are
blocked in the VM (they keep working everywhere else on the Mac):

- Voice Control, Switch Control, Accessibility Keyboard / Keyboard Viewer
  typing, Dwell (Pointer Control), head pointer;
- Universal Control and Sidecar input, iPhone Mirroring;
- Screen Sharing / ARD, VNC, TeamViewer, AnyDesk, Parsec, Jump Desktop;
- Karabiner-Elements remapping, Logitech Options+/G HUB and Razer Synapse
  remapping and macros, BetterTouchTool, Keyboard Maestro, Hammerspoon;
- in the guest: On-Screen Keyboard, Narrator's typing, Windows voice
  access, AutoHotkey remaps.

Owner question O1 below.

## 9. Verification

- `swift test --package-path kit --filter RealInputTests`: 17 tests pass
  (fixtures are the registry ancestries measured on this Mac, including a
  live classification of this Mac's keyboard).
- `VMProcessIntegrationTests.guestInputOnlyOnTheOwnersChannel`: boots QEMU
  to firmware; the lease takes `input-send-event` and refuses everything
  else; with the patched QEMU (`build/realinput/prefix`) `ctl.sock` refuses
  `input-send-event`, `send-key`, HMP `sendkey`/`mouse_move` and
  `object-add input-barrier`. Passes against both the patched and the
  current shared QEMU (where only the lease part applies).
- `cargo test -p session input_guard`: 5 tests pass.
- wp42 (`build/wp42/root`, agent 0.0.19, patched QEMU):
  - developer app `--display-type` typed into Notepad through the gate
    allowance and QEMU's USB keyboard: text appeared (screendump) → QEMU
    device input is **not** flagged injected;
  - a guest PowerShell sent `WScript.Shell.SendKeys` and raw `SendInput`
    keys and a click into Notepad: nothing appeared, `agent.log`:
    "real input: dropped 22 injected key event(s) and 2 injected mouse
    event(s)";
  - the owner typed and clicked with the real keyboard and trackpad in
    the desktop window (text appeared, screendump) and in Zen with
    per-app hosts (owner confirmed).
- Release builds of the app and `seemlessctl` contain no automation
  strings; release `seemlessctl` refuses `--zen-script` and
  `--firmware-setup`.

Not verified: a Bluetooth Classic (non-LE) mouse or keyboard (expected to
come from bluetoothd and pass rule 2); a USB mouse on this exact path
(USB ancestry was measured, events not); Karabiner or G HUB installed (the
rule is from their documented DriverKit structure, not a live test); a
release bundle with the patched QEMU (needs the shared stack rebuilt,
`scripts/build-deps.sh --force qemu`).

Performance: the host change is a cached dictionary lookup per input event
and nothing on the frame path, so no `bench zen` run was made; the guest
hook is two flag tests per event.

## 10. Manual test script for the owner

With a release or developer build of Seemless and a VM with agent 0.0.19:

1. **Real mouse and keyboard work.** Open the VM's desktop window, open
   Notepad, type a sentence and click around with the trackpad, a USB
   mouse and a Bluetooth keyboard or mouse. Everything should arrive. Do
   the same in Zen.
2. **A CGEvent tool is blocked.** Give Terminal Accessibility permission,
   click into Notepad in the VM, then in Terminal run (it types 20 x characters after
   3 s, as any macro or autoclicker tool posting CGEvents would):
   `sleep 3; for i in $(seq 20); do osascript -e 'tell application "System Events" to keystroke "x"'; done`
   No `x` should appear in Notepad (`log show --last 2m --predicate
   'subsystem == "app.seemless" AND category == "real-input"'` shows the
   rejections). Remove the permission afterwards.
3. **A guest AutoHotkey script is blocked.** In the guest, run an
   AutoHotkey v2 script `F8::{ Loop 20 { Send "x" ; Click ; Sleep 50 } }`,
   focus Notepad and press F8 on the real keyboard: F8 arrives, no `x`s or
   clicks happen, and `%LOCALAPPDATA%\Seemless\logs\agent.log` shows
   "real input: dropped …" within 30 s.
4. **A hardware autoclicker is blocked** (if you have a mouse with a
   macro button or a turbo key): run a fixed-rate click macro in Notepad
   or a click-counter page: after about 20 clicks they stop arriving until
   you let go for a second.

## 11. Owner questions

- **O1 Accessibility.** Voice Control, Switch Control, Keyboard Viewer,
  Universal Control, Sidecar and remote-desktop tools no longer reach VMs
  (§8). Options: (a) leave it blocked (*recommended*, the requirement says
  real peripherals only, and any exception is exactly the path an
  autoclicker would use: these tools post ordinary synthetic events);
  (b) allow Apple-signed accessibility processes by pid (an autoclicker
  can drive Voice Control's "click" commands and AppleScript can drive
  Keyboard Viewer, so this reopens the hole). Docs/05 states the
  limitation.
- **O2 Firmware macros.** The cadence guard (§6) stops fixed-rate
  autoclickers and anything above 30 presses/s per control. Further
  options: (a) keep it as is (*recommended*); (b) tighten (run 12, SD 6 ms)
  to catch slightly jittered macros, at a measurable false-positive rate
  for fast steady human tapping (rhythm games); (c) block by vendor/product
  ID of known macro-capable devices: a maintenance burden, blocks
  ordinary gaming mice from Logitech/Razer/Corsair even with macros off,
  and is defeated by any generic microcontroller; (d) require a USB or
  Bluetooth device to have been seen on the Mac's setup screen: impossible
  for us. None of these can stop a jittered firmware macro.
- **O3 Boot-from-CD key.** Release builds still press Space at "Press any
  key to boot from CD" for 40 s when Seemless itself attached install
  media (first install, tools). It is pre-OS, before any user program can
  run, and the user can't easily do it themselves at that moment. Keep it
  (*recommended*) or require the user to press a key?
- **Built-in keyboard and trackpad** count as real peripherals (they are).
  Confirm.
- **Input goes only to VMs this app started.** A VM started by
  `seemlessctl vm run` gets no keyboard or mouse from the app (it can
  still be shown). Confirm that's acceptable, or the app should restart
  such a VM itself.
