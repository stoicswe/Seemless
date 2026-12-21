# 01 — Architecture

## System diagram

```
┌──────────────────────────── macOS host (Apple silicon) ─────────────────────────────┐
│                                                                                     │
│  Seemless.app  (Swift, SwiftUI + AppKit, Metal)                                     │
│  ┌──────────────┐ ┌──────────────┐ ┌───────────────┐ ┌───────────────────────────┐ │
│  │ Onboarding / │ │ Window       │ │ Integration   │ │ SeemlessKit               │ │
│  │ Library UI   │ │ Bridge       │ │ (Dock, files, │ │  VMConfig → QEMU argv     │ │
│  │              │ │ (NSWindow    │ │ clipboard,    │ │  VMProcess, QMPClient     │ │
│  │              │ │ per HWND)    │ │ notifications)│ │  AgentClient, ImageBuild  │ │
│  └──────────────┘ └──────┬───────┘ └───────┬───────┘ └───────┬───────────────────┘ │
│                          │ frames (IOSurface)│ agent msgs      │ spawn / QMP        │
│  ┌───────────────────────┴───────────────────┴─────────────────┴─────────────────┐ │
│  │ SeemlessVMHelper (XPC service; holds com.apple.security.hypervisor)          │ │
│  │   ├─ qemu-system-aarch64  (patched fork, GPLv2, separate executable)         │ │
│  │   │     ├─ virtio-gpu (venus + neptune)  ──► virgl_render_server processes   │ │
│  │   │     │                                     └─ DXMT | vkd3d+MoltenVK ► Metal│ │
│  │   │     ├─ ui/seemless display backend ──► IOSurface ring over Mach ports    │ │
│  │   │     ├─ virtio-serial ports (agent control, clipboard bulk)               │ │
│  │   │     └─ nvme, virtio-net, usb-xhci, audio, tpm-tis, pflash (edk2)         │ │
│  │   └─ swtpm (TPM 2.0 emulator)                                                │ │
│  └───────────────────────────────────────────────────────────────────────────────┘ │
└───────────────────────────────────────┬─────────────────────────────────────────────┘
                                        │ HVF
┌───────────────────────────────────────┴───── Windows 11 ARM64 guest ────────────────┐
│  viogpu3d KMD + Triton UMD (D3D11)  ·  Venus ICD (Vulkan, later)                    │
│  virtio drivers: netkvm, vioserial, viofs, viosnd/USB audio                         │
│  seemless-agent-svc (LocalSystem)  ──spawns──►  seemless-agent (per user session)   │
│     window tracking · WGC capture → atlas display · input assist · clipboard        │
│     app catalogue · file open · notifications · power/time · updates                │
└─────────────────────────────────────────────────────────────────────────────────────┘
```

## Components

| Component | Language | Lives in | Responsibility |
|-----------|----------|----------|----------------|
| `Seemless.app` | Swift | `app/` | UI, window bridge, macOS integration |
| `SeemlessKit` | Swift package | `kit/` | Everything testable without UI: config, QEMU launch, QMP, agent client, image builder, storage |
| `seemlessctl` | Swift (ArgumentParser) | `kit/Sources/seemlessctl` | Headless CLI over SeemlessKit. **Every feature lands here first** so it can be tested from a terminal and by agents |
| `SeemlessVMHelper` | Swift | `app/Helper` | XPC service that owns the QEMU, swtpm and render-server child processes |
| QEMU fork | C | `vendor/qemu` (submodule) + `patches/qemu/` | Hypervisor and device model |
| virglrenderer, DXMT, vkd3d-proton, MoltenVK, ANGLE, libepoxy (d3dmetal-native optional) | C/C++ | `vendor/*` (submodules, pinned) | Host graphics stack |
| `seemless-agent`, `seemless-agent-svc` | Rust | `guest/agent` | Guest-side integration |
| Guest drivers | C/C++ | `vendor/` submodules; binaries built in a Windows build VM | KMD/UMD, virtio |
| Guest tools installer | Rust + scripts | `guest/tools` | Builds `seemless-tools.iso` |
| Image recipes | JSON/XML/cmd | `image/` | Unattend templates, removal recipe, WinPE apply script |
| Protocol | Protobuf | `proto/` | Host↔agent schema, single source of truth |
| Build scripts | Shell/Python | `scripts/` | Reproducible dependency builds |

## Repository layout (target)

```
Seemless/
├── CLAUDE.md                 # rules for implementing sessions
├── README.md
├── docs/                     # this plan; keep current as decisions change
├── app/                      # Xcode project: Seemless.app + SeemlessVMHelper
├── kit/                      # Swift package: SeemlessKit + seemlessctl + tests
├── proto/                    # *.proto
├── guest/
│   ├── agent/                # Rust workspace (cross-compiled from macOS)
│   └── tools/                # guest tools ISO assembly
├── image/
│   ├── unattend/             # autounattend.xml / unattend.xml templates
│   ├── recipes/              # seemless-default.json, seemless-gaming.json
│   └── winpe/                # apply-and-debloat script run in WinPE
├── patches/                  # our patch series per vendored project
│   └── qemu/
├── vendor/                   # git submodules, pinned SHAs
├── scripts/                  # bootstrap.sh, build-deps.sh, build-qemu.sh ...
└── build/                    # gitignored outputs; build/prefix is the dep sysroot
```

## Process and trust model

- `Seemless.app` is sandbox-free in early milestones (Developer ID, hardened
  runtime). Sandboxing is a M8 decision.
- `SeemlessVMHelper` is the only signed binary carrying
  `com.apple.security.hypervisor`. It launches QEMU as a child. QEMU being a
  separate GPLv2 executable keeps the licence boundary clean (UTM does the
  same with QEMUHelper → QEMULauncher).
- virglrenderer spawns one `virgl_render_server` per guest graphics context.
  A render-server crash must not kill the VM. DXMT and vkd3d-proton/MoltenVK
  render servers are native arm64. Only the optional D3DMetal backend needs an
  x86_64 render server under Rosetta.
- The guest is **untrusted**. Everything the agent sends is validated on the
  host: sizes, rectangles, paths, counts. The agent never causes the host to
  open a file or URL without a host-side policy check
  (see [06-guest-agent-protocol.md](06-guest-agent-protocol.md)).

## Channels between host and guest

| Channel | Transport | Used for |
|---------|-----------|----------|
| Control | QMP unix socket | Power, snapshots, device hotplug, balloon |
| Agent control | virtio-serial port `app.seemless.agent.0` | Protobuf messages, low volume, ordered |
| Agent bulk | virtio-serial port `app.seemless.bulk.0` | Clipboard payloads, icons, drag-and-drop file streams |
| Display 0 | virtio-gpu scanout 0 → IOSurface | Windows desktop (desktop and game modes) |
| Display 0 in Zen (atlas) | Same scanout 0, covered by the agent's atlas overlay (D5, S5) | Per-window pixels for Zen |
| Display 1 | virtio-gpu scanout 1 → IOSurface | Unused: viogpu3d drives one output (S5); kept for a multi-head driver |
| Input | QEMU input devices driven by the host over QMP `input-send-event` (D4) | Keyboard, absolute tablet, relative mouse, wheel |
| Files | virtiofs (or SMB fallback) | Shared folders |
| Audio | QEMU audio device → CoreAudio | Playback and capture |

## Decision log

Status values: **Decided**, **Provisional** (needs a named spike in
[09-roadmap.md](09-roadmap.md) before we depend on it), **Open**.

| ID | Decision | Status | Why |
|----|----------|--------|-----|
| D1 | QEMU + HVF, not Virtualization.framework | Decided | VZ does not support Windows guests or custom devices; our GPU path is a virtio-gpu extension |
| D2 | Base on **UTM's QEMU fork** (`utmapp/qemu`, `utm-edition`), pinned, plus our own small patch series | Decided | It already carries the Neptune virtio-gpu capset, macOS GL/Metal plumbing and `hvf,ipa-granule-size` |
| D3 | D3D11 via Neptune/Triton with DXMT as the host backend | Decided | Only working open D3D11 path for Windows-on-QEMU-on-macOS |
| D3a | **D3D12 is mapped through MoltenVK**: Neptune D3D12 calls → vkd3d-proton on the host → Vulkan → MoltenVK → Metal. Fully bundled, native arm64, no Rosetta | Decided (owner, 2026-11-23); feasibility: S8 says **patch**, with KosmicKrisp the better base (2026-11-23). **Driver: MoltenVK** (owner, 2026-11-23, over S8's KosmicKrisp recommendation). KosmicKrisp stays the documented alternative; the driver is swappable (`VKD3D_VULKAN_LIBRARY`; no Vulkan loader in this path). **WP7.5 (2026-11-24): a D3D12 device on patched MoltenVK, FL 11_0 / SM 6.0, no capability bypass** ([spikes/WP7.5-d3d12-host-backend.md](spikes/WP7.5-d3d12-host-backend.md)). **Superseded by D3c (owner, 2026-12-13):** a native Metal 4 backend replaces this route; vkd3d-proton stays as the reference backend | Open-source and redistributable, unlike D3DMetal. D3DMetal stays an optional user-supplied alternative, never a requirement. S8 ([spikes/S8-d3d12-moltenvk.md](spikes/S8-d3d12-moltenvk.md)): vkd3d-proton builds natively with a small port patch. Neither driver gives a device unmodified: MoltenVK 1.4.2 lacks 4 hard requirements, KosmicKrisp (Mesa 26.3.1) lacks 2 (transform feedback, 1-texel buffer alignment), and both of those are patchable in vkd3d-proton. With the checks bypassed: MoltenVK 461/578 tests at FL 11_0, KosmicKrisp 510/578 at FL 11_1, both SM 6.0, and the demos render on both. FL 12_0 / SM 6.x need sparse residency, denorm controls, int64 atomics and more |
| D3b | Guest D3D12 driver: use upstream's if it ships; **write our own D3D12 UMD + Neptune D3D12 protocol if necessary**, reusing the existing KMD. Host-side D3D12 work starts now regardless | Decided (owner, 2026-11-23). **Trigger reviewed 2026-11-23 (WP7b.0): not fired.** Upstream ships it: Triton has a D3D12 DDI and v0.6 exports `OpenAdapter12`. We use upstream's and supply the host vkd3d-proton library (WP7.5) | D3D12 must not be hostage to another project's schedule; trigger and design in 04; review in [spikes/WP7b0-d3d12-trigger-review.md](spikes/WP7b0-d3d12-trigger-review.md) |
| D3c | **D3D12 gets a native Metal 4 backend: DXMT's D3D12 (UTM's `utmapp/dxmt` fork, which builds it into the same native umbrella as D3D11/DXGI), moved onto Metal 4 (MTL4 command buffers and allocators, argument tables, residency sets, placement sparse heaps, `MTL4Compiler`). DXIL goes through Apple's Metal Shader Converter** (`libmetalirconverter`, loaded at runtime; DXBC keeps DXMT's `airconv`). Supersedes D3a as the D3D12 route; vkd3d-proton stays buildable as the reference backend until the new one passes the ladder | Decided (owner, 2026-12-13, over the note's staged recommendation: "implement right to Metal 4"); work package WP7.10. **No Rosetta 2** (owner, 2026-12-13): nothing in the runtime, build or comparisons may need it, so no D3DMetal or Game Porting Toolkit, even as a comparison. KosmicKrisp is not pursued for this route unless the owner asks. **WP7.10b (2026-12-14):** until Apple's converter is installed and wired, DXIL runs on DXMT's own airconv at an honest SM 6.1 (the runtime's minimum for DXIL); Neptune claims DXIL from the library's own export, no capset override. **WP7.10b part 2 (2026-12-14):** with Apple's converter (4.0.4, owner-installed, "Bundle it") DXIL compiles through it at SM 6.6 | One translation layer instead of two; one umbrella for D3D11/DXGI/D3D12, which is what Neptune's embedder API assumes (events, sharing, heap import); MoltenVK is deprecated upstream (2026-11-25). Converter licence: Apple's, redistribution only for shader conversion, owner reads it before it is bundled (docs/10). [spikes/WP7.6-d3d12-metal4.md](spikes/WP7.6-d3d12-metal4.md) |
| D4 | Do **not** use SPICE or QEMU's `-display dbus`. Add a small QEMU display backend (`ui/seemless`) that exports scanouts as a ring of IOSurfaces handed over as Mach send rights via a bootstrap name; input goes over QMP `input-send-event` | Decided (S3, 2026-11-23); built as `patches/qemu/0001` in WP3.1, Metal path verified 2026-11-24 | dbus cannot drive the GL device on macOS (no EGL, no macOS texture export, no Mach ports). Spike hand-off costs ~0.1 ms; +6 ms key→glass vs `cocoa` when drawing on frame arrival ([S3 note](spikes/S3-display-export.md)) |
| D5 | Seamless pixels via WGC per-window capture blitted to an **atlas**, presented as a click-through topmost overlay over the guest desktop on **scanout 0** (scanout 1 is reserved for a multi-head driver) | Decided 2026-12-13 by the S5/WP5.4 session (proposal from S5), approved by the coordinator session on the owner's delegation; the owner may overrule it (was "atlas on scanout 1"). Built in WP5.4 | Solves occlusion without modifying the GPU driver. S5: WGC works on viogpu3d with no border or prompt, but the driver is single-head (`MAX_CHILDREN 1`), so a second scanout needs a KMD change. Alpha does not survive the scanout ([S5 note](spikes/S5-atlas.md)) |
| D6 | Agent in Rust, cross-compiled from macOS (`aarch64-pc-windows-gnullvm` with LLVM-MinGW since 2026-12-14, docs/10 Q12; `aarch64-pc-windows-msvc` via `cargo-xwin` before, still a local option) | Decided | No Windows machine needed for the agent inner loop; no Microsoft CRT/SDK in published builds |
| D7 | Host↔agent protocol: length-prefixed Protobuf over virtio-serial | Decided | vioserial is a mature signed driver; schema shared by Swift and Rust |
| D8 | Image built by **apply-time debloat in WinPE** from the user's stock ISO, following the Tiny11 removal set as a recipe | Decided (S4, 2026-11-23) | Tiny11 Builder is Windows-only and has no licence; see 03 |
| D9 | x86/x64 apps run via Windows' own Prism | Decided | Nothing to build |
| D10 | Host app in Swift; **minimum macOS 26**; Apple silicon only | Decided (owner, 2026-11-23) | One modern baseline: current Metal for MoltenVK and the render servers, KosmicKrisp (needs macOS 26) available on every supported Mac, current AppKit/SwiftUI APIs. Every binary we build, including dependencies, targets `MACOSX_DEPLOYMENT_TARGET=26.0` |
| D11 | Distribution: Developer ID + notarization, outside the App Store | Decided | GPL child processes, optional user-supplied frameworks |
| D12 | **UTM's prebuilt drivers need neither test-signing nor a Secure-Boot change**: they are Microsoft **attestation-signed** (HWCC catalog) plus embedded EV signatures (Turing Software LLC), so they load under standard ARM64 code integrity. Test-signing + Secure-Boot-off apply only to **our own** unsigned builds before attestation (WP4.6); our firmware runs without Secure Boot regardless | Decided for the UTM path (S2, 2026-11-23); empirical load-in-guest still unrun | Signatures read from the v0.6 release binaries. For own-built drivers, production still needs an EV cert + Hardware Dev Center attestation ([S2 note](spikes/S2-windows-graphics.md)) |
| D13 | Guest window chrome stays Windows-drawn; host windows are borderless with macOS shadow | Decided | Matches user expectation from Parallels; avoids per-app non-client hacks |
| D14 | **One Mac process per running Windows program in Zen** (`SeemlessAppHost`, WP6.8): a generated bundle per (VM, `app_key`) named after the executable, cloned from Seemless's own binary and launched through LaunchServices. Each host reads frames from its own `DisplayClient`. Agent requests and QMP input go through per-host Unix-socket relays in the main app, which speak the agent protocol and a QMP subset and are checked against the main app's window model. Not XPC | Decided (owner requirement 2026-12-13: Cmd-Tab entry per program named after its .exe, own Dock tile and icon) | macOS groups Cmd-Tab and Dock by process. The display already serves several clients, so no pixels cross processes. The relays let the host run the unchanged `ZenSession`. XPC services cannot be separate Dock apps. docs/05 "Per-app host processes" |
| D15 | **The guest never sleeps**: sleep, hibernate, hybrid sleep, display off/dim (also on the lock screen), disk off, PCIe ASPM and USB selective suspend are off on AC and DC, and hibernation is off. The agent service re-applies this at every start; `image/winpe/firstboot.cmd` sets it for new VMs | Decided (owner, 2026-12-14: "power options will be handled by the host only") | Pause/stop are the host's. A display that turns off blanks the exported scanout (Zen goes black). Updates can reset the scheme. Guest hibernate was already broken with viogpu3d (S6b); host-side suspend for WP1.5 needs another route. docs/06 "Power" |
| D16 | **The session agent runs elevated** when the signed-in user is an administrator: the LocalSystem service launches it with the user's linked (full) token (`WTSQueryUserToken` → `TokenLinkedToken` → `CreateProcessAsUser`), no UAC prompt. Falls back to the filtered token for standard users, after 3 elevated starts that die within 20 s, or with `HKLM\SOFTWARE\Seemless\Agent` `ElevateSession` = 0 | Decided (coordinator for the owner, 2026-12-14) | At medium integrity UIPI refuses `SetWindowPos` on programs run as administrator (`vm open` starts installers elevated), so Zen could not move or resize them. `uiAccess` would also cross UIPI but needs a trusted signature and a secure install path, and does not let the agent read elevated processes. Host trust is unchanged: the guest stays untrusted. The agent starts no programs, so nothing inherits the token. docs/06 "Agent processes" |
| D17 | **No environment switches anywhere.** Every setting is user-accessible configuration in the app (per-VM settings in `config.json` and the app's settings UI, mirrored by `seemlessctl vm set`), or a typed `seemlessctl` option for developer tools such as `bench`. The app may pass a setting to QEMU and its renderer as an internal variable it sets itself (e.g. `NPT_BACKEND`, `DXMT_D3D12_METAL4` from "Direct3D 12 submission"), but renderer variables from the user's environment never reach QEMU or the bench host (`QEMUCommand.processEnvironment`). | Decided (owner, 2026-12-14) | Users and testers should never need a shell to change behaviour, and a stray variable must not change what the app does. Graphics done in WP7.10d (patch 0004). App shell and kit done 2026-12-14: app settings (`AppPreferences`, Settings ▸ General/Developer), typed app launch arguments for test hooks (`AppLaunchArguments`: one-shot `--open`, `--firstrun-*`, `--display-*`, never stored), typed `seemlessctl` options (`--prefix`, `--image-assets`, `--guest-drivers`, `--agent-link-skip`); `scripts/check.sh` fails on any environment read in `app/` or `SEEMLESS_*` read in `kit/`. Zen and app hosts: `DeveloperSettings` (`<root>/developer.json`), their own session. |
| D18 | **FineWine runner**: a Seemless VM can be a FineWine prefix's runner through an explicit runner contract (FineWine `runtime.json` format 3, `kind: runner`), not by impersonating Wine. FineWine execs `Seemless.app/Contents/Helpers/seemless-finewine-runner` once per launch with typed arguments (contract v1 pinned in the note §2A: format 3 schema, `runnerTarget`/`runnerKey`, commands, exit statuses, result file, signals); the runner talks to the app's runner broker (per-user Unix socket), which auto-starts the VM, launches in Zen with per-app hosts and leaves the VM running; the guest program is ended gracefully (forced after 10 s) when the runner is killed. Programs are installed in the guest (the prefix's `drive_c` is unused); several prefixes may share a VM; the VM name is the target id. FineWine program variables are dropped with a log note. Registered only in FineWine's Runtimes folder, by a Settings toggle (off by default) or `seemlessctl finewine install-runner`; nothing is registered with Steam. **Play without copying (owner, 2026-12-15):** the game folder is mounted, not copied: runner `play` (§2A.11, `play.v1`, agent 0.0.21) shows it in Windows as an exFAT "game disk" built from the Mac folder at a folder FineWine names, unmounted on every exit path; guest writes are kept aside and applied to the Mac folder after a clean unmount (or kept as pending writes) ([spikes/S7-shared-folders.md](spikes/S7-shared-folders.md)). The guest side launches through a new agent capability `process.v1` (unelevated with Explorer as parent process, job object, exit code back) | **Decided** (owner, 2026-12-14, Q1–Q9 in the note §3; Q1: "Yes, in parallel": FineWine's side is built alongside, against the pinned contract). The once-provisional guest launch is proven (agent 0.0.17 on 'Windows 11', note §6): Explorer as parent gives a Medium, non-admin program with exit codes, job-tree waiting and terminate; the process object needs the shell token's DACL, owner and label, packaged apps go through the unelevated helper and are followed by AppUserModelID. Work package WP6.9 (two tracks) | FineWine's runtime format is Wine-only: `problems()` needs a wineserver and `lib/wine`, launch requires the exe inside `drive_c`, and a fake loader would have to read `WINEPREFIX` (D17). Exec + JSON keeps GPL-3.0 FineWine and MIT Seemless at arm's length. The app must broker because the agent channel serves one client and the program is shown in Zen. [spikes/finewine-runner.md](spikes/finewine-runner.md) |
| D19 | **UAC keeps Windows' secure desktop; Zen shows only the prompt.** `PromptOnSecureDesktop` stays on (never turned off by the image or the agent). The agent's LocalSystem watcher in the console session reports the secure desktop and the prompt's rectangle (`SessionState.secure_desktop`, `secure_prompt`); Zen holds every program window's picture and input and shows one "User Account Control" window cropped from the scanout to that rectangle, with real input mapped to it | Decided (owner, 2026-12-19) | More secure than prompting on the user's desktop, where any program at the same integrity could see or click the prompt. The only cost is a SYSTEM watcher process in the console session that reads window lists and prints, taking no input. Turning the secure desktop off (the earlier plan in docs/05) was rejected. docs/05 "Elevated windows (UAC)", docs/06 "System" |
| D20 | **The VM page's terminal is an unelevated PowerShell started through `process.v1`** (interactive launches: stdin pipe, `ProcessInput`, agent 0.0.30), in the user's session with Explorer as parent, like every host launch; **the event log is read by the service**, read-only, from a fixed channel list (System, Application, Setup and the agent's own lines; never Security) | Decided (2026-12-19, session for the owner's Log/Terminal request; elevated shells are the owner's to ask for) | The agent already never elevates for a host (D18); an elevated shell one click from the Mac would be a standing admin prompt with no UAC. Inside the shell, `Start-Process -Verb RunAs` still works through Windows' own prompt (D19). Pipes instead of a pseudo console (ConPTY): no terminal emulator on the Mac and nothing to sanitise but text. The service reads the log because it runs before sign-in. docs/05 "Log/Terminal page", docs/06 events.v1 and shell.v1 |
| D21 | **Windows always sees the real Mac it runs on; there is no setting.** Every VM start reads the host (`HostHardware`: sysctl and the IORegistry, nothing hard-coded) and reports it in SMBIOS (Apple Inc., the Mac's marketing name, model identifier, board name, chip and top clock, system firmware version as the BIOS, memory vendor/type, chassis by kind of Mac), the ACPI OEM IDs (`APPLE`, model) and the system disk (`APPLE SSD`, the Mac SSD's firmware revision); patch 0005 empties the FADT hypervisor vendor. Serials and the SMBIOS UUID come from the VM's own seed (a VM without one: derived from its MAC); the Mac's serial number, hardware UUID, provisioning UDID and order number are never read. Replaces the 2026-12-14 per-VM "Present as a physical PC" switch, the fictional Contoso laptop/desktop profiles and every override (manufacturer, model, NIC OUI, new serials): old configs load with only their seed kept | Decided (owner, 2026-12-19: "It will ALWAYS be Mac hardware being reported, based on the mac hardware it is really running"; "The user will not be able to override this") | Truthful names for hardware the VM really runs on, without handing the (untrusted) guest anything that identifies the Mac. **When the Mac changes:** a VM copied or moved to another Mac reports that Mac at its next start; Windows sees a new motherboard (model, board, CPU, BIOS) with the same serials and UUID, and may ask to be activated again; anti-cheat or licensing that ties itself to hardware may notice. A macOS update that changes the system firmware changes the BIOS version string, like a firmware update on a PC. First start of an existing VM after this change: same effect (Contoso or QEMU → Mac) |
| D22 | **Guest Vulkan runs on Venus with KosmicKrisp (Mesa's Vulkan on Metal) as the host driver**, built from the pinned Mesa by `build-deps.sh kosmickrisp` with `patches/mesa/` and shipped in the app; **MoltenVK is the per-VM fallback** (VM Settings ▸ Graphics & Network ▸ Vulkan driver, `vm set --vulkan-driver kosmickrisp\|moltenvk`). The app hands virglrenderer the driver's absolute path (`VKR_VULKAN_LIBRARY_PATH`, set by `QEMUCommand` only; `patches/virglrenderer/0003`); D3D12 (D3a/D3c) is unchanged | Decided (owner, 2026-12-20: "This is good / Lets build this" on `docs/spikes/vulkan-guest-plan.md`) | UTM's guest Venus ICD only offers `VK_KHR_swapchain` (and Vulkan above 1.2) when the host driver imports SYNC_FD semaphores; MoltenVK has none, KosmicKrisp has it, so on KosmicKrisp the guest sees Vulkan 1.4 with a swapchain and Vulkan games can present (WP7.11). Cost: a second Vulkan driver to pin and patch, and LLVM/libclc at build time. KosmicKrisp is young: every allocation Venus makes is host-imported memory, which needed `patches/mesa/0001` |
