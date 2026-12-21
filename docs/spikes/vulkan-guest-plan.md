# Vulkan for Windows guests: plan (2026-12-20)

Planning note, no product code. Asked for by the owner after Rainbow Six
Extraction (x64, Vulkan only: imports `vulkan-1.dll`, no D3D DLL) stopped
about 45 s in. Owner question while this was written: "map the Vulkan calls
through KosmicKrisp? Is that reasonable?" Answer: yes, and this note now
recommends it (§3).

Facts here were checked today on the owner's VM 'Windows 11' (Seemless.app in
/Applications) and on this Mac, unless marked "by reading". Guest checks were
read-only: an unelevated PowerShell started by the FineWine runner's
`launch`, with a C# probe written to `%TEMP%\slvkp.ps1` in four pieces (the
runner refuses an `--arg` over 4096 bytes). Host checks used a 60-line C
probe that dlopens one driver and calls it directly (scratch, not in the
repo).

This note contradicts `docs/04-graphics.md` ("API coverage plan", "D3D12
via MoltenVK" bullets) in four places, listed in §8. 04 is not edited here
(another session is editing docs in this checkout); the work package fixes it.

## Headline gaps

Two gaps stop Vulkan games today. Both have the same cause and the same fix.

1. **No `VK_KHR_swapchain`: Vulkan apps cannot present.** Rainbow Six
   Extraction needs `VK_KHR_swapchain`, `VK_KHR_swapchain_mutable_format` and
   `VK_EXT_swapchain_colorspace`. It crashed again about 60 s into a fresh run
   (Ubisoft's dialog says nothing useful; STATUS.md, Extraction section).
2. **Vulkan 1.2, not 1.3.** Apps that ask for 1.3 get 1.2.0.

Why the Windows Venus ICD has no swapchain:
- **It is not the KMD or a present path that is missing.** In UTM's fork
  the guest Venus driver turns off swapchain, swapchain_mutable_format,
  swapchain_maintenance1 and incremental_present as one group. It does this
  when the host driver cannot import a signaled SYNC_FD semaphore (§1 has
  the code path). The same flag turns off `synchronization2`, which caps
  the device at 1.2 (gap 2).
- The host driver today is MoltenVK, which has no SYNC_FD import (§1
  table). KosmicKrisp has it (§3).
- The present path behind the swapchain is in the guest: Mesa's Win32 WSI.
  It does not go through the KMD's own present. Venus provides no D3D12
  queue, so the WSI takes the CPU path: copy each frame into a GDI DIB
  section and blit it into the window (§5). DWM composes that window like
  any other, so Zen's capture (WGC and the atlas) sees the presented frames
  without new capture code. That is by reading; rung G9 checks it. Cost is
  a CPU copy per frame (rung G10).
- `VK_EXT_swapchain_colorspace` is an instance extension, and today's 15
  instance extensions already include it (x64 and ARM64 test exe,
  2026-12-20: also `VK_KHR_get_surface_capabilities2`,
  `VK_EXT_surface_maintenance1`). Not a gap. In Mesa it comes with the
  common WSI, not with the semaphore flag.

The x64 path is not a gap. The other session's test exe (LLVM-MinGW, x64
and ARM64 builds, started with the runner's `run-file`) gave the same
results on both:
- `VK_KHR_surface` + `VK_KHR_win32_surface` among 15 instance extensions;
- the Venus device, 1.2.0 when 1.3 is asked;
- 107 device extensions, no swapchain;
- `vkCreateDevice` works; 4 queue families.

So x64 apps reach `vulkan_virtio_ec.dll` and work up to presentation.

## Summary

- Guest Vulkan already exists: UTM's viogpu3d package ships a Venus ICD.
  Apps find a "Virtio-GPU Venus (Apple M3)" device.
- It is **not usable for games**: the device has **no `VK_KHR_swapchain`**,
  so nothing can present. It reports Vulkan **1.2** to apps that ask for
  1.2+ (1.1 to apps that ask for 1.1, which is what today's first probe did).
- Both come from one host gap: **MoltenVK cannot import or export SYNC_FD
  semaphores/fences**. UTM's guest Venus turns off swapchain and
  `VK_KHR_synchronization2` (needed for 1.3) without them.
- **KosmicKrisp (Mesa 26.3.1, the S8 build) has exactly that**, unmodified:
  SYNC_FD import+export, `VK_KHR_external_semaphore_fd`/`_fence_fd`,
  `VK_EXT_external_memory_host`, device 1.4. With it the guest should get
  swapchain, sync2 and 1.3/1.4 with no guest driver change (by reading).
- Venus today loads **our** MoltenVK (by dlopen leaf name), not Homebrew's,
  in both the prefix and the bundle. 04 is wrong about that.
- Recommendation: Venus on KosmicKrisp, chosen by a per-VM typed setting
  ("Vulkan driver": KosmicKrisp default, MoltenVK fallback), passed to the
  renderer as an app-set path. Proposed package WP7.11 (§7).
- For Extraction: the missing swapchain is enough to explain its stop
  (being confirmed in another session; this note does not run the game).

## 1. What is there now, end to end

### Guest

- ICD: viogpu3d's INF registers
  `HKLM\SYSTEM\CurrentControlSet\Control\Class\{4d36e968-…}\0000\VulkanDriverName`
  = `…\viogpu3d.inf_arm64_d82a748c2182dc52\virtio_icd.json` (api_version
  1.4.340, library `vulkan_virtio.dll`). The folder has `vulkan_virtio.dll`
  (small aa64, likely an ARM64X forwarder), `vulkan_virtio_arm64.dll` (aa64)
  and `vulkan_virtio_ec.dll` (x64 machine type, ARM64EC). Same layout as
  `neptune_umd*.dll`, which is how x64 D3D apps work. No x86 DLL, no
  `VulkanDriverNameWow`: **32-bit Vulkan apps get no device.**
- Source: UTM's Mesa fork `osy/virtio-win-mesa` `neptune`
  (`win-umd-mesa` in `scripts/versions.lock`, `68b837c`, 2026-11-17). The
  shipped binary is UTM's signed build (Q13), so its revision may differ;
  the reading below uses the pin.
- Loader: Microsoft's `System32\vulkan-1.dll` (instance version 1.3.301).
- STATUS.md's Extraction entry says the guest had no ICD
  (`HKLM\SOFTWARE\Khronos\Vulkan\Drivers` empty). That key is empty, but
  the loader also reads the display adapter's `VulkanDriverName`, which is
  set. The device is found.

Probe results (ARM64 PowerShell, 2026-12-20):

| App's `apiVersion` | Device reports |
|---|---|
| 1.0, 1.1 | 1.1.357 |
| 1.2, 1.3, 1.4 | 1.2.0 |

107 device extensions. Present: dynamic_rendering, timeline_semaphore,
buffer_device_address, descriptor_indexing, maintenance1–7, robustness2,
extended_dynamic_state1–3, host_image_copy, external_memory_win32,
win32_keyed_mutex. **Absent: `VK_KHR_swapchain`, `VK_KHR_synchronization2`,
`VK_EXT_transform_feedback`**, and external semaphore/fence win32.

### Why swapchain and sync2 are missing (by reading the fork)

`src/virtio/vulkan/vn_physical_device.c` (pinned fork):
- `vn_physical_device_init_external_semaphore_handles` asks the host for
  `VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT` properties, only if the
  host lists `VK_KHR_external_semaphore_fd`.
- `vn_physical_device_get_native_extensions`, under `VN_USE_WSI_PLATFORM`:
  `KHR_swapchain` (and incremental_present, swapchain_maintenance1, …) only
  `if (renderer_sync_fd.semaphore_importable)`.
- `vn_physical_device_get_passthrough_extensions`:
  `can_sync2 = renderer_sync_fd.semaphore_importable` on WSI platforms.
- `vn_physical_device_init_properties`: "Clamp to 1.2 if we disabled
  VK_KHR_synchronization2 since it is required for 1.3."

The host side of that import is small. virglrenderer's
`vkr_dispatch_vkImportSemaphoreResourceMESA` (`src/venus/vkr_queue.c`)
only ever imports a *signaled* payload: `vkImportSemaphoreFdKHR` with
`SYNC_FD`, `fd = -1`, temporary. So the host driver needs SYNC_FD import
that accepts -1, nothing more, for swapchain and sync2.

### Protocol

Venus over virtio-gpu (capset venus). Host capset
(`build/src/virglrenderer/src/venus/vkr_renderer.c`): `vk_xml_version`
1.4.343, `VK_MESA_venus_protocol` spec 4. The guest caps at 1.3 only when
that spec is below 3, so 1.4 is allowed by the protocol.

### Host: virglrenderer Venus

- Built with Venus on: `scripts/build-deps.sh` `build_virgl`
  (`-Dvenus=true -Dneptune=true -Drender-server-worker=process`),
  `utmapp/virglrenderer` `macos-next` `dd0652b` + `patches/virglrenderer/`.
  `vulkan-dload` defaults to true (`meson_options.txt`), so libvulkan is
  dlopened, not linked.
- QEMU device: `QEMUCommand.swift:413/416`
  `virtio-ramfb-gl,hostmem=8G,blob=true,venus=true,neptune=true,max_outputs=2`.
  Venus is on for every VM today.
- Driver loading, `src/venus/vkr_library.c` `vkr_library_load`: dlopen by
  leaf name, first hit wins: `libvulkan.dylib`, `libvulkan.1.dylib`,
  `libMoltenVK.dylib`. No path, no setting.
- macOS memory: UTM emulates dma_buf. `vkr_physical_device.c`:
  `is_dma_buf_emulated = !EXT_external_memory_dma_buf &&
  !KHR_external_memory_fd && EXT_external_memory_host`; allocations are shm
  imported with `VK_EXT_external_memory_host` (`vkr_device_memory.c`), and
  the host advertises `VK_EXT_external_memory_dma_buf`/`_fd`,
  `image_drm_format_modifier` and `queue_family_foreign` to the guest
  itself. There is no emulation for external semaphores or fences.
- Version: `vkr_physical_device_init_properties` passes the driver's
  `apiVersion` through, capped at 1.4. `vkr_instance.c` raises the guest's
  requested instance version to at least 1.1.

### Which Vulkan driver Venus loads

- Bundle: `virgl_render_server` has `LC_RPATH @executable_path/../Frameworks`,
  `libvirglrenderer.1.dylib` has `@loader_path`. Leaf-name dlopen searches
  LC_RPATH. `Contents/Frameworks` has `libMoltenVK.dylib` and no libvulkan,
  so Venus gets **our MoltenVK**. `scripts/release/bundle_stack.py` already
  bundles it for this reason (`DLOPENED`: "vkd3d-proton,
  @loader_path/libMoltenVK.dylib; venus by leaf name"). The release audit
  passes, and Venus works in release builds: today's guest probe ran on the
  /Applications bundle.
- Prefix (`build/prefix`): `QEMUCommand.environment` sets
  `DYLD_FALLBACK_LIBRARY_PATH=build/prefix/lib:<ANGLE lib>`, which replaces
  the default fallback (`/usr/local/lib:/usr/lib`); `/opt/homebrew/lib` is
  never searched. `build/prefix/lib` has `libMoltenVK.dylib` and no
  libvulkan, so the prefix also gets our MoltenVK. (Homebrew's
  `libvulkan.1.4.363` and `libMoltenVK.dylib` exist in `/opt/homebrew/lib`
  but are not reached.) Before WP7.5 put MoltenVK in `build/prefix/lib`,
  Venus found no driver at all in the prefix layout, by reading.
- Not proven at runtime: two tries to catch a Venus render worker with
  `lsof` while the probe ran found none (the worker is short-lived or named
  differently). The device's patch level, 357, matches the Vulkan-Headers
  our MoltenVK is built with (`mvk-vulkan-headers`, `VK_HEADER_VERSION
  357`). WP7.11 step 1 proves it with a held-open guest probe.

### Host driver facts (C probe, this Mac, M3, macOS 27)

| | MoltenVK 1.4.2 (`build/prefix`, patched) | KosmicKrisp (Mesa 26.3.1, `build/s8/kk-prefix`) |
|---|---|---|
| Device `apiVersion` (app asks 1.4) | 1.4.357 | 1.4.363 |
| Binary semaphore SYNC_FD features | **0** | **import + export** |
| Fence SYNC_FD features | **0** | **import + export** |
| `VK_KHR_external_semaphore_fd` / `_fence_fd` | no / no | yes / yes |
| `VK_EXT_external_memory_host` | yes | yes |
| `VK_KHR_external_memory_fd` (would switch off UTM's shm emulation) | no | no |
| `VK_KHR_synchronization2` | yes | yes |
| `VK_EXT_transform_feedback` | no | no |
| Portability driver (`VK_KHR_portability_subset`) | yes | no (conformant) |
| Device extensions | 130 | 145 |

KosmicKrisp gets SYNC_FD from Mesa's common runtime: its `kk_sync_type`
has no `import_sync_file`, but the binary type wrapped around it
(`vk_sync_binary`, `src/vulkan/runtime/vk_sync_binary.c`) imports a sync
file, and `vk_sync_import_sync_file` handles `fd == -1` by signalling.
That is exactly the import Venus makes. Real sync-file fds (not -1) are
not supported by it, and Venus never sends them for this path.

## 2. Why the device reports 1.1 or 1.2, and what 1.3+ takes

- 1.1 is not a limit. MoltenVK reports the *instance's* requested version
  as the device version (`MVKDevice.mm:2419`,
  `_properties.apiVersion = getInstance()->getAPIVersion()`), and Venus
  creates the host instance at the guest app's version (at least 1.1).
  The first probe passed 1.1 or none; an app asking 1.2+ gets more.
- 1.2 is the fork's clamp for missing `synchronization2` (§1), caused by
  MoltenVK's missing SYNC_FD import.
- To expose 1.3: SYNC_FD import on the host (KosmicKrisp has it; MoltenVK
  would need a virglrenderer emulation, §3), plus the 1.3 features the
  guest passes through (dynamic_rendering, maintenance4, … already there).
- To expose 1.4: also protocol spec ≥ 3 (have 4) and the 1.4 features; both
  drivers claim 1.4. Not needed for Extraction-class games, which need 1.2
  or 1.3 and a swapchain.
- The ICD JSON's `api_version` (1.4.340) is not a cap here; the loader uses
  the device's.

## 3. Driver choice: KosmicKrisp for Venus, MoltenVK as fallback

### Recommendation

Use **KosmicKrisp** as Venus' driver by default. Keep **MoltenVK** as a
per-VM fallback. Reasons:
1. KosmicKrisp unmodified closes the swapchain/sync2/1.3 gap. MoltenVK
   needs our own semaphore emulation in virglrenderer first.
2. It is a conformant Vulkan 1.4 driver (conformance 1.4.6.2 in
   `kk_physical_device.c`), not a portability driver; S8 found it the better
   base too (510 vs 461 vkd3d-proton tests at FL 11_1 vs 11_0).
3. The reason to share one driver with vkd3d-proton (04, D3a) is gone: D3c
   moved D3D12 to DXMT on Metal 4; vkd3d-proton is a fallback only. MoltenVK
   is deprecated upstream (D3c rationale, 2026-11-25).

This reverses D3a's driver choice *for Venus only*. D3a/D3c stay as they are
for D3D12. It needs an owner decision (proposed D22 below).

### What MoltenVK would need instead

A virglrenderer patch that emulates SYNC_FD semaphore import when the
driver lacks it: list `VK_KHR_external_semaphore_fd` to the guest, answer
`vkGetPhysicalDeviceExternalSemaphoreProperties(SYNC_FD)` with
import (+ export) features, strip the extension before `vkCreateDevice`
(as the dma_buf emulation does), and make `ImportSemaphoreResourceMESA`
signal the semaphore with an empty `vkQueueSubmit` instead of
`vkImportSemaphoreFdKHR`. Fences likewise for export. That is our code to
own and get right for every queue; with KosmicKrisp it is Mesa's tested
code. Keep it as plan B if KosmicKrisp fails the ladder.

### How the driver is chosen (D17)

No environment switches and no Vulkan loader:
- Patch `vkr_library_load` (`patches/virglrenderer/000N`) to dlopen an
  absolute path the app gives, falling back to today's leaf names when none
  is given. Today Neptune already takes app-set paths this way
  (`NPT_D3D11_LIBRARY_PATH` etc., set in `QEMUCommand.environment`).
  The new name (say `VKR_VULKAN_LIBRARY_PATH`) must be added to
  `QEMUCommand.rendererVariablePrefixes` so a user's own value never reaches
  QEMU. Add `VK_` there too: no loader is involved today, but
  `VK_ICD_FILENAMES`/`VK_DRIVER_FILES`/`VK_LOADER_*` would pass through if
  one ever were.
- KosmicKrisp exports only `vk_icdGetInstanceProcAddr`, not
  `vkGetInstanceProcAddr`. The patch must try both symbols.
- Per-VM setting "Vulkan driver" (`kosmickrisp` | `moltenvk`) in
  `VMConfig`, VM Settings ▸ Graphics & Network, `seemlessctl vm set
  --vulkan-driver`, like "Direct3D 12". Read when QEMU starts.
- `HostStack` gets `vulkanLibrary(for:)` next to `d3d12Library(for:)`.

### Building and pinning KosmicKrisp

- Source: the `mesa` pin already in `versions.lock` (mesa-26.3.1
  `fec8830`, "alternative Vulkan driver only"). Change that comment.
- S8 built it with `spikes/S8-d3d12-moltenvk/build-kosmickrisp.sh`
  (`-Dvulkan-drivers=kosmickrisp -Dplatforms=macos`), with SPIRV-Headers,
  SPIRV-LLVM-Translator and libclc pinned in that spike's `deps.lock`
  against Homebrew LLVM 23 (build time only). Those pins move to
  `versions.lock`; a `build_kosmickrisp` goes in `build-deps.sh`, output
  `build/prefix/lib/libvulkan_kosmickrisp.dylib`, id `@rpath/…`.
- The S8 build links Homebrew `libzstd` and `libSPIRV-Tools` at runtime
  (`otool -L`). The bundler refuses Homebrew libraries, so both must be
  built from pinned source for macOS 26.0 (D10), as `build-deps.sh` does for
  GLib/OpenSSL, or linked statically. Check LLVM is static (S8: yes).

## 4. Bundling, licences, audit

- `THIRD_PARTY.md`: add Mesa/KosmicKrisp (MIT; Mesa's `docs/license.rst`),
  zstd (BSD-3-Clause), SPIRV-Tools (Apache-2.0), and the static LLVM bits
  if any end up in the dylib (Apache-2.0 with LLVM exception). libclc and
  SPIRV-LLVM-Translator are build tools only; record them as such.
- `scripts/release/bundle_stack.py`: add `lib/libvulkan_kosmickrisp.dylib`
  (and its non-system deps) to `DLOPENED`; keep `libMoltenVK.dylib`.
- `scripts/release/source-archive.sh`: add mesa and the new deps to the
  source offer list.
- `scripts/release/audit-bundle.sh` needs no change: its rules
  (`@rpath/<leaf>` in Frameworks, nothing in `build/prefix`,
  `/opt/homebrew`, `/usr/local`) already cover the new files. Run it.
- Size: measure the bundled dylib (Mesa + static LLVM can be tens of MB).
- Nothing guest-side is bundled by us: the ICD is UTM's signed viogpu3d,
  downloaded on first run (Q13).

## 5. Test ladder

Modelled on WP7.5's. Host rungs need no VM.

Guest test program `guest/tools/vktest/` (new), `build.sh` like
`guest/tools/d3d12test/build.sh`: clang + LLVM-MinGW
(`build/toolchains/`, docs/10 Q12), no Microsoft SDK or CRT, Vulkan-Headers
from the `mvk-vulkan-headers` pin, `vulkan-1.dll` import library from a
`.def`. Two outputs: `vktest-arm64.exe` (`aarch64`) and `vktest-x64.exe`
(`x86_64`, runs through the EC DLL, as games do). SPIR-V shaders compiled on
the Mac with glslang/`spirv-as` from a pin, embedded as arrays. Run through
`seemlessctl agent launch` (or the runner when the app holds the agent).

| Rung | What | Pass |
|---|---|---|
| H0 | Host C probe on the chosen driver (as in §1) | SYNC_FD import on binary semaphores, `external_memory_host`, apiVersion ≥ 1.3 |
| H1 | Host: virglrenderer loads the configured path | render worker maps the configured dylib (`lsof`); log line names it |
| G1 instance | `vkCreateInstance` at 1.3, list instance extensions | `VK_KHR_surface`, `VK_KHR_win32_surface` present (already true today), `VK_EXT_swapchain_colorspace` recorded |
| G2 device | Physical device properties and features | apiVersion ≥ 1.3; `VK_KHR_swapchain`, `synchronization2`, `dynamic_rendering`, `timeline_semaphore`, `descriptor_indexing`, `buffer_device_address` present; features 1.1/1.2/1.3 dumped to JSON |
| G3 compute | Storage-buffer compute dispatch, read back | exact values |
| G4 offscreen triangle | Render pass and dynamic rendering, read back | pixel checks |
| G5 swapchain | Win32 surface, swapchain, 300 presents, FIFO and IMMEDIATE | no errors; `seemlessctl vm screendump` shows the triangle |
| G6 sync | Timeline semaphores, sync2 barriers, fence waits, many submits | no hang in 60 s |
| G7 resize/minimise | Swapchain out-of-date handling | recreate works |
| G8 x64 | Rungs G1–G7 with `vktest-x64.exe` | same results |
| G9 Zen | Window in Zen, atlas on and off; full screen → game mode | `agent atlas --check-pixels` passes for the window's slot; game mode entered (`docs/testing/seamless.md` "Game mode" method) |
| G10 bench | `seemlessctl bench vulkan` (new, like `bench d3d12`): frame time of a fixed scene, offscreen and presented, KosmicKrisp vs MoltenVK, guest and host | JSON in `docs/bench/`; `bench compare` works on it |
| G11 title | Owner plays Rainbow Six Extraction through FineWine | gets past 45 s; separate item, BattlEye and Denuvo still untried (STATUS.md) |

Notes for G5/G9 (by reading `src/vulkan/wsi/wsi_common_win32.cpp` in the
fork): the DXGI path needs the driver's `get_d3d12_command_queue`, which
Venus does not set (`vn_wsi.c`), so Venus presents through the CPU path
(`CreateDIBSection` + GDI blit into the window). DWM composes that like any
GDI window, so WGC/atlas capture and Zen should work unchanged; it costs a
CPU copy per frame and is the first thing G10 will measure. There is no
exclusive full screen on this path; game mode keys on window size, which
fits (`ZenGameMode`).

## 6. Risks

- **KosmicKrisp maturity.** Experimental per UTM 5.0's notes. S8 saw 61
  failures shared with MoltenVK and some of its own. Mitigation: MoltenVK
  stays as the per-VM fallback; the ladder runs on both.
- **Guest driver revision.** The shipped viogpu3d is UTM's build; its Venus
  may differ from the pin. Rung G2 checks the real one. We do not build
  guest drivers (WP4.6 not started), so any guest-side fix waits on UTM.
- **Presentation cost.** CPU WSI path (§5). If too slow, the fix is guest
  side (D3D12 queue interop in Venus' WSI, through Neptune), which is UTM's
  code: report, don't fork, unless the owner says otherwise.
- **Memory.** All Venus memory is shm imported as host pointers
  (`hostmem=8G`). Big games may hit import limits or alignment issues.
- **Two Metal users in one guest.** A Vulkan game and DWM (DXMT) share the
  GPU through different renderer contexts. Untested.
- **No transform feedback** on either driver. Some games and DXVK need it.
- **No 32-bit ICD.** 32-bit Vulkan games won't run. UTM's to add.
- **Build cost.** KosmicKrisp needs LLVM 23, libclc and a SPIR-V translator
  at build time, and zstd/SPIRV-Tools rebuilt from source. CI time goes up.
- **Anti-cheat/DRM** (Extraction: BattlEye, Denuvo under x64 emulation) is
  outside this plan.

## 7. Proposed work package (text for docs/09-roadmap.md; not added there)

> ### WP7.11 — Guest Vulkan: Venus on KosmicKrisp (D22 decided by the owner 2026-12-20; the live version is in docs/09-roadmap.md)
>
> Replaces the "Venus-for-Windows evaluation" part of WP7.8. Plan:
> `docs/spikes/vulkan-guest-plan.md`.
> 1. Prove today's state: held-open guest probe + `lsof` shows which driver
>    the Venus worker maps; record G1–G2 on MoltenVK as the baseline.
> 2. `build_kosmickrisp` in `scripts/build-deps.sh` from pinned Mesa and
>    pinned build deps; zstd and SPIRV-Tools from source for macOS 26.0;
>    `versions.lock`, `THIRD_PARTY.md`, source archive.
> 3. `patches/virglrenderer/`: load the driver from an app-given absolute
>    path (both `vkGetInstanceProcAddr` and `vk_icdGetInstanceProcAddr`).
> 4. Kit: per-VM "Vulkan driver" setting (`VMConfig`, `vm set
>    --vulkan-driver kosmickrisp|moltenvk`, VM Settings), `HostStack`
>    path, `QEMUCommand.environment` sets it; `rendererVariablePrefixes`
>    gets the new name and `VK_`. Tests in `QEMUCommandTests` and
>    `VMConfig` tests.
> 5. `guest/tools/vktest` (arm64 + x64) and `seemlessctl bench vulkan`.
> 6. Bundle: `bundle_stack.py`, audit passes.
> 7. Fix `docs/04-graphics.md` (§8 of the plan) and the decision log.
>
> **Acceptance:** on a VM with the default setting, `vktest-x64.exe all`
> exits 0 with apiVersion ≥ 1.3, `VK_KHR_swapchain`,
> `VK_KHR_swapchain_mutable_format` and `VK_KHR_synchronization2` listed
> (`VK_EXT_swapchain_colorspace` on the instance), 300 presents done, and a
> `vm screendump` showing the triangle; the same program with
> `--vulkan-driver moltenvk` runs G1–G4 and reports the missing swapchain
> instead of crashing; `seemlessctl bench vulkan` results for both drivers
> in `docs/bench/`; `swift test --package-path kit` and
> `scripts/check.sh` pass; `scripts/package-release.sh` builds a bundle the
> audit accepts and the bundled app passes the same `vktest` run.
> Extraction is a follow-up check for the owner, not part of acceptance.

Decision as logged (docs/01 D22, owner 2026-12-20):

> D22 — Guest Vulkan runs on Venus with **KosmicKrisp** as the host driver
> (per-VM setting, MoltenVK as the fallback). Reason: MoltenVK has no
> SYNC_FD semaphore import, so UTM's guest Venus offers no swapchain and
> caps at 1.2; KosmicKrisp has it unmodified. D3a/D3c unchanged for D3D12.

## 8. Doc corrections for 04 (made 2026-12-20)

1. "API coverage plan", Vulkan row: the guest ICD is UTM's viogpu3d Venus
   ICD, installed today, not "community KMD work"; it works up to compute
   and offscreen, not presentation.
2. "D3D12 via MoltenVK", last bullets: Venus does **not** dlopen
   Homebrew's libvulkan. It loads our MoltenVK by leaf name in both
   layouts (§1).
3. Same place: "one Vulkan driver shared with Venus" no longer holds as a
   goal once D22 is decided.
4. STATUS.md's Extraction entry used to say "no ICD"; the other session
   corrected it on 2026-12-20. The ICD and the device exist. The gaps are
   the swapchain and 1.3.
