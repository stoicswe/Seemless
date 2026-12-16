# 03 — Windows image pipeline

Goal: turn a stock Windows 11 ARM64 ISO supplied by the user into a sealed,
minimal golden image (`base.qcow2`) with our drivers and agent installed,
without the user seeing Windows Setup.

## What Tiny11 Builder is today (checked 2026-11-23)

- `ntdevlabs/tiny11builder` default branch is `winui-preview`. It is now a
  **WinUI 3 / C# Windows desktop app** (v0.2.0) with a `Tiny11Builder.Core`
  library, plus the original `tiny11maker.ps1` / `tiny11Coremaker.ps1`.
- It **only runs on Windows** (Windows 10 2004+ host). It drives Microsoft's
  DISM and `oscdimg` (from the ADK), which do not exist on macOS.
- It supports x64 **and ARM64** images, Windows 11 22H2 and newer.
- Three modes:
  - **Tiny11**: removes bundled apps, Edge/WebView2 and OneDrive binaries;
    applies hardware-check, reserved-storage and auto-encryption settings.
    Keeps Windows Update, Defender, WinRE, Store and shared runtimes.
  - **Tiny11 Core**: also deletes most of WinSxS, removes WinRE, disables
    Update and Defender. Unserviceable; "disposable test VMs" only.
  - **Custom**: pick removal groups; recipes are JSON (`recipes/cd700-custom.json`
    shows the schema and option ids such as `xbox`, `edge`, `onedrive`,
    `copilot`, `widgets`, `hardware-bypass`, `reserved-storage`, `remove-wow64`).
- **It has no licence.** Its own `NOTICE.md` says the upstream checkout
  contains no licence file and that a public repository alone does not grant
  redistribution rights.

Consequences for us:

1. We cannot run it on the Mac host.
2. We must not copy its code or bundle its binaries. We may use its documented
   behaviour as a reference for *what* to remove, and we can let users bring
   an ISO they built with it. Ask the author about licensing before release
   (tracked in [10-risks-licensing.md](10-risks-licensing.md)).

## Strategy

Three supported inputs, in order of implementation:

| Path | Input | How the Tiny11 result is achieved | Status |
|------|-------|-----------------------------------|--------|
| **A. Apply-time debloat** (default) | Stock Microsoft ARM64 ISO | Our script runs inside the ISO's own WinPE, applies `install.wim` with DISM, then removes the Tiny11 set offline with the same DISM | D8, spike S4 |
| **B. Bring your own Tiny11 ISO** | ISO the user built with Tiny11 Builder on a Windows machine | Already debloated; we only do apply + driver/agent injection | Cheap once A exists |
| **C. Builder VM** | Stock ISO | Install stock Windows in a throwaway VM, run the real Tiny11 Builder ARM64 inside it with a recipe, export the ISO, then path B | Later, only if exact Tiny11 fidelity is demanded |

Never use **Tiny11 Core** as our base: games and apps need Windows Update,
servicing, the component store (for .NET, DirectX optional features, language
packs) and WOW64/Prism. Our recipe is "Tiny11 regular, plus gaming keeps".

### Why path A works on macOS with no Microsoft tools on the host

The ISO boots into WinPE, which already contains `dism.exe`, `diskpart`,
`reg.exe`, `bcdboot` and `cmd`. Windows Setup supports an answer file whose
`windowsPE` pass can run commands (`RunSynchronous`) before Setup's own UI
does anything. We attach a second, tiny volume labelled for answer-file
discovery that carries `autounattend.xml`, our script, our drivers and our
agent. The script does the whole installation itself and reboots, so Setup's
hardware checks, edition picker, EULA and OOBE-account screens never appear.

Because the system disk is NVMe (inbox driver) and the display is ramfb/GOP,
WinPE needs no injected drivers.

> This flow is the main unverified assumption in the image pipeline.
> Spike S4 must prove: (1) the `windowsPE` `RunSynchronous` hook fires on
> 24H2+ ARM64 media (which uses the newer SetupHost flow; Tiny11 Builder's
> notes mention falling back to the legacy `sources\setup.exe`), and
> (2) a DISM-applied, offline-debloated image boots to a desktop. Fallback if
> (1) fails: build a custom boot path on the host by writing our own
> `winpeshl.ini` into `boot.wim` with `wimlib` (open source, runs on macOS).

## Implementation status (2026-11-23)

Built and tested on the Mac without Windows media (`seemlessctl image …`,
`kit/Sources/SeemlessKit/Image/`, `image/`):

- Stage 2 inspect: WIM/ESD catalogue parser (no Microsoft tools); ISO mounted
  read-only with `hdiutil`.
- Stage 3 payload: MBR + FAT32 raw disk built with `hdiutil`/`diskutil` (no
  root), `.cmd` files converted to CRLF, `autounattend.xml` at the root.
  The payload is **writable**: the guest leaves `seemless/result/` (logs,
  status, DISM inventories) there for the host to collect after power-off.
- Stage 5 orchestration: VM with the ISO and payload as USB drives, network
  off, Space pressed for 40 s to get past "Press any key to boot from CD".
- Licence: Windows' licence page is shown during OOBE unless the user passes
  `--accept-windows-license` (an explicit statement by them). Never accepted
  on the user's behalf.
- Account password generated on the host, stored in the Keychain (service
  `app.seemless.windows-account`, account = VM name), deleted with the VM.

S4 on real media (build 26300 ARM64, 2026-11-23, `docs/spikes/S4-unattended-install.md`):
the `windowsPE` `RunSynchronous` hook works (no `winpeshl.ini` fallback);
`apply.cmd` through `firstboot.cmd` runs unattended in about 5 minutes.
WinPE has no `findstr`, so scripts parse text with `for /f` only.
SetupComplete runs **before** OOBE: the build VM powers off before OOBE, and
OOBE (licence page, then the unattended account) runs on the user's first
start; the answer file is deleted at first logon, not in `firstboot.cmd`.
Not yet observed: OOBE after the licence page. Recipes `seemless-default`
and `seemless-gaming` exist (WP2.3), written from the build-26300 inventory;
both delete the Edge browser (WebView2 and EdgeUpdate stay); users install
a browser with "Open in Seemless" (docs/07).

## Pipeline stages

`seemlessctl image build --iso <path> --recipe seemless-gaming` runs:

| # | Stage | Where | Detail |
|---|-------|-------|--------|
| 1 | **Acquire** | Host | User picks an ISO, or we open Microsoft's ARM64 download page. Do not scrape or automate around Microsoft's session-gated links in v1 |
| 2 | **Inspect** | Host | Read the ISO (UDF) with a small reader or `hdiutil`; parse `sources/install.wim|esd` XML header for architecture, build, editions, languages. Reject non-ARM64, pre-22H2, Server. Warn on Home edition (no RDP/Group Policy; fine otherwise) |
| 3 | **Stage payload** | Host | Build `seemless-setup.img` (FAT/exFAT or ISO9660) containing `autounattend.xml`, `apply.cmd`, the recipe rendered to plain command lists, `drivers\`, `agent\`, `unattend-oobe.xml`, `firstboot.cmd` |
| 4 | **Create disk** | Host | `qemu-img create -f qcow2 base.qcow2 <size>` (default 64 GiB, sparse) |
| 5 | **WinPE apply** | Guest (WinPE) | See "apply.cmd" below. Headless; progress reported to host over a serial port |
| 6 | **First boot** | Guest | Specialize + OOBE driven by `unattend.xml`; `firstboot.cmd` finishes online-only removals and installs the agent service; the service downloads the Microsoft runtimes (WebView2, VC++ ARM64/x64, DirectX) from Microsoft once the VM has a network (Q7, docs/06 "Runtimes") |
| 7 | **Seal** | Guest → host | Cleanup, optional `compact /compactos:always`, TRIM, clean shutdown; host converts/compacts (`qemu-img convert -c` optional), writes `manifest.json`, marks image read-only |

The builder VM runs with the same runtime as 02 but with: both ISOs attached
as USB/NVMe CD-ROMs, no network (keeps Setup from pulling updates and avoids
the Microsoft-account requirement), an extra `-serial` chardev for progress,
and desktop-mode display hidden unless `--debug-display`.

Total time target: under 20 minutes on an M3.

## `apply.cmd` (WinPE phase)

Plain batch; WinPE has no PowerShell.

1. Find our payload volume and the Windows media by marker files.
2. `diskpart`: GPT; EFI system partition (260 MB FAT32), MSR (16 MB),
   Windows (rest, NTFS). No recovery partition in v1 (see "WinRE" below).
3. `dism /Apply-Image /ImageFile:<media>\sources\install.wim /Index:<n> /ApplyDir:W:\`
   (`/Compact` if the recipe says so). Handle `install.esd` too.
4. Offline servicing against `/Image:W:\`, driven by the rendered recipe:
   - `dism /Get-ProvisionedAppxPackages` → match by package-name prefix →
     `dism /Remove-ProvisionedAppxPackage`
   - `dism /Remove-Capability`, `/Remove-Package`, `/Disable-Feature` for
     listed capabilities/features
   - Delete Edge, EdgeWebView (see keeps), OneDrive setup payloads by path
   - `reg load` the offline `SOFTWARE`, `SYSTEM`, `DEFAULT`, `NTUSER.DAT`
     hives; apply policy keys; `reg unload`
   - Remove listed scheduled-task XML files/registry entries
5. `dism /Image:W:\ /Add-Driver /Driver:<payload>\drivers /Recurse`
   (netkvm, vioserial, viofs, viogpu3d + Triton UMD, viosnd…).
6. Copy `agent\` to `W:\Program Files\Seemless\`; copy `unattend-oobe.xml` to
   `W:\Windows\Panther\unattend.xml`; copy `firstboot.cmd` and register it via
   `SetupComplete.cmd` (`W:\Windows\Setup\Scripts\`).
7. `bcdboot W:\Windows /s S: /f UEFI`; if drivers are test-signed,
   `bcdedit /store ... /set {default} testsigning on` (D12).
8. Write a result code to the progress serial port; `wpeutil shutdown`.

Every step logs to the serial port in a line protocol
(`STAGE <name>`, `PROGRESS <0-100>`, `ERROR <code> <text>`) so the host can
show progress and fail fast.

## Recipe format

A recipe is a directory `image/recipes/<name>/` of plain lists that
`apply.cmd` reads directly in WinPE (no JSON parser there): `remove-appx.txt`
(name prefixes), `remove-capabilities.txt`, `disable-features.txt`,
`delete-paths.txt`, `registry/*.reg` against the offline hives. Format,
rules and the current recipes: `image/recipes/README.md`. (An earlier draft
of this doc proposed JSON; the directory format replaced it in M2 because
WinPE has only cmd.)

Lists come from enumerating a real ARM64 image (`dism
/Get-ProvisionedAppxPackages`, `/Get-Capabilities`, `/Get-Features`, saved
under `image/recipes/inventory/<build>/`) and are checked against it by
`RecipeTests`. Do not hand-write lists from memory. Entries absent from a
given build are skipped and logged, never fatal.

### Removal groups (default recipe)

Consumer apps (Clipchamp, News, Weather, Solitaire, Teams, Outlook, Phone
Link, Feedback Hub, Maps, Media Player/Movies, Dev Home, Copilot app, Quick
Assist, Sticky Notes, To Do, Power Automate, Family), OneDrive, Edge browser,
widgets, ads/suggestions/consumer features, telemetry level to minimum,
reserved storage off, BitLocker auto-device-encryption off, hibernation file
off (unless S6 picks guest hibernate), search indexing of non-profile
locations off, System Restore off.

### Gaming and compatibility keeps (deviations from Tiny11)

| Keep | Why |
|------|-----|
| WOW64 and Prism emulation components | Every x86/x64 app |
| Component store, Windows Update, servicing stack | .NET, optional features, security |
| Defender | Keep on by default, add exclusions for the shared-folder mount; offer "performance mode" off switch later |
| Microsoft Store, App Installer (winget), VCLibs, UI.Xaml, .NET native runtimes | Many launchers and Game Pass depend on them |
| **Edge WebView2 runtime** | Tiny11 removes it, but Steam-adjacent launchers, Epic, Battle.net, Office and many apps embed WebView2. Remove the Edge *browser*, keep WebView2 (or reinstall the Evergreen runtime at first boot) |
| Xbox Gaming Services / Xbox Identity Provider / Game Bar components | `seemless-gaming` keeps them (Game Pass, Xbox sign-in in games). `seemless-default` removes them and turns game capture off (`registry/game-dvr.reg`: `AllowGameDVR`, `GameDVR_Enabled`, `AppCaptureEnabled` = 0), else Windows asks for an app for `ms-gamingoverlay:` when a game starts; agent 0.0.24 keeps them off while the Game Bar is absent (docs/06 "Game capture") |
| DirectX legacy runtimes (d3dx9, xinput1_3, xaudio2_7), VC++ redistributables 2005–2022 x86/x64/arm64 | Not removed by Tiny11 but not present either: `firstboot.cmd` installs them from the guest tools ISO or winget |
| Media Foundation codecs | In-game video |
| WinRE | Dropped in v1 for size; "Reset Windows" is a host-side overlay reset instead |

### Shell configuration (for seamless mode)

Applied by registry/policy in the image, not by killing Explorer:

- Auto-logon to a single local administrator account (password generated on
  the host, stored in the Mac Keychain; needed for agent-initiated elevation
  flows and RDP-less session management).
  - **Who creates it:** `firstboot.cmd` runs `image/guest/setup-account.ps1`
    as SYSTEM, before OOBE. It reads the name and password from the answer
    file's AutoLogon section and adds the account to Administrators and
    Users by SID. OOBE does not create it: on build 26300 OOBE ignored
    `<LocalAccounts>`/`<Group>Administrators</Group>`, leaving an account
    in no group that could not elevate (found in S2).
  - **The answer file** only hides OOBE's account pages
    (`HideLocalAccountScreen`, `HideOnlineAccountScreens`) and sets
    AutoLogon.
  - **Cleanup:** a one-shot SYSTEM task deletes the cached answer file at
    the first logon. A FirstLogonCommand runs as the user and could not
    delete it from `Panther`.
- **Fast Startup off** (`HiberbootEnabled = 0`, set by `firstboot.cmd` for
  every recipe). With it on, every shutdown is a hibernate and the next start
  a resume, which crashes with viogpu3d loaded and sent `wp31`/`admfix` into
  Startup Repair (`docs/spikes/S6b-hibernate-resume-crash.md`). Hibernation
  itself stays enabled for suspend-to-disk.
- No lock screen, no screen saver, display never sleeps, no "let's finish
  setting up" nags, no first-logon animation.
- Taskbar auto-hide, no desktop icons, solid black wallpaper, notifications
  banner suppression (the agent forwards them instead), no startup sound.
- Windows' own sounds off (owner, 2026-12-14): `registry/sounds.reg` in the
  recipes (scheme `.None`, events, beeps, notification sounds, startup
  sound for the default profile, `.DEFAULT` and HKLM); the agent keeps them
  off and the VM setting "Windows system sounds" turns them back on
  (docs/06 "Windows system sounds"). Program audio and volumes untouched.
- Game capture off where the Game Bar is gone (owner, 2026-12-15): Lean's
  `registry/game-dvr.reg` (`AllowGameDVR` policy, `GameDVR_Enabled`,
  `AppCaptureEnabled` = 0 for the default profile), so starting a game no
  longer asks for an app for `ms-gamingoverlay:`. Lean with Xbox and Fat keep
  the Game Bar and its capture. The agent applies the same values while the
  Game Bar is absent, for every install method (docs/06 "Game capture").
- High-performance power plan; USB selective suspend off.
- Time zone and locale taken from the host at build time; keyboard layout too.
- Explorer stays the shell (file dialogs, tray and app lifecycles depend on
  it); see [05-seamless-mode.md](05-seamless-mode.md) for how its windows are
  filtered.

### Optional: WacOS (experimental; owner, 2026-11-24)

A VM setup option (New VM sheet ▸ Desktop, automatic installs only;
`seemlessctl image build --wacos --accept-wacos-license`) that replaces the
Windows taskbar and Start menu with [WacOS](https://github.com/renzyxx/WacOS),
a macOS-style shell: menu bar, Dock, Finder, Spotlight, Control Center.

- **Licence.** WacOS is source-available, not open source: personal,
  non-commercial use of the official release; no redistribution and no
  bundling with other software. So Seemless ships **no** WacOS file and
  copies none of its code. The person accepts the WacOS licence on the Mac
  (a separate tick, never accepted for them); the build refuses
  `--wacos` without it (`ImageBuilder.checkWacOS`).
- **How it gets in.** The payload carries only our script
  (`image/guest/install-wacos.ps1`) and the pin (`seemless/wacos/wacos.json`:
  tag, commit, asset URL, SHA-256; `WacOSRelease.pinned`, also in
  `scripts/versions.lock`). `apply.cmd` copies them to
  `C:\ProgramData\Seemless\wacos`; `firstboot.cmd` registers the logon
  task `\Seemless\WacOS` (Users group, **not** elevated: WacOS installs per
  user). At sign-in the task waits for `github.com` (the first sign-in is
  offline until the agent reports the desktop, docs/02 "Network link"),
  downloads the asset with `curl.exe --proto =https`, refuses it unless the
  SHA-256 matches, unpacks it and runs WacOS's own
  `instalador\instalar.ps1 -Silencioso` (full shell, every question
  answered yes). Once per user (`%LOCALAPPDATA%\Seemless\wacos-done.txt`);
  failures retry at the next sign-in. Log:
  `%LOCALAPPDATA%\Seemless\wacos.log`. The guest re-checks the URL and
  hash format before use.
- **What changes.** WacOS keeps Explorer running as the desktop
  (`explorer=fundo`) and hides the taskbar and Start; its scheduled task
  `WacOS` starts the shell at every sign-in. Quit: Ctrl+Alt+Shift+F12;
  emergency (brings the taskbar back): Ctrl+Alt+Shift+F11. Uninstall from
  Settings ▸ Apps.
- **Limits.** WacOS is built for x64 only, so it runs under Windows'
  x64 emulation; its Mac title bars are a DLL injected into other apps and
  can only load into x64/x86 apps, not native ARM64 ones (Explorer,
  Notepad, Settings). Needs a network: not offered for a VM quarantined
  with the network off. Silent mode also opens Windows' default-apps page
  and may ask for administrator rights (system folder icons).
- **Zen mode** is off for WacOS VMs: its menu bar, Dock and title bars would
  double up with the Mac's. Zen with WacOS is planned after it is tested in
  desktop mode (docs/05, roadmap WP5.8).
- **Updates.** WacOS updates itself from GitHub (System Settings ▸ General ▸
  Software Update in WacOS). Seemless's pin only decides the first install.

## Activation and licensing

- The image is unactivated unless the user enters a key (Settings in guest, or
  a host UI that passes it to `slmgr` via the agent). Unactivated Windows
  works with cosmetic limits. Never ship or inject keys; never bypass
  activation.
- Hardware-requirement bypass keys are unnecessary on path A (we do not run
  Setup's checks) and the VM provides TPM 2.0 anyway.

## Image manifest and updates

`manifest.json` next to `base.qcow2`: Windows build, edition, language,
recipe name + hash, driver versions, agent version, creation date, tool
versions. The overlay records which base it was created from.

- **Agent/driver updates** ship in the app bundle as `seemless-tools.iso`;
  the host attaches it and the agent service self-updates (see 06).
- **Drivers for every new VM** (owner, 2026-12-15): every New VM path (the
  welcome flow, the New VM sheet, `seemlessctl image build`) downloads the
  pinned drivers first or waits for the download, and refuses to write the
  payload without them unless asked (`--no-drivers`); offline it says so and
  offers Try Again. The release app carries the agent
  (`Contents/Resources/guest-tools`), so the payload always has `agent\`.
- **VMs with no agent** (installed without tools): at start the app
  hot-plugs a tools CD it builds from the bundled agent and the downloaded
  drivers, and Windows' `\Seemless\Launcher` task runs
  `seemless-tools-setup.exe` from a launch drive, once per tools version
  (docs/06 "Installing tools without an agent"; by hand: Install Seemless
  Tools, `seemlessctl tools install`).
- **Windows updates** run inside the overlay as normal. Feature updates
  re-provision removed apps; the agent re-applies the recipe's online-capable
  subset after each feature update (`Remove-AppxProvisionedPackage -Online`).
- Rebuilding the base from a newer ISO is the "big update" path.
