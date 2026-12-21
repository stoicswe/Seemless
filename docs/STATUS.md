# Status

Updated: 2026-12-21 (CI channels (P8): nightly, beta and release workflows on a shared build; the first beta passed after eight runs and published `beta_20261221.1` (ad-hoc signed, no Metal Shader Converter; app not opened), see below; Full-screen games through FineWine's runner behave like Mac games (agent 0.0.32): a game a launcher starts without Windows' foreground now gets its Space (`FullscreenState.in_front`), Windows is sized to the area below the camera housing, host bundles of games carry the games category (macOS Game Mode on, `gamepolicyctl`), splash windows show in Zen, the window leaves the Space when the game goes windowed and takes the game's window, and stays out after the user leaves until the game resizes; checked with fullscreentest through the runner on 'Windows 11', not by eye and not with the real game, see below; Starting a VM no longer opens its desktop window: Show Display does; the window still opens by itself for firmware-setup/installer-media starts and the first run's licence page; see below; WP7.11 guest Vulkan on KosmicKrisp ◐: Vulkan 1.4 with a swapchain in the guest, `vktest` x64 + arm64 pass and the bars were seen in a screenshot, also from the release bundle (audit clean); KosmicKrisp built from pins with `patches/mesa/0001`; bench and Extraction not done, see WP7.11; FineWine's Steam bridge across a VM rebuilt from source (FineWine repo): fwsteam.exe, fwsteam-proxy, fwsteam-send and stand-ins for x64 **and 32-bit** games (Ubisoft's 32-bit starter); tested on the Mac against the real Steam as a 64-bit and a 32-bit game, checked in the VM as a 64-bit and a 32-bit program with a test exe, installed in FineWine.app, Siege not yet tried, see Open; Runner launches survive Zen ending (agent 0.0.31): Zen handing over to the desktop window dropped the launch's connection and left fwsteam, Ubisoft's starter and Ubisoft Connect running unfollowed (Siege #21), so the next Play failed; the agent now holds a runner launch 120 s (`hold_ms`) and the broker adopts it on the next connection (`AdoptProcess`), else the agent ends it; agent, mock and runner contract tests pass, not run on the VM; Black windows in Zen's atlas (agent 0.0.31): a window WGC refused once (`E_INVALIDARG`, 4 windows in the Siege runs) or whose frames stayed transparent (Ubisoft Connect's layered `uplay_start`) was left out of the atlas for good and showed black; the atlas now asks again with backoff and then draws such windows with `PrintWindow`; capture tests pass and the agent builds, not checked on the VM; ⌘ shortcuts in Zen: ⌘C/⌘V/⌘X/⌘Z/⌘A… now reach Windows as Ctrl shortcuts in Zen windows too (Zen used to send ⌘ as the Windows key, so ⌘V was Win-V), and a lone ⌘ tap no longer opens Start by default in Zen or the desktop window (per-VM setting, `seemlessctl zen --windows-key`); kit tests and app build pass, not tried on a VM; Rainbow Six Siege: FineWine's runtime rebuild dropped its Steam bridge across a VM, so FineWine refused the game before Seemless; FineWine's bridge install now keeps and restores it, see Open; WP6.10 Log/Terminal page ✅ (agent 0.0.30, events.v1 + shell.v1): boot steps, Windows events with severity filter and an unelevated PowerShell on the VM page; checked live on 'Windows 11' (boot lines, events, `Get-Date` 115 ms, the page in build/app); Menus and popups in Zen with the atlas on: WinUI menus (Notepad's File/Edit/View) are separate owned popup windows the host never mirrored, so with the atlas on they opened in Windows but never on the Mac; transients now get non-activating Zen windows drawn from their slot, near-black margin keyed out, clicks sent without Activate; owner checked on 'Windows 11' ("Menus work", "Look right"); window controls and an elevated cmd's close worked, the session agent runs elevated; UAC prompts in Zen (D19, agent 0.0.28): Windows keeps its secure desktop; the agent's SYSTEM watcher reports it and the prompt's rectangle, and Zen shows one small "User Account Control" window cropped to the prompt while program windows hold their picture and input; checked live on 'Windows 11', owner clicked Yes; Windows' pointer kept out of Zen (agent 0.0.26, `SetPointerHidden` lease): the agent blanks Windows' system cursors while Zen holds it and restores them on every way out; checked live on 'Windows 11' with the atlas on and off (pointer absent from Zen's scanout, present in desktop mode); Rainbow Six Siege exited 42 through FineWine's runner: Seemless's launch job refused Ubisoft Connect's breakaway start (error 5); agent 0.0.25 allows breakaway; on 'Windows 11' Ubisoft Connect now starts and the game waits for it; next stop "Steam info is not available" (FineWine's Steam bridge); FineWine runner survives a closed stdout/stderr: it aborted on EPIPE (`NSFileHandleOperationException` from `FileHandle.write`) three times on 2026-12-15 when FineWine had closed its pipe, e.g. on a progress note; output now goes through `write(2)` and is dropped once the reader is gone, exit status and result file unchanged, contract test added; No more "ms-gamingoverlay" prompt when a game starts on Lean VMs: agent 0.0.24 turns Game DVR off while the Xbox Game Bar is absent (policy, default profile, user), Lean recipe `registry/game-dvr.reg` for new installs; reproduced and fixed on wp42 with a renamed fullscreen test program, seen in screendumps; Monitor resolution: Windows' resolution follows the Mac's built-in display by default (points with standard scaling, pixels with Retina), per-VM override in VM Settings ▸ Display and `vm set --resolution auto|WxH`; Zen, the VM start and the desktop window ask again until Windows takes it; checked on p2 at boot (1920×1080 saved → 1512×982), Zen's re-ask not run on a VM; WP7.1 game mode: a full-screen Windows game in Zen goes native macOS full screen after 500 ms in front, letterboxed, MetalFX-upscaled when smaller than the screen, and leaves when the game does; agent 0.0.23 takes the atlas overlay down while a game is in front (it hid full-screen games in black), detects exclusive mode changes and SDL-style windows; checked on wp42 and p2 with `guest/tools/fullscreentest`, per-app hosts on and off; the picture not seen by eye; Runner shows the VM's screen when Windows hasn't started after 60 s, then restarts it once at 3 min, both as `vm:` lines; agent 0.0.22 forces programs closed 15 s into a Seemless shutdown. Owner's second failed Play fixed: quitting Seemless cut Windows' shutdown short (power button only, 30 s), so the next boot stopped in the firmware; quit and Stop now ask Windows through the agent over Zen's held connection and wait 90 s, and the runner restarts a VM it started whose Windows never began within 3 min; FineWine VM loading progress: the runner prints `seemless: vm: …` steps (starting Seemless, starting/resuming the VM, waiting for Windows, updating Seemless Tools, ready) for FineWine's loading window, pinned in §2A.12 with fixtures, a VM held by another process fails in 2 s; checked cold on wp42 through build/app; Runner work no longer flashes the desktop window: owner's first real Play showed Seemless's desktop window opening and closing every ~2 s while FineWine prepared the game; Zen now holds with no window while the runner uses the VM (`RunnerZenHold`), checked on wp42 through build/app, and Windows' AutoPlay toasts for Seemless's own drives (SLFILE, SLRUN, game disks now labelled SLGAME) are dismissed by the app; WP6.9e runner `play` done: Mac game folders mounted in Windows as exFAT game disks, writes applied after a clean unmount or kept pending, every exit path checked on wp42 with stand-ins, agent 0.0.21; `--deps auto` installs Steam's declared redistributables; works through the app, Seemless quit mid-game checked; FineWine's Steam Play stand-in passes through `play` (21 s cold, 38 Steam calls, 0 refused); real Steam left to the owner; Automatic guest tools updates: an agent older than the bundled tools is updated in place with no user action (app, `vm run`, FineWine runner/broker; never downgraded; backoff; Zen survives the restart); on the p2 test VM `vm run` updated 0.0.17 → 0.0.19 at boot in 9 s and the broker updated 0.0.19 → 0.0.20 over its own connection before a `channel`; the app/Zen path not run on a VM; WP6.9d runner `run-file` (§2A.10): Mac `.exe`/`.msi` on a read-only `SLFILE` USB drive, run unelevated; works through the app on wp42. WP6.9c runner byte channels (`channel.v1`, §2A.9): runner `channel` hot-adds a virtio-serial port with a QEMU socket in `/tmp/seemless-<uid>/chan/`, agent 0.0.20 `PrepareChannel` lets unelevated programs open it; on wp42 an unelevated program echoes 16 B and 4 KiB messages byte for byte (p50 ≈ 0.1 ms), also through the app: the bundled runner started Seemless and the stopped VM and returned the channel in 14 s; Real peripherals only, non-optional (docs/spikes/real-input-only.md): host input gate, QEMU patch 0006 (guest input only on the inherited seemless-input monitor), Seemless's own input automation in debug builds only, agent 0.0.19 drops injected guest input; checked on wp42 and with the owner's real keyboard and trackpad; Guest tools in the release and a tools CD for VMs without an agent (agent 0.0.18): the owner's release-built 'Windows 11' installed its agent, NetKVM, vioserial and viogpu3d by itself at start, `agent info` answers; every New VM path waits for the drivers; WP6.9 Track S: FineWine runner built; agent 0.0.17 `process.v1` starts programs unelevated with Explorer as parent, exit codes, job-tree waiting, terminate; `seemless-finewine-runner` in the bundle, app broker, Settings ▸ General ▸ FineWine; on 'Windows 11' `cmd.exe /c exit 7` gives 7, Notepad from a stopped VM appears as its own Mac app, closing it gives 0, SIGTERM 143; contract test passes; nothing checked by eye; FineWine runner: owner decided Q1–Q9 (FineWine side built in parallel, programs installed in the VM, shared VMs), runner contract v1 pinned, D18 Decided except the untried unelevated guest launch, WP6.9 in two parallel tracks; nothing built; Windows system sounds off by default (agent 0.0.16): only programs make sound; per-VM setting turns Windows' default scheme back on, also while running; checked on 'Windows 11' through the registry and the captured audio stream, not by ear; WP7.10e part: D3D12 pipeline cache (host PSO repeat −99%, variant −91–94%), Metal 4 gap profiled (DXIL at parity, DXBC/airconv +40% from fragment argument emission); Windows notifications on the Mac: guest toasts reach `seemlessctl agent notifications` on 'Windows 11' (agent 0.0.15, notifications.v1), the app posts them under the program's name; the macOS banner and click not checked by eye; Present as a physical PC: per-VM hardware identity (SMBIOS, ACPI OEM IDs, disk model via `patches/qemu/0004`, no hypervisor flag via `patches/qemu/0005`), off by default, checked on wp42 with `vm probe-identity`; Zen bench: `seemlessctl bench zen`, and Zen now draws only the windows that changed: presents −60/−89 %, Seemless CPU −24 % with 4 windows / 1 live, no WindowServer regression across interleaved repeats; tools update hang: QEMU virtio-serial bug fixed (`patches/qemu/0003`), host waits for the old agent to stop; App stack: DXMT umbrella is the app's D3D12 (vkd3d-proton a per-VM fallback), Apple's converter bundled unmodified, D3D11 181/181, ladder + sm66 pass on host and guest; Q12: published agent built with LLVM-MinGW (`aarch64-pc-windows-gnullvm`), no Microsoft CRT/SDK; live checks on 'Windows 11' match the MSVC build; WP7.10b part 2: DXIL through Apple's Metal Shader Converter 4.0.4, SM 6.6 + 16-bit, ladder + new sm66 compute check pass on host and guest; bundling waits for DXMT D3D12 in the app's stack; Minimal VM page and program filters: the Programs grid is the page, details in Info, filters Apps/Desktop/Store/Recent/System Tools/All saved per VM; Programs view: installed programs grid on the VM page, ListApps/Launch in agent 0.0.13; D17 for the app shell and kit: no `SEEMLESS_*` environment reads left; settings, typed launch arguments and `seemlessctl` options instead; D17 for Zen: Zen and per-app host switches are settings (`display.json`, `developer.json`), not environment variables; WP7.10d: D3D12 on a Metal 4 core by default (Metal 3 as a per-VM setting; no environment switches), ladder passes host + guest, slower than Metal 3 on draw-heavy lists; WP7.10b part 1: DXMT runs D3D12 in the guest, DXIL on, no overrides, frames = host; Agent robustness: guest never sleeps, session agent elevated, agent 0.0.12; Q13: the app downloads UTM's signed guest graphics driver, verified by SHA-256; WP7.10c: `seemlessctl bench d3d12`, vkd3d-proton baseline in `docs/bench/`; WP7.10a: DXMT's D3D12 built natively in one umbrella, host ladder rungs 1–3 pass; WP7.6: D3D12 route decided (D3c), DXIL passes in the guest with host overrides; WP5.3: Zen focus and input on the real agent, test script passes on wp42; WP5.2: Zen on the real agent's window feed, verified on wp42; WP6.8: per-app host processes, checked on a real Windows VM, the default; WP6.8b: program icons and Store-app names, agent 0.0.11; S5: atlas feasibility, design changed; WP5.4: tier 1 atlas, agent 0.0.10, one visual step left to the owner)

## CI channels: nightly, beta, release (P8 ◐, 2026-12-21)

Owner asked for CI build jobs for nightly, beta and release, following
`docs/ci-plan.md` (as-built section "What is built"):
- `.github/workflows/build-release.yml` (reusable): tools, the host stack
  from a cache (partial caches resume a timed-out build), the Metal Shader
  Converter checked against its pin, `package-release.sh`, a signature and
  version check, the source offer; uploads `seemless-<channel>`.
- `nightly.yml` (daily, skipped when only docs changed since the last
  `nightly_*` tag), `beta.yml` (`beta/**` pushes, numbered `beta_<date>.<n>`),
  `release.yml` (`release/<x.y.z>`, must equal `Seemless.version`, refuses
  published versions and ad-hoc builds). Nightly and beta are pre-releases,
  never latest. Notes from `.github/scripts/release_notes.py`; assets and
  `SHA256SUMS.txt` from `.github/scripts/collect_assets.sh`. Nothing is
  announced outside GitHub.
- `build-app.sh` / `package-release.sh`: `--bundle-version` (CI passes the
  UTC build time `YYYYMMDD.HHMM` as `CFBundleVersion`) and `--label`
  (file names). Actions are pinned by SHA in `versions.lock` (also
  `ci.yml`'s checkout, now v7.0.1) and `check.sh` enforces it.
- Checked here: the workflows parse (Ruby's YAML), every `run:` block passes
  `bash -n`, job/step outputs and reusable inputs cross-checked,
  notes and assets scripts on fake data, `build-app.sh --release
  --bundle-version 20261221.0405` gives `CFBundleVersion` 20261221.0405,
  the pin check fails on an unpinned SHA. Not checked: any run on GitHub
  (actionlint was not available), `package-release.sh` end to end (no
  `build/prefix` in this checkout), whether a cold stack build fits the
  runner's disk, 6 h and the 10 GB cache. `scripts/check.sh` did not run
  in full here: this Mac's `xcode-select` points at the Command Line Tools
  and there is no rustup, so bootstrap fails before the checks.
- First beta run (`beta/1.0.0`) failed: no `METAL_SHADER_CONVERTER_PKG_URL`.
  Owner: the converter is optional for nightlies and betas (built with
  `package-release.sh --no-metal-shader-converter`, which also drops its
  notice row via `gen_notices.py --omit`), required for releases. (Betas
  required it for one run, 50864355718, which failed as expected.)
- Beta runs 2–8 (2026-12-21) each fixed one CI gap: the stack-cache
  listing under pipefail, swtpm's test-only tools (now `--disable-tests`),
  widl (`mingw-w64`), `source-archive.sh` with a relative `--out` and
  without `~/.cargo`, and `build/src` missing on a cache hit (notices).
  Run 50896761365 passed and published `beta_20261221.1`
  (docs/ci-plan.md has each run). Nightly and release have not run.
- Owner, before the first run: secrets `MACOS_SIGNING_CERTIFICATE` +
  `MACOS_SIGNING_CERTIFICATE_PASSWORD`, variable
  `METAL_SHADER_CONVERTER_PKG_URL` (required for releases), immutable releases and tag
  protection (docs/ci-plan.md "Owner setup").

## No desktop window at VM start (owner, 2026-12-20)

`AppModel.start` no longer calls `showDisplay` for a plain Start, Start
Paused or `--open start:<vm>`: the VM starts exported and the window opens
from Show Display (VM page button, "…" menu, Machine menu, sidebar menu).
Kept: boot-key starts (Start in Firmware Setup, Start from Installer Media)
and the first run's start after the install (`start(showWindow: true)`, the
licence page needs the person) still open it; `--open display:<vm>`, Open
in Seemless, the Zen → Desktop handover and the runner's "show the screen"
path are untouched, and runner launches never went through `AppModel.start`
(`RunnerHost` starts VMs itself), so `RunnerZenHold` behaves as before.
docs/05 "Mode transitions", docs/04, docs/testing/desktop-mode.md updated.
Verification: see the session's summary (window captures from build/app).

## Full-screen games through FineWine's runner (owner, 2026-12-20; agent 0.0.32)

Owner's report: Rainbow Six Extraction from FineWine's Play showed as a
borderless window under the menu bar and behind the Dock, not in a Space of
its own; its "Optimizing shaders" window never showed in Zen. Goal:
FineWine's default "Mac full screen" (FineWine docs/project-information/23).
- **Why game mode missed it** (reproduced, not with the game): the host's
  `ZenGameMode` entered only when the game was Windows' foreground window
  for 500 ms. A game a launcher starts while the Mac has FineWine in front
  covers the screen on top without the foreground (foreground lock, or
  Zen's `Deactivate` parking it on the agent's sink). Agent 0.0.32 adds
  `FullscreenState.in_front` (foreground or front-most, the rule it already
  used for the atlas overlay), re-sent when it changes; hosts enter on it.
  `fullscreentest --no-activate` (new option) reproduces the case. Also
  0.0.32: a borderless window reaching past the display counts as covering
  it. Zen was showing the game, and per-app hosts or `RunnerZenHold` were
  not in the way; with a well-behaved window (fullscreentest) runner starts
  already got their Space before this change.
- **Splash windows** (`splash` kind) were neither app windows nor
  transients in the host model, so they never showed; now app windows
  (`ZenWindowInfo.isMirrored`), starting their host.
- **Camera housing**: game mode asks Windows for the Space's size
  (`ZenLetterbox.fullScreenArea`: 1512×949 pt here; Windows 1512×948 at
  standard scaling, even heights), not the whole screen.
- **Leaving**: the window takes the game's guest frame when game mode ends
  (`followGuestFrame`; it came out as the whole display before). After the
  user leaves with the green button the game keeps its display and stays
  out until it resizes (rect or `exclusive` change) or stops being full
  screen (`windowResized`, `owesDisplay`, `restoreDisplay`).
- **macOS Game Mode**: host bundles of games carry
  `public.app-category.games` (`AppHostGames`, `app-hosts/<vm>/games.json`;
  a game's first start is in Game Mode only if its window is full screen
  when its host launches).
- Checked on 'Windows 11' (snapshot `before-gamemode-runner`, `build/app`,
  FineWine in front, `run-file`): table in docs/testing/seamless.md "Game
  mode through FineWine's runner". Not checked: the real game (owner), the
  green-button path (real input), anything by eye. The VM now runs agent
  0.0.32 (the installed app's 0.0.31 tools never downgrade it); the
  installed app was started again with the VM stopped.
- Tests: `swift test --package-path kit --filter
  "ZenGameMode|AppHost|ZenTests|RelayGuestState"`, agent `cargo test -p
  session` (`a_game_front_most_but_not_foreground_is_in_front`) and `-p
  windows-model`. docs/05 "Game mode" and "Which windows are mirrored",
  docs/06 `FullscreenState` updated.
- Follow-ups: one `--windowed-after` run with an atlas-grown display lost
  the host's lease renewals and froze the guest overlay (not reproduced);
  FineWine's Play for a runner `play` could mark the game before its first
  start; `tool` windows are still not shown.

## WP7.11 — Guest Vulkan on KosmicKrisp ◐ (D22, owner 2026-12-20)

Owner approved the plan (`docs/spikes/vulkan-guest-plan.md`): Venus on
KosmicKrisp, MoltenVK the fallback. Steps and acceptance in docs/09.
- **Done and checked on 'Windows 11'** (stopped in the owner's app, run on
  the dev stack with `vm run --prefix build/prefix --export-display
  --agent-link-skip tools`; disk snapshot `before-wp711` taken first):
  - `patches/virglrenderer/0003`: Venus loads the driver from
    `VKR_VULKAN_LIBRARY_PATH` (absolute; no fallback when it fails), and
    takes `vk_icdGetInstanceProcAddr` when the driver exports only that.
  - Kit: `VMConfig.vulkanDriver` (`kosmickrisp` default, old configs too),
    `vm set --vulkan-driver kosmickrisp|moltenvk`, `vm show`, VM Settings ▸
    Graphics & Network ▸ Vulkan driver; `QEMUCommand` always sets the path;
    the user's own `VKR_*`/`VK_*` are dropped (D17).
  - `build-deps.sh kosmickrisp`: Mesa `fec8830` + SPIRV-LLVM-Translator,
    SPIRV-Headers, libclc from pins (`versions.lock`), SPIRV-Tools static from
    the MoltenVK pin, zstd off; Homebrew llvm as the build compiler only.
    The dylib links only system libraries (the step fails otherwise), minos
    26.0, install name `@rpath/…`. About 2.5 min.
  - `patches/mesa/0001`: KosmicKrisp aborted (SIGABRT in Apple's AGX driver,
    `renderCommandEncoderWithDescriptor`) on the first render pass of any
    guest image: Venus imports every host-visible allocation as host-pointer
    memory, which in KosmicKrisp is a no-copy `MTLBuffer` without a heap, and
    an optimal image bound to it got a nil texture. Such a plane now gets its
    own heap allocation. Host repro (scratch `kkhost`, clear and load) passes.
    Limit: an optimal image aliasing other resources in the same imported
    memory doesn't see their bytes.
  - `guest/tools/vktest` (`build.sh` → `build/guest-tests/vktest-{x64,arm64}.exe`):
    with the default driver both pass: device "Virtio-GPU Venus (Apple M3)",
    Vulkan 1.4.340, swapchain, mutable format, sync2, dynamic rendering,
    timeline, descriptor indexing, BDA; 8 bars read back exactly; 300 FIFO
    presents ~62 fps with a resize and one recreation. `seemlessctl
    screenshot` during a 900-frame run shows the window with the 8 bars
    (seen; `vm screendump` is black with the 3D driver, as documented).
    With `--vulkan-driver moltenvk`: Vulkan 1.2, offscreen bars pass, it
    reports the missing swapchain/sync2 and exits 1 without crashing.
  - Release: `scripts/package-release.sh` bundles
    `Frameworks/libvulkan_kosmickrisp.dylib` (DLOPENED), notices for Mesa
    and its SPIRV-Tools; audit 31 Mach-O, 0 problems. 'Windows 11' run by
    the bundle's own `seemlessctl` (path in the bundle) passes
    `vktest-x64.exe all`, bars seen in the screenshot.
  - `scripts/check.sh` passes (564 kit tests, app build, agent checks).
- **Rainbow Six Extraction on Venus (2026-12-20, overlay on)** — what stopped it, in order:
  1. Windows on ARM's `vulkan-1.dll` (1.3.300) is ARM64X. Ubisoft Connect's
     overlay hooks the pointers `vkGetInstanceProcAddr` returns, which are
     ARM64 code, and writes x64 jumps into them: the game crashed at its first
     `vkEnumeratePhysicalDeviceGroups` (seen with `guest/tools/vktrace`:
     `e9 …` at `vulkan-1.dll+0x117700`). Fix: our own x64 loader beside x64
     games, `guest/tools/vkloader/build.sh` (Khronos v1.4.357 pin) →
     `build/guest-tests/vkloader-x64/vulkan-1.dll`; `vktest-x64` passes on it.
  2. With it the game gets its Vulkan device and compiles every shader on
     Venus: 59 min on the first start (no Metal cache), 17 min on the second.
     The guest compiles on 6 threads, but the host serves Venus's stream on one
     ring thread, in order (`vktrace` pipeline stats, `sample` of
     `virgl_render_server`: ~70 % in Metal's compiler). `patches/mesa/0002`
     moves the Metal part to one queue per performance core: 96 pipelines from
     one thread usable after 13.9 s → 4.4 s on the host
     (`docs/bench/2026-12-20-kosmickrisp-pipeline-compile.json`); not yet
     measured in the guest, and the installed app doesn't have it.
     `guest/tools/vkpipebench` is the guest benchmark (48 cold pipelines:
     1 thread 7.42 s, 4 threads 2.22 s, before the patch).
  3. Right after creating its swapchain the game called a driver function the
     overlay had patched inside `vulkan_virtio_ec.dll` (ARM64EC, same bug as
     1). `patches/vulkan-loader/0001` makes our loader hand x64 programs an x64
     stub (Windows' ARM64EC fast-forward layout + absolute jump) for every
     driver function `RtlIsEcCode` reports as ARM64EC; an overlay-style hook
     test on `vkCreateFence` passes and `vktest-x64` still passes. With it
     (22:05 run, overlay on, Metal cache warm, shaders ~9 min) the game made
     its swapchain 4 times without a crash and the owner reached the main
     menu. `seemlessctl screenshot` was black then, so not seen by us.
  4. About 90 s later the game quit by itself (22:07:00, exit code 0, no
     exception in the trace). At 22:05:28 its Ubisoft API had failed:
     "Timeout for connecting to the UPC client (15s) expired … Wrong response
     100348" (`api_r2_log.txt`, same error once at 12:52). The `upc.exe`
     running then had started at 19:05, three runs earlier. The disk paging
     error Windows logged at 22:07:04 was the game disk going away after the
     exit, not the cause. With Ubisoft Connect closed before the Play (22:10
     run) there was no API error and the game stayed at its main menu with
     the overlay on (owner; trace clean, 4 swapchains). Gameplay, BattlEye
     and Denuvo past the menu are untried. A stale Ubisoft Connect from an
     earlier run is a thing Seemless/FineWine may need to handle.
  - Owner: in full screen the game doesn't behave like a native macOS
    full-screen game. It ran in the desktop window, not in Zen, so game mode
    (WP7.1) never took over; Zen didn't show its splash either. Not looked into.
  - Every test put the loader in the Steam game folder for one Play and took
    it out again (owner's OK each time). Shipping it needs a way into the
    game's folder without writing the Mac's Steam folder (e.g. the game disk
    showing an extra file), not built.
  - `guest/tools/vktrace`: an implicit layer + installer
    (`vktrace-install.exe [uninstall]`, HKCU) logging calls, NULL lookups,
    exceptions with registers and stack, debug output, exit stacks and
    per-thread pipeline timing to `C:\Users\Public\vktrace\`. Still
    installed on 'Windows 11'.
  - Zen doesn't show the game's splash window ("Optimizing shaders"); the
    desktop window does. Not looked into.
  - FineWine's run log repeated "the connection to the Windows agent was
    interrupted; reconnecting" during the 19:47 run while other runner
    commands ran; the game was unaffected. Not looked into.
- **Not done:** `seemlessctl bench vulkan`, the source archive run
  (Mesa's whole tree, ~550 MB), Zen/atlas check, and Extraction on
  KosmicKrisp (owner: needs this tree's app, e.g. `build/release/Seemless.app`;
  the installed /Applications/Seemless.app has neither patch 0003 nor
  KosmicKrisp, so Vulkan games still get no swapchain there).
- Guest leftovers: `C:\vktest\` (vktest and probe exes).

## Open: Rainbow Six Extraction through FineWine's Steam bridge (2026-12-20)

Looked at after Siege (below), from the owner's one Play at 17:00 (Steam app
2379390, FineWine prefix `Tom-Clancy-s-Rainbow-Six-Extraction-6842c1e4`).
Guest files were read through the runner's `launch` of an unelevated
PowerShell (`-EncodedCommand`; the runner refuses an `--arg` over 4096 bytes,
so long scripts go in pieces).
- **Gets further than Siege.** Everything Siege needed now works: `--deps`
  installed Ubisoft Connect, `fwsteam` started the game, the Steam bridge
  served 3 connections (264 calls, 0 refused, `SteamUser023`/SteamID), and
  Ubisoft Connect accepted the game (product 7081, API 2.10.1, 17:01:28).
  No 32-bit starter problem and no Ubisoft Anti-Cheat: the Steam copy has no
  `sen_*`, `BattlEye/` or `EasyAntiCheat/` folder, and `installscript.vdf`
  only runs `UbisoftConnectInstaller.exe /S`.
- **Crashes on Vulkan, a Seemless gap.** `R6-Extraction.exe` (x64, export
  name `R6-Extraction-steam-denuvo-unsigned.exe`) imports `vulkan-1.dll`
  and no Direct3D DLL: its renderer is Vulkan, and it names
  `VK_KHR_swapchain`, `VK_KHR_swapchain_mutable_format`,
  `VK_EXT_swapchain_colorspace`. It crashes about 45–60 s in, every time
  (17:00 Play and a rerun from Mac Steam at 17:09): `UplayCrashReporter`
  starts, the game ends with exit 0, and Ubisoft Connect shows "Oh no, it
  crashed!" with no detail (owner's screenshot; window title
  `!!!CrashReporter.WindowName!!!`, a missing localisation key). The game
  writes an empty `vulkaninfo.txt` and `logs\client_crash_reporter.txt`.
  No Windows crash event, WER report or minidump.
- **The guest already has Vulkan, without a swapchain.** UTM's viogpu3d
  package ships a Venus ICD (corrects docs/04 "API coverage plan", which
  lists it as future community work): adapter class key `0000`
  `VulkanDriverName` = `…\viogpu3d.inf_arm64_d82a748c2182dc52\virtio_icd.json`
  (api_version 1.4.340), `vulkan_virtio.dll` + `_arm64` + `_ec` (x64 via
  ARM64EC, like `neptune_umd`); no x86 build. A test exe built with
  LLVM-MinGW for x64 and ARM64, run with the runner's `run-file`, gets the
  same result on both: the instance works with `VK_KHR_surface` +
  `VK_KHR_win32_surface`; there is 1 device, "Virtio-GPU Venus (Apple M3)",
  driver 0x6800063, **Vulkan 1.2.0** at most (1.1.357 for a 1.1 app), 107
  device extensions but **no `VK_KHR_swapchain`**; `vkCreateDevice`
  works. Without a swapchain a game can't present. That is the most likely
  cause of the crash; the game gives no log, so it's not proven call by
  call (a Vulkan API-dump layer in the guest would prove it). Fix: WP7.11
  (above) gives the guest Vulkan 1.4 with a swapchain on KosmicKrisp; the
  game has not been retried on it.
- After Vulkan: the game has BattlEye code (`RC_BATTLEYE_SERVICE_NOT_RUNNING`
  & co.) and Ubisoft's store says BattlEye is required. `BEService` exists in
  the VM (installed by Siege's deps), stopped. BattlEye supports Windows on
  ARM (docs/spikes/S9 Q5), unlike Siege's x64 `sen_driver.sys`; with an x64
  game under emulation, and in a VM, it is untried. Denuvo under x64
  emulation is untried too.

## Open: Rainbow Six Siege through FineWine's Steam bridge (2026-12-20)

Owner's Play of Rainbow Six Siege on 'Windows 11' failed in FineWine before
reaching Seemless: "none of FineWine's runtimes has the Steam bridge for a
VM". Cause (FineWine, not Seemless): FineWine's runtime was rebuilt on
2026-12-20 09:54 and `build-steam-bridge.sh install` deleted
`lib/steam-bridge` with its hand-kept `vm/` (fwsteam-proxy, fwsteam-send,
ntdll.so, fwsteam.exe, guest/steamclient64.dll; sources lost, README), so
the FineWine.app installed at 11:49 has no bridge across a VM
(`WineRuntime.steamVMBridge` is nil). Fixed in the FineWine repo (uncommitted):
the install step keeps `vm/` across rebuilds, puts it back from
`build/steam-vm-bridge-saved/` (checked against its `SHA256SUMS`) and warns
otherwise; `build-app.sh` warns when the bundled runtime lacks it.
`build/finewine-runtime/lib/steam-bridge/vm` is restored (checksums OK).
The installed app got the folder from the saved copy with FineWine quit
(backup `FineWine/build/installed-backup/FineWine-2026-12-20-1229-1731f43-no-vm-bridge.app`),
re-signed ad hoc, `codesign --verify --deep --strict` passes, checksums
OK.
- Owner's next Play (12:35, 12:36): FineWine found the bridge, the runner's
  `play` started `fwsteam.exe`, and the game exited 42 after 11 s, 0 Steam
  calls. Ubisoft's `game_starter_log.txt` (read through the runner with an
  unelevated PowerShell): "Failed to initialize Steam API", then "Failed to
  start Uplay executable, error code: 5" again. Cause: FineWine's
  `fwsteam.exe` puts the game in a second job of its own,
  `SetInformationJobObject(…, JobObjectExtendedLimitInformation)` with
  LimitFlags 0x2000 (kill on close) only (VA 0x1400021e4), so Ubisoft's
  breakaway start is refused as it was in Seemless's job before agent
  0.0.25. Sources lost, so the binary is patched to 0x2800
  (`FineWine/scripts/lib/patch-fwsteam-breakaway.py`, saved copy,
  `build/finewine-runtime` and the installed app re-signed; original kept).
  The new fingerprint makes FineWine put the guest files in again on the
  next Play.
- Owner's Play at 12:42 with the patch: FineWine re-sent its guest files
  (`d:\fwsteam.exe` installed itself), the game started, and Ubisoft
  Connect started (`upc.exe` as its own Mac app). Breakaway is fixed: no
  "error code: 5" any more. Next stop, in Ubisoft's `launcher_log.txt`:
  "StartReqError … code: 100 … Unable to locate interface factory in
  steamclient.dll", then "Steam info is not available." in
  `game_starter_log.txt`; proxy 0 calls. Cause: `RainbowSix.exe` (x64)
  loads Ubisoft's `upc_r2_loader64.dll`, and every Ubisoft DLL, 64-bit
  ones included, starts the **32-bit** starter
  `C:\Program Files (x86)\Ubisoft\Ubisoft Game Launcher\UbisoftGameLauncher.exe`
  (PE 014C; only the starters themselves name `UbisoftGameLauncher64.exe`).
  The starter uses the 32-bit `steam_api.dll` (10.87.46.89), which reads
  `HKCU\Software\Valve\Steam\ActiveProcess\SteamClientDll`: empty, because
  FineWine's bridge across a VM has only the x64 stand-in
  (`guest/steamclient64.dll`). This is how Ubisoft Connect works on a real
  PC too (Steam ships both clients), so steering it to the 64-bit starter
  would mean patching Ubisoft's binaries (their updater undoes it). Needed:
  a 32-bit stand-in `steamclient.dll` in FineWine (sources of the x64 one,
  fwsteam and the proxy are lost; the proxy has a 4 GB `__PAGEZERO`, so it
  cannot run Wine's wow64 thunks of `lsteamclient.so` on 32-bit addresses
  as they are). Waiting for the owner's decision (FineWine work, Steamworks
  SDK licence). Meanwhile Ubisoft Connect sits on "Installing Steam" (it
  found no Steam): Windows Steam installing itself in the VM would rewrite
  the `HKCU\Software\Valve\Steam` keys fwsteam relies on. It did: Windows
  Steam's bootstrapper (`Steam.exe` 2016, 29 files, 4 MB) is in
  `C:\Program Files (x86)\Steam` since 12:49:28, 10 s after "Zen mode
  ended", and `HKCU\…\Valve\Steam\SteamInstaller` = `SteamSetup.exe`; not
  running, `SteamPath`/`SteamExe` still FineWine's (left in place for the
  owner). All Siege attempts since 2026-12-15 with a timeline and friction
  list: `build/siege-logs-2026-12-20/README.md` (gitignored).
- Owner's Play at 12:51 (newest): got furthest. Ubisoft's starter failed
  Steam again, but Ubisoft Connect started the game anyway ("Game with
  process id 6096 connected (API version: 2.9.0)" 12:52:00); it quit by
  itself at 12:52:17 (exit 42 to the runner), no crash report or game log,
  proxy 0 calls: most likely the missing Steam info, not confirmed. During
  that Play `dwm.exe` crashed once (12:51:21, `DispBroker.dll` 0xc0000005,
  restarted 12:51:29; first DWM crash since 12-15), so the atlas lease
  lapsed and the launch started 10 s late.
- Ubisoft Connect's window is **black in Zen only**: `PrintWindow` in the
  guest draws it (Siege art, "Installing Steam"; probe through the runner,
  714×454 at 399,264). It is a per-pixel-alpha layered window
  (class `uplay_start`, ex style 0x00080100 = `WS_EX_LAYERED`,
  `GetLayeredWindowAttributes` fails → `UpdateLayeredWindow`), the kind
  docs/05 lists for tier 2. The agent log shows no capture error for it
  (only "window 4 not captured … 0x80070057" at 12:42:44, before upc
  started), so where the picture is lost (WGC frames, all-transparent
  frames, or the host's slot) is not known: the app held the agent channel,
  so `agent atlas --check-pixels` could not run. The guest scanout is black
  under the atlas overlay, as designed.
  Agent 0.0.31 draws windows WGC won't give the atlas with `PrintWindow`
  (docs/05 tier table); to check on the next Play.
- At 12:49:18 Seemless ended the 12:42 launch with "vm: Zen mode ended";
  the agent detached it ("host gone, detached (the program keeps
  running)"), so `fwsteam.exe` and `upc.exe` stayed in Windows. The Play at
  12:50 then failed: "fwsteam: cannot open the channel
  app.seemless.chan.steam", exit 91, most likely because the orphaned
  fwsteam still held the port; at 12:51 the channel opened again. `upc.exe`
  from 12:42 was still running at 12:52.
  Why Zen ended: the unified log shows a per-app host process quitting at
  12:49:18 (`terminate:`), Zen's normal hand-over to the desktop window
  once the last program window closes. Agent 0.0.31 holds runner launches
  across that and the broker adopts them (docs/06 "Session agent:
  processes"); to check on the next Play.
- Runner `launch` output over 64 KiB/s is dropped by the agent's rate cap
  (`session/src/process.rs` `MAX_OUTPUT_RATE`), but the broker's note says
  "over the 4 MiB cap" (`RunnerBroker.swift`): wrong wording.
- Siege's anti-cheat (BattlEye/EAC) in a VM on ARM is untried.
- **FineWine's Steam bridge across a VM rebuilt from source** (2026-12-20,
  owner: "Rebuild the bridge"; FineWine repo, uncommitted,
  `runtime-extras/steam-bridge/vm/`, its README "The bridge across a VM").
  New protocol 2 (not the lost one): `fwsteam.exe` (Windows on ARM; job
  with breakaway allowed, so `patch-fwsteam-breakaway.py` is gone),
  stand-ins `guest/steamclient64.dll` **and a 32-bit
  `guest/steamclient.dll`** (Valve's lsteamclient Windows half, built with
  llvm-mingw, calls sent over the helper's pipe and the `steam` channel),
  `fwsteam-proxy` + `ntdll.so` (makes the calls with the runtime's own
  `lsteamclient.so`; the 64-bit table for x64 games, the wow64 table with a
  4 GB window for 32-bit ones; guest memory fetched page by page and
  written back), `fwsteam-send`. `build-steam-bridge.sh build install`
  builds it (llvm-mingw pinned in `finewine-sources.lock`, the same release
  as Seemless'). Checked on the Mac only (`vm/test/run.sh`, Steam running):
  as a 64-bit and a 32-bit game, init, `SteamClient020`, pipe, user,
  SteamID, app id 480, a returned buffer copied into the game, made-up
  handles refused, proxy ends with the game; `fwsteam-send` against a fake
  receiver. Installed into /Applications/FineWine.app at 14:37 (owner:
  "Install it"; FineWine quit first, backup
  `FineWine/build/installed-backup/FineWine-2026-12-20-1437-before-vm-bridge-rebuild.app`,
  re-signed ad hoc, `codesign --verify --deep --strict` passes, the same
  tests pass on the installed files). The owner's Play at 14:47 failed
  installing the guest files ("fwsteam.exe 5", "copy failed: nothing
  arrived"): the guest cancelled its channel read every 0.5 s and lost the
  bytes. Fixed (reads stay pending, never cancelled), then checked in the
  VM through the runner as FineWine does it: `run-file` + `fwsteam-send`
  installs both stand-ins (4.6 MB in 0.3 s), and `play` of
  `vm/test/steamcheck.c` through `fwsteam.exe` and the proxy first crashed
  (Proton's interface allocator wrote over the stand-in's own vtables; it
  now has its own pool), then passed as a 64-bit and a 32-bit program
  (SteamID, app id 480, country, Steam logged on). That build
  (b73d25c5ad8009f2) is in FineWine.app since 14:56.
  Owner's Play at 15:02: **Ubisoft's starter now gets Steam info** (no
  "Failed to initialize Steam API" after 12:51; Ubisoft Connect loads
  achievements and relaunches the game, pid 5208, "connected (API version
  2.9.0)" 15:03:03). The game opened its own Steam connection at 15:03:06,
  Mac Steam printed "CreateFn failed for SteamUser020 User", and the game
  quit within a second. The Play then hung: the idle 32-bit starter kept
  fwsteam's job alive (stopped at 15:07 with the runner's `stop`). Not
  reproduced: Siege's own `steam_api64.dll` in the VM (`vm/test/apicheck.c`,
  as app 359550) gets SteamAPI_Init, SteamUser020 and the SteamID; on the
  Mac, `SteamUser020`, two programs at once, and a second program after
  the first shut Steam down all work. With the proxy logging every
  connection's calls (15:13 run): the game passes `GetISteamUser(user,
  pipe)` the wrong way round, which only works while both are 1; in the
  shared proxy the starter held pipe 1 and the game got pipe 2. Fix: one
  proxy worker process per game process, each with its own lsteamclient
  and Mac Steam client library, as on Windows (FineWine build
  35a9863b02f4b905, in FineWine.app 15:27; Mac tests pass). With it the
  game gets SteamUser020 and its SteamID (15:16 run). **Siege then stops
  on its anti-cheat, which cannot run on Windows on ARM:** a guest process
  trace shows RainbowSix.exe → UbisoftGameLauncher → RainbowSix.exe →
  `sen_launcher.exe … --launch RainbowSix_BE.exe /belaunch` (Ubisoft
  Anti-Cheat), and its `sen_service` (exit 1077, never started) and
  `sen_driver.sys` are x64; Windows on ARM loads no x64 kernel drivers.
  Easy Anti-Cheat (the game's `install.bat`, skipped by `--deps`) was
  installed by hand at 15:20 (`EasyAntiCheat_EOS_Setup.exe
  verify-and-install prod-carnation` through the dependency path) and
  changed nothing. `--deps` now runs `.bat`/`.cmd` installers too (kit
  `GameDependencies`, service `validate_dependency_path` /
  `validate_dependency_command_line`, run through `cmd.exe /d /v:off /s
  /c`; cmd metacharacters refused in the arguments, `%`/`!`/`^` in the
  path; tests `--filter GameDependency`, `cargo test -p svc installer`);
  in the working tree with agent 0.0.31, not yet tried in a VM (the
  installed Seemless.app has the 2026-12-19 agent). Open: a Play whose
  game ends while Ubisoft's starter stays idle never ends (fwsteam waits
  for an empty job). Also seen: Windows Steam is running in the VM (since
  14:49; installed by Ubisoft Connect's "Installing Steam"), and the
  installed Seemless.app still has the 2026-12-19 guest tools (no agent
  0.0.31), so "Zen mode ended" killed the 14:58 Play.

FineWine's runner side (Track F, lost on 2026-12-18) has since been rebuilt
in the FineWine repo: it reads `runtime.json` format 3.

## Done

- **WP6.10 Log/Terminal page ✅ (agent 0.0.30)** (2026-12-19). Owner asked: "monitor what the status of the OS is as it is booting … track
  the overall OS operations in real time in a separate "Log"/"Terminal"
  section … split view for the OS logs/events (filterable by severity) and
  another view that shows terminal command output … enter commands into
  Powershell". Design: docs/05 "Log/Terminal page", docs/06 events.v1 and
  shell.v1, D20.
  - Proto: `WatchEvents`/`GuestEvents` (150/151), `ProcessInput` (152),
    `LaunchProcess.interactive`, `ProcessOutput.dropped`, `EventLevel`.
  - Agent 0.0.30: the service reads System/Application/Setup (never
    Security) with wevtapi (`svc/src/win/eventlog.rs`, sans-IO
    `svc/src/events.rs`: validation, XPath, pacing 200/s, batches ≤64 and
    256 KiB, backlog ≤5000), the agent's own log lines as channel
    `Seemless`; the session agent takes interactive launches (stdin pipe,
    ≤4, 4 KiB inputs, 64 KiB queued, gaps reported; ended on host change).
    `build-agent.sh` allows `wevtapi.dll`.
  - Kit `Console/`: `VMActivityLog`, `GuestEventLog` (+ `GuestEventRepeats`),
    `BootMonitor`, `TerminalFilter`/`TerminalScreen`, `GuestShell`
    (PowerShell `-Command -`, each command base64-wrapped, prompt marker
    with a nonce); mock agent: events backlog and a mock PowerShell.
    `seemlessctl agent events|shell`, `vm boot-log`; `--open log:<vm>`.
  - App `Console/`: `VMConsole`, `AppModel+Console`, `LogTerminalView`
    (fourth toolbar segment, symbol `terminal`); Zen's broker/session and
    the return watcher forward `GuestEvents`; with no holder the page opens
    its own holding connection while shown and gives it up before Zen.
  - Evidence: `scripts/check.sh` "All checks passed" (560 kit tests in 107
    suites; agent svc 90, session 64; gnullvm check); agent 0.0.30 and the
    tools ISO built. App page screenshot (`--capture-window`, throwaway
    root, stopped VM): the fourth segment selected, log and terminal split
    with "The VM isn't running." Not seen: anything with a running VM.
  - Live on 'Windows 11' (snapshot `pre-log-terminal-20261219`, VM run
    with `vm run --export-display`, agent 0.0.30, stopped by Windows'
    shutdown through the agent afterwards):
    ```
    $ seemlessctl vm boot-log --name "Windows 11" --timeout 300
    11:26:29.149  Information  Boot: QEMU is running: firmware and Windows Boot Manager (only the first processor runs)
    11:26:35.380  Information  Boot: Windows' kernel started (all processors running) after 6.2 s
    11:26:40.661  Information  Boot: Windows services are up: the Seemless agent service answered (…) after 12 s
    11:26:40.661  Information  Boot: Waiting for someone to sign in
    11:26:44.910  Information  Boot: Signed in: the session agent answered after 16 s. Ready
    $ seemlessctl agent events --name "Windows 11" --severity warning --follow 10
    11:26:40.913  Error  System · Microsoft-Windows-Windows Firewall With Advanced Security 2042: Config Read Failed …
    11:26:46.902  Error  Application · Microsoft-Windows-Security-SPP 8198: License Activation (slui.exe) failed … hr=0x803F7001 …
    -- 4 events since boot in 60 ms; following for 10 s
    $ seemlessctl agent events … --severity information --channel System --channel Application --channel Seemless
    72 System + 17 Application Information, 2 + 2 Error, 1 agent line; -- 94 events since boot in 88 ms
    $ seemlessctl agent shell --name "Windows 11" --command Get-Date --command 'whoami; whoami /groups | Select-String "Mandatory Label"' …
    PowerShell ready at C:\Windows\System32\WindowsPowerShell\v1.0 in 1 sec, 87 ms
    PS …> Get-Date
    Saturday, December 19, 2026 11:27:46 AM
    [done in 115 ms]
    seemless\seemless
    Mandatory Label\Medium Mandatory Level   (unelevated)
    PowerShell exited with code 0
    ```
    Then the shell starts in the user's home (`Set-Location $HOME` added
    after this run). The page in build/app (`--open "log:Windows 11"
    --capture-window`): Windows Application/System lines streaming with
    time, severity icon and origin; PowerShell ready at
    `PS C:\Users\Seemless>` with the input focused. Not done in the app:
    typing a command (real-input-only forbids synthetic typing; the round
    trip is the `agent shell` run above), Zen's connection path, Verbose,
    and a VM booting while the page is open (the boot lines in the app are
    the kit's `BootMonitor`, seen through `vm boot-log`).
  - Fixed on the way: the service's build string starts with its program
    name, so the boot line and the header chip read "agent
    seemless-agent-svc"; both now take the version (`VMChips.agentText`,
    `BootMonitor.version`, tests).
  - Known: PowerShell's error text shows the wrapper's line
    (`try { . ([ScriptBlock]::Create(…`), cosmetic.
- **Menus and popups in Zen with the atlas on ✅** (2026-12-19, owner on
  'Windows 11': Notepad's window controls did nothing with the atlas on;
  "It also interferes with sub-windows of apps and sub-menus"; an
  elevated program's close button didn't close it). Details and evidence:
  docs/05 "Transients as built", docs/testing/seamless.md "Menus and window
  controls with the atlas on".
  - Cause (menus): a WinUI menu is its own owned top-level window
    (`PopupWindowSiteBridge`, kind popup). The host mirrored only app
    windows and dialogs; tier 2 showed menus inside the owner's desktop
    crop, but an atlas slot holds one window, so with the atlas on the menu
    opened in Windows and never on the Mac. Guest probe: clicks reached the
    menu bar at the right point.
  - Fix (Mac side only, no agent change): `ZenWindowInfo.isTransient`,
    `ZenWindowModel.shown`; `ZenWindow.becomeTransient` (pop-up menu level,
    never key/main, no Mac shadow or corner clip, follows the guest frame);
    `ZenFocus.needsActivation(_:transient:)` (a click on a menu goes
    without `Activate`, which Windows refuses for such windows, so the
    click was dropped); `ZenTransientKey` + shader `fkey` (the atlas loses
    alpha, so the menu's shadow margin arrived as a black frame; near-black
    is drawn transparent). Also: `WindowCommand` failures are logged
    instead of ignored.
  - Tests: `swift test --package-path kit --filter
    "ZenWindowModelTests|ZenFocusTests"` "Test run with 16 tests in 2
    suites passed" (new: `transientsGetTheirOwnZenWindows`,
    `pressesOnTransientsNeverActivate`, `transientsKeyOutTheirBlackMargin`);
    `scripts/build-app.sh` builds; the Metal source compiles on this Mac
    (`fkey` included). Full `swift test --package-path kit`: "Test run
    with 560 tests in 107 suites passed after 32.846 seconds".
  - Live (owner clicked): menus appear, work and "Look right"; minimise,
    maximise, close work with the atlas on (the first report did not
    reproduce; likely an invisible open menu or Snap Layouts flyout eating
    the click, not proven); elevated cmd closed by its X;
    `agent-svc.log` "session agent started (pid 2528, elevated)".
  - Not checked: Win32 `#32768` menus, combo dropdowns, tooltips by eye,
    upc.exe itself (its X hides to the tray by default), single-process
    Zen (per-app hosts off). Per-app hosts' NSLog lines aren't captured
    (hosts start through Launch Services): a follow-up if host click logs
    are needed.

- **UAC prompt as its own Zen window (D19, agent 0.0.28) ✅** (2026-12-19,
  owner: keep `PromptOnSecureDesktop` on; Zen drew the whole dimmed secure
  desktop as one huge window attached to `upc.exe`). Design: docs/05
  item 7 "Elevated windows (UAC)", docs/06 "System".
  - Agent: `seemless-agent-svc desktop-watch`, LocalSystem in the console
    session (session 0 can't see the console's input desktop), polls the
    input desktop every 150 ms and prints `secure 0|1 [x y w h]`; the
    service puts it into `SessionState.secure_desktop` and the new
    `secure_prompt` (Rect, field 5). Sans-IO `svc/src/secure_desktop.rs`;
    Windows side `svc/src/win/secure_desktop.rs`. Version 0.0.28 (pointer
    hiding 0.0.26 and clipboard 0.0.27 landed in the same tree).
  - Kit `ZenSecurePrompt` (validation: clip; missing, < 120×80 or ≥ 90 %
    → whole display) and `ZenSecurePromptTracker` (0.6 s grace before the
    whole-display fallback). The relay forwards `SessionState` to app hosts.
    App `ZenSecurePromptWindow` (reuses `ZenWindow`/`ZenCropView`: real
    input gate, own frame loop, `.modalPanel`, no animation); `ZenSession`
    and `ZenBroker` hold program windows' pictures and drop their input
    while the secure desktop is up (a click on a held picture would land on
    the prompt).
  - Tests: `cargo test -p svc` "test result: ok. 76 passed"; `swift test
    --filter ZenSecurePrompt` "Test run with 7 tests in 1 suite passed";
    `AgentLink`/golden frames pass; Windows gnullvm build clean, tools
    0.0.28 built.
  - Live on 'Windows 11' (snapshot `pre-uac-0.0.28` first, build/app,
    per-app hosts and atlas on, Zen; PowerShell via the runner running
    `Start-Process cmd.exe -Verb RunAs`). Agent log: "secure desktop:
    secure 1" → 0.3 s "secure 1 0 0 1512 934" → 0.15 s "secure 1 528 303
    456 376" → "secure 0" 2 s later (owner's Yes; Administrator cmd opened).
    The 1512×934 window is now filtered as a background (agent re-installed
    with `tools update --force`). Second run, app log: "User Account Control
    window shows 456x376+528+303 of 1512x982", then "now shows
    456x376+528+303" after a 0.3 s whole-display flash → fixed with the
    grace. Third run: the first window is the 456×376 prompt (window list:
    `575,336 456x376 layer=8`), no flash; it closed when the owner
    answered Yes 2 min later (cmd.exe launched 1 s after). No "click
    dropped: the secure desktop is up" line in any run's log, after the
    prompt or otherwise. Owner: "It seemed to work for the UAC and clicking
    yes". The scanout during the prompt (`seemlessctl screenshot`) cropped
    to the rectangle is exactly the prompt, Yes and No included.
  - Seen in passing: while quitting Seemless the log shows "User Account
    Control window closed" 1–3 s before the guest stopped (twice in run
    2, once in run 3): Windows' shutdown screen is on the secure desktop,
    so the whole-display window showed briefly. Fixed after the live runs
    (owner: "Fix it here"): the app calls `guestStopping` on Zen before
    quit, Stop VM and Restart (`ZenSecurePromptTracker.stopping()`, kit
    test `noWindowWhileTheHostStopsTheVM`; 8 tests pass), and the watcher
    reports `secure 0` while `SM_SHUTTINGDOWN` is set (Rust test
    `nothing_is_reported_while_windows_shuts_down`; `cargo test -p svc`
    77 passed; tools build now 0.0.29, bumped in the tree by another
    session). Not checked on a VM (it is with the clipboard session); a
    shutdown started inside Windows relies on `SM_SHUTTINGDOWN` alone.
  - Not checked: whether the session agent ran elevated (`agent-svc.log`
    "session agent started (… elevated)" not read), and closing an elevated
    window (the Administrator cmd) with Zen's close; asked for by the
    window-controls session.
  - Not checked by eye by me (no Screen Recording; `--capture-window`
    can't draw Metal layers); `vm screendump` is black with viogpu3d, use
    `seemlessctl screenshot`. Not run: single-process Zen (per-app hosts
    off), Ctrl+Alt+Del (whole display after 0.6 s), a credential prompt for
    a standard user, a Retina scaling VM, `upc.exe` itself.

- **Clipboard Mac → Windows (WP4.5a, agent 0.0.29)**
  (2026-12-19, owner: "we also need to be able to bridge the clipboard from
  macOS to the Windows VM"). **Checked on 'Windows 11' ✅** (below).
  - Design change (docs/06 "Session agent: clipboard", docs/07, docs/09
    WP4.5a/b): the old lazy offer/fetch cannot work because the agent channel
    serves one client and desktop mode only opens short connections, so
    nothing could answer a paste. The host now pushes `ClipboardData`
    (new, envelope field 107: text ≤ 512 KiB UTF-8, PNG ≤ 768 KiB, ≤ 960 KiB
    in all) when the Mac clipboard changed and one of the VM's windows
    (desktop window, Zen window, per-app host) is frontmost, once per Mac
    copy and VM, so a Windows copy is not overwritten by an old Mac one.
    Concealed/transient pasteboard items are never sent. Per VM:
    `display.json` `clipboard` (default on), `seemlessctl zen --clipboard`,
    VM ▸ Share Mac Clipboard with Windows, VM Settings ▸ Clipboard;
    quarantine's Clipboard Mac → Windows is respected.
  - Agent: `crates/clip` (sans-IO checks, CRLF/UTF-16, `CF_DIB` builder,
    own-write sequence numbers for WP4.5b's echo guard; 7 tests),
    `session/src/win_clipboard.rs` (clipboard thread with a message-only
    window; `CF_UNICODETEXT`, registered `PNG`, WIC-decoded `CF_DIB`;
    `BUSY` after 500 ms), `Core` handles `ClipboardData` and claims
    `clipboard.v1`; the service forwards it. Agent tests all pass
    (session 60, svc 75). Version 0.0.29 (after pointer 0.0.26 and UAC
    0.0.28; `guest/tools/build.sh` → tools 0.0.29 (3d32a56ce642+dirty)).
  - Kit: `GuestClipboard` (rules, send, the agent's refusal rules),
    `ClipboardWatch`, `MacPasteboard`; mock agent accepts and logs
    `ClipboardData`; `seemlessctl agent clipboard --text|--png|--from-pasteboard`.
    `GuestClipboardTests` 10 tests; full `swift test --package-path kit`
    533 tests passed; `scripts/check.sh` passed (with Xcode selected).
    CLI against the mock: `clipboard 1797690743141: text (17 bytes) set in
    1 ms`, mock: `✓ clipboard 1797690743141: text (17 bytes) "line
    one⏎line two"`.
  - App: `Clipboard/ClipboardBridge.swift` (250 ms tick, long connection if
    held, else a short one; 2 s back-off after a failure),
    `AppModel.frontmostGuestVM()`, `ZenBroker.hostsProcess`. Builds; not run.
  - On 'Windows 11' (owner's VM, turn given by the parent session;
    snapshot `pre-clipboard-0.0.29` first; CLI only): `vm run --export-display
    --tools build/guest-tools` updated "0.0.28 → 0.0.29" in 9 s; `agent hello`
    listed `clipboard.v1`. `agent clipboard --text $'Seemless clipboard
    check 2026-12-19\nline 2: héllo wörld – ✓ 😀\nline 3'` → "text (77
    bytes) set in 2 ms". Read back with PowerShell `Get-Clipboard -Raw`
    through `agent launch` (output captured, no file written):
    `chars=71 crlf=2 bare-lf=0`, non-ASCII `00E9 00F6 2013 2713 D83D DE00`,
    lines as sent. `agent clipboard --text "image caption" --png <128×128,
    4360 B>` → set in 6 ms; WinForms in the guest: formats "System.String,
    UnicodeText, Text, PNG, DeviceIndependentBitmap, Locale, OEMText,
    System.Drawing.Bitmap, Bitmap, Format17", `GetImage` 128x128, `PNG`
    stream 4360 bytes starting `89 50 4E 47 0D 0A 1A 0A`, text "image
    caption". Agent log: "clipboard 1797693027049: text (71 UTF-16 units)
    set", "… text (13 UTF-16 units) + image (5 KiB PNG) set". `vm stop` →
    "stopped (guestShutdown)".
  - Not checked: the app's `ClipboardBridge` (a Mac copy with a Seemless
    window in front, desktop window and Zen) and real paste with keys:
    the owner's check. WP4.5b (Windows → Mac) next.

- **Windows' pointer is kept out of Zen (agent 0.0.26)** (2026-12-19, owner
  saw Windows' pointer next to the Mac pointer over Ubisoft Connect's login
  window in Zen). Owner rule: docs/05 "Pointer".
  - Where it comes from: UTM's viogpu3d (and the basic display driver)
    has no hardware cursor, so DWM draws Windows' pointer into the
    scanout. The atlas overlay is a guest window under that pointer, and
    tier 2 crops the scanout, so it is in both (atlas on and off).
    `SetIsCursorCaptureEnabled(false)` keeps it out of WGC's per-window
    copies only. The host can't remove it (the pixels under it are gone),
    so the fix is in the guest, as docs/05 already planned.
  - Protocol: `SetPointerHidden { hidden }` (tag 58, windows.v1), a
    lease like `SetAtlas`. Service forwards it (`router.rs`).
  - Agent (`session` `Core`, `win.rs`): blanks the standard system cursors
    (`SetSystemCursor` + transparent `CreateCursor`); restores them
    (`SPI_SETCURSORS`) on `hidden: false`, 6 s after the last renewal,
    on a new host Hello, on a new pipe, on exit (every `process::exit`
    path), in a panic hook, and unconditionally at start (covers a
    killed agent). The main loop keeps ticking while hidden so the lease
    can expire with no host.
  - Host: kit `ZenPointerLease` (hold/release). Held by `ZenSession`
    without `showOnly` (single-process Zen, atlas on or off) and by
    `ZenBroker` (per-app hosts, atlas on or off). Released before the
    desktop window shows the scanout, so desktop mode keeps Windows'
    pointer. An agent that answers UNSUPPORTED isn't asked again until
    its build changes.
  - Tests: `cargo test -p session -p svc -p windows-model` passes,
    including `pointer_hidden_is_a_lease_and_restored_on_every_way_out`
    and `set_pointer_hidden_reaches_the_session_agent`. `swift test
    --filter zenPointerLease` passes. Windows build:
    `scripts/check.sh`: "All checks passed." Agent versions, shared tree:
    0.0.26 pointer, 0.0.27 clipboard, 0.0.28 UAC. Clean tools for VM
    tests: `build/pointer-tools-clean` (tools 0.0.26), built from HEAD
    plus only the 0.0.25 breakaway and pointer changes (none of the
    clipboard or UAC work in progress). `build/pointer-tools` is an
    earlier build that includes that unfinished work: don't install it.
  - **Live on 'Windows 11'** (owner approved, 2026-12-19; wp42 and p2 are
    gone): snapshot `pre-pointer-0.0.26` first. Test app
    `build/pointer-app` (build/app + clean tools 0.0.26) updated the agent
    0.0.25 → 0.0.26 in 11 s. Zen entered through the runner, per-app
    hosts on. The owner moved the real pointer. Atlas on: agent log
    `pointer: Windows' cursors hidden (17)`; probe: arrow/I-beam/hand
    blank; Windows' pointer showing (I-beam, standard handle) at 732,210
    and absent from the scanout there. Show Display: `cursors restored`,
    and the desktop scanout draws Windows' pointer. Atlas off (setting
    put back afterwards): hidden again, pointer at 518,292 absent from
    the scanout. Details: docs/testing/seamless.md "Windows' pointer in
    Zen". Quitting the app stopped the VM cleanly (`guestShutdown` after
    6 s); 'Windows 11' is stopped. It now runs agent **0.0.26
    (de8e14766e8f)**, a local build that is not committed. Automatic
    updates don't downgrade, but the tree's 0.0.28 is higher and will
    replace it.
  - Found during the live check and fixed: while no session agent runs
    (shutdown, agent restart) the service answers UNSUPPORTED, and the
    host gave up on that build. `ZenPointerLease` now retries every 5 s;
    test `zenPointerLeaseRenewsReleasesAndBacksOffWhenRefused`. The test
    app ran the earlier logic. Retry not run live.
  - Not run: lease expiry after a host crash (unit-tested only), the Mac
    windows by eye (scanouts checked instead), a program's own cursor
    (known gap: it still draws).
  - Seen, not from this change: Notepad's window controls didn't respond
    in Zen with the atlas on, but did with the atlas off (owner). Cause
    unknown. Not the UAC session's input hold: it never fired, and it logs
    every click it drops (checked by that session). No Zen stats were on,
    so there are no hit-test logs. Next time: `seemlessctl developer
    --zen-stats on`.

- **Programs may leave Seemless's launch job (agent 0.0.25)** (2026-12-19,
  owner: "The seemless runtime is not starting games in it"). FineWine's
  runner path worked end to end (VM ready, game disk mounted, `fwsteam.exe`
  started), but Rainbow Six Siege exited 42 after ~10 s with 0 Steam calls.
  - Cause: `RainbowSix.exe` run straight through the runner's `play` (no
    fwsteam) also exits 42. Ubisoft's `game_starter_log.txt` in the guest:
    "Failed to start Uplay executable, error code: 5" on every launch since
    2026-12-15. Seemless's per-launch job had no
    `JOB_OBJECT_LIMIT_BREAKAWAY_OK`, so Windows refuses a child's
    `CREATE_BREAKAWAY_FROM_JOB` start with access denied. Checked in the
    guest through the runner (PowerShell P/Invoke): "in job: True",
    "plain: ok", "breakaway: error 5".
  - Fix: `session/src/win_process.rs` `new_job` sets the breakaway limit;
    agent 0.0.25; docs/06 and docs/spikes/finewine-runner.md §2.7 updated.
    `guest/tools/build.sh` builds tools 0.0.25; windows-model tests pass.
  - On 'Windows 11': Seemless quit, `vm run --tools build/guest-tools`
    updated "0.0.24 (e11b8f45e640) → 0.0.25 (3d32a56ce642+dirty)" in 8 s,
    `vm stop` (guestShutdown). The runner then started Seemless and the VM
    cold and `play` ran `RainbowSix.exe` (no fwsteam): still running 75 s
    after start (before: exit 42 after 8 s), ended with SIGTERM.
    `game_starter_log.txt` has no "error code: 5" any more; its new last
    line is "Steam info is not available." `tasklist`: `upc.exe` (Ubisoft
    Connect), `UplayService.exe`, `UplayWebCore.exe` running (left
    running in the guest).
  - Next, not Seemless: the game needs Steam. Ubisoft's log showed "Failed
    to initialize Steam API" through fwsteam as well, and fwsteam-proxy saw
    0 calls: FineWine's Steam bridge (sources lost,
    `runtime-extras/steam-bridge`), not looked at here. Not run: the game
    from Steam through FineWine on 0.0.25; nothing seen on screen; Siege's
    anti-cheat in a VM on ARM untried.

- **FineWine runner survives closed output pipes ✅** (2026-12-15, found
  diagnosing a failed Rainbow Six Siege launch). Crash reports
  `seemless-finewine-runner-2026-12-15-{110224,144528,201804,230140}.ips`:
  uncaught `NSFileHandleOperationException` (`-[NSConcreteFileHandle
  writeData:]`, EPIPE) from `RunnerMain.IO.standard`: on progress notes
  (201804, 230140: the SIGTERM/INT/HUP handler's "ending the program"), the
  final line (110224) and program stdout (144528). FineWine had closed the
  pipe. (The 23:24 reports are this change's old-code check.) SIGPIPE was already ignored; `FileHandle.write(_:)` raises anyway.
  - Kit `RunnerMain.RunnerOutput`: one per stream, `write(2)` loop (EINTR
    retried, EAGAIN waits with `poll`), any other error (EPIPE, EBADF, …)
    closes the stream and later writes are dropped; locked (signal handlers
    and the broker loop both write). `main` ignores SIGPIPE first thing.
    Contract: docs/spikes/finewine-runner.md §2A.3 "Closed pipes", §2A.8.
  - Tests (`FineWineRunnerContractTests`): `closedStdoutAndStderrChangeNothingButTheOutput`
    (pipes closed before a slow-VM launch → 7 and the result file; closed
    after `started`, then SIGTERM → 143, `terminated`; `targets` → 0) and
    `runnerOutputDropsAfterTheReaderCloses`. With the old `FileHandle`
    writes the first test fails: "runner died of signal 6".
    `swift test --package-path kit --filter "FineWineRunnerContractTests|FineWineRunnerTests"`:
    "Test run with 27 tests in 8 suites passed after 9.737 seconds."
    (needs `DEVELOPER_DIR` = Xcode while `xcode-select` points at the
    Command Line Tools: TestingMacros plugin not found otherwise.)
  - Not run: a real FineWine launch with the fixed runner; the installed
    /Applications app still has the old runner until it is rebuilt.

- **No "ms-gamingoverlay" prompt when a game starts (agent 0.0.24) ✅**
  (2026-12-15, owner: Rainbow Six Siege through FineWine's runner drew only
  Windows' "Get an app to open this 'ms-gamingoverlay' link"). Design:
  docs/06 "Game capture"; image: docs/03.
  - Cause: the Lean profile removes the Xbox Game Bar, but Windows' game
    capture (Game DVR) still calls `ms-gamingoverlay:` for a game it
    recognises. (The game itself likely fails for another reason, e.g. its
    anti-cheat on ARM64 in a VM; not looked at.)
  - Agent 0.0.24 (`svc/src/gamedvr.rs` sans-IO + 6 tests,
    `svc/src/win/gamedvr.rs`): with no `Microsoft.XboxGamingOverlay_*`
    package in the package repository, HKLM policy `AllowGameDVR` = 0
    (+ marker `GameDvrPolicy`), and `GameDVR_Enabled` = 0 /
    `AppCaptureEnabled` = 0 for the default profile at every service start
    and for the user before every session-agent start. With the Game Bar
    present nothing is forced and only the agent's own policy is removed.
    `seemless-agent-svc gamedvr [apply]` in the guest. Registry helpers
    shared with `win/sounds.rs` (`with_default_profile`, `with_user`;
    `Write` moved to `svc/src/registry.rs`).
  - Install time, by profile: `image/recipes/seemless-default/registry/
    game-dvr.reg` (Lean only); Lean with Xbox and Fat keep the Game Bar.
    Installs without the recipe get the values from the agent. Kit test
    `gameCaptureIsOffOnlyWhereTheGameBarIsRemoved`.
  - wp42 (Lean; snapshot `pre-gamedvr` taken first): on 0.0.23 a
    fullscreen test program copied as `RainbowSix.exe` and started via
    `agent launch` showed the prompt (screendump; `OpenWith.exe` absent
    before, running after; twice). `vm run --tools` updated to 0.0.24 in
    10 s; the values read back 0 / 0 / 0 / marker 1; log lines for HKLM,
    default profile and user, no failures. Same program twice: no prompt
    (screendump during and after), no `OpenWith.exe`. After `vm restart`:
    "already set" for all three. A direct `start ms-gamingoverlay:` still
    prompts (nothing handles the link; expected).
  - Not run: the real game, the owner's 'Windows 11' (gets 0.0.24 by the
    automatic tools update once a build with it is bundled), a fresh Lean
    install with `game-dvr.reg`, a VM with the Game Bar (removal path is
    unit-tested only).
  - `scripts/check.sh` (`DEVELOPER_DIR` = Xcode 27.3 RC): "Test run with
    512 tests in 104 suites passed", cargo svc 67, session 58,
    windows-model 28 + 8, "All checks passed."

- **Monitor resolution follows the Mac's built-in display ✅ (Zen re-ask
  unverified on a VM)** (2026-12-15, owner via Project open items). Design:
  docs/05 "Monitor resolution". Kit `Display/DisplayResolution.swift`
  (`DisplayResolution` auto|WxH in `display.json`, `HostDisplay` via
  CoreGraphics, `GuestDisplayTarget`, `DisplayStartSize`), 18 tests in
  `DisplayResolutionTests`/`DisplayStartSizeTests`.
  - Cause found: Zen asked once for the usable area + taskbar (1512×996 on
    the owner's Mac, not the display) and never again; Windows ignores
    requests at logon and ~45 s after the agent answers, and at boot
    restores its saved mode whatever QEMU offers (p2: 1280×720/1920×1080
    with `xres=1512,yres=982`). The owner's VM was not inspected (in use).
  - Now: QEMU starts with `xres/yres` = the resolution (`LaunchOptions.
    initialDisplay`); `vm run --export-display`, Zen and the desktop window
    (picked size) re-ask on a new mode or every 20 s, max 6, alternating
    the EDID height by 1 mm because QEMU drops an identical request; Zen
    asks for the resolution; game mode keeps a picked resolution; desktop
    window with auto still sizes Windows to itself. VM Settings ▸ Display ▸
    Windows resolution; `vm set --resolution`, `vm show`/`zen` print it.
  - Runs: p2 (viogpu3d v0.6) `vm run`: saved 1920×1080 → "asked" at
    22:56:39/53, 22:57:14/34 → 1512×982 at 22:57:37, screenshot
    1512×982 (seen as an image). Manual `display size` 1512×982 and
    1920×1080 followed. wp42 (basic display) stays 800×600 (expected).
    `scripts/check.sh`: "Test run with 506 tests in 103 suites passed",
    "All checks passed." (before `DisplayStartSize`; its tests pass alone).
  - Not run: Zen's re-ask through the app on a VM (two runner tries hit the
    owner's running /Applications Seemless: the runner's `open -a` without
    `-n` reaches an instance of the same app, so a `--root` test can't run
    beside the owner's app — follow-up). The owner is testing the installed
    release (23:08) on their VM.

- **WP7.1 game-mode presentation + auto-enter (agent 0.0.23) ✅**
  (2026-12-15, owner via Project open items). Design and limits: docs/05
  "Game mode"; tests: docs/testing/seamless.md "Game mode".
  - Kit `ZenGameMode` (500 ms in front → enter; leave on close, loss of
    fullscreen after a 3 s resize grace, quit; user exit respected; never
    resize an exclusive game or one that didn't follow) and `ZenLetterbox`
    (aspect-kept picture, click mapping, MetalFX decision, guest size for
    the screen); `RelayGuestState` replays foreground/fullscreen/cursor to
    late per-app hosts. 15 new kit tests, 3 agent tests.
  - App: native full screen on the game's Zen window (own Space), whole
    display letterboxed, MetalFX spatial upscaling, no `SetWindowRect`
    during the full-screen animation, View ▸ Enter Full Screen (⌃⌘F) in
    hosts and the main app.
  - Agent 0.0.23: overlay down while the fullscreen window is foreground
    or front-most (cause of the owner's "the fullscreen game just never
    showed up"); `exclusive` from current vs registry display mode (was
    always false); fullscreen rule relaxed for SDL2's minimise box;
    `FullscreenState` re-sent after snapshots.
  - Runs (fullscreentest through the runner, dev app): wp42 borderless →
    game mode at 0.5 s, `metalFX(2531×1898)` from 800×600, left on quit;
    sdl held with the overlay down; `--windowed-after` left; per-app hosts:
    host window 1512×949 full screen until quit. p2: exclusive 1024×768 →
    `exclusive true`, no resize, full screen, left on quit. Neither VM
    follows display resizes, so resize-and-follow is unit-tested only.
  - `scripts/check.sh` (with `DEVELOPER_DIR` = Xcode; with the Command
    Line Tools selected, bootstrap fails on "Xcode"): "Test run with 494
    tests in 102 suites passed", cargo session 58, windows-model 28 + 8,
    svc 61, "All checks passed."
  - Not seen by eye: the letterboxed/MetalFX picture and the Space switch;
    user exit with ⌃⌘F not run (needs real input). No `bench zen`
    before/after: game mode is a new path, not a change to the existing one.
  - Follow-ups: the image's Launcher console flash at logon steals the
    guest foreground; a host started in the background enters full screen
    without moving the user to its Space (cooperative activation: FineWine
    could yield activation); a p2 `run-file` failed once with os error 193
    (race?); the main app's relay doesn't see a user leaving full screen in
    a host, so the guest keeps the screen size until the game leaves.

- **Never hide a VM stuck before Windows; forced shutdown (agent 0.0.22) ✅**
  (2026-12-15, owner via Project open items). Runner: a VM it started whose
  Windows kernel hasn't run after 60 s gets its desktop window shown
  (`seemless: vm: Windows hasn't started; showing the screen of "X"`), and
  isn't hidden behind Zen until Windows starts; at 3 min, unless the user
  clicked or typed there in the last minute, it is forced off and started
  once more (`seemless: vm: Windows didn't start; restarting "X"`), both
  step 3, pinned in §2A.12 and `vm-progress.json`. Fixed on the way: a
  desktop window opened during a Zen attempt silently gave way to it, and
  a window whose QEMU was forced off stayed open (the runner now closes it
  before the restart; the underlying missed end is a follow-up). Checked
  on a VM with an empty disk via the runner: window at 61 s, closed at the
  181 s restart, opened again, `failed vm` at 481 s (window seen by
  CGWindowList only). Agent 0.0.22: Seemless's `Shutdown` forces programs
  closed after 15 s (docs/06 "System"); wp42 updated to 0.0.22 by itself,
  `vm stop` with a shutdown-blocking test program open: 5–6 s, but Windows
  ended that program itself, so the forced steps ran in unit test only.
- **Owner's second failed Play: cut-short shutdown, stuck next boot ✅**
  (2026-12-15). Failure B (cold start by the runner, 5-min timeout):
  Windows never started. Read-only on the owner's VM: only vCPU 0 had run,
  waiting in the firmware's boot manager (BdsDxe → WaitForEvent), screen
  frozen on the firmware logo; disk not marked corrupt, firmware variables
  and TPM normal (no Secure Boot keys). On a `cp -c` clone of the owner's
  disk, vars and TPM, the first boot hung identically every time, a guest
  reset did not help, a fresh start booted (3 of 3); swapping in the
  original vars or TPM booted, the original disk hung. Windows Boot Manager
  had written `EFI\Microsoft\Boot\BOOTSTAT.DAT` at 15:38:02 in that boot
  (the previous boot hadn't ended cleanly). The previous run ended when
  the owner quit Seemless: drawing stopped at 15:04:41, QEMU was closed at
  15:05:24. Cause on our side: app quit (`stopOwned`) pressed only the
  ACPI power button and forced QEMU off after 30 s, and Stop's agent
  request opened a new connection, which gets no Hello while Zen holds the
  one-client channel. Failure A ("closed by the host", 2 s into `channel`
  at 15:04:08) fits Zen ending at the start of that quit (inferred from
  timing; no app log). Fixes: `AgentLink.requestShutdown` uses the
  holding client (`AgentPresence.holder`), Zen and `finewine broker`
  negotiate `system.v1`, quit asks through the agent and waits 90 s
  (`VMManager.quitGrace`, alert text says so) and logs each stop; the
  runner restarts once a VM it started whose kernel hasn't run after 3 min
  (`BootProbe`, §2A.12). Tests `shutdownGoesOverTheHeldClient`,
  `BootProbeTests`. Checked: quit with Zen on wp42 → "wp42 stopped:
  guestShutdown (asked through the agent) after 4 s"; runner cold start on
  the clone's hanging disk → restart at 181 s, `ready` at 254 s, program
  exit 7. Not done: the agent's shutdown doesn't force programs closed
  (`InitiateSystemShutdownExW` bForceAppsClosed 0), so a program that holds
  Windows' shutdown can still outlast 90 s; the owner's own VM was not
  touched (it boots after the next fresh start).
- **FineWine VM loading progress ✅** (2026-12-15; owner: "if the VM is
  not running, FineWine can request the VM to start. There will be a
  loading window"). The runner already started Seemless and the VM; it now
  prints pinned steps for FineWine's window (docs/spikes/finewine-runner.md
  §2A.12): `seemless: vm: starting Seemless`, `starting "<vm>"` /
  `resuming "<vm>"`, `waiting for Windows`, `updating Seemless Tools A → B`,
  `ready`; once each, in order, `ready` alone when the VM is up; no
  percentage. Failures end with `seemless: failed vm: <one line>`, exit
  125: already running in another Seemless or seemlessctl (now at once,
  before it waited 5 min for Zen), disk in use, QEMU's last line, Windows
  not answering in 5 min. Seemless shows no window meanwhile
  (`RunnerZenHold`). Code: kit `RunnerVMProgress` (+ a per-invocation
  filter in `RunnerMain.IO`), `RunnerVMFailure`, `VMManager.owns`; the
  update line comes from `ensureToolsCurrent`, so the app and
  `finewine broker` print it alike. Fixtures `vm-progress.json` and
  `vmLines` in `cases.json`; tests `RunnerVMProgressTests`, contract test.
  On wp42 with build/app: cold start 25 s to `ready`; warm `ready` only;
  cold start with 0.0.20 tools printed the update at 12 s, `ready` at 22 s;
  VM started by `seemlessctl vm run` failed in 2 s; Seemless's main window
  stays behind other apps (`--runner-broker` doesn't bring it forward; an
  earlier "no window" here was a wrong check); wp42 snapshot
  restored. The disk-in-use and firmware reasons are checked by unit test
  only. Cancel while the VM boots (SIGTERM before the program started)
  now exits 143 at once and the broker never starts the program (before:
  the runner waited for the VM, then the program started and was ended);
  test `vmStepsAndCancelWhileTheVMStarts`. FineWine's window is built on
  the FineWine side. In passing: a
  game disk's folder locks now end at `finish`, not at deinit (check.sh
  failed once: the next play of the same folder saw it "in use").
- **Runner work no longer flashes the desktop window ✅** (2026-12-15;
  owner's bug from the first real Play: "while the steam files are being
  put in the VM, it shows and disappears the desktop").
  - **Cause, seen on the owner's live run** (window list of the installed
    app, read only): a new 800×632 desktop window every ~2 s for about 1 s
    while the runner's `channel` waited (2+ minutes). The runner enters Zen
    quietly (`runnerAgent`); with no program window Zen gives way to the
    desktop after 1 s (docs/05 "Mode transitions"); the runner polled every
    2 s, never caught Zen's agent in that window, and entered Zen again,
    closing the desktop. Zen held only for VMs the runner started or while
    a runner program ran, and the owner's VM was started by them.
  - **Fix (app):** `RunnerZenHold` (kit): Zen stays on with no window while
    the runner started the VM, entered Zen for it, or runs a program in it;
    Show Display / Exit Zen end the hold for runner-entered Zen, a stopped
    VM ends both. The runner checks for Zen's agent every 250 ms (Zen
    retried every 2 s). A desktop window that finishes opening while Zen
    is on or starting closes again (seen when `--open start` and a runner
    request raced at boot: both views stayed open on one input monitor).
  - **AutoPlay:** every hot-plugged USB disk raises Windows' toast
    "SLFILE (D:) — Choose what to do with removable drive." (screendumps on
    wp42; ~18 had piled up in its notification centre). Windows 11 ignored
    the `CancelAutoplay\Files` list, an `IQueryCancelAutoPlay` in the ROT
    (HKCU and HKLM) and a USB disk reported fixed. So the app's notification
    bridge dismisses AutoPlay toasts whose title is a Seemless drive label
    (`SLRUN`, `SLFILE`, `SLGAME`; game disks were labelled `GAME`, writes
    kept from then keep it) and posts nothing; other drives' toasts pass.
    No agent change. With the VM's notifications off the toasts stay in
    Windows (Zen doesn't show them). No Explorer window appeared in any run.
  - **The stuck Play (same bug):** the owner's `channel` (pid 21062) waited
    4+ min because `runnerAgent` never caught Zen (app stack sample:
    `runnerChannel → runnerAgent → enterZen` alternating with
    `showDisplay`); no `files` socket was made. Their earlier
    "agent connection closed: Zen mode ended" (15:57Z) reproduced once on
    wp42 right after an automatic 0.0.20 → 0.0.21 update: Zen ended with
    an alert under a `run-file`. Only the client the update went over was
    told to expect the restart, and only until the first fresh Hello
    (`AgentPresence.holder` picks any holding client). Now every client of
    the process on that socket expects it, with a 15 s tail after the
    first Hello (`restartInStepsAndOtherClientsAreExcused`); Zen's end
    reason is logged. The stale 0-byte `tools-update.lock` is harmless
    (flock, released). Owner's path on wp42 (snapshot, tools downgraded to
    0.0.20 built from HEAD, app starts the VM with its desktop window,
    then at once `run-file`, `channel files`, `run-file`, `play`): 5 runs
    passed with the Zen hold, the last also with the restart fix (update at boot by the app or by the runner,
    game disk unmounted, no pending writes, desktop window never back);
    snapshot restored. The failing ordering itself was not hit again, so
    that part of the fix rests on the code path and the test. Dismissing
    AutoPlay uses the agent's `DismissNotification`
    (`UserNotificationListener.RemoveNotification`): no input is posted.
    Seen in passing: the app's boot-time updater, while Zen connects,
    first tries a fresh connection, fails "did not answer Hello" (counted
    as a failure, status line), then succeeds on the next Hello.
  - **Checked on wp42 with build/app** (VM started by the app, desktop
    window open, then `run-file`, `channel`, `run-file`, `play`): the
    desktop window closed once at the first request (Zen took over) and
    never reopened; afterwards Windows listed no `SLFILE`/`SLRUN`/`SLGAME`
    AutoPlay toast, only one older `GAME (D:)`. Tests:
    `RunnerZenHoldTests`, `autoPlayForSeemlessDrives*`, game disk label in
    `oneFolderOnePlayAndPendingWritesSurvive`. Not seen by eye (window list
    and screendumps only); the owner's installed app has the old code until
    the next package.
- **WP6.9e Runner `play`: games from the Mac folder ✅**
  (2026-12-15; owner: exFAT, writes allowed, no copy, unmount on every exit
  path; contract §2A.11 `play.v1` agreed with FineWine and S9).
  - **What:** the Mac game folder becomes an exFAT disk (built in kit,
    served over NBD, hot-plugged as USB) mounted in Windows at the folder
    FineWine names (`--mount-at`, `{game}`). Guest writes are kept aside and
    applied to the Mac folder after a clean unmount, per file and
    journalled; otherwise they stay pending (next `play`, or `seemlessctl
    game-disk apply|discard`). Agent 0.0.21 (`gamedisk.v1`, also carries
    the 433 PrepareChannel fix): mount at a folder, dismount, chkdsk repair
    of a dirty disk, stale mount points removed at every start.
  - **Checked:** contract fixtures (8 `play` cases) and host tests (macOS's
    own exFAT driver and fsck as the oracle; hostile names, checksums,
    planted symlinks) pass; on wp42 every exit path in S7 §8 leaves no mount
    behind and the Mac folder consistent, including QEMU killed mid-write
    (writes pending, then saved by the next play).
  - **Deps:** `--deps auto` installs the game's Steam-declared
    redistributables from the game disk as SYSTEM and records them per VM;
    checked on wp42 with stand-in installers (installed, then skipped;
    a failing one gives 126).
  - **App:** play through the app works; Seemless killed mid-game gives
    `writes: pending` and the next play saves them; Seemless quit mid-game
    (⌘Q path, alert answered by the debug `--quit-after`) ends the game,
    unmounts, saves its writes, shuts the VM down and exits in 19 s.
  - **FineWine's stand-in test** (FineWine's session, 2026-12-15):
    FineWine's Steam Play through `play` on wp42 from a cold start in
    about 21 s: game folder mounted, `deps: none declared`, 38 Steam calls
    with 0 refused, folder unmounted. The only failed check was the
    stand-in's own `C:\SteamLibrary` layout test, as expected now that the
    game is at `--mount-at`. FineWine's copy path is gone.
  - **Left to the owner:** real Steam and real games (and their real
    redistributables). Nothing was checked by eye.

- **WP6.9d Runner `run-file` in detail ✅ through the app** (2026-12-15;
  owner "Yes, add it"; contract `docs/spikes/finewine-runner.md` §2A.10,
  agreed with the FineWine and S9 sessions).
  - **What:** `run-file --file M` puts the Mac `.exe`/`.msi` on a new
    read-only USB drive labelled `SLFILE` and runs it unelevated, like
    `launch`. The old elevated `\Seemless\Launcher` only reads `SLRUN`
    drives with a request file, so it never runs these. The guest file name
    is M's, made Windows-safe (`con.EXE` → `_con.exe`). Drives stay while a
    run-file program runs; images are deleted when the VM stops (also
    for "Open in Seemless"). 126 in quarantine. Works in the app and in
    `seemlessctl finewine broker`. No agent change (0.0.21 stays free).
  - **wp42 through the app** (Seemless not running, VM stopped):
    ```
    seemless: starting Seemless / starting wp42 / waiting for Windows and the Seemless agent in wp42
    seemless: copying rfprobe.exe to wp42
    seemless: started d:\rfprobe.exe in 'wp42' (pid 7712)
    exe=D:\rfprobe.exe cwd=D:\ elevated=0 argc=3 [a b] [--install]
    seemless: exit 42 (0x0000002A)          (19.4 s; next call 4.7 s: e:\_con.exe)
    Volume in drive D is SLFILE / Volume in drive E is SLFILE
    ```
  - **Tests:** 8 `run-file*` fixture cases, `RunFileNameTests`,
    `RunFileDriveTests` (label and contents of a mounted drive).
    `scripts/check.sh`: "Test run with 447 tests in 92 suites passed",
    "All checks passed."
  - **S9 stand-in Steam test through the app** (S9 session, owner's OK,
    wp42, FineWine's real copy and play code in a scratch harness):
    copy = `channel files` + run-file of fwsteam.exe from the `SLFILE`
    drive (installed itself to C:\FineWine\steam, received
    steamclient64.dll) + `launch --receive` of the game: 20.4 s from a
    stopped VM and app, 6.6–8.0 s after. Play = `channel steam` +
    fwsteam-proxy + `launch`: 2.2–5.6 s, 38 calls, 0 refused, exit code
    back in the result file. No Seemless-side problems.
  - **Not done:** nothing checked by eye.

- **WP6.9c Runner byte channels (`channel.v1`) ✅ on wp42 without the
  app** (2026-12-15; owner "Yes, build it"; contract
  `docs/spikes/finewine-runner.md` §2A.9, results §7).
  - **Runner:** `channel --prefix P --target T --name N` prints
    `{"socket","port"}`. Same name, same socket; at most 4 per VM. Exit 126
    for the limit or quarantine (agent or Files off), 125 for an unsafe
    `/tmp/seemless-<uid>/chan` (owner, mode 0700, no symlink) or a VM
    failure, 127 for a bad name. `hello` lists `features: ["channel.v1"]`.
  - **Kit `GuestChannels`:** QMP `chardev-add` (unix socket server) and
    `device_add virtserialport`, through the owner's QMP or `ctl.sock`,
    never the input monitor. Sockets are mode 0600 and are deleted when
    QEMU exits.
  - **Brokers:** `AppModel.runnerChannel` and `DirectRunnerBackend` (with
    a mock agent, the channel is an echo socket).
  - **Agent 0.0.20:** the service's `PrepareChannel` (capability
    `channel.v1`) sets the port's DACL so interactive users may open it.
    vioserial's own ACL gave unelevated programs error 5 even when they
    asked for no access at all (agent 0.0.19, wp42).
  - **Real output (wp42, unelevated PowerShell echo started by `launch`):**
    ```
    {"port":"app.seemless.chan.probe","socket":"/tmp/seemless-501/chan/030f67ee62f9-probe.sock"}   (2.07 s, exit 0)
    ready line: b'ready\n' after 0.0 s connected
       16 B x2000: p50 102.2 us, p99 392.0 us, max 1057.9 us, all bytes equal
     4096 B x2000: p50 88.6 us, p99 226.7 us, max 429.8 us, all bytes equal
    guest: opened after 0 ms; ready write retries 218 (last error 554); echoed 8224000 bytes; write retries 0
    after vm restart (same QEMU pid), before channel: open error 5
    after channel: open ok
    ```
  - **Tests:** `GuestChannelsTests` (6), `GuestChannelsIntegrationTests`
    (2, real QEMU to firmware: hot-add, the limit, a reset keeps the
    ports, a stop removes them, queue of one, quarantine), the
    `FineWineRunnerContractTests` fixture cases plus a channel test (echo,
    modes, a second client waits), and svc router and loop tests.
  - **Through the app:** `build/app/Seemless.app`'s runner, with Seemless
    not running and wp42 stopped, started the app, booted wp42 and returned
    the channel in 14 s (stderr: starting Seemless, starting wp42, waiting
    for Windows and the agent, making channel probe usable in Windows). The
    same echo then ran through the app's broker: 16 B p50 97.8 µs, 4 KiB
    p50 94.5 µs, all bytes equal. `scripts/check.sh`: "All checks passed."
  - **FineWine end to end** (S9 session, owner's OK, wp42 through
    `seemlessctl finewine broker`): the guest files came over `files`
    (steamclient64.dll, 2.47 MB, in about 1 s). Over `steam`, fwsteam ran
    the x64 stand-in game in the ARM64 guest: 26/26 checks, 38 calls,
    0 refused (note §7).
  - **Not done:** the same FineWine run through the app (that needs
    `run-file` for FineWine's guest files), and nothing was checked by
    eye. wp42 now has agent 0.0.20; disk snapshot
    `pre-channel-v1` is from before.

- **Real peripherals only ✅ checked on wp42 and by the owner with real
  hardware** (2026-12-15; owner, non-optional: "macros from mice, as well
  as any sort of automated inputs CANNOT happen"; design, measured signals,
  limits: `docs/spikes/real-input-only.md`). **Owner decided 2026-12-15:**
  O1 accessibility and remote tools stay blocked; O2 cadence guard as is;
  O3 the boot-from-CD Space key stays (only for media Seemless attached);
  built-in keyboard and trackpad allowed. Still open: input only to VMs
  the app started.
  - **Host (kit `RealInput/`, app):** `RealInputGate` admits an NSEvent
    only from the HID system (pid 0, state 1) with a sender
    `IOHIDEventService` (CGEvent field 87, measured) whose IORegistry
    ancestry is a real device: built-in or USB under `arm-io`, or a
    Bluetooth `IOHIDUserDevice` made by Apple-signed BTLEServer/bluetoothd.
    Virtual HID devices (DriverKit, `HIDVirtualDevice`, IOResources) and
    posted CGEvents are refused. `PressCadenceGuard` blocks a button or key
    pressed 20 times with ≤ 4 ms jitter, or ≥ 30/s, until it rests 1 s.
    Wired into the desktop window, Zen windows (also per-app hosts) and the
    VM key menu.
  - **QEMU patch 0006:** guest input (`input-send-event`, `send-key`, HMP
    `sendkey`/`mouse_move`/`mouse_button`) only on the `seemless-input`
    monitor, inherited as stdin (socketpair; `input.sock` is gone);
    `input-barrier` refused. Relay ports accept only the launched host's
    pid. The audit fails a release QEMU without it. **The shared
    `build/prefix` QEMU is not rebuilt yet** (`scripts/build-deps.sh
    --force qemu`); a patched copy is in `build/realinput/prefix`. An
    unpatched QEMU still works and warns (`inputLocked == false`).
  - **Build flag `SEEMLESS_INPUT_AUTOMATION` (debug only):** `--display-type`,
    `--display-keys`, `developer --zen-script`, bench d3d12 guest typing,
    `vm run --firmware-setup` and QEMU's Cocoa window exist only in
    developer builds. `--cd-prompt` stays (O3).
  - **Agent 0.0.19:** low-level hooks drop `LLKHF_INJECTED`/`LLMHF_INJECTED`
    input; the agent's own foreground grant carries a per-run secret.
  - **Checks:** `swift test --package-path kit`: "Test run with 435 tests in
    88 suites passed" (`RealInputTests` 17, `AppHostTests` +1,
    `VMProcessIntegrationTests.guestInputOnlyOnTheOwnersChannel`, passes
    against both the patched and the shared QEMU); `cargo test -p session
    input_guard`: 5 passed. wp42 (agent 0.0.19, patched QEMU): debug
    `--display-type` text arrived (QEMU device input is not "injected");
    guest `SendKeys` + `SendInput` into Notepad did not arrive, and
    `agent.log` said "dropped 22 injected key event(s) and 2 injected mouse
    event(s)"; the owner's real typing and clicks arrived in the desktop
    window (screendump) and in Zen per-app hosts (owner confirmed).
  - **Not verified:** Bluetooth Classic devices, a USB mouse on the live
    path, Karabiner/G HUB installed, a release bundle with the patched
    QEMU. Manual test script: real-input-only.md §10.
- **VM page tabs like FineWine ✅ checked in captured screenshots**
  (2026-12-14; owner: "make the tabs for the views in the VMs to be setup
  similar to that of the FineWine app" and "can the app's icon entries be
  smaller"; docs/05 "Programs view"):
  - **kit:** `Programs/VMPage.swift`: `VMPageTab` (programs, settings,
    info; symbols; only Programs searches), `VMPagePreferences` in
    `vms/<name>/page.json`, `VMChips.make` (state, Windows edition · build,
    agent, disk, graphics, quarantine, tools notice; guest text checked and
    capped at 64 characters), `ImageBuildSummary` (from `image-build.json`).
    Launch argument `--capture-window <png> [--capture-after s]`. 8 tests in
    `VMPageTests`.
  - **App:** one glass capsule of view tabs in the toolbar (selected tab
    tinted), then filter + "…" (filter only on Programs), then search
    (only on Programs). Header: the name, the chip row, Show Display / Start.
    The tools notice is a chip now (a click dismisses it). Settings is the
    settings form inline (Save/Revert); Info is a page. Programs load on any
    tab. Tiles: 48 pt icons (were 60), `.subheadline` names, columns 78–92 pt
    (7 per row where there were 6). FineWine was only looked at (layout and
    sizes: 64 pt artwork, 116–150 pt columns); no code copied.
  - **Screenshots:** this Mac grants no Screen Recording (`screencapture
    -l` fails), so the app now draws its own window (`--capture-window`).
    They were taken on a throwaway root with a firmware-only VM run from
    `build/release/Seemless.app`'s stack (not `build/prefix`, not the
    owner's app or VM) and `mock-agent` serving the real 47-program list,
    with cached real icons. Glass and the sidebar draw flat or black in
    these captures; layout, text and icons are true. Files: the shared
    notes folder `vm-page-tabs/` (before: the owner's screenshot; after:
    programs, settings, info).
  - **Checks:** `swift test --filter VMPageTests`: 8 passed;
    `scripts/check.sh`: "Test run with 416 tests in 87 suites passed …
    All checks passed." (one earlier run failed once in
    `exportedDisplayUsesTheIOSurface` with "swtpm failed to start"; it
    passed alone twice and in the full rerun).
- **Guest tools in the release; tools CD for VMs without an agent ✅**
  (2026-12-15; owner: "This tools disc should be in the Seemless VM software
  and mounted at first start + triggered to be installed."; docs/06
  "Installing tools without an agent", docs/03, docs/release.md).
  Uncommitted.
  - **Release bundles the guest tools:** `package-release.sh` builds them
    (`guest/tools/build.sh --out build/release/guest-tools`) into
    `Contents/Resources/guest-tools` (agent, `seemless-tools-setup.exe`,
    `install.cmd`, ISO without drivers). The audit fails without them, with
    drivers on the ISO, or with an `--msvc` agent. `agent_licenses.py` adds
    the 28 Rust crates, Rust std and LLVM-MinGW runtime to the notices
    (THIRD_PARTY shipped rows); `source-archive.sh` adds `cargo vendor` of
    the agent's crates.
  - **Every new VM gets drivers:** welcome flow and New VM sheet download
    first and keep Install/Create disabled; offline they say so with Try
    Again; `createAutomatic` waits and refuses to build without them;
    `image build` downloads first (`GuestDriverSetup.ensure`), `--no-drivers`
    opts out.
  - **VMs without an agent:** agent 0.0.18 adds crate `tools-setup`
    (`seemless-tools-setup.exe`). The app, 120 s after start with no agent
    answering, builds a tools CD (agent + downloaded drivers, cached in
    `<root>/cache/tools-media`), hot-plugs it plus an SLRUN drive with the
    setup exe; Windows' `\Seemless\Launcher` task runs it, which runs the CD's
    `install.cmd`. Once per tools version (`vms/<name>/tools-install.json`).
    By hand: VM page ▸ Actions ▸ Install Seemless Tools, `seemlessctl tools
    install --name <vm>`. `--open start:<vm>` launch argument for checks.
  - **Release signing label:** Apple Development identities print
    `kind=apple-development` (not Developer ID).
  - **Checked on the owner's 'Windows 11'** (default root, built by the
    earlier release with no agent or drivers; snapshot `pre-tools-install`
    first): installed the new release to /Applications, `--open start:Windows
    11`. The app downloaded both driver releases, no agent answered in 120 s,
    the CD went in at 03:16:18Z, and the agent said Hello at 03:16:27Z.
    tools-setup.log: pnputil added netkvm, viogpu3d, vioserial (installed on
    their devices), service created and RUNNING, `install.cmd` exit 0.
    `agent info`: agent 0.0.18, GPU "Red Hat VirtIO GPU 3D controller",
    drivers viogpu3d 100.6.101.58000, vioserial and NetKVM 100.103.104.30200;
    offline setup ended (network on). Both drives unplugged afterwards.
    `seemlessctl screenshot` shows the Windows desktop (1024x768, metal
    export); the app's windows were not checked by eye.

- **WP6.9 Track S: FineWine runner, Seemless side ✅** (2026-12-14; D18
  now Decided in full; note `docs/spikes/finewine-runner.md` §6; docs/06
  "Session agent: processes"). Uncommitted.
  - **Agent 0.0.17, `process.v1`** (Envelope 140–144): `LaunchProcess` by
    app key or guest path, unelevated with Explorer as parent, one job per
    launch, exit code, captured console output, `TerminateProcess`
    (graceful `WM_CLOSE`, forced after the grace). Found and fixed on the
    VM: the process object kept the elevated creator's DACL and High label
    (the user's `taskkill` got "Access is denied"); packaged apps activated
    from the elevated agent ran elevated; Notepad's activated process hands
    over and exits (packages are now followed by AppUserModelID).
  - **kit:** `GuestProcesses` (validation, ordered `GuestProcessFeed`),
    `SeemlessKit/FineWine/` (contract parser and outcomes, registration,
    broker, runner main), `seemlessctl agent launch`, `seemlessctl finewine
    install-runner|uninstall-runner|status|broker`; `seemless-finewine-runner`
    built into `Contents/Helpers` by `build-app.sh` and the release
    bundler.
  - **App:** runner broker from launch, `--runner-broker`, quiet Zen entry
    with retries, Zen kept open for runner launches, quit asks about
    FineWine programs, `run-file` through a launch drive without autorun,
    `tool settings` opens VM Settings, Settings ▸ General ▸ FineWine.
  - **Tests:** `FineWineRunnerContractTests` (data table in
    `Fixtures/finewine-runner-v1/`; SIGTERM 143, grace 137, SIGKILL →
    graceful terminate, `stop --force`), `FineWineRunnerTests`, a GuestLaunch
    test; Rust `process.rs` and router tests. `scripts/check.sh`: all checks
    passed (399 Swift tests).
  - **On 'Windows 11'** (real output):
    ```
    $ seemlessctl agent launch --root build/p2/root --name 'Windows 11' --path 'C:\Windows\System32\cmd.exe' --arg /c --arg 'exit 7'
    started launch 1 pid 7616 c:\windows\system32\cmd.exe (output captured)
    exit 7 (0x00000007) after 62 ms                        status=7
    (PowerShell, same route) parent: explorer.exe 5384
    integrity: Mandatory Label\Medium Mandatory Level Label S-1-16-8192
    admin token: False
    $ seemless-finewine-runner launch --prefix P --target 'Windows 11' --app-key 'Microsoft.WindowsNotepad_8wekyb3d8bbwe!App' --wait tree --result R --root …/build/p2/root   (VM stopped, Seemless not running)
    seemless: starting Seemless
    seemless: starting Windows 11
    seemless: waiting for Windows and the Seemless agent in Windows 11
    seemless: started microsoft.windowsnotepad_8wekyb3d8bbwe!app in 'Windows 11' (pid 5360)
    lsappinfo: 145) "notepad.exe" ASN:0x0-0x2de2de: (in front)
    kill -TERM <runner> → seemless: ending the program (signal 15) / seemless: terminated
    runner status=143 after 1 s; tasklist: No tasks are running which match the specified criteria.
    closing Notepad's window instead → seemless: exit 0 (0x00000000), status=0
    cmd.exe /c 'exit 7' through the runner → seemless: exit 7 (0x00000007), status=7, result exitCode 7
    ```
  - **Not verified:** anything by eye (Notepad's Mac window, the Settings
    toggle, the quit dialog); Notepad was closed from inside the guest
    (`CloseMainWindow`), not by a click; `run-file` and `tool settings` in
    a real VM; the joint check with FineWine's build. The runner host's
    log lines did not show in the unified log. Attaching to a VM whose app
    was killed did not enter Zen within 5 minutes (not investigated;
    follow-up).

- **Windows system sounds off by default ✅** (2026-12-14; owner request;
  agent 0.0.16; docs/06 "Windows system sounds"). The scheme, every event's
  `.Current`, beeps, toast sounds and the startup sound are off in the
  user's hive, `.DEFAULT`, the default profile and HKLM, re-applied at every
  start; program audio and volumes untouched. Per-VM setting "Windows
  system sounds" (VM Settings ▸ Sound, `vm set --system-sounds on|off`,
  works while running; `SetHostInfo.system_sounds` = 8) restores Windows'
  default scheme; the toast sound stays off while the VM's Mac
  notifications are on (`mute_toast_sounds` = 9; checked in the guest
  registry). The session agent syncs the session's beep switch
  (`SPI_SETBEEP`): without it `MessageBeep` stayed silent after "on".
  New installs: `registry/sounds.reg` in both Seemless recipes.
  Tests: 9 plan tests + router + session agent (Rust), AgentLink/config
  and recipe tests (Swift). Checked on 'Windows 11' with QMP `wavcapture`
  (**measured, not heard**): off → system events silent, an app's wav plays
  (5.0 s, same level as before); on → events and `MessageBeep` audible;
  cold boot → every hive "already set". 'Windows 11' left stopped with
  0.0.16 and sounds off. Not checked: the offline `sounds.reg` in a fresh
  `image build` (RecipeTests check its content only); UAC and a real error
  dialog were not triggered (the same `MessageBeep`/alias paths were).

- **Q7: Microsoft runtimes downloaded in the guest ✅** (2026-12-14; owner
  decision Q7; agent 0.0.14):
  - **What:** a service thread detects WebView2 Evergreen, VC++ 2015–2022
    ARM64 and x64 and the DirectX End-User Runtime at every start. Missing
    ones are downloaded 60 s later from Microsoft's URLs with Windows'
    `curl.exe` (HTTPS only; the final URL must be a Microsoft host) into a
    SYSTEM/Administrators-only folder. Each installer runs silently only if
    its Authenticode signature is `Valid` and `O=Microsoft Corporation`.
    Offline: retry after 2 min, doubling to 6 h; never blocks setup. The
    state goes to the host in `GuestInfo.runtimes` (`RuntimeStatus`,
    proto field 5). The host keeps only the four known names, caps the
    text (`AgentClient.sanitized`, Swift test) and `agent info` prints
    `runtime:` lines. Re-runnable: every service start, e.g. after
    `tools update`. Sans-IO `svc/src/runtimes.rs` (11 tests). Nothing of
    Microsoft's is shipped. Details: docs/06 "Runtimes".
  - **Checked:** 'Windows 11' (0.0.15, which includes this code) reports
    `webview2 installed 158.0.4370.61`, `vcredist-arm64/x64 installed
    14.44.35211.00`, `directx installed June 2010`. On wp42 (0.0.14), with
    the DirectX marker file renamed and the VC++ ARM64 key deleted:
    - link down: both `pending (download failed (curl 6); no network?
      retry in 2 min)`, and the agent kept answering;
    - link up: `dxwebsetup.exe` downloaded, its signature passed and it
      installed in 19 s → `directx installed June 2010` (DirectX's web
      installer works on ARM64);
    - VC++ ARM64: the installer ran (7 s) but the key did not come back,
      because the runtime itself was still installed. So it stays
      "installer finished but not detected" until its 3 retries run out.
      That is a test artefact, but detection trusts only that key; the
      service now logs each installer's exit code.
    wp42 was restored to its snapshot afterwards.
  - **Not checked:** a fresh install with a network at first boot (all
    VMs here already had the runtimes), and WebView2 or VC++ x64 actually
    downloading.

- **Windows notifications as Mac notifications ✅ (guest + kit + CLI checked
  live; app path built, not seen)** (2026-12-14; owner request; docs/05
  "Notifications", docs/06 "Session agent: notifications"; agent 0.0.15):
  - **Protocol:** capability `notifications.v1`; `WatchNotifications`,
    `NotificationList`, `Notification` (extended: id, app name, created,
    logo PNG, program key), `NotificationRemoved`, `ActivateNotification`,
    `DismissNotification` (Envelope 120–124). The service router passes
    them to and from the session agent.
  - **Guest:** WinRT `UserNotificationListener` on its own thread, read
    once a second while a host watches (`NotificationChanged` needs package
    identity). Text cleaned and capped, logos only as PNG ≤ 64 KiB, sender
    icon through `GetIcon`, program key from the process AUMID or a
    known-folder AUMID. Activate = remove the toast and bring the sender's
    window forward, else open its AUMID through Explorer; Windows has no
    API to run another app's toast action. Ids the host acted on stay
    hidden until Windows drops them. Sans-IO tests in
    `session/src/notifications.rs` (8) and `lib.rs`; router test.
  - **kit:** `GuestNotifications` validates everything (lengths, PNG:
    magic, IEND, one frame, ≤ 256 px, ≤ 64 KiB) and
    `GuestNotificationCenter` decides what is posted (one post per Windows
    id, toasts older than 60 s at first list not posted, 5 s duplicate
    window, rate limit burst 5 then 1 per 2 s, ≤ 64 live, withdraw on
    removal). `ZenAgentRelay` delivers a toast only to its program's host.
    `seemlessctl agent notifications [--follow s] [--activate id]
    [--dismiss id] [--icons dir]`; per VM `seemlessctl zen --notifications
    on|off` (`display.json`, default on). Tests: `GuestNotificationsTests`
    (7), `agentRelayDeliversNotificationsToTheirProgramsHostOnly`.
  - **App:** `UNUserNotificationCenter`, title = program name, subtitle =
    toast title, icon = the program's icon (GetIcon) or the toast's logo.
    With per-app hosts the program's host process posts it (own bundle id,
    own permission prompt); otherwise Seemless does. Click → Zen if needed,
    program forward, `ActivateNotification`; clearing it on the Mac
    dismisses it in Windows. VM ▸ Show Windows Notifications.
  - **Live on 'Windows 11' (`build/p2/root`, `build/prefix` QEMU):**
    `tools update` 0.0.13 → 0.0.15, `agent hello` lists
    `notifications.v1`. `agent notifications`: `access: allowed; 20
    notifications in 194 ms` (Defender, Activation, 18 AutoPlay). Toasts
    sent from PowerShell (`ToastNotificationManager`, PowerShell's AUMID)
    arrived during `--follow` within about a second:
    `post 76  1s ago  Windows PowerShell
    [{1AC14E77-…}\WindowsPowerShell\v1.0\powershell.exe]
    program=c:\windows\system32\windowspowershell\v1.0\powershell.exe` /
    `Build finished — Seemless toast test 2`; after the rebuild `post 79 …
    Backup done — Seemless toast test 3`. `--icons`: PowerShell and
    Settings icons, 64 px, correct; system senders answer "no shell item".
    `--activate 76`: `activated 76 in 131 ms`, toast gone, and a new
    PowerShell window opened (the first one runs inside Windows Terminal,
    so there was no `powershell.exe` window to raise). `--dismiss 79` then
    an immediate list: gone (before the hide-taken-ids fix it was still
    listed for one read). Agent still answering after about a dozen
    connections.
  - `scripts/check.sh` (2026-12-14, final tree, Xcode selected):
    `Test run with 377 tests in 80 suites passed`, Rust session 40 / svc 45
    passed, `All checks passed.`
  - **Not done / not verified:** the Mac side by eye: no banner, icon,
    permission prompt or click was seen (no screen access; the first post
    asks for permission, which needs the owner). The app was built
    (`scripts/build-app.sh`), not run against the VM. Toast actions run
    as "open the program" (above). When a program's host is not running,
    Seemless posts its toasts; a click on a banner whose host has since
    quit is expected to do nothing (docs/05 "Limits"), not tried.
  - **Found on the way:** `guest/tools/build-agent.sh` restages the agent but
    not the ISO, and `tools update` prints the staged version as "tools
    ISO" even when `seemless-tools.iso` is older (it then fails with "volume
    SEEMLESS_TOOLS holds tools 0.0.13"). Run `guest/tools/build.sh` before
    `tools update`. Earlier, the 0.0.13 agent on `build/prefix` QEMU went
    silent until a cold boot (the virtio-serial bug, `patches/qemu/0003`).

- **Present as a physical PC ✅** (2026-12-14; owner request; survey and
  results: docs/spikes/vm-identity.md):
  - **Always this Mac, no setting** (2026-12-19, owner: "It will ALWAYS be
    Mac hardware being reported, based on the mac hardware it is really
    running", "The user will not be able to override this"; D21). The
    switch, the Contoso profiles and every override (`--physical-pc`,
    `--identity-*`, the app's controls) are gone; VM Settings ▸ Hardware
    Identity and `vm show` only display. `HostHardware` reads the Mac at
    every start (sysctl/IORegistry): Apple Inc., marketing name, `hw.model`
    (version/SKU, ACPI table ID), board `target-type`, chip + top clock,
    system firmware as BIOS version, DRAM vendor/type, `APPLE SSD` + its
    firmware revision. Only the seed is per VM (serials/UUID; from the MAC
    for VMs without one); the Mac's serial, UUID, UDID and order number are
    never read. Another Mac = that Mac's identity at the next start (may ask
    for reactivation). Tests: `swift test --package-path kit --filter
    HardwareIdentityTests`; the docs/02 baseline snapshot now includes the
    identity. BIOS date = the running macOS build's date (`kern.version`).
    **Guest check on 'Windows 11'** (snapshot `pre-mac-identity` first; left
    on the Mac identity): `Win32_ComputerSystem` `Apple Inc.` / `MacBook Pro
    (14-inch, Nov 2023)` / `Mac15,3`, BIOS `Apple Inc.` `mBoot-20457.80.49.0.1`,
    board `J504`, CPU `Apple M3` (6 cores), memory `Micron LPDDR5 0`, disk
    `APPLE SSD` `591.40.3`, ACPI `APPLE `/`MAC153`, `HypervisorPresent`
    False, serials unchanged. Not changed: Windows' CPU clock (~1000 MHz,
    ignores SMBIOS), monitor "QEMU Monitor" (virtio-gpu EDID). Details:
    docs/spikes/vm-identity.md "Guest check (2026-12-19)".
  - **Setting (2026-12-14; removed 2026-12-19, see above):** per VM, off by default: VM Settings ▸ Hardware Identity,
    `seemlessctl vm set --physical-pc on|off` (`--identity-profile
    laptop|desktop`, `--identity-manufacturer`, `--identity-model`,
    `--identity-mac-oui`, `--identity-new-serials`). `VMConfig.hardwareIdentity`
    (`HardwareIdentity`): a fictional "Contoso" laptop/desktop; serials and
    UUID from a random per-VM seed (set by `VMManager.update` on first
    enable, kept when switched off). The description says it changes the
    reported identity, is not undetectable, that some software's terms forbid
    VMs, and that Windows may ask to reactivate.
  - **QEMU:** `-smbios type=1,2,4,17`, our own type 0 and type 3 structures
    via `-smbios file=` (QEMU hardcodes the BIOS "VM" bit and chassis
    "Other"), `virt,x-oem-id/x-oem-table-id`, `nvme,serial=` and, with
    **`patches/qemu/0004`** (nvme `model`/`firmware-rev` properties, hw/nvme
    only), the disk model. Kit asks the binary (`HostStack.qemuFeatures`,
    `-device nvme,help`), so a stack without 0004 still starts.
  - **Check tool:** `seemlessctl vm probe-identity --out x.txt` (boots a
    stopped VM, read-only PowerShell probe typed over QMP like `bench d3d12`,
    powers off, lists lines that name a VM).
  - **Guest check on wp42** (snapshot `pre-identity` first; restored
    after): Win32_ComputerSystem `QEMU`/`QEMU Virtual Machine` →
    `Contoso`/`Contoso Book 14`; BIOS `EFI Development Kit II / OVMF 0.0.0` →
    `Contoso 1.4.2`, VM bit cleared; chassis `{1}` → `{10}`; CPU `virt-10.0`
    → `Apple M3`; disk `QEMU NVMe Ctrl`/`seemless0` → `Contoso NVMe SSD`/seeded
    serial; ACPI `BOCHS`/`BXPC` → `CONTOS`/`CB14A1`. Lines naming a VM: 62 →
    31. **Still visible:** `HypervisorPresent = True` (fixed by 0005, below), virtio NIC and serial
    (Red Hat drivers), ACPI creator `BXPC` and `QEMU0002`, `EDK II` firmware
    vendor, USB descriptors, our agent service, computer name `SEEMLESS`.
    The first boot after the change spends a while setting up the "new"
    disk; Windows booted normally.
  - **Hypervisor flag** (follow-up, owner's Task Manager showed "Virtual
    machine: Yes"): Windows on arm64 takes it from the FADT's Hypervisor
    Vendor Identity, which QEMU hardcodes to `QEMU`. **`patches/qemu/0005`**
    (hw/arm/virt + hw/acpi, 27 lines) adds `virt,x-hypervisor-vendor-id=`;
    with the option on, kit leaves the field empty when the binary has it
    (`-machine virt,help`). On wp42 (identity on, private build
    `build/vmid/prefix`): `HypervisorPresent` True → **False**, systeminfo's
    "A hypervisor has been detected" → the Hyper-V requirements list; PSCI
    stays HVC; Windows boots normally. Task Manager not looked at by eye.
    wp42 restored to `pre-identity` afterwards. **`build/prefix` and the
    installed app do not have 0005 yet**: `scripts/build-deps.sh --force
    qemu` (when no VMs run) and a new app build pick it up; until then the
    option works as before, without hiding the flag. `scripts/check.sh` after
    this change: `All checks passed.` (Swift 416 tests in 87 suites).
  - Tests: `HardwareIdentityTests` (14). `build/prefix` already has 0004:
    another session's `build-deps.sh --force qemu` at 15:32 applied it
    with 0003.
  - `scripts/check.sh` (2026-12-14, `DEVELOPER_DIR` = Xcode 27.3 RC): `All
    checks passed.` (Swift 377 tests in 80 suites). The app builds
    (`scripts/build-app.sh`); the settings section was not visually checked.

- **Zen bench and drawing only changed windows ✅** (2026-12-14; owner
  decision 5; WP6.8 ask 8):
  - **Bench:** `seemlessctl bench zen` (kit `Bench/ZenBench.swift`, command
    `ZenBenchCommand.swift`; guest program `guest/tools/zenbench/`, GDI,
    built with LLVM-MinGW). Reports are `seemless.bench/1`, the same JSON
    as `bench d3d12` (`kind: "zen"`, `BenchReport.zen`); `bench compare`
    and `show` read them. The app records one sample per display frame
    with the typed launch argument `--zen-bench-out <dir>`, also passed to
    per-app hosts in `AppHostLaunch` (`ZenBenchRecorder`). Process CPU
    comes from `ps`, which also reads WindowServer. 15 kit tests (samples,
    scenarios, metrics, report round trip, `ps` parsing, process
    selection, launch arguments). Method: docs/testing/zen-bench.md.
  - **Fix:** `ZenSession.drawAll` sorts each window. A window whose crop
    didn't move gets a GPU compare pass (`ZenRenderer.compare`) against a
    private copy of what it last presented (`ZenCropView.shown`), and only
    the windows that differ draw. This covers tier 1 and tier 2 alike,
    with no QEMU or agent change.
  - **Numbers** (both builds, interleaved, 3 runs each, 'Windows 11', per-app
    hosts on): presents w1 60 → 24/s, w4l1 210 → 24/s. Seemless CPU w1
    6.6 → 6.5 %, w4l1 9.1 → 6.9 %. WindowServer w1 42 → 38 %, w4l1
    46 → 43 % (noisy: the idle floor is 22–32 %, and one run in each build
    read 54–56 %). Frame main-thread time and latency drop to about
    0.15 ms and about 1 ms: when every window presented on every frame,
    `nextDrawable` blocked about one refresh interval. The first single
    run pair showed WindowServer w1 +49 %; the repeats show it was noise.
    `bench compare` of the full pair exits 1 on per-draw GPU (the check's
    cost is spread over fewer draws) and on latency. Details:
    docs/testing/zen-bench.md "Results"; JSON in `docs/bench/2026-12-14-zen-*`.
  - **Found on the way:** with `build/prefix` QEMU before
    `patches/qemu/0003`, about three windows.v1 clients that come and go
    leave the agent silent until a cold boot (15 Hello-only clients fine,
    the 4th `agent windows` hangs). It's the same virtio-serial bug as the
    `tools update` hang. The bench uses one Zen session per run, so it
    works without 0003. `seemlessctl agent close --id N` was added to
    close guest windows.
  - **Not done:** nothing checked visually (no Screen Recording
    permission). Results only on battery.

- **`tools update` hang fixed ✅** (2026-12-14; QEMU bug, `patches/qemu/0003`;
  agent 0.0.14):
  - **Cause:** a guest write that races a host disconnect makes
    virtio-console throttle the port with the buffer half sent, and the
    close then *detached* that buffer (`discard_throttle_data()`) instead of
    returning it. vioserial's write IRP never completed: the service's
    writer thread waited forever (host `Hello`s still arrived, no reply
    left), and after a service restart the old file object stayed open, so
    the exclusive port said `Access is denied` until a VM reset. QEMU trace
    at the hang: `flush_buf port 1, in_len 22, out_len -1` →
    `throttle_port port 1, throttle 1` → `chr_event 4` → no guest output.
    Details: docs/06 "Tools update hang".
  - **Fixes:** `patches/qemu/0003-virtio-serial-give-back-throttled-buffer-on-close.patch`
    (push the buffer back as used, length 0; device reset keeps the
    detach). Host: `tools update` keeps the connection that got the `Ack`
    and waits until the old agent stops answering before it believes a
    Hello (`ToolsUpdateWatch`, 2 Swift tests). With `--force` it used to
    return on the old agent's Hello about 5 s in, while install.cmd was
    still running, and the next command connected into the restart. It
    also asks again after a fresh Hello (`peerRestarted`) during the
    request. Guest (transport): logs `port I/O still pending 10 s after
    cancel` instead of waiting silently.
  - **Before (wp42, `build/prefix` QEMU, old host):** two runs of
    `tools update --force` loops, both hung at cycle 3:
    `cycle 1 rc=0 7 s`, `cycle 2 rc=0 7 s`, `cycle 3 rc=1: agent did not
    answer Hello`. The guest log showed host `Hello`s every 20 s and no
    reply; `sc stop/start` gave `cannot open the host port: Access is
    denied. (os error 5)`; only `vm restart` helped.
  - **After (wp42, patched QEMU from a private prefix, new host, `agent
    info` every second in parallel):** 8 clean, then cycle 9 failed with
    "the guest agent restarted" (fixed by the retry above), then
    `all 30 clean` (5–7 s each) and, with the final 0.0.14 build,
    `all 10 clean`. The parallel loop: `agent info: 714 ok, 2 failed` (the
    2 inside restart windows). The trace logged `throttle 1` 24 times
    during those runs: each of those would have wedged the old QEMU.
  - `scripts/check.sh` (2026-12-14, after these changes): `All checks
    passed.` (Swift 356 tests in 78 suites).
  - **`build/prefix` rebuilt (15:32):** `scripts/build-deps.sh --force qemu`
    applied 0003 (and the VM-identity session's 0004) in a fresh build dir
    (the stale one is `build/src/qemu/build.stale-20261214`: its pyvenv
    pointed at a missing `python3.15`); the three deleted `pc-bios/*.img`
    were restored with `git checkout`. `scripts/smoke-qemu.sh`: exit 0,
    firmware to PXE. wp42 on `build/prefix`: `all 10 clean` forced
    updates, then the Zen bench repro (15 × `agent windows`, 2 s apart;
    it used to fail at the 4th): `agent windows: 15/15`, agent still
    answering. The app and release bundle pick it up from `build/prefix`.

- **Q12: agent built with LLVM-MinGW ✅** (2026-12-14; owner decision Q12,
  docs/10: no Microsoft CRT/SDK in published agents):
  - **Toolchain:** LLVM-MinGW 20261202 (tag commit `10242c0a`, asset
    `llvm-mingw-20261202-ucrt-macos-universal.tar.xz`, SHA-256 in
    `scripts/versions.lock` as an `#@asset` line). `scripts/bootstrap.sh
    --fetch-llvm-mingw` downloads it, checks the hash and unpacks it into
    `build/toolchains/` (owner approved the download and `rustup target add
    aarch64-pc-windows-gnullvm`). `scripts/lib/llvm-mingw.sh` finds it
    (`LLVM_MINGW_HOME` overrides). THIRD_PARTY.md: build-tool rows and an
    "In use" row for the runtime linked into the agent.
  - **Build:** `guest/tools/build-agent.sh` builds
    `aarch64-pc-windows-gnullvm` by default; `--msvc` keeps cargo-xwin as a
    local developer path (version rev ends `+msvc`). `.cargo/config.toml`
    sets `+crt-static` for gnullvm: without it the exe imports
    `libunwind.dll` (checked). The script now fails if an exe imports a DLL
    that is not Windows' own. Audit: no C dependencies, no `#[link]`; the
    `windows`/`windows-sys` crates link through raw-dylib, so every feature
    builds unchanged. Imports of the gnullvm exes: the MSVC build's system
    DLLs plus the UCRT API sets (`api-ms-win-crt-*`, part of Windows 10/11).
    Exes are ~30 % larger (svc 1.0 MB vs 0.83, session 1.48 MB vs 1.21).
  - **CI:** `check.sh` runs `cargo check --target aarch64-pc-windows-gnullvm`
    (falls back to msvc if only that target is installed); ci.yml adds the
    gnullvm target. `cargo check` does not link, so CI needs no LLVM-MinGW.
  - **Live checks** on 'Windows 11' (build/p2/root), agent 0.0.13
    `5361c7049c9d+dirty` built with gnullvm: `tools update --force` (7.6 s),
    `agent hello` (apps.v1, atlas.v1, core.v1, system.v1, windows.v1:
    the elevated session agent runs), `agent info`, `agent windows`,
    `agent programs` (47 of 47, `--icons` 47 saved, 0 failed), `agent atlas
    --seconds 30 --check-pixels` with `s5resize.exe`, A/B with the MSVC
    build of the same source after a fresh restart:
    gnullvm 1608 frames, A red 1601 / black 5, B blue 820 / mixed 779 /
    black 5; MSVC 1485 frames, A red 1479 / mixed 2, B blue 716 / mixed 764
    / black 3. No slot ever read as the other window's colour. B's "mixed"
    (one of five points black at the slot's right edge) shows in both
    builds, so it is the test layout, not the toolchain. The VM was left
    on the gnullvm build.
  - **Found:** `tools update` can hang with no Hello (gnullvm → MSVC here,
    MSVC → MSVC in the Programs view session); the install had worked and
    `vm restart` brought the agent back at once. Not toolchain-specific:
    a QEMU bug, fixed later ("`tools update` hang fixed").

- **Minimal VM page and program filters ✅ code, not visually checked**
  (2026-12-14; owner: "The main view of the VM needs to be cleaned up for
  a better, minimalist view. Also applications need to be able to be
  filtered." / "It looks crowded"; docs/05 "Programs view"):
  - **kit:** `Programs/ProgramFilters.swift`: `GuestProgram.kind` (app or
    system tool), `ProgramFilter` (Apps default, Desktop Apps, Store Apps,
    Recently Used, System Tools, All), `ProgramSort` (name, recent),
    `ProgramUsage` (host-side launches, ≤ 100), `ProgramPreferences` in
    `vms/<name>/programs.json`, `GuestPrograms.view` and `counts`. 6 tests
    on the real 47-program list of 'Windows 11': 26 system tools, 21 apps
    (15 Store, 6 desktop).
  - **App:** `VMDetailView` is a slim header (name, state dot, Start or
    Show Display) over the grid. Toolbar: `.searchable` search, filter
    menu with counts and sort, "…" menu (start options, Zen, display,
    pause, screenshot, power), Info popover (state, since, started by,
    quarantine, agent version, hardware/boot/media/snapshot/files),
    Settings. `ProgramsView`: no card, no chips, no refresh button (reloads
    when the VM runs and when Zen connects or leaves); 60 px icons without
    a plate, two-line `.subheadline` names, hover highlight only.
  - **Not verified:** no before/after screenshots: `screencapture -l`
    fails ("could not create image from window") and this Mac grants no
    Screen Recording or Accessibility to the session, so the layout, dark
    mode and hover were not seen. The app builds; the filter logic is
    tested in kit. The owner should look at the page once.
  - **Checks:** `scripts/build-app.sh` builds `build/app/Seemless.app`;
    `swift test --filter 'ProgramFilterTests|GuestProgramsTests'`:
    "Test run with 11 tests in 2 suites passed"; `scripts/check.sh`:
    "Test run with 352 tests in 76 suites passed … All checks passed."
- **Programs view ✅ installed Windows programs on the VM page, a click
  opens one as a Zen app** (2026-12-14; owner request: like FineWine's
  program grid; agent/tools 0.0.13; docs/05 "Programs view", docs/06
  "Session agent: programs"):
  - **Agent:** `session/src/programs.rs` (sans-IO filter/ids/launch checks,
    5 tests + 1 request test in `windows.rs`), `win_programs.rs` (the
    shell's Apps folder on an STA thread; launch through Explorer's
    `IShellDispatch2::ShellExecute`, unelevated although the session agent
    is elevated (D16), fallback `explorer.exe shell:AppsFolder\<id>`). The
    session agent claims `apps.v1`. `Launch` takes only ids from its latest
    `AppList`; paths are refused. No new proto messages (`ListApps`,
    `AppList`, `Launch` existed); comments updated, Swift regenerated.
  - **kit:** `GuestPrograms` (validation: ≤ 1000, names ≤ 256 bytes without
    control/bidi characters, keys ≤ 1024 bytes, one per key; search),
    `GuestProgramIconCache` (`<vm>/program-icons/`, PNGs checked by
    `AppHostIcon.decode` on write and read), `seemlessctl agent programs
    [--search] [--icons dir] [--launch key|name]`, launch argument
    `--open-program <name>`. 6 tests.
  - **App:** `ProgramsSection` on the VM page (grid of 72 pt rounded icons
    with names, search, chips for mode / counts / agent, placeholders for
    stopped, agent off, old tools, loading, errors). It uses Zen's agent
    connection when one holds the channel, else a short one; a click
    outside Zen launches, waits for the window, then enters Zen.
  - **Checks on 'Windows 11' (`build/p2/root`):**
    ```
    $ seemlessctl agent programs --root build/p2/root --name "Windows 11" --icons …/icons
    S c66942804269a448  Calculator  [Microsoft.WindowsCalculator_8wekyb3d8bbwe!App]
    - 7391101329fe0f11  Command Prompt  [{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\cmd.exe]
    - 4a8a257689c1b56f  File Explorer  [Microsoft.Windows.Explorer]
    S f2034575ceeb7285  Microsoft Store  [Microsoft.WindowsStore_8wekyb3d8bbwe!App]
    S bc87d1ecc9776ce1  Notepad  [Microsoft.WindowsNotepad_8wekyb3d8bbwe!App]
    S 2df21c44531460f8  Terminal  [Microsoft.WindowsTerminal_8wekyb3d8bbwe!App]
    … (47 lines)
    47 of 47 programs in 212 ms
    icons: 47 saved, 0 failed in 1,852 ms
    $ seemlessctl agent programs … --launch notepad
    launched Notepad (Microsoft.WindowsNotepad_8wekyb3d8bbwe!App) in 228 ms
    $ seemlessctl agent programs … --launch "File Explorer"
    launched File Explorer (Microsoft.Windows.Explorer) in 447 ms
    ```
    Icons looked at (contact sheet of Notepad, Explorer, Calculator,
    Terminal, cmd, Settings, Store): the real program icons. App:
    `open -n build/app/Seemless.app --args --root build/p2/root --open
    "select:Windows 11" --open-program Calculator` → Calculator started,
    the app entered Zen, `lsappinfo list` shows `calculatorapp.exe`,
    `notepad.exe` and `explorer.exe` as Seemless child apps.
    `scripts/check.sh`: `All checks passed.` (Swift 347 tests in 75 suites;
    Rust session 31.)
  - **Not verified:** the grid itself was not seen: no Screen Recording /
    Accessibility for this session (`screencapture -l` failed), so layout,
    icons in the tiles and a real mouse click are unchecked; the app's
    NSLog lines did not appear in `log show`. Which launch method the agent
    used (Shell vs Explorer fallback) and the launched programs' integrity
    level were not read from the guest log. A click while already in Zen
    (launch over Zen's connection) was not driven.
  - **`tools update` hang again:** 0.0.12 → 0.0.13 in place never got the
    new agent's Hello (180 s, then 10 min more); a `vm restart` (hard reset)
    brought up 0.0.13 at once. Same symptom as the 0.0.12 entry's
    "after `tools update`" hang. Cause found later: a QEMU bug, fixed by
    `patches/qemu/0003` ("`tools update` hang fixed").

- **D17 for the app shell and kit ✅ no environment switches** (2026-12-14;
  owner decision D17 in docs/01). No environment read is left in `app/`
  and no `SEEMLESS_*` read in `kit/Sources`; `scripts/check.sh` (and so CI)
  now fails if one comes back (step "no environment switches (D17)").
  - **Kit:** `HostStack`, `GuestTools`, `GuestDrivers`, `ImageAssets`
    `.locate(explicit:)` replace `SEEMLESS_PREFIX`, `_GUEST_TOOLS`,
    `_GUEST_DRIVERS`, `_IMAGE_ASSETS`.
  - **seemlessctl:** `--prefix <dir>` on every VM command and `stack`;
    `--image-assets <dir>` on `image build|payload` and `vm open`;
    `drivers status --guest-drivers <dir>`; `vm run --agent-link-skip
    all|time|hostinfo` (repeatable) replaces `SEEMLESS_AGENT_LINK_SKIP`.
    `tools --tools` already existed. (`SEEMLESS_TOOLS` was never a
    variable: it is the tools ISO's volume label, unchanged.)
  - **App settings** (`AppPreferences`, the app's user defaults, because
    one of them is the storage root): Settings ▸ General (storage folder,
    screenshot folder) and a "Locations and display" section in Settings ▸
    Developer (host stack, image assets, guest drivers folders, driver
    download URL, log display size requests). Replace `SEEMLESS_ROOT`,
    `_SCREENSHOT_DIR`, `_PREFIX`, `_IMAGE_ASSETS`, `_GUEST_DRIVERS`,
    `_DRIVERS_URL`, `_DISPLAY_LOG`. Folder changes apply at the next launch.
  - **Test hooks are typed launch arguments** the app parses
    (`AppLaunchArguments`): `--open welcome|welcome-setup|new-vm|
    new-vm-automatic|new-vm-about|select:<vm>|screenshot:<vm>|display:<vm>|
    zen:<vm>`, `--firstrun-iso/-profile/-go`, `--display-type/-resize/
    -fullscreen/-keys/-delay/-scale/-log`. Why not settings: they act once
    and must never be stored (a stored `--firstrun-go` would install Windows
    at every launch). Each setting above also has a launch override of the
    same name (`--root`, `--prefix`, …) for scripts; launch argument >
    setting > default (`AppLocations.resolve`). Unknown or invalid `--`
    arguments are ignored and logged; AppKit's `-Key value` pairs are
    skipped. `scripts/build-app.sh --open -- <args>` passes them.
  - **Tests:** `AppSettingsTests` (12: parsing, validation, AppKit
    arguments, preferences round trip, precedence), `ImageAssetsLocateTests`
    (1); the env-based locate tests now use `explicit:`.
  - **Docs:** CLAUDE.md, docs/testing/desktop-mode.md (old variable → new
    table), docs/release.md, docs/01 D17, 02, 06, 07 (new "App settings and
    launch arguments"), docs/testing/seamless.md recipes.
  - **Checked:** `scripts/check.sh` → "All checks passed." (kit: 328 tests
    in 72 suites); `seemlessctl stack --prefix build/prefix` and
    `--prefix /nonexistent` (reports missing files), `drivers status
    --guest-drivers build/guest-drivers`, `image payload --image-assets
    image`; the built app launched with `--root <scratch> --open
    new-vm-about --frobnicate --display-scale 9` logged both refused
    arguments and opened a 560×720 window (the New VM sheet's size).
  - **Not verified:** nothing seen on screen (this session has no Screen
    Recording or Accessibility permission): the General tab, the Developer
    section, and which sheet/panel the launch arguments opened.
    `--agent-link-skip`, `--open display:/zen:/screenshot:`, `--firstrun-*`
    and `--display-*` were not run against a VM.
  - **Left alone (owner's call):** the build scripts' signing inputs
    (`SEEMLESS_SIGN_IDENTITY`, `_SIGN_KEYCHAIN`, `_NOTARY_PROFILE`,
    `_CERT_KEYCHAIN`) are release-script variables, not app switches;
    `SEEMLESS_BLESS` (Rust proto test) and `SEEMLESS_AGENT_REV` (agent
    build) are in `guest/agent`.

- **D17 for Zen and per-app hosts ✅ no environment switches** (2026-12-14;
  owner decision D17 in docs/01). Every `SEEMLESS_ZEN_*` and
  `SEEMLESS_APPHOST_*` read is gone. Each one is now a setting:
  - **Per VM (`display.json`):** `zenAtlas` (new; VM ▸ Use Per-Window Capture
    in Zen, replaces `SEEMLESS_ZEN_ATLAS=0`) and `zenAppHosts` (the
    `SEEMLESS_ZEN_HOSTS` override is gone). Zen's scale now follows the VM's
    display scaling (`DisplayScaling.zenPointsPerPixel`): standard 1 pt per
    guest pixel, as before; Retina one backing pixel. That replaces
    `SEEMLESS_ZEN_SCALE`. `seemlessctl zen [--app-hosts] [--atlas]
    [--scaling]` sets them, even while the VM runs.
  - **App-wide (`<root>/developer.json`, kit `DeveloperSettings`):** Zen
    diagnostics (`ZenDiagnostics.stats`), mock-agent socket, WP5.3 test
    script, host minimise test. Set them in Seemless ▸ Settings ▸ Developer
    (new `Settings` scene, `AppSettingsView.swift`) or with `seemlessctl
    developer`. Bad values are ignored and listed (`problems`).
  - **Per-app hosts** get the stats flag and the minimise delay in
    `AppHostLaunch` (checked in `parse`). The broker no longer forwards any
    environment.
  - **Tests:** `DeveloperSettingsTests` (4), `DisplayPreferencesTests` +3
    (atlas default and decoding, scale, and a source scan that fails if a
    `"SEEMLESS_ZEN_`/`"SEEMLESS_APPHOST_` string comes back), `AppHostLaunch`
    +1. The old env-override test was removed.
  - **Docs:** CLAUDE.md Zen lines, docs/05 (DPI, Settings row, tier 1
    toggle, Mode row), docs/testing/seamless.md (an old-variable → setting
    table, and recipes rewritten).
  - **Not verified:** the Settings window and the new VM menu toggle were not
    seen on screen (no screenshot taken), and Zen was not run against a VM
    or the mock agent with the new settings. The app and kit build; the
    checks are unit tests and `seemlessctl` runs against a scratch root.
    `SEEMLESS_OPEN=zen:` and `SEEMLESS_ROOT` in the recipes became
    `--open zen:<vm>` and `--root` (app shell D17, same day).

- **Agent robustness ✅ guest never sleeps, elevated session agent**
  (2026-12-14; guest tools 0.0.12; owner decision D15, D16 in docs/01):
  - **Power (D15):** `svc/src/power.rs` (sans-IO plan + decisions, 5
    tests) and `svc/src/win/power.rs` (powrprof). At every service start:
    sleep, hibernate, hybrid sleep, unattended sleep, display off/dim,
    display off on the lock screen, disk off, PCIe ASPM, USB selective
    suspend → 0 on AC and DC; `powercfg /hibernate off`; the user's
    `ScreenSaveActive` = 0 before each agent start.
    `seemless-agent-svc power [apply]` prints them; `install.cmd` runs
    `power apply`; `image/winpe/firstboot.cmd` sets the same for new VMs
    (not run here: no image was built).
  - **Elevation (D16):** `svc/src/launch.rs` (sans-IO token choice and
    fallback, 5 tests); the supervisor launches the agent with the user's
    linked token. `HKLM\SOFTWARE\Seemless\Agent` `ElevateSession` = 0
    turns it off.
  - **What the "6.5 h idle" hang was:** not sleep. The guest offers only
    hibernate (`powercfg /a`), with a 0 timeout, and both agent processes
    logged and answered the host's `Hello` every 5 min for the whole 8.5 h
    night (guest logs, 05:48–14:25Z). The display went off after 5 min
    (VIDEOIDLE 300 s), which blanks the exported scanout: the black screen.
    The "after `tools update`" hang (01:36Z): the new service got
    `Access is denied` on the host port once and never logged again. Now
    the error repeats every minute, port reopen is logged, and the port is
    closed at stop. My first 0.0.12 build made that hang reproducible (its
    stop-closer held the handle); fixed before the checks below.
  - **Checks on "Windows 11" (`build/p2/root`, 2026-12-14):**
    - Power dump after a guest restart (`seemless-agent-svc power` in the
      guest):
      ```
      STANDBYIDLE          ac      0  dc      0  target 0  ok
      HIBERNATEIDLE        ac      0  dc      0  target 0  ok
      HYBRIDSLEEP          ac      0  dc      0  target 0  ok
      UNATTENDSLEEP        ac      0  dc      0  target 0  ok
      VIDEOIDLE            ac      0  dc      0  target 0  ok
      VIDEODIM             ac      0  dc      0  target 0  ok
      VIDEOCONLOCK         ac      0  dc      0  target 0  ok
      DISKIDLE             ac      0  dc      0  target 0  ok
      ASPM                 ac      0  dc      0  target 0  ok
      USBSELECTIVESUSPEND  ac      0  dc      0  target 0  ok
      hibernate: S4 true hiberfile false  sleep states: S1 false S2 false S3 false AoAc false
      HibernateEnabled    REG_DWORD    0x0
      ScreenSaveActive    REG_SZ    0
      ```
      (Before: VIDEOIDLE 300/180, STANDBYIDLE 900/600, DISKIDLE 1200/600.)
      S4 is what the platform could do; `hiberfile false` and
      `HibernateEnabled 0` mean hibernation is off.
    - Elevated programs: an elevated console ("Administrator: cmd.exe")
      979x512 → 700x420 and Notepad started from it (`win.ini - Notepad`)
      1088x2179 → 800x500 → 640x360 with `agent atlas --resize`. Control
      with `ElevateSession` = 0: `SetWindowRect failed: agent error
      internal: SetWindowPos failed` on the same window. Svc log:
      `session agent started (pid 4320, elevated)`; with the setting:
      `session agent unelevated: elevation turned off (ElevateSession = 0)`.
    - Normal windows with the elevated agent: `agent activate` 5/3/2
      (87/25/17 ms), `agent deactivate`, window feed and hit test fine.
    - Idle: after a guest restart into 0.0.12, `seemlessctl agent info`
      every 5 min with nothing else using the VM (Zen, hosts and the app
      closed): 10:12–11:02 local, 11 of 11 answered (`agent:
      seemless-agent-svc 0.0.12`). 50 min observed; the poll ran on to
      11:15, when the VM was handed to the Programs-view session, but its
      last two results were lost with this session's scratch folder. That
      covers the old display-off (5 min), sleep (15 min) and disk (20 min)
      timers, not the 6.5 h of the report; the night before (0.0.10, display
      turning off) already showed both processes answering for 8.5 h.
    - `scripts/check.sh` (2026-12-14, after all changes): `All checks passed.`
      Swift 301 tests in 67 suites; Rust svc 33 (power 5, launch 5 new),
      windows-model 26 + 8; Windows target check passes.
  - **Not verified:** Zen itself was not driven (no screen access: the
    resize used the same `SetWindowRect` Zen sends, through `seemlessctl`).
    A locked session was not tried (unlocking needs the password).
    Clipboard is not built yet, and input goes through QEMU's USB devices,
    so the elevated agent changes neither. `agent activate` on the
    console window answers "foreground but not yet active on its thread"
    (also unelevated; conhost owns that window), not looked into.
    firstboot.cmd's power block has not run in an image build.

- **Q13 ✅ Guest graphics driver downloaded on the user's Mac, not
  bundled** (2026-12-14, owner decision Q13, docs/10):
  - kit `GuestDriverRelease.pinned` = UTM's `viogpu3d-arm64x-signed.zip`
    v0.6 (2,784,710 bytes, SHA-256 `723131a1…`), same pin as
    `neptune-drivers` in `scripts/versions.lock` (a test checks they agree).
  - `GuestDriverInstaller`: resumable download (HTTP Range, partial file in
    `<root>/cache/guest-drivers`, up to 3 automatic resumes after a dropped
    link), size and SHA-256 checked before use, unpacked with `ditto`,
    only plain files accepted, `drivers/viogpu3d` moved to
    `<root>/guest-drivers/viogpu3d` with a `.release` record. Clear offline
    error (`GuestDriverDownloadError.offline`).
  - `GuestDrivers.locate(supportDirectory:)` looks there after
    `$SEEMLESS_GUEST_DRIVERS` and the bundle, before `build/guest-drivers`.
  - `seemlessctl drivers [status]`, `drivers fetch [--root] [--url]`.
  - App: the welcome flow starts the download once per launch, shows
    progress, the error and Try Again; Install waits for a running
    download; New VM offers "Download the Driver". `SEEMLESS_DRIVERS_URL`
    for local tests.
  - Release: `audit-bundle.sh` fails on any `.inf`/`.sys`/`.cat` or
    `Resources/guest-drivers`; `package-release.sh` removes that folder;
    docs/release.md, THIRD_PARTY.md (new "Downloaded by the app" table).
  - Tests: 13 in `GuestDriverDownloadTests` with a fixture HTTP server on
    127.0.0.1 (no real network). `check.sh`: "Test run with 301 tests in 67
    suites passed", "All checks passed."
  - Acceptance (docs/testing/desktop-mode.md): a clean root in the app
    copied outside the repo, served S2's copy of the zip locally:
    `installed v0.6 (sha256 723131a1…c75425f verified)`. Offline: the
    error, nothing installed. From GitHub (owner's OK): the app on a clean
    root, `installed v0.6 (sha256 723131a1…c75425f verified)` 0.7 s after
    the start; `seemlessctl drivers fetch` gave files identical to S2's.
    The screen was not visually checked (no screen permission in that
    session).
  - **NetKVM + vioserial (owner, 2026-12-14: "Download, like Q13"; the RPM
    over the ISO):** `GuestDriverRelease.virtioWin` = Fedora's virtio-win
    0.1.302-1 RPM (297,008,245 bytes, SHA-256 `2f58eea0…` taken from the
    download, Fedora's MD5 matched; `virtio-win` in versions.lock). Its
    files are hard links, so the whole `drivers/` tree is unpacked in
    scratch (`/usr/bin/tar`, ~840 MB, 10 s) and only
    `by-driver/{NetKVM,vioserial}/w11/ARM64` (no `.pdb`) plus the BSD-3
    licence are kept (11 MB). Catalogs Microsoft-signed. One record per
    release (`.release-virtio-win`). `GuestDriverRelease.all` downloads in
    order; the welcome flow has a second line ("Network and Seemless agent
    drivers") with its own progress/error; `drivers status` lists both;
    `drivers fetch --release`; `--virtio-drivers-url` / Settings ▸ Developer
    for local tests. A store holding only NetKVM/vioserial is still used.
    7 more tests (RPM-shaped cpio fixture with hard links); a local run on
    the real RPM and an app first run from a clean root in a bundle copy
    outside the repo installed both; offline gives the clear error.
    `check.sh`: "Test run with 352 tests in 76 suites passed", "All checks
    passed." From Fedora (owner's OK): the app's first run from a clean root
    in a bundle copy fetched both releases (virtio-win in 51 s), verified
    and installed them; folders identical to the local-copy install.

- **WP5.4 ◐ Tier 1: per-window pixels through the atlas: built and checked;
  one acceptance step needs the owner** (2026-12-13/14; guest tools 0.0.10;
  design D5 as revised by S5: **decided by this session,
  approved by the coordinator on the owner's delegation; the owner may
  overrule it**, docs/01):
  - **Guest (`capture` crate, new):**
    - `layout`: the allocator (stable slots, 32 px rounding, repack only
      when needed, `dropped`).
    - `model`: lease, readiness (all-transparent frames are not ready;
      repaint at 500 ms, restart at 2 s), `AtlasFrame` reporter. Sans-IO,
      tested on the Mac.
    - `win`: one "atlas" thread with WGC (borderless, no cursor), D3D11 and
      the click-through topmost overlay. Flip-sequential, each change
      copied into both buffers. `ES_DISPLAY_REQUIRED` while shown. The
      overlay follows the display size.
    - 0.0.10 (per-app hosts item 3, docs/05): before a present that moves,
      resizes or clears a listed window, the agent sends an `AtlasFrame`
      without it (`Reporter::before_present`, sans-IO test
      `moving_windows_are_withdrawn_before_the_present`). `shown: false`
      is now sent before the overlay goes (it came one frame late).
    - Session agent: `atlas.v1`, `SetAtlas` lease (6 s, renewed every 2 s;
      down on a new host `Hello` or `SetAtlas{false}`). Targets are the
      reported non-minimised windows. The agent's own windows are left out
      of the window list. The svc forwards `SetAtlas`.
    - Proto: `SetAtlas` (tag 57); `AtlasFrame` gains `dropped`,
      `atlas_size`, `shown` and is now a full layout.
  - **Host:**
    - kit `ZenAtlas` validates each frame whole and picks each window's
      source per draw: atlas slot, desktop crop (overlay down), or hold.
    - kit `ZenAtlasGrowth` makes the guest display taller (up to 4×, max
      8192) when windows are dropped.
    - `ZenSession` and `ZenBroker` hold the lease (`SEEMLESS_ZEN_ATLAS=0`
      turns it off) and release it before the desktop handover.
      `ZenCropView.cropProvider`.
    - `AtlasLayout` (relay) replays the newest frame.
    - `seemlessctl agent atlas [--seconds] [--check-pixels] [--resize
      ID:WxH@S]`. `--check-pixels` reads the exported display and names
      the colour at five points of every listed slot in every frame
      (`ZenAtlasProbe`).
    - `SEEMLESS_ZEN_STATS=1` logs each window's source and frames drawn.
    - `ZenGuestStack` and the covered-window freeze now apply to tier 2
      only. The raise/`Activate` before input stays (clicks land on
      whatever is on top in the guest).
  - **Acceptance** (VM "Windows 11", `build/p2/root`, agent 0.0.10;
    the agent was first installed with a throwaway SLRUN installer,
    `spikes/S5-atlas/src/bin/s5install.rs`, then `tools update`). Two
    overlapping guest windows repainting at 30 Hz (`s5windows.exe`, A red,
    B blue, both 886×593, B over A). Zen, default path, 2026-12-14:
    ```
    00:09:09.909 Zen Windows 11: atlas full (dropped [3]): asking for a taller display
    00:09:10.070 Zen Windows 11: guest display 1464x996 -> 1464x1992
    00:09:19.841 Zen Windows 11: window 2 "WP54 A": atlas slot 896x608+2+2, 473 frames drawn
    00:09:19.841 Zen Windows 11: window 3 "WP54 B": atlas slot 896x608+2+612, 486 frames drawn
    00:09:30.039 Zen Windows 11: window 2 "WP54 A": atlas slot 896x608+2+2, 1193 frames drawn
    00:09:30.039 Zen Windows 11: window 3 "WP54 B": atlas slot 896x608+2+612, 1206 frames drawn
    ```
    - About 72 frames/s per window, drawn from its own slot. Mac windows
      280,310 and 585,656 (886×593 pt) overlap like the guest's.
    - Scanout (`build/s5/WP54-final-scanout.png`): A and B whole in the
      atlas, counters moving.
    - The owner's photo of Zen showed A and B overlapping, both whole and
      live. B's white block is the test program's own "live" bar (30×40 px
      at the bottom edge, moving 7 px a frame). A has one too, under B.
    - `SEEMLESS_ZEN_HOSTS=1`: lease held, display grown to 1464×1992, one
      host process for `s5windows.exe` with two windows, atlas holds both
      (`WP54-final-hosts.png`).
    - Lease (2026-12-13): 9 s after the app was killed, the desktop was back.
    - Item 3 pixel check, 30 s with `s5resize.exe` (the windows grow and
      shrink every 1.5 s): `agent atlas --check-pixels`, 1670 frames:
      ```
      2 "WP54 A": red 1664, mixed 3
      1 "WP54 B": blue 1661, black 6
      ```
      Neither window ever read as the other's colour, including after a
      repack that moved B's slot (+2+612 → +2+717, withdrawal frame
      first). The black/mixed readings are the resized window's own
      surface: the test program doesn't erase its background, so a resized
      window is black until its next paint (about 2 frames). With the
      withdrawal switched off (throwaway build) the same run also showed no
      wrong colours (1539 frames). Slots only move when a window outgrows
      its slot, which this cycle does once, so the old risk wasn't
      reproduced; the fix is covered by the sans-IO test and the frame
      order in the logs.
  - **Not verified (owner):**
    - **The step "a Mac window between them" was not done.** This
      session has no Screen Recording/Accessibility permission. Driving
      TextEdit/System Events from the shell to stack a window was refused
      by the permission classifier. To check: enter Zen with
      `s5windows.exe`, click A, click a TextEdit window, click B. Both
      should keep moving.
    - Nothing on the Mac screen was seen by this session; the Mac side is
      inferred from the stats log and window list.
    - In host mode the host's own per-window source was not seen (its log
      is not reachable).
  - **Checks (2026-12-14):** Swift 260 tests pass. Rust 99 pass (capture
    11, session 19, windows-model 26 …). Windows target check, proto check,
    app bundle and plutil pass. `scripts/check.sh` itself stops at
    `gen_notices`: the THIRD_PARTY.md row "3Shain/dxmt (upstream)",
    added by WP7.10a, has 5 cells where 6 are expected. Not this WP's row;
    left for that session. (Fixed 2026-12-14 by the coordinator; check.sh
    passes, see the Log.)
  - **Found and fixed on the VM:** a constantly repainting window dropped
    out of every other `AtlasFrame`; it is now listed while both buffers
    hold it at its slot and size.
  - **Open:**
    - Item 8 (draw only windows that changed): a performance change,
      waits for `seemlessctl bench`. No bench covers it (only `bench d3d12`
      exists), so there are no before/after numbers; per-copy cost is S5's (~0.4 ms GPU per window).
    - Each Zen start asks for the base display size first, then grows
      again: one resize too many.
    - Display frames and `AtlasFrame`s are not matched by serial (QEMU's
      frames carry none). Withdrawal-before-present covers moves; a
      window's first appearance can still be sampled one frame late.
    - The guest pointer can show inside atlas slots when it sits over the
      overlay (not seen in these runs).
    - ~~Elevated guest windows~~: fixed by the elevated agent (0.0.12,
      top entry).
    - Once, after `tools update`, the service stopped answering until the
      VM was reset: the host port stayed "Access is denied"; 0.0.12 logs
      it every minute and closes the port at stop (top entry).
    - Zen took ~45 s from app launch to its first window once (2026-12-14),
      ~12 s other times; not looked into.

- **WP5.3 ✅ Zen input model** (2026-12-13; guest tools 0.0.8):
  - **Guest:** the session agent answers `Activate` (`SetForegroundWindow`;
    if refused, an empty `SendInput` first; then `AttachThreadInput`). It
    waits until the window is active on its own thread and on top of the
    z-order, then for one DWM frame (`DwmFlush`), then answers `Activated`.
    `Deactivate` parks the foreground on a hidden agent window.
    The agent also sends `ForegroundChanged` and a new `CursorShape` (tag 56,
    `GetCursorInfo` every 16 ms against the `IDC_*` handles). Method and
    wp42 findings: docs/06 "Session agent: focus and pointer shape".
  - **Host:** a press or key-down waits in the input queue for its window
    to be the guest foreground window (`ZenFocus`, 500 ms). A refused or
    late activation drops the press and its release. On Mac focus loss the
    host releases held keys and buttons and sends `Deactivate`. Modifiers
    are synced when a window becomes key and at each click. The Mac shows
    the native cursor for the guest's shape. `seemlessctl agent activate
    --id N`, `agent deactivate`; `agent windows --follow` prints foreground
    and cursor changes.
  - **Acceptance (docs/testing/seamless.md round 4):** test script with
    Notepad under Explorer on wp42, twice (runs 6 and 7). Every step
    passed: no click-through, no wrong-window click, Explorer's View menu
    opened, typing landed in Notepad. Run 6:
    ```
    19:46:47.830 mouse-down at guest (305, 300) on window 1: passThrough (no hover hit test yet)
    19:46:47.867 Activate 1 → activated
    19:46:53.416 mouse-down at guest (540, 114) on window 2: passThrough (no hover hit test yet)
    19:46:53.457 Activate 2 → activated
    19:46:58.703 mouse-down at guest (305, 300) on window 1: passThrough (no hover hit test yet)
    19:46:58.736 Activate 1 → activated
    19:47:04.119 script done
    ```
    Activate-then-click repro without the app (alternating Notepad/Explorer):
    - before `DwmFlush`: 3 of 8 clicks landed in Explorer;
    - with it: 0 of 10 (`activated 1 in 37 ms`, … 30–48 ms).
  - **Checks:**
    - `cargo test -p session`: 18 passed.
    - Windows `cargo check` for session and svc: clean.
    - `swift test --package-path kit`: `Test run with 252 tests in 56 suites passed`.
    - `scripts/check.sh`: `All checks passed.`
  - **Not verified:**
    - The Mac side with real clicks and pixels: the script sends synthetic
      `NSEvent`s, and Claude read guest screenshots only (no Screen
      Recording here).
    - NSCursor changes were not seen.
    - A refused activation never happened on wp42 (unit tests only).
    - Per-app hosts (WP6.8) relay `Activate`, but the script hook
      (`SEEMLESS_ZEN_SCRIPT`) exists only on the single-process path
      (`SEEMLESS_ZEN_HOSTS=0`).
  - **Known limits / follow-ups:**
    - The Windows cursor is not blanked (`SetSystemCursor`, docs/05
      "Pointer"): without the 3D driver it can still show inside crops.
    - Cmd is still sent as the Windows key (docs/07 Cmd→Ctrl).
    - **Tools update bug (svc, pre-existing):** after `tools update --force`
      on wp42, the old `seemless-agent-svc.exe` lingered and held the host
      port. The new instance logged `cannot open the host port: Access is
      denied. (os error 5) (retrying)` and never served the host. A service
      restart didn't help; a guest reboot did. The 0.0.7 → 0.0.8 update
      afterwards was clean. (Cause: a QEMU bug, fixed 2026-12-14 by
      `patches/qemu/0003`; "`tools update` hang fixed".)
- **S5 ✅ atlas feasibility, with a changed design** (2026-12-13;
  `docs/spikes/S5-atlas.md`, code `spikes/S5-atlas/`, D5 now Decided):
  - VM "Windows 11" (`build/p2/root`, viogpu3d v0.6). WGC works on the
    Triton driver: frames for windows fully covered on the guest desktop,
    `RequestAccessAsync(Borderless)` = Allowed, `IsBorderRequired = false`
    honoured, no prompt, no border (from the user session, not yet from
    the service-spawned agent).
  - **No second scanout:** viogpu3d is single-head (`MAX_CHILDREN 1`) and
    applies the last enabled head's size to its one output. Asking for
    scanout 1 at 1920x1080 resized scanout 0 instead
    (`display info`: `scanout 0: 1920x1080 generation 2`, `scanout 1:
    640x480 generation 1, 2d`). **Never send `SET_SIZE` to head 1 with this
    driver**: head 0 requests are then ignored until the VM restarts.
  - **Instead:** the atlas is a full-screen topmost click-through overlay
    window on scanout 0. Screenshot of scanout 0 (1920x1080 and 3840x2160):
    test windows A and B, Notepad and Explorer each complete in its own
    slot while overlapping on the desktop; B live. Log excerpt (v5, 1080p):
    `t=46s presents/s 74.4 | A frames/s 0.2 … | B frames/s 20.9 bb-copies/s
    41.7 1386x553 …`, `gpu frame->latest B 766458 px: 137 samples, median
    0.392 ms`, `Present(1) cpu: median 13.05 ms`. `WindowFromPoint` never
    hit the overlay.
  - No alpha through the scanout (WGC frames have corner alpha; DWM
    composes the overlay opaque). Guest display sizes up to 8192x8192
    accepted. The guest display sleeps after ~10–15 min idle (black
    scanout): the agent must hold `ES_DISPLAY_REQUIRED`.
  - Not visually verified by a person: Claude read the screenshots.
  - Side effect left on the VM: none persistent (head 1 enabled until the
    VM restarts; the VM was shut down after the spike).
- **WP6.8b ✅ Program icons and Store-app names** (2026-12-14, agent
  0.0.11, for per-app hosts to "work as expected"):
  - **Agent `GetIcon`** (`crates/session`): `Windows::request` answers for
    `icon_id`s the tracker reported, sizes 32/64/256 (512: `UNSUPPORTED`
    until the bulk channel; other sizes and unknown ids: `INVALID`), PNGs
    over 512 KiB are refused, the last 32 are cached (`icon::IconCache`).
    Win32 (`win_icon.rs`, `windows` crate like `capture`): on its own STA
    thread, 3 s at most, `SHCreateItemFromParsingName` →
    `IShellItemImageFactory::GetImage(SIIGBF_ICONONLY)` → `GetDIBits`,
    centred in a transparent square. For a packaged app the agent first asks
    `shell:AppsFolder\<AUMID>` (`GetApplicationUserModelId` on its process,
    remembered per image): `CalculatorApp.exe` itself has only the generic
    app icon. `icon.rs` (tested on the Mac): un-premultiplies the shell's
    BGRA and writes an RGBA PNG with stored deflate (~257 KiB at 256 px).
  - **Store-app names:** `ApplicationFrameWindow`s belong to
    `ApplicationFrameHost.exe`, which hosts every Store app, so they would
    all have been one program. `windows::attribute_frames` reports the
    hosted app's image (child `CoreWindow`, else what the frame had, else a
    top-level `CoreWindow` with the same title; `pid` unchanged), so
    Calculator is `calculatorapp.exe`. AUMIDs are still not read as keys;
    an AUMID key would now give `WindowsCalculator` (package name without
    publisher) on the Mac.
  - **Host side:** the broker fetches a program's icon before its first
    launch (`prefetchIcon`, 4 s at most) into the bundle's icon cache, so
    the bundle and its first Dock tile are right; `AppHostIcon.save`
    (decode-check + `.icns`) is shared with the host, which still refreshes
    it at launch. `ensure` touches a changed bundle so LaunchServices
    re-reads its icon.
  - **CLI:** `seemlessctl agent icon --id N [--size 256] [--out x.png]`.
  - **Tests:** session crate 4 new (icon PNG round trip with CRCs and
    Adler-32, un-premultiply, cache, `GetIcon` replies, frame attribution
    from `settings-uwp.json`); kit `AppHostTests` 23 (names for AUMID and
    Store keys; a PNG from the agent's own encoder decodes in ImageIO and
    becomes an `.icns`).
  - **Acceptance** (docs/testing/seamless.md "Icons and names"): 'Windows
    11', agent 0.0.11 via `tools update`. Notepad, Explorer, Calculator and
    Terminal became four hosts (`lsappinfo`: `"notepad.exe"`,
    `"explorer.exe"`, `"calculatorapp.exe"`, `"windowsterminal.exe"`), and
    every running program's bundle icon is its real icon (rendered and
    looked at). The Dock itself was not seen (no Screen Recording).
    `codesign --verify` says "No such process" in place for two bundles;
    copies of them verify as valid (left as is).
  - **Shared checkout:** the 0.0.11 build includes the other session's
    unwired `svc` modules (`launch.rs`, `power.rs`) and its `install.cmd`
    line (copies `rules.toml` if present). Agent version: 0.0.11 here,
    0.0.12 is theirs.
- **WP6.8 ◐ Per-app host processes** (2026-12-13, owner requirement: each
  Windows program in Zen is its own Mac app, in Cmd-Tab under its .exe name,
  with its own Dock tile and icon, minimisable like a Mac app):
  - **Design** in docs/05 "Per-app host processes" and D14. One
    `SeemlessAppHost` process per (VM, `app_key`), from a generated bundle
    `<root>/app-hosts/<vm>/<key hash>/<name>.exe.app`. Its `CFBundleName`
    is the exe name. The executable is an APFS clone of Seemless's own;
    the binary starts in host mode when its bundle has the `SeemlessAppHost`
    key. The bundle is ad-hoc signed and launched with LaunchServices. Each host runs the unchanged
    `ZenSession` (`Options.showOnly`) with its own `DisplayClient` for
    frames. The agent and QMP input go through per-host Unix-socket relays
    in the main app (`ZenAgentRelay`, `ZenQMPRelay`). These speak the agent
    protocol and a QMP subset and are checked by `ZenHostPolicy` (own windows only;
    `input-send-event` only). The main app's `ZenBroker` launches and quits
    hosts (`AppHostPlan`: quit 2 s after a program's last window, relaunch
    a crashed host after 1 s, at most 3 a minute), asks for the display
    size and hands over to the desktop. Hosts quit when the relay closes
    (agent lost, VM stopped, Exit Zen) or the main app goes away.
  - **Protocol:** `IconImage { icon_id, size, png }` (envelope 82), the
    inline reply to `GetIcon` ≤ 256 px; the svc router passes it. A host
    checks it with `AppHostIcon` (PNG, ≤ 512 KiB, ≤ 1024 px) and saves an
    `.icns` beside its bundle. A placeholder tile is used until then.
  - **Tier 1 needs** (written for WP5.4): docs/05 "What per-app hosts
    need from tier 1", with WP5.4's "As built" answers. Each `AtlasFrame`
    is a full layout. The relay's `AtlasLayout` replays the newest one to a
    late host after the window snapshot. Hosts apply frames but never hold
    the atlas lease (`SetAtlas`, the main app's job). Still open: ask 3
    (pixels when a window's spot moves) and ask 8 (draw only what changed);
    both since done (WP5.4 agent 0.0.10; Zen bench entry above).
  - **Default since 2026-12-14** (owner: "This should be default
    behavior"); per VM it can be turned off in the VM menu ▸ "Show Programs as Separate Mac Apps"
    (`DisplayPreferences.zenAppHosts` in `display.json`, on when missing, read when Zen starts; kit tests in
    `DisplayPreferencesTests`; menu not visually checked). `SEEMLESS_ZEN_HOSTS=1`/`0`
    overrides it (coordinator, 2026-12-13: WP5.3 tests plain single-process Zen, still the default). `SEEMLESS_APPHOST_MINIMIZE_TEST=<s>` is a developer switch.
    Deleting a VM deletes its `app-hosts/<vm>/`.
  - **Code:** `kit/Sources/SeemlessKit/AppHost/{AppHost,ZenRelay}.swift`
    (20 tests in `AppHostTests`, including relays over real sockets with
    `MockAgent` and `FakeQMPServer`), `app/Seemless/Zen/ZenBroker.swift`,
    `app/Seemless/AppHost/AppHostMain.swift`, small additions to
    `ZenSession`, `AppModel`, `SeemlessApp` (`@main` → `SeemlessMain`).
  - **Checked** on a throwaway firmware VM with a two-program mock agent
    (docs/testing/seamless.md "Per-app hosts"). `lsappinfo` showed
    `"notepad.exe"` and `"explorer.exe"` as separate `type="Foreground"`
    apps with their own bundle ids. Each owned its own window. Mac-side
    Dock minimise and restore sent `WindowCommand` minimise/restore, and a
    guest-side minimise and restore of Explorer moved only Explorer's
    window to and from the Dock. Open, close, host crash, main app killed,
    agent lost and VM stopped all behaved as designed.
    `swift test` (kit): 252 tests pass. Rust workspace tests pass.
    `gen-proto --check` is clean.
  - **Real Windows VM** (2026-12-14, 'Windows 11', agent 0.0.10, after
    WP5.4; docs/testing/seamless.md "Per-app hosts on a real VM"): with
    `SEEMLESS_ZEN_HOSTS=1`, Notepad (7 windows) and Explorer got two hosts
    within 8 s, `"notepad.exe"` and `"explorer.exe"`, both
    `type="Foreground"` with their own bundle ids, each owning only its own
    windows. Mac-side Dock minimise and restore worked for both. Win+Down in
    the guest sent only Explorer's Mac window to the Dock, and Alt+Tab
    brought it back. Alt+F4 on Explorer quit its host about 3 s later while
    Notepad's stayed. Quitting Seemless took both hosts down. The default
    path on the same VM: all 8 Zen windows in the Seemless process, no
    hosts.
  - **Agent went silent** on that VM after about 6.5 h idle (07:19, no
    Hello answer, screen black). Windows still shut down cleanly on
    request; after a reboot the agent answered again. Cause not looked at
    (agent or session side, not WP6.8).
  - **Edits in files owned by other work** (the freeze was lifted after
    WP5.4; all additive, defaults keep the old behaviour):
    - `app/Seemless/Zen/ZenSession.swift`: `ZenSession.Options` (`showOnly`,
      `qmpSocket`, `drivesDisplaySize`, `activateOnFirstWindow`, `handsOver`),
      `start(…, options:)`. Also a `showOnly` filter at the top of `show(_:)`,
      `options.handsOver` in `scheduleLastWindowCheck`,
      `options.drivesDisplaySize` in `requestDisplaySize`, and
      `agentRequest(_:)` and `zenWindows`.
    - `app/Seemless/Zen/ZenBroker.swift` (new).
    - `app/Seemless/AppModel.swift`: `zenBrokers`, `isInZen` covers both,
      the `SEEMLESS_ZEN_HOSTS == "1"` branch in `enterZen`, `exitZen`, the
      return-watcher guard, and `showDisplay(…, endedBroker:)`.
    - `app/Seemless/SeemlessApp.swift`: `@main` moved to `SeemlessMain`.
    - `proto/seemless.proto`: `IconImage icon_image = 82` and the
      `IconImage` message (regenerated Swift output).
    - `guest/agent/crates/svc/src/router.rs`: `is_session_reply` allows
      `Body::IconImage`.
    - `kit/Sources/SeemlessKit/VMManager.swift`: `delete` removes
      `app-hosts/<vm>/`.
  - **Not done / not verified:** icons and Store-app names are WP6.8b
    (below). Nobody has
    looked at Cmd-Tab or the Dock (no Screen Recording here): the evidence is
    `type="Foreground"`. Clicks and typing through a host's QMP relay
    were not tried on a real guest (synthetic CGEvents need a permission
    this Mac lacks; the relay is tested over sockets only); hosts are the
    default anyway (owner, 2026-12-14), so the owner's hands-on use is that
    check. Not tried either: the
    frontmost app after launch, a Dock-tile click with all windows
    minimised, host menus, or Quit from a host. Focus moves between hosts depend on macOS
    cooperative activation and WP5.3's `Activate`; they are untested. Tier 2
    limit: a host's guest stack sees other hosts' raises only through
    `ForegroundChanged`.
- **WP5.2 ✅ Zen on the real window feed** (2026-12-13, P4 started):
  - **Guest (agent 0.0.6):** the session agent claims `windows.v1`
    (`crates/session/src/windows.rs`, sans-IO; `win.rs`, Win32). After the
    host's Hello it sends a `WindowSnapshot`, then
    `WindowAdded/Updated/Removed` and `FullscreenState` from WP5.1's
    `Tracker`. WinEvents (out-of-context hook, top-level windows only) mark
    the list dirty, it is re-read at most once per 16 ms, and every 1 s
    anyway. The agent is per-monitor DPI aware (physical pixels).
  - **Host requests:** `SetWindowRect` (visible frame → `SetWindowPos`'s
    outer rect), `WindowCommand` (`WM_SYSCOMMAND` `SC_*`), `HitTest` and
    `PointerFocus` (raise without activating). Only ids the agent reports
    are accepted; sizes 1–16384, rects must touch the display, hit-test
    points must be on it.
  - **Hit tests walk child windows:** Explorer's (and WinUI apps') caption
    is a child window. The top-level window answers `HTCLIENT` there, so
    the agent asks the deepest child under the point first and walks up
    past `HTTRANSPARENT` or hung windows, as Windows does
    (`resolve_hit_test`). Found on wp42: with 0.0.5, every title-bar drag
    went to Windows.
  - **CLI:** `seemlessctl agent windows [--follow s]` prints the live
    list (`*` = shown by Zen), `agent hittest --id N x y` one hit test.
    Zen logs each hit-test answer and mouse-down decision under
    `SEEMLESS_ZEN_STATS=1`. `rules.toml` beside the agent overrides the
    built-in rules (install.cmd copies it).
  - **Verified on wp42** (no 3D driver, 800×600), tools updated in place
    0.0.4 → 0.0.5 → 0.0.6:
    - `agent windows`: `* 3 normal normal 590x388+109+104 notepad.exe
      "Untitled - Notepad"`, `* 4 normal maximized 800x552+0+0 explorer.exe
      "Home - File Explorer"`; Ctrl+O in Notepad →
      `+ * 5 dialog normal 611x473+117+38 owner=3 notepad.exe "Open"`,
      matching the guest screenshot.
    - Zen (`SEEMLESS_OPEN=zen:wp42`): three Mac windows of 800×552,
      590×388 and 611×473 at one common offset; no window for the desktop
      or taskbar (CGWindowList). The owner saw them and used them.
    - `agent hittest` on Explorer: empty tab strip 2, tabs and content 1,
      minimise 8, left edge 10, top edge 12.
    - Owner: title-bar drags move only the Mac window (Zen log:
      `caption (hover answer)` for each).
    - Edge resize: every `SetWindowRect` was applied, about 30 ms per step,
      none refused (Microsoft Store, 48 requests). Owner found three faults,
      fixed in the app and not yet retried by the owner:
      1. A Zen window could not grow past the guest's 800×600. Zen now asks
         the guest for a display the size of the Mac's usable area plus the
         taskbar (`ZenGeometry.guestDisplaySize`; 1464×996 on this Mac), so
         the guest work area covers the Mac screen. Only viogpu3d follows
         the request: wp42 (basic display driver) stays 800×600, confirmed
         with `seemlessctl display size` (`scanout is still 800x600`).
      2. The Mac window could shrink below the app's minimum (Store: 502 px
         wide, cropped to 417 until release). Zen learns the minimum from a
         larger answer (`ZenMinimumSize`) and stops the Mac window there.
      3. The not-yet-filled edge flashed light grey against dark apps; it
         now follows the appearance.
  - **Zen stays on** (owner, 2026-12-13): after the handover to the
    desktop, a program opening there brings Zen back (`ZenReturnWatcher`,
    `ZenReturnWatch`, 500 ms). Entering Zen with no program open shows the
    desktop and waits. Closing the focused program focuses the next open
    Zen window. Exit Zen, Show Display or closing the desktop window turn
    it off. wp42 (window list, front to back): Zen `790x547` Notepad →
    Alt+F4 → desktop `800x632` → Win+R `notepad` → Zen again, Notepad in
    front, log `a program opened on the desktop: back to Zen`. The Run
    dialog itself counts as a program window, so Zen returned as it opened.
  - **Overlapping programs** (owner, 2026-12-13: clicking Notepad and
    Explorer "duplicated the view" of the other). Tier 2 crops one guest
    screen; on wp42 both programs sit at about 0,0 of 800x600, so the
    back one's crop showed the front one and clicks reached the front one.
    Now a Mac click or focus first raises that window in the guest
    (`PointerFocus`, awaited in the input queue before the click), and a
    window covered in the guest keeps its last picture (`ZenGuestStack`,
    front-first from the snapshot, new windows and host raises). Owner
    retried: "not working well at all". Log: a click on Notepad at guest
    (83,494) still landed in Explorer (Explorer switched to "Network"), so
    `SetWindowPos(HWND_TOP, SWP_NOACTIVATE)` from the agent did not bring
    Notepad above the active window. Left in place as a partial step (fixed by WP5.3's `Activate`, see above);
    the fixes are WP5.3 (activation) and tier 1 (S5 → WP5.4). Guest-side reorders (Alt+Tab inside Windows) are
    not seen: the agent sends no z-order. Real fix: tier 1 atlas (WP5.4).
  - Also checked on wp42: two programs (Notepad, Explorer) as two Mac
    windows; Win+Down minimised both to the Dock with no desktop handover
    (minimised programs count as open); restoring brought both back.
  - **Not visually verified by this session** (no Screen Recording
    permission here): the Mac windows' pixels; the owner looked instead.
  - **Known limits:**
    - The handover to the desktop waits 1 s with no program window
      (owner, 2026-12-13; was 300 ms, and Run → Notepad flipped Zen to the
      desktop and back). A program that takes longer than 1 s between
      windows still flips.
    - Growing Zen windows past the guest's starting size needs viogpu3d
      (app-installed VMs have it; wp42 doesn't).
    - A press-and-drag faster than the hover hit test is passed to Windows
      (host: no answer near the point yet), so Windows moves the window.
    - Without the 3D driver the Windows pointer is drawn into the
      framebuffer and can appear inside crops.
    - A guest window Windows moves under the taskbar shows the taskbar in
      its crop (tier 2); the host doesn't know the guest work area from the
      agent yet.
    - Z-order changes are not sent (no message for it); `ForegroundChanged`
      and `Activate/Deactivate` came in WP5.3. AppUserModelID is not read (app
      keys are executable paths). The window dumps in
      `windows-model/tests/data` are still hand-written.
    - While Zen holds the VM's agent channel, `AgentLink`'s theme and clock
      syncs fail quietly (one client at a time).
- **WP2.7 ✅ WacOS desktop, experimental** (2026-11-24, owner request;
  docs/03 "Optional: WacOS"): a VM setup option that replaces the taskbar
  and Start menu with WacOS (github.com/renzyxx/WacOS).
  - Where: New VM sheet ▸ Desktop (automatic installs; separate licence
    tick), `image build --wacos --accept-wacos-license`. Zen is off for
    these VMs (WP5.8 later). Not offered when quarantined without network.
  - Seemless ships no WacOS file (its licence forbids redistribution):
    Windows downloads the pinned official release (build-46, SHA-256
    checked) at the first sign-in with the network on and runs WacOS's own
    silent installer, per user, not elevated.
  - Verified on VM `wacos-test` (owner accepted the WacOS licence for the
    test): build `FIRSTBOOT_OK` in 7 min 9 s, firstboot log `registered
    \Seemless\WacOS`, the agent ended the offline setup at 16:08:09 and the
    network came on; at 16:10 a capture of the VM window showed WacOS's menu
    bar, Dock and widgets with no taskbar or Start button. QMP `screendump`
    is black with the 3D display (as before), so the check used
    `screencapture -l` of the QEMU window.
  - Seen: WacOS's silent mode leaves Windows' default-apps page open
    (QuickTime Player). Not checked: the guest's `wacos.log`, a second
    user, a retry after a failed download, the New VM sheet by hand.
  - Owner tried it on `wacos-test` and marked it complete (2026-11-24).
  - 219 Swift tests pass (8 new in `WacOSTests`); `scripts/check.sh` passes.
- **Network switch and offline first setup** (2026-11-24, owner request):
  - Machine ▸ Disconnect from / Connect to Network (⌥⌘I), and `seemlessctl
    vm network status|connect|disconnect|finish-setup`. Both use QMP
    `set_link` on `n0`.
  - Image-built VMs start offline (`VMConfig.offlineUntilSetupDone`) until
    `VMManager.finishOfflineSetup`. Its automatic trigger (the agent
    reporting a signed-in desktop) is handed to WP4.4.
  - Verified on a Windows 11 VM: the tray icon changed to "not connected"
    and back.
  - docs/02 "Network link".
- **Quarantine** (2026-11-24, owner request): a VM chosen as quarantined at
  creation has no connection to the Mac except keyboard, mouse and display.
  - Switches per connection: network, agent, the clipboard in each
    direction, files and sound. "Off" means no device, applied at the next
    start.
  - It can be lifted while stopped, after a warning.
  - Where to find it: New VM sheet, Settings ▸ Quarantine, header badge,
    `vm create|image build --quarantine` and `vm quarantine`.
  - Verified: a quarantined VM booted with no NIC, agent or audio device.
  - 203 Swift tests pass. The settings switches were not clicked through by
    a person.
  - docs/07 "Quarantine".
- Phase 1 planning documents (`docs/00`–`11`), `CLAUDE.md`.
- **WP0.1 repo scaffolding** (2026-11-23):
  - Directory layout from `docs/01` with README stubs.
  - `scripts/bootstrap.sh` (tool check, milestone-grouped), `scripts/check.sh`
    (all VM-free checks), `.github/workflows/ci.yml` (runs `check.sh`).
  - `kit/`: `SeemlessKit` (`StorageLayout` from docs/02), `seemlessctl`
    (`--version`, `paths`), 4 Swift tests passing.
  - `guest/agent/`: Rust workspace with the 8 crates from docs/06, toolchain
    pinned to 1.99.1; builds and tests on macOS (no tests yet).
  - `scripts/versions.lock`: candidate SHAs for every upstream source,
    unbuilt; `THIRD_PARTY.md` with licences as GitHub reports them.
- **S1 host stack build** (2026-11-23): every component builds from pinned
  SHAs, arm64, minos 26.0; QEMU boots to firmware with the production GPU
  device, swtpm TPM 2.0 and QMP (headless and windowed). Findings and
  deviations: `docs/spikes/S1-host-stack-build.md`.
- **M1 VM runtime core** (2026-11-23): `VMConfig` + QEMU command generation
  (snapshot-tested against docs/02), QMP client, disk/firmware tooling,
  `VMProcess` lifecycle, `VMRemote`, and the `seemlessctl vm`/`disk`/`stack`
  commands. Tested by booting real QEMU to firmware (no Windows needed).
- **M2 image pipeline, ISO-free parts** (2026-11-23): ISO/WIM inspector,
  payload disk builder, answer files, `apply.cmd`, first-boot scripts,
  Keychain credentials, `seemlessctl image build`. Plumbing dry-run done with
  a fake ISO; nothing has run against real Windows media.
- **WP3.0 VM manager app** (2026-11-23, owner request): SwiftUI app in
  `app/` (Liquid Glass, macOS 26+), built by `scripts/build-app.sh` into
  `build/app/Seemless.app`. Kit additions: `VMManager` (one controller for
  VMs started here or elsewhere), boot settings (order, TPM on/off, firmware
  menu wait), persisted media, `BootKeys` (Escape → firmware setup, Space →
  CD prompt), restart, UEFI/TPM reset. CLI: `vm set`, `vm restart`,
  `vm media`, `vm firmware`, `vm screendump`, `vm run --firmware-setup|--cd-prompt`.
  Firmware setup and firmware wait checked by QMP screendump; app checked by
  window screenshots (stopped and running states). Nobody has clicked
  through the app yet.
- **S4 on real media** (2026-11-23, build 26300 ARM64): the unattended
  pipeline runs from a blank disk to `FIRSTBOOT_OK` in ~5 min with zero
  keystrokes. Fixed two bugs only real media could show (WinPE has no
  `findstr`; SetupComplete runs before OOBE, so the answer file must survive
  it). First DISM inventory saved. Details: `docs/spikes/S4-unattended-install.md`.
- **WP2.3 removal recipes** (2026-11-23): `seemless-default` and
  `seemless-gaming` written from the real build-26300 inventory, checked by
  `RecipeTests` against it; a real build removed 22 apps, 8 capabilities,
  2 features and imported the policies. Edge browser kept on purpose until
  links can open on the Mac (M4). `apply.cmd` recipe steps are now
  non-fatal per entry, use a DISM scratch dir, and record an after-recipe
  inventory.
- **Install profiles in the app** (2026-11-23): New VM sheet has required,
  unselected choices for install type and profile (Lean / Lean, with Xbox /
  Fat = new empty `stock` recipe) and an About Profiles popover. Checked by
  window screenshots via `SEEMLESS_OPEN=new-vm|new-vm-automatic|new-vm-about`.
- **Open in Seemless + Edge removal** (2026-11-23): Finder Open With /
  Services entry for .exe/.msi → confirm sheet → read-only `SLRUN` USB drive
  hot-plugged over QMP (`VMManager.launch`, `seemlessctl vm open`); guest
  launcher logon task installed by the image build. Lean recipes delete the
  Edge browser. Verified: hot-plug and replace against real QEMU (tests),
  Open With registration, the sheet (screenshot), and a real Lean build
  (Edge deleted, launcher task registered, FIRSTBOOT_OK, 0 warnings).
  Not verified: the launcher starting an installer in a logged-on Windows
  session (needs the licence accepted).
- **Local Windows account in the app** (2026-11-23): automatic installs
  always create a local administrator account (no Microsoft account; network
  off, online-account screens hidden, auto-logon, password in the Keychain).
  The New VM sheet now shows it and lets the person name it (default
  `Seemless`); `LocalAccountTests` pins the answer file to a local account.
- **S4 closed** (2026-11-23, owner): Lean VM rebuilt, licence accepted by
  the owner. The owner confirmed auto-logon to the local account with no
  further OOBE pages, the policies in effect, and Open in Seemless starting
  Firefox's installer in Windows. D8 decided. These were checked by the owner
  by hand; no log or screendump of them was kept.
- **WP4.1 protocol + mock agent** (2026-11-23):
  - Schema `proto/seemless.proto` covers the whole v1 catalogue from docs/06,
    plus `Error`, `Ack`, `GetGuestInfo` and `BulkOffer`.
  - Rust: `proto` crate (types generated at build time by protox + prost,
    framing, handshake) and the `protogen` dev tool.
  - Swift: generated types checked in (`scripts/gen-proto.sh`, `--check`
    runs in `check.sh`); `AgentFrame`, `AgentHandshake`, `AgentClient`
    (requests, timeouts, heartbeat, restart detection) and `MockAgent`.
  - CLI: `seemlessctl mock-agent` and `seemlessctl agent hello|info`.
  - No `protoc` is needed anywhere.
  - Golden frames in `proto/testdata/` are byte-identical from both
    languages.
  - Tests: 22 Swift (round trips against the mock, including a silent agent,
    an agent restart, an oversized frame, a garbage envelope and an
    incompatible Hello), 9 Rust; 30 repeated runs with no failure.
  - Found while testing: a chunk holding a valid frame followed by a bad one
    lost the valid frame. Both decoders now deliver it, then reset.
- **S3 display export** (2026-11-23, own session): D4 decided. `-display
  dbus` cannot run the GL device on macOS, so we build our own small backend,
  `ui/seemless`. It exports scanouts as an IOSurface ring sent as Mach send
  rights; input goes over QMP `input-send-event`.
  - Spike patch: `patches/qemu/spike-S3-ui-seemless.patch`. Viewer:
    `spikes/S3-display/`.
  - The viewer showed the firmware and the Windows desktop, and a click
    opened Start.
  - Adds +6 ms (draw on arrival) to +10 ms (display link) key→glass over
    `cocoa`.
  - The Metal (3D) scanout path is built but has not run: it needs S2's
    driver. Note: `docs/spikes/S3-display-export.md`.
- **S8 D3D12 on Vulkan** (2026-11-23, own session): verdict **patch**, with
  KosmicKrisp the better base.
  - vkd3d-proton builds natively with a small port patch.
  - Neither driver gives a device unmodified: MoltenVK 1.4.2 lacks 4 hard
    requirements, KosmicKrisp lacks 2 (patchable in vkd3d-proton).
  - With those checks bypassed: MoltenVK 461/578 tests at FL 11_0,
    KosmicKrisp 510/578 at FL 11_1, both SM 6.0; the demos render on both.
  - FL 12_0 / SM 6.x need sparse residency, int64 atomics and more.
  - Rough size: weeks to get a device, months for full feature levels.
  - Note: `docs/spikes/S8-d3d12-moltenvk.md`; build pins in
    `spikes/S8-d3d12-moltenvk/deps.lock`.
- **S2 graphics bring-up** (2026-11-23, own session, partial):
  - **The renderer ran for the first time** (UTM's v0.6 `viogpu3d` on VM
    `admfix`): Neptune with the DXMT D3D11 backend, feature level 11_1.
    DWM is GPU-accelerated, and the scanouts are shared at 1024×768.
  - **D12 confirmed in the guest:** the kernel driver loaded with no
    test-signing and no Secure Boot. UTM's drivers are Microsoft
    attestation-signed (HWCC catalog) plus EV-signed.
  - D3D12 is not available on DXMT, as expected (that is the S8 path).
- **Non-admin account fixed** (2026-11-23):
  - **Bug:** on build 26300 OOBE created the account from `<LocalAccounts>`
    but ignored `<Group>Administrators</Group>`. Checked in the guest: the
    account was in no local group, and `Administrators` held only the
    disabled built-in account. So nothing could elevate.
  - **Second bug:** the FirstLogonCommand that deletes
    `Panther\unattend.xml` (the encoded password) ran as that non-admin user
    and failed, so the file stayed on disk.
  - **Fix:** `firstboot.cmd` (SYSTEM, before OOBE) runs
    `image/guest/setup-account.ps1`. It creates the account from the
    payload disk's answer file and adds it to Administrators and Users by
    SID. It checks the membership, and reports `ERROR account` instead of
    `FIRSTBOOT_OK` on failure. It also registers a one-shot SYSTEM task that
    deletes the answer files at first logon.
  - **Answer file:** `unattend.xml` keeps AutoLogon and hides both OOBE
    account pages.
  - **Verified:** a fresh Lean build (6 min 39 s) logged
    `account Seemless ready (Administrators, Users)` and `FIRSTBOOT_OK`.
    The S2 session then checked first start in Windows (VM `admfix`):
    - no account page;
    - auto-logon;
    - `Seemless` in `BUILTIN\Administrators` (UAC asks for consent, not
      credentials);
    - `Panther\unattend.xml` deleted by `\Seemless\RemoveAnswerFile`.
  - **Found by the real builds:** Setup rewrites the passwords in Panther's
    cached copy, and `New-LocalUser` caps descriptions at 48 characters.
- **Virtio-gpu reset abort fixed** (2026-11-23):
  - **Cause:** libepoxy resolves EGL extension entry points lazily, against
    `eglGetCurrentDisplay()`. The first `eglDestroyImageKHR` can run at
    `virtio_gpu_reset` with no context current on QEMU's main thread (the
    first device reset of a cold boot), and then libepoxy aborts.
  - **First attempt (S2) was insufficient:** it made virgl's context
    current before the destroy. It passed 3 resets, but the owner's cold
    start at 23:05 aborted again. QEMU uses `virgl_egl_init_external`, where
    `egl_ctx` is NULL, so the call only released the current context.
  - **Fix:** `patches/virglrenderer/0001-egl-resolve-destroy-image-at-init.patch`
    looks up `eglDestroyImageKHR` once at init with `eglGetProcAddress` and
    destroys through that pointer. It is applied by the new idempotent
    `apply_patches` in `scripts/build-deps.sh`.
  - **Verified on `admfix`:** 4 cold boots and 10 hard resets with no abort,
    no "No provider" line and no crash report. Two runs ended in a clean
    guest power-off right after a hard reset, with no crash. The old build
    did that once too; it looks like Windows reacting to back-to-back hard
    resets, and is not investigated.
  - **Not done:** the UTM repro, skipped by the owner's choice (UTM not
    installed; root cause unambiguous).
  - The hvf reset fix (utmapp/qemu#6) is already in the pinned QEMU.
- **Zen Dock icons** (2026-11-24, owner requirement): a running Windows
  app's Dock icon must look like that app's icon. Recorded in docs/05 ("App
  identity on the Mac side") and the roadmap; WP6.8 is no longer optional.
  An interim step is designed: minimised tiles badged with the app's icon.
  Superseded: per-app hosts (WP6.8) show each program's own icon since
  WP6.8b (agent 0.0.11).
- **Zen bug-testing round 1** (2026-11-24, on `fw` with the mock agent, then
  a real Notepad on a fresh VM `zen1` by the owner): 11 host bugs fixed
  (owned dialogs, minimised-at-start, agent silence, Zen holding `ctl.sock`,
  frozen windows after QEMU exits, re-enter leak, and others). Following the
  owner's Notepad trial, moves are now Mac-only, live resize is unstretched,
  the guest window stays in the work area, and the Windows cursor is hidden.
  `scripts/check.sh` passed with 151 Swift tests. Results and manual checks:
  `docs/testing/seamless.md`.
- **Desktop window for exported displays** (2026-11-24, WP3.2 started; the
  owner found Show Display did nothing for a VM started with "Start without
  Window"):
  - **What it does:** Show Display on such a VM opens (or focuses) one
    titled, resizable Mac window with scanout 0 live. Pointer, buttons,
    scroll and keys go to the guest over QMP on `input.sock`, as in Zen.
    The content keeps the guest's aspect ratio. A guest resolution change
    reshapes the window. The window closes when the VM stops (QMP closes).
    A VM with QEMU's own window still gets that window brought forward.
  - Zen and the desktop window share `input.sock`, so opening one closes the
    other for that VM.
  - **Kit:** `DesktopGeometry` (`kit/.../Display/`), 7 tests.
  - **App:** `app/Seemless/Display/DesktopWindow.swift`, reusing
    `ZenRenderer`, `GuestInput` and `GuestKeyMap`.
  - New developer switches: `SEEMLESS_OPEN=display:<vm>` and
    `SEEMLESS_DISPLAY_TYPE`.
  - **Verified on `fw` (firmware, UEFI shell, 800×600):**
    - the window showed the live shell (window screenshot seen);
    - text typed through the window ran in the shell (`seemlessctl
      screenshot` seen);
    - stopping the VM closed the window.
  - **Typing was checked with synthetic `NSEvent`s sent through the
    window**, not real keystrokes. Posting CGEvents needs a permission this
    Mac does not grant.
  - **Not verified:**
    - pointer input, and a guest resolution change (the firmware does not
      change mode; the logic is unit-tested);
    - the QEMU-window fallback being brought forward. macOS kept the old
      front app when the app was launched in the background, and also when
      a script activated QEMU directly. It now yields activation first, the
      macOS 14+ pattern, but that needs a real click to check.
  - **Zen → desktop on the last window** (owner requirement, 2026-11-24):
    when the guest closes its last app window, Zen ends with no alert and
    the desktop window opens. Minimised windows still count as open, and
    there is a 300 ms debounce. Starting empty, agent loss, VM stop and Exit
    Zen don't trigger it. Kit: `ZenLastWindowWatch`, 5 tests. Verified with
    the mock agent on `fw` (docs/testing/seamless.md round 3). The handover
    now waits for the old session's QMP connection to close (no fixed sleep),
    both ways.
  - **Still to do for WP3.2:** resizing the window should change the guest
    resolution (`DisplayClient.requestSize`), the guest pointer shape,
    HiDPI, and Notepad on a booting Windows VM.
- **Zen windows behave like windows** (2026-11-24, owner request; Z5's
  host side pulled forward):
  - macOS rounded corners (16 pt) with the Mac shadow.
  - Native drag from the Windows title bar: a hover `HitTest` (cached),
    then `performDrag`, then `SetWindowRect`.
  - Native edge resize, then `SetWindowRect`.
  - A Windows minimise becomes a Dock minimise; restoring from the Dock
    sends `WindowCommand restore`.
  - Maximise follows the guest. Close (X in the guest, or Cmd-W as
    `WM_CLOSE`) closes when Windows removes the window.
  - The mock agent gained a simulated Windows window manager
    (`SimulatedWindowManager`, script `"windowManager"`).
  - 137 Swift tests.
  - **Verified on `fw`:**
    - the guest-driven sequence, with no echoed commands (after a fix);
    - rounded corners (screenshot);
    - real pointer hover producing `HitTest` requests.
  - **Not verified by me:** dragging, resizing and the shortcuts by hand.
    A playground was left running for the owner.
  - All of this follows a real Windows app only once the agent exists (Z2).
  - **Owner (2026-11-24):** good enough for now. Run a Zen bug-testing round
    once VM start-up and shutdown are reliable (the 3D-driver boot blocker)
    and the agent provides real windows.
- **Zen mode Z1 built** (2026-11-24):
  - **What it does:** each window the agent reports becomes a borderless
    Mac window (no title bar, no traffic lights) showing its crop of scanout
    0 through a Metal layer. Pointer and keys go to the guest over QMP
    `input-send-event`, in order. The Windows pointer is never drawn.
  - **Kit:** `kit/.../Zen/`, with 14 tests covering the window model (with
    untrusted-guest validation), geometry, the key map and QMP encoding.
  - **App:** `app/Seemless/Zen/`.
  - **Verified:** on the firmware VM `fw` with a mock agent, the Zen window
    showed exactly the scripted crop (screenshot seen).
  - **Not verified:** clicks and typing through the window (no UI
    automation here), and Notepad on Windows (no bootable 3D VM).
  - **Also designed:** the owner's notes. The Windows pointer is hidden and
    Mac cursor shapes follow the guest via a planned `CursorShape` message
    (Z3). The clipboard bridge is step Z3b (WP4.5).
- **App layout refined** (2026-11-24):
  - **Header:** two lines (name and controls; then status, start time and
    a "Started from Terminal" chip). The big icon is gone.
  - The status badge no longer wraps.
  - The selected sidebar icon stays visible.
  - Boot & Firmware hides its actions while the VM runs.
  - New developer switch: `SEEMLESS_OPEN=select:<vm>`.
  - Checked by window screenshots, stopped and running.
- **Zen mode designed** (2026-11-24): the owner named seamless mode "Zen
  mode": chrome-less Windows app windows on the Mac, with no Mac title bar
  or traffic lights.
  - docs/05 now holds the Zen window decisions: borderless subclass, Windows
    buttons mirrored, Mac shadow, corner masks, host-driven move.
  - It also holds a readiness table and the build order Z1–Z6. Z1 (the host
    Zen window on tier 2, driven by the mock agent) can start now, on the
    Mac alone.
  - docs/00 and the roadmap use the new name.
- **WP3.1 display backend** (2026-11-24, S3 session):
  - **QEMU patch:** `patches/qemu/0001-ui-seemless-display-backend.patch`,
    with protocol v1 documented in its header. Mach-port IOSurface ring,
    cursor, mouse and `SET_SIZE` for resize.
  - **Host side:** a SeemlessKit receiver (`kit/Sources/SeemlessKit/Display/`).
  - **New command:** `seemlessctl screenshot`.
  - **Verified on a fresh Lean VM `wp31` with the 3D driver:** the
    screenshot shows the 3D desktop where QMP `screendump` is black
    (`build/s3/shots/desktop-3d.png`, seen), and resize to 1280×800 works.
  - Agents can now see the 3D desktop.
- **S9 Steam games in the VM** (2026-11-24, own session): the VM is
  feasible as a **pseudo-prefix** that FineWine's Steam tool could pick
  instead of a Wine prefix.
  - **Chosen (owner):** shape B, a cross-VM `lsteamclient` bridge to Mac
    Steam, with no Windows Steam in the guest. The goal is a proof of
    concept and anti-cheat does not matter. Roughly 1 month to a PoC and
    3–6 months to match FineWine's bridge; the bridge halves belong in
    FineWine, which holds the Valve-licensed code.
  - **E1 done** (Portal 2): Steam passes `waitforexitandrun <exe>`;
    "playing" lasts as long as the tool's process; Stop sends SIGTERM.
  - **E5 done** (2026-11-28, VM `wp42`): a third virtio-serial port was
    added to the running VM over QMP, with no change to kit. Round trips, in
    µs (p50 / p90 / p99 / max):
    - 16 B: 95 / 207 / 527 / 2233
    - 256 B: 88 / 130 / 305 / 3891
    - 4 KiB: 86 / 117 / 175 / 325
    - 64 KiB: 2195 / 5002 / 11475 / 98311

    So a Steamworks call costs about 0.1 ms. Large messages should be sent
    in chunks of 4 KiB or less.
  - **E6 done, with software rendering only** (2026-11-28, VM `wp42`):
    - A guest installscript runner installed DirectX Jun2010 and VC++
      2012/2019/2022 (x64 and x86), all exit 0, in about 75 s.
    - The VC++ 14.x CRT lands as ARM64 DLLs in `System32` (an arm64
      runtime is registered too). The DirectX and VC++ 2012 DLLs land as
      x64.
    - REKA (x64 Unity, D3D11) ran for 4.5 min with no Steam client. It
      rendered through WARP because `wp42` has no viogpu3d, so it never got
      past loading.
    - Still to do: rerun REKA on a VM with viogpu3d.
    - Scripts: `spikes/S9-steam/`. Results: `build/s9/results/`.
  - E2–E4 are dropped: each needs Windows Steam in the guest.
  - Note: `docs/spikes/S9-steam-in-vm.md`. FineWine untouched.
- **S6 fast resume** (2026-11-23, S2's session, owner-requested): suspend
  to disk will use **guest hibernate**, not QEMU state.
  - With the 3D driver loaded, `savevm` and migrate-to-file are blocked:
    `virgl is not yet migratable`, and `nvme` and `usb-audio` are not
    migratable either.
  - QMP `stop`/`cont` works (~0.2 ms) but is lost if QEMU exits, so it
    stays for short automatic pauses.
  - Hibernate does not depend on QEMU device state, but it is **not
    validated**: agents can't see the 3D desktop, and `admfix` broke (see
    Not done).
  - docs/02 is updated. Note: `docs/spikes/S6-fast-resume.md`.
- **WP7b.0 D3D12 trigger review** (2026-11-23): **no-go on writing our own
  guest D3D12 driver**, because upstream ships one.
  - Triton has a full D3D12 DDI on `utmapp/mesa` `neptune`. That is the
    same SHA we pin as `win-umd-mesa`.
  - The v0.6 package already installed on `admfix` exports
    `OpenAdapter12`.
  - Our pinned virglrenderer loads the D3D12 backend from
    `NPT_D3D12_LIBRARY_PATH`; on Apple arm64 it defaults to DXMT, which has
    no D3D12.
  - So the D3D12 work is host-only (WP7.5): a native macOS vkd3d-proton
    dylib for that slot. Start from upstream's fork (`osy/vkd3d-proton`
    `neptune`, pinned as a candidate) plus S8's macOS patch.
  - Untested risk: D3D12 present and interop when DXGI and D3D11 come from
    DXMT but D3D12 comes from vkd3d-proton.
  - A message to UTM's maintainers is drafted in the note. **Owner
    (2026-11-24): not sending it.** The draft stays in the note, for reference.
  - Note: `docs/spikes/WP7b0-d3d12-trigger-review.md`.
- **WP5.1 guest `windows-model`** (2026-11-24, own session):
  - **What it does:** classifies top-level windows (normal, dialog, menu,
    tooltip, popup, splash or tool, or ignored and why) and turns them into
    the protocol's `Window`, `WindowSnapshot/Added/Updated/Removed` and
    `FullscreenState` messages, ready for WP4.2 to send. No proto change
    was needed.
  - **Pieces:**
    - `rules.toml` holds the per-class and per-app rules. Defaults are
      compiled in; an `/agent/rules.toml` override is read first.
    - The `WindowSource` trait stands in for the Win32 side.
    - Dump capture is `Dump::capture`.
    - `examples/dump-to-mock` writes mock-agent scripts;
      `proto/mock/office-dialogs.json` was made with it.
  - **Decisions** are in docs/05, "Classification as built":
    - an owned window's owner is its nearest mirrored ancestor;
    - a main window owned by a hidden application window is normal;
    - a splash is a frameless popup that is its process's only window;
    - an owned window takes its owner's `app_key`, so Word's dialogs group
      with Word.
  - **Acceptance:** 10 app dumps (69 windows) classify as expected. 33
    Rust tests in the crate.
  - **Cross-check:** every dump's snapshot also loads into the host's
    `ZenWindowModel` with 0 rejected, using a throwaway checker outside the
    repo.
  - **The dumps are synthetic**, written by hand (no Windows VM). Replace
    them with captures when the agent runs (`tests/data/README.md`).
  - **Not built:** the Win32 enumerator and event hook. They need the
    Windows target, and they go with the session agent.
- **Preview 1 P2: first run and desktop mode** (2026-11-24, own session):
  - **First run (WP3.4):** an empty library opens a welcome flow
    (`app/Seemless/WelcomeView.swift`): requirements (`FirstRun`, kit), the
    user's own ISO with Microsoft's download link, a profile, then the
    automatic install with staged progress (`ImageBuilder.Phase`) and the
    guest drivers (`GuestDrivers.locate`). Windows then starts in its
    desktop window with a bar saying the person accepts Microsoft's licence
    there. The app never accepts it: the New VM sheet's "accept now" toggle
    is gone.
  - **Desktop mode (WP3.2):** `KeyboardTranslator` (Mac style default: ⌘
    shortcuts → Ctrl, ⌘ alone → Start; PC style; macOS shortcuts reserved),
    resize/full screen → guest resolution over `SET_SIZE`, Display menu
    (Send Keys incl. Ctrl-Alt-Delete, full screen, scaling, keyboard
    style). Start now always uses the exported display; QEMU's window is
    "Start in QEMU Window".
  - **WP3.5 part:** audio was already `usb-audio` on CoreAudio, always on.
    Scaling is Standard (default) or Retina per VM; Windows does not pick
    200 % by itself, so Retina waits for the agent's DPI (WP4.4).
  - **Verified** on VM "Windows 11" (`build/p2/root`), built by the app's
    flow (`FIRSTBOOT_OK`, 3D driver): licence accepted by the owner in the
    window; Notepad typing with ⌘A; 1280×720 window → guest 1280×720;
    Retina full screen → 3024×1898; Ctrl-Alt-Delete; Windows' default
    playback device is the USB audio device, and the owner heard the speaker
    test on the Mac (audio pass). Results:
    `docs/testing/desktop-mode.md`.
  - **Not verified by a person:** clicking through the welcome flow (run by
    developer switches), dragging to resize, the menus, the PC style. The
    guest pointer shape is not drawn (the Mac pointer is shown).
  - 24 new Swift tests; `scripts/check.sh` passes (192 Swift tests).
- FAT image operations (`hdiutil`/`diskutil`) are serialised: in parallel
  they made tests 4-10x slower.
- Tests in the tree (counted 2026-12-13, not run then): 219 Swift `@Test`s
  and 71 Rust `#[test]`s. Last full pass recorded: 219 Swift tests,
  `scripts/check.sh` (WP2.7, 2026-11-24).
- Upstream research: UTM 5.0's Neptune/Triton DirectX stack and Tiny11
  Builder 0.2.0 state (see `11-references.md`).

- **P1 self-contained, signed app** (2026-11-24, WP8.1/8.2/8.5; only the
  owner's Developer ID run is left):
  - `scripts/package-release.sh` builds `build/release/Seemless.app`
    (187 MB), a dmg and a zip. QEMU, qemu-img, swtpm, the render server and
    `seemlessctl` are in `Helpers/`, 22 dylibs in `Frameworks/` with
    `@rpath` names, firmware in `Resources/qemu`, plus image assets and
    licences. An `otool` audit (`scripts/release/audit-bundle.sh`) fails
    the build on any path outside the bundle or a minimum macOS above 26.0.
    Signing is inside-out with the hardened runtime; QEMU gets only
    `com.apple.security.hypervisor` (no JIT needed). Notarization runs when
    the owner sets `SEEMLESS_SIGN_IDENTITY` and `SEEMLESS_NOTARY_PROFILE`.
    Runbook and the owner's one-time setup: `docs/release.md`.
  - **No Homebrew in the app** (owner: "build from source", option A).
    `build-deps.sh` builds PCRE2, GLib (with gvdb and proxy-libintl),
    JSON-GLib, OpenSSL 3.5.9, libslirp, pixman, libpng and libjpeg-turbo
    from pinned source for macOS 26.0. These, libtpms, swtpm and QEMU build
    "hermetically" (pkg-config sees only `build/prefix` and the SDK). QEMU
    is configured without gnutls, SDL, libusb and zstd. swtpm is built
    without gnutls via `patches/swtpm/0001`, which skips its certificate
    tools.
  - `HostStack` has an app-bundle layout. `locate()` prefers the
    enclosing bundle over `build/prefix`. `ImageAssets` does the same.
  - Licences: MIT for our code (Q10) plus notices generated from
    `THIRD_PARTY.md`'s "Shipped in Seemless.app" table (32 components).
    `source-archive.sh` builds the source offer from the pinned SHAs,
    submodules and `patches/`, with no network.
  - **Verified:**
    - The audit passes with no exceptions: 28 Mach-O files, 0 problems.
    - The bundle was copied out of the repository and run under
      `sandbox-exec` with `build/prefix` and `/opt/homebrew` unreadable.
      Its `seemlessctl` booted a firmware VM to the UEFI shell (screendump
      checked). Every library loaded from `Contents/Frameworks`.
    - QMP showed the USB tablet as the active absolute pointer, accepting
      `input-send-event`, and usb-audio on the CoreAudio audiodev.
    - Not checked: audio output or the tablet inside Windows on the rebuilt
      QEMU. Nobody clicked Start in the release app.
  - **Signing (owner, 2026-11-24): self-signed, not notarized** for
    Preview 1. The owner runs `scripts/release/make-signing-cert.sh` once.
    `sign-app.sh` detects a self-signed identity (no Team ID) and keeps
    `disable-library-validation`; this was checked: without it QEMU refuses
    its own dylibs. Notarization is skipped. Testers allow the app once in
    System Settings ▸ Privacy & Security (README, `docs/release.md`).
    Tested with a throwaway keychain identity: the relocated self-signed
    app booted the firmware VM, and `spctl` rejected it as expected.
  - **Not done:** the owner's identity is not created yet, so the current
    `build/release` is ad-hoc. Open licence items: docs/10 L4–L6.

## Not done

- **Resolved: `tools update` sometimes never sees the new agent's Hello**
  (seen three times on 2026-12-14). A QEMU virtio-serial bug, fixed by
  `patches/qemu/0003` (Done: "`tools update` hang fixed"); `build/prefix`
  rebuilt with it.

- **Resolved: Windows VMs with the 3D driver stopped booting** (`admfix`,
  `wp31`). Cause found in S6b (`docs/spikes/S6b-hibernate-resume-crash.md`):
  Fast Startup turns every shutdown into a hibernate. The resume with
  viogpu3d faults on the virtio-gpu blob window, Windows' handler reads
  `ERRIDR_EL1`, and QEMU's HVF backend has no handler for it, so the guest
  bugchecks (0x1E). Sometimes the next boot hangs in firmware, and after a
  forced power-off it goes to Startup Repair.
  - **Fix:** `firstboot.cmd` sets `HiberbootEnabled = 0` and the build fails
    if it isn't set.
  - **Confirmed:** WP7.5's fresh VM `wp75` shut down and restarted cleanly
    three times (2026-11-24).
  - **Still broken:** guest hibernate with viogpu3d, which was S6's chosen
    suspend method, so suspend stays out of the preview.
- **All VMs deleted** (owner, 2026-11-24): the app's "Windows 11" (Lean),
  `s2`, `fw`, `wp31`, `zen1`, and the `bootfix` VMs `a1`, `n1`, `r1`, about
  52 GB. VMs are re-created as new work needs them, so the non-admin
  account bug in older VMs is gone with them.
- **Checked off by the owner** (2026-11-24), not run: Fire Strike, S6's
  hibernate-resume check, the Zen Z1 Notepad acceptance, and the postponed
  Zen bug-testing round. They are no longer tracked as next steps.
- **The reset fix stays local** (owner, 2026-11-24): `patches/virglrenderer/0001`
  is not sent upstream. Patches the project needs are kept in `patches/`
  for this project only. A guest-initiated restart (Start ▸ Restart) was
  not separately tested; `vm restart` hits the same `virtio_gpu_reset`
  path.
- **CI green** (2026-12-13): run 49173175032 on 0e1bf6a passed in 7 min
  38 s, the first passing run. Runner `xcode-27` with Xcode 27.2;
  `scripts/lib/rust-env.sh` finds rustup's proxies in `~/.cargo/bin`
  (rustup.rs) or Homebrew's keg (wrapper scripts in `bin/` that exec the
  links in `libexec/bin/`, as on GitHub's images). Bootstrap fails when the
  developer directory is the Command Line Tools and no longer checks
  `protoc`. Earlier runs (2026-11-24 to 3e22e8d) all failed in bootstrap
  on rustup's location.
- **Guest pointer shape:** `DisplayClient` receives the guest cursor
  (`SLD_EV_CURSOR`) and `seemlessctl display` prints it, but neither the
  desktop window nor Zen draws it; the Mac pointer is shown. Zen sets the
  Mac pointer's shape from the agent's `CursorShape` (WP5.3); the desktop
  window doesn't.
- **Agent ↔ windows:** the window feed works (WP5.2), but `capture`,
  `clip` and `shell` are still one-line stubs: no tier 1 atlas, clipboard
  or app list.
- **`SetHostInfo` sends only the appearance:** `AgentLink` fills in no
  scale, work area, locale, keyboard layout or time zone. The guest
  validates those fields but applies only the theme.
- **Guest tools are not in the release app:** `GuestTools.locate()` looks
  for `Contents/Resources/guest-tools`, but `package-release.sh` doesn't
  copy them in. The app has no tools-update action (only `seemlessctl
  tools update`).
- Not started: the boot, idle and desktop benches (WP3.5; only `bench d3d12`
  exists), the XPC helper (WP3.3), the
  menu bar extra, diagnostics export, crash reporting or an updater (P5),
  `vm suspend` (WP1.5), and any shared-folder device (S7, WP6.1).
- S2 is partial: the renderer runs (DXMT D3D11, FL 11_1, and P2's VM was
  built with the 3D driver), but dxdiag and Fire Strike were never recorded,
  and the owner checked Fire Strike off. Resume steps:
  `docs/spikes/S2-windows-graphics.md`.
- Idle RAM and disk use, stock vs `seemless-default`, not measured (G4/WP2.5).
- Spike S7 (shared folders) not run; S2 and S6 are partial (S5 done 2026-12-13).
  Check `01-architecture.md`'s "Provisional" decisions before building on
  them.
- App actions that start a VM from the app (buttons, sheets) have not been
  clicked through by a person; they call the `VMManager` paths the tests
  cover.
- No vendored sources: `vendor/` holds only a README, and S1 uses build-time
  checkouts in `build/src`.

## Next

- **WP6.9 FineWine runner: decided, contract pinned, ready to build in two
  parallel tracks** (2026-12-14, own session; `docs/spikes/finewine-runner.md`;
  D18 Decided except the guest launch mechanism, which stays Provisional).
  - **Findings (FineWine `75e5513`, read only):** a prefix records its
    runner as `finewine.json` `runtimeID`; runtimes are Wine builds with a
    `runtime.json` (format 2) whose checks need a wineserver and `lib/wine`;
    launch runs `wine <C:\path> args` and first requires the exe inside
    `drive_c`; no plugin API or CLI, only `finewine://launch|show`; process
    tracking by pid + `.finewine-alive`/`WINEPREFIX`; the Steam tool uses
    only runtimes with the Steam bridge. FineWine is GPL-3.0.
  - **Design:** FineWine gains `kind: runner` (format 3, FineWine-repo
    work); it execs `seemless-finewine-runner` per launch; the runner talks
    to the app's broker over a per-user socket; the broker starts the VM in
    Zen and launches via new agent `process.v1` (unelevated via Explorer as
    parent, job object, exit code, output, terminate). Programs are installed
    in the guest; several prefixes may share a VM; nothing registered with
    Steam; no environment variables (D17).
  - **Owner decisions (2026-12-14, note §3):** Q1 "Yes, in parallel"
    (FineWine's format 3 `kind: runner` built in its repo alongside);
    Q2 programs installed in the VM; Q3 shared VMs allowed; Q4–Q9 as
    recommended (graceful end, forced after 10 s; Zen with per-app hosts;
    env vars dropped with a log note; auto-start, leave running; Settings
    toggle off by default + `seemlessctl finewine install-runner`, never
    Steam; no VM ids yet).
  - **Contract v1 pinned** (note §2A): format 3 schema, `runnerTarget` and
    `runnerKey`, argv rules, commands and JSON, exit statuses (program code,
    0 with unknown code, 125/126/127, 137/143), result file, signals;
    Seemless contract test `FineWineRunnerContractTests` with fixtures.
  - **Joint check, headless part ✅ (2026-12-14, owner "Yes, run it").**
    FineWine branch `claude/ecstatic-morse-5aded9` (uncommitted worktree)
    built with `BUNDLE_RUNTIME=0 SKIP_TESTS=1 scripts/build-app.sh`; its GUI
    build was **not launched** (it shares the installed app's bundle id,
    preferences and `finewine://` handler). Instead FineWine's opt-in
    `RunnerLiveTests` ran its real `PrefixService` and process runner in a
    throwaway data folder (`FINEWINE_LIVE_DATA`), against the bundled runner
    through a two-line wrapper adding only the Seemless test option `--root
    build/p2/root` (without it the runner uses the default storage root,
    which has no 'Windows 11'). 'Windows 11' stopped at the start:
    ```
    seemlessctl finewine install-runner --finewine-root <tmp>/Support → registered …/Runtimes/seemless/runtime.json
    live runner: targets ["Windows 11 (stopped)"]
    live runner: programs ["Calculator […]", …, "Notepad [Microsoft.WindowsNotepad_8wekyb3d8bbwe!App]", …] (21)
    live runner [Exit Seven]: seemless: exit 7 (0x00000007)
    live runner [Exit Seven]: status 7, FineWine: the program exited with 7 (0x00000007)
      result.json {"exitCode":7,"exitCodeHex":"0x00000007","status":"exited",…}
      FineWine launch log: "FineWine: started through the runner …" / "seemless: started c:\windows\system32\cmd.exe …" / "seemless: exit 7 (0x00000007)" / "FineWine: the program exited with 7 (0x00000007)"
    live runner [Long Wait]: seemless: ending the program (signal 15) / seemless: terminated
    live runner [Long Wait]: status 137, FineWine: the program was ended   (Force Shut Down; Force shut down.log {"stopped":1})
    guest: tasklist /FI "IMAGENAME eq PING.EXE" → No tasks are running
    Executed 1 test, with 0 failures in 34.769 s   (VM booted 21:18:48, first launch 21:19:07)
    Notepad (same runner, FineWine argv): lsappinfo "notepad.exe" (in front); `running` lists it;
      closed in the guest → seemless: exit 0, result exitCode 0, Mac host app gone
    Steam compatibilitytools.d: identical listing and checksums before and after
    uninstall-runner (--force: the test prefix still named it) → Not registered
    ```
    **Not done, needs the owner:** FineWine's GUI (picker, prefix
    "running" state, status window; launching the build touches the
    installed app's preferences and URL handler), screenshots (macOS
    Screen Recording/Accessibility not granted to Claude here; nothing seen
    by eye), Notepad through FineWine's own launch path (the live test has no
    Notepad step; Notepad ran through the same runner with FineWine's argv),
    closing Notepad by a click, two prefixes at once. Force Shut Down gave
    137, not 143: a console program has no window to close.
  - **Track S done** (2026-12-14, see Done; agent 0.0.17). **Left of** the
    joint check (note §4) with FineWine's build: Settings ▸ General ▸
    FineWine on, a prefix with target 'Windows 11', Notepad from a stopped
    VM, exit 0 and 7, Force Shut Down, two prefixes at once, Steam's list
    unchanged. Track F can switch its stub to Seemless's fixtures
    (`kit/Tests/SeemlessKitTests/Fixtures/finewine-runner-v1/`).
  - **Track F built** (reported 2026-12-14 by the FineWine-side session;
    uncommitted in FineWine worktree `ecstatic-morse-5aded9`, not checked
    from here): format 3 `kind: runner` against §2A with no contract
    change; a bash stub runner (`FakeRunner.swift`) exits with every §2A.5
    status; 573 FineWine tests pass. Left: switch the stub to Seemless's
    §2A.8 fixtures once Track S adds them; FineWine has `check` and
    `running` but doesn't call them yet. Joint check waits on Track S.

- **WP7.10e ◐ (own session, 2026-12-14): pipeline cache; Metal 4 gap
  profiled.** Note: `docs/spikes/WP7.6-d3d12-metal4.md` §12.
  - **Pipeline cache** (`patches/dxmt-d3d12/0006`): in memory, for the
    process. It holds compiled shader functions (airconv and Apple's
    converter, keyed by bytecode + root signature + the state the compile
    depends on), pixel-shader reflections, and whole render and compute
    pipeline states. Fixed on the way: an exit-time crash from the cache's
    static destructor (the cache is now never destroyed).
  - **Checks:**
    - host ladder, Metal 4 and Metal 3: rung 3 `af00704d`, `sm66 … 0
      wrong`, `PASSED (0 failures)`;
    - D3D11 181/181, identical to shipping;
    - front-end test `PASSED`.
  - **Bench** (before = the app's stack 0001–0005, frames identical):
    - host `pso_create_repeat` 0.39/0.54 → 0.004/0.006 ms (−99%),
      `pso_create_variant` −91/−94%, the rest unchanged;
    - guest PSO numbers unchanged (Triton defers guest PSO creation); the
      other guest changes are within shared-machine spreads.
    - Reports: `docs/bench/2026-12-14-{host,guest}-dxmt-wp710e.json`.
  - **Metal 4 gap, profiled:**
    - Apple's converter (DXIL) pipelines are at Metal 3 parity;
    - airconv (DXBC) pipelines are about +40% on the 10k-draw batch, from
      AGX re-emitting fragment arguments per draw (configurable vs fixed
      argument layout);
    - ruled out: table size, plain vs argument-buffer root binding,
      constant vs device address space, vertex rebinds.
  - **Async PSOs:** D3D12 has no such API. Creation is thread-safe and
    cached. `ID3D12PipelineLibrary` and a persistent on-disk cache are
    follow-ups (the disk cache needs an app-passed per-VM cache folder, D17).
  - **Tiled tier 2:** not built on the host. DXMT has no reserved
    resources; Triton's guest shim reports tier 2 with committed backing.
    It remains WP7.10e's remainder.
  - The app's stack picks up 0006 at its next `build-deps.sh --force
    dxmt`. Not rebuilt now: another session's VM is running from
    `build/prefix`.
  - `scripts/check.sh` (with `DEVELOPER_DIR` set to Xcode): "All checks
    passed." (377 Swift tests, 142 Rust).
- **App stack → DXMT's D3D12, Apple's converter bundled ✅ (own session,
  2026-12-14; coordinator's option (a)).** Note: `docs/spikes/WP7.6-d3d12-metal4.md` §11.
  - **Stack:** `build-deps.sh dxmt` builds the umbrella from the pin + the
    whole `patches/dxmt-d3d12/` series + generated D3D12 headers, against
    Apple's converter header. `build/prefix` was rebuilt
    (`--force dxmt virgl`) in an arranged window with every VM stopped.
  - **Setting:** per-VM "Direct3D 12" (`VMConfig.d3d12Implementation`):
    DXMT by default, vkd3d-proton as the fallback. It is in VM Settings,
    `vm set --d3d12` and `vm show`. QEMU gets the umbrella for D3D11 and
    DXGI either way. 1 new kit test.
  - **Release:**
    - `bundle_stack.py` copies Apple's dylib verbatim (pinned SHA-256);
    - `audit-bundle.sh` exempts only that hash and only while it is
      Apple-signed;
    - `sign-app.sh` keeps Apple's signature;
    - THIRD_PARTY has a shipped row with Apple's `LICENSE.txt` and
      `Acknowledgements.rtf`;
    - docs/release.md notes the 60 MB cost, with Q15 (thinning) open for
      the owner.
  - **Checks on `build/prefix`:**
    - D3D11 `[SUMMARY] passed=181 failed=0`, identical to shipping;
    - host ladder: DXMT SM 6.6, rung 3 `af00704d`, `sm66 … 0 wrong`,
      `PASSED`; the vkd3d-proton fallback `PASSED`;
    - guest ladder with the app's defaults: `loaded D3D12 library:
      …/build/prefix/lib/libdxmt-native.dylib`, `highest 0x66`, rung 3 DXIL
      `0xaf00704d = host reference`, `sm66 … = expected`,
      `PASSED (0 failures)`.
  - **Package:** `package-release.sh` gives `bundled Apple's
    libmetalirconverter.dylib unmodified (pinned SHA-256)` and
    `audit: 29 Mach-O files, 0 problems, 0 warnings`; dmg 61 MB. In the
    bundle the dylib keeps its hash and Apple's signature, and the bundled
    DXMT loads it from `Contents/Frameworks` (sm66 passes).
  - **Bench** (vkd3d-proton → DXMT on the app's stack, frames identical):
    - host recording 3–4× cheaper, DXIL batch −19%, device creation −87%;
    - host DXBC batch +11% and frame interval +10% (Metal 4's per-draw
      cost, WP7.10e);
    - host PSO creation slower (WP7.10e);
    - guest device creation 9× faster, DXIL batch −13%.
    - Reports: `docs/bench/2026-12-14-{host,guest}-app-stack-dxmt.json`.
  - `scripts/check.sh` (with `DEVELOPER_DIR` set to Xcode): "All checks
    passed." (353 Swift tests, 132 Rust).
  - **Not done:** not seen on screen.
- **WP7.10b part 2 ✅ except bundling (own session, 2026-12-14): DXIL through
  Apple's Metal Shader Converter, SM 6.6.** Note: `docs/spikes/WP7.6-d3d12-metal4.md` §10.
  - **Patch:** `patches/dxmt-d3d12/0005`.
    - **Wrapper:** `d3d12_msc` (dlsym'd C API, header at build time only).
    - **PSOs:** VS+PS and compute through the converter.
    - **Binding:** root arguments at buffer 2 (the same slot layout),
      shadow descriptor heaps in the converter's 24-byte format, Metal
      vertex fetch with dynamic strides (new winemetal pipeline field +
      command, in both encoders), draw parameters at buffers 4/5.
    - **Caps:** SM 6.6 and native 16-bit when the converter is loaded;
      airconv at SM 6.1 otherwise.
  - **Host** (`d3d12hosttest`, Metal 4 and Metal 3, validation on):
    `DXIL front end: Metal Shader Converter (/usr/local/lib/libmetalirconverter.dylib)`,
    `highest shader model 6.6`, rung 3 DXIL `af00704d`, `sm66: cs_6_6
    pack_u8 over uint16_t4 via a descriptor table: 04030201 40302010 fcfdfeff
    00ff00ff, 0 wrong`, `PASSED (0 failures)`.
    - D3D11 181/181, identical to shipping.
    - `test-shader-frontend.sh` `PASSED`.
  - **Guest** (wp75): `SHADER_MODELS: 8 models (highest 0x66, dxil=1)`,
    rung 3 DXIL `0xaf00704d = host reference`, `sm66: … = expected`,
    `PASSED (0 failures)`.
  - **Bench** (before = 0001–0004; frames identical; another session's VM
    ran alongside):
    - host DXIL batch −7%;
    - DXIL PSO creation +24–46% (converter per PSO, no cache yet: WP7.10e);
    - guest DXIL the same; guest DXBC batch +15% with a 19% spread (DXBC
      paths unchanged: noise, recheck on a quiet Mac).
    - Reports: `docs/bench/2026-12-14-{host,guest}-dxmt-wp710b-msc.json`.
  - **Records:**
    - `versions.lock` pins metal-shader-converter 4.0.4 + the dylib's
      SHA-256;
    - THIRD_PARTY "In use" row;
    - docs/10 Q14 ("Bundle it");
    - `build-dxmt-d3d12.sh` reports which converter header it built
      against.
  - `scripts/check.sh` (with `DEVELOPER_DIR` set to Xcode): "All checks
    passed." (352 Swift tests, 132 Rust).
  - **Not done:**
    - bundling: the shipped row and `package-release.sh`, which wait for
      the app's stack to ship DXMT's D3D12 (asked the coordinator);
    - textures and samplers through converter-compiled shaders are untested;
    - typed views past element 255, UAV counters, dual-source blending and
      GS/tessellation stay unwired or on airconv;
    - not seen on screen.
- **WP7.10d ✅ (own session, 2026-12-14): Metal 4 submission for
  DXMT's D3D12.** Note: `docs/spikes/WP7.6-d3d12-metal4.md` §9.
  - **Patch:** `patches/dxmt-d3d12/0003` (`src/nativemetal/dxmt_mtl4.{h,m}`):
    - `MTL4CommandQueue`, plus per-slot `MTL4CommandAllocator`s, residency
      sets and scratch buffers;
    - argument tables for the root-argument and binding slots, with
      shadowed writes;
    - queue and encoder stage barriers; copies via MTL4 compute encoders;
    - fences as queue-level events; present bridged from the Metal 3 queue.
  - **Default: Metal 4** (owner, 2026-12-14). The per-VM setting
    "Direct3D 12 submission" switches to the Metal 3 path, which measures the same as WP7.10b. A
    Metal 4-default build gave the Metal 4 numbers again (host batch
    3.88/2.95 ms DXBC/DXIL, frame 0.191 ms); ladder passes in both modes.
  - **Host:**
    - `d3d12hosttest` with Metal 4 and `MTL_DEBUG_LAYER=1`:
      `D3D12 queue: Metal 4 …`, `rung2: … 0 bad channels`, `rung3:
      triangle (DXBC VS+PS) … fnv1a af00704d`, the same with DXIL,
      `PASSED (0 failures)`;
    - the default build passes the same;
    - the D3D11 suite gives 181/181, `D3D11_IDENTICAL_TO_SHIPPING`;
    - `test-shader-frontend.sh` gives `PASSED`.
  - **Guest ladder** (wp75, Metal 4): rungs 1–3 DXBC and DXIL `0xaf00704d
    = host reference`, `PASSED (0 failures)`.
  - **Bench:** every run gives frames `0xdaec8345`. Metal 4 against the
    default path:
    - 10,000-draw batch: host +5.6% DXIL, +38.6% DXBC; guest +7% and +43%;
    - frame interval: host +2.9%, guest +7–11%;
    - copies: the same.
    The extra cost is the driver's per-draw work with Metal 3-compiled
    pipelines. The owner chose Metal 4 as the default anyway; WP7.10e
    (`MTL4Compiler` pipelines) should close the gap. Reports: `docs/bench/2026-12-14-{host,guest}-dxmt-wp710d-metal4.json`.
  - **Kernel panic, 11:03:** an experiment that removed single allocations
    from a long-lived residency set panicked macOS
    (`IOGPUGroupMemory::remove_memory_object`, panicked task
    `d3d12benchhost`). The other sessions' VMs went down with the reboot.
    - That experiment was reverted; the shipped code uses the pattern that
      ran cleanly before it.
    - Testing resumed with the owner's go-ahead and ran without incident.
    - CLAUDE.md warns against reintroducing it.
  - **No environment switches** (owner, 2026-12-14; docs/01 D17, patch 0004):
    - the Metal 4/3 choice is `VMConfig.d3d12Submission`: a picker in VM
      Settings ▸ Graphics & Network (compiled, not seen on screen),
      `vm set --d3d12-submission`, and `vm show`;
    - QEMU and the bench host drop renderer variables inherited from the
      user's environment;
    - DXMT's converter-path and shader-model overrides are gone;
    - `bench --env` became typed options;
    - guest: a shell `DXMT_D3D12_METAL4=0` + `NPT_CAPSET_CAPS=0x37` was
      ignored (`Metal 4`, caps `0xf7`), and `--d3d12-submission metal3`
      gave `Metal 3`, ladder `PASSED` both times;
    - 3 new kit tests.
  - `scripts/check.sh` (with `DEVELOPER_DIR` set to Xcode): see the log row.
  - **Not done:**
    - the app and kit's other `SEEMLESS_*` switches (Zen, app hosts, first
      run, desktop window, test hooks): proposed as their own sessions;
    - Metal 4 as fast as Metal 3 (WP7.10e);
    - present on Metal 4 (rung 4, WP7.10f);
    - not seen on screen.
  - **Next:** WP7.10b part 2. Apple's converter 4.0.4 is installed, and the
    owner said to bundle it.
- **WP7.10b part 1 ✅ (own session, 2026-12-14): DXMT in the guest, DXIL
  capset, converter loader.** Note: `docs/spikes/WP7.6-d3d12-metal4.md` §8.
  Bench: `docs/testing/d3d12-bench.md` section "WP7.10b".
  - **Patches:** `patches/dxmt-d3d12/0002` and `patches/virglrenderer/0002`.
    `scripts/wp76/build-dxmt-d3d12.sh --virgl` builds both from clean trees
    into `build/wp76/{prefix,virgl-prefix}`.
  - **DXMT fixes for a guest device:**
    - honest wave caps (zero lane counts made the runtime refuse the device,
      `0x887a0020`);
    - no `abort()` on guest calls (Triton's reset killed the render worker);
    - PSOs without an input layout (all failed on the host, and the guest
      dropped its draws without knowing).
  - **Capset:** Neptune claims DXIL from the library's
    `npt_d3d12_dxil_shader_model` export. The runtime's minimum, bisected,
    is SM 6.1, which airconv meets honestly.
  - **Converter loader:** Apple's Metal Shader Converter is loaded at run
    time (env path, next to the dylib, `/usr/local/lib`; D3DMetal copies
    refused). It falls back to airconv cleanly. The compile path is not
    wired.
  - **Guest ladder** (wp75, no `NPT_CAPSET_CAPS`, no SM override):
    `host caps=0x000000f7`, `SHADER_MODELS: 3 models (highest 0x61, dxil=1)`,
    `highest shader model 6.1`, `rung3: triangle (DXBC VS+PS) … fnv1a
    0xaf00704d`, the same with DXIL, `PASSED (0 failures)`.
  - **Guest bench** (3 runs): `device hr 0x00000000, FL 12_1, SM 6.1`,
    `frame hashes: frame.dxbc 0xdaec8345, frame.dxil 0xdaec8345` (= host).
    Against the vkd3d-proton guest baseline: device creation 41 vs 106 ms,
    the 4000-draw batch 16–39% faster, recording and frame interval the
    same within noise. **Before:** no device.
  - **Host bench** (0001 vs 0001 + 0002, 6 interleaved runs each): every
    metric is inside the run spread.
  - **Host tests:**
    - `d3d12hosttest` on the clean build: SM 6.1, DXBC and DXIL `af00704d`,
      `PASSED`;
    - `scripts/wp76/test-shader-frontend.sh`: `PASSED` (9 checks, fake
      converter libraries);
    - UTM's D3D11 suite on the build before the PSO fix: 181/181, identical
      to shipping.
  - `scripts/check.sh` (with `DEVELOPER_DIR` set to Xcode): "All checks
    passed." (306 Swift tests, 121 Rust).
  - **Owner list:** what to install for part 2 is in the shared notes
    (`wp7.10b-owner-converter-list.md`). Apple's page, the macOS package,
    the owner reads and accepts the licence and decides on bundling.
    Nothing was downloaded or accepted.
  - **Part 2 (after that):** the converter's compile path, SM 6.6, 16-bit
    ops, a DXIL test above 6.1.
  - **Not done:**
    - not wired into the app or `build/prefix` (test env vars only);
    - not seen on screen; the guest results are read back from files.
- **WP7.10c ✅ (own session, 2026-12-14): `seemlessctl bench d3d12` and
  the vkd3d-proton baseline.** Runbook, metrics, caveats and full tables:
  `docs/testing/d3d12-bench.md`. Reports: `docs/bench/`.
  - One C workload (`guest/tools/d3d12bench/bench_scenes.h`) runs in the
    guest (freestanding ARM64 exe) and on the host (`d3d12benchhost`, which
    dlopens a backend like Neptune does). It covers device create, PSO
    first/variant/repeat, a 256-draw frame (2 in flight, 1000 samples), a
    10k-draw batch, submit round trip and 32 MiB uploads, each with DXBC
    and signed DXIL from one HLSL. A frame hash checks the image.
  - Guest runs need no agent. kit writes a FAT32 disk (`FAT32Image`), boots
    the stopped VM with the exported display, waits for a settled non-black
    scanout, and types into Win+R/cmd over QMP. The script powers Windows
    off, and kit reads the results from the disk. QEMU and render-server
    CPU time are sampled meanwhile. The guest output is validated before
    use (`D3D12BenchRaw`).
  - Reports are `seemless.bench/1` JSON with p50/p95/p99, environment
    (backend SHA-256, Mac, power source, checkout), errors and the raw
    samples. `bench compare a b` exits 1 when a metric is worse than
    `--threshold` (default 5%) and warns on mismatched setups.
    `bench show`. 25 kit tests (`BenchTests.swift`).
  - kit change outside `Bench/`: `LaunchOptions.environmentOverrides`
    (`QEMUCommand.swift`), so `--env` wins over the launcher's variables.
  - **Baseline** (median p50 of 3 runs; Mac15,3 on battery, wp42 idling
    alongside). Same frame hash `0xdaec8345` everywhere, no errors:

    | metric | guest vkd3d | host vkd3d | host DXMT (WP7.10a) |
    |---|---|---|---|
    | submit_latency | 0.148 ms | 0.037 ms | 0.032 ms |
    | frame_time dxbc / dxil | 0.248 / 0.229 ms | 0.176 / 0.176 ms | 0.187 / 0.187 ms |
    | batch_time_rate dxbc / dxil | 1.49 / 2.02 M draws/s | 2.80 / 2.87 M | 3.59 / 3.53 M |
    | frame_record dxbc | 0.026 ms | 0.020 ms | 0.009 ms |
    | pso_create_first dxbc / dxil | (deferred, see runbook) | 0.77 / 0.76 ms | 13.5 / 2.8 ms |
    | pso_create_repeat dxbc | — | 0.22 ms | 0.37 ms |
    | device_create | 106 ms | 58 ms | 8 ms |
    | upload_gpu_copy | 14.3 GB/s | 31.0 GB/s | 33.1 GB/s |

  - **Noise:** host ≤2% (GPU copy 14%, single samples far more). Guest:
    submit and record ≤7%, frame_time ≤12%, batch_time 10–28%. Compare
    guest runs ×3. Guest PSO times are not real: Triton defers the host
    compile.
  - Command and output (the committed guest baseline):

    ```
    $ seemlessctl bench d3d12 --root build/wp75/root --name wp75 \
        --env NPT_CAPSET_CAPS=0xf7 --env VKD3D_SHADER_MODEL=6_6 \
        --label "baseline: vkd3d-proton a8b7cd4 + MoltenVK 1.4.2 (WP7.5), guest, run 1" \
        --out build/bench/results/baseline-guest-vkd3d-1.json
    [00:36:17] starting the VM
    [00:36:17] waiting for the guest desktop
    [00:36:48] guest screen settled after 31 s (desktop.png)
    [00:36:48] starting the bench in the guest
    [00:36:59] bench running; waiting for the guest to power off
    bench d3d12 · guest · baseline: vkd3d-proton a8b7cd4 + MoltenVK 1.4.2 (WP7.5), guest, run 1 · VM wp75 (4 vCPU, 8192 MiB)
    backend build/prefix/lib/libvkd3d-proton-d3d12.dylib
    host Mac15,3, macOS Version 27.3 (Build 26C60), Battery Power, checkout 0e1bf6a-dirty
    adapter Red Hat VirtIO GPU 3D controller; device hr 0x00000000, FL 12_1, SM 6.6, binding tier 3, tiled tier 2
    metric                     unit         n         p50         p95         p99         min         max
    device_create              ms           1       125.9       125.9       125.9       125.9       125.9
    pso_create_first.dxbc      ms           1      0.2335      0.2335      0.2335      0.2335      0.2335
    pso_create_variant.dxbc    ms          15      0.0080       4.764       4.764      0.0062       4.764
    pso_create_repeat.dxbc     ms          16      0.0056      0.0072      0.0072      0.0043      0.0072
    frame_record.dxbc          ms        1000      0.0264      0.0309      0.0432      0.0227      0.0732
    frame_time.dxbc            ms        1000      0.2476      0.4470      0.7495      0.0704       2.333
    batch_record.dxbc          ms          50      0.9273       1.042       1.308      0.8633       1.308
    batch_record_rate.dxbc     draws/s     50    10783124    11431838    11583016     7643554    11583016
    batch_time.dxbc            ms          50       6.800       7.420       8.965       4.916       8.965
    batch_time_rate.dxbc       draws/s     50     1469274     1902814     2034260     1115491     2034260
    pso_create_first.dxil      ms           1      0.1410      0.1410      0.1410      0.1410      0.1410
    pso_create_variant.dxil    ms          15      0.0060      0.0081      0.0081      0.0041      0.0081
    pso_create_repeat.dxil     ms          16      0.0042      0.0053      0.0053      0.0040      0.0053
    frame_record.dxil          ms        1000      0.0263      0.0306      0.0401      0.0228      0.0778
    frame_time.dxil            ms        1000      0.2420      0.4292      0.6830      0.0732       2.027
    batch_record.dxil          ms          50      0.9393       1.089       1.213      0.8650       1.213
    batch_record_rate.dxil     draws/s     50    10625581    11201344    11560132     8240912    11560132
    batch_time.dxil            ms          50       4.916       6.795       7.015       4.477       7.015
    batch_time_rate.dxil       draws/s     50     2015063     2173500     2233847     1425601     2233847
    submit_latency             ms         300      0.1463      0.1871      0.2131      0.0909      0.2256
    upload_cpu_write           ms          10      0.5105      0.5754      0.5754      0.4999      0.5754
    upload_cpu_write_rate      MB/s        10     63425.0     67125.6     67125.6     58317.5     67125.6
    upload_gpu_copy            ms          10       2.338       2.535       2.535       2.177       2.535
    upload_gpu_copy_rate       MB/s        10     14311.2     15415.2     15415.2     13235.6     15415.2
    frame hashes: frame.dxbc 0xdaec8345, frame.dxil 0xdaec8345
    host: window 8.6 s, QEMU CPU 16.0 s, render server CPU 3.1 s, 11 err: lines in the QEMU log
    log: npt: loaded D3D11 library: libdxmt-native.dylib
    log: npt: loaded DXGI library: libdxmt-native.dylib
    log: npt: loaded D3D12 library: build/prefix/lib/libvkd3d-proton-d3d12.dylib
    wrote build/bench/results/baseline-guest-vkd3d-1.json
    ```
  - Not done: DXMT in the guest (needs the Neptune wiring, WP7.10b; done 2026-12-14, WP7.10b part 1 entry above); no
    present in the scenes (rung 4); boot/idle/desktop benches (WP3.5).
    Only the guest screen captures (`desktop.png`) were looked at; the Mac
    screen was not seen.
  - `scripts/check.sh` (2026-12-14, all other sessions idle) **fails before
    my changes come in**: its proto step reports
    `kit/Sources/SeemlessKit/Agent/Generated/seemless.pb.swift is out of
    date` (`proto/seemless.proto` was edited at 00:13, after the last
    generation; that file belongs to the agent sessions and was left alone).
    Its other steps were run without that one: bootstrap ok; kit build +
    **285 tests passed** (one earlier run had
    `NetworkLinkTests.setSendsSetLinkOverQMP` fail with "QMP connection
    closed"; it then passed 5/5 alone and in the full rerun, so it looks
    flaky); app bundle built; then the release step fails with
    `gen_notices: bad row (want 6 cells): | 3Shain/dxmt (upstream) …`,
    WP7.10a's row in THIRD_PARTY's shipped table. Cargo check + test
    (host and Windows target) passed. Both failures need the owners of
    those rows (regenerate protos; move or extend the DXMT row). Both
    fixed 2026-12-14 by the coordinator (see the Log).
- **WP7.10a ✅ (own session, 2026-12-13): DXMT's D3D12 natively on the
  host.** The owner chose D3c, a native D3D12 → Metal 4 backend: DXMT's
  D3D12 moved to Metal 4, DXIL through Apple's Metal Shader Converter
  (docs/01, docs/09 WP7.10).
  - Upstream `3Shain/dxmt` `ca4f7fb` is merged into UTM's pin and ported
    natively (`patches/dxmt-d3d12/`, headers generated from Microsoft
    DirectX-Headers v1.621.0). Both new pins were approved by the owner;
    they are in versions.lock and THIRD_PARTY.
  - `scripts/wp76/build-dxmt-d3d12.sh` builds it into `build/wp76/prefix`.
  - `d3d12hosttest build/wp76/prefix/lib/libdxmt-native.dylib` →
    `rung1: … max feature level 11_1, highest shader model 6.0 …`,
    `rung2: … 0 bad channels`, `rung3: triangle (DXBC VS+PS) … fnv1a
    af00704d` (= the vkd3d-proton reference), the same with DXIL (DXMT's
    airconv), `PASSED (0 failures)`.
  - D3D11 is unchanged: UTM's `tests/native` suite gives 181/181, output
    identical to `build/prefix`'s DXMT.
  - Gap list in the WP7.6 note §7: FL 11_1 / SM 6.0, tiled tier 0, Metal
    3 core, not yet wired into Neptune, the guest or the app, no bench.
  - Owner, 2026-12-13: "right to Metal 4", and nothing that needs
    Rosetta 2 (so no D3DMetal or GPTK, even for comparisons). The
    WP7.10a build is all arm64. KosmicKrisp is not pursued unless asked.
  - Next: WP7.10c (bench) is done (entry above), so WP7.10b. For WP7.10b the owner
    installs Apple's Metal Shader Converter and reads its licence first.
  - `scripts/check.sh` was not run: it rebuilds the shared `kit/.build`.
    Metal Toolchain 27C47 was downloaded (owner OK).
- **WP7.6-D3D12 ✅ phase 1 done; the owner chose D3c (own session,
  2026-12-13): D3D12 games, D3D12 → Metal 4?** Decision note
  `docs/spikes/WP7.6-d3d12-metal4.md`.
  - **DXIL now passes in the guest with no guest-driver change** (VM
    `wp75`, run 5): `NPT_CAPSET_CAPS=0xf7 VKD3D_SHADER_MODEL=6_6` →
    `rung1: … max feature level 12_1, highest shader model 6.6 …`,
    `rung3: triangle (DXIL VS+PS) … fnv1a 0xaf00704d = host reference`,
    `PASSED (0 failures)`. With only the capset bit (run 4), Triton
    accepts the caps but the runtime refuses the device (`0x887a0020`)
    because the SM list is only 5.1 + 6.0. SM 6.6 is over-claimed: the
    host really executes 6.0. The guest test now captures Triton's
    `OutputDebugString` lines (`ods:`).
  - **Findings:** Neptune's slot is the whole D3D12 API, and it expects one
    umbrella for D3D11/DXGI/D3D12 (embedder API from the D3D11 library);
    MoltenVK is deprecated upstream (2026-11-25); KosmicKrisp is Metal
    4-based and Vulkan 1.4 conformant; DXMT has an unshipped D3D12 (Metal 3);
    Apple's Metal Shader Converter is redistributable only "for shader
    conversion" (licence not read first-hand).
  - **Recommended:** stage 1 now (bench, honest DXIL, KosmicKrisp, rung 4,
    first titles), and stage 2 (a native Metal 4 backend in the DXMT
    umbrella) decided on stage 1's numbers. Four owner questions are at the
    end of the note.
  - No performance numbers: `seemlessctl bench` was unbuilt then (built in
    WP7.10c, 2026-12-14); its spec is in the note, as stage 1's first step. The session stayed out of Zen,
    AppHost, the agent crates and proto, and used only VM `wp75` (stopped).
    The ID WP7.6 clashes with docs/09's "vCPU QoS"; renumber when the work is
    added to the roadmap.

Owner's order (2026-11-24): WP4.2, WP5.1 and WP7.5 run now, in parallel
sessions, alongside S9's experiments. The Zen steps after the agent follow.
Open questions come last.

1. WP4.2 ✅ (2026-11-24): service `SeemlessAgent` + session agent skeleton
   (`guest/agent/crates/{svc,session,transport}`, docs/06 "Agent
   implementation"). Build: `guest/tools/build-agent.sh` (static CRT);
   install: `image build --agent build/guest-tools/agent`. Acceptance
   passed on a fresh VM under `build/wp42/root`:
   `seemlessctl agent info --root build/wp42/root --name wp42` →
   `Windows 11 Pro 26H2 (10.0.26300.9457)`, agent
   `seemless-agent-svc 0.0.1 (8bc3fb59e430)`, vioserial + netkvm driver
   versions; `gpu` empty (no display driver in that VM). Session agent
   checked with a scratch host probe (Hello, then `HitTest` → the session
   agent's own `UNSUPPORTED` reply): supervisor, pipe DACL + pid check and
   forwarding work in Windows. Log at %ProgramData% not read from the host.
   WP4.3 ✅ (2026-11-24): guest tools. `guest/tools/build.sh` →
   `build/guest-tools/` (agent/ + `seemless-tools.iso`, label
   SEEMLESS_TOOLS); every `image build` installs the agent unless
   `--no-agent`; `seemlessctl tools info|update` updates a running VM in
   place (USB CD hot-plug + `UpdateTools` + rename-and-copy `install.cmd`;
   docs/06 "Guest tools ISO"). Acceptance on VM `wp42` (built without
   `--agent`, agent 0.0.1; workspace bumped to 0.0.2):
   `tools update` → `updated: 0.0.1 (8bc3fb59e430+dirty) -> 0.0.2
   (8bc3fb59e430+dirty)` in ~6 s; after a sign-out (Win+X, U, I) the 0.0.2
   service still answered and the session agent had ended; after a restart
   + auto-logon the session agent answered again. Re-signing-in without a
   restart not tested (needs the account password). Bug found: a
   hot-plugged `usb-bot` stays detached until `attached` is set. Not yet:
   the app bundling `Resources/guest-tools` (P1's packaging), an update
   button in the app, drivers/redist on the ISO (Q1, Q7, Q13).
   WP4.4 ✅ (2026-11-24): system family (`system.v1`): `SessionState`
   (polled console session), `TimeSync`, `Shutdown` (shutdown/restart/
   logoff), `SetHostInfo` (appearance → Windows light/dark theme); host
   `AgentLink` (short syncs, run by `vm run` and `VMManager.start`) ends
   the offline first setup at a signed-in desktop; stop asks Windows
   through the agent first. Acceptance on wp42 (agent 0.0.4): `agent sync
   --appearance dark|light` flipped the taskbar theme both ways
   (screenshots); the link set Windows dark from the Mac's dark mode; `vm
   stop` → "Windows is shutting down (asked through the agent)" → stopped
   in ~3 s; `agent shutdown --mode restart` rebooted Windows inside the same
   QEMU (firmware screen 6 s later); logoff → `logged_on=false`; offline
   boot: network connected 15 s after QEMU start (`[15:16:11] Windows
   reached a signed-in desktop; ending the offline first setup`). Mock: 5
   `AgentLinkTests` + `seemlessctl agent sync` against `proto/mock/system.json`.
   Bug found and fixed: after a host disconnect, the service's next
   unprompted write could block the host port for minutes (serial writes
   now gated on vioserial's HostConnected + 5 s timeout; docs/06). Not
   verified: flipping the Mac's own appearance while a VM runs (no system
   settings changed from here; the same code path ran with an injected
   value), the app's link (built, not clicked), DPI/locale/time zone
   (not applied yet), `secure_desktop` (always false).
2. WP5.1 ✅, WP5.2 ✅ and WP5.3 ✅ (2026-12-13): Zen runs on the real
   agent's window feed, and clicks and keys reach the clicked window
   (guest activation, round 4). WP5.4 ◐ (2026-12-14): covered windows
   show their own content through the atlas (tier 1); the owner's check
   with a Mac window between two Zen windows is still open. Next: WP4.5
   (clipboard). WP6.8 ◐ (2026-12-14): per-app hosts integrated with tier 1
   and re-checked on the VM; the default since 2026-12-14 (owner); still open: the
   owner's hands-on input check. WP6.8b ✅ (2026-12-14): real program
   icons and Store-app names (agent 0.0.11). Tier 1's "draw
   only what changed" waits for `seemlessctl bench`.
   Later (owner, 2026-12-14: "after other work"): check that Zen's
   screen-sized display request works on a viogpu3d VM ('Windows 11'); it
   was only tried on `wp42`, which stays at 800×600.
3. WP7.5, D3D12 (◐ 2026-11-24; note `docs/spikes/WP7.5-d3d12-host-backend.md`):
   - **Done:** vkd3d-proton (`osy` `neptune`) and MoltenVK v1.4.2 built
     from source by `build-deps.sh moltenvk vkd3d`, with H1–H4 patched in
     `patches/vkd3d-proton-npt/` and `patches/moltenvk/` (no capability
     bypass); the launcher sets `NPT_D3D12_LIBRARY_PATH` for DXMT.
   - **Ladder:** host rungs 1–3 pass (FL 11_0, SM 6.0). In a fresh guest
     (`build/wp75/root`), rungs 1–3 pass with DXBC; rung 3's frame equals
     the host reference byte for byte.
   - **DXIL (2026-12-13, WP7.6):** passes in the guest with host overrides
     `NPT_CAPSET_CAPS=0xf7 VKD3D_SHADER_MODEL=6_6`, with no Triton change
     (the runtime wanted more than SM 6.0). Making it honest (a real SM 6.x
     on the host, a capset patch) is part of WP7.6's stage 1.
   - **Open:** shared textures/heap import (rung 4), FL 12_0 / SM 6.x
     work, and pointing Venus at the same Vulkan driver. The route itself is
     up for the owner's choice (`docs/spikes/WP7.6-d3d12-metal4.md`).
4. S9 phase 0: E5 and E6 done (2026-11-28, see Done). Left: rerun REKA on a
   VM with viogpu3d. E2–E4 stay dropped: each installs Windows Steam in the
   guest, which the owner ruled out (S9 decision 1).
5. After WP4.2 (Zen): Z2 real window rectangles; Z3 input, focus, cursor
   shapes and the clipboard (Z3b, WP4.5); Z4 tier 1 atlas (S5, WP5.4); Z5
   window life and transients (with the minimised Dock tile's app-icon
   badge); Z6 per-app Dock icon, name and Cmd-Tab entry (WP6.8). Then M6
   and M7.
6. **Goal set by the owner (2026-11-24): Preview 1, a public GitHub release**
   with desktop mode and an experimental Zen mode. Its scope, order and
   owner gates are in `docs/09-roadmap.md` ("Preview 1"). From now on,
   that list decides what runs next.
7. **CI channels (Preview 1 P8)**, once Preview 1 is ready for testing:
   PR, nightly, beta and release builds like Endfield FineWine's, with no
   announcements outside GitHub. Spec in `docs/ci-plan.md`.
8. **Last, but before Preview 1 ships:** the open questions in
   `10-risks-licensing.md` (owner, 2026-11-24). Q10 is answered: MIT for
   our own code, upstream projects keep their own licences, and no ISO
   distribution. Still blocking a public release: Q11 (name), Q12 (agent
   CRT redistribution) and Q13 (how users get the guest drivers).

## Learned

- This Mac: M3, 4 performance + 4 efficiency cores, 24 GB, macOS 27.3,
  Xcode 27.3 beta, Swift 6.4.2.
- virglrenderer defaults to **D3DMetal** when `NPT_BACKEND` is unset; the
  launcher always sets it (`dxmt` by default).
- QEMU serves one client per QMP monitor; we run two (owner + controllers).
- This Mac's `xcode-select` points at the Command Line Tools: kit builds,
  but the app doesn't (no SwiftUI macro plugins). Run checks with
  `DEVELOPER_DIR=/Applications/Xcode-27.3.0-Release.Candidate.app/Contents/Developer`
  or switch with `sudo xcode-select -s` (owner's call).
- Homebrew's Rust (1.100.0) shadows rustup's on PATH. Seemless scripts find
  rustup's cargo themselves through `scripts/lib/rust-env.sh`: in
  `~/.cargo/bin` (rustup.rs, this Mac) or in Homebrew's `rustup` keg
  (GitHub's runners). Fix permanently by reordering PATH or
  `brew uninstall rust`.
- cargo-xwin's first Windows build downloads Microsoft's CRT/SDK and requires
  accepting Microsoft's licence: that is the owner's decision. Since
  2026-12-14 published agents use LLVM-MinGW instead (Q12); cargo-xwin is
  only `build-agent.sh --msvc`.
- UTM's build notes pin ANGLE to WebKit commit `6a7f464…` and need LLVM 15,
  pkg-config and the Metal toolchain (all checked by `bootstrap.sh`).

## Needs the owner's input

- FineWine runner Q1–Q9 answered 2026-12-14 (`docs/spikes/finewine-runner.md`
  §3): built in parallel, programs in the VM, shared VMs, the rest as
  recommended.
- Q8, Q11, Q12 and Q13 answered 2026-12-14 (`10-risks-licensing.md`):
  Pro; "Seemless"; published agent built with LLVM-MinGW (`gnullvm`);
  the app downloads UTM's signed Neptune drivers (built and checked
  against GitHub 2026-12-14). Where releases
  get NetKVM and vioserial: decided 2026-12-14 (downloaded from Fedora's
  virtio-win, built and checked against Fedora 2026-12-14).
- The self-signed release identity (`scripts/release/make-signing-cert.sh`,
  P1).

## Log

| Date | Session | Result |
|------|---------|--------|
| 2026-11-23 | Planning | Docs written; no spikes run |
| 2026-11-23 | Planning | Owner decision: D3D12 maps through MoltenVK (vkd3d-proton), D3DMetal optional only. Docs updated; S8 added |
| 2026-11-23 | Planning | Owner decision: begin now; write our own guest D3D12 driver if upstream's does not arrive (D3b, M7b added) |
| 2026-11-23 | WP0.1 | Scaffolding done; acceptance check passes (exit 0) |
| 2026-11-23 | S1 (in progress) | Owner decision: macOS 26 minimum (D10). Package, build scripts (deployment target 26.0), CI and docs updated |
| 2026-11-23 | S1 | Host stack builds and smoke-boots to firmware; 9 deviations recorded; renderer runtime unproven until S2 |
| 2026-11-23 | M1 + M2 (ISO-free) | VM runtime and image pipeline built; 53 tests; bugs found and fixed: blocking socket reads starving the concurrency pool, uncancellable waits, single-client QMP, recursive state description |
| 2026-11-23 | WP3.0 | VM manager app + `VMManager`, boot/firmware settings, media; 64 tests; firmware menu and wait verified by screendump |
| 2026-11-23 | S4 (partial) | Pipeline runs unattended to FIRSTBOOT_OK in ~5 min; fixed missing-findstr disk detection and pre-OOBE answer-file deletion; inventory saved |
| 2026-11-23 | WP2.3 | Default and gaming recipes from real inventory; verified by an after-recipe inventory; fixed a missing batch label that silently skipped recipe steps |
| 2026-11-23 | WP3.0 | Install profiles (Lean / Lean, with Xbox / Fat), required choices, About popover |
| 2026-11-23 | WP3.0 | Open in Seemless (installer hot-plug + guest launcher); lean recipes remove Edge |
| 2026-11-23 | S4 | Closed by the owner's check (auto-logon, policies, Open in Seemless); D8 decided |
| 2026-11-23 | S3 | D4 decided: own `ui/seemless` backend (dbus can't run GL on macOS); +6–10 ms over cocoa; Metal path unrun |
| 2026-11-23 | S8 | Verdict patch; KosmicKrisp the better base (510/578 vs 461/578 at FL 11_x) |
| 2026-11-23 | S2 (partial) | D12: UTM drivers attestation-signed, no test-signing; blocked by non-admin account bug |
| 2026-11-23 | Image fix | Account created as admin by SYSTEM before OOBE (OOBE ignored the Administrators group on 26300); FIRSTBOOT_OK on a fresh build; OOBE half awaits the owner |
| 2026-11-23 | S2 + main | Virtio-gpu reset abort fixed: first patch failed on a cold start (owner's crash report); revised patch resolves eglDestroyImageKHR at init; 4 cold boots + 10 resets clean |
| 2026-11-23 | D3a | Owner chose MoltenVK as the D3D12 Vulkan driver (S8 had recommended KosmicKrisp) |
| 2026-11-24 | WP3.2 (start) | Show Display opens a live desktop window for exported displays (fw: view and typing checked; window closes on VM stop); QEMU-window fallback kept. Zen → desktop when the last app window closes (mock-agent checked) |
| 2026-11-24 | Zen Z1 | Chrome-less per-window crop windows + QMP input, mock-agent driven; crop verified on fw; app layout refined |
| 2026-11-24 | WP3.1 | ui/seemless display backend patch + SeemlessKit receiver + `seemlessctl screenshot`; 3D desktop visible to agents (VM wp31) |
| 2026-11-24 | S9 | Steam-in-VM feasibility: pseudo-prefix design, shape A (Steam in VM) / B (cross-VM lsteamclient); experiments E1–E4 await owner |
| 2026-11-24 | S9 | Shape B chosen, E2–E4 dropped; E1 done (argv, lifetime = playing, Stop = SIGTERM); E5/E6 build stopped and deleted at owner's request, to run on WP4.2's VM |
| 2026-11-28 | S9 | E5: hot-added virtio-serial port, round trip p50 ~86–95 µs up to 4 KiB, ~2.2 ms at 64 KiB. E6: Steam redists installed via installscript runner (all exit 0; VC++ CRT lands as ARM64); REKA ran 4.5 min with no Steam client, but on WARP (`wp42` has no viogpu3d) |
| 2026-12-13 | Docs check | STATUS, roadmap and README checked against the source: stale "Not done" items rewritten, WP4.2/WP5.1/P2 marked done in the roadmap, CI failure on GitHub recorded (bootstrap can't find rustup on the runner) |
| 2026-12-13 | CI fix | rustup found in Homebrew's keg too (`scripts/lib/rust-env.sh`), runner `xcode-27` / Xcode 27.2, bootstrap fails on Command Line Tools; `check.sh` passes locally with Xcode 27.3. GitHub run 49168540260 then failed on Homebrew's wrapper layout (`bin/` scripts → `libexec/bin/` proxies); helper fixed for it; run 49173175032 (0e1bf6a) green |
| 2026-12-13 | WP5.2 | Session agent sends windows.v1 (snapshot + diffs from WinEvents) and applies SetWindowRect/WindowCommand/HitTest/PointerFocus; hit tests walk child windows (Explorer caption). wp42: Notepad, Explorer, Open dialog as separate Zen windows; owner confirmed Mac-only drags. Resize fixes (guest display sized to the Mac screen, learned app minimums, gap colour) not yet retried by the owner. Zen stays on: desktop handover returns to Zen when a program opens; next window focused on close. `agent windows`, `agent hittest` |
| 2026-12-13 | WP5.3 | Activate (SetForegroundWindow → empty SendInput → AttachThreadInput, then wait for thread activation, top of z-order and one DWM frame), Deactivate (hidden sink window), ForegroundChanged, CursorShape (tag 56). Host waits for Activated before each press, drops refused presses, releases held keys/buttons on focus loss, syncs modifiers, native cursors. wp42 test script (Notepad under Explorer) passes twice; DwmFlush found needed (3/8 wrong-window clicks without). Tools 0.0.8. `agent activate`, `agent deactivate` |
| 2026-11-23 | S6 | Suspend = guest hibernate (QEMU snapshot/migrate blocked by virgl, nvme, usb-audio); hibernate not yet validated; admfix boot-damaged by repeated hard resets |
| 2026-11-23 | WP7b.0 | Trigger not fired: upstream Triton ships a D3D12 UMD; D3D12 work is host-only (WP7.5, vkd3d-proton dylib) |
| 2026-11-23 | S2 (partial) | Renderer runs (DXMT D3D11, FL 11_1, DWM accelerated); D12 confirmed in guest; QEMU aborts on virtio-gpu reset (eglDestroyImageKHR unresolved) |
| 2026-11-23 | WP4.1 | Protocol, Swift/Rust codegen without protoc, framing, handshake, AgentClient, mock agent; 22 Swift + 9 Rust tests |
| 2026-11-24 | WP5.1 | `windows-model`: classification, rules.toml, tracker emitting protocol messages; 10 synthetic app dumps classify as expected (33 tests); Win32 enumerator not built |
| 2026-11-24 | WP7.5 (◐) | vkd3d-proton + MoltenVK built from source with H1–H4 patches; `NPT_D3D12_LIBRARY_PATH` wired; ladder rungs 1–3 pass on host and in a guest with DXBC (rung 3 = host reference); guest DXIL blocked by Triton's SM 5.1 caps |
| 2026-11-24 | P2 (WP3.4, WP3.2, WP3.5 part) | First-run flow builds and starts Windows with the 3D driver (licence accepted by the owner in the window); Notepad typing, resize → guest resolution, full screen, Ctrl-Alt-Delete verified by screenshots; audio device present in Windows and heard by the owner |
| 2026-11-24 | P1 (◐) | Release packaging: self-contained app, otool audit, hardened-runtime signing (ad-hoc here), notices, source offer. Then (owner: build from source) QEMU/swtpm libraries from pinned source for macOS 26, QEMU without gnutls/SDL/libusb/zstd; audit clean, relocated app boots firmware; Developer ID run left to the owner |
| 2026-11-24 | WP4.2 | Rust service + session agent over vioserial; `agent info` returns real GuestInfo from Windows (VM wp42); session agent reached through the pipe. First build failed to start in Windows (VCRUNTIME140.dll missing): CRT now static |
| 2026-11-24 | WP4.3 | Guest tools ISO + `seemlessctl tools update`: agent 0.0.1 → 0.0.2 in place on VM wp42, service survives sign-out; every image build installs the agent by default; fixed usb-bot hot-plug (needs `attached`) |
| 2026-11-24 | WP4.4 | System messages (session state, time, shutdown, theme) + host AgentLink: offline first setup ends at the signed-in desktop (15 s on wp42), agent-first graceful stop; fixed a host-port write that blocked after a host disconnect |
| 2026-11-24 | WP2.7 | Experimental WacOS desktop as a VM setup option: guest downloads the pinned official release after first setup and installs it; menu bar and Dock replace the taskbar on VM wacos-test; Zen off for WacOS VMs |
| 2026-11-24 | Network + quarantine | Machine-menu network switch (QMP `set_link`), offline first setup for image-built VMs, and quarantine (per-connection switches; off = no device). Verified on Windows 11 and a quarantined firmware boot; 203 Swift tests |
| 2026-12-13 | WP6.8 | Per-app host processes designed (docs/05, D14) and built (kit relays/plan/bundles + tests, `ZenBroker`, host mode); checked with a two-program mock agent on a firmware VM. Agent `GetIcon` left as WP6.8b |
| 2026-12-14 | WP5.4 (cont.) | Agent 0.0.10: moving/resized/cleared windows withdrawn before the present, `shown:false` before the overlay goes; `agent atlas --check-pixels` (1670 frames, no window read as another's colour); acceptance re-run on both Zen paths; "Mac window between" left to the owner (no screen permission) |
| 2026-12-13 | WP5.4 | Tier 1 atlas: `capture` crate (allocator, readiness, WGC/D3D11 overlay thread), `atlas.v1` (`SetAtlas` lease, full-layout `AtlasFrame`), host `ZenAtlas` sources + display growth; two overlapping live windows drawn from their slots in Zen on VM "Windows 11"; agent 0.0.9; Mac screen not seen |
| 2026-12-13 | S5 | WGC works on viogpu3d (borderless, no prompt); no second scanout (single-head driver; head 1's size takes over head 0); atlas proven as a click-through overlay on scanout 0 at 1080p and 4K, ~0.4 ms GPU per window copy, 73–75 presents/s; no alpha through the scanout; D5 decided, docs/05 revised |
| 2026-12-13 | WP7.6 (phase 1) | Decision note D3a vs D3D12 → Metal 4 vs hybrids; guest DXIL passes (FL 12_1 / SM 6.6, rung 3 = host reference) with `NPT_CAPSET_CAPS=0xf7 VKD3D_SHADER_MODEL=6_6`, no guest-driver change; owner to choose the route |
| 2026-12-13 | WP7.10a | Owner chose D3c (DXMT D3D12 → Metal 4, Apple's converter). Upstream DXMT D3D12 merged into UTM's pin and built natively in one umbrella (`build/wp76/prefix`); host ladder rungs 1–3 pass (DXBC and DXIL, = vkd3d-proton reference); D3D11 suite unchanged (181/181); gap list in WP7.6 note §7 |
| 2026-12-14 | Tooling | `build-app.sh` signs development builds with a stable identity (`SEEMLESS_SIGN_IDENTITY`, else Seemless Self-Signed, else Apple Development, else ad-hoc) so the Keychain's Always Allow for the Windows password survives rebuilds; ad-hoc signatures pin the binary's hash and asked for the login password after every build |
| 2026-12-14 | Coordination | check.sh green again (285 Swift, 99 Rust): regenerated stale `seemless.pb.swift`; THIRD_PARTY: DXMT upstream row given its licence-files/in-app cells, DirectX-Headers moved to "In use" (build time only); docs/09 WP5.3 ✅ and WP6.8 row updated |
| 2026-12-14 | WP6.8 | Per-app hosts get a per-VM toggle (VM ▸ Show Programs as Separate Mac Apps, `zenAppHosts` in `display.json`, off by default); `SEEMLESS_ZEN_HOSTS=1`/`0` overrides; 2 kit tests; menu not visually checked |
| 2026-12-14 | WP6.8 | Owner: per-app hosts are the default (`zenAppHosts` on when missing; the toggle turns them off per VM). Game Porting Toolkit item removed from owner input (no Rosetta, D3c) |
| 2026-12-14 | Licensing | Owner answered Q8 (Pro), Q11 ("Seemless"), Q12 (published agent via LLVM-MinGW `gnullvm`, no Microsoft CRT), Q13 (app downloads UTM's signed drivers, pinned + hashed). Deferred: Zen screen-sized display check on a viogpu3d VM |
| 2026-12-14 | WP7.10c | `seemlessctl bench d3d12` (guest via a FAT32 disk + QMP typing, host via dlopen), `bench compare/show`, 25 kit tests; baseline vkd3d-proton + MoltenVK in guest wp75 and on the host, plus the DXMT umbrella on the host (`docs/bench/`); guest submit 0.15 ms vs host 0.037 ms; DXMT records 3–4× cheaper, PSO creation slower |
| 2026-12-14 | WP6.8 | After WP5.4, on the real 'Windows 11' VM (agent 0.0.10): Notepad and Explorer as two hosts (`notepad.exe`, `explorer.exe`, separate Foreground apps), minimise/restore from the Dock and from the guest (Win+Down, Alt+Tab), close → host quits, Seemless quit → hosts quit; default single-process path unchanged. Still opt-in: clicks/typing through a host not tried on a real guest |
| 2026-12-14 | WP6.8b | Agent 0.0.11: `GetIcon` (shell image factory, package logo for Store apps via AUMID, stored-deflate PNG, cache of 32), Store apps keyed by their own exe instead of ApplicationFrameHost.exe; broker prefetches icons before a host's first launch; `seemlessctl agent icon`. 'Windows 11': Notepad, Explorer, Calculator, Terminal as four hosts with their real bundle icons |
| 2026-12-14 | Q13 | App downloads UTM's signed viogpu3d v0.6 (pinned URL + SHA-256 in kit and versions.lock), resumable, verified, installed into `<root>/guest-drivers`; `seemlessctl drivers`; welcome-flow download step with offline error; audit fails on bundled drivers; 13 tests with a local fixture server; check.sh green. GitHub download checked with the owner's OK (app first run + CLI) |
| 2026-12-14 | Agent robustness | Agent 0.0.12: guest never sleeps (power plan at every service start + firstboot, D15), session agent elevated with the linked token (D16), host-port reopen fixed/logged. Idle hang was display-off, not sleep. Elevated Notepad resizes; control without elevation fails |
| 2026-12-14 | WP7.10b (part 1) | DXMT umbrella runs D3D12 in guest wp75 through patched Neptune, DXIL claimed from the library's export (min SM 6.1 bisected, airconv honest at 6.1), no overrides; fixes: wave caps, no aborts on guest calls, PSOs without input layout; converter loader with airconv fallback + tests; guest bench frames = host, device 41 vs 106 ms (vkd3d), batch 16–39% faster; host unchanged; check.sh green. Part 2 waits for the owner's converter install |
| 2026-12-14 | WP7.10b | Owner installed Apple's Metal Shader Converter 4.0.4 (`/usr/local/lib/libmetalirconverter.dylib`) and decided to **bundle** it in Seemless.app next to `libdxmt-native.dylib` (owner: "Bundle it"); packaging and THIRD_PARTY row are WP7.10b part 2 |
| 2026-12-14 | WP7.10d | Metal 4 submission for DXMT's D3D12 (patch 0003): ladder passes host + guest, validation clean; slower than Metal 3 on 10k-draw lists (+6%/+39% DXIL/DXBC host); owner: Metal 4 is the default, Metal 3 is the per-VM setting "Direct3D 12 submission" (app, `vm set --d3d12-submission`; no environment switches); one kernel panic from a reverted residency-set experiment (note §9); check.sh green; owner D17, no environment switches: Metal 4/3 is the per-VM setting "Direct3D 12 submission" (app picker, `vm set`), QEMU/bench host drop inherited renderer variables, DXMT overrides removed (patch 0004), bench `--env` → typed options; check.sh green (309 Swift, 121 Rust) |
| 2026-12-14 | WP7.10b (part 2) | DXIL through Apple's Metal Shader Converter 4.0.4 (patch 0005): SM 6.6 + 16-bit, shadow descriptor heaps, vertex fetch, compute; host + guest ladder and new sm66 compute check pass; host DXIL batch −7%, DXIL PSO creation +24–46% (no cache yet); pin + THIRD_PARTY in-use row + docs/10 Q14; bundling waits for DXMT D3D12 in the app's stack; check.sh green |
| 2026-12-14 | App stack | DXMT umbrella built by `build-deps.sh dxmt` is the app's D3D12 (per-VM fallback vkd3d-proton); `build/prefix` rebuilt (dxmt + virgl) in an arranged window; Apple's converter bundled unmodified (pinned hash, audit exception, Apple signature kept); D3D11 181/181, ladder + sm66 pass on host and guest; package audit 0 problems; check.sh green |
| 2026-12-14 | WP7.10e (part) | In-memory D3D12 pipeline cache (patch 0006): host PSO repeat −99%, variant −91–94%, rest unchanged; Metal 4 gap profiled (DXIL at parity, DXBC/airconv fragment argument emission); tiled tier 2 and persistent cache left; check.sh green |
| 2026-12-14 | D17 (Zen) | Zen/app-host environment switches → settings: per-VM `zenAtlas` + Zen scale from display scaling (`display.json`, VM menu, `seemlessctl zen`), app-wide `developer.json` (Settings ▸ Developer, `seemlessctl developer`: stats, mock-agent socket, test script, host minimise test); hosts get them in `AppHostLaunch`; 8 kit tests; UI not visually checked |
| 2026-12-14 | Owner decisions | (1) Releases download virtio-win's signed NetKVM + vioserial on first run (pinned, SHA-256, like Q13); (2) Q7: Microsoft runtimes (WebView2, VC++, DirectX) downloaded in the guest during setup; (3) Q9: no App Sandbox for now; (4) keep Metal 4 the default, profile its 10k-draw gap in WP7.10e; (5) build `seemlessctl bench zen`, then draw only changed windows with before/after; (6) signing flags on build-app.sh/package-release.sh, variables kept |
| 2026-12-14 | Tooling | Signing flags (owner: add flags, keep variables): `build-app.sh --sign-identity/--keychain`, `package-release.sh --sign-identity/--keychain/--notary-profile`, `make-signing-cert.sh --keychain`; flags win over the variables; release.md and CLAUDE.md updated |
| 2026-12-14 | Q13 (virtio-win) | Releases also download Fedora's virtio-win 0.1.302-1 RPM (283 MB, pinned SHA-256) and keep only w11/ARM64 NetKVM + vioserial; per-release records and welcome lines; `drivers status/fetch --release`; `--virtio-drivers-url`; 7 tests with an RPM-shaped fixture; clean-root app run against a local copy. Real download from Fedora checked with the owner's OK (51 s, verified, installed) |
| 2026-12-14 | Q12 (agent toolchain) | Published agent built with LLVM-MinGW 20261202 (`aarch64-pc-windows-gnullvm`, pinned + SHA-256, `bootstrap.sh --fetch-llvm-mingw`); `build-agent.sh --msvc` keeps cargo-xwin locally; import check in the script; live checks on 'Windows 11' (info, windows, programs + icons, atlas pixel A/B) match the MSVC build; check.sh green |
| 2026-12-14 | Tools update hang | Cause: QEMU virtio-serial detached a throttled port's half-sent buffer on close, so the guest's write IRP never completed (agent silent, then "Access is denied" on the port until a VM reset). `patches/qemu/0003` returns it; host `tools update` waits for the old agent to stop (`ToolsUpdateWatch`) and retries a fresh Hello; agent logs a stuck write. wp42: old stack hung at cycle 3 (twice); patched: 30/30 + 10/10 forced updates with `agent info` hammering. `build/prefix` rebuilt with 0003 (smoke OK; wp42 10/10 updates, 15/15 `agent windows`) |
| 2026-12-14 | Zen bench | `seemlessctl bench zen` (one Zen session per run, `--zen-bench-out` samples, `ps` CPU incl. WindowServer, `zenbench.exe`), 15 kit tests; Zen draws only windows whose crop changed (GPU compare against the last presented crop): presents −60 % (w1) / −89 % (w4, 1 live), Seemless CPU −24 % (w4l1), WindowServer within noise (interleaved 3+3 runs); baselines `docs/bench/2026-12-14-zen-*`; agent goes silent after ~3 windows.v1 clients without QEMU 0003 |
| 2026-12-14 | Q7 (runtimes) | Agent 0.0.14 service downloads WebView2, VC++ ARM64/x64 and DirectX from Microsoft's URLs in the guest (HTTPS, Microsoft hosts only, Authenticode `O=Microsoft Corporation`, offline retry from 2 min), reports `GuestInfo.runtimes` (host-validated); wp42: offline retry seen, DirectX downloaded and installed on ARM64; docs/06, docs/10 updated |
| 2026-12-14 | System sounds | Windows' own sounds off by default (agent 0.0.16, per-VM setting, recipes); checked on 'Windows 11' via registry dumps and captured audio, not by ear; check.sh passes |
| 2026-12-14 | FineWine runner (design) | FineWine source and install read (no changes): runner is per-prefix `runtimeID`, runtime format is Wine-only, launch needs the exe in `drive_c`, Steam uses only bridge runtimes, GPL-3.0. Design `docs/spikes/finewine-runner.md`: FineWine `kind: runner` contract, `seemless-finewine-runner` + app broker, agent `process.v1`, install-in-guest; D18 Provisional, WP6.9 proposed, owner Q1–Q9. No code, no probe |
| 2026-12-14 | FineWine runner (decisions) | Owner answered Q1–Q9 (Q1 "Yes, in parallel", Q2 install in VM, Q3 shared VMs, Q4–Q9 as recommended); note §3 records them; runner contract v1 pinned (§2A: format 3 schema, prefix/program fields, argv, commands, exit statuses, result file, signals, contract test); D18 Decided except the unelevated guest launch (Provisional); WP6.9 split into Track S (Seemless) and Track F (FineWine) in parallel. No code |
| 2026-12-14 | WP6.9 Track S | Agent 0.0.17 `process.v1` (unelevated via Explorer as parent, proven; DACL/label and packaged-app fixes found on the VM), kit `GuestProcesses` + `FineWine/`, `seemless-finewine-runner` in the bundle, `seemlessctl agent launch`, `finewine install-runner|uninstall-runner|status|broker`, app broker and Settings ▸ General ▸ FineWine; contract test with fixtures; on 'Windows 11' exit 7, Notepad as its own Mac app, close → 0, SIGTERM → 143; D18 Decided in full; check.sh passes; nothing checked by eye |
| 2026-12-14 | WP6.9 joint check (headless) | FineWine branch built; its `RunnerLiveTests` (real PrefixService, throwaway data) against the bundled runner on 'Windows 11' from stopped: targets, 21 programs, exit 7 (result + FineWine log), Force Shut Down → 137 and nothing left in the guest; Notepad via the runner as its own Mac app, closed → 0; Steam tools unchanged; runner unregistered, VM stopped. FineWine GUI not launched (shares installed app's prefs/URL handler), no screenshots (no Screen Recording permission) |
| 2026-12-15 | Guest tools in release + tools CD | Release bundles agent 0.0.18 + setup exe + ISO (audit, notices); every New VM path waits for drivers; app installs a tools CD (agent + downloaded drivers) into VMs without an agent via `\Seemless\Launcher` once per tools version; `tools install`, Install Seemless Tools; owner's 'Windows 11' got agent + NetKVM/vioserial/viogpu3d by itself at start (9 s after the CD), `agent info` answers |
| 2026-12-15 | Release audit fix + reinstall | `audit-bundle.sh`'s two `strings … \| grep -q` checks failed under `pipefail` (grep -q closes the pipe → SIGPIPE): the 0006 check reported a patched QEMU as unpatched, and the debug-automation check would have passed a debug app. Now `grep … >/dev/null`. The audit then caught a real race: another session's debug `build-app.sh` overwrote `build/app/Seemless.app` between `--release` and packaging. Rebuilt with nothing else building: audit 0 problems; installed in /Applications: QEMU has 0006, app has no automation, guest tools 0.0.19 |
| 2026-12-15 | WP6.9c runner byte channels | `channel.v1` built: runner `channel`, kit `GuestChannels` (QMP hot-add, `/tmp/seemless-<uid>/chan/`, limit 4, quarantine 126), agent 0.0.20 `PrepareChannel` (vioserial ACL blocked unelevated programs). wp42: unelevated echo 2000×16 B / 2000×4 KiB byte-exact, p50 102/89 µs; restart in the same QEMU needs another `channel`. Through the app: stopped VM → channel in 14 s, same echo passes; check.sh passes |
| 2026-12-15 | Automatic tools updates | kit `ToolsAutoUpdate` (version rule by numbers, never downgrade, per-VM flock, backoff 2→120 min), `AgentPresence` + `holdsChannel` (update over Zen/runner connection, `expectRestart` keeps Zen), record fields `lastError`/`updateFailures`/`nextUpdateAttempt` for every install/update; app status + Info rows, runner/broker update first, `vm run --tools`, `tools info` error/retry. p2 'Windows 11' (snapshot, restored): `vm run` 0.0.17→0.0.19 at boot (before sign-in) in 9 s; `finewine broker --tools` 0.0.19→0.0.20 over its held connection, then `channel` went on; manual `tools update` with older tools refuses to downgrade. Drivers stay out of the automatic path. Found: the first `PrepareChannel` after hot-adding a new port fails (os error 433), a repeat works |
