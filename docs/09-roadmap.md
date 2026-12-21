# 09 — Roadmap and work packages

Milestones are ordered by dependency. Each work package (WP) is sized for one
implementation session and has an explicit acceptance check that can be run
from a terminal. A session should take one WP, read the docs listed under
"Read first", and finish with the acceptance check passing and
`docs/STATUS.md` updated.

Conventions:

- **Spikes (S*)** answer a question and produce a short findings note in
  `docs/spikes/S<n>-<slug>.md` plus throwaway code under `spikes/`. They
  update the decision log in 01 (Provisional → Decided, or a new decision).
- A WP that discovers its design is wrong stops and updates the doc first.
- Nothing in a later milestone starts before the spikes it depends on.

Legend: ✅ done and tested on this Mac · ◐ partly done, see the row.
Testing with real Windows media: `docs/testing/first-iso.md`.

## Preview 1 — first public release (owner goal, 2026-11-24)

The owner's goal: "a starting point where other users can start trying to
use it", as a **public GitHub release**. Users get **desktop mode** and an
**experimental Zen mode**. D3D11 is the supported graphics API; D3D12 is
experimental (WP7.5; DXIL works since 2026-12-13 only with host
overrides, see `docs/spikes/WP7.6-d3d12-metal4.md`). Users bring their own Windows 11 ARM
ISO and licence.

This list pulls work from the milestones below. It sets their order until
Preview 1 ships.

| # | Item | Work packages | State / gate |
|---|------|---------------|--------------|
| P1 ◐ | **Self-contained, signed app**: QEMU, the graphics stack, swtpm and firmware inside `Seemless.app` (no `build/prefix`), Developer ID signing, hardened runtime with the hypervisor entitlement, notarization, a release zip/dmg, and GPL source offers plus third-party notices in the app | WP8.1, WP8.2, WP8.5 | Scripts done (2026-11-24, `docs/release.md`): the relocated app boots firmware with no `build/prefix` or Homebrew; every library is built from pinned source for macOS 26 (audit clean). Signing: self-signed, not notarized for Preview 1 (owner); the owner creates the identity with `scripts/release/make-signing-cert.sh` |
| P2 ✅ | **First run without Terminal**: pick an ISO, build the VM, the user accepts the Windows licence in the VM window, progress and errors in the app; desktop mode complete (typing, resize changes the guest resolution, HiDPI); audio out | WP3.4, WP3.2, WP3.5 (audio, scaling) | Done 2026-11-24 (`docs/testing/desktop-mode.md`). Open: the guest pointer shape is received but not drawn; the welcome flow, drag-resize and menus not clicked by a person; Retina waits for DPI in `SetHostInfo` |
| P3 ✅ | **Agent in every VM**: WP4.2, then tools install and update (WP4.3), then host info, time sync and graceful shutdown (WP4.4) | WP4.2–4.4 | Done 2026-11-24 on VM wp42. Open: bundling `build/guest-tools` into the app (P1), an update button in the app, DPI/locale/time zone in `SetHostInfo` |
| P4 | **Zen, experimental, on the real agent**: real windows (Z2: WP5.2 with WP5.1's model), input and focus with native cursor shapes (Z3: WP5.3), the clipboard both ways (WP4.5). Tier 2 (crop) only, labelled experimental | WP5.2, WP5.3, WP4.5 | ◐ WP5.2 done 2026-12-13 (real windows, Mac-only title-bar drags; resize fixes await a viogpu3d VM retry). WP5.3 done 2026-12-13 (activation handshake, cursor shapes; docs/testing/seamless.md round 4). Next WP4.5 |
| P5 | **Supportable**: a diagnostics export for bug reports (logs, configs, no disk contents or personal data), crash reporting, an updater | WP8.6, WP8.3 | After P1 |
| P6 | **User docs**: README for testers (requirements: Apple silicon, macOS 26+, own ISO; install; known issues), GitHub release notes | WP8.7 (minimal) | Last before release. `README.md` already has requirements, the self-signed first-launch steps and limits; it needs a downloadable-release install section, known issues and release notes |
| P8 | **CI channels** (owner, 2026-11-24): PR builds, nightly, beta and release builds like Endfield FineWine's, with nothing announced outside GitHub. Spec: `docs/ci-plan.md` | WP8.2/8.3 tie-ins | ◐ Nightly, beta and release workflows written (2026-12-21, `docs/ci-plan.md` "What is built"), not yet run on GitHub; they need the owner's signing secrets and the Metal Shader Converter URL. Not done: `pr.yml`, issue-version validation, Sparkle feed |
| P7 | **Owner decisions before shipping**: ~~Q10 licence~~ (answered: MIT for our code, upstream keep theirs, no ISO distribution), Q11 name, Q12 agent CRT redistribution, Q13 guest drivers (with Q1, Q7), Q8 edition guidance; Apple Developer account | — | Owner; asked last |

Not in Preview 1: suspend (guest hibernate with viogpu3d is broken, S6b),
tier 1 atlas, Dock icons per app (WP6.8), shared folders, M7 gaming
features, our own driver builds (unless Q13 needs them).

## M0 — Toolchain and spikes

Goal: prove the three risky pillars on this machine before writing product code.

| ID | Work | Read first | Acceptance |
|----|------|-----------|------------|
| WP0.1 ✅ | Repo scaffolding: directory layout (01), `.gitignore`, `scripts/versions.lock`, `scripts/bootstrap.sh` (checks Xcode, Rust, cargo-xwin, meson, ninja, Rosetta), empty Swift package and Rust workspace that build, CI workflow for the pure-logic tests | 01 | `scripts/bootstrap.sh && swift build --package-path kit && cargo check --manifest-path guest/agent/Cargo.toml` succeed |
| S1 ✅ | Build the host graphics stack and QEMU fork from pinned sources into `build/prefix` (`scripts/build-deps.sh`, `scripts/build-qemu.sh`) following UTM's Triton build notes | 02, 04, 11 | `build/prefix/bin/qemu-system-aarch64 --version` runs; `-device help` lists `virtio-ramfb-gl`; findings note records every deviation from UTM's instructions and all licences encountered |
| S2 ◐ | Manual Windows bring-up: install Windows 11 ARM64 by hand with `-display cocoa,gl=es`, install UTM's pre-built Neptune/Triton drivers, run `dxdiag` and 3DMark Fire Strike on DXMT | 04 | Fire Strike completes; note records scores, driver signing method (answers D12), Secure Boot/test-signing requirements, instabilities seen |
| S3 ✅ | Display export: prototype `ui/seemless` far enough to show scanout 0 in a standalone Swift/Metal test app via IOSurface, with input going back | 04 | Test app shows the Windows desktop at display refresh and can click the Start button; note records IOSurface hand-off method and measured added latency vs `cocoa` |
| S4 ✅ | Unattended apply-time install: `autounattend.xml` + `apply.cmd` on stock 24H2/25H2 ARM64 media, no debloat yet | 03 | From a blank qcow2 to a logged-on desktop with zero keystrokes; note says whether `windowsPE` `RunSynchronous` works or the `boot.wim`/`winpeshl.ini` fallback was needed |
| S5 ✅ | Atlas feasibility: second scanout + a minimal Rust program in the guest that WGC-captures two overlapping windows into a fullscreen swapchain on display 2 | 05 | Screenshot of scanout 1 shows both windows complete and unoccluded with alpha; note records max scanout size, per-window copy cost, border/consent behaviour. **Done 2026-12-13, changed design** (`docs/spikes/S5-atlas.md`): no second scanout with viogpu3d (single-head); the atlas runs as a click-through overlay on scanout 0, where four overlapping windows showed complete and live; no alpha through the scanout; borderless, no prompt; guest sizes up to 8192×8192; ~0.4 ms GPU per window copy |
| S6 ◐ | Fast resume options: test QMP `stop/cont`, `savevm/loadvm`, migrate-to-file, and guest hibernate with the 3D driver loaded | 02 | Table of what works and time-to-interactive for each; decision recorded |
| S7 | Shared folder options on macOS host with Windows ARM guest: virtiofs, 9p, loopback SMB | 07 | Throughput table and a recommendation. **Run 2026-12-15 for game folders** ([spikes/S7-shared-folders.md](spikes/S7-shared-folders.md)): virtio-fs, 9p, vvfat out; recommends a read-only "game disk" (exFAT built from the folder, served over NBD, hot-plugged); owner decisions pending |
| S8 ✅ | D3D12-on-MoltenVK feasibility, host only (no VM needed): build vkd3d-proton natively for macOS arm64 against MoltenVK; run its test suite and a few D3D12 demos; list every Vulkan feature/extension vkd3d-proton requires that MoltenVK lacks; repeat with KosmicKrisp | 04 | Findings note with the gap list, pass/fail counts, and a go / patch-MoltenVK / no-go recommendation |

**Gate:** S1, S2 and S4 must pass to continue at all. If S5 fails, seamless
ships on tier 2 (crop) first and the atlas design is revisited. If S3 fails,
fall back to SPICE/CocoaSpice for display and accept the latency.

## M1 — VM runtime core (`SeemlessKit`, `seemlessctl`)

| ID | Work | Acceptance |
|----|------|------------|
| WP1.1 ✅ | `VMConfig` (Codable), paths/layout (02), `qemuArguments()` with snapshot tests | `swift test` passes; argv matches the baseline in 02 |
| WP1.2 ✅ | `QMPClient` actor: connect, capabilities, execute, events; tests against a fake QMP server | Unit tests pass |
| WP1.3 ✅ | `VMProcess`: swtpm + QEMU child management, state machine, log capture, crash detection | `seemlessctl vm start/stop/status` works against the S2 disk |
| WP1.4 ✅ | Disk tooling: create base/overlay, reset, snapshot list/create/restore via `qemu-img` and QMP | `seemlessctl disk ...` commands; tests on temp dirs |
| WP1.5 ◐ | Pause/resume/suspend per S6 outcome (pause/resume done; S6 chose guest hibernate for suspend, which needs the M4 agent to trigger it) | `seemlessctl vm pause/resume/suspend` with timings printed |
| WP1.6 ✅ | Present as a physical PC (owner, 2026-12-14): per-VM SMBIOS/ACPI/disk identity, off by default; survey of VM signals | `docs/spikes/vm-identity.md`; `seemlessctl vm probe-identity` before/after on a test VM. **Done 2026-12-14** (wp42: 62 → 31 lines naming a VM). **2026-12-19 (owner, D21):** always this Mac's identity, no setting; checked on 'Windows 11' |

## M2 — Image pipeline

| ID | Work | Acceptance |
|----|------|------------|
| WP2.1 ✅ | ISO inspector (UDF/WIM header parsing, validation) | `seemlessctl image inspect <iso>` prints build/arch/editions; rejects x64 ISO |
| WP2.2 ✅ | Payload builder: render unattend templates, recipe → command lists, build `seemless-setup.img` | Golden-file tests of rendered output |
| WP2.3 ✅ | Recipe authoring: enumerate packages/capabilities/features on real media, write `seemless-default.json` and `seemless-gaming.json` with rationale comments in `image/recipes/README.md` | Lists come from real DISM output checked into `image/recipes/inventory/` |
| WP2.4 ◐ | `apply.cmd` full version (runs on real media through first boot with the default recipe, S4/WP2.3) with debloat, driver injection, progress protocol; host-side progress parser | `seemlessctl image build --iso ... --recipe seemless-gaming` produces a booting image unattended |
| WP2.5 ◐ | First-boot script (minimal version: report + shutdown; runtimes, shell config, seal still to do), runtimes install, shell configuration (03), seal + manifest | Image boots to an auto-logged-on, quiet desktop; disk usage and idle RAM reported and compared with G4 |
| WP2.6 | Path B: accept a user-built Tiny11 ISO | Same command works with a Tiny11 Builder output ISO |
| WP2.7 ✅ | **Experimental** WacOS desktop as a VM setup option (owner, 2026-11-24; docs/03 "Optional: WacOS"): the guest downloads the pinned official release after first setup and runs its own installer; Seemless ships none of it | A VM built with `--wacos --accept-wacos-license` signs in to WacOS's menu bar and Dock with no taskbar or Start menu (screendump) |

## M3 — App shell, display, desktop mode

| ID | Work | Acceptance |
|----|------|------------|
| WP3.0 ◐ | VM manager app (owner request 2026-11-23): SwiftUI, Liquid Glass, macOS 26+. Library sidebar, new VM from ISO (automatic or manual install), settings incl. boot order/TPM/firmware wait, media attach, start/pause/restart/shut down/force off, firmware setup, snapshots, UEFI/TPM reset. Display is QEMU's own window until WP3.2. SwiftPM-built bundle (`scripts/build-app.sh`) until WP3.3 needs an Xcode project | Every action also works from `seemlessctl`; `VMManager` tests pass; screenshots of stopped and running states checked. Not yet clicked through by a person |
| WP3.1 ✅ | Productionise `ui/seemless` patch (protocol in 04), cursor events, resize | Patch applies to pinned QEMU; protocol documented in the patch header |
| WP3.2 ✅ | `DisplayRenderer` + `DesktopWindow` in a minimal app target; keyboard and absolute pointer (P2, 2026-11-24: `KeyboardTranslator` Mac/PC style, resize → guest resolution, full screen, Send Keys menu; guest pointer shape not drawn) | Desktop mode usable: type in Notepad, resize window changes guest resolution |
| WP3.3 | XPC `SeemlessVMHelper`, entitlements, signing for local runs | App launches the VM through the helper |
| WP3.4 ✅ | Onboarding UI wired to M2: first-run welcome flow (requirements, own ISO, profile, staged install with the guest drivers, Windows started for the person to accept the licence) (P2, 2026-11-24; driven by developer switches, not by a person's clicks) | Fresh user account → working desktop mode without Terminal |
| WP3.5 ◐ | Audio out, HiDPI scaling, `seemlessctl screenshot`, first `bench` tests (boot, idle, desktop gfx). Done in P2: audio (usb-audio on CoreAudio, on by default), Standard/Retina scaling; `screenshot` in WP3.1. Bench: only `bench d3d12` exists (WP7.10c, 2026-12-14; report format and `bench compare` reusable); boot, idle and desktop-graphics benches not started | Bench JSON produced; T1 targets checked |

## M4 — Guest agent and protocol

| ID | Work | Acceptance |
|----|------|------------|
| WP4.1 ✅ | `proto/seemless.proto`, Swift and Rust codegen, framing, handshake; mock agent | Mock agent ↔ `AgentClient` round-trip tests on macOS |
| WP4.2 ✅ | Rust service + session agent skeleton, vioserial transport, named pipe, supervision | `seemlessctl agent info` returns `GuestInfo` from a real VM |
| WP4.3 ✅ | Guest tools ISO build + install/update flow | Version bump updates agent in place; survives logoff |
| WP4.4 ✅ | System messages: host info (resolution/DPI/work area/theme), time sync, shutdown, session state | Changing Mac appearance flips Windows theme; graceful shutdown works |
| WP4.5a | Clipboard Mac → Windows: text and PNG pushed while a guest window is frontmost (docs/06 "Session agent: clipboard"; owner 2026-12-19), per-VM setting, concealed/transient types never sent | Kit and agent tests pass; on a test VM, text copied on the Mac is in Windows' clipboard (read back in the guest without synthetic input) |
| WP4.5b | Clipboard Windows → Mac (agent watches `AddClipboardFormatListener`, no echo of WP4.5a's writes), then RTF/HTML; large images over the bulk port | Manual matrix in `docs/testing/clipboard.md` passes |
| WP4.6 | Windows driver build VM scripts (replaces dependence on UTM's prebuilt drivers) | Drivers built from pinned sources install and pass S2's check |

## M5 — Zen mode (seamless)

Design and build order: docs/05 ("The Zen window", "Readiness and build
order").

| ID | Work | Acceptance |
|----|------|------------|
| WP5.1 ✅ | Guest `windows-model`: enumeration, events, classification, `rules.toml`, recorded-dump tests | Dumps from 10 common apps classify as expected (unit tests). Passed 2026-11-24 with hand-written dumps; replace them with real captures once the enumerator exists (WP5.2) |
| WP5.2 ✅ | Host `WindowModel` + `WindowBridge` with **tier 2 (crop)** pixels, driven first by the mock agent, then real | Notepad, Explorer and a dialog appear as separate Mac windows; desktop hidden. Passed 2026-12-13 on wp42 (agent 0.0.6; STATUS) |
| WP5.3 ✅ | Input model: pointer focus raise, activation handshake, deactivate, cursor shapes, stuck-key handling | Click-through and wrong-window clicks do not occur in the test script |
| WP5.4 ◐ | **Tier 1 (atlas)**: capture crate, allocator, `AtlasFrame`, host sub-rect layers, per-window tier fallback. Per S5 the atlas is an overlay on scanout 0, not scanout 1 (docs/05). Built 2026-12-13/14 (agent 0.0.10; `SetAtlas` lease, display grows when windows don't fit, windows withdrawn before a present moves them). Left: the owner's check with a Mac window between (docs/STATUS.md) | Two overlapping guest windows separated on the Mac with a Mac window between them, both live |
| WP5.5 | Move/resize/minimise/maximise/close mapping; owned dialogs; transients (menus, tooltips, dropdowns) | Edge-case list in 05 walked and results recorded in `docs/testing/seamless.md` |
| WP5.6 | Launcher (app catalogue, icons, launch), Dock menu, mode switching, agent-lost fallback | Launch any Start-menu app from the Mac launcher |
| WP5.7 | Latency bench + host-driven move (v2) | Move lag under 2 frames (G2) |
| WP5.8 | Zen with WacOS (owner, 2026-11-24: after WP2.7 is tested in desktop mode): hide WacOS's menu bar and Dock windows from the window model, keep its title bars off Zen windows (or pause the shell in Zen) | A WacOS VM's Notepad shows as one Mac window with one title bar; WacOS's own bars never appear as Mac windows |

## M6 — macOS integration

WP6.1 shared folders (per S7) and document opening · WP6.2 drag and drop
Mac→Windows, then Windows→Mac · WP6.3 notifications · WP6.4 tray icons in the
menu bar extra · WP6.5 stub `.app` bundles + file associations ·
WP6.6 keyboard mapping settings, host IME text input · WP6.7 `OpenOnHost`
default-browser bridge · WP6.8 per-app host processes for separate Dock tiles
showing each Windows app's icon (large; required by the owner, 2026-11-24,
see docs/05 "App identity on the Mac side").

| WP | Scope | Acceptance |
|----|-------|------------|
| WP6.8 ◐ | Per-app host processes (owner, 2026-12-13: each program in Cmd-Tab, named after its .exe, own Dock tile and icon, minimisable like a Mac app). Design: docs/05 "Per-app host processes", D14. Host side built 2026-12-13 | Two Windows programs appear as two separate Cmd-Tab entries named after their `.exe`, each with its own Dock tile showing the program's icon, and minimise/restore works from both sides. Met with the mock agent on `fw` (docs/testing/seamless.md "Per-app hosts"); re-checked on the 'Windows 11' VM (agent 0.0.10) on 2026-12-14: two separate apps, minimise/restore from both sides. Icons: WP6.8b. Open: the owner's hands-on input check |
| WP6.8b ✅ | Agent `GetIcon`: the icon for an `icon_id` (the shell's image factory: the exe's icon, the package logo for Store apps) as a 256 px PNG in `IconImage`; Store apps named after their own exe instead of `ApplicationFrameHost.exe` | A Windows VM's Notepad and Explorer hosts show their own icons in the Dock. Met 2026-12-14 on 'Windows 11' (agent 0.0.11) for the bundles' icons, plus Calculator and Terminal (docs/testing/seamless.md "Icons and names"); the Dock itself not seen (no Screen Recording) |
| WP6.9 | **FineWine runner** (owner request and decisions 2026-12-14; D18): a Seemless VM chosen as a FineWine prefix's runner, registered only with FineWine (never Steam). **Contract v1 pinned** in `docs/spikes/finewine-runner.md` §2A; two tracks run **in parallel** (owner, Q1: "Yes, in parallel"). **Track S (Seemless):** agent `process.v1` with the agent session (first: prove the unelevated launch, D18's provisional part), kit `SeemlessKit/FineWine/` (contract, registration, broker) with the contract test, `seemless-finewine-runner` in the bundle, `seemlessctl finewine install-runner\|uninstall-runner\|status`, Settings ▸ General ▸ FineWine (off by default). **Track F (FineWine repo, own session):** format 3 `kind: runner`, `runnerTarget`/`runnerKey`, runner launch path, pickers, hidden for Steam prefixes | Track S (**done 2026-12-14**, agent 0.0.17, note §6): `seemlessctl agent launch` of `cmd.exe /c exit 7` prints exit 7 on 'Windows 11'; the contract test (§2A.8) passes; the bundled runner run by hand starts the stopped VM, Notepad appears as its own Mac app, closing it exits 0, SIGTERM closes it (143). Track F: FineWine's tests pass against a stub runner printing the §2A.8 fixtures. Joint: the note's §4 check (FineWine prefix → Notepad from a stopped VM, exit codes 0 and 7, Force Shut Down, two prefixes on one VM, Steam tool list unchanged) |
| WP6.9c | **Runner byte channels** (`channel.v1`, owner Q11 "Yes, build it" 2026-12-15; contract §2A.9 in `docs/spikes/finewine-runner.md`): the runner's `channel --prefix --target --name` hot-adds a virtio-serial port over the app's QMP (never the input monitor) with a QEMU socket in `/tmp/seemless-<uid>/chan/` (0700/0600, checked); idempotent per name, at most 4 per VM, 126 for the limit and quarantine (agent or Files off), 125 for an unsafe folder; sockets go with QEMU. Agent 0.0.20 `PrepareChannel` lets unelevated programs open the port (vioserial admits only SYSTEM/admins). Steam/game logic stays in FineWine (S9 shape B) | **Done 2026-12-15** (note §7): kit tests and the contract fixtures pass (`GuestChannelsTests`, `FineWineRunnerContractTests`); `GuestChannelsIntegrationTests` hot-adds into real QEMU (firmware), a reset keeps the ports, a stop removes them; on wp42 an unelevated program started by `launch` echoes 2000×16 B and 2000×4 KiB through the channel byte for byte, and a restart in the same QEMU needs one more `channel`; through the app, the bundled runner starts Seemless and the stopped VM and the same echo passes |
| WP6.9d | **Runner `run-file` in detail** (owner "Yes, add it" 2026-12-15; contract §2A.10 in `docs/spikes/finewine-runner.md`, agreed with FineWine and S9): the Mac `.exe`/`.msi` (regular file, no symlink, ≤ 4 GiB) goes on a new read-only USB drive labelled `SLFILE` (never `SLRUN`, so the old elevated launcher can't run it), under a Windows-safe name (reserved device names get `_`), and runs unelevated like `launch`; drives stay while a run-file program runs, images go when the VM stops; 126 in quarantine (agent or Files off). In the app and `seemlessctl finewine broker`. No agent change | **Acceptance:** fixture cases `run-file*` pass; on wp42 through the app (stopped VM) a test exe runs from the drive root unelevated with its arguments and exit code, and the drive shows as `SLFILE`; the S9 stand-in Steam test passes through the app. **Done 2026-12-15** (S9 stand-in Steam test through the app passed: copy 6.6–8.0 s, play 2.2–5.6 s, 0 refused) |
| WP6.9e | **Runner `play`: games from the Mac folder** (owner 2026-12-15: exFAT, writes allowed, no copy, unmount on every exit path; contract §2A.11 agreed with FineWine and S9; design S7 §4–§8): the Mac game folder as an exFAT disk served over NBD and mounted at a folder FineWine names (`--mount-at`, `{game}`); guest writes kept aside and applied to the Mac folder after a clean unmount, else kept as pending writes (next `play` or `seemlessctl game-disk apply`); agent 0.0.21 `gamedisk.v1`; Steam's declared dependencies installed from the game disk by the service and recorded per VM (`--deps auto`) | **Acceptance:** fixture cases `play*` pass; on wp42 a stand-in game's writes reach the Mac folder, and every exit path (normal, stop, stop --force, runner killed, child outliving its launcher, reset, VM stop, QEMU killed) leaves no mount behind and the Mac folder consistent; the S9 stand-in Steam test passes through the app. **✅ Done 2026-12-15** (S7 §8): every exit path, `--deps auto` with stand-in redistributables, Seemless quit mid-game, and FineWine's Steam Play stand-in through `play` on wp42 (21 s cold, 38 Steam calls, 0 refused). Real Steam and games are the owner's to try |
| WP6.10 | **Log/Terminal page** ✅ (owner 2026-12-19, done the same day; docs/05 "Log/Terminal page", docs/06 events.v1 and shell.v1, D20): a fourth VM page view with boot status lines (`BootMonitor`), Windows' event log (System/Application since boot, then live; agent service, `WatchEvents`), Seemless's own lines, a severity filter, search, follow, copy; and an unelevated PowerShell over `process.v1` interactive launches (`ProcessInput`). Agent 0.0.30; `seemlessctl agent events`, `agent shell`, `vm boot-log` | Kit and agent tests and `scripts/check.sh` pass; on a VM: boot shows the status lines, events stream with severity filtering, `Get-Date` round-trips through `seemlessctl agent shell`; the app page in `--capture-window` screenshots |

## M7 — Gaming

WP7.1 game-mode presentation + auto-enter (✅ 2026-12-15, agent 0.0.23: native macOS full screen after 500 ms in front, letterbox, MetalFX upscaling, guest resized to the screen when the game follows, leaves when the game does; per-app hosts on and off; checked on wp42 and the p2 test VM with `guest/tools/fullscreentest`, docs/testing/seamless.md "Game mode"; the picture and the Space switch not seen by eye) · WP7.2 relative mouse with cursor
state detection · WP7.3 XInput controller device + GameController bridge ·
WP7.4 full 3D bench suite and comparison with UTM's published numbers ·
WP7.5 D3D12 host backend (now the whole D3D12 critical path: upstream's
guest driver already speaks D3D12, see WP7b.0): vkd3d-proton built as a
native macOS dylib for `NPT_D3D12_LIBRARY_PATH`, on KosmicKrisp or MoltenVK, wired into the Neptune
host with shared textures/fences (per S8), tested with a host-side D3D12
replay harness (◐ 2026-11-24: built on patched MoltenVK and wired in; host
test for ladder rungs 1–3, not a replay harness; guest rungs 1–3 pass with
DXBC, DXIL passes in the guest since 2026-12-13 with host overrides (WP7.6 note), shared textures not started;
`docs/spikes/WP7.5-d3d12-host-backend.md`) · WP7.5b optional D3DMetal opt-in UI and Rosetta render
server · WP7.6 vCPU QoS, idle
CPU, balloon, disk tuning · WP7.7 present-path copy removal and frame pacing
· WP7.8 D3D9 path (the Venus part moved to WP7.11) ·
WP7.9 shader cache persistence, games disk.

### WP7.10 — Native D3D12 → Metal 4 backend (D3c, owner 2026-12-13)

Base: DXMT's D3D12 from upstream `3Shain/dxmt` (pinned `dxmt-upstream`),
merged into UTM's fork (`utmapp/dxmt`, pinned `dxmt`), which has the native
umbrella; `patches/dxmt-d3d12/` + `scripts/wp76/build-dxmt-d3d12.sh`.
UTM's own early D3D12 does not compile natively. DXIL through Apple's Metal
Shader Converter. Decision note: `docs/spikes/WP7.6-d3d12-metal4.md`.
Builds go to `build/wp76/` until the backend replaces vkd3d-proton.
No Rosetta 2 anywhere: runtime, build tools or comparisons (owner,
2026-12-13); the build is all arm64 (DXMT, LLVM 15, ninja, Metal
Toolchain run as arm64). Order: WP7.10c (bench) ran first, before b, so
the vkd3d-proton/MoltenVK baseline exists before the backend changes
(done 2026-12-14). WP7.10b part 1 done 2026-12-14; part 2 waits for the
owner's install of Apple's converter and licence decision.

| ID | Work | Acceptance |
|----|------|------------|
| WP7.10a | Bring-up: DXMT's D3D12 built natively for macOS in its own prefix; host ladder (`d3d12hosttest`) against the umbrella | Rungs 1–3 with DXBC on the host, or a written gap list. ✅ 2026-12-13: rungs 1–3 pass (DXBC and DXIL via DXMT's own airconv), D3D11 suite unchanged; gap list in the WP7.6 note §7 |
| WP7.10b ◐ | DXIL: Apple's converter loaded at runtime (owner installs Apple's package, reads its licence); Neptune capset DXIL bit for the DXMT umbrella (`patches/virglrenderer/`) | Rung 3 with DXIL on the host and in the guest = host reference. **Part 1 ✅ 2026-12-14:** DXMT runs in the guest (wave caps, no aborts on guest calls, PSOs without an input layout); Neptune claims DXIL from the library's `npt_d3d12_dxil_shader_model` export (`patches/virglrenderer/0002`); runtime minimum bisected to SM 6.1, which airconv meets honestly; guest rungs 1–3 DXBC + DXIL = host reference with no overrides; converter loader with airconv fallback + tests (`scripts/wp76/test-shader-frontend.sh`). WP7.6 note §8. **Part 2 ✅ 2026-12-14 (except bundling):** DXIL through Apple's converter 4.0.4 (`patches/dxmt-d3d12/0005`), SM 6.6 + 16-bit; host and guest rung 3 DXIL = reference, new SM 6.6 compute test (16-bit, descriptor table) passes on host and guest; note §10. **App stack switched 2026-12-14:** `build-deps.sh dxmt` builds the umbrella, DXMT is the default D3D12 (per-VM fallback: vkd3d-proton), releases bundle Apple's converter unmodified (audit by hash), D3D11 181/181, ladder + sm66 pass on the app's stack, host and guest (note §11) |
| WP7.10c ✅ | `seemlessctl bench d3d12` (spec in the WP7.6 note) with vkd3d-proton as the baseline | Bench JSON for both backends. ✅ 2026-12-14: guest (wp75) and host baselines for vkd3d-proton + MoltenVK, host run of the DXMT umbrella (it is not in Neptune yet, so no guest run); `bench compare`; reports in `docs/bench/`, runbook `docs/testing/d3d12-bench.md` |
| WP7.10d ✅ | Metal 4 core: MTL4 command buffers/allocators, argument tables for root signatures, residency sets, stage barriers | Ladder + bench before/after. **Done 2026-12-14** (`patches/dxmt-d3d12/0003`; Metal 4 is the default, owner; the per-VM setting "Direct3D 12 submission" switches to Metal 3; no environment switches, patch 0004): ladder passes on host and guest, images = references; slower than the Metal 3 path on draw-heavy lists (10k-draw batch +6% DXIL, +39% DXBC on the host) until WP7.10e's `MTL4Compiler` pipelines. A residency-set experiment panicked macOS once; see WP7.6 note §9 |
| WP7.10e ◐ | Placement sparse → tiled tier 2; `MTL4Compiler` async PSOs and pipeline cache; then close the Metal 4 path's gap to Metal 3 (WP7.10d) | Tiled tests; PSO create times in bench; Metal 4 batch_time ≤ Metal 3. **Part done 2026-12-14** (note §12): in-memory pipeline cache (`patches/dxmt-d3d12/0006`), host PSO repeat −99%, variant −91–94%; the Metal 4 gap profiled: DXIL (Apple's converter) already at parity, DXBC (airconv) +40% from per-draw fragment argument emission. **Left:** the airconv gap, host tiled tier 2 (Triton's guest shim reports tier 2 meanwhile), a persistent on-disk cache / `ID3D12PipelineLibrary` |
| WP7.10f | Guest: rung 4 (present through DXGI/DWM), FL 12_x feature work, first titles | Swapchain present in the guest; per-title log |

### WP7.11 — Guest Vulkan: Venus on KosmicKrisp (D22, owner 2026-12-20)

Plan and reasoning: `docs/spikes/vulkan-guest-plan.md`. The guest's Vulkan
ICD is UTM's (viogpu3d package); it offers a swapchain only on a host
driver with SYNC_FD semaphore import, which MoltenVK lacks.

| Step | What | State |
|------|------|-------|
| 1 | Prove the cause on the real VM | ✅ 2026-12-20: MoltenVK → Vulkan 1.2, no `VK_KHR_swapchain`; KosmicKrisp → 1.4.340, 132 extensions incl. swapchain, mutable format, sync2 |
| 2 | `build-deps.sh kosmickrisp` from pins (Mesa, SPIRV-LLVM-Translator, SPIRV-Headers, libclc; SPIRV-Tools static from the MoltenVK pin; zstd off) | ✅ 2026-12-20: only system libraries, minos 26.0 |
| 3 | `patches/virglrenderer/0003`: driver from an app-given absolute path, `vk_icdGetInstanceProcAddr` fallback | ✅ |
| 4 | Kit: per-VM `vulkanDriver`, `vm set --vulkan-driver`, VM Settings picker, `QEMUCommand` sets `VKR_VULKAN_LIBRARY_PATH`, `VKR_`/`VK_` filtered from the user's environment | ✅ tests in `QEMUCommandTests` |
| 5 | `patches/mesa/0001`: optimal images on host-imported memory (Venus imports every allocation; KosmicKrisp aborted at the first render pass) | ✅ host repro passes |
| 6 | `guest/tools/vktest` (x64 + arm64): instance/device checks, offscreen bars with readback, 300 presents with a resize | ✅ both pass on KosmicKrisp; bars seen with `seemlessctl screenshot` |
| 7 | Bundle: `bundle_stack.py` DLOPENED, `THIRD_PARTY.md`, source archive | ✅ 2026-12-20: `package-release.sh` audit 0 problems; the VM run by the bundle's `seemlessctl` passes `vktest-x64.exe all`, bars in the screenshot (source archive not run) |
| 8 | `seemlessctl bench vulkan` for both drivers | open (pipeline compile measured instead, step 11) |
| 9 | Extraction retry (owner, FineWine Play) | ✅ menu 2026-12-20 (gameplay not tried): runs with the x64 loader beside it (step 10), compiles all shaders on Venus, then crashed after creating its swapchain: Ubisoft's overlay patched the ARM64EC driver too; fixed in step 10. 22:05 run with the patched loader, overlay on: swapchain created 4×, no crash, **owner reached the main menu** (our screenshot was black; not seen by us), then the game quit by itself at 22:07:00 with exit code 0: at 22:05:28 it could not connect to Ubisoft Connect (`UplayAPI: Timeout for connecting to the UPC client (15s)`, "Wrong response 100348"); the `upc.exe` running then had started at 19:05. 22:10 run with Ubisoft Connect started fresh: no Ubisoft API error, **the game stays at its main menu** (owner; still running 12 min after start, trace clean) |
| 10 | x64 `vulkan-1.dll` for x64 games (`guest/tools/vkloader`, Khronos v1.4.357 pin, `patches/vulkan-loader/0001` hands x64 programs x64 entry stubs for ARM64EC driver functions) | ◐ built; `vktest-x64` passes on it; an overlay-style hook test passes; Extraction reaches its menu with it; how it reaches the game folder (runner, game disk) is not built |
| 11 | `patches/mesa/0002`: KosmicKrisp compiles vertex+fragment pipelines in the background (one queue per performance core) | ◐ host: 96 pipelines from one thread usable after 13.9 s → 4.4 s (×3.2, `docs/bench/2026-12-20-kosmickrisp-pipeline-compile.json`); guest after-run not done |

**Acceptance:** on a VM with the default setting `vktest-x64.exe all` exits
0 (apiVersion ≥ 1.3, swapchain, mutable format, sync2, colorspace on the
instance, 300 presents) and a screenshot shows the bars; with
`--vulkan-driver moltenvk` the same program runs the offscreen test and
reports the missing swapchain without crashing; `swift test` and
`scripts/check.sh` pass; a release bundle passes the audit and the same
`vktest` run; bench results for both drivers in `docs/bench/`.

## M7b — Guest D3D12 driver (only if the trigger in 04 fires)

Trigger reviewed 2026-11-23 (WP7b.0): **not fired**. Upstream ships a D3D12
UMD, so WP7b.1–7 stay dormant.

Runs alongside M6/M7; never blocks them. Prerequisites: S8 "go", WP4.6
(driver build VM), WP7.5 (host backend), D12 resolved. If upstream ships a
usable D3D12 driver, replace this milestone with "integrate upstream's".

| ID | Work | Acceptance |
|----|------|------------|
| WP7b.0 ✅ | Trigger review: state of upstream D3D12 work; contact UTM maintainers (owner, 2026-11-24: not doing; draft kept in the note); findings note with go/no-go | Note in `docs/spikes/` and decision D3b updated |
| WP7b.1 | Study: D3D12 DDI surface, what the KMD must provide for D3D12 (GPU VA, residency, scheduling), list of DDI entry points grouped by bring-up rung | Design note reviewed against Triton's structure |
| WP7b.2 | Protocol: `d3d12.idl` through the Neptune code generator; host decoder stubs | Generated code builds on both sides; round-trip encode/decode tests pass on the Mac |
| WP7b.3 | Rungs 1–2: device creation, clear + readback | Guest test program output matches host reference |
| WP7b.4 | Rung 3: DXIL triangle off-screen | Image diff vs host reference under threshold |
| WP7b.5 | Rung 4: DXGI swapchain + DWM sharing, D3D11/D3D12 surface interop | Windowed D3D12 sample visible in desktop mode screenshot |
| WP7b.6 | Rungs 5–6: Microsoft samples, vkd3d-proton test suite in guest | Pass counts recorded; failures triaged to driver / protocol / vkd3d-proton / MoltenVK |
| WP7b.7 | Rung 7: Time Spy and first real titles; stability and performance passes | Bench JSON; known-issues list |

## M8 — Release engineering

WP8.1 ◐ bundle assembly (prefix → `Contents/Frameworks`, `Helpers`), rpath
fix-ups, universal/arch checks (done 2026-11-24) · WP8.2 ◐ Developer ID signing, hardened runtime, notarization
(scripts done; first Developer ID run is the owner's) · WP8.3 updater (Sparkle) and guest tools versioning ·
WP8.4 driver signing for release (D12) and Secure Boot decision ·
WP8.5 ◐ licence compliance bundle (source offers for GPL parts, third-party
notices; scripts done, owner review of docs/10 L4–L6) · WP8.6 crash reporting and diagnostics export · WP8.7 documentation
site and compatibility guidance.

## Dependency sketch

```
M0 spikes ─► M1 ─► M2 ─┐
                 └─► M3 ─► M4 ─► M5 ─► M6
                              └────► M7
                                        └─► M8
```

M2 and M3 can run in parallel after M1. M6 and M7 can run in parallel after
M5 (M7's game mode needs only M4). M7b, if triggered, runs beside them.

## Session protocol for implementers

1. Read `CLAUDE.md`, `docs/STATUS.md`, then the docs named by the WP.
2. Re-verify any "Provisional" or "verify" statement the WP depends on.
3. Land the feature in `SeemlessKit`/`seemlessctl` or the agent first, with
   tests, then UI.
4. Run the acceptance check. Paste its real output into the session summary.
5. Update `docs/STATUS.md` (what is done, what was learned, what is next) and
   any doc the work proved wrong.
