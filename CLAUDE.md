# Seemless — instructions for implementing sessions

Seemless runs a minimal Windows 11 ARM VM on Apple silicon Macs (QEMU + HVF)
and shows each Windows window as a native Mac window. The plan lives in
`docs/`. The repo is at the planning stage: no product code exists yet.

## Start of every session

1. Read `docs/STATUS.md` (current state, next work package).
2. Read `docs/09-roadmap.md` for the work package, then the docs it names.
3. Check `docs/01-architecture.md` → Decision log. "Provisional" decisions
   need their spike done before you build on them.

## Rules

- Never commit, and never offer to. The owner makes all git commits. Leave
  changes in the working tree and summarise what changed.
- One work package per session. Finish with its acceptance check passing and
  paste the real output. Then update `docs/STATUS.md`.
- If reality contradicts a doc, fix the doc in the same change. The docs are
  the handover between sessions.
- Features land in `kit/` (`SeemlessKit` + `seemlessctl`) or the Rust agent
  with tests before any UI.
- The guest is untrusted. Validate everything it sends
  (`docs/06-guest-agent-protocol.md`).
- Pin every external source by commit SHA in `scripts/versions.lock`. Record
  licence and URL in `THIRD_PARTY.md` when adding a dependency.
- Never commit or bundle: Windows ISOs/images/keys, Microsoft tools,
  Apple's `D3DMetal.framework`, Tiny11 Builder code or binaries.
- GPL code (QEMU) stays in `vendor/` and `patches/`; never copy it into
  `kit/`, `app/` or `guest/`.
- Keep QEMU patches small and outside virtio-gpu/Neptune code.
- Graphics bugs: reproduce in UTM with the same pinned versions first when
  possible. Fixes stay local in `patches/` for this project; nothing is sent
  upstream (owner, 2026-11-24).
- No performance change without before/after numbers from `seemlessctl bench`.
- You cannot see the screen: use `seemlessctl screenshot` and agent
  diagnostics to verify visual results, and say so when something was not
  visually verified.

## Layout (target; see docs/01)

`app/` Xcode app + helper · `kit/` Swift package + CLI · `guest/agent/` Rust
· `guest/tools/` tools ISO · `image/` unattend, recipes, WinPE script ·
`proto/` protobuf · `patches/` · `vendor/` submodules · `scripts/` ·
`build/` (gitignored) · `docs/`.

## Commands

- Tool check: `scripts/bootstrap.sh` (`--strict` makes later-milestone tools fatal)
- Everything that runs without a VM (also what CI runs): `scripts/check.sh`
- Swift: `swift build --package-path kit`, `swift test --package-path kit`
- CLI: `kit/.build/debug/seemlessctl --help`
- Rust: always use rustup's cargo, `~/.cargo/bin/cargo`. On this Mac Homebrew's
  `cargo` comes first on PATH and ignores `guest/agent/rust-toolchain.toml`
  (pinned 1.99.1). Scripts source `scripts/lib/rust-env.sh`, which also
  finds Homebrew's keg-only `rustup` (how GitHub's runners install it).
- Agent logic tests (macOS): `~/.cargo/bin/cargo test --manifest-path guest/agent/Cargo.toml -p windows-model`
- Agent Windows build (from M4): `guest/tools/build-agent.sh` (stages
  `build/guest-tools/agent`). Published builds use LLVM-MinGW,
  `aarch64-pc-windows-gnullvm` (docs/10 Q12): no Microsoft CRT/SDK. Needs
  `rustup target add aarch64-pc-windows-gnullvm` (inside `guest/agent`) and the
  toolchain pinned in `versions.lock`, fetched by `scripts/bootstrap.sh
  --fetch-llvm-mingw` into `build/toolchains/` (owner approved 2026-12-14).
  The script fails if an exe imports a non-system DLL. `--msvc` is the
  optional local cargo-xwin path (Microsoft's CRT/SDK; never publish it).
  By hand, run cargo **inside `guest/agent`** (rustup picks the pinned
  toolchain by the current directory, not by `--manifest-path`) with
  `CARGO_TARGET_AARCH64_PC_WINDOWS_GNULLVM_LINKER=<llvm-mingw>/bin/aarch64-w64-mingw32-clang`:
  `cd guest/agent && ~/.cargo/bin/cargo build --target aarch64-pc-windows-gnullvm --release`
- Host stack (S1): `scripts/build-deps.sh fetch`, then `scripts/build-deps.sh all`
  (or named components; `--force <name>` to rebuild). Output in `build/prefix`,
  logs in `build/logs/`.
- VM (M1): `seemlessctl vm create|show|run|status|pause|resume|stop|delete`,
  `seemlessctl disk info|snapshot|reset|resize`, `seemlessctl stack`. Use
  `--root <dir>` for a throwaway storage root in experiments. Where things
  are is typed options, never environment variables (D17): `--prefix <dir>`
  (host stack, any VM command and `stack`), `image build|payload` and
  `vm open --image-assets <dir>`, `tools --tools <dir>`,
  `drivers status --guest-drivers <dir>`; `vm run --agent-link-skip
  all|time|hostinfo` (repeatable) is the agent-link debugging switch.
- VM settings: `seemlessctl vm set` (cpus, memory, disk grow, boot order, TPM,
  firmware wait, forwards, `--resolution auto|WxH` = Windows' monitor
  resolution, auto = the Mac's built-in display (points with standard
  scaling, pixels with retina), also while running, asked for again until
  Windows takes it (docs/05 "Monitor resolution"; VM Settings ▸ Display),
  `--system-sounds on|off` = Windows system sounds,
  off by default, also while running (docs/06 "Windows system sounds"; in the
  guest `seemless-agent-svc sounds`), no identity setting: Windows always sees this Mac (owner, D21;
  `HostHardware` reads sysctl/IORegistry at every start: model, chip,
  firmware, memory, SSD; serials/UUID from the VM's seed, never the Mac's;
  another Mac = another identity), docs/spikes/vm-identity.md; check with
  `vm probe-identity --out x.txt` on a stopped VM, snapshot the disk first), `vm media attach|detach|list`, `vm restart`,
  `vm firmware reset-vars|reset-tpm`, `tools install --name <vm>` (tools CD +
  drivers into a VM with or without an agent; the app does it by itself at
  start once per tools version, docs/06 "Installing tools without an
  agent"); agents older than the guest tools are updated in place by
  themselves (app, `vm run --tools <dir>`, FineWine's runner/broker; never
  downgraded; backoff on failure; `tools info` shows the record and error;
  `vm run --agent-link-skip tools` turns it off; docs/06 "Automatic tools
  updates"), `vm screendump --out x.png` (see the
  guest screen yourself), `vm run --firmware-setup|--cd-prompt`,
  `vm open <installer.exe|.msi>` (Open in Seemless; VM must be running).
- App (WP3.0): `scripts/build-app.sh [--open]` → `build/app/Seemless.app`.
  Signed with `--sign-identity <id>` (or `SEEMLESS_SIGN_IDENTITY`), else "Seemless Self-Signed", else the
  first "Apple Development:" identity, else ad-hoc (`-` forces it); a stable
  identity keeps the Keychain's Always Allow for the Windows password across
  rebuilds.
  If `xcode-select` points at the Command Line Tools it fails (SwiftUIMacros):
  set `DEVELOPER_DIR` to Xcode's `Contents/Developer`.
  **The app reads no environment variables (D17):** settings are in
  Seemless ▸ Settings (General: storage folder, screenshots; Developer:
  host stack / image assets / guest drivers folders, driver URL, display
  log), and checks use typed launch arguments (`AppLaunchArguments`, table
  in `docs/testing/desktop-mode.md`), e.g.
  `scripts/build-app.sh --open -- --root <dir> --open new-vm` (or
  `open -n build/app/Seemless.app --args …`; debug builds: `--quit-after <s>`
  quits as ⌘Q does and answers the quit alert). `--root <dir>` is a throwaway
  root; `--open new-vm` (`new-vm-automatic`, `new-vm-about`) opens the New VM
  sheet for screenshots. `scripts/check.sh` fails on any environment read in
  `app/` or `SEEMLESS_*` read in `kit/`. Screenshot its window with
  `screencapture -x -o -l <windowid>` (window id via CGWindowListCopyWindowInfo). Without
  Screen Recording (this Mac), `--capture-window <png> [--capture-after s]`
  makes the app draw its own window into a PNG (glass draws flat).
- Release app (P1, WP8.1/8.2/8.5; runbook `docs/release.md`):
  `scripts/package-release.sh` → `build/release/` (self-contained
  `Seemless.app` with the guest tools in `Resources/guest-tools` (built by
  `guest/tools/build.sh`: needs the gnullvm target + LLVM-MinGW), dmg, zip; audit, ad-hoc signing without
  `--sign-identity` (flags `--sign-identity`, `--keychain`,
  `--notary-profile`; the `SEEMLESS_SIGN_*`/`SEEMLESS_NOTARY_PROFILE`
  variables still work for CI, flags win); Preview 1 uses the owner's self-signed identity
  from `scripts/release/make-signing-cert.sh`, not notarized. Never create
  that identity yourself; test with a throwaway keychain and
  `--keychain`).
  `scripts/release/source-archive.sh` writes the source offer. Every
  library in the app is built from pinned source (`build-deps.sh` builds
  GLib, OpenSSL & co. hermetically, without Homebrew's bottles); the
  bundler refuses Homebrew libraries.
  The app and `seemlessctl` inside a bundle use the bundled stack
  (`HostStack.locate()`); test relocated bundles under `sandbox-exec`
  denying `build/prefix` and `/opt/homebrew` rather than renaming the
  prefix other sessions use.
- CI channels (P8, `docs/ci-plan.md` "What is built"): `.github/workflows/`
  `nightly.yml` (daily, skipped without build-affecting changes), `beta.yml`
  (push to `beta/**`), `release.yml` (push to `release/<x.y.z>`, equal to
  `Seemless.version`), all on the reusable `build-release.yml`
  (`package-release.sh --label … --bundle-version <UTC YYYYMMDD.HHMM>`).
  Owner secrets/variables: `MACOS_SIGNING_CERTIFICATE(_PASSWORD)`,
  `METAL_SHADER_CONVERTER_PKG_URL` (required for releases; nightlies and
  betas without it use `package-release.sh --no-metal-shader-converter`). Actions are used by SHA pinned in
  `versions.lock` (`check.sh` checks).
- Windows image (M2): `seemlessctl image inspect <iso>`, `image build --iso`,
  `image payload --out`, `image result`. Runbook: `docs/testing/first-iso.md`.
- Guest power and elevation (D15/D16, agent 0.0.12): the service re-applies
  "never sleep" at every start (`svc/src/power.rs`) and launches the session
  agent with the user's elevated token (`svc/src/launch.rs`). In the guest,
  `seemless-agent-svc power` prints the power values (`power apply` sets
  them); `HKLM\SOFTWARE\Seemless\Agent` `ElevateSession`=0 runs it unelevated.
- Game capture (agent 0.0.24, docs/06 "Game capture"): without the Xbox Game
  Bar package the service sets Game DVR off at every start (HKLM policy,
  default profile, user before each session start; `svc/src/gamedvr.rs`),
  so games don't trigger the `ms-gamingoverlay` Open With prompt; Lean's
  recipe has `registry/game-dvr.reg`. In the guest `seemless-agent-svc
  gamedvr [apply]`.
- Log/Terminal page (WP6.10, agent 0.0.30, docs/05 "Log/Terminal page",
  D20): VM page's fourth view (`terminal` symbol; `--open log:<vm>`).
  `seemlessctl agent events --name <vm> [--severity warning] [--channel
  Setup] [--follow s]` (events.v1, the service reads the event log; never
  Security), `agent shell --name <vm> [--command 'Get-Date']…` (shell.v1,
  unelevated PowerShell over pipes), `vm boot-log --name <vm>` (boot steps
  as the page shows them). Tests: `swift test --package-path kit --filter
  ConsoleTests`; agent `cargo test -p svc events`, `-p session interactive`.
- Agent protocol (M4): schema `proto/seemless.proto`; after editing it run
  `scripts/gen-proto.sh` (Swift; `--check` in CI). Rust regenerates on build.
  `seemlessctl mock-agent --socket /tmp/x.sock [--script proto/mock/notepad.json]`
  serves a fake agent; `seemlessctl agent hello|info --socket <path>` (or
  `--name <vm>`) talks to it. `agent windows [--follow s]` prints a VM's
  real window list, `agent hittest --id N x y` one hit test (WP5.2), `agent close --id N` closes a guest window,
  `agent programs [--search w] [--icons <dir>] [--launch <key|name>]` the installed
  programs (ListApps/Launch, agent 0.0.13; the app's Programs grid, docs/05),
  `agent notifications [--follow s] [--activate id] [--dismiss id] [--icons dir]` the guest's
  Windows toasts as the app would post them (notifications.v1, agent 0.0.15; per VM
  `seemlessctl zen --notifications on|off`, VM ▸ Show Windows Notifications; docs/05
  "Notifications"). `agent clipboard --name <vm> --text '…' | --png <file> |
  --from-pasteboard` puts text/PNG on the guest's clipboard (clipboard.v1,
  agent 0.0.29, WP4.5a; Mac → Windows only, pushed while a guest window is
  frontmost; per VM `seemlessctl zen --clipboard on|off`, VM ▸ Share Mac
  Clipboard with Windows; docs/06 "Session agent: clipboard"). `agent atlas [--seconds N]
  [--check-pixels]` holds the atlas lease, prints validated `AtlasFrame`s
  and checks every display frame's slots (WP5.4);
  per VM, `seemlessctl zen --atlas off` (VM ▸ Use Per-Window Capture in Zen) runs Zen without the atlas (tier 2 only).
  Keyboard (desktop window and Zen, docs/07 "Keyboard"): Mac style by default (⌘C/⌘V/… are Ctrl
  shortcuts; Zen keeps ⌘W for closing the window), a lone ⌘ tap sends nothing; per VM
  `seemlessctl zen --keyboard mac|pc --windows-key on|off` (Display ▸ ⌘ Alone Opens Start). Socket paths must be under 104 bytes: use
  `/tmp`, not the scratchpad.
- Guest programs and FineWine's runner (WP6.9, D18, process.v1, agent 0.0.17;
  `docs/spikes/finewine-runner.md`): `seemlessctl agent launch --name <vm>
  --path 'C:\…\x.exe' [--arg a]… | --app-key <key> [--wait tree|process]
  [--kill-after s] [--force]` starts a program unelevated (Explorer as
  parent) and exits with its code (& 0xFF); arguments that start with `-`
  need `--arg=-x`. The agent channel takes one client: with the app in Zen
  use the runner instead. `seemlessctl finewine install-runner|uninstall-runner|status
  [--finewine-root <dir>]` writes FineWine's `Runtimes/seemless/runtime.json`
  (never Steam; app: Settings ▸ General ▸ FineWine). The runner is
  `Seemless.app/Contents/Helpers/seemless-finewine-runner` (contract v1 §2A,
  argv only); `--root <dir>` is a Seemless-only test option. It talks to the
  app's broker (`/tmp/seemless-<uid>/runner*.sock`) and starts the app with
  `--runner-broker`; `seemlessctl finewine broker --root <r> --agent-socket
  <mock socket>` is a broker without the app. Contract test:
  `swift test --package-path kit --filter FineWineRunnerContractTests`
  (fixtures in `kit/Tests/SeemlessKitTests/Fixtures/finewine-runner-v1/`;
  mock agent script `proto/mock/process.json`).
  `run-file` (WP6.9d, §2A.10): the Mac file goes on a read-only USB drive
  labelled `SLFILE` (never `SLRUN`) and runs unelevated like `launch`.
  Byte channels (WP6.9c, §2A.9, agent 0.0.20): runner `channel --prefix
  --target --name <[a-z0-9-]>` hot-adds port `app.seemless.chan.<name>`
  (QMP, kit `GuestChannels`), socket in `/tmp/seemless-<uid>/chan/`, at
  most 4 per VM, gone when QEMU stops; the service's `PrepareChannel` lets
  unelevated programs open it (call it before every use: a Windows restart
  resets the ACL). Tests: `--filter GuestChannels`.
  `play` (WP6.9e, §2A.11, agent 0.0.21): `--folder <Mac game folder>
  --mount-at 'C:\…\<appid>' --path '{game}\x.exe'`; the folder is an exFAT
  disk (`kit/Sources/SeemlessKit/GameDisk/`) mounted at that folder, writes
  applied after a clean unmount or kept pending (`seemlessctl game-disk
  pending|apply|discard [--root]`; `game-disk serve|commit` for
  experiments); `--deps auto` (default) installs the game's Steam
  `installscript.vdf` (or `<appid>_install.vdf`) redistributables via the service, recorded in
  `vms/<name>/game-dependencies.json`. Tests: `--filter
  "ExFATVolume|GameDiskCommit|GamePlayRule|GameDependency"`.
- Real peripherals only (owner, non-optional; `docs/spikes/real-input-only.md`):
  guest input passes kit `RealInputGate` (HID-system events from real
  devices; no posted CGEvents, no virtual HID, no machine-regular clicking)
  and goes only over the VM's inherited `seemless-input` monitor (QEMU
  patch 0006; there is no `input.sock`). Seemless's own typing and clicking
  test paths (`--display-type`, `--display-keys`, `developer --zen-script`,
  `vm run --firmware-setup`, bench d3d12 guest typing, QEMU's Cocoa window)
  exist only in debug builds (Swift define `SEEMLESS_INPUT_AUTOMATION`).
  Tests: `swift test --package-path kit --filter RealInputTests`. Agent
  0.0.19 drops injected input in the guest (`session/src/input_guard.rs`).
- Zen mode (Z1 preview, docs/05): needs a VM run with `--export-display`.
  `--open zen:<vm>` (app launch argument) enters it at launch,
  `seemlessctl developer --agent-socket <mock-agent socket>` (app: Settings ▸
  Developer; `--clear-agent-socket` undoes it) drives windows from a script
  instead of the VM's agent, and Zen draws guest pixels at the VM's display
  scaling (standard 1 pt, Retina 1 screen pixel; `seemlessctl zen --scaling`).
  `--open display:<vm>` runs Show Display at launch
  (the desktop window for an exported display); `--display-type 'text\n'`
  then types into it through the window (lowercase, digits, space, `\n`;
  synthetic CGEvents need a permission this Mac lacks), and
  `--display-scale <pt>` sets points per guest pixel.
  `--open select:<vm>` only selects a VM (for
  screenshots of the running layout). **No Zen environment switches (D17):**
  per-VM Zen settings are in `display.json` (`seemlessctl zen [--app-hosts]
  [--atlas] [--scaling]`, the VM menu), developer ones in `<root>/developer.json`
  (`seemlessctl developer`, Settings ▸ Developer); both are read when Zen
  starts. `developer --zen-stats on` logs hit
  tests, `SetWindowRect`s and frames every 10 s, and each click's guest pixel;
  `--zen-script '<steps>'` runs the WP5.3 test script (single-process Zen).
  Per-app hosts (WP6.8, on by default; per VM: VM ▸ Show Programs as Separate Mac
  Apps, `zen --app-hosts on|off`): each program is its
  own Mac app (`<root>/app-hosts/`); `developer --minimize-test <s>` Dock-minimises and
  restores each host's first window (check with `lsappinfo list`).
  Real Windows windows before the agent exists: run
  `proto/mock/zen-guest-helper.ps1` in the guest (needs the guest's network)
  and `mock-agent --script proto/mock/notepad-live.json`. Test list and
  results: `docs/testing/seamless.md`.
- Desktop mode and first run (P2, `docs/testing/desktop-mode.md`): the app
  starts VMs exported; the desktop window opens only from Show Display
  (owner, 2026-12-20; also by itself for firmware-setup/installer-media
  starts and the first run's licence page; docs/05 "Mode transitions"). Launch arguments:
  `--open welcome` shows the first-run flow; `--firstrun-iso <iso>`,
  `--firstrun-profile lean|leanXbox|fat`, `--firstrun-go`
  run it without clicks. Desktop window: `--display-resize WxH`
  (points), `--display-fullscreen`, `--display-keys ctrlAltDelete` (any
  `GuestKeyCombo`), `--display-type` takes `{cmd}`, `{cmd+a}`, `{shift+h}`,
  `{ret}`, `{wait}`; `--display-delay <s>`; `--display-log` (or Settings ▸
  Developer) logs size requests. Guest drivers for installs: an explicit
  folder (Settings ▸ Developer, `--guest-drivers`; `seemlessctl drivers
  status --guest-drivers`), the bundle's `Resources/guest-drivers` (empty
  in releases), the downloaded `<root>/guest-drivers`, or
  `build/guest-drivers` (viogpu3d + netkvm + vioserial copied from
  `build/s3/drivers` and `build/wp42/drivers`). Releases download UTM's
  signed viogpu3d on first run (Q13): `seemlessctl drivers [status]`,
  `drivers fetch [--root] [--release <name>] [--url]`; NetKVM + vioserial
  come the same way from Fedora's virtio-win RPM (283 MB; cached copy in
  `build/virtio-win-0.1.302/`). The app's Driver download URL and virtio-win
  download URL settings (or `--drivers-url`, `--virtio-drivers-url`) fetch
  the same pinned files from a local server for tests. A developer's
  `build/guest-drivers` means no download: test the download with a bundle
  copied outside the repo. Per-VM display settings:
  `vms/<name>/display.json`.
- D3D12 backend (WP7.5): `scripts/build-deps.sh moltenvk vkd3d`, then
  `scripts/d3d12-host/build.sh` and `build/wp75/bin/d3d12hosttest
  build/prefix/lib/libvkd3d-proton-d3d12.dylib` (ladder rungs 1–3 on the
  host); `guest/tools/d3d12test/build.sh` builds the guest test exe.
  Runbook: `docs/spikes/WP7.5-d3d12-host-backend.md`.
- App stack D3D12 (D3c, owner): `build-deps.sh dxmt` builds DXMT's umbrella
  (`patches/dxmt-d3d12/`, D3D11 + DXGI + D3D12) into `build/prefix`; the app
  uses it for D3D12 by default. The per-VM setting "Direct3D 12" (VM Settings ▸
  Graphics & Network, `vm set --d3d12 dxmt|vkd3d-proton`) picks vkd3d-proton
  as the fallback until titles run (WP7.10f). Releases bundle Apple's
  `libmetalirconverter.dylib` unmodified (pinned SHA-256; audit exception by
  hash; `sign-app.sh` keeps Apple's signature; docs/release.md).
- D3D12 → Metal backend (WP7.10, D3c): `scripts/wp76/build-dxmt-d3d12.sh`
  (DXMT pin + `patches/dxmt-d3d12/` + generated DirectX-Headers; needs
  Xcode's Metal Toolchain) → `build/wp76/prefix/lib/libdxmt-native.dylib`
  (D3D11 + D3D12); test with `d3d12hosttest` on it. `--virgl` also builds
  virglrenderer + `patches/virglrenderer/` into `build/wp76/virgl-prefix`.
  In the guest (WP7.10b): `bench d3d12 --library <dylib> --d3d11-library <dylib>
  --renderer-prefix build/wp76/virgl-prefix` (absolute paths; no capset overrides).
  `scripts/wp76/test-shader-frontend.sh` tests the DXIL front-end selection
  and the Metal Shader Converter loader. With Apple's converter installed
  (`/usr/local/lib`, header in `/usr/local/include/metal_irconverter/`, 4.0.4
  pinned in versions.lock) DXIL compiles through it at SM 6.6 (WP7.10b part 2);
  the host and guest ladders include an `sm66` compute check. D3D12 submits through Metal 4 by
  default (WP7.10d); Metal 3 is the per-VM setting "Direct3D 12 submission"
  (VM Settings ▸ Graphics & Network, `vm set --d3d12-submission metal3`, bench
  `--d3d12-submission`). **No environment switches anywhere (owner,
  2026-12-14):** every setting is configuration in the app or a typed CLI
  option; QEMU and the bench host never inherit renderer variables
  (`QEMUCommand.processEnvironment`). Never remove single allocations from a
  long-lived `MTLResidencySet`: it panicked macOS once (note §9). Notes:
  `docs/spikes/WP7.6-d3d12-metal4.md` §7–9.
- D3D12 bench (WP7.10c, `docs/testing/d3d12-bench.md`): `guest/tools/d3d12bench/build.sh`,
  then `seemlessctl bench d3d12 --root build/wp75/root --name wp75 --capset-caps 0xf7
  --vkd3d-shader-model 6_6 --out x.json` (guest; boots a stopped VM, types into cmd over
  QMP, reads results after power-off) or `--target host [--library <dylib>]` (no VM).
  `bench compare before.json after.json` (exit 1 if worse), `bench show x.json`.
  Baselines in `docs/bench/`.
- Game mode (WP7.1, docs/05 "Game mode"; kit `ZenGameMode`, tests `--filter
  "ZenGameMode|RelayGuestState"`): a fullscreen-class guest window in front
  for 500 ms puts its Zen window in native full screen (letterbox, MetalFX).
  Test program: `guest/tools/fullscreentest/build.sh` →
  `build/guest-tests/fullscreentest.exe borderless|sdl|exclusive WxH
  [--seconds N] [--windowed-after N] [--no-follow] [--no-activate]` (`--no-activate`: covers the screen without Windows' foreground, as a launcher-started game); results in
  `docs/testing/seamless.md` "Game mode".
- Zen bench (`docs/testing/zen-bench.md`): `guest/tools/zenbench/build.sh`, then, with
  the VM running exported and Seemless quit, `seemlessctl bench zen --root <r> --name <vm>
  [--scenarios 1,2,4,4:1] [--app <Seemless.app>] --out x.json`. It starts the app with
  `--zen-bench-out <dir>` (per-frame samples) and reads CPU with `ps`.
- Tests: `swift test --package-path kit` (integration tests boot real QEMU to
  firmware; they skip themselves if `build/prefix` is missing).
- Smoke-boot the stack: `scripts/smoke-qemu.sh` (headless) or `--window`
  (GL device; opens a window). Proves config and firmware boot only: the GPU
  renderer starts on the first guest driver command, so it needs Windows (S2).
