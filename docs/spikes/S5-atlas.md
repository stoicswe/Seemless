# S5 — Atlas feasibility (WGC per-window capture)

Date: 2026-12-13. VM "Windows 11" (`build/p2/root`), built by the app's
first-run flow: Windows 11 26H2 ARM64 with UTM's `viogpu3d` v0.6 (D3D11
FL 11_0 on "Red Hat VirtIO GPU 3D controller", 1af4:1050). QEMU started with
`vm run --export-display` (`virtio-ramfb-gl,…,max_outputs=2`). Code:
`spikes/S5-atlas/` (throwaway Rust, `windows` 0.62.2). Settles D5 in 01.

## Result

| Question | Answer |
|----------|--------|
| WGC works on the Triton/viogpu3d driver | **Yes.** `GraphicsCaptureSession::IsSupported` = true; free-threaded frame pools on our own D3D11 device; frames arrive for windows that are fully covered on the guest desktop |
| A second scanout works end to end | **No, not with the pinned driver.** `viogpu3d` is single-head: `common/helper.h` has `MAX_CHILDREN 1` / `MAX_VIEWS 1`, and `VioGpuVidPN::GetDisplayInfo()` walks every scanout and applies the **last enabled** one's size to its only output. Windows sees one monitor (`SetDisplayConfig(EXTEND)` → 31, `ERROR_GEN_FAILURE`). Enabling head 1 from the host (`display size --scanout 1 …`) resized **scanout 0** (1280×720 → 1920×1080), and from then on head 0 requests were ignored (head 1 stays enabled until the VM restarts: the QEMU patch refuses sizes below 320×200, so there is no "disable"). Multi-head needs a KMD change (our own driver builds, WP4.6) |
| The atlas without a second scanout | **Works.** The atlas is a full-screen, **topmost, click-through overlay on scanout 0** (`WS_POPUP`, `WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT | WS_EX_NOACTIVATE | WS_EX_TOOLWINDOW`, alpha 255). The windows it captures sit under it on the desktop; WGC still delivers their frames. `WindowFromPoint` over every captured window's title returned that window (or another app window), never the overlay, so guest input passes through |
| Acceptance screenshot | `seemlessctl screenshot` of **scanout 0** (not 1, see above) at 1920×1080 shows test windows A and B, Notepad and File Explorer each complete in its own atlas slot, although on the desktop B and Notepad cover A and Explorer overlaps both. B's counter kept advancing (live). Also at 3840×2160. Files: `build/s5/S5-scanout0-atlas.png`, `build/s5/4k-atlas-60.png` (not committed) |
| Alpha | **Not through the scanout.** WGC frames carry per-pixel alpha (rounded-corner pixels of B/Explorer: alpha 9, 11 at the top-left, 31 at the bottom-right; inside 255). DWM composes the overlay opaquely (`DXGI_ALPHA_MODE_IGNORE` is the only mode for an HWND swapchain): a magenta strip with alpha 0→255 arrived as solid magenta. The Mac clips its own 16 pt corners (docs/05), larger than Windows' 8 px, so normal windows lose nothing. Non-rectangular/layered windows would need alpha sent separately (e.g. an alpha plane in the atlas): not built |
| Border / consent | `GraphicsCaptureAccess::RequestAccessAsync(Borderless)` → `Allowed` (4) with no prompt; `SetIsBorderRequired(false)` succeeds and reads back false; no yellow border in any scanout-0 screenshot; `SetIsCursorCaptureEnabled(false)` succeeds. Tested from an unpackaged exe in the logged-on user's session (started by the SLRUN launcher), not from a process spawned by the LocalSystem service: the real agent's session process is spawned into the user session the same way (WP4.2), but that exact path is unverified |
| Maximum scanout size | The guest switches to any size the host asks for up to **8192×8192** (also 7680×4320, 5120×2880, 3840×2160; `display info` confirmed each). Windows' own mode list tops out at 5120×2160 but custom sizes are accepted. Limits above that: the QEMU patch's `SL_MAX_SIZE` 16384, D3D11 FL 11_0 textures 16384. The atlas was run at 1920×1080 and 3840×2160; 8192×8192 was only mode-switched, not rendered with the display awake |
| Per-window copy cost (GPU timestamps, not `seemlessctl bench`, which does not exist yet) | WGC frame → per-window texture, `CopySubresourceRegion`: 0.20 Mpx 0.35–0.40 ms median, 0.27 Mpx 0.47–0.53 ms, 0.30 Mpx (Explorer) 0.46 ms, 0.77 Mpx 0.39–0.43 ms (p90 0.67–0.71). About **0.4 ms per copy, nearly independent of size** up to 0.8 Mpx (fixed cost per copy on Triton). The first write into a swapchain back buffer each frame reads ~9–11 ms, the same for 0.2 Mpx, 0.77 Mpx or a full 1920×1080 `CopyResource` (9.6 ms): that is the wait for the buffer at 75 Hz, not copy work (`Present(1)` CPU median 13 ms = one 75 Hz frame) |
| Throughput | Flip model held 73–75 presents/s at 1920×1080 and 3840×2160 with three or four captured windows; CPU per copy submit 3–25 µs. B's 30 Hz GDI timer yielded ~21 frames/s (timer granularity), all copied. ~20 windows at 4K total area: not tried |

## What else was learned

- **Blt-model swapchains are unusable here.** `DXGI_SWAP_EFFECT_SEQUENTIAL`
  with one buffer (to keep the atlas in the back buffer) fell to ~25
  presents/s, B to 3.6 frames/s, with multi-second stalls. Use flip model.
- **Flip model keeps no atlas for you.** `FLIP_SEQUENTIAL` with two buffers,
  each window's newest frame kept in its own texture, and a changed window
  copied into the next two back buffers (one per buffer) works: no
  full-atlas copy per frame. `FLIP_DISCARD` + a separate atlas texture +
  `CopyResource` per present also works but costs a full copy.
- **The guest display sleeps.** After Windows' idle timeout (~10–15 min
  without input) scanout 0 is black and presents drop to ~8/s; a QMP mouse
  move wakes it. The agent must hold
  `SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED)` while Zen
  is on. The first 4K run was spoiled by this and is not counted.
- **First frames can be fully transparent.** Several captures' first frame
  was all zeros (alpha 0 everywhere); a window that doesn't repaint then
  sends nothing more (a restored Notepad stayed black in the atlas for the
  whole run). The capture crate must treat an all-transparent frame as "not
  ready" and keep the tier-2 picture or force a repaint (e.g. recreate the
  session, or `RedrawWindow`) until a real frame arrives.
- **The software cursor is drawn over the overlay** (viogpu3d v0.6 has no
  hardware cursor), so it appears inside atlas slots. Zen already blanks
  the guest cursors (docs/05 "Pointer"); the atlas needs that too.
- A resize changes the WGC content size first; `Recreate` the pool with the
  new size and re-place the window in the atlas. Copying a larger frame
  into an old slot that no longer fits is silently dropped by D3D11.
- **With the overlay up there is no tier 2** for windows under it: the crop
  of scanout 0 is the atlas. Tier-2 fallback means hiding the overlay (the
  desktop handover, or a window WGC can't capture).
- QEMU logs `virtio_gpu_virgl_process_cmd: ctrl 0x106, error 0x1200`
  around the 8192×8192 switch (RESOURCE_ATTACH_BACKING); the guest kept
  running. Not investigated.

## Decision

**Go for tier 1, on scanout 0 instead of scanout 1** (D5 revised). The
atlas is a click-through topmost overlay window covering the guest desktop,
sized to the guest display; the guest display is sized to the atlas
need (the Mac's usable area today, `ZenGeometry.guestDisplaySize`, larger
when windows don't fit). Scanout 1 stays reserved for a future multi-head
driver (WP4.6). Per-window alpha is dropped for now (Mac-side corner clip).

Consequences for WP5.4 (docs/05 updated):

- The atlas size equals the guest display size, so the allocator must fit
  every captured window in it, or the agent asks for a bigger display; a
  window that doesn't fit falls back to tier 2 only if the overlay is down,
  so the agent should grow the display instead.
- Present with flip-sequential and per-buffer dirty copies; hold the display
  on; treat all-transparent frames as not ready.
- No host work for a second scanout: the host keeps reading scanout 0, and
  the per-window source rectangle becomes the atlas slot instead of the
  window's desktop rectangle.

## Reproduce

```
spikes/S5-atlas/build.sh                         # cargo-xwin, owner's cache
# FAT32 disk labelled S5OUT for the log (hdiutil create … -fs "MS-DOS FAT32" -volname S5OUT)
seemlessctl vm run --root build/p2/root --name "Windows 11" --export-display --usb build/s5/s5out.img
seemlessctl display size --root build/p2/root --name "Windows 11" --scanout 1 --width 1920 --height 1080
#   (with this driver head 1's size drives the single output; see above)
seemlessctl vm open --root build/p2/root --name "Windows 11" spikes/S5-atlas/out/s5atlas.exe
seemlessctl screenshot --root build/p2/root --name "Windows 11" --out atlas.png
```

The log is `S5OUT:\s5<tag>.txt` (`S5TAG=v5 build.sh`) and window A. macOS
here can't mount FAT from the sandbox; a 40-line Python FAT32 reader read
the image (the host sees Windows' writes late, often only after the run).
