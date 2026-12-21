# 04 — Graphics

This is the hardest part of the product and the one where we deliberately do
**not** start from scratch. As of UTM 5.0 (2026) there is a working,
open-source Direct3D path for Windows 11 ARM guests on QEMU on macOS. We adopt
it, pin it, and spend our effort on presentation (seamless, game mode) and
performance.

## The adopted stack

```
Guest (Windows 11 ARM64)                         Host (macOS)
────────────────────────────────                 ─────────────────────────────────────
Game / app  (x64 via Prism, or ARM64)
  │  D3D11 API
d3d11.dll / dxgi.dll  (Microsoft, untouched)
  │  D3D11 DDI
Triton UMD                                       QEMU virtio-gpu (neptune capset)
  │  DDI → D3D11 API calls, DXBC → DXContainer     │
Neptune encoder (serialises COM calls)           virglrenderer
  │  shared-memory ring                            │ one virgl_render_server per context
viogpu3d KMD (WDDM 2.x) ── virtio-gpu ─────────►  Neptune decoder
                                                   │ real D3D11 calls
DWM composes with shared textures                D3D11: DXMT        D3D12: vkd3d-proton → MoltenVK
  │                                                │
scanout resource  ───────────────────────────►   Metal  →  IOSurface  →  Seemless.app
```

Key properties, from UTM's Neptune and Triton write-ups:

- Triton is a real WDDM user-mode driver, so Microsoft's `d3d11.dll` stays in
  place. Nothing is injected per application, and **DWM itself is
  GPU-accelerated**, which is what makes per-window capture cheap (05).
- The KMD derives from the community Venus KMD work (anonymix007's branch of
  `kvm-guest-drivers-windows`); the UMD↔KMD interface is the same as Venus.
- State tracking happens on the host, off the guest's few vCPUs. UTM measured
  Neptune beating DXVK-over-Venus on Fire Strike, Heaven, FFXIV and Civ VI on
  a Linux host for that reason.
- Cross-process texture sharing on macOS uses `shm_open` memory wrapped as
  `MTLBuffer` (`newBufferWithBytesNoCopy`), relying on unified memory. Shared
  textures are linear, so they are memory-hungry; keep their count small.
- Host backends UTM ships: **DXMT** (D3D11, open source, arm64) and
  **D3DMetal** (D3D11 + D3D12, Apple proprietary, x86_64 only so the render
  server runs under Rosetta; faster than DXMT in UTM's test). We bundle DXMT
  and plan our own D3D12 backend on MoltenVK (below); D3DMetal is optional.
- UTM labels the driver experimental: limited game compatibility, possible
  guest instability, fresh install recommended.

Source locations are in [11-references.md](11-references.md).

## API coverage plan

| API | Path | When |
|-----|------|------|
| D3D11 (and D3D10/9 apps that Windows maps onto the D3D11 driver via its own layers) | Triton → Neptune → DXMT | M0 spike, M3 product |
| D3D12 | Guest D3D12 UMD + Neptune D3D12 protocol (upstream-dependent) → **vkd3d-proton → MoltenVK → Metal** on the host. See "D3D12 via MoltenVK" | S8 in M0, product in M7 |
| D3D9 | Windows runs D3D9 on WDDM drivers through its D3D9-on-12/‑on‑11 mapping only if the driver exposes what it needs; otherwise ship DXVK-style d3d9→d3d11 wrappers per-app as a fallback. Investigate in M7 | M7 |
| Vulkan | UTM's Venus ICD in the guest (viogpu3d package: `virtio_icd.json`, `vulkan_virtio{,_arm64,_ec}.dll`; x64 via ARM64EC, no x86) → virglrenderer Venus → **KosmicKrisp** (default, D22) or MoltenVK (per-VM fallback) → Metal. On KosmicKrisp the guest sees Vulkan 1.4 with `VK_KHR_swapchain`; on MoltenVK it stops at 1.2 without a swapchain (no SYNC_FD import). WP7.11, `docs/spikes/vulkan-guest-plan.md` | M7 (WP7.11) |
| OpenGL | Not accelerated initially (Microsoft's GLOn12 needs D3D12). Software fallback | Later |
| Video decode (DXVA) | Not in scope initially; software decode | Later |

## D3D12 via MoltenVK

Owner decision (2026-11-23): D3D12 calls are mapped through MoltenVK, so the
whole D3D12 path is open source, bundled, native arm64, and needs neither
Rosetta nor anything the user must fetch from Apple.

```
Guest D3D12 app → d3d12.dll (Microsoft) → D3D12 UMD → Neptune (D3D12 calls)
   → virtio-gpu → virgl_render_server → vkd3d-proton (D3D12 → Vulkan)
   → MoltenVK (Vulkan → Metal) → Metal
```

This mirrors what UTM's Neptune post sketches for Linux hosts (vkd3d-proton
listed as the future D3D12 host backend next to DXVK), with MoltenVK as the
Vulkan driver on macOS.

What has to exist, and who builds it:

| Piece | State | Owner |
|-------|-------|-------|
| Neptune D3D12 protocol + guest D3D12 UMD | **Shipped upstream.** Triton implements the D3D12 DDI (`triton*12.c` on `utmapp/mesa` `neptune`), and the v0.6 driver package exports `OpenAdapter12`. Proven by UTM on D3DMetal only. The host loads the D3D12 backend from `NPT_D3D12_LIBRARY_PATH`; on Apple arm64 it defaults to DXMT, which has no D3D12 (WP7b.0) | Upstream. Our own only if the trigger below fires (it had not, 2026-11-23) |
| vkd3d-proton for the `NPT_D3D12_LIBRARY_PATH` slot | **Built (WP7.5).** Upstream's Neptune fork (`osy/vkd3d-proton` `neptune`) with `patches/vkd3d-proton-npt/`. On macOS arm64 the contract is plain calling convention, `D3D12CreateDevice` required, and the ABI check and heap import optional. The launcher sets `NPT_D3D12_LIBRARY_PATH` for the DXMT backend. Neptune's event HANDLEs are DXMT's directx-native events; vkd3d-proton signals them with its own copy, which is safe only while both pin the same directx-native revision (checked by `build-deps.sh`) | Us (WP7.5) |
| vkd3d-proton as a native macOS arm64 library | **Built (WP7.5):** `scripts/build-deps.sh vkd3d` → `build/prefix/lib/libvkd3d-proton-d3d12{,core}.dylib`. No Vulkan loader: it loads `libMoltenVK.dylib` next to itself (`VKD3D_VULKAN_LIBRARY` overrides) | Us (S8, WP7.5) |
| Cross-process shared textures and fences for the D3D12 backend | Required by Neptune/Triton (DWM composition, swapchains). Implement the same way as for DXMT: `shm_open`-backed `MTLBuffer`s, exposed through MoltenVK's Metal interop (`VK_EXT_metal_objects`) | Us (WP7.5) |
| MoltenVK feature coverage | **The main risk.** vkd3d-proton assumes a modern desktop Vulkan driver. MoltenVK does not implement all of Vulkan, and UTM reports even DXVK (D3D11) on MoltenVK as unstable. **Rung 1 reached (WP7.5):** S8's four hard gaps are patched (H1/H2 in vkd3d-proton, H3/H4 in MoltenVK built from source, `patches/moltenvk/`), giving FL 11_0 / SM 6.0 without any capability bypass. H3 and H4 have known deviations (`docs/spikes/WP7.5-d3d12-host-backend.md`) | S8 produced the gap list; WP7.5 patched rung 1; FL 12_0 / SM 6.x work remains |

Rules for this path:

- **S8 runs before any integration work.** It needs no VM: build vkd3d-proton
  natively, run its test suite and D3D12 demos against MoltenVK on this Mac,
  and list every required-but-missing Vulkan feature or extension. Do not
  guess the list from memory.
- Keep the Vulkan driver swappable: MoltenVK is the default, KosmicKrisp
  (Mesa's Vulkan-on-Metal; needs macOS 26, which every supported Mac has;
  experimental per UTM 5.0 notes) is the alternative. There is no Vulkan
  loader in the D3D12 path (WP7.5): vkd3d-proton loads `libMoltenVK.dylib`
  directly, and `VKD3D_VULKAN_LIBRARY=<dylib>` swaps the driver (a loader
  plus `VK_DRIVER_FILES` works through that too).
- D3D11 stays on DXMT. Do not route D3D11 through DXVK → MoltenVK; UTM tried
  it and found it unstable, and DXMT avoids one translation layer.
- Venus (Vulkan for the guest) has its own driver choice (D22): KosmicKrisp
  by default, MoltenVK as the fallback, loaded from the absolute path the
  app sets (`VKR_VULKAN_LIBRARY_PATH`, `patches/virglrenderer/0003`; never
  Homebrew's loader). D3D12's vkd3d-proton keeps loading our MoltenVK next
  to itself, so "one Vulkan driver for both" is no longer a goal.
- If S8 ends in "no-go", the decision goes back to the owner with the gap
  list; the options then are patching MoltenVK, waiting on KosmicKrisp, or
  D3DMetal-only D3D12.

### Guest D3D12 driver: upstream first, our own if necessary

Owner decision (2026-11-23): we start now on everything that does not depend
on the guest D3D12 driver, use upstream's driver if it arrives, and write our
own if it does not.

Work that starts immediately and is needed either way: S8, the native
vkd3d-proton build, and the host D3D12 backend with shared textures/fences.
The host backend can be exercised without any guest driver by replaying
D3D12 calls from a host-side test harness.

**Trigger for writing our own** (check at the end of M5, and again whenever
upstream publishes D3D12 work). Last review: 2026-11-23, **not fired**.
Upstream's Triton already has a D3D12 path
(`docs/spikes/WP7b0-d3d12-trigger-review.md`).

- upstream has no public D3D12 UMD branch that renders a triangle in a
  Windows guest, or
- upstream's driver exists but is tied to D3DMetal-only behaviour that
  vkd3d-proton/MoltenVK cannot satisfy.

~~Before starting, open an issue/discussion with UTM's maintainers stating the
intent.~~ **Owner, 2026-11-24: not doing this.** We don't contact upstream,
and patches stay local in `patches/` (the draft message is kept in
`docs/spikes/WP7b0-d3d12-trigger-review.md`).

**Design if we build it** — the same shape as Triton, one API up:

| Layer | Approach |
|-------|----------|
| KMD | Reuse the existing viogpu3d KMD unchanged. The UMD↔KMD interface is API-agnostic (rings, blobs, contexts). Any D3D12-specific need (e.g. WDDM 2.x GPU virtual address / residency callbacks) is the first thing to investigate |
| UMD | A D3D12 user-mode driver implementing the D3D12 DDI, registered alongside Triton in the same driver package. Like Triton, it maps each DDI call back to the equivalent D3D12 API call rather than inventing an intermediate bytecode |
| Shaders | D3D12 hands the driver DXIL (and DXBC for older shader models). Forward the container to the host unchanged; vkd3d-proton already consumes both |
| Wire protocol | Extend Neptune's code generator (`neptune-protocol`, MIDL → C wire format) with `d3d12.idl`. Do not hand-write encoders. Keep the encoding compatible with upstream's conventions so the work can be upstreamed or swapped for theirs |
| Host | Neptune decoder dispatches into vkd3d-proton (already built in WP7.5) |
| Presentation | DXGI swapchains and DWM sharing go through shared textures/fences, as for D3D11. D3D11 (DXMT, Metal directly) and D3D12 (MoltenVK) surfaces must interoperate: both end in `shm_open`-backed Metal buffers |

Anchors, following the method UTM documented for Triton (read their bring-up
notes first): model on a proven design (Triton and Venus), give every step a
terminal-checkable pass condition, and keep a known-good reference (the same
D3D12 test running natively on vkd3d-proton on the host) to compare against.

Bring-up ladder, each rung a work package. Host and guest tests for rungs
1–3: `scripts/d3d12-host/` and `guest/tools/d3d12test/` (WP7.5; results in
`docs/spikes/WP7.5-d3d12-host-backend.md`). State on 2026-11-24 with
upstream's driver: rungs 1–3 pass in the guest with DXBC shaders, rung 3's
frame byte-identical to the host. **DXIL works in the guest since
2026-12-13 (WP7.6 note, run 5), with no guest-driver change:** Triton
advertises SM 6.x only for a capset with `CAP_DXIL` (Neptune sets it for
D3DMetal only, so `NPT_CAPSET_CAPS=0xf7` for now), and Windows' runtime
then refuses a DXIL driver that lists only SM 5.1 + 6.0. With
`VKD3D_SHADER_MODEL=6_6` the device is FL 12_1 / SM 6.6 and rung 3 with
DXIL equals the host reference. That shader model is over-claimed (the
host executes 6.0); making it honest is host work. Triton labels FL 12_1,
tiled tier 2 (committed-backing shim) and conservative raster tier 1
whatever the host has, and caps SM at 6.6 (6.7+ is a guest-driver change).
Rung 4 needs Metal-backed shared textures for vkd3d-proton.
**Route decided (owner, 2026-12-13, D3c):** a native Metal 4 backend built
from DXMT's D3D12 with Apple's Metal Shader Converter for DXIL (WP7.10);
vkd3d-proton stays as the reference backend. Note:
`docs/spikes/WP7.6-d3d12-metal4.md`.
**DXMT in the guest (WP7.10b part 1, 2026-12-14):** with the DXMT
umbrella as D3D11, DXGI and D3D12, plus `patches/virglrenderer/0002`, Neptune
claims DXIL because the library reports SM ≥ 6.1. 6.1 is the runtime's
bisected minimum, and airconv meets it honestly. Rungs 1–3 pass in the
guest, DXBC and DXIL equal to the host reference, with no
`NPT_CAPSET_CAPS` or shader-model override. Note §8.
**Apple's converter (WP7.10b part 2, 2026-12-14):** with
`libmetalirconverter` 4.0.4 installed, DXIL pipelines compile through it
and the device reports SM 6.6 with 16-bit ops; DXBC stays on airconv. The
guest ladder passes at SM 6.6 (rung 3 DXIL = host reference, plus a cs_6_6
16-bit compute check through a descriptor table). Note §10.
**The app's stack (2026-12-14):** `build-deps.sh dxmt` builds the umbrella,
and the app uses it for D3D11, DXGI and D3D12. vkd3d-proton stays as the
per-VM "Direct3D 12" fallback until real titles run (WP7.10f). Releases bundle
Apple's converter unmodified. Note §11.

1. Driver loads; `D3D12CreateDevice` succeeds; `dxdiag` reports feature level.
2. Clear a render target and read it back (no presentation).
3. Triangle with a DXIL shader, off-screen, image compared with the host
   reference.
4. Swapchain present through DXGI/DWM.
5. Microsoft's D3D12 samples (HelloTexture, nBodyGravity, MiniEngine).
6. vkd3d-proton's own D3D12 test suite, run in the guest through our driver.
7. 3DMark Time Spy, then real titles.

Constraints:

- This is the largest single piece of work in the project. UTM estimated 6–8
  months unassisted for the D3D11 equivalent and described heavy AI-assisted
  debugging across guest/host and user/kernel boundaries. Plan accordingly;
  it must not block M1–M6.
- It is a kernel-adjacent Windows driver package: it needs the Windows build
  VM (WP4.6) and the signing answer (D12) first.
- Licence-compatible with upstream (MIT, like Mesa/virglrenderer) so it can
  be contributed back.

## D3DMetal policy (optional backend)

D3DMetal is not part of the planned path. It stays available as an opt-in
because UTM measured it faster than DXMT and it already covers D3D12.
Apple's licence restricts D3DMetal to evaluating games for Apple platforms and
to non-commercial distribution. Therefore:

- Never bundle `D3DMetal.framework`. Never download it for the user.
- Provide a settings pane: "Use Apple Game Porting Toolkit graphics (D3DMetal)"
  with a file picker for a framework the user obtained from Apple, a version
  check, and a plain-language note about Apple's terms.
- Requires Rosetta. If Rosetta or the framework is missing, use the bundled
  backends (DXMT, vkd3d-proton/MoltenVK)
  silently and show which backend is active in the status UI.
- Backend choice is per-VM-launch (it changes the render-server architecture).

## Display path (host side)

UTM renders through SPICE/CocoaSpice. We do not (D4). We need:

1. Two scanouts (desktop and atlas) as GPU textures in our process.
2. Sub-rectangle presentation into many `CAMetalLayer`/`CALayer`s.
3. Damage, cursor and vblank information.

### `ui/seemless` QEMU display backend (patch)

`patches/qemu/0001-ui-seemless-display-backend.patch` (WP3.1); the patch
header is the protocol reference. S3 ruled out `-display dbus`: it cannot
drive `virtio-ramfb-gl` on macOS (no EGL init, no macOS texture export, and
D-Bus cannot carry Mach ports). Note: `docs/spikes/S3-display-export.md`.

- `-display seemless,gl=es,service=NAME`. QEMU checks in a Mach receive port
  under the bootstrap name NAME (`DisplayExport.serviceName(for:)`: a hash of
  the run directory). Only same-uid senders are accepted (security trailer).
- Up to 8 clients `CONNECT` with a send right to their own port, so the app
  and `seemlessctl screenshot` can watch the same VM.

  | Direction | Message | Payload |
  |-----------|---------|---------|
  | A→Q | `CONNECT` | client port, version |
  | Q→A | `SURFACES` | head, generation, size, fourcc, ring of 3 IOSurface Mach ports |
  | Q→A | `FRAME` | head, generation, slot, serial, rect, `mach_absolute_time` stamps |
  | Q→A | `DISABLE` | head (GL scanout gone) |
  | Q→A | `CURSOR` | head, serial, size, hotspot, ARGB pixels (OOL) |
  | Q→A | `MOUSE` | head, x, y, visible |
  | A→Q | `ACK` | head, generation, slot being read (back-pressure) |
  | A→Q | `SET_SIZE` | head, width, height, mm (→ `dpy_set_ui_info`, EDID) |

- Input is not on this channel: the host sends QMP `input-send-event`
  (S3: ~1 ms round trip).
- 2D surfaces (firmware, WinPE, Basic Display): CPU copy into the next free
  slot. Metal scanouts from virgl/Neptune: one GPU blit at
  `RESOURCE_FLUSH`, one in flight (the guest buffer is only intact until the
  next flip, as in `ui/cocoa.m`). Zero-copy via shared `MTLTexture` handles
  remains an M7 optimisation.
- Host side: `SeemlessKit.DisplayClient` (Swift, Mach plumbing in the
  `CSeemlessDisplay` C target; no QEMU code). `LaunchOptions.Display.exported`
  starts QEMU this way. Since P2 (2026-11-24) the app always starts VMs
  exported; its desktop window opens from Show Display (since
  2026-12-20 not at every start; docs/05 "Mode transitions"); QEMU's `cocoa` window is only
  "Start in QEMU Window" (troubleshooting). Automatic installs are exported
  too (no QEMU window).

### App-side renderer

- `DisplayRenderer` owns a `MTLDevice` and wraps each scanout IOSurface as an
  `MTLTexture`.
- Desktop/game mode: one `CAMetalLayer`, blit with optional scaling filter.
  First version (2026-11-24): `app/Seemless/Display/DesktopWindow.swift`
  (`DesktopSession`, `DesktopView`) reuses Zen's `ZenRenderer` with a full
  crop; geometry is `SeemlessKit.DesktopGeometry` (aspect fit, view point →
  guest pixel, window sizing). A titled, resizable window whose content keeps
  the guest's aspect ratio; resizing scaled the guest. **Since P2
  (2026-11-24):** the window resizes freely and the end of a live resize,
  the zoom button, full screen, or a move to a screen with another backing
  scale sends `SET_SIZE` (`DisplayClient.requestSize`) with the size from
  `DisplayResize.guestSize` (width a multiple of 8, height even, 800×600 to
  7680×4320) and the physical size in mm from the screen
  (`CGDisplayScreenSize`). viogpu3d applies it within about a second (no
  agent needed). A resolution the guest picks itself (one that does not
  answer our request) reshapes the window to it. "Resize Windows with the
  Window" off restores the old scale-only behaviour. Measured on the P2 VM:
  a 1280×720-point window → guest 1280×720; Retina full screen → 3024×1898.
  Input is QMP `input-send-event` on the VM's `seemless-input` channel, as
  Zen, so Zen and the desktop window are never open together for one VM.
  Every event passes the real-input gate first (docs/spikes/real-input-only.md).
- Seamless mode: each window view samples a sub-rect of the atlas texture
  (05). Present with `CAMetalLayer.presentsWithTransaction = false`,
  `displaySyncEnabled` on by default.
- HiDPI: the guest runs at the Mac display's pixel resolution with Windows
  scaling set by the agent to match the backing scale factor (200% on Retina),
  so there is no host-side scaling in the common case.
  **As built before the agent (WP3.5, P2):** a per-VM choice
  (`DisplayScaling` in `vms/<name>/display.json`, Display ▸ Scaling).
  *Standard* (default): one guest pixel per Mac point, Windows at 100 %,
  drawn 2×2 on Retina. *Retina*: one guest pixel per screen pixel. Windows
  did **not** change its scale on its own when the EDID reported the real
  size (~255 dpi), so Retina needs Windows' Scale set to 200 % by hand until
  WP4.4's agent sets DPI. That is why Standard is the default.
- HDR, VRR/ProMotion pacing: M7.

## Resolution and multi-monitor

- Scanout 0 follows the Mac display the desktop/game window is on.
- In seamless mode scanout 0 is still where Windows lays out windows. Its
  size is the union of Mac displays in pixels, capped at 8192×8192 (verify
  virtio-gpu/Triton limits in S5). One big virtual monitor in v1; true
  multi-monitor topology (per-display DPI) is a later enhancement.
- Resize requests go through `SetDisplaySize`; the agent confirms via
  `ChangeDisplaySettingsEx` if the driver does not auto-apply.

## Driver build, signing and delivery

- KMD/UMD are built on Windows with the WDK and a Mesa build (`osy/build-mesa`
  scripts). We cannot build them on macOS. Plan: a **Windows ARM64 build VM**
  run by our own runtime (dogfooding), scripted in `scripts/build-drivers/`.
  Until that exists (M4), consume UTM's pre-built signed driver releases.
- Signing (D12, spike S2): find out how UTM's released drivers are signed
  (attestation-signed vs test-signed). Kernel drivers on ARM64 need a
  Microsoft-trusted signature unless test-signing is on, and test-signing
  requires Secure Boot off. For our own builds, production release requires an
  EV certificate and Hardware Dev Center attestation signing. Budget for this.
- Drivers are injected offline during image build (03) and updated via the
  guest tools ISO using `pnputil /add-driver /install`.

## Our relationship with upstream

- Pin every repo by SHA in `scripts/versions.lock`. Bump deliberately, with
  the benchmark suite (08) as the gate.
- Keep our QEMU changes out of the virtio-gpu/Neptune code so rebases stay
  cheap.
- Bugs in Triton/Neptune/DXMT: reproduce with UTM itself first; if it
  reproduces there, report/fix upstream rather than forking behaviour.
- Check UTM's games database (`db.getutm.app`) for per-title status before
  investigating a game; our graphics compatibility should match UTM's for the
  same pinned versions.
- Licences of each component must be recorded before first binary release
  (10).

## Debugging aids to build early

- `seemlessctl gfx info`: active backend, render-server PIDs/architecture,
  capsets negotiated, driver versions reported by the agent.
- Env passthrough: `VIRGL_LOG_LEVEL`, DXMT, vkd3d-proton (`VKD3D_DEBUG`), MoltenVK (`MVK_CONFIG_*`) and D3DMetal debug variables. (Superseded by D17: no environment switches; `QEMUCommand` drops the user's renderer variables, `VKR_`/`VK_` included.)
- Frame capture ✅ (WP3.1): dump any scanout IOSurface to PNG (`seemlessctl screenshot
  --scanout N`). This is the primary verification tool for agents working on
  this project, since they cannot look at the screen directly.
- Guest-side: agent command to run `dxdiag /t` and return the file.
