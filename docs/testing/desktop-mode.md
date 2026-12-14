# Desktop mode and first run (Preview 1 P2)

Acceptance for WP3.4 (fresh user → working desktop mode without Terminal)
and WP3.2 (type in Notepad; resize changes the guest resolution), plus
WP3.5's audio and scaling. Screenshots are in `build/p2/shots/` (not
committed: Microsoft wallpaper and licence text).

## Driving the app without clicks (D17, 2026-12-14)

The app reads no environment variables (docs/01 D17). Checks drive it with
typed launch arguments the app parses itself (`AppLaunchArguments` in kit,
tested in `AppSettingsTests`) and with Settings. Pass them after `--args`,
or after `--` to `scripts/build-app.sh --open`:

```bash
open -n build/app/Seemless.app --args --root /tmp/sl-p2 --open welcome --firstrun-iso /path/win.iso --firstrun-profile lean --firstrun-go
```

| Was (removed) | Now | Kind |
|---------------|-----|------|
| `SEEMLESS_OPEN=<action>` | `--open welcome\|welcome-setup\|new-vm\|new-vm-automatic\|new-vm-about\|select:<vm>\|screenshot:<vm>\|display:<vm>\|zen:<vm>` | one-shot launch argument |
| `SEEMLESS_FIRSTRUN_ISO/_PROFILE/_GO=1` | `--firstrun-iso <path>`, `--firstrun-profile lean\|leanXbox\|fat`, `--firstrun-go` | one-shot launch argument |
| `SEEMLESS_DISPLAY_TYPE/_RESIZE/_FULLSCREEN=1/_KEYS/_DELAY` | `--display-type <script>`, `--display-resize WxH`, `--display-fullscreen`, `--display-keys <combo>`, `--display-delay <s>` | one-shot launch argument |
| `SEEMLESS_DISPLAY_SCALE` | `--display-scale <points per guest pixel>` (the VM's display preference otherwise) | one-shot launch argument |
| `SEEMLESS_DISPLAY_LOG` | Settings ▸ Developer ▸ Log display size requests, or `--display-log` | setting + launch override |
| `SEEMLESS_ROOT` | Settings ▸ General ▸ Storage folder (next launch), or `--root <dir>` | setting + launch override |
| `SEEMLESS_SCREENSHOT_DIR` | Settings ▸ General ▸ Screenshots, or `--screenshot-dir <dir>` | setting + launch override |
| `SEEMLESS_PREFIX`, `SEEMLESS_IMAGE_ASSETS`, `SEEMLESS_GUEST_DRIVERS` | Settings ▸ Developer ▸ Host stack / Image assets / Guest drivers folder, or `--prefix`, `--image-assets`, `--guest-drivers` | setting + launch override |
| `SEEMLESS_DRIVERS_URL` | Settings ▸ Developer ▸ Driver download URL, or `--drivers-url <url>` | setting + launch override |

Why the split: the automation hooks act once and are never stored, so a
test run cannot leave the app opening a sheet or installing Windows at
every launch; real settings live in Settings (the app's user defaults,
`AppPreferences`), and the launch argument of the same name overrides
them for one launch so scripts can use a throwaway root or a relocated
bundle. A launch argument wins over the setting, the setting over the
default (`AppLocations.resolve`). Unknown or invalid `--` arguments are
ignored and logged (`Seemless: ignored launch argument: …`). The rounds
below predate this and name the variables they used then.

## Round 1: 2026-11-24, VM "Windows 11" under `build/p2/root`

**How it was driven:** nobody clicked the app's buttons. The flow ran
through developer switches that set the same state the buttons set:
`SEEMLESS_FIRSTRUN_ISO`, `_PROFILE=lean`, `_GO=1` (now `--firstrun-iso`,
`--firstrun-profile lean`, `--firstrun-go`). Keys went through the
desktop window as synthetic `NSEvent`s (`SEEMLESS_DISPLAY_TYPE`, now with
`{cmd}`, `{cmd+a}`, `{shift+h}` chords), with resize, full screen and Send
Keys run by their switches. **The owner accepted Microsoft's licence by
clicking Accept in the desktop window**: the first real-pointer use of the
window. Results were checked with `seemlessctl screenshot` and window
captures.

| Check | Result |
|-------|--------|
| Welcome on an empty library | Shown; requirements all met on this Mac (Apple silicon, macOS 27.3, 799 GB free, components, drivers `netkvm, viogpu3d, vioser`) (`welcome1.png`) |
| Install from the ISO (`Windows11_Client_arm64_en-us_26300_9457.iso`, Lean) | Stages advanced in the app (`install1.png`); `FIRSTBOOT_OK`, `licenseAcceptedOnHost: false`, about 10 min; no QEMU window (exported display); viogpu3d already drove the screen during first boot (`source=metal`) |
| Start after install | Automatic; desktop window opened with the licence bar (`firststart.png`); the app shows "Next: accept the licence in Windows" (`install2.png`) |
| Licence | Windows showed "Please review the License Agreement" (`oobe.png`); **accepted by the owner** in the window, then auto-logon to the desktop (`desk.png`) |
| Typing in Notepad | Lone ⌘ tap → Start, `notepad` ↵, `hello from seemless 123`, Shift-h `ello` Shift-w `orld`, ⌘A → Ctrl-A selected all: "36 of 36 characters" (`notepad.png`) |
| Resize → guest resolution | Window content 1280×720 pt → `requested 1280x720 (255x143 mm)`, guest 1280×720 within a second, window filled with no bars (`resize.png`, `resize-win.png`). Opening the window restored a saved frame and asked for 1024×804 by itself, also applied |
| Full screen + Retina scaling | Guest 3024×1898 (native pixels) (`fs.png`). Windows stayed at 100 % scale (tiny UI): Retina needs 200 % set in Windows until the agent sets DPI |
| Send Keys ▸ Ctrl-Alt-Delete | Windows security screen (`cad.png`); Alt-F4 closed Task Manager |
| Audio device | Sound panel: "Speakers, 2- Audio Device, Default Device" (`sound.png`) |
| Audible audio | **Pass**: the owner heard the Windows speaker test on the Mac ("audio is good") |

**Found:** typing into the Ctrl-Alt-Delete screen right after Escape
selected Task Manager (keys arrived before the screen closed). Test-script
timing only; nothing in the product.

**Not verified by a person:** dragging the window edge (`windowDidEndLiveResize`
path; the switch calls the same request), the green button / Ctrl-Cmd-F,
the Display menu's own items (the switches call the same methods), real
keyboard shortcuts, the PC keyboard style, and clicking through the
welcome flow.

## Guest driver download (owner Q13): 2026-12-14

The first run downloads UTM's signed `viogpu3d` (v0.6,
`viogpu3d-arm64x-signed.zip`, SHA-256 `723131a1…`) into
`<root>/guest-drivers` instead of the app shipping it. The requirement row
"3D graphics driver for Windows" shows a progress bar while it downloads,
the error and **Try Again** when it fails; Install Windows waits for a
running download and otherwise goes ahead with basic graphics.

**How it was driven:** the debug app copied outside the repository (so the
developer's `build/guest-drivers` is not found), `SEEMLESS_PREFIX` and
`SEEMLESS_IMAGE_ASSETS` pointing at the repo, `SEEMLESS_OPEN=welcome`, a
new empty `SEEMLESS_ROOT`, and `SEEMLESS_DRIVERS_URL` pointing at a local
`python3 -m http.server` serving S2's copy of the release zip (same bytes,
same hash). Today the same run is `--prefix`, `--image-assets`,
`--open welcome`, `--root` and `--drivers-url`. Results from the app's log and the root's files. **Not
visually checked:** this session has no screen-recording permission, so
the progress bar and error text on screen were not seen.

| Check | Result |
|-------|--------|
| Clean root, server up | `downloading v0.6 from http://127.0.0.1:8765/…`, then `installed v0.6 (sha256 723131a1…c75425f verified)` 0.15 s later; `<root>/guest-drivers/viogpu3d` (13 files) + `.release`; no partial file left |
| Clean root, offline (`SEEMLESS_DRIVERS_URL=http://127.0.0.1:1/…`) | `download failed: Seemless could not reach 127.0.0.1 to download the graphics driver (the server could not be reached). Check that this Mac is online, then try again.`; nothing installed; one attempt only (a repeat on view re-appear was found and fixed) |
| From GitHub, app (owner's OK, 2026-12-14): clean root, no URL override | `downloading v0.6 from https://github.com/utmapp/viogpu-wddm/releases/download/v0.6/viogpu3d-arm64x-signed.zip`, then `installed v0.6 (sha256 723131a1…c75425f verified)` 0.7 s later (through GitHub's redirect); 13 files, `.release` names the GitHub URL, no partial file left |
| From GitHub, `seemlessctl drivers fetch --root <throwaway>` | 2,784,710 bytes in 0.8 s, verified, installed; files identical (`diff -r`) to S2's `build/s3/drivers/viogpu3d` |

Resume, hash mismatch, HTTP errors, an oversize body and a bad archive are
covered by `GuestDriverDownloadTests` (a fixture HTTP server on 127.0.0.1).
