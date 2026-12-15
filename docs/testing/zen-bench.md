# Zen bench (`seemlessctl bench zen`)

Measures what Zen costs on the Mac: per display frame and per window, with
1, 2 and 4+ guest windows open. Reports use the same `seemless.bench/1`
JSON as `bench d3d12` (docs/testing/d3d12-bench.md). `bench compare` and
`bench show` read them. Baselines are in `docs/bench/*-zen-*.json`.

## Run it

```bash
guest/tools/zenbench/build.sh            # build/bench/guest/zenbench.exe (LLVM-MinGW)
scripts/build-app.sh                     # build/app/Seemless.app (the app under test)
kit/.build/debug/seemlessctl vm run --root build/p2/root --name "Windows 11" --export-display   # or the app
kit/.build/debug/seemlessctl bench zen --root build/p2/root --name "Windows 11" --out before.json
# change something, rebuild the app, run it again
kit/.build/debug/seemlessctl bench zen --root build/p2/root --name "Windows 11" --out after.json
kit/.build/debug/seemlessctl bench compare before.json after.json
```

Before you run it:

- Quit Seemless. The bench starts its own instance of the app, and it needs
  the agent channel.
- Have someone signed in to the VM's desktop, with the agent answering.
- Use `--app <Seemless.app>` to test a copy of the app. For example, keep a
  build without your change in `build/bench/apps/`.

The bench uses the VM's own Zen settings: per-app hosts and the atlas
(`seemlessctl zen`). The report records them.

## What it does

The bench starts the app once, with `--root <root> --open zen:<vm>
--zen-bench-out <dir>`, and runs every scenario in that one Zen session.
Each scenario is `N` or `N:L` (default list `1,2,4,4:1`), meaning N windows,
of which L are live. The steps for one scenario:

1. Copy `zenbench.exe` to `zenbench-N-L-<lifetime>.exe` and run it in the
   guest with `vm open`. `vm open` passes no arguments, so the program
   reads its settings from its own file name. It opens N overlapping
   640×400 windows titled "ZenBench 1…N". The first L windows repaint
   every 16 ms with a counter and a moving bar; the other windows paint
   once and stay still. The program quits by itself when its lifetime
   ends.
2. Wait until Zen's samples show N windows for 2 s.
3. Zen records as it draws. Each Zen process (the app, and each per-app
   host, which gets the folder through its launch JSON) appends one
   `ZenBenchSample` line per display frame to `<dir>/zen-<pid>.jsonl`.
   Each line holds:
   - main-thread time;
   - GPU time of the frame's command buffers;
   - latency from the frame's arrival to the last command buffer done;
   - visible windows;
   - windows drawn.
4. Wait out the warm-up (5 s). Then take a
   `ps -axo cputime` snapshot, measure (20 s), and take another snapshot.
   Seemless CPU is the app plus the hosts whose launch JSON names the app
   as `parentPID`. WindowServer CPU comes from `ps` as well, because
   `proc_pid_rusage` can't read it without root.
5. Wait out the program's lifetime (it quits by itself), then wait until
   Zen shows no window for 5 s. The app quits after the last scenario.

Metrics, per scenario (`w4`, `w4l1`, …):

| id | unit | |
|----|------|-|
| `frame_cpu` | ms | Zen main-thread time per display frame |
| `frame_gpu` | ms | GPU time per frame that drew something |
| `window_gpu` | ms | GPU time per window drawn |
| `latency` | ms | frame arrival → last command buffer done |
| `presents_rate` | /s | Mac windows presented per second (all windows) |
| `frames_rate` | /s | display frames handled per second |
| `seemless_cpu` | % | Seemless processes, % of one core |
| `cpu_per_window` | % | the same, per open window |
| `windowserver_cpu` | % | WindowServer, % of one core |

`bench compare` compares p50 values, or the mean where only one value
exists. The threshold is 5%. Rates and per-window figures depend on what
the guest draws. Compare runs of the same scenarios, on the same VM, with
the same display size.

## Drawing only changed windows (2026-12-14)

Before this change, every visible Zen window redrew and presented on every
display frame, even when only one guest window was animating.

Now `ZenSession.drawAll` sorts each window into one of three cases:

- **draw**: the crop or size changed, or nothing has been shown yet. The
  window draws at once.
- **check**: same crop as last time. A compute pass (`ZenRenderer.compare`)
  compares the window's crop of the new frame with a private copy of what
  the window last presented (`ZenCropView.shown`, refreshed by a blit in
  every draw). Only the windows that differ draw, in a second command
  buffer once the check is back.
- **nothing**: same frame and same crop.

This works the same for tier 1 atlas slots and tier 2 crops, so no QEMU or
agent change was needed. QEMU's flush rectangle is not passed through
(`patches/qemu/0001`, `sl_gl_flush`).

A changed window pays one GPU round trip before it draws. `latency`
measures that cost.

## Results (2026-12-14, 'Windows 11', agent 0.0.13 gnullvm, per-app hosts on, atlas on)

Setup: Mac15,3 on battery, guest display 1280×720, 20 s measured after a
5 s warm-up. "before" is the app without the change (every window drawn on
every frame), "after" is with it. The app builds are kept in
`build/bench/apps/`.

**Full runs** (`docs/bench/2026-12-14-zen-before.json`, `…-zen-after.json`;
`bench compare` exits 1, see below):

| scenario | presents/s | Seemless CPU | WindowServer CPU |
|---|---|---|---|
| w1 (1 live) | 64 → 30 | 8.2 → 8.8 % | 37 → 55 % |
| w2 (2 live) | 129 → 56 | 10.0 → 12.5 % | 35 → 60 % |
| w4 (4 live) | 292 → 114 | 14.8 → 12.9 % | 44 → 46 % |
| w4l1 (4, 1 live) | 228 → 24 | 12.8 → 8.4 % | 59 → 51 % |

A "live" zenbench window changes about 30 times a second, not 60. Its
16 ms `SetTimer` rounds to the 15.6 ms timer tick, so it repaints every
31 ms, while DWM sends display frames at about 64 Hz. So even w1 presents
half as often after the change.

**Interleaved repeats.** The WindowServer increases in w1 and w2 above
needed checking. Repeats ran on two fresh boots, B A B and A B A, with
scenarios w1 and w4l1. The JSON is in `docs/bench/2026-12-14-zen-repeats/`.
The table shows the mean of three p50 values:

| | w1 before → after | w4l1 before → after |
|---|---|---|
| presents/s | 60.2 → 24.0 (−60 %) | 210 → 24.0 (−89 %) |
| Seemless CPU | 6.6 → 6.5 % | 9.1 → 6.9 % (−24 %) |
| WindowServer CPU | 42 → 38 % (runs 36, 37, 54 → 34, 48, 32) | 46 → 43 % (49, 45, 44 → 35, 56, 38) |
| frame main-thread p50 | 2.5, 16.5, 0.5 → 0.13 ms | 4.5, 0.4, 4.6 → 0.17 ms |
| latency p50 | 3.4, 17.1, 2.8 → 1.0 ms | 15.8, 1.2, 14.8 → 1.2 ms |

- **WindowServer** is noisy, with one high run in each build, and its idle
  floor is 22–32 %. Four 20 s readings with no Zen running took 4.4–6.5 s.
  The w1/w2 increases in the full runs are noise: in the repeats its mean
  went down in both scenarios. Don't trust a single run's WindowServer
  number.
- **Frame time and latency** come in two groups, 0–4 ms and 14–22 ms. The
  second group is `nextDrawable` waiting about one refresh interval because
  the layer's drawables are all in use. That happened when every window
  presented on every frame. After the change, the main-thread time per
  frame is 0.13–0.2 ms and the latency about 1 ms in every run.
- **GPU per draw** goes up: the check pass's GPU time is spread over fewer
  draws. GPU per frame falls with more windows (w4l1 0.24 → 0.13 ms).
  `bench compare` flags `window_gpu`/`frame_gpu` "worse" for that reason,
  and flags latency where the before run happened to land in the fast
  group.

## The agent hang this bench ran into

With `build/prefix` QEMU without `patches/qemu/0003`, the agent answered no
Hello after about three windows.v1 clients had come and gone. On a fresh
boot, 15 Hello-only clients all worked, but the 4th `agent windows` got no
answer. This is the virtio-serial bug in docs/STATUS "`tools update` hang
fixed": a client that closes while the agent is writing its window
snapshot leaves the write stuck. So the bench is built to have one
windows.v1 client per run, the app's Zen session:
- the agent version comes from a Hello-only connection;
- programs start over QMP USB;
- window counts come from Zen's samples.

Boot the VM fresh before each run until QEMU is rebuilt with 0003. A
window can also drop out of Zen's count for a moment (occlusion), so the
bench waits out each program's lifetime before the next scenario.
