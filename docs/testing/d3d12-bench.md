# D3D12 bench (`seemlessctl bench d3d12`, WP7.10c)

The before/after numbers for D3D12 backend work (CLAUDE.md: no performance
change without them). Spec: `docs/spikes/WP7.6-d3d12-metal4.md` §4.
Baselines: `docs/bench/`. Results of the baseline runs: the end of this file.

## Pieces

| Piece | Where |
|-------|-------|
| Workload (C, shared by guest and host) | `guest/tools/d3d12bench/bench_scenes.h` |
| Guest program, Windows ARM64, freestanding (no SDK/CRT) | `guest/tools/d3d12bench/d3d12bench.c` → `build/bench/guest/d3d12bench.exe` |
| Host program, dlopens the backend as Neptune does | `scripts/d3d12-host/d3d12benchhost.c` → `build/bench/bin/d3d12benchhost` |
| Shaders (DXBC + signed DXIL from one HLSL, from vkd3d-proton's committed test headers; no DXC on the Mac) | `guest/tools/d3d12bench/extract-shaders.py` → `build/bench/gen/` |
| Validation, statistics, report, compare | `kit/Sources/SeemlessKit/Bench/D3D12Bench.swift` |
| Guest run (disk, VM, typing, CPU sampling) | `kit/Sources/SeemlessKit/Bench/D3D12BenchRunner.swift` |
| FAT32 image writer/reader (no mounting) | `kit/Sources/SeemlessKit/Bench/FAT32Image.swift` |
| CLI | `kit/Sources/seemlessctl/BenchCommands.swift` |
| Tests | `kit/Tests/SeemlessKitTests/BenchTests.swift` |

## Run it

```bash
guest/tools/d3d12bench/build.sh      # needs build-deps vkd3d, Homebrew llvm, rustup's rust-lld
```

Guest (the VM must be stopped and sign in by itself; US keyboard layout):

```bash
seemlessctl bench d3d12 --root build/wp75/root --name wp75 \
  --capset-caps 0xf7 --vkd3d-shader-model 6_6 --out after.json
```

The two overrides give the guest DXIL (FL 12_1 / SM 6.6; WP7.6 note
§2). Without them the DXIL variant fails at PSO creation and is reported as
an error, while DXBC still runs.

Host (no VM; the same scenes against a library):

```bash
seemlessctl bench d3d12 --target host [--library build/wp76/prefix/lib/libdxmt-native.dylib] --out host.json
```

Compare, show:

```bash
seemlessctl bench compare docs/bench/baseline-guest-vkd3d-moltenvk.json after.json
```

```bash
seemlessctl bench show after.json
```

`compare` exits 1 if any metric got worse by more than `--threshold`
(default 5%), and warns when the runs differ in target, workload config,
device caps, frame image, VM, Mac or power source. `--statistic p95` etc.

Options worth knowing: `--quick` (smoke test, not comparable with full
runs), `--library`, `--d3d11-library` (the DXMT umbrella as D3D11/DXGI too),
`--renderer-prefix` (a private virglrenderer build), `--d3d12-submission
metal4|metal3`, `--capset-caps`, `--vkd3d-shader-model` (typed options,
passed through `LaunchOptions.environmentOverrides`; the generic `--env` is
gone, and renderer variables in your shell are ignored: no environment
switches, owner 2026-12-14),
`--keep-shader-cache`, `--window` (QEMU window instead of the exported
display; the desktop wait then becomes a fixed 90 s), `--timeout`,
`--boot-timeout`. Next to the report, `<name>.run/` keeps the bench disk,
the empty shader cache the run used, and `desktop.png` (the screen when
typing started) or `timeout.png`.

## How a guest run works

1. kit writes a fresh 64 MiB FAT32 image (label `SLBENCH`) with
   `D3DBENCH.EXE` and `SLBENCH.CMD`, without mounting anything.
2. The VM starts with it as a USB disk, the display exported (no window),
   `NPT_D3D12_LIBRARY_PATH` = the library, `VKD3D_SHADER_CACHE_PATH` = an
   empty directory, plus `--env`.
3. It waits until the exported scanout (what `seemlessctl screenshot`
   reads) shows the same non-black picture in 3 captures 5 s apart, at
   least 30 s after start. QMP screendump can't be used: it is black once
   the 3D driver owns the display, and the first version of this check
   "settled" on a black screen.
4. Win+R, `cmd`, then over QMP `send-key`:
   `for %d in (D E F G H I J K L M N) do @if exist %d:\SLBENCH.CMD %d:\SLBENCH.CMD`
   (on wp75 the bench disk is E:, because the VM's own test disk is D:).
5. The script runs the exe from its own drive (`OUTPUT.TXT`, `EXIT.TXT`)
   and powers Windows off. From Enter until QEMU exits, kit samples the CPU
   time of QEMU and of its descendants (the `virgl_render_server`
   processes, one per guest D3D context) every 250 ms.
6. kit reads `OUTPUT.TXT` from the image, validates it (the guest is
   untrusted: schema, names, sizes, sample ranges), and writes the report.
   It also stores the `npt: loaded …` lines and the `err:` count from this
   run's QEMU log.

A whole guest run takes about 1 min 30 s: ~30 s to the desktop, a few
seconds of bench, then the shutdown.

## Metrics

All times are wall-clock nanoseconds in the raw output, milliseconds in the
report; p50/p95/p99 are nearest-rank. Each shader-dependent test runs with
DXBC (`.dxbc`) and with signed DXIL (`.dxil`) compiled from the same HLSL.

| Metric | What one sample is | Notes |
|--------|--------------------|-------|
| `device_create` | `D3D12CreateDevice` | One sample: indicative only |
| `pso_create_first` | the first PSO with these shaders | One sample. In the guest the call returns before the host compiles (see below) |
| `pso_create_variant` | a PSO with a new RT format/blend state, same shaders | 15 samples |
| `pso_create_repeat` | the first PSO's desc again | backend caches |
| `frame_record` | CPU time to record one frame | 256 draws, each with a viewport + root-constant change |
| `frame_time` | interval between frame starts, two frames in flight | 1000 frames after ≥30 frames and ≥1 s of warm-up. 1280×720 RGBA8, no present (rung 4 does not work), so it is submit-bound, not vsync |
| `batch_record`, `batch_time` (+ `_rate`, draws/s) | record / record+execute+fence-wait of 10,000 tiny draws in one list | 50 batches |
| `submit_latency` | execute an empty list + signal → fence seen | 300 samples; the round trip through Triton, Neptune and back |
| `upload_cpu_write` (+ `_rate`, MB/s) | write 32 MiB into a mapped upload heap | 10 samples |
| `upload_gpu_copy` (+ `_rate`, MB/s) | copy 32 MiB upload → default, fence wait | 10 samples |

`frame.dxbc` / `frame.dxil` hashes: fnv1a of the last frame. The same
scene must give the same image on every backend (vkd3d-proton and DXMT on
the host, and the guest, all give `0xdaec8345`).

### Caveats (read before believing a number)

- **Guest PSO creation is deferred.** Guest `pso_create_*` take ~5 µs, far
  less than one `submit_latency` round trip (~150 µs), so Triton returns
  before the host has compiled; a few calls wait (p95 of
  `pso_create_variant.dxbc` up to ~5 ms). The host compile cost lands in
  the warm-up frames, which are not measured. PSO compile cost is measured
  properly only on the host (`--target host`), until the bench times the
  first draw with each PSO.
- **"Cold" is cold for vkd3d-proton only.** Each run gets an empty
  `VKD3D_SHADER_CACHE_PATH`, but Metal's system shader cache survives, so
  a second run's first PSO can be faster than the first's.
- **Noise.** Host runs repeat within ~2%, apart from GPU copies and the
  single-sample metrics. Guest runs are noisier (vCPU scheduling). See
  the spread column in the baseline table: compare guest numbers across
  ≥3 runs, or use a wider `--threshold`.
- **Clocks and power.** The first version synced on the fence after
  every frame; the GPU then idled between frames and host results swung
  20–40% between runs. Two frames in flight plus a ≥1 s warm-up fixed it
  on the host. Reports record the power source; the baseline below was on
  battery (Low Power Mode off), with another session's VM (`wp42`) idling
  at 5–10% CPU.
- **Check the frame hash first.** Every working route gives `0xdaec8345`
  for both shader formats. A different hash means draws were dropped. The
  first WP7.10b guest run gave `0x10731dc5`: every PSO failed on the host,
  and the guest never saw it (creates are asynchronous). Its batch and PSO
  times looked fast, and they were meaningless.
- **Host CPU window** (`host.windowSeconds` etc.) runs from Enter to QEMU's
  exit, so it includes the script's 3 s wait and Windows' shutdown, not
  just the bench.

## Baseline (2026-12-14)

Reports in `docs/bench/` (compare against these):

| File | What |
|------|------|
| `2026-12-14-guest-vkd3d-moltenvk.json` | **The baseline**: guest wp75 → Triton → Neptune → vkd3d-proton a8b7cd4 → MoltenVK 1.4.2 → Metal (the WP7.5 route) |
| `2026-12-14-host-vkd3d-moltenvk.json` | The same library, host only (no VM) |
| `2026-12-14-host-dxmt-wp710a.json` | The WP7.10a DXMT D3D12 umbrella (`build/wp76/prefix/lib/libdxmt-native.dylib`), host only. It is not wired into Neptune yet, so no guest run |
| `2026-12-14-guest-dxmt-wp710b.json` | WP7.10b: guest wp75 → Triton → patched Neptune → the DXMT umbrella (D3D11, DXGI, D3D12) → Metal. Run 2 of 3; section "WP7.10b" below |
| `2026-12-14-host-dxmt-wp710b.json` | WP7.10b DXMT, host only (run 3 of 6) |

Mac15,3, macOS 27.3 (26C60), **battery power**, another session's VM
idling alongside, checkout `0e1bf6a-dirty`. Three runs of each vkd3d
route. The table shows the median of the three p50s and their spread
((max − min) / median):

| metric | unit | guest p50 (median of 3) | guest spread | host vkd3d p50 | host spread | host DXMT p50 | DXMT vs vkd3d |
|---|---|---|---|---|---|---|---|
| `device_create` | ms | 106.2 | 22% | 57.88 | 52% | 7.981 | -86% |
| `pso_create_first.dxbc` | ms | 0.2335 | 61% | 0.7718 | 571% | 13.49 | +1648% |
| `pso_create_variant.dxbc` | ms | 0.008 | 13% | 0.3999 | 5% | 0.3874 | -3% |
| `pso_create_repeat.dxbc` | ms | 0.005417 | 7% | 0.2175 | 1% | 0.3666 | +69% |
| `frame_record.dxbc` | ms | 0.02617 | 4% | 0.01983 | 0% | 0.009125 | -54% |
| `frame_time.dxbc` | ms | 0.2476 | 12% | 0.1757 | 0% | 0.1867 | +6% |
| `batch_record.dxbc` | ms | 0.9113 | 4% | 0.6405 | 1% | 0.1817 | -72% |
| `batch_time.dxbc` | ms | 6.713 | 22% | 3.569 | 0% | 2.78 | -22% |
| `batch_time_rate.dxbc` | draws/s | 1486593 | 28% | 2798442 | 0% | 3593083 | +28% |
| `pso_create_first.dxil` | ms | 0.187 | 34% | 0.7586 | 2% | 2.793 | +268% |
| `pso_create_variant.dxil` | ms | 0.005792 | 4% | 0.3164 | 4% | 0.4397 | +39% |
| `pso_create_repeat.dxil` | ms | 0.004042 | 3% | 0.2205 | 1% | 0.4242 | +92% |
| `frame_record.dxil` | ms | 0.02575 | 4% | 0.01937 | 2% | 0.00925 | -52% |
| `frame_time.dxil` | ms | 0.2294 | 6% | 0.1757 | 1% | 0.1874 | +7% |
| `batch_record.dxil` | ms | 0.9164 | 7% | 0.6352 | 1% | 0.1819 | -71% |
| `batch_time.dxil` | ms | 4.916 | 10% | 3.485 | 1% | 2.827 | -19% |
| `batch_time_rate.dxil` | draws/s | 2015063 | 11% | 2866733 | 0% | 3533569 | +23% |
| `submit_latency` | ms | 0.1475 | 1% | 0.03725 | 0% | 0.032 | -14% |
| `upload_cpu_write_rate` | MB/s | 63425 | 6% | 65297 | 2% | 69899 | +7% |
| `upload_gpu_copy_rate` | MB/s | 14311 | 8% | 30977 | 14% | 33103 | +7% |

All runs give the same frame image (`0xdaec8345`, DXBC and DXIL) and no
errors. Guest: FL 12_1, SM 6.6, binding tier 3. Host vkd3d: FL 11_0
(binding tier 3). DXMT: FL 11_1, SM 6.0, binding tier 2. Host CPU over a
guest run (window ≈ 8.6 s, Enter → QEMU exit): QEMU 15.9–16.1 s, render
servers 3.1–3.2 s. Each run logged 11 `err:` lines in the QEMU log (not
investigated).

What it says:

- **Guest overhead.** A submit round trip costs 0.15 ms in the guest vs
  0.037 ms on the host (4×). A frame costs 0.23–0.25 ms vs 0.18 ms. The
  10k-draw batch runs at about half the host's draws/s. GPU copy reaches
  14 GB/s vs 31 GB/s. CPU writes into the upload heap run at host speed.
- **DXMT vs vkd3d-proton on the host** (what WP7.10 starts from): 3–4×
  cheaper command recording, +23–28% draws/s, and device creation is 7×
  faster. PSO creation is slower: the first DXBC PSO takes 13 ms (airconv),
  and repeats are not cached (+69–92%). Frame time and uploads are within
  ±7%.
- **Noise.** Host vkd3d metrics repeat within ~2%, except
  `upload_gpu_copy` (14%) and the single-sample `device_create`
  (52%) and `pso_create_first.dxbc` (571%: the first run of the batch
  paid Metal's own shader compile; the next two hit Metal's cache).
  Guest metrics: submit, record and `frame_time.dxil` are within 7%.
  `frame_time.dxbc` is within 12%, `batch_time` within 10–28%, and
  single-sample metrics are worse. **Suggested thresholds:** host
  `--threshold 5`. For the guest, compare against ≥3 runs and treat
  <15% on frame/batch times as noise. Don't read guest PSO numbers
  (see Caveats).

Exact command and output (guest, run 1 = the committed baseline):

```
$ seemlessctl bench d3d12 --root build/wp75/root --name wp75 --env NPT_CAPSET_CAPS=0xf7 \
    --env VKD3D_SHADER_MODEL=6_6 \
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

Host runs: `seemlessctl bench d3d12 --target host --out …` (vkd3d-proton
is the default library) and
`--target host --library build/wp76/prefix/lib/libdxmt-native.dylib`.

## WP7.10b: DXMT in the guest (2026-12-14)

Mac15,3, macOS 27.3, **AC power**, other sessions' VMs running. These
numbers are not comparable with the battery baseline above in absolute
terms; look at the ratios and spreads.

**Guest before:** no numbers. With stock Neptune and the WP7.10a DXMT, the
guest's `D3D12CreateDevice` fails with `0x887a0020`
(`build/wp76/bench/before-guest-dxmt-1.json`), so the bench stops at
device creation.

**Guest after:** three runs, no overrides (as run then; today the same
run is `--library <dylib> --d3d11-library <dylib> --renderer-prefix
$PWD/build/wp76/virgl-prefix`):

```
seemlessctl bench d3d12 --root build/wp75/root --name wp75 \
    --library $PWD/build/wp76/prefix/lib/libdxmt-native.dylib \
    --env NPT_D3D11_LIBRARY_PATH=$PWD/build/wp76/prefix/lib/libdxmt-native.dylib \
    --env NPT_DXGI_LIBRARY_PATH=$PWD/build/wp76/prefix/lib/libdxmt-native.dylib \
    --env DYLD_LIBRARY_PATH=$PWD/build/wp76/virgl-prefix/lib \
    --env RENDER_SERVER_EXEC_PATH=$PWD/build/wp76/virgl-prefix/libexec/virgl_render_server \
    --label "after WP7.10b: …, run N" --out build/wp76/bench/after-guest-dxmt-N.json
```

Every run: `device hr 0x00000000, FL 12_1, SM 6.1`, frame hashes
`0xdaec8345` for DXBC and DXIL (equal to the host). Compared with the
vkd3d-proton guest baseline (its three battery runs), median of 3 p50s:

| metric | unit | vkd3d-proton + MoltenVK p50 (median of 3) | spread | DXMT p50 (median of 3) | spread | DXMT vs vkd3d |
|---|---|---|---|---|---|---|
| `batch_record.dxbc` | ms | 0.9113 | 4% | 0.9153 | 5% | +0% |
| `batch_record.dxil` | ms | 0.9164 | 7% | 0.9406 | 3% | +3% |
| `batch_record_rate.dxbc` | draws/s | 1.096e+07 | 4% | 1.092e+07 | 4% | -0% |
| `batch_record_rate.dxil` | draws/s | 1.09e+07 | 7% | 1.06e+07 | 3% | -3% |
| `batch_time.dxbc` | ms | 6.713 | 22% | 4.062 | 12% | -39% |
| `batch_time.dxil` | ms | 4.916 | 10% | 4.145 | 43% | -16% |
| `batch_time_rate.dxbc` | draws/s | 1.487e+06 | 28% | 2.452e+06 | 13% | +65% |
| `batch_time_rate.dxil` | draws/s | 2.015e+06 | 11% | 2.408e+06 | 36% | +19% |
| `device_create` | ms | 106.2 | 22% | 40.73 | 3% | -62% |
| `frame_record.dxbc` | ms | 0.02617 | 4% | 0.02646 | 8% | +1% |
| `frame_record.dxil` | ms | 0.02575 | 4% | 0.02708 | 4% | +5% |
| `frame_time.dxbc` | ms | 0.2476 | 12% | 0.2545 | 15% | +3% |
| `frame_time.dxil` | ms | 0.2294 | 6% | 0.2452 | 40% | +7% |
| `pso_create_first.dxbc` | ms | 0.2335 | 61% | 0.2563 | 20% | +10% |
| `pso_create_first.dxil` | ms | 0.187 | 34% | 0.1632 | 17% | -13% |
| `pso_create_repeat.dxbc` | ms | 0.005417 | 7% | 0.005375 | 6% | -1% |
| `pso_create_repeat.dxil` | ms | 0.004042 | 3% | 0.004167 | 4% | +3% |
| `pso_create_variant.dxbc` | ms | 0.008 | 13% | 0.0075 | 47% | -6% |
| `pso_create_variant.dxil` | ms | 0.005792 | 4% | 0.006 | 2% | +4% |
| `submit_latency` | ms | 0.1475 | 1% | 0.1331 | 23% | -10% |
| `upload_cpu_write` | ms | 0.5105 | 1% | 0.5274 | 14% | +3% |
| `upload_cpu_write_rate` | MB/s | 6.343e+04 | 6% | 6.323e+04 | 13% | -0% |
| `upload_gpu_copy` | ms | 2.338 | 8% | 2.412 | 47% | +3% |
| `upload_gpu_copy_rate` | MB/s | 1.431e+04 | 8% | 9875 | 71% | -31% |

Read it with the caveats above: guest PSO times are deferred, and the
spreads are wide. What holds across runs:
- device creation is about 2.6× faster;
- the 4000-draw batch is 16–39% faster;
- recording and the single-frame interval are the same within noise.

**Host before/after** (WP7.10a DXMT = patch 0001 only, built into
`build/wp76/prefix-before`, against the final 0001 + 0002), 6 interleaved
runs each, AC power:

| metric | unit | before p50 (median of 6) | spread | after p50 (median of 6) | spread | after vs before |
|---|---|---|---|---|---|---|
| `batch_record.dxbc` | ms | 0.1851 | 5% | 0.1857 | 10% | +0.3% |
| `batch_record.dxil` | ms | 0.1808 | 8% | 0.1848 | 8% | +2.2% |
| `batch_record_rate.dxbc` | draws/s | 5.39e+07 | 5% | 5.363e+07 | 10% | -0.5% |
| `batch_record_rate.dxil` | draws/s | 5.529e+07 | 8% | 5.385e+07 | 9% | -2.6% |
| `batch_time.dxbc` | ms | 2.812 | 11% | 2.865 | 51% | +1.9% |
| `batch_time.dxil` | ms | 2.803 | 13% | 2.838 | 21% | +1.3% |
| `batch_time_rate.dxbc` | draws/s | 3.548e+06 | 31% | 3.489e+06 | 39% | -1.7% |
| `batch_time_rate.dxil` | draws/s | 3.566e+06 | 33% | 3.517e+06 | 36% | -1.4% |
| `device_create` | ms | 7.098 | 33% | 7.271 | 23% | +2.4% |
| `frame_record.dxbc` | ms | 0.01017 | 24% | 0.01002 | 35% | -1.4% |
| `frame_record.dxil` | ms | 0.009584 | 9% | 0.009312 | 9% | -2.8% |
| `frame_time.dxbc` | ms | 0.1878 | 5% | 0.1898 | 9% | +1.0% |
| `frame_time.dxil` | ms | 0.1857 | 3% | 0.186 | 4% | +0.2% |
| `pso_create_first.dxbc` | ms | 1.242 | 1095% | 1.298 | 47% | +4.5% |
| `pso_create_first.dxil` | ms | 1.106 | 191% | 1.17 | 33% | +5.7% |
| `pso_create_repeat.dxbc` | ms | 0.3773 | 6% | 0.3854 | 6% | +2.1% |
| `pso_create_repeat.dxil` | ms | 0.4374 | 3% | 0.4508 | 13% | +3.1% |
| `pso_create_variant.dxbc` | ms | 0.3923 | 4% | 0.3981 | 12% | +1.5% |
| `pso_create_variant.dxil` | ms | 0.4489 | 5% | 0.4873 | 27% | +8.6% |
| `submit_latency` | ms | 0.03271 | 8% | 0.0325 | 10% | -0.6% |
| `upload_cpu_write` | ms | 0.485 | 16% | 0.4992 | 10% | +2.9% |
| `upload_cpu_write_rate` | MB/s | 6.903e+04 | 16% | 6.617e+04 | 10% | -4.1% |
| `upload_gpu_copy` | ms | 1.017 | 6% | 1.043 | 10% | +2.6% |
| `upload_gpu_copy_rate` | MB/s | 3.23e+04 | 8% | 3.203e+04 | 19% | -0.8% |

Frames are equal (`0xdaec8345`), and there are no errors. The host goes
from SM 6.0 to 6.1, which is a cap change only. Every difference is
inside the run-to-run spread: WP7.10b changes nothing on the host's hot
paths.

## WP7.10d: Metal 4 submission (2026-12-14)

DXMT's D3D12 queues submit through Metal 4 by default; the VM setting
"Direct3D 12 submission" (or bench `--d3d12-submission metal3`) switches
to the Metal 3 path. These runs were taken while Metal 4 was opt-in, with
an environment variable that the bench no longer forwards. Full tables are
in `docs/spikes/WP7.6-d3d12-metal4.md` §9. New reports:
- `docs/bench/2026-12-14-host-dxmt-wp710d-metal4.json` (host run 3 of 5);
- `docs/bench/2026-12-14-guest-dxmt-wp710d-metal4.json` (guest run 2 of 3).

Every run gives frames `0xdaec8345`. Metal 4 against the default path:

| | host | guest |
|---|---|---|
| 10,000-draw batch, DXIL | +5.6% | +7% |
| 10,000-draw batch, DXBC | +38.6% | +43% |
| frame interval | +2.9% | +7–11% |
| copies | the same | the same |

The Metal 3 path is WP7.10b within the spread.

Compare paths with interleaved runs of the same dylib, toggling only the
environment variable. After a reboot, wait for Spotlight to finish
re-indexing: the first runs after this session's reboot ranged 2.97–5.3 ms
on the same batch.

## WP7.10b part 2: DXIL through Apple's converter (2026-12-14)

Before: patches 0001–0004 (airconv DXIL, SM 6.1), built into
`build/wp76/prefix-710d`. After: 0001–0005 (Apple's converter 4.0.4, SM 6.6).
Full tables are in `docs/spikes/WP7.6-d3d12-metal4.md` §10. New reports:
`docs/bench/2026-12-14-{host,guest}-dxmt-wp710b-msc.json`.

Frames are `0xdaec8345` in every run, and the guest device reports SM 6.6.

Host (8 interleaved runs each):
- the DXIL batch is 7% faster;
- DXIL PSO creation is slower (+24% repeat and variant, +46% first),
  because the converter runs on every PSO and there is no cache yet (WP7.10e);
- DXBC is unchanged.

Guest:
- DXIL is the same within noise;
- the DXBC batch reads +15% with a 19% spread, which is noise from another
  VM running alongside: the DXBC code paths are untouched.

## The app's stack: vkd3d-proton → DXMT umbrella (2026-12-14)

The same bench on `build/prefix`, before and after `build-deps.sh --force dxmt
virgl`, using the app's defaults. The guest "before" adds `--capset-caps 0xf7
--vkd3d-shader-model 6_6` so vkd3d-proton gets DXIL. Frames are `0xdaec8345`
in every run. Full tables: `docs/spikes/WP7.6-d3d12-metal4.md` §11. Reports:
`docs/bench/2026-12-14-{host,guest}-app-stack-dxmt.json`.

Host:
- recording is 3–4× cheaper;
- the DXIL batch is 19% faster and device creation 87% faster;
- the DXBC batch is +11% and the frame interval +10% (Metal 4's per-draw
  cost, WP7.10e);
- PSO creation is slower (no pipeline cache yet, WP7.10e).

Guest:
- device creation is 9× faster;
- the DXIL batch is 13% faster;
- the DXBC batch is +17% within a 194% spread (another VM ran alongside).

## WP7.10e: pipeline cache (2026-12-14)

Before: the app's stack (`build/prefix`, patches 0001–0005). After: + 0006
(an in-memory pipeline cache). Host 6 interleaved pairs, guest 3. Full
tables: `docs/spikes/WP7.6-d3d12-metal4.md` §12. Reports:
`docs/bench/2026-12-14-{host,guest}-dxmt-wp710e.json`.

Host:
- `pso_create_repeat` −99% (0.39/0.54 → 0.004/0.006 ms);
- `pso_create_variant` −91/−94%;
- everything else unchanged.

Guest: PSO numbers are unchanged, because guest PSO creation is deferred
(the caveat above).

The cache lives for the renderer process, and the bench starts a fresh one
each run, so `pso_create_first` stays cold.
