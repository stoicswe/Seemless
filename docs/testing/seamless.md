# Zen mode test list and results

The test list docs/05 asks for, with results. Each round records what ran,
on what, and what was **not** verified (no UI automation here: pointer,
clicks and keys need a person, see "Manual checks").

## How to run a round

No Windows agent exists yet (WP4.2), so the window list comes from
`seemlessctl mock-agent`. With `"windowManager"` in the script, the mock
answers `HitTest`, `SetWindowRect` and `WindowCommand` like Windows would
(`SimulatedWindowManager`). Pixels are the real guest's.

```bash
kit/.build/debug/seemlessctl vm run --root build/s3/root --name fw --export-display &
kit/.build/debug/seemlessctl mock-agent --socket /tmp/zt/agent.sock --script /tmp/zt/t1.json &
kit/.build/debug/seemlessctl developer --root build/s3/root --agent-socket /tmp/zt/agent.sock --zen-stats on
build/app/Seemless.app/Contents/MacOS/Seemless --root $PWD/build/s3/root --open zen:fw
```

**Settings, not environment variables (docs/01 D17, 2026-12-14).** Zen
reads two files when it starts; nothing comes from the environment:

| Setting | Where (app) | `seemlessctl` | Replaces |
|---|---|---|---|
| Per-app hosts (per VM) | VM ▸ Show Programs as Separate Mac Apps | `zen --app-hosts on\|off` | `SEEMLESS_ZEN_HOSTS` |
| Per-window capture, tier 1 atlas (per VM) | VM ▸ Use Per-Window Capture in Zen | `zen --atlas on\|off` | `SEEMLESS_ZEN_ATLAS=0` |
| Points per guest pixel (per VM) | Display ▸ Scaling (standard 1, Retina 1/backing scale) | `zen --scaling standard\|retina` | `SEEMLESS_ZEN_SCALE` |
| Zen diagnostics log | Settings ▸ Developer | `developer --zen-stats on\|off` | `SEEMLESS_ZEN_STATS=1` |
| Mock-agent socket | Settings ▸ Developer | `developer --agent-socket <path>` / `--clear-agent-socket` | `SEEMLESS_ZEN_AGENT` |
| Test script (single-process Zen) | Settings ▸ Developer | `developer --zen-script '<steps>'` / `--clear-zen-script` | `SEEMLESS_ZEN_SCRIPT` |
| Host minimise test | Settings ▸ Developer | `developer --minimize-test <s>` / `--clear-minimize-test` | `SEEMLESS_APPHOST_MINIMIZE_TEST` |

Per-VM values live in `vms/<name>/display.json`, developer ones in
`<root>/developer.json` (all take `--root`). The rounds below ran with the
old variables; use the column on the right to repeat them. Clear developer
settings after a round so the next normal start is not affected.

- **Seeing windows:** `CGWindowListCopyWindowInfo` (owner "Seemless") for
  frames and titles, and `screencapture -x -o -l <id>` for pixels. Compare
  with `seemlessctl screenshot`.
- **Zen diagnostics (`developer --zen-stats on`):** every 10 s the app logs hit tests,
  `SetWindowRect`s, frames and windows so far. It also logs the guest pixel
  of every mouse-down.
- **Echo check:** the mock logs every host request (`← setWindowRect`,
  `← windowCommand`). A guest-driven change must produce none.
- **Guest display size change on firmware:** `display size` is ignored by
  the UEFI shell. `exit` in the shell opens the setup UI at 640×480, and
  Continue goes back to 800×600: two real `SURFACES` generations.

## Round 1 — 2026-11-24, firmware VM `fw` + mock agent

Mac: built-in Retina display (1512×982 pt, Dock on the left). Guest scanout
800×600, 2D (firmware).

### 1. Window set

| Check | Result |
|-------|--------|
| Several windows, overlapping (B over A) | **Pass.** Mac z-order follows the snapshot (back to front) |
| Dialog with an owner | **Fixed.** It was a plain window, so clicking the owner covered it. Now a child window of its owner (docs/05). Moving the owner from the guest leaves the dialog where Windows has it |
| Transients (menu, tooltip) | **Pass.** Not mirrored |
| Partly off the display (right/bottom, left) | **Pass** for the crop: only the visible part shows. **Fixed:** dragging it on the Mac sent the clipped rectangle, so the guest window would shrink to what was visible. The model now keeps the full rectangle (`fullRect`); since round 2 moves are not sent at all, and a resize changes the full rectangle's size |
| Fully off the display | **Pass.** Not mirrored |
| Minimised when Zen starts | **Fixed.** It got no Mac window, so it could not be restored from the Dock. Now it is created minimised (in the Dock) |

### 2. Window life (simulated window manager, guest-driven)

| Check | Result |
|-------|--------|
| Guest move, minimise to Dock, restore, maximise, restore, `windowRemoved` | **Pass.** No host requests in the mock log (no echoes) |
| Owner moved by the guest, dialog stays | **Pass** (after the child-window fix) |
| Mac-side drag, edge resize, Cmd-W, Cmd-M, Dock restore | Manual: see "Manual checks" |

### 3. Agent problems

| Check | Result |
|-------|--------|
| Agent restart (`hello`) then a new snapshot | **Pass.** Removed window closed, kept window moved, new one added, same Mac window kept for the survivor |
| Agent silent (`pings: false`) | **Fixed.** The windows stayed up, frozen, forever. Now Zen ends after the 3 missed heartbeats (≈3 s) with an alert "The Windows agent stopped responding." (docs/05 "Agent lost"; there is no Desktop mode window yet to fall back to) |
| Agent disconnects | **Pass.** Windows close |
| Agent with no `HitTest` | Logic unchanged (UNSUPPORTED turns hit testing off). Clicks by hand: manual |
| VM stopped while in Zen | **Fixed, two bugs.** (a) Zen held `ctl.sock`, QEMU's only "other controller" monitor, so `seemlessctl vm stop` (and the app's `VMRemote`) got "Connection refused" for as long as Zen ran. Zen now has its own monitor, `input.sock` (docs/02). (b) After QEMU exited, the Zen windows stayed up frozen. Zen now ends when QMP closes, with no alert |
| Exit Zen and re-enter | **Fixed by reading:** the old session's end handler cleared the dictionary entry after a quick re-enter, leaking the new session's windows. It now checks identity. A second Enter while connecting is ignored. By hand: manual |
| Leaks / crashes | None seen: no crash reports; window lists empty after each end |

### 4. Guest display size changes

| Check | Result |
|-------|--------|
| 800×600 → 640×480 → 800×600 | **Fixed.** Geometry was fixed at start. Now the session polls the scanout size (250 ms) and re-clips every window. At 640×480 a window at x=650 disappeared and one at (−100, 400) was clipped to 150×80; both came back at 800×600. Crop at 640×480 matched the screenshot |
| Texture cache | **Fixed.** Textures of an old surface ring stayed cached (up to 9 surfaces). The cache is now keyed by the ring's generation |

### 5. Scale, Retina, edges

| Check | Result |
|-------|--------|
| `SEEMLESS_ZEN_SCALE=0.5` | **Pass.** A 300×200 guest window is 150×100 pt = 300×200 backing pixels, crisp |
| Scale 1 | **Pass.** Same size in points as guest pixels (upscaled 2×) |
| Window at guest y=0 | **Pass.** Its top is at the menu bar's bottom edge |
| Screen changes | **Changed:** the mapping now follows the primary screen's usable area (it used `NSScreen.main`, which follows the key window) and is redone when screens change. Side effect seen: when the Dock resizes, every window shifts by its change (1 pt) |

### 6. Performance

| Check | Before | After |
|-------|--------|-------|
| App CPU, idle, 0 / 1 / 10 Zen windows | 0.8% / 5.8% / 16.1% | 1.5% / 3.3% / 5.9% |
| Cause | A 120 Hz `CADisplayLink` per window, and one Metal command buffer per window per frame | One frame-driven loop per session (`DisplayClient.nextFrame`), skipping covered and minimised windows, and one command buffer for all windows per frame |

- **Frame rate:** the idle firmware screen still delivers **30 frames/s**
  (`ui/seemless` sends every refresh, changed or not). If the backend sent
  only changed frames, idle cost would be ≈0. Reported to the main session;
  the QEMU patch is not this round's to change.
- **Hover `HitTest` rate:** was one request per mouse-moved event with a
  reply (the owner's session measured ~1,500 a minute).
  - Now paced by `HoverHitTestThrottle`, which has tests: nothing within 3 px
    of the cached answer, one in flight, at most 10 a second while moving,
    and one trailing request where the pointer rests.
  - The cache is dropped when the window's rectangle changes or the agent
    restarts.
  - Rate by hand: manual.
- **`SetWindowRect` during a drag:** was debounced at 120 ms plus one at the
  end. Since round 2 a move sends nothing (Mac-only moves), and a live
  resize sends about 20 a second (`LiveResizePacer`, tested); the owner's
  resize of Notepad sent ~60.

### 7. Input

| Check | Result |
|-------|--------|
| Caps Lock | **Fixed by reading:** the Mac reports a lock state. Caps went down on "on" and up on "off", so the guest toggled once per two presses. Each change is now a full press |
| Left/right modifiers | **Fixed by reading:** releasing right Shift while left Shift was held sent another key-down. Now uses the device flags |
| Modifiers after focus loss | **Fixed by reading:** keys were released only when the view resigned first responder, which does not happen when another window or app becomes key. Now released on `windowDidResignKey` and app deactivation, through the same ordered queue as key-downs (a release could overtake a queued key-down before) |
| Trackpad scrolling | **Fixed by reading:** each precise scroll event was a full wheel click (dozens per gesture). Now accumulated (24 pt per click), mouse wheels by line, with horizontal scrolling (`wheel-left`/`wheel-right`) |
| Typing, click position, modifiers by hand | Manual |

### Manual checks

Done in round 2 on a real Windows VM instead (below).

## Round 2 — 2026-11-24, fresh Windows VM `zen1` + Notepad, with the owner

- **VM:** `zen1`, a Lean image built for this test (`image build --drivers
  build/s3/drivers`, `FIRSTBOOT_OK` in 7 min, snapshot `installed` before
  first start). It has the 3D driver (Metal scanout).
- **Licence:** the owner accepted Microsoft's licence page by clicking
  through a full-screen Zen window (a mock window covering the whole guest
  display). That was the first real click test: the click landed on Accept.
- **Network:** for the helper, the guest got a network driver. UTM's guest
  tools ISO was hot-plugged as a USB CD over QMP (`drive_add` + `device_add
  usb-storage`) and `NetKVM\w11\ARM64` installed with `pnputil`.
- **Windows:** at first the rectangle came from a mock script measured off a
  screenshot. Then it came from the stand-in helper
  (`proto/mock/zen-guest-helper.ps1` + `proto/mock/notepad-live.json`):
  Notepad's real frame, state and title.

| Check | Result |
|-------|--------|
| Crop is exactly Notepad | **Pass** (screenshot of the Zen window; rounded corners hide Windows' own) |
| Typing into Notepad | **Pass** (owner): the text appeared, and the helper reported the new title |
| Clicks land on the right pixel | **Pass**: the stats log's guest point for the owner's click was on the licence page's Accept button |
| Windows pointer | **Bug → fixed in the guest.** `viogpu3d` v0.6 draws a software cursor into the scanout (no CURSOR events), so it showed in the crop. Blank system cursors while Zen runs (helper; the agent in Z3); verified by pixels under the pointer position |
| Dragging the title bar | **Owner: wrong.** It moved Notepad inside Windows (no agent, so the click went to the guest), and the crop showed the old place. **Changed design:** moves are Mac-only, with the input offset; a standard-caption stand-in for `HitTest`. The owner then dragged it as intended |
| Resizing | **Owner: wrong**, it stretched. **Changed:** live resize, with the guest following at ~20 requests a second and the crop drawn 1:1. Owner: works |
| Resized taller than the guest's work area | **Owner: the taskbar showed.** The guest display was 1024×768. **Fixed:** the requested rectangle is kept in the work area (display minus a 48 px taskbar until the agent reports it), and the Mac window's maximum size is the work area. The guest display was set to 1504×944 (`display size`, accepted by Windows) |
| Another guest window on top of Notepad | Showed in the crop (twice: PowerShell consoles). Tier 2's known limit; the helper now keeps its windows on top and minimises its own console. The real fix is `PointerFocus` raising (Z3) and the atlas (Z4) |
| Zen start on a still screen | **Fixed:** it waited for a new frame (6-15 s on a still desktop). It now uses the display size QEMU announces on connect |
| Caps Lock, modifiers after focus loss | Not reported by the owner in this round |

## Round 3 — 2026-11-24, `fw` + mock agent: Zen → desktop on last window

The owner's requirement: when the last Windows app window closes, Zen ends and
the full desktop window opens. The mock script snapshots one window, then
minimises and restores it. It removes it and adds another 100 ms later (a
splash screen swap), then removes that one. The app's on-screen windows were
polled every 50 ms.

| Check | Result |
|-------|--------|
| Minimised only (in the Dock) | **Pass.** Zen stayed; the window came back on restore |
| Splash swap (remove, add 100 ms later) | **Pass.** Zen stayed; the new window opened |
| Last window removed | **Pass.** The Zen window closed, and 0.4 s later the desktop window `fw` (800×600 content) opened with the live screen (window screenshot seen). No alert. The mock agent saw the host disconnect, and QEMU had one `input.sock` client (the desktop window's) |
| Zen started with no windows; agent restart | Unit tests only (`ZenLastWindowWatchTests`) |

## Per-app hosts (WP6.8) — 2026-12-13, throwaway firmware VM `fw` + mock agent

Setup: `seemlessctl vm create --name fw --root <tmp>` (4 GiB, no network),
`vm run --export-display`; `seemlessctl mock-agent --socket /tmp/slw68.sock
--script <two-apps.json>` with Notepad
(`c:\windows\system32\notepad.exe`, icon 11) and Explorer
(`c:\windows\explorer.exe`, icon 22), a simulated window manager, a
scripted `getIcon` reply (64 × 64 PNG as `IconImage`), and a guest-side
minimise/restore of Explorer at 15 s / 20 s. App (per-app hosts were the default during this run; add
`SEEMLESS_ZEN_HOSTS=1` now): `SEEMLESS_ROOT=<tmp>
SEEMLESS_OPEN=zen:fw SEEMLESS_ZEN_AGENT=/tmp/slw68.sock
SEEMLESS_APPHOST_MINIMIZE_TEST=6` (each host Dock-minimises its first window
at 6 s and restores it at 12 s). Checked with `lsappinfo list` and a
`CGWindowListCopyWindowInfo` sampler (window owner, size, on screen).

**Proposed acceptance:** two Windows programs appear as two separate Cmd-Tab
entries named after their `.exe`, each with its own Dock tile. Minimise and
restore work from both sides.

| Check | Result |
|-------|--------|
| One process per program | ✅ `lsappinfo`: `"explorer.exe"` bundleID `app.seemless.host.07f7ab47.4cee57f2a02b5c67`, `"notepad.exe"` `app.seemless.host.07f7ab47.c57b7b10de62e0a6`, both `type="Foreground"` (Dock tile + Cmd-Tab entry), executables `…/app-hosts/fw/<hash>/<name>.exe.app/Contents/MacOS/SeemlessAppHost` |
| Windows owned by their program's process | ✅ CGWindowList: `notepad.exe:520x300:on`, `explorer.exe:200x400:on` (Explorer cropped to the 800-px firmware display) |
| Mac-side minimise / restore | ✅ t=6–9 s both windows shrink and go off screen (Dock); the agent got 2 × `windowCommand` (minimise). t=12–15 s both come back; 2 × `windowCommand` (restore) |
| Guest-side minimise / restore | ✅ t=17–18 s Explorer's window goes to its own Dock tile, Notepad's stays; t=22–23 s it comes back |
| Icon | ✅ each host sent `getIcon` through its relay, got `IconImage`, and saved `AppIcon.icns` (512 px) beside its bundle. The bundle is valid on disk after ad-hoc signing (`codesign --verify`). The real agent does not answer `GetIcon` yet, so with Windows the tile is the placeholder |
| Relayed requests | ✅ `activate`/`deactivate` (WP5.3 code running inside the hosts), `hitTest`, `windowCommand`, `getIcon` reached the mock |
| Program opens while Zen runs | ✅ `windowAdded` of `mspaint.exe` at 4 s → `mspaint.exe` host launched about 1 s later |
| Program closes | ✅ `windowRemoved` of Notepad's only window at 8 s → `notepad.exe` gone from `lsappinfo` 2 s later |
| Host crash | ✅ `kill -9` of the `mspaint.exe` host → relaunched 1.2 s later (log: `exited`, then `launched … pid 61657`) |
| Main app killed | ✅ both hosts gone within 2 s (parent watch) |
| Agent lost (mock killed) | ✅ both hosts gone within 3 s; the main app stays |
| VM stopped (`vm stop`) | ✅ host gone within 4 s; the main app stays |

**Not verified:** pixels (no Screen Recording permission in this session).
Cmd-Tab and the Dock were not looked at: `type="Foreground"` is what puts a
process in both, but nobody saw the tiles. Not checked: which app is
frontmost after a launch (`activates`), Dock-tile click with all windows
minimised (`applicationShouldHandleReopen`), the host menus, Quit from a
host, and a real Windows VM.

## Per-app hosts on a real VM (WP6.8) — 2026-12-14, 'Windows 11', agent 0.0.10

After WP5.4. Notepad (7 windows, restored session) and Explorer open in the
guest. `SEEMLESS_ROOT=$PWD/build/p2/root SEEMLESS_OPEN="zen:Windows 11"
SEEMLESS_ZEN_HOSTS=1 SEEMLESS_APPHOST_MINIMIZE_TEST=12`. Window owners
sampled with CGWindowList each second; guest keys sent over QMP `ctl.sock`.

| Step | Result |
|---|---|
| Hosts start | ✅ two hosts 8 s after launch; atlas lease held by the main app |
| `lsappinfo` | ✅ `"notepad.exe"` and `"explorer.exe"`, both `type="Foreground"`, bundle ids `app.seemless.host.254d3817.<key>` |
| Window ownership | ✅ 7 Notepad windows in the notepad.exe host, Explorer's in the explorer.exe host |
| Mac-side Dock minimise + restore (test switch) | ✅ each host's first window went to the Dock and came back |
| Guest-side Win+Down on Explorer | ✅ only Explorer's Mac window went to the Dock |
| Guest-side Alt+Tab back to Explorer | ✅ its Mac window came back |
| Alt+F4 on Explorer | ✅ explorer.exe host quit ~3 s later; notepad.exe host stayed |
| Quit Seemless | ✅ both hosts gone at once |
| Default path (no switch), Explorer reopened | ✅ all 8 Zen windows owned by Seemless, no hosts |
| Clicks / typing through a host | not tried: synthetic CGEvents need a permission this Mac lacks |
| Cmd-Tab and Dock looked at | not seen (no Screen Recording); evidence is `lsappinfo` |

Before this run the VM's agent had stopped answering after about 6.5 h idle
(screen black, no Hello). Windows shut down cleanly on request and the
agent answered after the reboot. Not a WP6.8 issue; cause not looked at.

## Icons and names (WP6.8b) — 2026-12-14, 'Windows 11', agent 0.0.11

Agent 0.0.11 installed with `tools update` (0.0.10 → 0.0.11). Notepad
(7 windows), Explorer, Calculator (Store app) and a Windows Terminal console
open. `seemlessctl agent icon --id N --out x.png` fetches one window's
program icon and checks it as hosts do.

| Step | Result |
|---|---|
| App keys (`agent windows`) | ✅ `notepad.exe`, `explorer.exe`, `calculatorapp.exe` (not `applicationframehost.exe`), `windowsterminal.exe` |
| `agent icon` for each | ✅ 256×256 RGBA PNG, 262 488 bytes, accepted by `AppHostIcon` |
| Icons looked at (PNG read back) | ✅ Notepad's notepad, Explorer's folder; Calculator first showed the generic app icon (`CalculatorApp.exe` has none), then its package logo once the agent asked `shell:AppsFolder\<AUMID>` first |
| Zen, default (hosts), Seemless launched | ✅ four hosts in 4 s: `lsappinfo` shows `"calculatorapp.exe"`, `"notepad.exe"`, `"windowsterminal.exe"`, `"explorer.exe"` |
| Bundle icons | ✅ each running program's `AppIcon.icns` (cache and bundle identical) rendered: Notepad, folder, calculator, Terminal. Old placeholder bundles (Notepad, Explorer from WP6.8) were upgraded by the broker's prefetch. `s5windows.exe` (not running) keeps its placeholder |
| Signatures | ✅ `codesign --verify` valid for Notepad, Terminal and the old bundles. For the Explorer and Calculator bundles it says "No such process" in place, even after the hosts quit; a `ditto` copy of the same bundle is "valid on disk" and "satisfies its Designated Requirement", and macOS launched both |
| Quit Seemless | ✅ all hosts gone |
| Dock / Cmd-Tab looked at | not seen (no Screen Recording); evidence is `lsappinfo` and the bundle icons |

## Round 4 (WP5.3) — 2026-12-13, wp42 + real agent: focus and input

Setup: `wp42` (`build/wp42/root`, no 3D driver) running with
`--export-display`, guest tools 0.0.7 → 0.0.8. Two overlapping programs: Notepad
(790×547 at 5,0) under File Explorer (784×543 at 8,1). Explorer covers
Notepad almost entirely, so every click on Notepad's Mac window is a
wrong-window click unless the activation works. Before each run, Notepad was
cleared (`agent activate` + Ctrl+A, Delete over QMP) and Explorer was put in
front with `agent activate`.

**Test script** (single-process Zen; the test script is read only on that
path, so per-app hosts off. Run with the old `SEEMLESS_ZEN_*` variables;
today:)

```bash
seemlessctl zen --root build/wp42/root --name wp42 --app-hosts off
seemlessctl developer --root build/wp42/root --zen-stats on \
  --zen-script 'click:Notepad@300,300;wait:2500;type:zen one;wait:2500;click:File Explorer@532,113;wait:2500;click:File Explorer@700,450;wait:2500;click:Notepad@300,300;wait:2500;type: two;wait:2500'
build/app/Seemless.app/Contents/MacOS/Seemless --root $PWD/build/wp42/root --open zen:wp42
```

`click:<title>@x,y` sends a synthetic left mouse down/up to that Zen window
at a guest point relative to the window's top-left. `type:` sends key
events to the key window. A `seemlessctl screenshot` of the guest was taken
1.5 s after each click or type step.

| Step | Expected | Run 6 | Run 7 |
|------|----------|-------|-------|
| 1. Click Notepad (guest 305,300, under Explorer) | Notepad in front with the caret; Explorer gets no click | ✅ | ✅ |
| 2. Type "zen one" | Text in Notepad | ✅ | ✅ |
| 3. Click Explorer's View button (540,114) | Explorer in front, View menu open | ✅ menu open | ✅ menu open |
| 4. Click Explorer blank area (708,451) | Menu closes; Explorer stays | ✅ | ✅ |
| 5. Click Notepad again | Notepad in front, text intact, no Explorer tile selected | ✅ | ✅ |
| 6. Type " two" | "zen one two" in Notepad, no extra activation needed | ✅ | ✅ |

Run 6 log (host, `SEEMLESS_ZEN_STATS=1`):

```
19:46:47.830 mouse-down at guest (305, 300) on window 1: passThrough (no hover hit test yet)
19:46:47.867 Activate 1 → activated
19:46:53.416 mouse-down at guest (540, 114) on window 2: passThrough (no hover hit test yet)
19:46:53.457 Activate 2 → activated
19:46:56.069 mouse-down at guest (708, 451) on window 2: passThrough (no hover hit test yet)
19:46:58.703 mouse-down at guest (305, 300) on window 1: passThrough (no hover hit test yet)
19:46:58.736 Activate 1 → activated
19:47:04.119 script done
```

**How it got there (failures on the way):**

- Runs 1–2: polluted by real mouse-downs on the Zen windows from outside
  this test (the log showed clicks the script did not send). Discarded.
- Run 3 (agent: `SetForegroundWindow` steps, answer as soon as
  `GetForegroundWindow` agreed): step 1 failed. "Activate 2 → activated",
  but the click opened Explorer's Documents tile. Windows switches the
  foreground at once and raises and activates the window later.
- Run 4 (also waits until no other window is above it in `EnumWindows`):
  clicks reached the right window, but step 3's View menu didn't open.
  The click arrived before Explorer's thread had processed the
  activation, and the activation closed the menu again.
- Run 5 (also waits for `GetGUIThreadInfo(..).hwndActive`): View menu
  still closed, and step 5 hit Explorer's Documents tile again.
  Reproduced without the Mac app: `agent activate --id <Notepad>` then
  an immediate QMP click at (305,300), alternating with Explorer:
  - 3 of 8 clicks landed in Explorer.
  - With a 20 ms wait after "activated": 0 of 5 (20 ms), 0 of 5 (40 ms),
    0 of 3 (100 ms), 0 of 3 (300 ms).

  Windows hit-tests the pointer against the frame DWM last composed, so
  for about a frame the old z-order still gets the click.
- Fix (tools 0.0.8): after those checks the agent calls `DwmFlush()`
  (returns after the next present) before it answers `Activated`. Same
  repro: 10 of 10 clicks reached Notepad, with activation taking 30–48 ms
  (the first one 99 ms). The View menu opened on a click straight after
  activating Explorer (screenshot). Runs 6 and 7 above.

**Other WP5.3 checks on wp42** (`seemlessctl agent …`, QMP pointer moves):

- `agent activate --id <Notepad>` under the active Explorer → "activated 2 in
  73 ms". Screenshot: Notepad in front and active.
- `agent deactivate` → "deactivated", then `agent windows --follow` printed
  "foreground: none of ours". Screenshot: Notepad drawn inactive (grey
  caption buttons, no caret, taskbar button not highlighted).
- Cursor shapes from `agent windows --follow` while moving the guest pointer:
  `ibeam` over Notepad's text, `sizeNs` on the top edge, `sizeWe` on the
  left edge, `hidden` while typing.

**Not verified:**

- The Mac side with real clicks. The script sends synthetic `NSEvent`s
  through `NSWindow.sendEvent`, and Claude read guest screenshots: Mac
  window pixels and the Mac cursor were not seen (no Screen Recording here).
- NSCursor changes were not seen.
- A refused activation (foreground lock wins every step) never happened on
  wp42; it is unit-tested only.
- Per-app hosts (WP6.8) relay `Activate`/`Deactivate`, but the script
  only runs on the single-process path.

## Known gaps (not bugs in Z1)

- Windows windows that overlap the mirrored one in the guest show in its
  crop (tier 2) until it is clicked. Clicks reach the clicked window since
  WP5.3 (round 4); the bleed itself needs the atlas (Z4, WP5.4).
- The work area is assumed (48 px taskbar at the bottom, 100%) until the
  agent reports it.

- Cmd is sent as the Windows key. Cmd-Tab away sends Win down, then Win up
  on focus loss, which can open Start. Fixed by the Cmd→Ctrl mapping (docs/07).
- No `SetHostInfo.work_area` is sent, so Windows' maximise does not match
  the Mac's usable area yet.
- The crop is tier 2: overlapping guest windows bleed into each other (Z4).

## Round 5 (WP5.4) — 2026-12-13, VM "Windows 11" (`build/p2/root`) + agent 0.0.9: tier 1 atlas

Setup: agent installed on a VM that had none, through the SLRUN launcher
(`spikes/S5-atlas/out/s5install.exe` runs `agent\install.cmd` from a USB
disk with the agent folder, attached with `vm run --usb`), then `tools
update`. Test windows: `spikes/S5-atlas/out/s5windows.exe` (two 886×593
windows, A red and B blue, repainting at 30 Hz with a frame counter and a
moving bar; B overlaps A).

```bash
seemlessctl agent atlas --root build/p2/root --name "Windows 11" --seconds 14   # overlay alone
seemlessctl developer --root build/p2/root --zen-stats on   # was SEEMLESS_ZEN_STATS=1
build/app/Seemless.app/Contents/MacOS/Seemless --root $PWD/build/p2/root --open 'zen:Windows 11'
```

| Check | Result |
|-------|--------|
| Overlay alone (`agent atlas`): both windows in the atlas, complete | ✅ 4 frames in 14 s (shown, B ready, A ready, hidden); screenshots show A and B side by side, counters moving |
| Zen: windows that don't fit grow the display | ✅ 1464×996 dropped B → asked for 1464×1992 → both slots |
| Zen: both Zen windows draw from their slots, live | ✅ `window 1 "WP54 B": atlas slot 896x608+2+612, 1897 frames drawn`, `window 2 "WP54 A": atlas slot 896x608+2+2, 1875 frames drawn` (30 s, 1904 display frames) |
| Overlapping in the guest and on the Mac | ✅ guest A 118,185 / B 156,266; Mac windows 163,218 and 201,299 (886×593 pt) |
| A Mac window between them | Not done: no computer-use or Screen Recording grant in this session |
| Lease expires when the app dies | ✅ overlay up 2 s after the kill, desktop back 9 s after |
| `SEEMLESS_ZEN_HOSTS=1` | ✅ broker lease + growth, atlas shows both, host shows two windows; the host's per-window source not seen |
| Mac screen | Not seen (no permission): pixels on the Mac are inferred from the stats log |

Found: a constantly repainting window dropped out of every other
`AtlasFrame` (reported only with no copy pending): fixed.

### Round 5b — 2026-12-14, agent 0.0.10: item 3 (pixels stay until a newer entry)

```bash
seemlessctl vm open --root build/p2/root --name "Windows 11" spikes/S5-atlas/out/s5resize.exe
seemlessctl agent atlas --root build/p2/root --name "Windows 11" --seconds 30 --check-pixels
```

`s5resize.exe` is `s5windows.exe` resizing its own windows every 1.5 s
(`vm open` starts programs elevated, where the agent's `SetWindowRect`
fails: UIPI). `--check-pixels` names the colour at five points across the
middle of every listed slot, in every display frame.

| Check | Result |
|-------|--------|
| A window is withdrawn before the present that changes it | ✅ every resize: a frame with 1 slot, then 2 again; a repack: 0 slots, then B back at +2+717 |
| No slot ever reads as the other window's colour | ✅ 1670 frames: A red 1664 / mixed 3, B blue 1661 / black 6 (the resized window's own unpainted surface, ~2 frames) |
| `shown: false` before the overlay goes | ✅ the last-frame "mixed" reading of 0.0.9 is gone |
| Without the withdrawal (throwaway build) | No wrong colours either (1539 frames): this cycle moves slots only once, so the risk isn't reproduced here |
| Acceptance again, both Zen paths | ✅ default: ~72 frames/s per window from its slot; `SEEMLESS_ZEN_HOSTS=1`: one host, two windows, display grown |
| A Mac window between them | Not done: no screen permission, and shell scripting of TextEdit/System Events was refused. Left to the owner |

## Game mode (WP7.1) — 2026-12-15, wp42 + p2 test VM, agent 0.0.23

Test program: `guest/tools/fullscreentest/build.sh` →
`build/guest-tests/fullscreentest.exe` (LLVM-MinGW). Modes: `borderless`
(WS_POPUP covering the display), `sdl` (WS_POPUP | WS_MINIMIZEBOX, like
SDL2), `exclusive WxH` (ChangeDisplaySettings, exit 3 if the mode is
refused); options `--seconds N`, `--windowed-after N` (gives a caption
and leaves fullscreen), `--no-follow` (ignores display resizes). Started
unelevated through FineWine's runner (`run-file`) against the dev app
(`build/app/Seemless.app`, `--root <test root>`), with `developer
--zen-stats on`; the app's stderr carries the game-mode log lines.

| Check | VM | Result |
|-------|----|--------|
| Borderless, single-process Zen | wp42 (basic display, 800×600, ignores resizes) | ✅ game mode 0.5 s after it came to front, `metalFX(2531×1898)` from 800×600, held 25 s, left on quit |
| SDL style (minimise box) | wp42 | ✅ classified fullscreen (failed before 0.0.23); overlay stayed down all 25 s |
| `--windowed-after` | wp42 | ✅ game mode ended when the window took a caption |
| Exclusive 640×480 | wp42 | Exit 3: the basic display driver has no such mode (expected) |
| Exclusive 1024×768 | p2 (viogpu3d) | ✅ mode changed, `exclusive true`, game mode with no resize request, host window full screen, left on quit |
| Borderless, `--no-follow` | p2 | ✅ game mode held; p2 stays at 1280×720 and ignores size requests, so the resize-and-follow path is covered by unit tests only (`ZenGameModeTests`) |
| Per-app hosts on | wp42 | ✅ (after `RelayGuestState`): the game's host window 1512×949 at (0,33) (full screen below the notch, CGWindowList) for the whole run, closed on quit |
| Atlas overlay with a game in front | wp42 | ✅ down for the whole run, also after the Mac took focus (`Deactivate`); before 0.0.23 the game was covered in black |
| User leaves with ⌃⌘F / green button | — | Not run: needs real input; left to the owner |

Not seen by eye (no Screen Recording on this Mac): the letterboxed
picture and MetalFX output, and the Space switch. CGWindowList reported
the host window `onscreen false` with per-app hosts: the host was started
in the background, so macOS didn't switch to its Space (cooperative
activation). One p2 `run-file` failed with "%1 is not a valid Win32
application (os error 193)" and passed on retry (follow-up).

## Game mode through FineWine's runner — 2026-12-20, owner's 'Windows 11', agent 0.0.32

Owner's report: Rainbow Six Extraction started by FineWine's Play
(installed app) showed as a borderless window under the menu bar and
behind the Dock, not in a Space; its "Optimizing shaders" window never
showed in Zen. Setup (owner approved using 'Windows 11'): snapshot
`before-gamemode-runner`, installed app's VM shut down, `build/app` started
from the shell (`--runner-broker`, log captured), `developer --zen-stats
on` (off again after), FineWine in front (`open -a FineWine`) before every
start. `build/app`'s tools updated the agent 0.0.31 → 0.0.32 by itself at
start. Programs started with `seemless-finewine-runner run-file`
(`fullscreentest.exe`, LLVM-MinGW). Window probe: CGWindowList plus the
current Space's type (SkyLight `CGSCopyManagedDisplaySpaces`: 4 = full
screen, 0 = desktop). Pixels: `seemlessctl screenshot` (guest scanout).
No Screen Recording on this Mac: nothing below was seen on the Mac screen
by eye.

| Check | Result |
|-------|--------|
| `borderless`, before the changes (agent 0.0.31, `build/app` from the tree before them) | ✅ Space type 4, host window 1512×949 at (0,33), game mode 0.6 s after start, left on exit; guest stayed 1512×982 (letterboxed into 949) |
| `borderless --no-activate` (covers the display on top, foreground elsewhere: the launcher case), per-app hosts off for the log | ✅ `foreground window 1`, then `fullscreen window 3 (exclusive 0)`, `in front 1`, game mode 0.5 s later; the old host rule (foreground only) would never enter |
| Same, per-app hosts on | ✅ Space type 4, host window 1512×949 at (0,33), `fullscreentest.exe starts as a game`, `gamepolicyctl game-mode status`: "Game mode is on" |
| Camera housing | ✅ guest asked for and at 1512×948 (`asking for a 1512x948 display for the game`); screenshot: the four corner squares whole, centre text "1512x948"; back to 1512×982 on leaving |
| `--windowed-after 8` | ✅ Space type 4 → 0 when the window took a caption; host window then 626×473 at (130,95) (the game's window), closed on exit. Before `followGuestFrame` on leaving: 1512×1964 at (0,−982) |
| Host bundle | ✅ `LSApplicationCategoryType` = `public.app-category.games`; `app-hosts/Windows 11/games.json` lists the program (keyed by the `SLFILE` drive letter, d: or e:) |
| User leaves with the green button / ⌃⌘F, then the game resizes | Not run: needs real input; unit tests only (`ZenGameModeTests`); left to the owner |
| Rainbow Six Extraction | Not run (owner only) |

Seen alongside: in one `--windowed-after` run (display grown to 1512×1964
by the atlas first) the host's `SetPointerHidden`/`SetAtlas` renewals timed
out 1 s before the switch, the guest overlay stopped updating after the
program exited, and quitting waited on it; the agent log shows the switch
and the exit, nothing after, then a new session agent at shutdown. Not
reproduced in the next identical run. Follow-up. Also with per-app hosts
off: an empty 1512×982 main-app window (2.4 KB backing store) on the
desktop Space from Zen's start; not investigated.

## Windows' pointer in Zen — 2026-12-19, owner's 'Windows 11' (viogpu3d), agent 0.0.26

Owner rule: docs/05 "Pointer". Setup: snapshot `pre-pointer-0.0.26`
first; test app `build/pointer-app/Seemless.app` (= `build/app` with
`Resources/guest-tools` = `build/pointer-tools-clean`, tools 0.0.26 built
from HEAD + 0.0.25 + the pointer change only), which updated the agent
0.0.25 → 0.0.26 at start in 11 s. Zen was entered through FineWine's
runner (`launch` of Notepad; per-app hosts on). Pixels: `seemlessctl
screenshot` (scanout 0; QMP `vm screendump` is black with viogpu3d).
Windows' cursor images: a read-only PowerShell probe run through the
runner (`LoadCursor` + `GetIconInfo` mask bits, `GetCursorInfo`). The
owner moved the real Mac pointer over the windows (real input only):
until a real mouse moves, Windows suppresses its cursor (`flags=2`), so
no pointer is in any picture.

| Check | Result |
|-------|--------|
| Zen entry, atlas on | ✅ agent log `pointer: Windows' cursors hidden (17)`; probe: arrow, I-beam, hand all `BLANK` (monochrome, AND all 1, XOR all 0) |
| Pointer over Notepad, atlas on | ✅ `GetCursorInfo` flags=1 (showing), I-beam handle 65541 = the standard I-beam's (so `CursorShape` kinds still match), at 732,210; the scanout (atlas overlay) is plain Notepad background there |
| Show Display (desktop mode) | ✅ agent log `overlay down` then `pointer: Windows' cursors restored`; the desktop scanout draws Windows' pointer (a cut-off cursor at the right edge where Windows clamped it when the display shrank 1512 → 1264) |
| Zen again, atlas off (`zen --atlas off`, put back after) | ✅ `hidden (17)` again; pointer showing at 518,292 over Notepad's text, I-beam handle; the scanout tier 2 crops is plain background there |
| Agent start | ✅ 0.0.26's first line `pointer: Windows' cursors restored` |
| Quit during Zen | VM stopped by `guestShutdown` (agent) after 6 s. While the session agent was gone the service answered UNSUPPORTED; the host gave up on that build: fixed to retry every 5 s (`ZenPointerLease.retryAfterRefusal`, test updated) |

Not run: the lease running out after a host crash (unit-tested only; not
done on the owner's VM), the visible picture in the Mac windows by eye
(scanout checked instead), a program with its own cursor. Seen
alongside, not caused by this change: the owner couldn't use Notepad's
window controls in Zen with the atlas on (they worked with the atlas off).
Cause unknown: not the UAC session's input hold (it never fired, and its
drops are logged); no Zen stats were on. Repeat with `developer
--zen-stats on`. Followed up below ("Menus and window controls with the atlas on").

## Menus and window controls with the atlas on — 2026-12-19, owner's 'Windows 11', agent 0.0.29

Owner reports: Notepad's window controls did nothing with the atlas on;
also "sub-windows of apps and sub-menus"; and the close button of a program
elevated through UAC (upc.exe) didn't close it. Setup: snapshot
`pre-caption-test`, `build/app` started from the shell (log captured),
`developer --zen-stats on`, per-app hosts and atlas on, Notepad launched
through FineWine's runner. Guest side: a read-only PowerShell probe
(`WH_MOUSE_LL` observer, never blocks; WinEvents for foreground, capture,
menu, move/size, minimise; then `EVENT_OBJECT_SHOW/HIDE` for top-level
windows) run unelevated through the runner, files in `C:\Users\Public`
(deleted after). The owner clicked (real input).

| Check | Result |
|-------|--------|
| Session agent elevated? | ✅ `agent-svc.log`: `session agent started (pid 2528, elevated)`, 0.0.29 |
| Minimise, maximise, close on Notepad, atlas on | ✅ owner: "The minimize close maximize buttons work"; probe: `LDOWN/LUP at 1154,129` on `[Notepad]`, `CAPTURESTART`, `MINIMIZESTART`. The first report did not reproduce |
| File / Edit / View, before the fix | ❌ owner: menus never appear. Probe: clicks land on Notepad's menu bar (`DesktopChildSiteBridge` 980×33); each opens `Microsoft.UI.Content.PopupWindowSiteBridge` owned by Notepad (`ex 8200000`, 252×536 at 292,216), kind popup, which the host did not mirror and the atlas slot (Notepad alone) does not contain |
| Same, after transients got their own Zen windows | ✅ owner: "Menus work", "they are just looking weird": screenshot shows the menu inside a thick black frame (the popup's transparent margin, alpha lost in the atlas) plus the Mac corner clip and shadow |
| After `ZenTransientKey` (near-black transparent, no Mac clip/shadow) | ✅ owner: "Look right" |
| Elevated cmd (`Start-Process cmd -Verb RunAs`, owner answered the prompt), its X | ✅ owner: "cmd closed"; probe: `CAPTURESTART` on `"Administrator: C:\Windows\system32\cmd.exe"`; no dropped click or failed WindowCommand in the log |
| VM stop | ✅ Seemless quit: `guestShutdown (asked through the agent) after 9 s` |

Not run: the atlas-off comparison (the controls already worked), Win32
`#32768` menus and combo dropdowns, a tooltip by eye, upc.exe itself
(Ubisoft Connect's X hides it to the tray by default). Most likely cause of
the first "controls did nothing": an invisible open transient (a menu or
the Snap Layouts flyout) taking the click to dismiss itself; not proven.
Host processes' `NSLog` lines are not in the app's stderr (hosts start
through Launch Services), so the per-click Zen stats of a per-app host were
not readable here.
