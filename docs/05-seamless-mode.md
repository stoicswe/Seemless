# 05 — Zen mode (seamless)

**Zen mode** is the product name (owner, 2026-11-24) for what this document
and older ones call seamless mode.

- Each Windows top-level window is mirrored by one borderless `NSWindow`.
- The Windows desktop, taskbar and wallpaper are never shown.
- There is no Mac title bar and there are no traffic-light buttons: the
  Windows app's own frame, title bar and buttons are the window, so it looks
  and behaves like a native Windows app sitting on the Mac.
- Code may keep "seamless" in identifiers (`WindowBridge`, `docs/testing/seamless.md`).

## The Zen window

What "chrome-less, as if native" means on the Mac side. It holds for every
pixel tier below.

| Concern | Decision |
|---------|----------|
| Window type | `NSWindow` subclass, `styleMask = [.borderless, .resizable, .miniaturizable]`: still no title bar and no traffic lights, but macOS's own edge resizing and Dock minimise apply. It overrides `canBecomeKey`/`canBecomeMain` to return true, because a borderless window cannot be key by default. Set `isOpaque = false`, a clear background and `collectionBehavior = .managed`, so it takes part in Mission Control, Spaces and Stage Manager |
| Window buttons | None on the Mac side. Minimise, maximise and close are the Windows app's own title-bar buttons, clicked in the guest (hit-test `HTMINBUTTON`/`HTMAXBUTTON`/`HTCLOSE` goes through). The agent reports the result and the host mirrors it: a Windows minimise becomes a **Dock minimise**; restoring from the Dock sends `WindowCommand restore`; maximise follows the guest's rectangle; `WindowRemoved` closes the Mac window. Mac shortcuts go the other way through `WindowCommand`: Cmd-W sends close (`WM_CLOSE`, so "save changes?" prompts still appear; the Mac window closes only when the guest window is gone), Cmd-M minimises. A Mac-side state change becomes a command only when it differs from the guest's last reported state, so guest changes are never echoed back |
| Corners and shadow | **macOS-style rounded corners** (owner, 2026-11-24): 16 pt, continuous curve, clipped by a plain container view (a Metal layer that is the window's top view is not clipped by its own radius). That is larger than Windows 11's 8 px, so the guest's own corners never show. DWM's shadow lies outside `DWMWA_EXTENDED_FRAME_BOUNDS` and is never captured; the Mac draws the shadow (`hasShadow = true`), and it follows the rounded shape |
| Active state | A Windows title bar draws itself active or inactive. Key-window changes must reach the guest (`Activate`/`Deactivate`, input model below), or a window looks focused while it isn't |
| Moving | **Mac-only** (owner, 2026-11-24: "feel like a native Mac app, but be the native app in the Windows VM"). A single-click mouse-down on the caption starts `NSWindow.performDrag(with:)`: a native move with no lag, plus Mac edge snapping and Stage Manager. **The guest window does not move**: each Zen window keeps an offset between its guest position and its Mac position, and pointer input is mapped through it (`ZenGeometry.macFrame(for:offset:)`, `guestPoint(fromMac:offset:)`). Nothing is sent to the guest for a move. An owned dialog opens at its owner's offset and moves with it (child window). "Caption" comes from the agent's `HitTest`, asked while the pointer hovers (cached, paced by `HoverHitTestThrottle`: ≤10/s while moving, one where the pointer rests). An agent that cannot hit-test gets a stand-in: the caption strip of a standard Windows 11 frame (`ZenHitArea.standardFrame`, 32 px minus the three buttons). Double-clicks on the caption go to Windows (maximise or restore) |
| Resizing | **Live, re-laid out, never stretched** (owner, 2026-11-24). Native macOS edge resize; during the drag `SetWindowRect` sends the new size about 20 times a second (`LiveResizePacer`), so the app lays itself out as the edge moves. The crop is drawn 1:1 from the top-left (`ZenGeometry.fit`); where the guest has not caught up yet the view shows a neutral background. The requested guest rectangle is kept wholly inside the guest's work area (`ZenGeometry.place`; the guest window may move to fit, since only the Mac position is the user's): outside it, the taskbar and other guest windows show in the crop (seen in testing). The Mac window's `maxSize` is the work area. When the resize ends the Mac frame snaps to the size the app really took |
| Maximise / snap | The guest's work area equals the Mac screen's `visibleFrame` (`SetHostInfo.work_area`), so Windows' own maximise fills exactly the area a Mac zoom would. Windows Snap Layouts (hover on maximise) are guest UI, and shown as a transient |
| Menu bar | Windows apps keep their in-window menus. With per-app hosts (WP6.8, the default) the Mac menu bar shows the program's own name and a small host menu ("Per-app host processes"); without them it shows Seemless's menus |
| DPI | Zen follows the VM's display scaling (Display ▸ Scaling, `DisplayPreferences.scaling`; `seemlessctl zen --scaling`), as the desktop window does: **Retina** maps one guest pixel to one Mac backing pixel (the guest runs at the Mac's scale, 200 %, so Windows apps appear at their natural size); **standard** maps one guest pixel to one Mac point. Read when Zen starts (2026-12-14, D17; replaced `SEEMLESS_ZEN_SCALE`) |
| Pointer | **The Windows pointer is never shown** (owner, 2026-11-24). Only the Mac pointer is visible over Zen windows, so nothing gives away a second system. Its shape still follows the guest (I-beam over text, resize arrows on window edges, hand over links), as the matching native `NSCursor`, never Windows' bitmap. **UTM's `viogpu3d` v0.6 draws a software cursor into the scanout** (no `CURSOR`/`MOUSE` events; S3, and seen in every Zen crop on `zen1`), so the host cannot leave it out. While Zen is active the guest side replaces Windows' standard system cursors with blank ones (`SetSystemCursor`) and restores them on exit (`SPI_SETCURSORS`): built in agent 0.0.26 (`SetPointerHidden` lease, "Input routing" item 5); `proto/mock/zen-guest-helper.ps1` does the same for mock testing. A driver with a hardware cursor would make this unnecessary. Mapping a bitmap to a native shape is unreliable, so the agent reports the cursor's kind (standard `IDC_*` handles compared via `GetCursorInfo`); a custom cursor falls back to the arrow. This is a small protocol addition (`CursorShape { kind }`, G→H) for Z3 |
| Clipboard | **Copy and paste work both ways** (owner, 2026-11-24): text, RTF, HTML and images, as designed in docs/06 ("Clipboard and drag and drop", WP4.5). It is lazy: formats are announced on change and data is fetched on paste. Data only crosses while a Zen window or a Mac app is key, so background apps can't read the other side's clipboard. It is in the protocol schema already (`ClipboardOffer`/`ClipboardRequest` + bulk) and needs the Windows agent. It is Zen step Z3b below |
| Escape hatch | A Seemless menu-bar item and a shortcut toggle Zen ↔ Desktop. "Agent lost" falls back to Desktop automatically (mode transitions below) |
| Settings | **No environment switches** (owner, 2026-12-14, docs/01 D17). Per VM, in `vms/<name>/display.json`: per-app hosts, per-window capture and scaling (VM and Display menus; `seemlessctl zen`). App-wide, in `<root>/developer.json`: Zen diagnostics log, a mock-agent socket, the WP5.3 test script and the per-app host minimise test (Settings ▸ Developer; `seemlessctl developer`). Zen reads both when it starts; a per-app host gets the developer values in its launch arguments, never from the environment. Table of old variable → setting: docs/testing/seamless.md |

## The core problem: occlusion

A VM display is one composited image. If guest window A overlaps guest window
B, B's hidden pixels do not exist in that image. Cropping rectangles out of
the desktop (the VirtualBox approach) therefore breaks as soon as a Mac window
sits between two Windows windows, or two Windows windows overlap.

Parallels solves this with a proprietary driver that exports per-window
surfaces. We get the same result with stock Windows APIs, because with Triton
the guest has a real GPU and DWM keeps every window's content in its own GPU
surface.

## Design: capture to an atlas

```
Guest                                                   Host
─────                                                   ────
DWM redirection surface for HWND 1 ─┐
DWM redirection surface for HWND 2 ─┼─ WGC capture ─► agent D3D11 device
DWM redirection surface for HWND n ─┘        │
                                             ▼ CopySubresourceRegion per dirty window
        Atlas swapchain: topmost click-through overlay over the desktop (scanout 0)
                                             │                         │
                                             └── virtio-gpu scanout ──►│ IOSurface (scanout 0)
agent ── AtlasFrame{serial, entries[id, atlas_rect, content_size], shown} ─►│ ZenSession (ZenAtlas)
                                                                       ▼
                                                       NSWindow per HWND samples its atlas_rect
```

1. **Revised by S5 (2026-12-13, `docs/spikes/S5-atlas.md`).** The plan was
   a second output (display 2 = atlas). UTM's viogpu3d drives one output
   (`MAX_CHILDREN 1`; head 1's size even takes over head 0), so the atlas is
   a window instead: a full-screen swapchain window on the only display,
   topmost and click-through (`WS_EX_TOPMOST | WS_EX_LAYERED |
   WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`). The windows
   it captures stay under it on the desktop and keep receiving input
   (`WindowFromPoint` skips the overlay). The atlas is as large as the guest
   display (sizes up to 8192×8192 work), so the agent grows the display when
   the windows don't fit. Scanout 1 stays for a future multi-head driver.
2. The agent creates one `GraphicsCaptureItem` per tracked window
   (`CreateForWindow`), with `IsCursorCaptureEnabled = false` and
   `IsBorderRequired = false`, and a free-threaded frame pool on its own
   D3D11 device (on the Triton adapter).
3. An allocator (`capture::layout`, WP5.4) gives each window a slot,
   padded by 2 px and rounded up to 32 px so small resizes keep it: lowest
   then leftmost free spot; a window that outgrows its slot moves without
   moving the others; only when something does not fit at all is the whole
   atlas repacked (kept only if it fits more). What still does not fit is
   reported in `AtlasFrame.dropped` (the host keeps its last picture; growing
   the display for it is not built yet). At most 64 captures.
4. On each `FrameArrived`, the agent copies the frame into its atlas rect and
   marks it dirty (S5: a flip-sequential swapchain with two buffers; each
   window's newest frame is kept in its own texture and copied into each
   back buffer once after it changes; blt model is far too slow on this
   driver). An all-transparent frame (S5 saw them right after capture
   starts) counts as not ready: three 8×8 samples are read back until a
   real frame arrives; after 500 ms the window is repainted (`RedrawWindow`),
   after 2 s its capture restarts (3 times at most). Presents wait for vsync;
   nothing is presented while nothing changed. After a present the agent
   sends `AtlasFrame` when the layout changed: the **full layout** (every
   window whose pixels are in both buffers), the overlay size and `shown`.
5. The host (`ZenAtlas`, kit) validates each frame whole and, per window
   and per draw, picks the source (`ZenAtlas.source`): the atlas slot
   (mapped from the window's visible part of its frame bounds), the
   desktop crop while the overlay is down, or "hold" (keep the last
   picture) while the overlay is up but the window is not in the atlas or
   the display is changing size. QEMU's frames carry no present serial, so
   frames and `AtlasFrame`s are not matched; a slot that moves can show one
   stale frame. Slots of unchanged windows never move.
6. The host holds a lease (`SetAtlas{enabled}` every 2 s; the main app or
   the per-app broker, never a host); the agent takes the overlay down 6 s
   after the last renewal, on a new host `Hello`, or on `SetAtlas{false}`,
   which Zen sends before handing over to the desktop window.

Why this design:

- No changes to the GPU driver or QEMU.
- Occluded, off-screen (but not minimised) windows keep updating.
- ~~Per-pixel alpha comes through~~: S5 found WGC frames carry alpha but
  DWM composes the overlay opaque, so alpha is lost. The Mac's 16 pt corner
  clip hides Windows' 8 px corners; non-rectangular windows would need an
  alpha plane in the atlas (not designed yet).
- The agent keeps the guest display awake while Zen is on
  (`ES_DISPLAY_REQUIRED`): a sleeping display is black and throttled.
- Tier 1 is a per-VM setting, on by default: VM ▸ "Use Per-Window Capture
  in Zen" (`zenAtlas` in `display.json`, `seemlessctl zen --atlas on|off`).
  Off, Zen holds no atlas lease and crops the guest screen (tier 2 only).
  It replaced `SEEMLESS_ZEN_ATLAS=0` (2026-12-14, D17).
- With the overlay up, scanout 0 shows the atlas, so tier 2 (crop) works
  only while the overlay is hidden. The guest-stack freeze (`ZenGuestStack`,
  keep a covered window's last picture) is used only for tier 2 now.
  Raising a window before input still happens: absolute clicks land on
  whatever is on top of the guest desktop at that point (WP5.3's
  `Activate`, `PointerFocus` for older agents).
- Cost: one GPU copy per changed window per frame in the guest, plus one
  frame of latency. Acceptable for apps; games use game mode instead.

S5 answered (2026-12-13): WGC works on Triton; a second scanout does not
(single-head driver); `IsBorderRequired = false` is honoured with no prompt
from a process in the user's session (spawned by the SLRUN launcher, not
yet by the LocalSystem service); ~0.4 ms GPU per window copy, 73–75
presents/s at 1080p and 4K with four windows. ~20 windows not tried.

### Fallback tiers

The bridge must support three pixel sources behind one interface, chosen per
window:

| Tier | Source | Used when |
|------|--------|-----------|
| 1 | Atlas (WGC) | Default |
| 2 | Crop of scanout 0 | WGC fails for a window (some protected/DRM windows capture black; some legacy layered windows), or before the 3D driver is up. Requires the window to be unobscured in the guest, which the "window under cursor is topmost" rule below mostly ensures |
| 3 | Direct scanout 0 | Game mode: a fullscreen/borderless-fullscreen window on display 1. Built in WP7.1: the whole display, letterboxed into a native macOS full-screen window ("Game mode" below) |

Build tier 2 first (M5a): it needs only window rectangles and exercises the
whole bridge. Tier 1 lands in M5b.

Windows WGC won't give us are drawn with `PrintWindow` instead (agent
0.0.31). Before, they stayed out of the atlas for good, tier 2 cropped the
scanout under the agent's opaque overlay, and the window showed black in
Zen: Ubisoft Connect's `uplay_start` (a per-pixel-alpha
`UpdateLayeredWindow` window, which `PrintWindow` draws correctly) and
splash windows of the Siege attempts, 2026-12-20.

- A window WGC refuses (`CreateForWindow` → `E_INVALIDARG`, e.g. not shown
  yet) is asked again with backoff, 0.5 s doubling to 5 s
  (`capture::model::Refused`; logged once as `window N not captured yet`,
  then `window N captured (try K)`). After 4 refusals (about 3.5 s) it is
  drawn with `PrintWindow`.
- A window whose WGC frames stay fully transparent after the repaint and
  the three restarts (`Readiness::stuck`) is drawn with `PrintWindow` too.
- `PrintWindow(PW_RENDERFULLCONTENT)` into a 32-bit DIB of the window
  rectangle, every 100 ms, made opaque and uploaded into the window's
  texture; slots and presents are as for WGC windows. CPU cost grows with
  the window's size; at most 8192 px a side.

Not checked on the VM yet (nobody saw Ubisoft Connect in Zen since).

## Which windows are mirrored

The agent enumerates top-level windows (`EnumWindows` at start, then
`SetWinEventHook` for `EVENT_OBJECT_CREATE/DESTROY/SHOW/HIDE/LOCATIONCHANGE/
NAMECHANGE/CLOAKED/UNCLOAKED`, `EVENT_SYSTEM_FOREGROUND/MINIMIZESTART/
MINIMIZEEND/MOVESIZESTART/MOVESIZEEND`) and classifies each:

| Class | Rule (sketch) | Host representation |
|-------|---------------|---------------------|
| **App window** | Visible, not cloaked (`DWMWA_CLOAKED`), not a tool window, has no owner or has `WS_EX_APPWINDOW`, non-empty rect | Normal `NSWindow`, appears in Mission Control, belongs to a Dock app |
| **Owned dialog** | Visible, has an owner that is mirrored | `NSWindow` added as child window of the owner's window (stays above it) |
| **Transient** | Menus (`#32768`), tooltips, combo dropdowns, IME candidates, drag images, `WS_EX_NOACTIVATE` popups | Borderless `ZenWindow` at pop-up menu level that never becomes key or main (built 2026-12-19, see "Transients as built") |
| **Shell** | `Shell_TrayWnd`, `Progman`, `WorkerW`, Start/Search hosts, notification toasts, our own agent windows | Not mirrored. Start menu and tray get dedicated host UI (07) |
| **Fullscreen** | Unowned, no caption, no thick frame, covers display 1 exactly (a system menu or minimise box is allowed: SDL2 keeps one). Exclusive fullscreen (a display-mode change) is the same window shape at the changed mode; `exclusive` says the mode differs from the registry's | Triggers game mode |

Use `DWMWA_EXTENDED_FRAME_BOUNDS` for the visible rectangle (GetWindowRect
includes invisible resize borders). Classification rules will need per-app
exceptions; keep them in a data file (`rules.toml`) with tests
built from recorded window dumps, not scattered `if`s.

### Transients as built (2026-12-19)

Found on 'Windows 11' (owner: "clicking File Edit View does not show the
sub-menu items", with the atlas on). A WinUI menu is its own top-level
window: Notepad's File menu is an owned `Microsoft.UI.Content.PopupWindowSiteBridge`
(`WS_EX_NOACTIVATE | WS_EX_NOREDIRECTIONBITMAP`, 252×536 under the menu bar,
kind `popup`), shown and hidden on each click. The agent reported it and its
atlas slot, but the host mirrored only app windows and dialogs. With the
atlas off the menu still appeared, inside its owner's crop of the desktop;
with the atlas on each slot holds one window, so the menu opened in Windows
and never on the Mac. Clicks reached Notepad's menu bar correctly (guest
probe: `WH_MOUSE_LL` + WinEvents), so it was a missing window, not a wrong
guest point.

- `ZenWindowInfo.isTransient` (kit): kind `menu`, `tooltip` or `popup`,
  not minimised, non-empty. `ZenWindowModel.shown` = app windows +
  transients; `mirrored`, the window cycle, Dock, `ZenLastWindowWatch` and
  the tier 2 guest stack still count app windows only.
- The Zen window (`ZenWindow.becomeTransient`): borderless, pop-up menu
  level, `canBecomeKey`/`canBecomeMain` false (the owner stays key on the
  Mac and foreground in Windows; a WinUI menu closes when its owner is
  deactivated), `.transient`/`.ignoresCycle`, no animation, no Mac shadow and
  no 16 pt corner clip. It sits at its owner's offset and follows the guest
  frame on every update (a menu reopens elsewhere and changes size), unlike
  app windows, which keep the place the user gave them.
- Pixels: the atlas loses alpha, so the menu's transparent shadow and
  corner margin arrived black (owner's screenshot: the File menu inside a
  thick black frame). Transients draw near-black as transparent
  (`ZenTransientKey`: brightest channel ≤ 0.03 clear, ≥ 0.09 opaque, linear
  between; Windows' dark menu background is ≈ 0.17); the darker part of the
  shadow stays as a soft edge. Tier 2 draws them the same way.
- Input: a press on a transient goes to the guest without `Activate`
  (`ZenFocus.needsActivation(_:transient:)`): Windows never makes a
  `WS_EX_NOACTIVATE` popup the foreground window, so `Activate` would be
  refused and the click dropped. No hover hit test (no caption to drag), and
  keys keep going to the owner.
- Not done: Win32 `#32768` menus and combo dropdowns were not tried (same
  path, untested); a transient without an owner opens at offset zero
  (where Windows has it relative to the guest display).

### Classification as built (WP5.1, 2026-11-24)

Code: `guest/agent/crates/windows-model` (pure Rust, tested on the Mac).
The checks are documented in full in `src/classify.rs`. In order, for each
top-level window:

1. **Dropped:**
   - hidden (`WS_VISIBLE` clear);
   - cloaked (any `DWMWA_CLOAKED` value: suspended UWP frames, other
     virtual desktops, apps cloaked while they start);
   - no area, or wholly off display 1, unless minimised.
2. **`rules.toml`**, first match wins. It holds the shell (taskbar,
   desktop, Start, Search, flyouts and toasts, lock screen, Alt-Tab), our own
   agent windows, `SysShadow`, and the transient classes (`#32768` menu,
   `tooltips_class32`, XAML/WinUI popups, `ComboLBox`, `SysDragImage`,
   Office's `Net UI Tool Window` and `MsoSplash`).
3. **Style rules:**
   - `WS_EX_NOACTIVATE` → popup.
   - **Fullscreen** (WP7.1, agent 0.0.23): an unowned window with no
     caption and no thick frame that covers display 1 (exactly, or reaching
     past its edges since agent 0.0.32) is normal +
     fullscreen (the game-mode trigger, sent as `FullscreenState`). A
     system menu or minimise box no longer disqualifies it: SDL2's
     fullscreen windows are `WS_POPUP | WS_MINIMIZEBOX` and never counted
     before.
   - An unowned frameless `WS_POPUP` (no caption, frame, system menu,
     minimise box or `WS_EX_APPWINDOW`) that isn't fullscreen is:
     - **splash** if it is its process's only window;
     - **popup** otherwise (custom menus such as Steam's).
   - `WS_EX_TOOLWINDOW`: a tool window with a caption, else a popup.
   - Owned windows: a dialog with a caption or `#32770`, else a popup.
   - Everything else is a normal app window. Custom-chrome apps (Electron,
     Steam) keep `WS_THICKFRAME` or a minimise box, so they land here.
4. **Owners:** a window's `owner_id` is its nearest *mirrored* ancestor on
   the `GW_OWNER` chain, so hidden helper owners are skipped. If no
   ancestor is mirrored, an owned captioned window becomes **normal**: that
   is a main window owned by a hidden application window (Delphi/VCL, VB6).
   A `#32770` stays a dialog with no owner (a message box raised from a
   console program).

The last three kinds in the protocol (`menu`, `tooltip`, `popup`) are the
"transient" class in the table above. `splash` and `tool` are mirrored too.
The host shows `normal`, `dialog`, `splash` and `unspecified` as app
windows and, since 2026-12-19, `menu`, `tooltip` and `popup` as transients
(below). `splash` became an app window on 2026-12-20: before, a program
still starting showed nothing until its main window appeared, and Rainbow
Six Extraction's "Optimizing shaders" window (up to an hour of shader
compiling on Venus) never showed in Zen. A splash now starts its program's
host and counts as an open app window (`ZenLastWindowWatch`,
`isOpenAppWindow`). `tool` is still not shown by the host.

**App identity** (`app_key`, docs/05 "App identity"), in order:

1. the window's own AUMID;
2. else its mirrored owner's key;
3. else the one AUMID its process's other windows agree on;
4. else the image path.

Keys are lowercased. This matters because Windows sets the AUMID per
window: Office sets it on the main window only, so without these steps
Word's dialogs would form a second Dock group. `icon_id` is a stable FNV-1a
hash of `app_key`; `Tracker::app_key_for_icon` maps it back for `GetIcon`.

As built (agent 0.0.11, WP6.8b): the agent does not read AUMIDs yet, so
every key is an image path. A Store app's frame (`ApplicationFrameWindow`)
belongs to `ApplicationFrameHost.exe`, which hosts all such apps; the agent
reports the image of the app inside it instead (`attribute_frames`: the
frame's child `CoreWindow`, else what that frame had before, else a
top-level `CoreWindow` with the same title). Calculator is
`…\calculatorapp.exe`, not `applicationframehost.exe`, so each Store app
is its own program and its own host.

**Ids and diffs** (`Tracker`):

- Ids are never reused. An HWND that returns with another pid or class is
  a new window.
- Each update diffs the whole re-enumerated list. WinEvents only mark the
  list dirty, so a missed event cannot leave the host out of date.
- Additions come owners first. Owned windows are kept in front of their
  owners in the snapshot even if an enumeration races a z-order change.
- Caps match the host's: 512 windows (the front-most are kept) and 256
  title characters.

**Rules file:**

- The defaults are compiled in from `crates/windows-model/rules.toml`.
- An optional `/agent/rules.toml` on the tools ISO is read first, so a
  default can be corrected without rebuilding the agent.
- Unknown keys are errors.

**Dumps:** the ten recorded dumps in `tests/data` are **synthetic**: they
were written by hand from how each app builds its windows, not captured
(there was no Windows VM). `tests/data/README.md` gives the format and the
capture path (`Dump::capture` over any `WindowSource`). Replace the dumps
with real captures when the agent runs.

**Not built:** the Win32 `WindowSource` itself (`EnumWindows`, the
per-field calls listed on `RawWindow`, the `SetWinEventHook` registration).
It lives with the session agent (WP4.2/WP5.2) and needs the Windows
target, which is not installed here.

## Geometry model

- Guest display 1 is a single virtual monitor whose pixel grid maps 1:1 onto
  the union of Mac displays (in backing pixels). A window at guest pixel
  (x, y) is shown at the corresponding Mac point. Keeping positions in sync
  matters because apps position menus, tooltips and child dialogs relative to
  their own windows and to screen edges.
- **Mac position is independent (owner, 2026-11-24).** A Zen window first
  appears at the mapped point, but the user's moves change only the Mac
  window: each Zen window has an offset from the mapping, and input goes
  through it. Menus, tooltips and owned dialogs that an app places relative
  to its window are shown at their owner's offset (dialogs today, transients
  in Z5), so they still land next to it. The guest is free to place its
  windows wherever suits the crop: the host keeps a resized window inside
  the guest's work area.
- The mapping follows the primary screen's usable area (`NSScreen.screens.first`,
  not `NSScreen.main`, which follows the key window) and is redone when
  screens change.
- The usable work area (excluding Mac menu bar and Dock) is pushed to the
  guest with `SPI_SETWORKAREA` so maximise fills the right region.
- **Guest z-order is invisible** to the user in tier 1, so the agent is free
  to reorder guest windows for input purposes (below). Mac z-order is the only
  one the user sees.
- The guest display's size is the VM's monitor resolution (next section).
  Before 2026-12-15 Zen asked for the usable area plus the taskbar's
  height (`ZenGeometry.guestDisplaySize(forUsableArea:)`, e.g. 1512×996),
  now only the fallback when no Mac display is found.

### Monitor resolution (owner, 2026-12-15)

Owner: "the monitor resolution for Windows does not match the built-in
macOS display. That should have been set that way by default with the user
able to override it." Logic in kit `Display/DisplayResolution.swift`
(`DisplayResolution`, `HostDisplay`, `GuestDisplayTarget`,
`DisplayStartSize`; tests `DisplayResolutionTests`, `DisplayStartSizeTests`).

- **Setting.** Per VM, `display.json` `resolution`: `"auto"` (default) or
  `"WIDTHxHEIGHT"` (800×600…7680×4320, width a multiple of 8, height even,
  the rule of every size request). VM Settings ▸ Display ▸ Windows
  resolution (Match the Mac’s display, or a preset such as 1920 × 1080);
  `seemlessctl vm set --resolution auto|WxH` (also while the VM runs);
  `vm show` prints it with what auto means now.
- **Auto** = the Mac's built-in display at the VM's scaling
  (`DisplayScaling`): its points with standard (1512×982 on the owner's
  14" MacBook), its pixels with Retina (3024×1964), with its physical size
  in the EDID so Windows picks a matching scale. With the lid closed or no
  built-in display, the main display. An external display never replaces a
  built-in one: pick a resolution for it (decision, 2026-12-15).
- **Display changes while running.** Zen asks again when the Mac's screens
  change (`didChangeScreenParametersNotification`, as before): a new
  built-in resolution, the lid closing or opening, a display added. A
  changed setting applies to a running Zen and desktop window at once.
- **VM start.** The virtual monitor's preferred mode is the resolution
  (virtio-gpu `xres`/`yres`, `LaunchOptions.initialDisplay`, filled by
  `VMManager.start` and `vm run`). Windows only uses that for a monitor it
  hasn't seen: at boot it restores the mode it saved (p2: 1280×720 and
  1920×1080 with 1512×982 offered). So the size is also asked for over
  SET_SIZE once the guest's driver draws, and asked again
  (`DisplayStartSize`) when Windows sets another mode or 20 s pass without
  it, at most 6 times: Windows ignores requests at the logon screen and for
  ~45 s after the agent answers (p2, viogpu3d v0.6). QEMU passes on only a
  request that differs from the last (`dpy_set_ui_info`), so every second
  ask announces a 1 mm taller physical height. `vm run --export-display`
  does this at boot; in the app Zen and the desktop window do it.
- **Zen** asks for the resolution (not the usable area), grown only when
  windows don't fit the atlas (WP5.4), and asks again the same way while
  Windows ignores it. Likely cause of the owner's report (inferred; their
  VM was in use and not inspected): Zen asked once, for the usable area
  plus the taskbar rather than the display, right after the agent answered,
  inside the time Windows ignores requests, and never again, so Windows
  stayed at its saved mode. The work area is the display minus the
  taskbar, so with the Dock hidden a maximised window is up to ~15 pt
  shorter than the Mac's usable area.
- **Desktop window.** Auto: resizing the window still sizes Windows to it
  (`resizeGuest`), so full screen on the built-in display gives the same
  size as Zen. A picked resolution stays put and the window scales it,
  aspect kept (`DisplayPreferences.windowResizesGuest`).
- **Game mode** (WP7.1) is unchanged with auto (the game's screen size on
  entry, the resolution again on leaving). With a picked resolution game
  mode keeps it and letterboxes (`GuestDisplayTarget.gameSize`). No re-ask
  runs during game mode, so a game's own mode change is never fought.
- Windows' basic display driver ignores all of this (wp42 stays 800×600);
  the firmware's GOP doesn't follow `xres`/`yres` either.

### Move and resize

| Phase | Behaviour |
|-------|-----------|
| Move | **Mac-only** (2026-11-24, replaces v1 guest-driven and v2 host-driven-with-`SetWindowPos`): the `NSWindow` moves natively; the guest window stays put; input is mapped through the window's offset ("The Zen window", Moving) |
| Resize | Host-driven live resize: paced `SetWindowRect` while the edge moves, crop drawn 1:1 (never stretched), guest rectangle kept inside the work area ("The Zen window", Resizing) |

Minimise ↔ Dock minimise, maximise ↔ zoom to work area, close ↔ `WM_CLOSE`
are mapped both ways. A minimised guest window stops producing frames; the
host keeps the last frame for the Dock thumbnail.

## Input model

**Real peripherals only** (owner, 2026-12-15, non-optional;
docs/spikes/real-input-only.md): every NSEvent a Zen or desktop window
would send passes `RealInputGate` (kit `RealInput/`): it must come from
the HID system (pid 0) with a sender `IOHIDEventService` that is a real
device (built-in, USB, or Bluetooth from Apple's daemons; virtual HID
devices such as Karabiner, G HUB, VNC and Universal Control are refused),
and a press is dropped when one button or key repeats with machine
regularity (`PressCadenceGuard`). Voice Control, Keyboard Viewer, Sidecar,
Universal Control and remote-desktop tools therefore do not reach VMs
(owner decided 2026-12-15: keep them blocked, keep the cadence guard as
is, built-in keyboard and trackpad count as real, and the boot-from-CD
Space key stays for media Seemless attached).
In the guest, agent 0.0.19 drops injected input (docs/06).

Input still goes through the VM's virtual pointer and keyboard on display 1,
so the right guest window must be under the guest cursor and have focus.

1. **Pointer enter**: when the Mac cursor enters the `NSWindow` for HWND B,
   the host sends `PointerFocus{B}`. The agent raises B (and its owned/popup
   chain) to the top of the guest z-order **without activating**
   (`SetWindowPos(HWND_TOP, SWP_NOACTIVATE)`), so hover effects and scroll go
   to B. Transient windows are always above everything.
2. **Pointer move**: the host converts the event location to guest pixels and
   sends an absolute pointer event. Because of the 1:1 mapping this is the
   same coordinate the window occupies in the guest.
3. **Click / key focus** (built WP5.3): when the `NSWindow` becomes key, the
   host sends `Activate{B}`. Every mouse-down and key-down for B waits in
   the input queue for B to be the guest's foreground window: if the last
   `Activated` or `ForegroundChanged` says it is, it goes at once; otherwise
   the host sends `Activate{B}` and waits for the answer (500 ms at most).
   A refusal or no answer **drops the press and its release**: clicking or
   typing into another program is worse than a lost click (logged as
   `... dropped: the guest did not bring it to the front`). The agent
   answers only once B is active on its own thread, on top of the
   z-order and composed by DWM (docs/06 "Session agent: focus and pointer shape": an empty
   `SendInput` grants foreground rights, no UIAccess needed). Agents
   without `Activate` get the old `PointerFocus` raise before each click.
   Logic: kit `ZenFocus`.
4. **Mac → Windows focus loss** (built WP5.3): when another app becomes
   active, or a Seemless window that isn't a Zen window becomes key, the
   host releases held keys and buttons and sends `Deactivate`; the agent
   gives the foreground to a hidden agent window so Windows apps see
   `WM_ACTIVATE(WA_INACTIVE)` and stop blinking carets.
   **Stuck keys:** held keys *and* mouse buttons are released on every
   focus loss and on exit; the guest's modifiers are synced to the Mac's
   on becoming key and at each click (`GuestKeyMap.modifierSync`: Shift
   held while clicking into Zen arrives held, Ctrl released in another app
   is released); the input queue is unbounded, so a key-up is never
   dropped behind a burst.
5. **Cursor**: the guest cursor is never drawn, neither in the atlas nor as a
   bitmap on the Mac. The Mac pointer is the only pointer, and its shape
   follows the guest's cursor *kind* reported by the agent ("The Zen window",
   Pointer). Built WP5.3: `CursorShape` → `ZenCursor` → I-beam, crosshair,
   pointing hand, not-allowed, `NSCursor.frameResize` for the four resize
   kinds, open hand for size-all; wait/app-starting/help show the arrow (no
   public Mac equivalent); hidden hides the Mac pointer until it moves.
   Windows' own pointer is kept out of the pixels by the agent (2026-12-19,
   agent 0.0.26; owner saw it over Ubisoft Connect's login window in Zen):
   UTM's viogpu3d (and Windows' basic display driver) has no hardware
   cursor, so DWM draws the pointer into the scanout, under the atlas's
   overlay and in tier 2 crops alike: `IsCursorCaptureEnabled = false`
   only keeps it out of WGC's per-window copies, and the host cannot take
   it out of the scanout (the pixels under it are gone). The main app's Zen
   (`ZenSession` without `showOnly`, and `ZenBroker`, atlas on or off)
   holds `ZenPointerLease`: `SetPointerHidden{hidden: true}` every 2 s. The
   session agent then swaps the standard system cursors (`OCR_*`: every
   `CursorShape` kind plus pen, pin, person) for transparent ones
   (`SetSystemCursor`; the shared handles stay, so `CursorShape` still
   reports kinds) and restores the user's scheme (`SPI_SETCURSORS`) on
   `{hidden: false}` (Zen's stop and handover, before the desktop window
   shows the scanout), 6 s after the last renewal (Zen quit or crashed), on
   a new host Hello, when the service pipe reconnects, when the agent exits,
   on a panic, and at every agent start (a killed agent left them blank;
   the service starts a new one). Desktop mode holds no lease, so Windows'
   pointer shows there. Per-app hosts may not send it (`ZenHostPolicy`).
   Known gap: a program's *own* cursor (`SetCursor` with its own bitmap,
   common in games) is not a system cursor and still draws. `UNSUPPORTED`
   (an older agent, or the service while no session agent runs, e.g.
   during Windows' shutdown or an agent restart) is asked again every 5 s.
   Checked on 'Windows 11' 2026-12-19 (docs/testing/seamless.md "Windows'
   pointer in Zen").
6. **Keyboard**: see 07 for the shortcut map (IME, dead keys). Zen uses the VM's keyboard style like the desktop window (2026-12-20): Mac style by default, ⌘C/⌘V/… as Ctrl shortcuts, ⌘W and ⌘M kept for the window, a lone ⌘ tap sends nothing unless the VM's Windows-key setting is on.
7. **Elevated windows (UAC)** (D19, owner 2026-12-19): Windows keeps the
   secure desktop (`PromptOnSecureDesktop` stays on; it is not turned off in
   the image or by the agent). The UAC prompt runs on the `Winlogon`
   desktop, which no program window and no capture of ours can reach, and
   the scanout then shows only that desktop: a dimmed picture of the user's
   desktop with the prompt on it. Before, Zen drew that whole picture as
   one huge window attached to the requesting program (seen with
   Ubisoft Connect's `upc.exe`, 2026-12-19). Built (agent 0.0.28): the
   service's watcher reports `SessionState.secure_desktop` and the prompt's
   rectangle (`secure_prompt`, docs/06 "System"). While the secure desktop is
   up (and the session is not locked):
   - every program window keeps its last picture and gets **no input**: a
     click on a held picture would land on the secure desktop at the same
     guest point, maybe on the prompt's Yes; keys held for a program are
     released first;
   - one **"User Account Control" window** (kit `ZenSecurePrompt`,
     `ZenSecurePromptTracker`; app `ZenSecurePromptWindow`) draws only the
     prompt's rectangle, cropped from scanout 0 (tier 2: nothing covers it),
     at the guest position (Windows centres the prompt, so it opens centred
     on the Mac), above other windows (`.modalPanel`), not resizable, key.
     Input from real devices (`ZenCropView`'s `RealInputGate` check) goes to
     the guest at the prompt's position with no focus handshake (nothing on
     the secure desktop can be activated), so Yes, No, Tab and Enter work.
     Close, Minimise and Zoom do nothing (the user answers in the prompt);
   - the rectangle is untrusted: clipped to the display; missing, smaller
     than 120×80 or ≥ 90 % of the display shows the whole display in that
     window instead (Ctrl+Alt+Del, or a prompt the watcher didn't find).
     The whole-display fallback waits 0.6 s for a rectangle (program
     windows are held at once): the secure desktop comes up ~0.3 s before
     consent.exe's dialog, and without the wait the window flashed the
     whole display first (seen on 'Windows 11', 2026-12-19). The window has
     no open/close animation;
   - Windows' "Shutting down"/"Signing out" screen is on the secure desktop
     too and is not a prompt (quitting Seemless flashed it as a
     whole-display window, 2026-12-19): the watcher reports nothing while
     `GetSystemMetrics(SM_SHUTTINGDOWN)` is set, and the app tells Zen
     before it asks Windows to stop (quit, Stop VM, Restart;
     `ZenSecurePromptTracker.stopping()`), after which no prompt window
     opens until a new agent connects;
   - the window closes when the flag clears; program windows draw again and
     the front one is focused.
   Single-process Zen shows the window itself; with per-app hosts the main
   app's `ZenBroker` shows it and the relay forwards `SessionState` to the
   hosts, which hold their pictures and input. A locked session shows no
   prompt window (the lock screen is not a prompt). Elevated
   windows: the session agent runs with the user's elevated token (D16,
   agent 0.0.12, docs/06 "Elevation"), so Zen can move, resize and activate
   programs run as administrator; UIAccess (signed, installed in
   `Program Files`) was the earlier plan. Security trade-off: a compromised
   agent has the user's admin rights in the guest, which the user already
   has through UAC consent; the host's trust in the guest is unchanged.

## App identity on the Mac side

Windows from the same guest application should group like a Mac app:

- **Requirement (owner, 2026-11-24):** in Zen mode the Dock icon for a
  running Windows app looks like that app's own icon, so the user can tell
  which app it is. Per-app Dock tiles are therefore required, not optional
  (WP6.8 in the roadmap). The icon comes from the agent: `icon_id` on the
  window, then `GetIcon` (256 px today; 512 needs the bulk channel, docs/06).
  The host checks it as an untrusted image (size, format, ImageIO only).
- Group key: AppUserModelID if set, else process image path.
- v1: all guest windows belong to `Seemless.app`'s single Dock icon; the Dock
  menu and Window menu list them grouped by app, with icons.
  - **Interim step towards the requirement (v1):** a minimised Zen window's
    Dock tile shows the window's last frame with the Windows app's icon as
    the badge, through `NSWindow.dockTile`'s content view, in place of the
    Seemless badge macOS draws by default. This needs no extra processes.
    Changing `Seemless.app`'s own icon to the frontmost Windows app's icon
    was rejected: with two Windows apps open, one icon would be wrong.
- v2 (M6): **stub apps** (WP6.5) for *pinned* apps: a tiny `.app` in
  `~/Applications/Seemless/` (name, icon, a launcher that messages
  `Seemless.app`). Separate Dock tiles for *running* programs need a separate
  process per program: **per-app host processes** (WP6.8), next section.

## Per-app host processes (WP6.8)

**Requirement (owner, 2026-12-13):** each running Windows program in Zen is
its own Mac app. It has its own Cmd-Tab entry, named after its executable
(`notepad.exe`). It has its own Dock tile with the program's icon
(2026-11-24). It minimises and restores like a Mac app. macOS lists
*processes*, not windows, in Cmd-Tab and the Dock, so this needs one Mac
process per Windows program.

```
                   Seemless.app (main)                       SeemlessAppHost "notepad.exe"
VM agent.sock ◄──► AgentClient ─► ZenBroker ─► AgentRelay ─ hN.agent ─► AgentClient ┐
VM seemless-input◄► QMPClient ─┘    │      └► QMPRelay  ─ hN.qmp ───► QMPClient   ├ ZenSession(showOnly: app_key)
                                     │ launches (LaunchServices)                  │  ZenWindows (Dock, Cmd-Tab)
VM display.sock ─────────────────────┴───────── DisplayClient (own connection) ───┘
```

| Concern | Decision |
|---------|----------|
| Grouping | One host per **(VM, `app_key`)**: AUMID, else image path, as the agent reports it (docs/06 "App identity"). Two VMs running Notepad give two hosts. A host exists while its app has an open app window (mirrored, or minimised: `isOpenAppWindow`). It is launched as soon as one appears and asked to quit when the app has had none for 2 s (`AppHostPlan`), so a splash → main window swap does not restart it |
| Frames | **Each host opens its own `DisplayClient`** on the VM's exported display and samples the IOSurface ring itself, as single-process Zen does. The display already serves several clients (Zen and `seemlessctl screenshot` run together), so no pixels cross between Seemless processes and nothing needs IOSurface passing over XPC. The atlas (tier 1, WP5.4) is scanout 0 itself while the agent's overlay is up (S5), so it reaches hosts the same way |
| Agent | The VM's agent channel takes one client, so the main app keeps it and **relays** (`AgentRelay`). Each host gets its own Unix socket that speaks the ordinary agent protocol (frames, Hello, Ping), so the host uses the normal `AgentClient`. Every `windows.v1` event goes to every host unchanged: a host needs the other programs' windows for the guest stack (`ZenGuestStack`), and it validates them itself like any guest data. Requests are checked by `ZenHostPolicy` against the broker's own window model: only `PointerFocus`, `Activate`, `Deactivate`, `SetWindowRect`, `WindowCommand`, `HitTest` and `GetIcon`. Every window id must be a window of that host's `app_key`, and a `GetIcon` must name its app's `icon_id`. Anything else gets `Error` (`INVALID_ARGUMENT` or `UNSUPPORTED`). The relay answers pings itself. When the guest agent restarts, the relay sends each host a fresh Hello (the host sees `peerRestarted`), then the new snapshot |
| Input | The VM's `seemless-input` channel (an inherited fd, docs/02) also takes one client: **`QMPRelay`** gives each host a socket, accepted only from the pid the broker launched (`LOCAL_PEERPID`, `authorize`), that speaks a QMP subset: the greeting, `qmp_capabilities` and `input-send-event` (at most 64 events per command, only `key`, `btn`, `abs`, `rel`). Commands are sent on the main app's one input connection in arrival order. Only the active app sends keys, so mixing between hosts is not a concern. A host releases its held keys when it stops being active (`ZenSession.lostFocus`), as before |
| Why sockets, not XPC | An XPC service belongs to its parent app's bundle and cannot be a separate LaunchServices app with its own Dock tile. An anonymous XPC listener would still need a bootstrap channel. Unix sockets let a host reuse the tested `AgentClient`/`QMPClient` and run exactly the same window code (`ZenSession`), so Zen behaves the same in both modes. Sockets live in `run/<app pid>/zen/` (0700, files 0600; under 104 bytes, else `/tmp/seemless-<uid>/<pid>/`) |
| Name in Cmd-Tab | A generated bundle per host, `app-hosts/<vm>/<key hash>/<name>.app` under the storage root. Its `Info.plist` sets `CFBundleName` and `CFBundleDisplayName` to the executable's file name (`c:\windows\notepad.exe` → `notepad.exe`; Store apps too, `calculatorapp.exe`, since the agent reports the app inside `ApplicationFrameHost`'s frame. An AUMID key, which the agent does not send today, would give the package name without its publisher, `WindowsCalculator`). `CFBundleIdentifier` is `app.seemless.host.<vm hash>.<key hash>`, unique per VM and app, so the Dock keeps tiles apart. `SeemlessAppHost` = true. `CFBundleIconFile` is `AppIcon`. `Contents/MacOS/SeemlessAppHost` is an APFS clone of `Seemless.app`'s own executable. It is one binary: it starts in host mode when its bundle has the `SeemlessAppHost` key, and refreshes when Seemless's executable changes. The bundle is ad-hoc signed after writing. It is launched with `NSWorkspace.openApplication` (a new instance; the arguments name the VM, run directory, relay sockets, `app_key` and scale). Without them, a host started from Finder or Spotlight quits at once |
| Icon | The host asks `GetIcon { icon_id, 256 }` through its relay. It accepts only a PNG of at most 512 KiB that ImageIO decodes to at most 1024 × 1024 (`AppHostIcon`). It sets it as `NSApp.applicationIconImage` (Dock tile and Cmd-Tab) and saves `AppIcon.icns` beside its bundle. Before a program's first launch the broker asks `GetIcon` itself (4 s at most) and saves the same cache, so the bundle has the real icon from the first launch; `AppHostBundle.ensure` copies the cache into the bundle (signs again and touches the bundle so LaunchServices re-reads it). The agent (0.0.11, WP6.8b) asks the shell (`IShellItemImageFactory::GetImage`, icon only): for a packaged app the package logo through `shell:AppsFolder\<AUMID>` (`GetApplicationUserModelId` on its process), else the exe's own icon; it sends a 256 × 256 RGBA PNG (about 257 KiB: stored deflate) and keeps the last 32. Icons travel inline on the control channel as `IconImage` (docs/06), not over the bulk channel, which does not exist yet. An icon is under 512 KiB, well under the 1 MiB frame. Without an icon (agent before 0.0.11, or the shell has none) a host shows a generated tile: the executable's initial on a neutral rounded square |
| Activation and focus | Hosts are `.regular` apps, so macOS moves activation between them natively: click, Cmd-Tab, Dock, Mission Control. Inside a host, key-window changes drive guest focus exactly as in single-process Zen (`PointerFocus` now, `Activate` from WP5.3). The host the broker launches for a program that opens while Zen runs activates itself on its first window, as a Mac app does on launch. At Zen entry only the host of the front-most guest window does. Clicking a host's Dock tile while all its windows are minimised restores the front-most one (`applicationShouldHandleReopen`). The main app stays a normal app with its own tile (the VM manager) and is never activated by Zen |
| Menus | A host's menu bar: the app menu (*name* ▸ Hide, Hide Others, Show All, Quit), File ▸ Close Window (Cmd-W), and Window ▸ Minimise (Cmd-M), Zoom, plus the window list. These keys act on the Windows program as in single-process Zen (`WM_CLOSE`, `SC_MINIMIZE`). Quit asks the program to close each of its windows (`WM_CLOSE`, so save prompts appear). The host exits when the broker sees the windows gone, never by itself |
| Minimise | Unchanged from "The Zen window": a Windows minimise is a Dock minimise in that program's own process. Restoring from the Dock sends `WindowCommand restore`. A host with only minimised windows stays running, like a Mac app with minimised windows |
| Desktop handover | The broker, not a host, watches for the last app window across all programs (`ZenLastWindowWatch`) and hands over to the desktop window as before. Hosts never hand over |
| Agent lost, VM stopped | The broker ends as single-process Zen ends: alert on agent loss (no heartbeat for 3 s, or channel closed), silent on VM stop (QMP closed). Ending closes every relay connection. Each host's session then ends (its QMP closed), and the host quits. If the main app crashes, the sockets close and hosts quit the same way. If a host crashes while its app still has windows, the broker relaunches it after 1 s, at most 3 times a minute |
| Exit Zen, Show Display | The broker stops, so all hosts quit |
| Mode | **Default** (owner, 2026-12-14: "This should be default behavior"); per VM it can be turned off in the VM menu ▸ "Show Programs as Separate Mac Apps" (2026-12-14; saved as `zenAppHosts` in `vms/<name>/display.json`, read when Zen starts). `seemlessctl zen --app-hosts on|off` sets the same value (2026-12-14, D17: the `SEEMLESS_ZEN_HOSTS` override is gone). WP5.3 is done and a Windows-VM run passed (2026-12-14). It becomes the default once someone has clicked and typed into a host's windows by hand (not possible from an automated session here); single-process Zen stays as the fallback |
| Clean-up | Bundles are kept for reuse, with their icon. Deleting a VM deletes its `app-hosts/<vm>/` |

### What per-app hosts need from tier 1 (WP5.4)

**As built (WP5.4):**
- Items 1, 5 and 6 hold:
  - `ZenAtlas` is a kit type, and a host's `ZenSession(showOnly:)`
    applies `AtlasFrame` but never holds the lease.
  - The overlay state is `AtlasFrame.shown`.
  - The lease and display growth live only in the main app (`ZenSession`
    without `showOnly`, or `ZenBroker`).
- Item 7 holds: no batching. The relay hop is not measured.
- Item 4 holds in a different shape. A reallocation arrives inside the
  next `AtlasFrame`, and there is no other layout message. But each
  `AtlasFrame` is a full layout, not a set of per-window deltas, so the
  relay replays only the newest frame (`AtlasLayout.last`).
- Item 2 differs: frames are not matched by serial. QEMU's display frames
  carry no guest serial to match against.
- Item 3 holds (agent 0.0.10). Before a present that moves, resizes or
  clears a listed window, the agent sends an `AtlasFrame` without it
  (`Reporter::before_present`), so its Zen window holds its last picture.
  It comes back once both buffers hold it at the new slot. `shown: false`
  is sent before the overlay goes. Checked with `seemlessctl agent atlas
  --check-pixels` (docs/testing/seamless.md round 5).
- Item 8 is built differently (2026-12-14). It does not depend on
  `AtlasFrame`. Every Zen process compares each window's crop of a new
  frame with what that window last presented, using a GPU pass, and draws
  only the windows that differ. This covers tier 1 and tier 2 alike. Method
  and numbers: docs/testing/zen-bench.md (`seemlessctl bench zen`).

Written 2026-12-13 for the WP5.4 design, so WP6.8 integrates without
changes to it. A host gets one window's pixels like this. It opens its own
`DisplayClient` on scanout 0, which is the atlas while the overlay is up
(S5). It receives `AtlasFrame` messages through its agent relay. Each of its
windows samples its `atlas_rect` from the matching frame. Nothing new crosses
between Seemless processes. Requirements:

1. **Logic lives where both paths reach it.** Put the frame matching, tier
   choice and drawing in `ZenSession`/`ZenCropView` and kit types
   (`ZenWindowModel`-style, pure), not in code only the main app runs. A host
   runs `ZenSession` with `Options.showOnly`. If tier 1 works in
   single-process Zen through that code, it works in hosts.
2. **`AtlasFrame` and the display frame arrive separately.** In a host, the
   IOSurface frame comes from its own `DisplayClient` and `AtlasFrame` comes
   one relay hop later. Match by serial, and tolerate either arriving
   first: keep the last few frames and messages, a few frames' worth. Never
   assume one stream orders the other.
3. **A window's pixels stay valid until it changes.** S5's present copies
   each changed window into both back buffers, so a window's rectangle holds
   its latest pixels in every presented buffer until a newer `AtlasEntry`
   for it. Keep that guarantee. A host that connects late gets the newest
   entry of every window at once (`AtlasLayout` in the relay: an
   `AtlasFrame` replayed after the window snapshot), and draws from the next
   frame.
4. **Allocation changes come as entries.** A resize or reallocation sends
   a new `AtlasEntry` (`atlas_rect`, `content_size`) for that window in the
   present that first shows it there. No separate "layout" message, or the
   relay must replay that too.
5. **Overlay state as an event.** Built as `AtlasFrame.shown` (WP5.4):
   no separate event; `AtlasFrame` is already forwarded.
6. **Agent-wide controls belong to the main app.** Starting or stopping
   capture, showing or hiding the overlay, and growing the guest display
   are decided once per VM, by the single-process `ZenSession` or the
   broker. Hosts run with `drivesDisplaySize = false`. A per-window request
   (for example, capture this window or not) is fine for hosts: give it a
   window `id`, and add it to `ZenHostPolicy.check` as an own-window request.
7. **No batching of `AtlasFrame`.** The relay forwards each one as it
   arrives. Measure the extra hop with `seemlessctl bench` when both land
   (CLAUDE.md: no performance change without numbers).
8. **Draw only what changed.** A host should skip display frames whose
   `AtlasFrame` has none of its own windows, so idle programs cost no GPU.
   Today's tier 2 draws on every frame.

Effects on WP6.8 once tier 1 lands:

- The cross-host guest-stack limit goes away: the atlas needs no raise
  before drawing.
- Minimised windows produce no frames. The Dock keeps the last picture.
- Each host maps the same IOSurface ring, shared memory, not copied.

Code: `kit/Sources/SeemlessKit/AppHost/` (`AppHost.swift`, `ZenRelay.swift`)
(identity, bundle writer, plan, policy, icon check, relays; tests in
`AppHostTests`), `app/Seemless/Zen/ZenBroker.swift` (main app) and
`app/Seemless/AppHost/` (host mode). Acceptance and results:
docs/testing/seamless.md "Per-app hosts".

## Programs view (agent 0.0.13, 2026-12-14)

The VM page has a **Programs** grid (owner request 2026-12-14: like
FineWine's program grid, in Seemless's own glass style), so programs are
started from the Mac, mostly while in Zen.

- **What it lists:** the guest's installed programs from `ListApps` (Start
  menu shortcuts of all users and the current user, and Store apps; docs/06
  "Session agent: programs"), validated by `GuestPrograms.validate`, with
  their icons (`GetIcon`, 256 px, cached per VM in
  `<vm>/program-icons/`). Search filters by name (every word, case and
  accents ignored), from the window toolbar's search field.
- **When:** loaded when the VM is running and again when Zen connects or
  leaves (no refresh button), retried about every 10 s until the agent
  answers (Windows still starting, nobody signed in). Placeholders
  for a stopped or paused VM, a quarantined VM with its agent off, tools
  older than 0.0.13 (`UNSUPPORTED`), and an empty search.
- **The agent channel serves one client.** The grid talks through whatever
  holds it: Zen (`ZenBroker`/`ZenSession`), or `ZenReturnWatcher` after a
  Zen → Desktop handover. Otherwise it opens a short connection of its own
  and closes it when done; loads and launches for a VM run one after the
  other (`AppModel.programWork`). A developer agent socket (Settings ▸ Developer,
  `seemlessctl developer --agent-socket`) replaces the VM's, as for Zen.
- **Click:** in Zen, `Launch` and the window feed does the rest: with
  per-app hosts the program becomes its own Mac app. While the desktop
  window waits for Zen to return, the watcher's connection launches and
  `ZenReturnWatcher` brings Zen back. Otherwise the grid's own connection
  waits for the window snapshot, launches, waits up to 10 s for a new
  program window, closes, and enters Zen, so Zen starts with the program on
  screen instead of handing over to the desktop first (WacOS VMs stay in
  the desktop window).
- **Page layout (owner, 2026-12-14: "It looks crowded", then "make the
  tabs for the views in the VMs to be setup similar to that of the
  FineWine app" and "can the app's icon entries be smaller"):** the VM's
  name, a row of chips under it, and the main action (Start or Show
  Display) on the right. The views are one segmented capsule in the
  toolbar, like FineWine's prefix page (written fresh, no FineWine code):
  **Programs** (default), **Settings** (the VM settings form inline, Save
  and Revert; read-only while running) and **Info** (state, running since,
  started by, agent, Windows build, tools, then hardware, boot, media,
  snapshots and files). The tab is remembered per VM in
  `vms/<name>/page.json` (`VMPagePreferences`, unknown values → Programs).
  Search (`.searchable`) and the filter menu show only on Programs; the
  "…" menu (start options, Zen, Show Display, pause, screenshot, tools,
  power) is always there. Chips (`VMChips.make`, tested): state with its
  dot (and "· Zen"), Windows edition and build ("Windows 11 Pro · 26300",
  edition from `image-build.json`, build from the agent's `GuestInfo`,
  else the image), "Agent 0.0.18", disk space used on the Mac, the
  graphics backend, "Quarantined", and the Seemless tools install notice
  (spinner while installing; a click dismisses a finished one). Guest
  text in chips is trimmed, refused with control characters and capped at
  64 characters. Programs load whatever tab is shown (the chips need the
  agent version). The grid has no card or chips: a quiet "Apps · 21 of 47"
  line, then tiles with a 48 pt icon and no plate, a two-line
  `.subheadline` name, columns 78–92 pt, and a hover highlight only.
- **Filters and sort** (`ProgramFilters.swift`, tested on the real 47-
  program list of the 'Windows 11' VM): **Apps** (default: everything but
  system tools), **Desktop Apps**, **Store Apps**, **Recently Used**,
  **System Tools**, **All**; counts show in the menu. Sort by name or by
  recent use. A program is a system tool when its id is a known-folder path
  in System32/SysWOW64/Windows (except an allowlist: cmd, PowerShell,
  Notepad, Paint, Calculator, Remote Desktop, Snipping Tool, Explorer…), a
  `Microsoft.AutoGenerated.*` id without PowerShell in its name, or Control
  Panel, Administrative Tools and Run. Recent use is recorded host-side
  when the app launches a program (at most 100 entries). Filter, sort and
  usage are saved per VM in `vms/<name>/programs.json` (D17: settings, not
  environment variables); unknown values fall back to the defaults.
- Code: `kit/Sources/SeemlessKit/Programs/GuestPrograms.swift`,
  `kit/Sources/SeemlessKit/Programs/ProgramFilters.swift`,
  `kit/Sources/SeemlessKit/Programs/VMPage.swift`, `app/Seemless/VMDetailView.swift`,
  `app/Seemless/ProgramsModel.swift`, `app/Seemless/ProgramsView.swift`;
  CLI `seemlessctl agent programs [--search w] [--icons dir] [--launch key|name]`.
  Check without clicks (D17 launch arguments): `open -n build/app/Seemless.app
  --args --root <root> --open select:<vm> --open-program Calculator`, then
  `lsappinfo list` shows the program's own Mac app (`calculatorapp.exe`).

## Log/Terminal page (owner, 2026-12-19; agent 0.0.30)

Owner: "monitor what the status of the OS is as it is booting, as well as
the ability to track the overall OS operations in real time in a separate
"Log"/"Terminal" section of the VM … a split view for the OS logs/events
(filterable by severity) and another view that shows terminal command
output. The terminal should be able to enter commands into Powershell as
the backing prompt."

- **Where:** a fourth view in the VM page's segmented toolbar group,
  after Info: **Log** (`VMPageTab.log`, SF Symbol `terminal`), remembered
  in `page.json` like the others. No search field or filter menu in the
  toolbar on this view; its own controls sit in the view.
- **Layout:** a vertical split: the log on top, the terminal below; the
  divider is draggable (SwiftUI `VSplitView`).
- **Log** (`VMActivityLog`, kit, tested): one list, newest at the bottom,
  each line with time, severity (icon and colour), source and text.
  Sources:
  - **Seemless** (host): the VM's start, pause, stop and crash as the app
    sees them, Zen starting and ending, tools updates (the tools install
    line), and agent connection changes.
  - **Boot** (`BootMonitor`, kit, sans-IO, tested): from the VM's start
    until someone is signed in, the steps the runner already names
    (`RunnerVMProgress`: starting, waiting for Windows), told apart by what
    the host can see without the guest's help: QEMU running → firmware and
    boot manager (only vCPU 0 runs, `BootProbe`) → Windows' kernel started
    (other vCPUs started) → the agent service answered (Windows services
    up) → the session agent answered (signed in; `SessionState.user`) →
    tools update if one runs → ready. A step that takes long gets a
    warning line (firmware > 60 s, as the runner's `showingScreen`).
  - **Windows** (events.v1, above): System and Application from the
    service, since boot (newest 1000) then live; Setup and the agent's own
    log lines (channel `Seemless`) when chosen in the view's channel menu.
  - Severity filter (a menu: Critical, Error, Warning, Information,
    Verbose; each level shows itself and everything more severe; saved per
    VM in `page.json`), a search field (every word, case ignored), Follow
    (keeps the newest line in view; scrolling up pauses it), Copy (the
    shown lines as text), Clear. Verbose asks the agent for verbose events
    (a new `WatchEvents`); the others filter on the Mac. At most 5000 lines
    kept per VM in memory; the log is not written to disk (diagnostics
    export is WP8.6).
- **Terminal** (`GuestShell`, `TerminalText`, kit, tested): PowerShell in
  the user's session, **unelevated** (D20), started when the view first
  shows a running VM whose agent has `shell.v1`. Output above, the prompt
  (`PS C:\Users\…>`) and a one-line input field below (⇧↩ for a new line,
  ↑/↓ for history, 200 commands per VM in memory). A command shows as it
  was entered, then its output; stderr in red; a spinner while it runs.
  Stop ends the shell and starts a new one; Clear empties the view. The
  shell ends when the VM stops or the agent restarts, and the view says so.
- **Connection:** the agent channel serves one client. The page uses
  whatever holds it (Zen's broker or session, or the watcher that brings
  Zen back): events and process output come through their event feeds
  (`onConsoleEvent`), requests through their client. With no holder (Zen
  off, desktop window only) the page opens a connection of its own while it
  is shown, and gives it up before Zen (or the return watcher) connects
  (`AppModel.releaseConsoleConnection`, awaited like the watcher). That
  connection holds the channel (`holdsChannel`), so the agent link, Shut
  Down, tools updates, notifications and the clipboard go over it
  meanwhile. Before sign-in, with nothing holding the channel, the boot
  steps come from a short Hello every 3 s (service only, or session too)
  and the kernel probe every 2 s while in the firmware. A new watch (new
  holder, agent restart, Verbose) asks for the backlog since boot again;
  lines already shown are dropped by record number (`GuestEventRepeats`).
- **Code:** kit `Console/` (`VMActivityLog`, `GuestEventLog`,
  `BootMonitor`, `TerminalText`, `GuestShell`); app `Console/`
  (`VMConsole`, `AppModel+Console`, `LogTerminalView`). Boot and Seemless
  lines are kept for VMs that have run since the app started, even with the
  page closed.
- **Quarantine:** a quarantined VM with its agent off has no Windows lines
  and no terminal (the view says why); Boot and Seemless lines still show.
- **Never:** nothing here types into Windows windows (real-input-only);
  the terminal's bytes go to PowerShell's stdin only.
- CLI: `seemlessctl agent events [--follow s] [--severity level]
  [--channel c]… [--since-boot]`, `seemlessctl agent shell [--command c]…`
  (interactive from stdin without `--command`), `seemlessctl vm boot-log
  --name <vm> [--timeout s]` (the Boot lines for a VM being started).
  Screenshot without clicks: `--open log:<vm>` (app launch argument).

## Notifications (notifications.v1, agent 0.0.15, 2026-12-14)

Owner request (2026-12-14): Windows toasts appear as macOS notifications.
Protocol and the guest side: docs/06 "Session agent: notifications".

- **Who posts.** With per-app hosts (the default) a toast whose program has
  a running host goes to that host (`ZenAgentRelay.deliver`), which posts it
  through its own `UNUserNotificationCenter`: the banner shows under the
  host's name and icon (`notepad.exe`). Otherwise (no host for that
  program, single-process Zen, or no Zen) Seemless posts it, with the
  program's icon (`GetIcon`, 64 px; else the toast's logo) attached. The
  title is the program's name as Windows shows it ("Notepad"), the
  subtitle the toast's first line, the body the rest. macOS asks once per
  posting app for permission (each host is its own app).
- **Where toasts come from.** Whatever holds the VM's agent channel for
  long (Zen's `ZenSession`, the per-app hosts' `ZenBroker`, the return
  watcher) passes the toast events to `NotificationBridge` (app), which
  watches on that connection and renews the watch every 15 s (an agent
  restart forgets it). Otherwise the bridge looks every 3 s with a short
  connection (watch, read the list, close), as the agent link does: the
  channel serves one client at a time. A VM whose agent lacks
  notifications.v1 is asked again after a minute.
- **What is posted** (`GuestNotificationCenter`, kit, tested): see docs/06
  "Host-side validation rules". In short: validated, one Mac notification
  per Windows id, first look posts only toasts younger than 60 s, duplicates
  within 5 s once, rate limited, withdrawn when Windows drops the toast,
  all withdrawn when the VM stops or the setting goes off.
- **Click.** Zen is entered if the VM is not in it; the program's Mac app
  (host) or Zen window comes forward; the guest opens the toast's sender
  (`ActivateNotification`: its window comes forward, or it starts) and
  drops the toast. A host's own banner: the host brings its window forward
  and sends `ActivateNotification` through its relay (allowed only for
  toasts given to it). Dismissing a banner drops the toast in Windows too.
  Windows exposes no way to run another app's toast action, so a toast that
  would open a particular document opens its app.
- **Limits.** A host that quit leaves its banners in Notification Center; a
  click on one then does nothing (the host bundle starts without launch
  arguments and quits). Toasts of senders without an AUMID get no icon;
  system senders (AutoPlay, Windows Security) have no program icon either,
  so they show the toast's logo or none.
- **AutoPlay for Seemless's own drives** (2026-12-15). Windows raises
  "SLFILE (D:) — Choose what to do with removable drive." for every USB
  disk, Seemless's launch drives (`SLRUN`, `SLFILE`) and game disks
  (`SLGAME`) included; they piled up in the guest's notification centre.
  The bridge recognises them (`Windows.SystemToast.AutoPlay`, title
  `<label> (<letter>:)`, `GuestNotifications.isSeemlessDriveAutoPlay`),
  posts nothing and dismisses them in Windows, old ones too. Other drives'
  toasts pass. Windows 11 offers no per-volume switch that works: the
  `CancelAutoplay\\Files` list, an `IQueryCancelAutoPlay` in the ROT
  (HKCU and HKLM registration) and a USB disk reported fixed all still
  raised the toast on wp42. With the VM's notifications turned off the
  bridge doesn't watch, so the toasts stay in Windows (Zen never shows
  them: they are not program windows). A console program inside Windows
  Terminal (PowerShell) has no window of its own: a click opens a new one.
- **Checked** (STATUS, 2026-12-14): guest and CLI live on 'Windows 11'
  (toasts arrive within about a second, activate and dismiss work). The
  Mac banners, permission prompt and click were not seen (no screen
  access).
- **Setting.** Per VM: VM ▸ Show Windows Notifications
  (`DisplayPreferences.notifications` in `display.json`, on by default;
  `seemlessctl zen --notifications on|off`). Applies within a poll; no
  environment switch (D17). In Windows: Settings ▸ Privacy & security ▸
  Notifications must allow notification access for desktop apps.
- Code: `guest/agent/crates/session/src/notifications.rs`, `win_notify.rs`;
  `kit/Sources/SeemlessKit/Notifications/GuestNotifications.swift`,
  `ZenRelay.swift` (deliver, withdraw, `checkNotification`);
  `app/Seemless/Notifications/` (`NotificationBridge`,
  `GuestNotificationPoster`), `AppHost/AppHostMain.swift`. CLI:
  `seemlessctl agent notifications [--follow s] [--activate id] [--dismiss id] [--icons dir]`.

## FineWine runner (D18, decided 2026-12-14)

Owner request: a Seemless VM can be chosen as a FineWine prefix's runner,
known only to FineWine. FineWine runs `seemless-finewine-runner` (inside the
bundle) once per launch; the app's runner broker starts or resumes the VM,
enters Zen and launches the program through the agent's `process.v1`
(agent 0.0.17), so the program appears as its own Mac app (per-app hosts) and
the runner exits with the program's exit code. Programs are installed in the
guest; FineWine's program list for such a prefix is the same `ListApps` list
the Programs grid shows. Several prefixes may share a VM; the VM is started
automatically and left running. Design, FineWine findings, owner decisions
and the pinned runner contract (§2A):
[spikes/finewine-runner.md](spikes/finewine-runner.md); work package WP6.9.

In the app (`app/Seemless/RunnerHost.swift`): the broker listens from
launch (a socket only this user can reach); a runner that finds no app
starts it with `--runner-broker` (no window brought forward). Zen stays
open with no window while a runner launch runs in the VM, or after the
runner started the VM, and while any runner request uses the VM (10 s
more after the last). A runner step that loses Zen's agent connection
before its program starts gets a fresh one and is tried again (spike
§2.6, `RunnerAgentLoss`). Quitting with FineWine programs running asks first
and ends them gracefully. Settings ▸ General ▸ FineWine ("Run FineWine
programs in a VM", off by default) writes or removes FineWine's runtime
file; at launch the app repoints a registration whose app copy is gone.

## WacOS VMs (experimental)

A VM set up with the WacOS shell (docs/03 "Optional: WacOS") has no Zen
mode for now: the app disables the Zen item and `enterZen` refuses
(`VMConfig.hasWacOS`). WacOS draws its own menu bar, Dock and Mac title
bars inside Windows, which would double up with the Mac's. The owner wants
Zen with WacOS after it is tested in desktop mode (roadmap WP5.8): the
window model would have to drop WacOS's bar and Dock windows and keep its
title bars off mirrored windows.

## Game mode (WP7.1, agent 0.0.23, 2026-12-15)

Owner: a full-screen Windows game shown in Zen goes full screen like a
native macOS game, and leaves full screen when the game leaves it or quits.
Logic: kit `ZenGameMode` and `ZenLetterbox`
(`kit/Sources/SeemlessKit/Zen/ZenGameMode.swift`, tests in
`ZenGameModeTests`); the app wires them in `ZenSession` and `ZenWindow`.

Owner, 2026-12-20: a full-screen game gets its own native macOS
full-screen Space, like FineWine's default "Mac full screen"
(FineWine `docs/project-information/23-behaving-like-a-mac-game.md`), and
the Windows desktop is never shown unless the user presses Show Display.

**Trigger.** The agent reports `FullscreenState { id, exclusive, in_front }`
for the fullscreen-class window (classification above; `id = 0` when there
is none). When that window has been in front for 500 ms, its Mac window
enters game mode. In front: the guest's foreground window, or the
front-most window in Windows' z-order (`in_front`, agent 0.0.32, re-sent
whenever it changes). A fullscreen window behind another one does not.

- Why `in_front` (2026-12-20): Rainbow Six Extraction started by
  FineWine's Play showed as a borderless window under the menu bar and
  behind the Dock, never in a Space. The game is started by a launcher
  chain (FineWine's Steam stand-in → Ubisoft's starter → Ubisoft Connect →
  game) while the Mac has FineWine in front, so Windows' foreground lock
  (or Zen's `Deactivate`, which parks the foreground on the agent's sink)
  keeps the foreground away from the game, though it covers the screen on
  top. The agent already counted such a window as in front for the atlas
  overlay (`game_in_front`); the hosts went by `ForegroundChanged` alone.
  Reproduced with `fullscreentest --no-activate` through the runner:
  `fullscreen window 3 … in front 1` with the foreground on window 1, game
  mode 0.5 s later (before: never). Not checked with the real game.
- A borderless window that reaches past the display's edges on every side
  counts as covering it too (0.0.32; before, the rectangle had to equal
  the display's).

- `exclusive` is true when the current display mode differs from the
  registry's (`EnumDisplaySettingsW`, current vs registry size): a game
  changed the display mode. Before 0.0.23 it was always false.
- The agent re-sends `FullscreenState` after every snapshot and whenever
  `exclusive` changes, so a client that connects late still hears of it.
- Per-app hosts: the main app's relay keeps the latest foreground,
  fullscreen and cursor state and replays it to a host that connects after
  the snapshot (`RelayGuestState`). A host always connects after its
  window appears, so without this the game's host never entered game mode.
  The game's own window gets the Space: its per-app host's Mac window, one
  per program.

**Presentation (tier 3).** The game's Mac window enters native macOS full
screen (its own Space; `fullScreenPrimary`, square corners, black
background) and draws the whole guest display letterboxed into the screen
with the aspect ratio kept (`ZenLetterbox.picture`). Clicks map back through
the letterbox (`guestPoint(fromView:)`, clamped to the picture). Hover hit
tests stop and the whole window passes input to the guest, still through
`RealInputGate` and the `seemless-input` monitor (relative mouse is WP7.2).

- **Upscaling.** When the guest picture is smaller than the letterbox in
  screen pixels by more than 10 % (`ZenLetterbox.upscaleThreshold`), it is
  upscaled with MetalFX's spatial scaler (perceptual) to the letterbox's
  pixel size, then drawn 1:1; otherwise it is drawn directly (bilinear).
  Example: an 800×600 guest on a 1512×982 pt Retina screen is upscaled to
  2619×1964 px. Machines without MetalFX draw directly.
- **Guest resolution.** On entry, for a borderless (not exclusive) game,
  Seemless asks the guest for the full-screen Space's size at the VM's
  scaling (`ZenLetterbox.guestDisplaySize` of `fullScreenArea`; with a
  picked VM resolution, that resolution: "Monitor resolution" above), and
  restores the previous size on leaving.
- **Camera housing** (2026-12-20). On a display with one the Space ends
  below it, as for every Mac app: full-screen windows are 1512×949 at y 33
  of 1512×982 on a 14-inch MacBook Pro (CGWindowList). Windows is asked for
  that area, not the whole screen (`ZenLetterbox.fullScreenArea`: the
  height minus the menu bar's band when `safeAreaInsets.top` > 0; minus
  the safe area rounded up plus 1 when the menu bar hides itself), so the
  picture fills the Space and a click maps to the same guest pixel. Before,
  the guest stayed 1512×982 and was letterboxed into 1512×949 (bars at the
  sides); a game that keeps its window at the display's size would have
  its clicks land low, as FineWine saw with Zenless Zone Zero. Guest
  heights are even (`DisplayResize.guestSize`), so at standard scaling
  Windows gets 1512×948 (half a point of bar); with Retina 3024×1898. It never fights a game: an exclusive game keeps its own mode; a
  window that loses fullscreen after our resize (the game didn't follow)
  is left within 3 s and never resized again in that run (`keepsDisplay`);
  a guest that ignored the last size request is not asked again.
- **The atlas overlay goes down while a game is in front** (agent 0.0.23).
  A display-sized window doesn't fit in the atlas, so the topmost overlay
  covered it in black: before 0.0.23 a full-screen game "never showed up"
  (owner, 2026-12-15). The agent hides the overlay while the fullscreen
  window is foreground or the front-most window (the Mac's `Deactivate`
  moves the guest focus to the agent's sink without a `ForegroundChanged`),
  leaves it out of the atlas targets, and shows the overlay again when the
  game leaves. Zen draws scanout 0 meanwhile.

**Leaving.** Game mode ends when the window closes, loses fullscreen or the
game quits; the Mac window leaves full screen and takes the game's window
as Windows has it now (`ZenWindow.finishLeavingGameMode` →
`followGuestFrame`: an app window's Mac frame otherwise never follows the
guest, and after a game went windowed through the runner the host's window
came out of full screen as the whole grown display, 1512×1964 at y −982).
Switching to another Mac app or guest window does not end it (the game
keeps its Space). The user can leave with the usual controls (⌃⌘F, the
green button, Window ▸ Exit Full Screen); as in FineWine the game then
stays out until it resizes its window (`WindowUpdated` with a new rect, or
an `exclusive` change) or stops being full screen, and View ▸ Enter Full
Screen enters again. The game keeps the Space-sized display meanwhile (an
ordinary Zen window of that size): putting the display back would resize
the game, which would count as the game resizing and enter again at once.
It goes back when the game leaves fullscreen or closes
(`ZenGameMode.Action.restoreDisplay`).

**macOS Game Mode** (2026-12-20). macOS turns Game Mode on for an app whose
bundle says it is a game (`LSApplicationCategoryType` =
`public.app-category.games`) while one of its windows is in a full-screen
Space, and reads the category when the app starts. Seemless's own
Info.plist stays "utilities"; per-app host bundles of games carry the
games category (`AppHostIdentity.infoPlist(game:)`). A host is a game's
when its program entered game mode before (recorded in
`app-hosts/<vm>/games.json`, `AppHostGames`) or its window is the agent's
fullscreen window when the host launches. A game that shows another window
first (a launcher window, a splash) and only then goes full screen runs its
first start without Game Mode; it is recorded then and has it from the next
start (a running host is not re-signed). Checked with Xcode's
`gamepolicyctl game-mode status` ("Game mode is on") while fullscreentest
was in its Space through the runner. Single-process Zen (per-app hosts
off) has no Game Mode: its windows belong to Seemless.
During the full-screen animation no `SetWindowRect` is sent: the animation
is a live resize, and a work-area-sized rect sent back to the game ended
game mode at once in the first runs.

**Known limits.** macOS only switches the user to the new Space when the
host app may activate itself; a per-app host started in the background
could enter full screen on its Space without moving the user there (in the
2026-12-20 runner checks, with FineWine in front, macOS did switch: the
current Space was the full-screen one). With per-app hosts, the main app's
relay doesn't see a user leaving full screen in a host, so the guest keeps
the Space-sized display until the game leaves fullscreen (the same as the
single-process rule above, by a different route). Not built from
FineWine's list: a game minimising itself in its Space, an owned overlay
window of another process in the game's Space, Metal HUD.

## Mode transitions

| From → To | Trigger |
|-----------|---------|
| Seamless → Game | Agent reports a fullscreen-class window on display 1 that is foreground for more than 500 ms (built in WP7.1, `ZenGameMode`), or the user enters full screen on that window (View ▸ Enter Full Screen, ⌃⌘F, the green button) |
| Game → Seamless | That window closes, loses fullscreen (after a 3 s grace while a resize we asked for settles), the game quits, or the user leaves full screen with the usual macOS controls (respected until the game leaves fullscreen) |
| Seamless ↔ Desktop | User toggle. Desktop mode shows scanout 0 in one window; the agent stops captures to save GPU |
| Start → no window | Owner, 2026-12-20: starting a VM (Start, Start Paused, `--open start:<vm>`) exports its screen and opens **no** desktop window; the VM page's Show Display (button, "…" menu, Machine menu, the sidebar's context menu) opens it. The window still opens by itself only when the start needs the person at the screen: Start in Firmware Setup and Start from Installer Media (boot keys), and the first run's start after the unattended install (Windows' licence page; `AppModel.start(showWindow:)`). Unchanged: `--open display:<vm>`, Open in Seemless (an installer the person wants to see), Zen → Desktop handover, FineWine's runner showing a VM's screen when Windows hasn't started (`RunnerZenHold` still keeps runner work windowless) |
| Zen → Desktop | The guest closed its last app window (owner, 2026-11-24: "Closing all the running programs that have windows in Zen mode should cause the VM to show the full windows desktop view"). Open app windows went from some to none and stayed none for 1 s (an app that swaps a splash screen for its main window, or closes one window and opens the next, does not flip; 300 ms until 2026-12-13, when Run → Notepad flipped). Minimised windows still count as open. Entering Zen with no program open shows the desktop the same way (owner, 2026-12-13; `ZenLastWindowWatch.firstSnapshot`). It never fires when the agent is lost or restarts, when QMP closes, or on Exit Zen. **Runner work never opens the desktop window** (owner's first real Play, 2026-12-15): while FineWine's runner started the VM, entered Zen for it or runs a program in it, Zen stays on with no window (`RunnerZenHold`). Before, Zen gave way after 1 s between runner requests (`run-file` copying, `channel`, `play` mounting), the runner's next poll entered Zen again, and the desktop window flashed every ~2 s while the request waited. Show Display or Exit Zen ends the hold for Zen the runner entered; the VM stopping ends it. A desktop window that finishes opening while Zen is on or starting closes again (Zen keeps the screen and the input connection) Zen ends with no alert, closes its input connection, then the desktop window opens (the Show Display path). Logic: `ZenLastWindowWatch` and `ZenWindowModel.hasOpenAppWindows` |
| Desktop → Zen (Zen stays on) | Owner, 2026-12-13: Zen, once entered, stays on until the user leaves it. After a Zen → Desktop handover, `ZenReturnWatcher` holds the agent channel and follows the window list. When a program window has stayed open for 500 ms (`ZenReturnWatch`; a splash that closes at once does not count), Zen comes back with that window in front. Exit Zen, Show Display and closing the desktop window turn this off. Within Zen, closing the focused program focuses the front-most remaining open Zen window, not the Seemless main window. Verified on wp42: Notepad in Zen → Alt+F4 → desktop window → Win+R, `notepad` → back in Zen with Notepad in front |
| Any → "Agent lost" | No heartbeat for 3 s: host falls back to desktop mode with a banner, so the user is never left with no way to see Windows. **Z1 (2026-11-24):** with no desktop mode window yet, Zen ends with an alert "The Windows agent stopped responding." It also ends, silently, when QMP closes (the VM stopped) |

## Readiness and build order (2026-11-24)

| Piece | State |
|-------|-------|
| Desktop pixels on the Mac | **Ready (WP3.1).** `-display seemless` hands scanout 0 to the app as an IOSurface ring (Metal source with the 3D driver), plus cursor shape and pointer position. SeemlessKit's `DisplayClient` receives it. It supports up to 4 heads, but viogpu3d drives only one (S5), so the atlas shares scanout 0 |
| Input to the guest | **Ready for absolute pointer and keys**: QMP `input-send-event` (S3 measured a ~1 ms round trip). `PointerFocus`/`Activate` need the agent |
| Window messages | **Schema and host client ready (WP4.1):** `WindowSnapshot/Added/Updated/Removed`, `PointerFocus`, `Activate/Activated`, `Deactivate`, `SetWindowRect`, `WindowCommand`, `HitTest`. The mock agent can script them today |
| Clipboard | **Mac → Windows built (WP4.5a, agent 0.0.29, 2026-12-19)**: text and PNG pushed while a guest window is frontmost (docs/06 "Session agent: clipboard"); Windows → Mac is WP4.5b |
| Real window rectangles from Windows | **Ready (WP5.2, 2026-12-13).** The session agent enumerates top-level windows, hooks WinEvents and sends `windows.v1` through the service; Zen uses the VM's agent channel. `HitTest` walks child windows under the point (modern captions are child windows). Verified on wp42 |
| Per-window pixels (tier 1, atlas) | **Proven by S5 (2026-12-13), with a changed design:** WGC works on viogpu3d with no border or prompt; the atlas is an overlay on scanout 0 because the driver has one output. No alpha through the scanout. **Built (WP5.4, 2026-12-13):** `capture` crate + `atlas.v1`, host `ZenAtlas`; two overlapping live windows drawn from their slots on VM "Windows 11" (docs/testing/seamless.md round 5) |
| 3D driver in the guest | **Ready:** UTM v0.6, D3D11 at FL 11_1. The reset abort is fixed. VM `wp31` has it |

Tier 2's limit applies to Zen as it does to seamless. A crop shows whatever
is on top in the guest, so overlapping guest windows bleed into each other.
The "raise on pointer enter" rule hides that for the window under the
cursor, not for windows the user is only looking at. Tier 2 is good for
bring-up and as a fallback. Zen as a daily mode needs tier 1.

Build order:

1. **Z1, host Zen window on tier 2, driven by the mock agent.** Built
   2026-11-24. Mechanics are verified on the firmware VM: a mock-agent window
   at (40,30) 520×300 appeared as a chrome-less Mac window showing exactly
   that crop of the UEFI shell. Notepad acceptance is waiting for a Windows
   VM that boots. Code: `kit/Sources/SeemlessKit/Zen/`
   (`ZenWindowModel`, `ZenGeometry`, `GuestInput`, `GuestKeyMap`) and
   `app/Seemless/Zen/` (`ZenWindow`, `ZenCropView`, `ZenRenderer`,
   `ZenSession`). The entry point is Machine ▸ Enter Zen Mode (Preview)
   (Ctrl-Cmd-Z).
   - `WindowModel` (pure Swift, tests).
   - `ZenWindow`: the borderless subclass above.
   - `WindowBridge`, which crops scanout 0 per window with a Metal layer
     sampling the IOSurface sub-rect.
   - Absolute pointer and keys through QMP.
   - A mock-agent script whose window rectangles match a real Notepad
     placed at a known position in `wp31`.
   - Acceptance: Notepad appears as its own chrome-less Mac window, with the
     desktop hidden, and can be typed into.
2. **Z2, the real window feed:** WP4.2 (agent skeleton over vioserial) plus
   WP5.1 (enumeration, classification). Z1 then runs on real rectangles.
   **Done 2026-12-13 (WP5.2):** Notepad, Explorer and Notepad's Open dialog
   showed as separate Zen windows on wp42; Mac-only title-bar drags and
   edge resize requests reach Windows. A press-and-drag faster
   than the hover hit test still goes to Windows. Zen now asks the guest
   for a display covering the Mac's usable area plus the taskbar
   (`ZenGeometry.guestDisplaySize`), so windows can grow to the full
   screen; this needs viogpu3d (the basic display driver ignores it).
   Overlapping programs: a Mac click or focus raises the window in the
   guest before the click (`PointerFocus`), and a window covered in the
   guest keeps its last picture (`ZenGuestStack`) until tier 1 (Z4).
3. **Z3, input and focus correctness (WP5.3):** `PointerFocus` raise,
   `Activate` handshake, `Deactivate` to a hidden agent window, stuck keys,
   and native cursor shapes from `CursorShape` (the Windows pointer stays
   hidden from Z1 on). **Done 2026-12-13:** see "Input model" 3–5 and
   `docs/testing/seamless.md` round 4 (wp42, Notepad under Explorer).
   - **Z3b, clipboard (WP4.5):** text first, then RTF, HTML and images. It
     is gated on a Zen window or Mac app being key. Mac → Windows text and
     PNG built 2026-12-19 (WP4.5a, a push rather than a lazy fetch: docs/06
     "Session agent: clipboard"); Windows → Mac is WP4.5b.
4. **Z4, tier 1 atlas (S5 → WP5.4):** overlapping windows stay separate,
   with real corner alpha.
   - **Window behaviour, host side** (pulled forward from Z5, 2026-11-24):
     - Mac corners, native drag from the Windows title bar (hover
       `HitTest`, `performDrag`, `SetWindowRect`) and native edge resize.
     - Dock minimise and restore, maximise following the guest, and Cmd-W
       / Cmd-M as `WindowCommand`.
     - **Verified on `fw`:** the guest-side sequence (move, minimise,
       restore, maximise, close) is followed with no echoes; rounded
       corners seen; real hover reached the agent as `HitTest`.
     - **Bug-testing round, 2026-11-24** (`docs/testing/seamless.md`):
       11 host bugs fixed on `fw`, then the owner tried a real Notepad on a
       fresh Windows VM (`zen1`). From that: moves became Mac-only, resize
       became live and unstretched, the guest window is kept in the work
       area, and the Windows cursor is hidden in the guest. Typing, clicks,
       Mac-only drag and live resize were tried by the owner on Notepad.
     - **Stand-in for the agent, testing only:** `proto/mock/zen-guest-helper.ps1`
       runs in the guest, reports one app's real windows and applies size and
       window commands over the user-mode network; `seemlessctl mock-agent`
       relays it with `"guestHelper": {"port": 47800}`
       (`proto/mock/notepad-live.json`, protocol `GuestHelperMessage`).
     - `seemlessctl mock-agent` scripts can enable
       `"windowManager": {"width": …, "height": …}`, a simulated Windows
       window manager (`SimulatedWindowManager`) that answers `HitTest` like
       a Windows 11 frame and applies `SetWindowRect` / `WindowCommand`.
5. **Z5, window life (WP5.5/5.7):** minimise, maximise and close mapping,
   transients as non-activating panels placed at their owner's offset.
6. **Z6, native identity (WP6.8, "Per-app host processes"):** Dock tile with the Windows app's
   icon (an owner requirement, "App identity on the Mac side"), menu-bar
   name and Cmd-Tab entry per Windows app. **Host side built 2026-12-13**
   and checked with the mock agent; the agent's `GetIcon` landed in WP6.8b
   (agent 0.0.11, 2026-12-14), so Dock tiles show the programs' own icons.

## Edge cases to keep a test list for

Splash screens; windows that appear then immediately resize; borderless
custom-chrome apps (Electron, Steam, Spotify); layered/transparent windows;
always-on-top windows; system-modal dialogs; drag-and-drop feedback windows;
apps that create hundreds of hidden top-level windows; DPI-unaware apps
(bitmap-scaled by DWM, still captured correctly); UWP/WinUI apps hosted in
`ApplicationFrameHost` (cloaked CoreWindows); console windows (`conhost` vs
Windows Terminal); windows on other virtual desktops (cloaked); crash dialogs;
the Windows lock screen appearing unexpectedly; Print dialogs; file pickers.
