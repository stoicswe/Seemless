//! The atlas thread (Windows only): WGC captures, the D3D11 device and the
//! overlay window with its flip-sequential swapchain (spike S5).
//!
//! One thread owns everything. While shown it loops: drain each window's
//! newest WGC frame into the window's own texture, copy changed windows
//! into the current back buffer (each change goes into both buffers, one
//! per present, so no full-atlas copy is needed), present with vsync, and
//! report the layout when it changed. While hidden it only waits for
//! commands; the overlay is hidden, captures are closed and the display may
//! sleep again.

use std::collections::{BTreeMap, HashMap};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant};

use windows::Graphics::Capture::{
    Direct3D11CaptureFrame, Direct3D11CaptureFramePool, GraphicsCaptureAccess, GraphicsCaptureAccessKind, GraphicsCaptureItem,
    GraphicsCaptureSession,
};
use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
use windows::Graphics::DirectX::DirectXPixelFormat;
use windows::Graphics::SizeInt32;
use windows::Win32::Foundation::{COLORREF, HMODULE, HWND, LPARAM, LRESULT, RECT, WPARAM};
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_HARDWARE;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::{DXGI_ALPHA_MODE_IGNORE, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SAMPLE_DESC};
use windows::Win32::Graphics::Dxgi::{
    CreateDXGIFactory2, DXGI_CREATE_FACTORY_FLAGS, DXGI_PRESENT, DXGI_SCALING_NONE, DXGI_SWAP_CHAIN_DESC1, DXGI_SWAP_CHAIN_FLAG,
    DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL, DXGI_USAGE_RENDER_TARGET_OUTPUT, IDXGIDevice, IDXGIFactory2, IDXGISwapChain1,
};
use windows::Win32::Graphics::Gdi::{
    BI_RGB, BITMAPINFO, BITMAPINFOHEADER, CreateCompatibleDC, CreateDIBSection, DIB_RGB_COLORS, DeleteDC, DeleteObject, GetDC,
    RDW_ALLCHILDREN, RDW_ERASE, RDW_FRAME, RDW_INVALIDATE, RedrawWindow, ReleaseDC, SelectObject,
};
use windows::Win32::Storage::Xps::{PRINT_WINDOW_FLAGS, PrintWindow};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Power::{ES_CONTINUOUS, ES_DISPLAY_REQUIRED, ES_SYSTEM_REQUIRED, SetThreadExecutionState};
use windows::Win32::System::WinRT::Direct3D11::{CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess};
use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
use windows::Win32::System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize};
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::{Interface, PCWSTR, Result, factory, w};

use crate::layout::Layout;
use crate::model::{GDI_INTERVAL, GDI_MAX_SIDE, Nudge, Readiness, Reporter, all_transparent, make_opaque};
use crate::{Command, Event, Target};

/// The session agent's handle on the atlas thread.
pub struct Handle {
    tx: Sender<Command>,
}

impl Handle {
    pub fn send(&self, c: Command) {
        let _ = self.tx.send(c);
    }
}

/// Starts the atlas thread. Events come back through `tx`, wrapped by `wrap`.
pub fn spawn<T: Send + 'static>(tx: Sender<T>, wrap: fn(Event) -> T) -> std::io::Result<Handle> {
    let (ctx, crx) = mpsc::channel();
    std::thread::Builder::new().name("atlas".into()).spawn(move || {
        let out = move |e: Event| {
            let _ = tx.send(wrap(e));
        };
        Atlas::new(out).run(crx);
    })?;
    Ok(Handle { tx: ctx })
}

/// Wait between loop turns while nothing is presented (a present waits for
/// vsync by itself).
const IDLE: Duration = Duration::from_millis(8);
/// After a failure the atlas is torn down and tried again this much later.
const RETRY: Duration = Duration::from_secs(2);
/// Sample size for the "all transparent" check: three 8×8 blocks.
const PROBE: u32 = 8;
/// `PrintWindow`'s flag for windows drawn by DirectComposition or DWM.
const PW_RENDERFULLCONTENT: u32 = 2;

struct Gpu {
    device: ID3D11Device,
    ctx: ID3D11DeviceContext,
    winrt: IDirect3DDevice,
    interop: IGraphicsCaptureItemInterop,
    hwnd: HWND,
    swap: IDXGISwapChain1,
    size: (u32, u32),
    probe: ID3D11Texture2D,
    /// Back buffers that still need a clear (after creation or a resize).
    clears: u32,
}

/// A window's WGC capture.
struct Wgc {
    pool: Direct3D11CaptureFramePool,
    session: GraphicsCaptureSession,
    /// The pool's frame size.
    size: SizeInt32,
}

impl Drop for Wgc {
    fn drop(&mut self) {
        let _ = self.session.Close();
        let _ = self.pool.Close();
    }
}

struct Cap {
    hwnd: HWND,
    /// None: drawn with `PrintWindow` (WGC refused it, or its frames stay
    /// transparent), next at `gdi_next`.
    wgc: Option<Wgc>,
    gdi_next: Instant,
    /// The newest frame's content, copied out of the pool.
    latest: Option<ID3D11Texture2D>,
    content: (u32, u32),
    /// Back buffers that do not have `latest` in this window's slot yet.
    pending: u32,
    /// The slot and content size both buffers hold this window at (maybe
    /// an older frame of it): it is reported while that matches, so a
    /// window that repaints all the time stays listed.
    in_both: Option<(crate::layout::Slot, (u32, u32))>,
    ready: Readiness,
}

impl Cap {
    fn gdi(hwnd: u64, now: Instant) -> Self {
        Cap {
            hwnd: HWND(hwnd as usize as *mut _),
            wgc: None,
            gdi_next: now,
            latest: None,
            content: (0, 0),
            pending: 0,
            in_both: None,
            ready: Readiness::new(now),
        }
    }
}

struct Atlas<F: Fn(Event)> {
    out: F,
    gpu: Option<Gpu>,
    caps: HashMap<u64, Cap>,
    /// Windows WGC refused; asked again with backoff while they stay listed.
    refused: HashMap<u64, crate::model::Refused>,
    /// Scratch pixels for `PrintWindow`-drawn windows.
    gdi_buf: Vec<u8>,
    targets: Vec<Target>,
    shown: bool,
    /// The overlay window is visible (after the first present).
    visible: bool,
    layout: Layout,
    reporter: Reporter,
    retry_at: Option<Instant>,
}

fn log<F: Fn(Event)>(out: &F, line: String) {
    out(Event::Log(format!("atlas: {line}")));
}

impl<F: Fn(Event)> Atlas<F> {
    fn new(out: F) -> Self {
        Self {
            out,
            gpu: None,
            caps: HashMap::new(),
            refused: HashMap::new(),
            gdi_buf: Vec::new(),
            targets: Vec::new(),
            shown: false,
            visible: false,
            layout: Layout::default(),
            reporter: Reporter::default(),
            retry_at: None,
        }
    }

    fn run(mut self, rx: Receiver<Command>) {
        unsafe {
            // The session agent's main thread has no COM; MTA here.
            let _ = RoInitialize(RO_INIT_MULTITHREADED);
        }
        match GraphicsCaptureAccess::RequestAccessAsync(GraphicsCaptureAccessKind::Borderless).and_then(|op| op.join()) {
            Ok(s) => log(&self.out, format!("borderless capture access: {s:?}")),
            Err(e) => log(&self.out, format!("borderless capture access not granted ({e}); WGC may draw a border")),
        }
        loop {
            pump();
            let wait = if self.shown && self.gpu.is_some() { Duration::ZERO } else { IDLE * 4 };
            match if wait.is_zero() { rx.try_recv().map_err(|e| match e {
                mpsc::TryRecvError::Empty => RecvTimeoutError::Timeout,
                mpsc::TryRecvError::Disconnected => RecvTimeoutError::Disconnected,
            }) } else { rx.recv_timeout(wait) } {
                Ok(c) => {
                    self.command(c);
                    continue;
                }
                Err(RecvTimeoutError::Disconnected) => {
                    self.hide();
                    return;
                }
                Err(RecvTimeoutError::Timeout) => {}
            }
            if !self.shown {
                continue;
            }
            if self.gpu.is_none() {
                if self.retry_at.is_some_and(|t| Instant::now() < t) {
                    std::thread::sleep(IDLE);
                    continue;
                }
                match self.start() {
                    Ok(g) => self.gpu = Some(g),
                    Err(e) => {
                        log(&self.out, format!("cannot start ({e}); trying again in {} s", RETRY.as_secs()));
                        self.retry_at = Some(Instant::now() + RETRY);
                        continue;
                    }
                }
            }
            match self.step() {
                Ok(true) => {}
                Ok(false) => std::thread::sleep(IDLE),
                Err(e) => {
                    log(&self.out, format!("failed ({e}); starting again in {} s", RETRY.as_secs()));
                    self.teardown();
                    self.retry_at = Some(Instant::now() + RETRY);
                }
            }
        }
    }

    fn command(&mut self, c: Command) {
        match c {
            Command::Show(t) => {
                self.targets = t;
                if !self.shown {
                    self.shown = true;
                    self.retry_at = None;
                    unsafe {
                        // Keep the guest display on: asleep, the scanout is black (S5).
                        SetThreadExecutionState(ES_CONTINUOUS | ES_DISPLAY_REQUIRED | ES_SYSTEM_REQUIRED);
                    }
                    log(&self.out, format!("shown, {} window(s)", self.targets.len()));
                }
                self.raise();
            }
            Command::Targets(t) => {
                self.targets = t;
                self.raise();
            }
            Command::Hide => self.hide(),
            Command::Resend => self.reporter.reset(),
        }
    }

    /// Keep the overlay above windows that became topmost after it (menus).
    fn raise(&self) {
        if let Some(g) = &self.gpu
            && self.visible
        {
            unsafe {
                let _ = SetWindowPos(g.hwnd, Some(HWND_TOPMOST), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE);
            }
        }
    }

    fn hide(&mut self) {
        if !self.shown {
            return;
        }
        self.shown = false;
        // Tell the host first: frames after this may show the desktop.
        if let Some(f) = self.reporter.after_present(false, &self.layout, &BTreeMap::new()) {
            (self.out)(Event::Frame(f));
        }
        self.teardown();
        unsafe {
            SetThreadExecutionState(ES_CONTINUOUS);
        }
        log(&self.out, "hidden".into());
    }

    /// Drops captures and the GPU objects and hides the overlay; the
    /// window itself is destroyed with them.
    fn teardown(&mut self) {
        self.caps.clear();
        self.refused.clear();
        if let Some(g) = self.gpu.take() {
            unsafe {
                let _ = DestroyWindow(g.hwnd);
            }
        }
        self.visible = false;
        if !self.shown {
            return;
        }
        // Still wanted (a failure): tell the host the overlay is down.
        if let Some(f) = self.reporter.after_present(false, &self.layout, &BTreeMap::new()) {
            (self.out)(Event::Frame(f));
        }
    }

    fn start(&mut self) -> Result<Gpu> {
        let mut device = None;
        let mut ctx = None;
        unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                None,
                Some(&mut ctx),
            )?;
        }
        let device: ID3D11Device = device.expect("D3D11CreateDevice returned a device");
        let ctx = ctx.expect("D3D11CreateDevice returned a context");
        let dxgi: IDXGIDevice = device.cast()?;
        let winrt: IDirect3DDevice = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi)? }.cast()?;
        let interop = factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()?;
        let size = screen();
        let hwnd = overlay_window(size)?;
        let f: IDXGIFactory2 = unsafe { CreateDXGIFactory2(DXGI_CREATE_FACTORY_FLAGS(0))? };
        let desc = DXGI_SWAP_CHAIN_DESC1 {
            Width: size.0,
            Height: size.1,
            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            BufferUsage: DXGI_USAGE_RENDER_TARGET_OUTPUT,
            BufferCount: 2,
            Scaling: DXGI_SCALING_NONE,
            SwapEffect: DXGI_SWAP_EFFECT_FLIP_SEQUENTIAL,
            AlphaMode: DXGI_ALPHA_MODE_IGNORE,
            Flags: 0,
            ..Default::default()
        };
        let swap = match unsafe { f.CreateSwapChainForHwnd(&device, hwnd, &desc, None, None) } {
            Ok(s) => s,
            Err(e) => {
                unsafe {
                    let _ = DestroyWindow(hwnd);
                }
                return Err(e);
            }
        };
        let pd = D3D11_TEXTURE2D_DESC {
            Width: PROBE * 3,
            Height: PROBE,
            MipLevels: 1,
            ArraySize: 1,
            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_STAGING,
            BindFlags: 0,
            CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
            MiscFlags: 0,
        };
        let mut probe = None;
        unsafe { device.CreateTexture2D(&pd, None, Some(&mut probe))? };
        self.layout = Layout::new(size.0, size.1);
        log(&self.out, format!("overlay {}x{}, flip sequential, 2 buffers", size.0, size.1));
        Ok(Gpu { device, ctx, winrt, interop, hwnd, swap, size, probe: probe.expect("staging texture"), clears: 2 })
    }

    /// One turn while shown. `Ok(true)`: it presented.
    fn step(&mut self) -> Result<bool> {
        let now = Instant::now();
        let g = self.gpu.as_mut().expect("started");
        // The guest display changed size: the overlay follows it.
        let size = screen();
        if size != g.size {
            unsafe {
                g.swap.ResizeBuffers(2, size.0, size.1, DXGI_FORMAT_B8G8R8A8_UNORM, DXGI_SWAP_CHAIN_FLAG(0))?;
                let _ = SetWindowPos(g.hwnd, Some(HWND_TOPMOST), 0, 0, size.0 as i32, size.1 as i32, SWP_NOACTIVATE);
            }
            g.size = size;
            g.clears = 2;
            self.layout.resize(size.0, size.1);
            for c in self.caps.values_mut() {
                c.pending = 2;
            }
            log(&self.out, format!("overlay resized to {}x{}", size.0, size.1));
        }

        // Captures follow the target list.
        self.caps.retain(|id, _| self.targets.iter().any(|t| t.id == *id));
        self.refused.retain(|id, r| self.targets.iter().any(|t| t.id == *id && t.hwnd == r.hwnd));
        for t in &self.targets {
            if self.caps.get(&t.id).is_some_and(|c| c.hwnd.0 as usize as u64 != t.hwnd) {
                self.caps.remove(&t.id);
            }
            if self.caps.contains_key(&t.id) || self.refused.get(&t.id).is_some_and(|r| !r.due(now)) {
                continue;
            }
            if self.refused.get(&t.id).is_some_and(|r| r.give_up()) {
                self.refused.remove(&t.id);
                log(&self.out, format!("window {}: WGC keeps refusing it; drawing it with PrintWindow", t.id));
                self.caps.insert(t.id, Cap::gdi(t.hwnd, now));
                continue;
            }
            match start_capture(g, t.hwnd, now) {
                Ok(c) => {
                    if let Some(r) = self.refused.remove(&t.id) {
                        log(&self.out, format!("window {} captured (try {})", t.id, r.tries() + 1));
                    }
                    self.caps.insert(t.id, c);
                }
                Err(e) => match self.refused.get_mut(&t.id) {
                    // Quiet: said once.
                    Some(r) => r.again(now),
                    None => {
                        log(&self.out, format!("window {} not captured yet: {e}; trying again", t.id));
                        self.refused.insert(t.id, crate::model::Refused::new(t.hwnd, now));
                    }
                },
            }
        }

        // Newest frame of each window into its own texture.
        let mut restart = Vec::new();
        for (id, c) in self.caps.iter_mut() {
            let Some(wgc) = c.wgc.as_mut() else {
                if now >= c.gdi_next {
                    c.gdi_next = now + GDI_INTERVAL;
                    if let Some((w, h)) = print_window(c.hwnd, &mut self.gdi_buf) {
                        if c.latest.is_none() || c.content != (w, h) {
                            c.latest = Some(texture(&g.device, w, h)?);
                            c.content = (w, h);
                        }
                        let latest = c.latest.as_ref().expect("just made");
                        unsafe { g.ctx.UpdateSubresource(latest, 0, None, self.gdi_buf.as_ptr() as *const _, w * 4, 0) };
                        c.ready.frame(false);
                        c.pending = 2;
                    }
                }
                continue;
            };
            if c.ready.stuck(now) {
                log(&self.out, format!("window {id}: WGC frames stay transparent; drawing it with PrintWindow"));
                c.wgc = None;
                c.gdi_next = now;
                continue;
            }
            let mut newest: Option<Direct3D11CaptureFrame> = None;
            while let Ok(f) = wgc.pool.TryGetNextFrame() {
                newest = Some(f);
            }
            if let Some(f) = newest {
                let cs = f.ContentSize()?;
                if cs.Width <= 0 || cs.Height <= 0 {
                    continue;
                }
                if cs.Width != wgc.size.Width || cs.Height != wgc.size.Height {
                    // Resized: the pool follows, the next frame is the new size.
                    wgc.size = cs;
                    wgc.pool.Recreate(&g.winrt, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, cs)?;
                    continue;
                }
                let (w, h) = (cs.Width as u32, cs.Height as u32);
                let tex = frame_texture(&f)?;
                if c.latest.is_none() || c.content != (w, h) {
                    c.latest = Some(texture(&g.device, w, h)?);
                    c.content = (w, h);
                }
                let latest = c.latest.as_ref().expect("just made");
                let bx = D3D11_BOX { left: 0, top: 0, front: 0, right: w, bottom: h, back: 1 };
                unsafe { g.ctx.CopySubresourceRegion(latest, 0, 0, 0, 0, &tex, 0, Some(&bx)) };
                if !c.ready.ready() {
                    c.ready.frame(transparent(g, latest, w, h));
                }
                if c.ready.ready() {
                    c.pending = 2;
                }
            }
            match c.ready.nudge(now) {
                Some(Nudge::Repaint) => unsafe {
                    let _ = RedrawWindow(Some(c.hwnd), None, None, RDW_INVALIDATE | RDW_ERASE | RDW_FRAME | RDW_ALLCHILDREN);
                },
                Some(Nudge::Restart) => restart.push(*id),
                None => {}
            }
        }
        for id in restart {
            if let Some(old) = self.caps.remove(&id) {
                let ready = old.ready.clone();
                let hwnd = old.hwnd.0 as usize as u64;
                drop(old);
                if let Ok(mut c) = start_capture(g, hwnd, now) {
                    c.ready = ready;
                    self.caps.insert(id, c);
                }
            }
        }

        // Slots: every capture with a frame size, back to front.
        let before: HashMap<u64, _> = self.layout.slots().collect();
        let wants: Vec<(u64, u32, u32)> = self
            .targets
            .iter()
            .filter_map(|t| self.caps.get(&t.id).filter(|c| c.latest.is_some()).map(|c| (t.id, c.content.0, c.content.1)))
            .collect();
        self.layout.arrange(&wants);
        for (id, s) in self.layout.slots() {
            if before.get(&id) != Some(&s)
                && let Some(c) = self.caps.get_mut(&id)
                && c.ready.ready()
            {
                c.pending = 2;
            }
        }

        let dirty = g.clears > 0 || self.caps.values().any(|c| c.pending > 0 && c.ready.ready());
        if dirty && self.visible {
            // Withdraw windows this present moves or clears before it lands
            // (docs/05, per-app hosts item 3).
            let content = settled(&self.caps, &self.layout);
            if let Some(f) = self.reporter.before_present(&self.layout, &content, g.clears > 0) {
                (self.out)(Event::Frame(f));
            }
        }
        if dirty {
            unsafe {
                let bb: ID3D11Texture2D = g.swap.GetBuffer(0)?;
                if g.clears > 0 {
                    let mut rtv = None;
                    g.device.CreateRenderTargetView(&bb, None, Some(&mut rtv))?;
                    if let Some(rtv) = rtv {
                        g.ctx.ClearRenderTargetView(&rtv, &[0.0, 0.0, 0.0, 1.0]);
                    }
                    g.clears -= 1;
                }
                for (id, c) in self.caps.iter_mut() {
                    if c.pending == 0 || !c.ready.ready() {
                        continue;
                    }
                    let (Some(s), Some(lt)) = (self.layout.slot(*id), c.latest.as_ref()) else { continue };
                    if !s.fits(c.content.0, c.content.1) {
                        continue;
                    }
                    g.ctx.CopySubresourceRegion(&bb, 0, s.x, s.y, 0, lt, 0, None);
                    c.pending -= 1;
                    if c.pending == 0 {
                        c.in_both = Some((s, c.content));
                    }
                }
                g.swap.Present(1, DXGI_PRESENT(0)).ok()?;
            }
            if !self.visible {
                unsafe {
                    let _ = ShowWindow(g.hwnd, SW_SHOWNOACTIVATE);
                }
                self.visible = true;
                self.raise();
            }
        }

        // Windows whose pixels are in both buffers, at their current slot and size.
        let content = settled(&self.caps, &self.layout);
        if self.visible
            && let Some(f) = self.reporter.after_present(true, &self.layout, &content)
        {
            (self.out)(Event::Frame(f));
        }
        Ok(dirty)
    }
}

/// Ready windows whose pixels both buffers hold at their slot and size.
fn settled(caps: &HashMap<u64, Cap>, layout: &crate::layout::Layout) -> BTreeMap<u64, (u32, u32)> {
    let ready = caps.iter().filter(|(_, c)| c.ready.ready());
    let held = ready.clone().filter_map(|(id, c)| c.in_both.map(|h| (*id, h))).collect();
    let content = ready.map(|(id, c)| (*id, c.content)).collect();
    crate::model::settled(layout, &held, &content)
}

fn pump() {
    unsafe {
        let mut m = MSG::default();
        while PeekMessageW(&mut m, None, 0, 0, PM_REMOVE).as_bool() {
            let _ = TranslateMessage(&m);
            DispatchMessageW(&m);
        }
    }
}

/// The guest display (one monitor: viogpu3d has one output, S5).
fn screen() -> (u32, u32) {
    unsafe { (GetSystemMetrics(SM_CXSCREEN).max(1) as u32, GetSystemMetrics(SM_CYSCREEN).max(1) as u32) }
}

extern "system" fn overlay_proc(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    match msg {
        // Belt and braces next to WS_EX_TRANSPARENT: never take input.
        WM_NCHITTEST => LRESULT(HTTRANSPARENT as isize),
        WM_MOUSEACTIVATE => LRESULT(MA_NOACTIVATE as isize),
        _ => unsafe { DefWindowProcW(h, msg, wp, lp) },
    }
}

/// The click-through topmost overlay covering the guest display. It is the
/// agent's own window: the session agent leaves its own process's windows
/// out of the window list.
fn overlay_window(size: (u32, u32)) -> Result<HWND> {
    unsafe {
        let instance = GetModuleHandleW(None)?;
        let class = w!("SeemlessAtlas");
        let wc = WNDCLASSW { lpfnWndProc: Some(overlay_proc), hInstance: instance.into(), lpszClassName: class, ..Default::default() };
        RegisterClassW(&wc); // fails harmlessly when already registered
        let h = CreateWindowExW(
            WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT,
            class,
            PCWSTR::null(),
            WS_POPUP,
            0,
            0,
            size.0 as i32,
            size.1 as i32,
            None,
            None,
            Some(instance.into()),
            None,
        )?;
        SetLayeredWindowAttributes(h, COLORREF(0), 255, LWA_ALPHA)?;
        Ok(h)
    }
}

fn start_capture(g: &Gpu, hwnd: u64, now: Instant) -> Result<Cap> {
    let h = HWND(hwnd as usize as *mut _);
    let item: GraphicsCaptureItem = unsafe { g.interop.CreateForWindow(h)? };
    let size = item.Size()?;
    let size = SizeInt32 { Width: size.Width.max(1), Height: size.Height.max(1) };
    let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(&g.winrt, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, size)?;
    let session = pool.CreateCaptureSession(&item)?;
    let _ = session.SetIsCursorCaptureEnabled(false);
    let _ = session.SetIsBorderRequired(false);
    session.StartCapture()?;
    Ok(Cap {
        hwnd: h,
        wgc: Some(Wgc { pool, session, size }),
        gdi_next: now,
        latest: None,
        content: (0, 0),
        pending: 0,
        in_both: None,
        ready: Readiness::new(now),
    })
}

/// Draws a window with `PrintWindow(PW_RENDERFULLCONTENT)` into `buf`
/// (top-down BGRA, opaque): for windows WGC refuses or captures empty.
/// Its size is the window rectangle; None when Windows can't draw it.
fn print_window(hwnd: HWND, buf: &mut Vec<u8>) -> Option<(u32, u32)> {
    let mut r = RECT::default();
    unsafe { GetWindowRect(hwnd, &mut r).ok()? };
    let (w, h) = ((r.right - r.left).max(0) as u32, (r.bottom - r.top).max(0) as u32);
    if w == 0 || h == 0 || w > GDI_MAX_SIDE || h > GDI_MAX_SIDE {
        return None;
    }
    unsafe {
        let screen = GetDC(None);
        let dc = CreateCompatibleDC(Some(screen));
        let info = BITMAPINFO {
            bmiHeader: BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: w as i32,
                biHeight: -(h as i32),
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            },
            ..Default::default()
        };
        let mut bits: *mut std::ffi::c_void = std::ptr::null_mut();
        let drawn = match CreateDIBSection(Some(dc), &info, DIB_RGB_COLORS, &mut bits, None, 0) {
            Ok(bmp) if !bits.is_null() => {
                let old = SelectObject(dc, bmp.into());
                let ok = PrintWindow(hwnd, dc, PRINT_WINDOW_FLAGS(PW_RENDERFULLCONTENT)).as_bool();
                if ok {
                    let n = (w * h * 4) as usize;
                    buf.clear();
                    buf.extend_from_slice(std::slice::from_raw_parts(bits as *const u8, n));
                    make_opaque(buf);
                }
                SelectObject(dc, old);
                let _ = DeleteObject(bmp.into());
                ok
            }
            _ => false,
        };
        let _ = DeleteDC(dc);
        ReleaseDC(None, screen);
        drawn.then_some((w, h))
    }
}

fn frame_texture(frame: &Direct3D11CaptureFrame) -> Result<ID3D11Texture2D> {
    let access: IDirect3DDxgiInterfaceAccess = frame.Surface()?.cast()?;
    unsafe { access.GetInterface::<ID3D11Texture2D>() }
}

fn texture(device: &ID3D11Device, w: u32, h: u32) -> Result<ID3D11Texture2D> {
    let d = D3D11_TEXTURE2D_DESC {
        Width: w,
        Height: h,
        MipLevels: 1,
        ArraySize: 1,
        Format: DXGI_FORMAT_B8G8R8A8_UNORM,
        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
        Usage: D3D11_USAGE_DEFAULT,
        BindFlags: 0,
        CPUAccessFlags: 0,
        MiscFlags: 0,
    };
    let mut t = None;
    unsafe { device.CreateTexture2D(&d, None, Some(&mut t))? };
    Ok(t.expect("texture"))
}

/// Whether three 8×8 samples of a frame (centre and two diagonal points)
/// are all alpha 0. Reads back through a staging texture, so it stalls:
/// only used until a window is ready.
fn transparent(g: &Gpu, tex: &ID3D11Texture2D, w: u32, h: u32) -> bool {
    let bw = PROBE.min(w);
    let bh = PROBE.min(h);
    let points = [(w / 2, h / 2), (w / 4, h / 4), (w * 3 / 4, h * 3 / 4)];
    unsafe {
        for (i, (x, y)) in points.iter().enumerate() {
            let x = (*x).min(w - bw);
            let y = (*y).min(h - bh);
            let bx = D3D11_BOX { left: x, top: y, front: 0, right: x + bw, bottom: y + bh, back: 1 };
            g.ctx.CopySubresourceRegion(&g.probe, 0, i as u32 * PROBE, 0, 0, tex, 0, Some(&bx));
        }
        let mut m = D3D11_MAPPED_SUBRESOURCE::default();
        if g.ctx.Map(&g.probe, 0, D3D11_MAP_READ, 0, Some(&mut m)).is_err() {
            return false;
        }
        let mut px = Vec::with_capacity((PROBE * 3 * PROBE * 4) as usize);
        for row in 0..bh {
            let p = (m.pData as *const u8).add((row * m.RowPitch) as usize);
            for i in 0..3 {
                px.extend_from_slice(std::slice::from_raw_parts(p.add((i * PROBE * 4) as usize), (bw * 4) as usize));
            }
        }
        g.ctx.Unmap(&g.probe, 0);
        all_transparent(&px)
    }
}
