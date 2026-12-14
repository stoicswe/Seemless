# WP7.6 — D3D12 games: finish D3a, or map D3D12 to Metal 4? (decision note)

Date: 2026-12-13 · Machine: Apple M3, macOS 27.3 · Status: **decided.**

> **Owner's decision (2026-12-13), recorded as D3c:** go straight to the
> native Metal 4 backend (option B, not the staged recommendation). Base:
> DXMT's D3D12, moved onto Metal 4. DXIL front end: Apple's Metal Shader
> Converter. Work package WP7.10 in docs/09. Starting point found after
> the decision: UTM's pinned `utmapp/dxmt` already builds `src/d3d12` into
> the native umbrella (`enable_d3d12`, `dxmt_native_d3d12.exports`) and
> uses `MTLResidencySet` in its D3D12 queue, so WP7.10 starts from UTM's
> fork, not from upstream 3Shain/dxmt.

> ID clash: docs/09 already uses WP7.6 for "vCPU QoS, idle CPU, balloon,
> disk tuning". The file name follows the brief; whichever build the owner
> picks gets a free ID (suggested WP7.10) when it is added to docs/09.

Owner's goal (2026-12-13): DirectX 12 games run in the VM, and run well;
ideally D3D12 maps to Metal 4 on the GPU.

## Short answer

1. **DXIL (SM 6.x) now works in the guest with no guest driver change.**
   Run 5 below: with two host environment variables, Windows accepts the
   device as FL 12_1 / SM 6.6, and ladder rung 3 with **DXIL** draws a frame
   byte-identical to the host reference. The doc claim "DXIL needs a Triton
   change (WP4.6)" was wrong and is fixed in the same change. What
   blocked it was the runtime, not Triton: a DXIL driver that lists only
   SM 5.1 + 6.0 is refused right after the caps sweep.
2. Neptune's D3D12 slot is **the whole D3D12 API** (the host library is
   called through `ID3D12Device` vtables), so "a direct Metal 4 backend"
   means writing a complete D3D12 implementation on Metal 4: the size of
   vkd3d-proton or D3DMetal, not a shader translator.
3. MoltenVK, under the current route, is **deprecated** (Khronos,
   2026-11-25). Its successor, **KosmicKrisp**, is built on **Metal 4**, is
   Vulkan 1.4 conformant, and did better than MoltenVK in S8.
4. **Recommendation, staged:**
   - **Stage 1 (weeks):** take D3D12 games to the first real titles on the
     route we have. Ship DXIL properly, swap MoltenVK for KosmicKrisp
     (Metal 4 underneath), do rung 4 (present), and build
     `seemlessctl bench` so every later step has numbers.
   - **Stage 2 (months, decided with stage 1's numbers):** a native
     D3D12 → Metal 4 backend in the **same umbrella as our D3D11 (DXMT)**,
     starting from DXMT's own unshipped D3D12 code, or our own design on
     Metal 4.

   Details and the owner questions are at the end.

## 1. What the Neptune D3D12 slot really is

Read in `build/src/virglrenderer/src/neptune/` at our pin:

- The guest's Triton UMD serialises **D3D12 API calls**, and the host
  replays them on a real `ID3D12Device` from the library at
  `NPT_D3D12_LIBRARY_PATH` (`npt_overrides_d3d12_pipeline.c` calls
  `ID3D12Device_CreateGraphicsPipelineState` and so on). A backend must
  implement D3D12 itself: devices, command lists and allocators, root
  signatures, descriptor heaps, resource states and barriers, placed and
  reserved resources, queries, fences, and DXIL/DXBC compilation.
- On macOS, Neptune takes the embedder API (`dmn_*` for D3DMetal, `dxmt_*`
  for DXMT: events, NT-handle sharing, `open_existing_heap_from_fd`, external
  buffers) from the **D3D11 umbrella first** (`npt_library_load_embedder_api`).
  The design assumes **one umbrella** that serves D3D11, DXGI and D3D12
  with one Metal device, as D3DMetal does. Our split
  (DXMT for D3D11/DXGI, vkd3d-proton for D3D12) is why rung 4 (shared
  textures, `CREATE_HEAP_FROM_SHMEM`) has no import path. It also explains
  WP7.5's event hack (patch 0002, which signals DXMT's events from
  vkd3d-proton's copy of directx-native).
- **Consequence for any backend:** a D3D12 backend inside DXMT's umbrella
  gets events, sharing and heap import from one place. A separate one
  (vkd3d-proton) needs either a `vkd3d_*` embedder API on darwin plus a
  Neptune patch that binds it from the D3D12 module, or Metal-object
  interop through the Vulkan driver.

## 2. What blocks DXIL in the guest, whatever the backend

### Runs on VM `wp75` (2026-12-13)

The guest test (`guest/tools/d3d12test/`) now captures
`OutputDebugString` with an in-process DBWIN reader: Triton logs only
there (`triton_log.h`), which is why WP7.5 never saw its reasons. Its
lines show up as `ods: Triton: …` in `result.txt`. The results are saved in
`build/wp75/guest-run{4,5}-*-result.txt`.

**Run 4: `NPT_CAPSET_CAPS=0xf7` (DXIL bit forced), as WP7.5 run 2.**
Triton accepts everything: DDI revision R8 (`0x000c0050…`), pipeline
level 12_1, tiled tier 2 (committed-backing shim), conservative raster
tier 1 (label only) and shader models 5.1 + 6.0. Then the runtime destroys
the device with `0x887A0020`, and Triton logs no failure:

```
ods: Triton: caps[d3d12] SHADER_MODELS.Highest host=96 -> 96 [todo, host not ahead: …]
ods: Triton: 12.GetCaps SHADER_MODELS: 2 models (highest 0x60, dxil=1)
ods: Triton: caps[d3d12] ARCHITECTURE_INFO.TileBasedDeferredRenderer host=1 -> 0 […]
ods: Triton: 12.DestroyDevice
rung1: D3D12CreateDevice(adapter, 11_0) hr 0x887a0020
```

**Run 5: the same, plus `VKD3D_SHADER_MODEL=6_6`** (vkd3d-proton's own
override of the shader model it reports):

```
ods: Triton: 12.GetCaps SHADER_MODELS: 8 models (highest 0x66, dxil=1)
rung1: D3D12CreateDevice(adapter, 11_0) hr 0x0
rung1: max feature level 12_1, highest shader model 6.6, resource binding tier 3, tiled resources tier 2
rung2: clear 64x64 to (0.25,0.50,0.75,1.00), read back texel (0,0) = (64,128,191,255), 0 bad channels
rung3: triangle (DXBC VS+PS) covered 1152 px, centre (62,125,68,255), corner (0,0,0,255), fnv1a 0xaf00704d = host reference
rung3: triangle (DXIL VS+PS) covered 1152 px, centre (62,125,68,255), corner (0,0,0,255), fnv1a 0xaf00704d = host reference
PASSED (0 failures)
```

Rung 3 uses a vertex input layout, so the vertex attributes arrived intact
on the DXIL path.

### The blockers, from that

| # | Blocker | Backend-independent? | Fix |
|---|---------|---------------------|-----|
| G1 | Neptune sets `CAP_DXIL` only for D3DMetal (`npt_capset_backend_caps`) | Yes | Host only: `NPT_CAPSET_CAPS` today; a small `patches/virglrenderer/` change (a DXIL bit for a D3D12 library that says it takes DXIL) for the product |
| G2 | The runtime refuses a DXIL (R8) driver that lists only SM 5.1 + 6.0 | Yes | The host must report a higher SM. **6.6 works; the lowest that works is not bisected.** vkd3d-proton on MoltenVK really executes 6.0 only, so `6_6` over-claims: 16-bit ops and 64-bit atomics stay reported as 0, and PSOs that use other 6.1–6.6 features can fail at create. The product needs a real SM 6.x on the host (stage 1) |
| G3 | With DXIL on, the runtime becomes a "DXIL consumer". Triton's comments say DXBC apps then reach the driver as `dxilconv` output. **Every shader goes through the backend's DXIL front end**, and its quality decides compatibility | Yes | Not observed directly (DXBC rung 3 also passed in run 5; which form reached the host was not logged). Watch it in stage 1 |
| G4 | Triton wraps a *bare* DXIL part in a container with no `ISG1`/`OSG1`. vkd3d-proton then maps no vertex attributes (`state.c` ~5924 `continue`) | vkd3d-proton only (Apple's converter reads signatures from metadata) | Not hit by rung 3. If it shows up: a host patch that builds the signature from DXIL metadata |
| G5 | Triton labels FL 12_1 / tiled tier 2 / conservative raster tier 1 whatever the host has (shim, or label only) | Yes | Fine for start-up checks. Tiled tier 2 is a committed-backing shim (memory-heavy), and conservative raster fails per PSO |
| G6 | Triton caps the shader model at **6.6** (SM 6.7+ need the `_0110` cap types: DDI revision bump) | Yes | Guest driver change: our own Triton build (WP4.6) or upstream. Most games are fine at 6.6 (UE5 needs 6.5–6.6) |
| G7 | Shared textures and heap import fail (`E_NOTIMPL`), so no present through DXGI/DWM yet (rung 4) | Backend-specific | Same umbrella (section 1) or a darwin heap-import export |

**So nothing in the guest stops SM ≤ 6.6 games on any backend.** The
remaining work is host-side: an honest SM 6.x (G2), present (G7), and the
features games use.

## 3. The options

### (a) Finish D3a: vkd3d-proton → Vulkan driver → Metal

Today: vkd3d-proton (`osy` `neptune` fork) on patched MoltenVK 1.4.2,
FL 11_0 / SM 6.0 on the host (S8, WP7.5).

- **News that changes (a):** Khronos declared MoltenVK deprecated on
  2026-11-25: community-maintained, no new Vulkan versions or extensions.
  MoltenVK v1.4.2 (2026-07-24) is the latest; it uses `MTLResidencySet`
  but no `MTL4*` types. Building more features into MoltenVK patches is
  now a dead end. KosmicKrisp (Mesa, MIT) is Vulkan 1.4 conformant
  (September 2026), built on Metal 4, needs macOS 26 and M1 or later (our
  baseline, D10), and RPCS3's macOS builds use it. S8 measured it
  ahead of MoltenVK (510/578 vs 461/578, FL 11_1, 2 hard gaps that our
  H1/H2 vkd3d-proton patches already cover). Sparse, int64 atomics and
  descriptor support on today's KosmicKrisp are **not checked** (run
  `vkprobe` from S8 on a current pin).
- **What remains for games:** an honest SM 6.x (dxil-spirv → SPIR-V →
  NIR/MSL); geometry shaders, tessellation, custom border colour, depth-clip,
  predication (S8 C1–C12; KosmicKrisp has some); FL 12_0 for real (sparse
  for tiled tier 2, binding tier 3 is already there); present (rung 4);
  64-bit atomics for UE5 Nanite.
- **Performance (expected, not measured):** two translation layers. Every
  PSO goes DXIL → SPIR-V → MSL (or NIR) → Metal compile, so first-run
  stutter is the likely main cost. vkd3d-proton's descriptor model sits on
  the Vulkan driver's argument-buffer emulation. CPU overhead runs in the
  host render server, off the guest's vCPUs (Neptune's design). UTM found
  DXVK on MoltenVK unstable for D3D11, and that is why D3D11 uses DXMT.
- **Effort:** weeks to a working title (stage 1 below); months to broad
  FL 12_0 coverage, mostly inside KosmicKrisp and dxil-spirv (Mesa
  upstream, which we don't contact; patches stay local).
- **Licences:** vkd3d-proton LGPL-2.1, KosmicKrisp/Mesa MIT, MoltenVK
  Apache-2.0. All redistributable; LGPL as a replaceable dylib (as now).
- **Owner approves:** a new pin of Mesa for KosmicKrisp (Mesa is already
  in `versions.lock` as S8's comparison pin, 26.3.1; a current one is a
  bump), and moving D3a's driver choice from MoltenVK to KosmicKrisp (S8's
  original recommendation).

### (b) Direct D3D12 → Metal 4 backend in the Neptune slot

A native library implementing D3D12 on Metal 4. Metal 4 fits D3D12 well
(WWDC25 session 205; Apple's own D3D12 porting session, WWDC26 357):

| D3D12 | Metal 4 |
|-------|---------|
| Command allocators, lists encoded on many threads | `MTL4CommandAllocator`, `MTL4CommandBuffer` independent of the queue |
| Root signature, descriptor tables, root CBVs | `MTL4ArgumentTable` (per stage, addresses only) + a top-level argument buffer laid out from the root signature (Metal Shader Converter's binding model) |
| Explicit residency (`MakeResident`, heaps) | `MTLResidencySet` (up to 32 per queue); a missing resource gives silently wrong results |
| Resource barriers | Stage-to-stage barriers (producer/consumer stages) |
| Reserved resources, tiled tier 2 | Placement sparse buffers and textures on placement heaps (mapping needs an `MTL4CommandQueue`). Residency sets don't cover sparse heaps |
| PSO creation, pipeline libraries | `MTL4Compiler` (async, caller's QoS), flexible render pipelines reusing compiled Metal IR, harvested pipelines |
| Queries | Counter heaps (not verified in this research) |

Hardware: Metal 4 runs on M1 and later, which is every Mac we support.

**Shader front end: the hard part.** The choices:

| Front end | What | Licence | Notes |
|-----------|------|---------|-------|
| Apple Metal Shader Converter (`libmetalirconverter`) 4.0 beta | DXIL → Metal IR, at runtime from a C dylib (no Xcode at runtime) | Headers Apache-2.0. The dylib is under Apple's own licence: as quoted second-hand, section 2B allows "distribute the Dynamic Libraries for the sole purpose of shader conversion", unmodified, with Apple's notices, Apple devices only. **Not read first-hand**: the RTF ships in Apple's installer | SM 6.0–6.6 (ray tracing, mesh/amplification, dynamic resources). D3DMetal's own front end, and what Triton's DXIL path is validated on. Our code's licence must not try to cover it. A closed binary in an open-source app (docs/10) |
| DXMT `airconv` DXIL front end | In-house DXIL → LLVM → AIR → metallib (`dxil_converter.cpp`, new in 2026) | LGPL-2.1+ | Open source; maturity unknown; DXBC front end already proven in our D3D11 path |
| dxil-spirv → SPIR-V → SPIRV-Cross/NIR → MSL | vkd3d-proton's chain without Vulkan | MIT | Text MSL plus a Metal compile at runtime, the slowest of the three |

**Bases to build on:**

- **(b1) DXMT's D3D12** (3Shain/dxmt `src/d3d12/`, LGPL-2.1+, CodeWeavers).
  The v0.81 notes (2026-12-08) describe a "super alpha" build from 400+
  commits that runs ELDEN RING slowly, with "no plan to ship it today or in
  a few weeks". It uses Metal 3 + `MTLResidencySet`, no Metal 4. Our
  pinned `utmapp/dxmt` (`1fe2e75`, 2026-11-10) already carries an early
  copy: 23 files, ~6.6k lines, behind `enable_d3d12`. **Fit:** the same
  umbrella as our D3D11 backend, so section 1's sharing, events and heap
  import come with it.
- **(b2) Our own D3D12-on-Metal-4**, with Apple's converter or `airconv`
  for shaders, and vkd3d-proton and DXMT as references for D3D12 semantics.
  It would live in a new repo or in `patches/dxmt` as a DXMT D3D12 rewrite.
- `utmapp/d3dmetal-native` (MIT, 2026-07 → 10) hosts Apple's D3DMetal
  in a native process. It is x86_64 under Rosetta, and adds tiled tier 2
  on sparse heaps because "D3DMetal itself has no tiled-resource support".
  That is UTM's own D3D12 route, not open-source D3D12.
- `metalsharp/MetalVulkan` (AGPL-3.0, MoltenVK fork with Apple's converter
  for vkd3d-proton) claims SM 6.9 / FL 12_1. It is tiny, its claims are
  unverified, and AGPL makes it unusable as a base.

**Performance (expected, not measured):** the highest ceiling. One
translation layer; DXIL → Metal IR without SPIR-V or MSL text; argument
tables that match root signatures; real sparse for tiled tier 2;
residency sets instead of per-encoder `useResource`. Evidence it can be
fast: UTM measured D3DMetal (this architecture, Apple's) faster than DXMT
for D3D11. Risk: a new D3D12 implementation is slow and incorrect for a
long time before it is fast. DXMT's D3D12 is "slow" today after 400+
commits.

**Effort:** the largest item in the project. vkd3d-proton took years to
reach games. DXMT's D3D11 took about three years. UTM estimated 6–8
months unassisted for Triton's D3D11 side. Expect many months before the
first title, and a year or more to broad coverage. Building on (b1)
shortens the start but ties us to DXMT's direction (Metal 3) until we
port it to Metal 4.

**Owner approves:** the scope; the base ((b1) DXMT D3D12, or (b2) our
own); and, if Apple's converter is used, bundling a closed Apple dylib
under Apple's licence (read first-hand first; docs/10 entry; the
D3DMetal rule in CLAUDE.md does not cover it, but the same caution
applies). New pins for whatever is fetched (3Shain/dxmt upstream, the
converter's version).

### (c) Hybrids

- **(c1) vkd3d-proton on KosmicKrisp:** Metal 4 underneath, almost no new
  code. It is stage 1's driver swap (above). It does not remove the
  double translation.
- **(c2) Apple's converter inside the Vulkan driver** for DXIL that
  vkd3d-proton passes through (the metalsharp idea). It skips SPIR-V for
  shaders but needs deep driver changes and a private DXIL path through
  Vulkan. Not recommended.
- **(c3) Track DXMT's D3D12 and adopt it when it ships**, while (a)/(c1)
  serves now. Low effort, but on someone else's schedule (D3b's lesson).
- **(c4) D3DMetal opt-in (WP7.5b, user-supplied):** the fastest
  D3D12 we could offer and UTM's validated path, but x86_64 under Rosetta,
  with an evaluation-only licence (GPTK 4 is current; never bundled). It is
  useful as the **performance reference** for bench, if the owner installs
  GPTK (already listed under "Needs the owner's input").

## 4. Performance: how to measure it

> **Built (WP7.10c, 2026-12-14):** `seemlessctl bench d3d12`; runbook,
> metrics and the vkd3d-proton baseline in `docs/testing/d3d12-bench.md`.
> Differences from the spec below: `--library <dylib>` instead of
> `--backend`; guest runs use only the QMP-typing path (wp75 has no agent);
> the bench disk is a fresh FAT32 image written by kit (`FAT32Image`), and
> Windows powers off at the end so the results are read from the image.
> No D3DMetal and no KosmicKrisp comparison (owner, 2026-12-13). No present,
> so frame times are submit-to-fence, not display pacing.

No performance numbers in this note: nothing was measured, and
`seemlessctl bench` does not exist (WP3.5 not started). It is needed
before the first claim either way. Its spec, as the first step after the
choice (Swift in `kit/`, tests with a fake runner):

- `seemlessctl bench d3d12 --name <vm> [--backend …] --out bench.json`:
  boots or uses a running VM, puts a guest workload on a test disk, starts it
  (agent `vm open` once the VM has the agent; the QMP-typing fallback that
  this note's runs used), collects the guest's JSON, and adds host-side data
  (render-server CPU, `qemu.log` markers).
- Guest workload: the freestanding `d3d12guesttest` grown into
  `d3d12bench.exe`. Metrics: frame time p50/p95/p99 over N frames of a
  fixed scene; draw calls per second with root-constant changes; PSO create
  time cold and warm (cache); `ExecuteCommandLists` → fence latency; upload
  bandwidth; DXIL and DXBC variants.
- Host baseline without a VM: the same scenes in `d3d12hosttest` (rung
  harness), so VM overhead and backend cost separate.
- Comparisons: backend A vs B (`NPT_D3D12_LIBRARY_PATH`), MoltenVK vs
  KosmicKrisp (`VKD3D_VULKAN_LIBRARY`), and D3DMetal if the owner supplies
  it. Later, titles with built-in benchmarks.
- `bench.json` schema and comparison (`bench compare a.json b.json`) are
  unit-tested in kit; the CLAUDE.md before/after rule then applies to every
  change.

## 5. Licences at a glance

| Component | Licence | Bundling |
|-----------|---------|----------|
| vkd3d-proton | LGPL-2.1+ | As now (replaceable dylib) |
| KosmicKrisp (Mesa) | MIT | Yes |
| MoltenVK | Apache-2.0 | Yes (deprecated upstream) |
| DXMT incl. `airconv` and its D3D12 | LGPL-2.1+ | As now |
| dxil-spirv, SPIRV-Cross | MIT / Apache-2.0 | Yes |
| Metal Shader Converter dylib | Apple licence (redistribution "for shader conversion", as quoted second-hand) | Only after the owner reads the licence; closed binary |
| D3DMetal / GPTK | Apple, evaluation; redistribution unclear | **Never** (CLAUDE.md); user-supplied opt-in only |
| DXC | NCSA | Not needed on the host (games ship compiled DXIL) |

## 6. Recommendation and questions for the owner

**Recommended: stage 1 now (a + c1), decide stage 2 (b) on its numbers.**

Stage 1, the first DX12 games (estimate: weeks):

1. `seemlessctl bench` (section 4), with the current route as baseline.
2. DXIL for the product: the virglrenderer capset patch (G1); bisect the
   lowest SM the runtime accepts (G2); report the shader model honestly by
   making the host back it.
3. KosmicKrisp instead of MoltenVK under vkd3d-proton: current Mesa pin,
   `vkprobe`, the S8 suite, guest ladder, bench numbers vs MoltenVK.
4. Rung 4, present through DXGI/DWM: the darwin heap-import and sharing
   path (section 1).
5. First titles, logged per title with their D3D12 feature use.

Stage 2, a native Metal 4 backend: decided after stage 1 with the numbers
and the per-title gaps. Preferred shape: inside the DXMT umbrella,
starting from DXMT's D3D12 (b1), moved onto Metal 4 (argument tables,
residency sets, placement sparse, `MTL4Compiler`). Its shader front end is
an owner decision (Apple's converter vs `airconv`).

Questions:

1. **Which route?**
   - (A) staged as recommended;
   - (B) go straight to the Metal 4 backend (b) and stop investing in
     vkd3d-proton;
   - (C) stay on (a) only.
2. **KosmicKrisp:** may stage 1 switch D3a's driver from MoltenVK to
   KosmicKrisp and pin a current Mesa? (MoltenVK is deprecated.)
3. **Apple's Metal Shader Converter:** is bundling Apple's closed dylib
   acceptable in principle? Needed only for (b) with that front end; you
   would read Apple's licence first.
4. **D3DMetal as a reference:** will you install GPTK yourself, so bench
   can compare against it? It is never bundled.

## 7. WP7.10a bring-up result (2026-12-13)

**Owner, 2026-12-13:** "implement right to Metal 4", and nothing that
needs Rosetta 2. So the D3DMetal and GPTK options above are out, even as
bench comparisons, and so is the KosmicKrisp switch unless the owner asks.
The bench (WP7.10c) runs next, so it measures the vkd3d-proton/MoltenVK
baseline natively before the backend changes. Every binary in this build is
arm64, including the Metal Toolchain (universal, run as arm64).


**Acceptance met: host ladder rungs 1–3 pass against DXMT's D3D12 in one
native umbrella.** It was built clean from the pins by
`scripts/wp76/build-dxmt-d3d12.sh` into `build/wp76/prefix` (never
`build/prefix`):

```
$ build/wp75/bin/d3d12hosttest build/wp76/prefix/lib/libdxmt-native.dylib
rung1: D3D12CreateDevice(NULL, 11_0) hr 0, device 0x102dd1320
rung1: max feature level 11_1, highest shader model 6.0, resource binding tier 2, tiled resources tier 0, adapter LUID 70040000:01000000
rung2: clear 64x64 to (0.25,0.50,0.75,1.00), read back texel (0,0) = (64,128,191,255), 0 bad channels
rung3: triangle (DXBC VS+PS) covered 1152 px, centre (62,125,68,255), corner (0,0,0,255), fnv1a af00704d
rung3: triangle (DXIL VS+PS) covered 1152 px, centre (62,125,68,255), corner (0,0,0,255), fnv1a af00704d
device refcount after release: 0
PASSED (0 failures)
```

`af00704d` is the same image vkd3d-proton gives (WP7.5 host reference).
The dylib exports `D3D11CreateDevice`, `D3D12CreateDevice` and
`dxmt_native_abi_version`. D3D11 has no regression: UTM's
`tests/native/d3d11_test.cpp` gives 181 `[PASS]`, 0 `[FAIL]`, with output
(CRCs included) byte-identical to the shipping DXMT in `build/prefix`.

**How it was built.**
- Upstream `ca4f7fb` was merged into UTM's `1fe2e75`. Conflicts were
  resolved keeping UTM's native and Metal guards plus
  `MTLDevice_newBufferMapped`, and upstream's D3D12 and heap code.
- airconv keeps both UTM's uint/sint PS output masks and upstream's
  `pixel_formats`.
- The native port:
  - D3D12 headers generated from Microsoft DirectX-Headers v1.621.0 (the
    2022 mingw set lacks `ID3D12Fence1`, `ID3D12Device4+`).
  - Explicit aggregate returns, RetVal pointer first. This is the ABI
    Neptune calls (`PFN_ID3D12Heap_GetDesc(void *, D3D12_HEAP_DESC *)`).
  - `__uuidof` specialisations, and internal-linkage IIDs.
  - Fence events signalled via `dxn_event_signal` (the embedder's
    directx-native events).
  - `DllMain` only on Windows, and the swapchain helpers made file-local
    (they clash with D3D11's in the one dylib).
  - `CheckFeatureSupport(SHADER_MODEL)` lowers the requested model instead
    of failing (D3D12 semantics).
- One patch, `patches/dxmt-d3d12/0001-…` (140 files, mostly upstream's
  D3D12), plus `scripts/wp76/gen-d3d12-headers.py`.

**Gap list (for WP7.10b–f):**

| Gap | Seen as | Where it matters |
|-----|---------|------------------|
| Max FL 11_1, SM 6.0 | rung 1 | Triton's DXIL path labels FL 12_1 and Windows wants an SM 6.x list (run 4/5). Needs honest SM through Apple's converter (WP7.10b) and FL 12_x work (WP7.10f) |
| Tiled resources tier 0 | rung 1 | Triton claims tier 2 via a committed shim; placement sparse (WP7.10e) |
| DXIL goes through DXMT's own airconv | rung 3 DXIL passes | Apple's converter not wired yet (WP7.10b); airconv's DXIL coverage beyond this triangle is unknown |
| `GetCurrentThread`/`SetThreadPriority`, `D3DKMTOpenAdapterFromLuid` unimplemented natively | `warn:` lines | Queue thread runs at default priority (QoS later); LUID still reported |
| Still the Metal 3 core (plus `MTLResidencySet`) | — | WP7.10d |
| Not wired into Neptune or the app | — | `NPT_D3D12_LIBRARY_PATH` + the D3D11 umbrella both pointing at this dylib, and the guest ladder, are untested; `build-deps.sh` and the bundle still use UTM's pin alone |
| No performance numbers | — | ✅ WP7.10c: host bench of this build in `docs/testing/d3d12-bench.md` (guest needs the Neptune wiring first) |

## 8. WP7.10b: DXMT in the guest, DXIL capset, converter loader (2026-12-14)

**Result: the guest runs D3D12 on DXMT with DXIL on and no overrides.**
VM `wp75` runs patched Neptune plus the DXMT umbrella for D3D11, DXGI and
D3D12. There is no `NPT_CAPSET_CAPS` and no shader-model override. Rungs 1–3
pass with DXBC and DXIL, and both images equal the host reference:

```
ods: Triton: OpenAdapter12: host caps=0x000000f7
ods: Triton: 12.GetCaps SHADER_MODELS: 3 models (highest 0x61, dxil=1)
rung1: D3D12CreateDevice(adapter, 11_0) hr 0x0
rung1: max feature level 12_1, highest shader model 6.1, resource binding tier 2, tiled resources tier 2
rung2: clear 64x64 to (0.25,0.50,0.75,1.00), read back texel (0,0) = (64,128,191,255), 0 bad channels
rung3: triangle (DXBC VS+PS) covered 1152 px, centre (62,125,68,255), corner (0,0,0,255), fnv1a 0xaf00704d = host reference
rung3: triangle (DXIL VS+PS) covered 1152 px, centre (62,125,68,255), corner (0,0,0,255), fnv1a 0xaf00704d = host reference
PASSED (0 failures)
```

(`build/wp76/bench/ladder-honest.{txt,qemu.log}`.) FL 12_1 and tiled tier 2
are Triton's labels (G5); the host has FL 11_1 and tier 0.

**What it took, in the order the guest hit it:**

1. **Wave caps.** DXMT answered OPTIONS1 with zero lane counts. Triton
   passes host truth through, and the runtime reads zero lanes as an
   invalid topology, so it destroyed the device (`0x887a0020`) even on
   DXBC. Now: 32-wide SIMD groups and WaveOps on, which airconv lowers.
   Native 16-bit ops are no longer claimed at SM 6.0/6.1.
2. **No aborts on guest calls.** Triton's command-list reset sends
   `SOSetTargets(0, 0, NULL)`. DXMT's `IMPLEMENT_ME` called `abort()`, and
   the render worker died (signal 6). The guest is untrusted, so in native
   builds every `IMPLEMENT_ME` now logs once and returns (`E_NOTIMPL`, 0 or
   void). Calls that only reset to the default state are silent no-ops.
3. **DXIL capset (G1).** `patches/virglrenderer/0002`: Neptune's capset
   probe reads the D3D12 library's optional export
   `npt_d3d12_dxil_shader_model()`. With `NPT_BACKEND=dxmt` it claims DXIL
   when that export reports ≥ 6.1. vkd3d-proton lacks the export, so
   nothing changes for it.
4. **G2 bisect.** With the host at 6.0 the runtime refuses DXIL (run 4).
   At **6.1** it accepts (`ladder-sm61`, forced with
   `DXMT_D3D12_SHADER_MODEL=6_1`, an override removed in patch 0004). So 6.1 is the minimum, and it is
   `NPT_DXIL_MIN_SHADER_MODEL`.
5. **An honest 6.1 without Apple's converter.** SM 6.1 adds SV_ViewID and
   barycentrics/`GetAttributeAtVertex`. airconv maps ViewID to view 0, which
   is right at view-instancing tier 0 (reported). Barycentrics sit behind
   `BarycentricsSupported`, which is reported FALSE. airconv doesn't gate
   on the DXIL shader-model version. So DXMT reports 6.1 for airconv: an
   app that respects the caps gets nothing it can't run. airconv has no SM
   6.2+ (16-bit types) or 6.6 (`annotateHandle`/`createHandleFromBinding`):
   those need Apple's converter.
6. **PSOs without an input layout.** Found by the bench, not the ladder.
   The ladder's vertex shader reads a vertex buffer; the bench's builds its
   triangle from `SV_VertexID`. Triton rebuilds the shader container
   without an ISGN part when a vertex shader reads only system values.
   DXMT always read the input signature and failed every such PSO on the
   host (`E_FAIL`). The guest saw success, because creates are
   asynchronous, so its draws were dropped: frame `0x10731dc5` instead of
   the reference `0xdaec8345`, with "too fast" PSO and batch times. Now a
   PSO with no input elements skips the lookup, and the guest frame equals
   the host reference.

**Converter loader** (`src/d3d12/d3d12_shader_frontend.cpp`, patch 0002):
- **Where it looks** (as first written; patch 0004 removed the variable,
  see §9): `$DXMT_METAL_SHADER_CONVERTER` (a path; `0`/`off`
  disables), then next to `libdxmt-native.dylib` (a future bundle), then
  `/usr/local/lib/libmetalirconverter.dylib` (Apple's installer).
- Any path or symlink target containing "D3DMetal" is refused.
- It resolves 16 required `IR*` symbols. The names are from Apple's
  documentation and must be checked against the real header.
- **Not wired yet:** the compile path is not written. It needs the header
  for exact signatures, plus the converter's root-signature layout bound
  through DXMT's argument buffers. So a converter that is found is logged
  ("compile path is not wired yet") and DXIL stays on airconv.
- **Tests:** `scripts/wp76/test-shader-frontend.sh` checks parsing, the
  candidate order, refusal, DXIL detection and 8 probe cases with fake
  libraries. Apple's library isn't needed.

**Bench** (`docs/testing/d3d12-bench.md`, section "WP7.10b"):
- **Guest before:** no device (`0x887a0020`).
- **Guest after:** three runs, frames equal to the host for DXBC and DXIL.
  Against the vkd3d-proton + MoltenVK guest baseline:
  - device creation 41 vs 106 ms;
  - the 4000-draw batch 16–39% faster;
  - recording and frame interval the same within noise.
- **Host:** patch 0002 changes nothing measurable; every metric is inside
  the run spread over 6 interleaved runs each.
- Reports: `docs/bench/2026-12-14-{guest,host}-dxmt-wp710b.json`.

**Still open (WP7.10b part 2, after the owner installs Apple's package and
decides on its licence):**
- the compile path through Apple's converter;
- SM 6.6;
- native 16-bit ops;
- a DXIL test that needs > 6.1 (rung 3's shader is 6.0).

Also open:
- **`Create for id 0x2 failed on the host`:** identified with a temporary
  trace. It is a Triton probe, right after device creation: a 1×1 RGBA8
  `ROW_MAJOR` Texture2D on a write-back L0 custom heap. DXMT's validation
  rejects it with `E_INVALIDARG`, which is D3D12's rule for row-major
  textures without the cross-adapter flag. Triton carries on, so this is
  left as it is.
- **Unhandled `CheckFeatureSupport` features:** OPTIONS5/6/9/11 and
  COMMAND_QUEUE_PRIORITY. Triton zero-fills them, which is fine.

## 9. WP7.10d: Metal 4 submission (2026-12-14)

**Result: DXMT's D3D12 runs on a Metal 4 core, by default.** A D3D12
queue submits through an `MTL4CommandQueue`; the VM setting "Direct3D 12
submission" switches it to the Metal 3 path. (The first version was opt-in because
Metal 4 is slower; the owner chose Metal 4 as the default with Metal 3 as
the switch, 2026-12-14.)
The ladder passes on the host and in the guest, with images equal to the
references. It is clean under Metal API and GPU validation. It is slower than the Metal 3 path on
draw-heavy lists (numbers below). Set to Metal 3, the build behaves like
WP7.10b.

**How it works** (`patches/dxmt-d3d12/0003`, `src/nativemetal/dxmt_mtl4.{h,m}`,
ARC, native builds only). DXMT's command lists keep recording their
`wmtcmd_*` chains. Only the replay at `ExecuteCommandLists` changes:

- **Command buffers and allocators:**
  - one `MTL4CommandQueue` per D3D12 queue, with the device's global
    residency set attached;
  - one `MTL4CommandAllocator`, one residency set and one 1 MiB scratch
    buffer per in-flight slot (8);
  - completion through a shared event the queue signals after each commit;
  - errors through commit feedback.
- **Argument tables for root signatures:**
  - vertex, fragment, object, mesh and compute tables replace
    `set*Buffer` and `setTexture`;
  - `setBytes` data goes to the slot's scratch buffer;
  - render tables are sized to DXMT's binding slots (0–7), compute to 31;
  - shadow bindings: a slot is written just before a draw or dispatch that
    reads its stage, and only when it changed. Object and mesh tables are
    bound at the first mesh draw. Metal snapshots a table at each draw.
- **Residency sets:**
  - everything reached by GPU address (heaps, committed resources,
    descriptor heaps, query heaps) is already in DXMT's global set;
  - what commands name directly goes into the slot's set: the allocator's
    argument heap, ICBs, copy temporaries, index and indirect buffers,
    attachments and visibility buffers.
- **Stage barriers:**
  - each encoder starts with a queue barrier (after all producer stages,
    before its first stages). That is what the old wait/update pairs on
    one `MTLFence` expressed;
  - MTL4 compute encoders are concurrent, so consecutive dispatches and
    copies get encoder barriers, matching DXMT's serial Metal 3 encoders;
  - copies use MTL4 compute encoders, because MTL4 has no blit encoder.
- **Fences and present:**
  - D3D12 `Signal`/`Wait` become queue-level `signalEvent`/`waitForEvent`;
  - `Present` stays on the Metal 3 queue and presenter. A shared event
    orders it after the Metal 4 queue's earlier work and before its later
    work. Not exercised yet: rung 4 is WP7.10f.

**Kernel panic (2026-12-14, 11:03).** An experiment kept the slot's
residency set long-lived and removed single allocations from it. The next
host bench run panicked macOS:
`IOGPUGroupMemory::remove_memory_object() memory object not found`, panicked
task `d3d12benchhost` (`/Library/Logs/DiagnosticReports/panic-full-2026-12-14-110314.0002.panic`).
User code should not be able to panic the kernel, so this looks like an
Apple driver bug, but that experiment is what set it off.

The shipped code does what the version before it did, which ran cleanly:
- the set holds exactly the allocations of the slot's last submission;
- it is emptied, refilled and committed only when that list changes;
- single allocations are never removed.

After the reboot (with the owner's go-ahead) it ran the validated ladder,
a validated bench, 15 host bench runs and the guest runs below, without
incident. Don't reintroduce `removeAllocation:` on a long-lived set.

**Why it's slower.**
- Interleaved runs of the same dylib, Metal 4 against Metal 3 (encode =
  CPU time from command-buffer begin to commit, 10,000-draw batch):

  - Metal 4: 2.15 ms for the DXBC batch, 1.54 ms for DXIL;
  - Metal 3: about 1.33 ms (p50 over both pipelines; not split).

  The replayed commands are identical for both pipelines: per draw, 4
  buffer bindings, a viewport and the draw.
- The difference is in the driver's per-draw work. The profile shows
  AGX's Metal 4 render context in `encodeAndEmitRenderState`,
  `emitFragmentProgramVariantAndArguments` and per-draw shader-state
  transforms (`LdShdrTransformFootprint`).
- **Hypothesis:** pipelines built by the Metal 3 compiler cost extra per
  draw in a Metal 4 encoder. Pipelines built through `MTL4Compiler` are
  WP7.10e; measure this again then. The goal is Metal 4 at least as fast
  as Metal 3.
- **Ruled out:**
  - shrinking the argument tables;
  - shadowing bindings;
  - re-committing the residency set only on change;
  - dropping the encoder-start queue barrier (which changed nothing
    measurable).

**Host bench** (Mac15,3, AC power, 5 interleaved runs per column, median of
p50s; `before` = WP7.10b, `build/wp76/prefix-710b`):

| metric | unit | before (WP7.10b) | spread | WP7.10d, Metal 3 | vs before | WP7.10d, Metal 4 (now the default) | spread | Metal 4 vs before |
|---|---|---|---|---|---|---|---|---|
| `batch_record.dxbc` | ms | 0.1855 | 2% | 0.1895 | +2.2% | 0.1875 | 1% | +1.1% |
| `batch_record.dxil` | ms | 0.1864 | 4% | 0.1875 | +0.6% | 0.1867 | 4% | +0.2% |
| `batch_record_rate.dxbc` | draws/s | 5.351e+07 | 2% | 5.275e+07 | -1.4% | 5.299e+07 | 1% | -1.0% |
| `batch_record_rate.dxil` | draws/s | 5.317e+07 | 4% | 5.329e+07 | +0.2% | 5.349e+07 | 4% | +0.6% |
| `batch_time.dxbc` | ms | 2.789 | 7% | 2.813 | +0.9% | 3.865 | 1% | +38.6% |
| `batch_time.dxil` | ms | 2.787 | 1% | 2.783 | -0.1% | 2.942 | 1% | +5.6% |
| `batch_time_rate.dxbc` | draws/s | 3.585e+06 | 8% | 3.554e+06 | -0.9% | 2.579e+06 | 1% | -28.1% |
| `batch_time_rate.dxil` | draws/s | 3.584e+06 | 1% | 3.584e+06 | +0.0% | 3.397e+06 | 1% | -5.2% |
| `device_create` | ms | 7.257 | 89% | 6.902 | -4.9% | 6.792 | 11% | -6.4% |
| `frame_record.dxbc` | ms | 0.009375 | 4% | 0.009625 | +2.7% | 0.0095 | 1% | +1.3% |
| `frame_record.dxil` | ms | 0.009416 | 4% | 0.009417 | +0.0% | 0.009542 | 2% | +1.3% |
| `frame_time.dxbc` | ms | 0.1853 | 1% | 0.1853 | +0.0% | 0.1907 | 2% | +2.9% |
| `frame_time.dxil` | ms | 0.1847 | 1% | 0.185 | +0.1% | 0.1902 | 2% | +2.9% |
| `pso_create_first.dxbc` | ms | 1.267 | 1175% | 1.186 | -6.4% | 1.214 | 18% | -4.2% |
| `pso_create_first.dxil` | ms | 1.107 | 200% | 1.108 | +0.1% | 1.083 | 3% | -2.2% |
| `pso_create_repeat.dxbc` | ms | 0.3894 | 7% | 0.3801 | -2.4% | 0.376 | 4% | -3.4% |
| `pso_create_repeat.dxil` | ms | 0.4367 | 6% | 0.4447 | +1.8% | 0.4537 | 21% | +3.9% |
| `pso_create_variant.dxbc` | ms | 0.4009 | 9% | 0.3919 | -2.2% | 0.4108 | 13% | +2.5% |
| `pso_create_variant.dxil` | ms | 0.459 | 11% | 0.4732 | +3.1% | 0.4578 | 7% | -0.3% |
| `submit_latency` | ms | 0.03196 | 2% | 0.03188 | -0.3% | 0.03592 | 12% | +12.4% |
| `upload_cpu_write` | ms | 0.4928 | 8% | 0.481 | -2.4% | 0.4759 | 4% | -3.4% |
| `upload_cpu_write_rate` | MB/s | 6.758e+04 | 6% | 6.843e+04 | +1.2% | 7.003e+04 | 3% | +3.6% |
| `upload_gpu_copy` | ms | 0.9901 | 2% | 1.033 | +4.3% | 1.031 | 3% | +4.2% |
| `upload_gpu_copy_rate` | MB/s | 3.372e+04 | 4% | 3.186e+04 | -5.5% | 3.217e+04 | 6% | -4.6% |

All runs give frames `0xdaec8345` for DXBC and DXIL, with no errors. The
Metal 3 path (the default when these runs were taken) is WP7.10b within the spread. A later run of the Metal 4-default
build gave the Metal 4 column again (batch 3.88/2.95 ms, frame 0.191 ms).
Metal 4:
- 10,000-draw batch: +5.6% for DXIL, +38.6% for DXBC;
- 256-draw frame interval: +2.9%;
- copies: the same as the default path;
- submit latency: +12% (36 µs).

**Guest** (wp75, the WP7.10b environment variables; these runs were taken
while Metal 4 was opt-in, through an environment variable the bench no
longer forwards, and the "default" run is the Metal 3 path. The QEMU logs confirm which path
ran):

- **Ladder** (`build/wp76/bench/d-ladder-m4.{txt,qemu.log}`):
  `host caps=0x000000f7`, `highest shader model 6.1`, `rung2: … 0 bad
  channels`, `rung3: triangle (DXBC VS+PS) … fnv1a 0xaf00704d = host
  reference`, the same with DXIL, `PASSED (0 failures)`.
- **Bench:** 3 Metal 4 runs and 1 default run after the reboot. Every run
  gives `device hr 0x00000000, FL 12_1, SM 6.1` and frames `0xdaec8345`
  for DXBC and DXIL. The "before" column is WP7.10b's three runs from
  before the reboot, so compare Metal 4 with the default run taken
  alongside it:

| metric | unit | before: WP7.10b (median of 3) | spread | WP7.10d default (1 run) | WP7.10d, Metal 4 (median of 3) | spread | Metal 4 vs before |
|---|---|---|---|---|---|---|---|
| `batch_record.dxbc` | ms | 0.9153 | 5% | 0.9041 | 0.9027 | 3% | -1% |
| `batch_record.dxil` | ms | 0.9406 | 3% | 0.8857 | 0.9032 | 2% | -4% |
| `batch_record_rate.dxbc` | draws/s | 1.092e+07 | 4% | 1.104e+07 | 1.104e+07 | 3% | +1% |
| `batch_record_rate.dxil` | draws/s | 1.06e+07 | 3% | 1.129e+07 | 1.104e+07 | 2% | +4% |
| `batch_time.dxbc` | ms | 4.062 | 12% | 3.685 | 5.266 | 3% | +30% |
| `batch_time.dxil` | ms | 4.145 | 43% | 3.62 | 3.886 | 7% | -6% |
| `batch_time_rate.dxbc` | draws/s | 2.452e+06 | 13% | 2.712e+06 | 1.886e+06 | 3% | -23% |
| `batch_time_rate.dxil` | draws/s | 2.408e+06 | 36% | 2.761e+06 | 2.543e+06 | 7% | +6% |
| `device_create` | ms | 40.73 | 3% | 41.61 | 39.36 | 7% | -3% |
| `frame_record.dxbc` | ms | 0.02646 | 8% | 0.02508 | 0.02533 | 2% | -4% |
| `frame_record.dxil` | ms | 0.02708 | 4% | 0.02542 | 0.02546 | 2% | -6% |
| `frame_time.dxbc` | ms | 0.2545 | 15% | 0.2124 | 0.2351 | 3% | -8% |
| `frame_time.dxil` | ms | 0.2452 | 40% | 0.219 | 0.2352 | 2% | -4% |
| `pso_create_first.dxbc` | ms | 0.2563 | 20% | 0.2928 | 0.3847 | 10% | +50% |
| `pso_create_first.dxil` | ms | 0.1632 | 17% | 0.1545 | 0.2033 | 15% | +25% |
| `pso_create_repeat.dxbc` | ms | 0.005375 | 6% | 0.005125 | 0.005375 | 3% | +0% |
| `pso_create_repeat.dxil` | ms | 0.004167 | 4% | 0.00425 | 0.004083 | 2% | -2% |
| `pso_create_variant.dxbc` | ms | 0.0075 | 47% | 0.007291 | 0.008041 | 1% | +7% |
| `pso_create_variant.dxil` | ms | 0.006 | 2% | 0.005792 | 0.005875 | 4% | -2% |
| `submit_latency` | ms | 0.1331 | 23% | 0.1214 | 0.1241 | 24% | -7% |
| `upload_cpu_write` | ms | 0.5274 | 14% | 0.5178 | 0.5391 | 6% | +2% |
| `upload_cpu_write_rate` | MB/s | 6.323e+04 | 13% | 6.455e+04 | 6.132e+04 | 2% | -3% |
| `upload_gpu_copy` | ms | 2.412 | 47% | 2.175 | 2.203 | 2% | -9% |
| `upload_gpu_copy_rate` | MB/s | 9875 | 71% | 1.528e+04 | 1.498e+04 | 2% | +52% |

Metal 4 against today's default run:
- 10,000-draw batch: DXBC 5.27 vs 3.69 ms (+43%), DXIL 3.89 vs 3.62 ms (+7%);
- frame interval: 0.235 vs 0.212–0.219 ms (+7–11%);
- first PSO: slower (+30–50%; guest PSO creation is deferred, see the
  bench caveats);
- copies and submit latency: the same within noise.

This is the same picture as the host.

**No environment switches (owner, 2026-12-14; docs/01 D17, patch 0004).**

The setting:
- Metal 4 or Metal 3 is the per-VM setting "Direct3D 12 submission"
  (`VMConfig.d3d12Submission`; VM Settings ▸ Graphics & Network;
  `vm set --d3d12-submission`; bench `--d3d12-submission`).
- `QEMUCommand` passes it to the renderer as `DXMT_D3D12_METAL4`, which it
  always sets.

What the user's environment can no longer do:
- QEMU and the bench host drop every renderer variable inherited from it
  (`DXMT_`, `NPT_`, `VKD3D_`, `MVK_`, `MTL_`, `DYLD_` and the others in
  `QEMUCommand.rendererVariablePrefixes`).
- DXMT no longer reads `DXMT_METAL_SHADER_CONVERTER` or
  `DXMT_D3D12_SHADER_MODEL`.
- The bench's generic `--env` became typed options.

Checked in the guest:
- The shell exported `DXMT_D3D12_METAL4=0` and `NPT_CAPSET_CAPS=0x37`, the
  VM kept the default. Result: `D3D12 queue: Metal 4`, `host caps=0x000000f7`.
- With `--d3d12-submission metal3`: `D3D12 queue: Metal 3`.
- Both runs passed the ladder: rungs 1–3 `0xaf00704d = host reference`,
  `PASSED (0 failures)` (`build/wp76/bench/noenv-*.{txt,qemu.log}`).

**Not done:**
- Metal 4 as fast as Metal 3 (WP7.10e, with `MTL4Compiler` pipelines);
- the swapchain present on Metal 4 (rung 4, WP7.10f);
- placement sparse resources (WP7.10e).

## Reproduce this note's runs

```bash
guest/tools/d3d12test/build.sh                  # now with the ODS capture
# FAT32 test disk with d3d12guesttest.exe + run.cmd at build/wp75/wp75-tests.img
NPT_CAPSET_CAPS=0xf7 VKD3D_SHADER_MODEL=6_6 VKD3D_DEBUG=warn \
  seemlessctl vm run --root build/wp75/root --name wp75
# in the guest: Win+R, D:\run.cmd (typed over QMP input.sock); then vm stop
# and read result.txt from the image
```

Run 4 is the same without `VKD3D_SHADER_MODEL`. The Triton source read
for section 2 is the pinned `win-umd-mesa` (`68b837c`), fetched sparsely
into `build/wp76/src/` (read only, nothing built).

## Sources (fetched 2026-12-13)

- Metal 4: https://developer.apple.com/videos/play/wwdc2025/205/ ,
  https://developer.apple.com/documentation/metal/mtlresidencyset ,
  https://developer.apple.com/metal/whats-new/ ,
  https://developer.apple.com/videos/play/wwdc2026/357/
- Metal Shader Converter: https://developer.apple.com/metal/shader-converter/ ;
  licence clause as quoted at
  https://github.com/metalsharp/VKD3D-Proton-MacOS/releases/tag/deps-metal-shaderconverter-4.0b3
- GPTK: https://developer.apple.com/games/game-porting-toolkit/ ,
  https://developer.apple.com/forums/thread/841547
- d3dmetal-native: https://github.com/utmapp/d3dmetal-native
- DXMT D3D12: https://github.com/3Shain/dxmt/releases/tag/v0.81
- MoltenVK deprecation and KosmicKrisp:
  https://www.khronos.org/blog/from-portability-to-conformance-a-new-chapter-for-layered-vulkan-on-apple ,
  https://docs.mesa3d.org/drivers/kosmickrisp.html
- D3D12 DDI shader models and feature levels:
  https://learn.microsoft.com/en-us/windows-hardware/drivers/ddi/d3d12umddi/ne-d3d12umddi-d3d12ddi_shader_model ,
  https://learn.microsoft.com/en-us/windows/win32/direct3d12/hardware-feature-levels
- DXIL hash: https://devblogs.microsoft.com/directx/open-sourcing-dxil-validator-hash/
