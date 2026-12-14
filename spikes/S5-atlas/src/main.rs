//! Spike S5: Windows.Graphics.Capture of overlapping windows into an atlas
//! swapchain on display 2 (docs/05 "Design: capture to an atlas").
//!
//! Run in the guest's interactive session: `s5atlas.exe [seconds]`.
//! It creates two overlapping test windows (A red with this log, B blue with
//! a live counter), starts Notepad over them, captures all three with WGC
//! into a persistent atlas texture, and presents it full screen on the first
//! non-primary monitor. The log goes to `S5OUT:\s5log.txt` (a FAT disk the
//! host attaches) and into window A.
#![cfg_attr(windows, windows_subsystem = "windows")]

#[cfg(not(windows))]
fn main() {
    eprintln!("s5atlas runs on Windows only");
}

#[cfg(windows)]
fn main() {
    win::run();
}

#[cfg(windows)]
mod win {
    use std::fmt::Write as _;
    use std::io::Write as _;
    use std::sync::Mutex;
    use std::time::{Duration, Instant};

    use windows::Graphics::Capture::{
        Direct3D11CaptureFramePool, GraphicsCaptureAccess, GraphicsCaptureItem, GraphicsCaptureSession,
    };
    use windows::Graphics::DirectX::Direct3D11::IDirect3DDevice;
    use windows::Graphics::DirectX::DirectXPixelFormat;
    use windows::Graphics::Capture::GraphicsCaptureAccessKind;
    use windows::Graphics::SizeInt32;
    use windows::Win32::Devices::Display::{SDC_APPLY, SDC_TOPOLOGY_EXTEND, SetDisplayConfig};
    use windows::Win32::Foundation::*;
    use windows::Win32::Graphics::Direct3D::*;
    use windows::Win32::Graphics::Direct3D11::*;
    use windows::Win32::Graphics::Dwm::*;
    use windows::Win32::Graphics::Dxgi::Common::*;
    use windows::Win32::Graphics::Dxgi::*;
    use windows::Win32::Graphics::Gdi::*;
    use windows::Win32::Storage::FileSystem::GetVolumeInformationW;
    use windows::Win32::System::LibraryLoader::GetModuleHandleW;
    use windows::Win32::System::WinRT::Direct3D11::{
        CreateDirect3D11DeviceFromDXGIDevice, IDirect3DDxgiInterfaceAccess,
    };
    use windows::Win32::System::WinRT::Graphics::Capture::IGraphicsCaptureItemInterop;
    use windows::Win32::System::WinRT::{RO_INIT_MULTITHREADED, RoInitialize};
    use windows::Win32::UI::HiDpi::{
        DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2, SetProcessDpiAwarenessContext,
    };
    use windows::Win32::UI::Shell::ShellExecuteW;
    use windows::Win32::UI::WindowsAndMessaging::*;
    use windows::core::*;

    static LOG: Mutex<Vec<String>> = Mutex::new(Vec::new());
    static LOGFILE: Mutex<Option<std::fs::File>> = Mutex::new(None);
    static mut WIN_A: HWND = HWND(std::ptr::null_mut());
    static mut COUNTER: u32 = 0;

    fn log(s: impl Into<String>) {
        let s = s.into();
        if let Some(f) = LOGFILE.lock().unwrap().as_mut() {
            let _ = writeln!(f, "{s}");
            let _ = f.flush();
        }
        let mut l = LOG.lock().unwrap();
        l.push(s);
        let n = l.len();
        if n > 40 {
            l.drain(0..n - 40);
        }
        drop(l);
        unsafe {
            if !WIN_A.0.is_null() {
                let _ = InvalidateRect(Some(WIN_A), None, true);
            }
        }
    }

    fn open_logfile() {
        unsafe {
            for letter in b'D'..=b'Z' {
                let root: Vec<u16> = format!("{}:\\", letter as char).encode_utf16().chain([0]).collect();
                let mut name = [0u16; 64];
                if GetVolumeInformationW(PCWSTR(root.as_ptr()), Some(&mut name), None, None, None, None).is_ok() {
                    let n = String::from_utf16_lossy(&name);
                    if n.trim_end_matches('\0').eq_ignore_ascii_case("S5OUT") {
                        let path = format!("{}:\\s5{}.txt", letter as char, option_env!("S5TAG").unwrap_or("log"));
                        if let Ok(f) = std::fs::File::create(&path) {
                            *LOGFILE.lock().unwrap() = Some(f);
                            return;
                        }
                    }
                }
            }
        }
    }

    // ---- test windows -------------------------------------------------------

    extern "system" fn wndproc(hwnd: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
        unsafe {
            match msg {
                WM_PAINT => {
                    let mut ps = PAINTSTRUCT::default();
                    let hdc = BeginPaint(hwnd, &mut ps);
                    let mut rc = RECT::default();
                    let _ = GetClientRect(hwnd, &mut rc);
                    let is_a = hwnd == WIN_A;
                    let color = if is_a {
                        0x002020C0 // red (0x00BBGGRR)
                    } else {
                        let c = COUNTER;
                        0x00C02000 | (((c * 3) % 200) << 8) // blue, green cycling
                    };
                    let brush = CreateSolidBrush(COLORREF(color));
                    FillRect(hdc, &rc, brush);
                    let _ = DeleteObject(brush.into());
                    SetBkMode(hdc, TRANSPARENT);
                    SetTextColor(hdc, COLORREF(0x00FFFFFF));
                    let text = if is_a {
                        let mut t = String::from("S5 window A (log)\n");
                        for l in LOG.lock().unwrap().iter() {
                            t.push_str(l);
                            t.push('\n');
                        }
                        t
                    } else {
                        { let c = COUNTER; format!("S5 window B\nframe {c}") }
                    };
                    let mut w: Vec<u16> = text.encode_utf16().collect();
                    rc.left += 8;
                    rc.top += 8;
                    DrawTextW(hdc, &mut w, &mut rc, DT_LEFT | DT_TOP | DT_WORDBREAK);
                    let _ = EndPaint(hwnd, &ps);
                    LRESULT(0)
                }
                WM_TIMER => {
                    COUNTER = COUNTER.wrapping_add(1);
                    let _ = InvalidateRect(Some(hwnd), None, false);
                    LRESULT(0)
                }
                WM_ERASEBKGND => LRESULT(1),
                WM_CLOSE => {
                    PostQuitMessage(0);
                    LRESULT(0)
                }
                _ => DefWindowProcW(hwnd, msg, wp, lp),
            }
        }
    }

    unsafe fn make_window(class: PCWSTR, title: &str, style: WINDOW_STYLE, ex: WINDOW_EX_STYLE, r: RECT) -> HWND {
        let t: Vec<u16> = title.encode_utf16().chain([0]).collect();
        unsafe {
            CreateWindowExW(
                ex,
                class,
                PCWSTR(t.as_ptr()),
                style,
                r.left,
                r.top,
                r.right - r.left,
                r.bottom - r.top,
                None,
                None,
                Some(GetModuleHandleW(None).unwrap().into()),
                None,
            )
            .unwrap()
        }
    }

    fn pump() -> bool {
        unsafe {
            let mut m = MSG::default();
            while PeekMessageW(&mut m, None, 0, 0, PM_REMOVE).as_bool() {
                if m.message == WM_QUIT {
                    return false;
                }
                let _ = TranslateMessage(&m);
                DispatchMessageW(&m);
            }
        }
        true
    }

    fn sleep_pumping(ms: u64) {
        let end = Instant::now() + Duration::from_millis(ms);
        while Instant::now() < end {
            pump();
            std::thread::sleep(Duration::from_millis(10));
        }
    }

    // ---- monitors -----------------------------------------------------------

    #[derive(Clone, Debug)]
    struct Mon {
        rect: RECT,
        primary: bool,
        device: String,
    }

    extern "system" fn mon_cb(h: HMONITOR, _: HDC, _: *mut RECT, lp: LPARAM) -> BOOL {
        unsafe {
            let v = &mut *(lp.0 as *mut Vec<Mon>);
            let mut mi = MONITORINFOEXW::default();
            mi.monitorInfo.cbSize = std::mem::size_of::<MONITORINFOEXW>() as u32;
            if GetMonitorInfoW(h, &mut mi as *mut _ as *mut MONITORINFO).as_bool() {
                v.push(Mon {
                    rect: mi.monitorInfo.rcMonitor,
                    primary: mi.monitorInfo.dwFlags & MONITORINFOF_PRIMARY != 0,
                    device: String::from_utf16_lossy(&mi.szDevice).trim_end_matches('\0').to_string(),
                });
            }
        }
        TRUE
    }

    fn monitors() -> Vec<Mon> {
        let mut v: Vec<Mon> = Vec::new();
        unsafe {
            let _ = EnumDisplayMonitors(None, None, Some(mon_cb), LPARAM(&mut v as *mut _ as isize));
        }
        v
    }

    fn log_modes(device: &str) {
        let d: Vec<u16> = device.encode_utf16().chain([0]).collect();
        let mut max = (0u32, 0u32);
        let mut n = 0;
        let mut i = 0;
        unsafe {
            loop {
                let mut dm = DEVMODEW { dmSize: std::mem::size_of::<DEVMODEW>() as u16, ..Default::default() };
                if !EnumDisplaySettingsW(PCWSTR(d.as_ptr()), ENUM_DISPLAY_SETTINGS_MODE(i), &mut dm).as_bool() {
                    break;
                }
                n += 1;
                if dm.dmPelsWidth * dm.dmPelsHeight > max.0 * max.1 {
                    max = (dm.dmPelsWidth, dm.dmPelsHeight);
                }
                i += 1;
            }
            let mut cur = DEVMODEW { dmSize: std::mem::size_of::<DEVMODEW>() as u16, ..Default::default() };
            let _ = EnumDisplaySettingsW(PCWSTR(d.as_ptr()), ENUM_CURRENT_SETTINGS, &mut cur);
            log(format!(
                "  {device}: {n} modes, largest {}x{}, current {}x{} @{}Hz {}bpp",
                max.0, max.1, cur.dmPelsWidth, cur.dmPelsHeight, cur.dmDisplayFrequency, cur.dmBitsPerPel
            ));
        }
    }

    fn rstr(r: &RECT) -> String {
        format!("{}x{}+{}+{}", r.right - r.left, r.bottom - r.top, r.left, r.top)
    }

    // ---- capture ------------------------------------------------------------

    struct Cap {
        name: String,
        hwnd: HWND,
        pool: Direct3D11CaptureFramePool,
        _session: GraphicsCaptureSession,
        size: SizeInt32,
        slot: (u32, u32), // atlas origin
        frames: u32,
        copies: u32,
        last_content: (i32, i32),
        alpha_logged: bool,
        latest: Option<ID3D11Texture2D>,
        pending: u32,
    }

    fn frame_texture(frame: &windows::Graphics::Capture::Direct3D11CaptureFrame) -> Result<ID3D11Texture2D> {
        let access: IDirect3DDxgiInterfaceAccess = frame.Surface()?.cast()?;
        unsafe { access.GetInterface::<ID3D11Texture2D>() }
    }

    // Reads a few pixels of a captured frame (corner alpha check).
    fn probe_alpha(dev: &ID3D11Device, ctx: &ID3D11DeviceContext, tex: &ID3D11Texture2D, w: u32, h: u32) -> String {
        unsafe {
            let mut desc = D3D11_TEXTURE2D_DESC::default();
            tex.GetDesc(&mut desc);
            desc.Usage = D3D11_USAGE_STAGING;
            desc.BindFlags = 0;
            desc.CPUAccessFlags = D3D11_CPU_ACCESS_READ.0 as u32;
            desc.MiscFlags = 0;
            let mut st: Option<ID3D11Texture2D> = None;
            if dev.CreateTexture2D(&desc, None, Some(&mut st)).is_err() {
                return "staging failed".into();
            }
            let st = st.unwrap();
            ctx.CopyResource(&st, tex);
            let mut m = D3D11_MAPPED_SUBRESOURCE::default();
            if ctx.Map(&st, 0, D3D11_MAP_READ, 0, Some(&mut m)).is_err() {
                return "map failed".into();
            }
            let px = |x: u32, y: u32| -> [u8; 4] {
                let p = (m.pData as *const u8).add((y * m.RowPitch + x * 4) as usize);
                [*p, *p.add(1), *p.add(2), *p.add(3)]
            };
            let pts = [(0, 0), (1, 1), (3, 3), (w / 2, h / 2), (w - 1, h - 1)];
            let mut s = format!("fmt {} ", desc.Format.0);
            for (x, y) in pts {
                let p = px(x.min(w - 1), y.min(h - 1));
                let _ = write!(s, "({x},{y})=bgra{:?} ", p);
            }
            // count fully transparent pixels in the frame
            let mut zero = 0u32;
            for y in 0..h {
                for x in 0..w {
                    if px(x, y)[3] == 0 {
                        zero += 1;
                    }
                }
            }
            let _ = write!(s, "alpha0={zero}/{}", w * h);
            ctx.Unmap(&st, 0);
            s
        }
    }

    pub fn run() {
        let secs: u64 = std::env::args().nth(1).and_then(|s| s.parse().ok()).unwrap_or(120);
        open_logfile();
        if let Err(e) = real_run(secs) {
            log(format!("FATAL: {e:?}"));
        }
        log("done");
    }

    fn real_run(secs: u64) -> Result<()> {
        unsafe {
            let _ = SetProcessDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            RoInitialize(RO_INIT_MULTITHREADED)?;
            // Keep the guest display on: with it off DWM throttles and the scanout is black.
            windows::Win32::System::Power::SetThreadExecutionState(
                windows::Win32::System::Power::ES_CONTINUOUS | windows::Win32::System::Power::ES_DISPLAY_REQUIRED | windows::Win32::System::Power::ES_SYSTEM_REQUIRED,
            );
        }
        log(format!("s5atlas start, {secs} s"));
        log(format!("GraphicsCaptureSession::IsSupported = {:?}", GraphicsCaptureSession::IsSupported()));
        match GraphicsCaptureAccess::RequestAccessAsync(GraphicsCaptureAccessKind::Borderless) {
            Ok(op) => log(format!("RequestAccessAsync(Borderless) = {:?}", op.join())),
            Err(e) => log(format!("RequestAccessAsync(Borderless) failed: {e:?}")),
        }

        // Monitors; ask for an extended desktop when only one is active.
        let mut mons = monitors();
        if mons.len() < 2 {
            log(format!("{} monitor(s); SetDisplayConfig(EXTEND)", mons.len()));
            let r = unsafe { SetDisplayConfig(None, None, SDC_TOPOLOGY_EXTEND | SDC_APPLY) };
            log(format!("SetDisplayConfig -> {r}"));
            sleep_pumping(3000);
            mons = monitors();
        }
        for m in &mons {
            log(format!("monitor {} {} primary={}", m.device, rstr(&m.rect), m.primary));
            log_modes(&m.device);
        }
        let primary = mons.iter().find(|m| m.primary).cloned().unwrap();
        let second = mons.iter().find(|m| !m.primary).cloned();

        // Test windows on the primary monitor, overlapping.
        let class = w!("S5AtlasTest");
        unsafe {
            let wc = WNDCLASSEXW {
                cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
                lpfnWndProc: Some(wndproc),
                hInstance: GetModuleHandleW(None)?.into(),
                lpszClassName: class,
                hCursor: LoadCursorW(None, IDC_ARROW)?,
                ..Default::default()
            };
            RegisterClassExW(&wc);
        }
        let o = (primary.rect.left, primary.rect.top);
        let rect = |x: i32, y: i32, w: i32, h: i32| RECT { left: o.0 + x, top: o.1 + y, right: o.0 + x + w, bottom: o.1 + y + h };
        let (win_a, win_b) = unsafe {
            let a = make_window(class, "S5 A", WS_OVERLAPPEDWINDOW | WS_VISIBLE, WINDOW_EX_STYLE(0), rect(40, 40, 620, 460));
            WIN_A = a;
            let b = make_window(class, "S5 B", WS_OVERLAPPEDWINDOW | WS_VISIBLE, WINDOW_EX_STYLE(0), rect(260, 200, 560, 380));
            SetTimer(Some(b), 1, 33, None);
            (a, b)
        };
        // Notepad over both.
        unsafe {
            ShellExecuteW(None, w!("open"), w!("notepad.exe"), None, None, SW_SHOWNORMAL);
        }
        let mut notepad = HWND::default();
        for _ in 0..100 {
            sleep_pumping(100);
            if let Ok(h) = unsafe { FindWindowW(w!("Notepad"), None) } {
                notepad = h;
                break;
            }
        }
        if !notepad.0.is_null() {
            unsafe {
                let r = rect(150, 120, 600, 400);
                let _ = SetWindowPos(notepad, Some(HWND_TOP), r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_SHOWWINDOW);
            }
            log("notepad found and placed");
        } else {
            log("notepad window not found");
        }
        // Bring B to the very top so A is covered by both.
        unsafe {
            let _ = SetWindowPos(win_b, Some(HWND_TOP), 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE);
        }
        sleep_pumping(500);
        for (n, h) in [("A", win_a), ("B", win_b), ("notepad", notepad)] {
            if h.0.is_null() {
                continue;
            }
            let mut r = RECT::default();
            let mut ext = RECT::default();
            unsafe {
                let _ = GetWindowRect(h, &mut r);
                let _ = DwmGetWindowAttribute(h, DWMWA_EXTENDED_FRAME_BOUNDS, &mut ext as *mut _ as *mut _, std::mem::size_of::<RECT>() as u32);
            }
            log(format!("window {n}: rect {} visible-frame {}", rstr(&r), rstr(&ext)));
        }

        // No second monitor (viogpu3d drives one output): put the atlas on
        // the primary as a topmost, click-through overlay over the desktop.
        let overlay = second.is_none();
        let second = second.unwrap_or_else(|| primary.clone());
        if overlay {
            log("no second monitor: atlas as a click-through topmost overlay on the primary");
        }
        let aw = (second.rect.right - second.rect.left) as u32;
        let ah = (second.rect.bottom - second.rect.top) as u32;

        // D3D11 device.
        let mut device: Option<ID3D11Device> = None;
        let mut ctx: Option<ID3D11DeviceContext> = None;
        let mut fl = D3D_FEATURE_LEVEL::default();
        unsafe {
            D3D11CreateDevice(
                None,
                D3D_DRIVER_TYPE_HARDWARE,
                HMODULE::default(),
                D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                None,
                D3D11_SDK_VERSION,
                Some(&mut device),
                Some(&mut fl),
                Some(&mut ctx),
            )?;
        }
        let device = device.unwrap();
        let ctx = ctx.unwrap();
        let dxgi_dev: IDXGIDevice = device.cast()?;
        unsafe {
            let ad = dxgi_dev.GetAdapter()?;
            let d = ad.GetDesc()?;
            log(format!(
                "D3D11 device FL {:#x} on '{}' vendor {:#x} device {:#x}",
                fl.0,
                String::from_utf16_lossy(&d.Description).trim_end_matches('\0'),
                d.VendorId,
                d.DeviceId
            ));
        }
        let winrt_dev: IDirect3DDevice = unsafe { CreateDirect3D11DeviceFromDXGIDevice(&dxgi_dev)? }.cast()?;

        // Atlas window + swapchain on the second monitor.
        let atlas_hwnd = unsafe {
            make_window(
                class,
                "S5 atlas",
                WS_POPUP | WS_VISIBLE,
                if overlay {
                    WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE | WS_EX_TOPMOST | WS_EX_LAYERED | WS_EX_TRANSPARENT
                } else {
                    WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE
                },
                second.rect,
            )
        };
        if overlay {
            unsafe {
                let _ = SetLayeredWindowAttributes(atlas_hwnd, COLORREF(0), 255, LWA_ALPHA);
            }
        }
        // v4: flip sequential (each buffer keeps what was drawn into it two
        // presents ago); a window that changed is copied into both buffers.
        let flip = true;
        let factory: IDXGIFactory2 = unsafe { CreateDXGIFactory2(DXGI_CREATE_FACTORY_FLAGS(0))? };
        let scd = DXGI_SWAP_CHAIN_DESC1 {
            Width: aw,
            Height: ah,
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
        let swap = unsafe { factory.CreateSwapChainForHwnd(&device, atlas_hwnd, &scd, None, None)? };
        log(format!("atlas swapchain {aw}x{ah} on {} ({})", second.device, if flip { "flip sequential, 2 buffers, dirty copies" } else { "" }));

        // Persistent atlas (flip-model back buffers are not preserved).
        let ad = D3D11_TEXTURE2D_DESC {
            Width: aw,
            Height: ah,
            MipLevels: 1,
            ArraySize: 1,
            Format: DXGI_FORMAT_B8G8R8A8_UNORM,
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
            Usage: D3D11_USAGE_DEFAULT,
            BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32,
            CPUAccessFlags: 0,
            MiscFlags: 0,
        };
        // Alpha ramp strip at the atlas bottom: magenta, alpha 0..255 (256x16).
        let ramp: ID3D11Texture2D;
        unsafe {
            let mut px = vec![0u8; 256 * 16 * 4];
            for y in 0..16 {
                for x in 0..256 {
                    let i = (y * 256 + x) * 4;
                    px[i] = 255;
                    px[i + 1] = 0;
                    px[i + 2] = 255;
                    px[i + 3] = x as u8;
                }
            }
            let sd = D3D11_TEXTURE2D_DESC { Width: 256, Height: 16, BindFlags: 0, ..ad };
            let init = D3D11_SUBRESOURCE_DATA { pSysMem: px.as_ptr() as *const _, SysMemPitch: 256 * 4, SysMemSlicePitch: 0 };
            let mut r: Option<ID3D11Texture2D> = None;
            device.CreateTexture2D(&sd, Some(&init), Some(&mut r))?;
            ramp = r.unwrap();
        }

        // Captures, shelf-allocated left to right with 2 px padding.
        let interop = factory_interop()?;
        let mut caps: Vec<Cap> = Vec::new();
        let mut alloc = Shelf { x: 2, y: 2, shelf_h: 0, aw, ah: ah - 32 };
        for (n, h) in [("A", win_a), ("B", win_b), ("notepad", notepad)] {
            if let Some(c) = start_capture(&interop, &winrt_dev, &mut alloc, n, h) {
                caps.push(c);
            }
        }

        // GPU timing queries.
        let q = |t: D3D11_QUERY| -> Option<ID3D11Query> {
            let d = D3D11_QUERY_DESC { Query: t, MiscFlags: 0 };
            let mut out = None;
            unsafe { device.CreateQuery(&d, Some(&mut out)).ok()? };
            out
        };
        let disjoint = q(D3D11_QUERY_TIMESTAMP_DISJOINT);
        let ts: Vec<Option<ID3D11Query>> = (0..16).map(|_| q(D3D11_QUERY_TIMESTAMP)).collect();
        let timing_ok = disjoint.is_some() && ts.iter().all(|t| t.is_some());
        log(format!("GPU timestamp queries: {}", if timing_ok { "yes" } else { "no" }));

        let start = Instant::now();
        let mut last_report = Instant::now();
        let mut presents = 0u32;
        let mut cpu_copy_ns = 0u128;
        let mut cpu_copy_n = 0u32;
        let mut gpu_samples: Vec<(String, f64, u64)> = Vec::new(); // name, ms, pixels (frame -> latest)
        let mut bb_samples: Vec<(String, f64, u64)> = Vec::new(); // latest -> back buffer
        let mut present_cpu_ms: Vec<f64> = Vec::new();
        let mut frame_no = 0u64;
        let mut phase = 0u32;
        while start.elapsed() < Duration::from_secs(secs) {
            if !pump() {
                break;
            }
            frame_no += 1;
            let t = start.elapsed().as_secs();
            if overlay && t >= 15 && phase == 0 {
                phase = 1;
                unsafe { let _ = ShowWindow(atlas_hwnd, SW_HIDE); }
                log("phase: overlay hidden");
            } else if overlay && t >= 22 && phase == 1 {
                phase = 2;
                unsafe { let _ = ShowWindow(atlas_hwnd, SW_SHOWNOACTIVATE); }
                for c in caps.iter_mut() { c.pending = 2; }
                log("phase: overlay shown again");
            } else if t >= 25 && phase == 2 {
                phase = 3;
                if !notepad.0.is_null() {
                    unsafe {
                        let r = rect(150, 120, 620, 410);
                        let _ = SetWindowPos(notepad, None, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
                    }
                    log("phase: notepad resized to 620x410");
                }
            } else if t >= 30 && phase == 3 {
                phase = 4;
                unsafe { ShellExecuteW(None, w!("open"), w!("explorer.exe"), w!("C:\\Windows"), None, SW_SHOWNORMAL); }
                let mut ex = HWND::default();
                for _ in 0..50 {
                    sleep_pumping(100);
                    if let Ok(h) = unsafe { FindWindowW(w!("CabinetWClass"), None) } { ex = h; break; }
                }
                if ex.0.is_null() {
                    log("phase: explorer window not found");
                } else {
                    unsafe {
                        let r = rect(500, 300, 700, 450);
                        let _ = SetWindowPos(ex, None, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
                    }
                    sleep_pumping(500);
                    if let Some(c) = start_capture(&interop, &winrt_dev, &mut alloc, "explorer", ex) {
                        caps.push(c);
                    }
                }
            } else if t >= 40 && phase == 4 {
                phase = 5;
                unsafe {
                    let r = rect(100, 100, 1400, 560);
                    let _ = SetWindowPos(win_b, None, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
                }
                log("phase: B resized to 1400x560");
            }
            let measure = timing_ok && frame_no % 10 == 0;
            if measure {
                unsafe { ctx.Begin(disjoint.as_ref().unwrap()) };
            }
            let mut qi = 0usize;
            let mut measured: Vec<(String, u64, usize, bool)> = Vec::new();
            // 1. Newest WGC frame of each window -> its own `latest` texture.
            for c in caps.iter_mut() {
                let mut newest = None;
                while let Ok(f) = c.pool.TryGetNextFrame() {
                    c.frames += 1;
                    newest = Some(f);
                }
                let Some(f) = newest else { continue };
                let cs = f.ContentSize()?;
                if cs.Width != c.size.Width || cs.Height != c.size.Height {
                    log(format!("{}: content size {}x{} (pool {}x{}), recreate", c.name, cs.Width, cs.Height, c.size.Width, c.size.Height));
                    c.size = cs;
                    if let Some(at) = alloc.place(cs.Width as u32, cs.Height as u32) {
                        c.slot = at;
                        log(format!("{}: moved to atlas {},{}", c.name, at.0, at.1));
                    }
                    c.latest = None;
                    c.pool.Recreate(&winrt_dev, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, cs)?;
                    continue;
                }
                let tex = frame_texture(&f)?;
                let w = cs.Width.max(1) as u32;
                let h = cs.Height.max(1) as u32;
                if !c.alpha_logged {
                    c.alpha_logged = true;
                    log(format!("{} first frame: {}", c.name, probe_alpha(&device, &ctx, &tex, w, h)));
                }
                if c.latest.is_none() {
                    let d = D3D11_TEXTURE2D_DESC {
                        Width: w, Height: h, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_B8G8R8A8_UNORM,
                        SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 }, Usage: D3D11_USAGE_DEFAULT,
                        BindFlags: 0, CPUAccessFlags: 0, MiscFlags: 0,
                    };
                    let mut lt: Option<ID3D11Texture2D> = None;
                    unsafe { device.CreateTexture2D(&d, None, Some(&mut lt))? };
                    c.latest = lt;
                }
                let bx = D3D11_BOX { left: 0, top: 0, front: 0, right: w, bottom: h, back: 1 };
                let t0 = Instant::now();
                unsafe {
                    let m = measure && qi + 1 < 14;
                    if m { ctx.End(ts[qi].as_ref().unwrap()); }
                    ctx.CopySubresourceRegion(c.latest.as_ref().unwrap(), 0, 0, 0, 0, &tex, 0, Some(&bx));
                    if m {
                        ctx.End(ts[qi + 1].as_ref().unwrap());
                        measured.push((c.name.clone(), (w * h) as u64, qi, false));
                        qi += 2;
                    }
                }
                cpu_copy_ns += t0.elapsed().as_nanos();
                cpu_copy_n += 1;
                c.pending = 2;
                c.last_content = (cs.Width, cs.Height);
            }
            // 2. Into the current back buffer: windows it does not have yet.
            unsafe {
                let bb: ID3D11Texture2D = swap.GetBuffer(0)?;
                if frame_no <= 2 {
                    let mut rtv: Option<ID3D11RenderTargetView> = None;
                    device.CreateRenderTargetView(&bb, None, Some(&mut rtv))?;
                    ctx.ClearRenderTargetView(rtv.as_ref().unwrap(), &[0.0, 0.0, 0.0, 0.0]);
                    ctx.CopySubresourceRegion(&bb, 0, 8, ah - 24, 0, &ramp, 0, None);
                }
                for c in caps.iter_mut() {
                    if c.pending == 0 { continue; }
                    let Some(lt) = c.latest.as_ref() else { continue };
                    let (w, h) = (c.last_content.0.max(1) as u32, c.last_content.1.max(1) as u32);
                    let m = measure && qi + 1 < 14;
                    if m { ctx.End(ts[qi].as_ref().unwrap()); }
                    ctx.CopySubresourceRegion(&bb, 0, c.slot.0, c.slot.1, 0, lt, 0, None);
                    if m {
                        ctx.End(ts[qi + 1].as_ref().unwrap());
                        measured.push((c.name.clone(), (w * h) as u64, qi, true));
                        qi += 2;
                    }
                    c.pending -= 1;
                    c.copies += 1;
                }
                if measure {
                    ctx.End(disjoint.as_ref().unwrap());
                }
                let tp = Instant::now();
                swap.Present(1, DXGI_PRESENT(0)).ok()?;
                present_cpu_ms.push(tp.elapsed().as_secs_f64() * 1000.0);
                presents += 1;
            }
            if measure {
                let mut dj = D3D11_QUERY_DATA_TIMESTAMP_DISJOINT::default();
                let t_wait = Instant::now();
                loop {
                    let hr = unsafe {
                        (Interface::vtable(&ctx).GetData)(
                            Interface::as_raw(&ctx),
                            Interface::as_raw(disjoint.as_ref().unwrap()),
                            &mut dj as *mut _ as *mut _,
                            std::mem::size_of::<D3D11_QUERY_DATA_TIMESTAMP_DISJOINT>() as u32,
                            0,
                        )
                    };
                    if hr == S_OK || t_wait.elapsed() > Duration::from_millis(500) {
                        break;
                    }
                    std::thread::yield_now();
                }
                let read = |q: &ID3D11Query| -> u64 {
                    let mut v = 0u64;
                    unsafe {
                        let _ = ctx.GetData(q, Some(&mut v as *mut _ as *mut _), 8, 0);
                    }
                    v
                };
                if !dj.Disjoint.as_bool() && dj.Frequency > 0 {
                    let f = dj.Frequency as f64;
                    for (n, px, i, to_bb) in &measured {
                        let a = read(ts[*i].as_ref().unwrap());
                        let b = read(ts[*i + 1].as_ref().unwrap());
                        if b >= a {
                            let v = (n.clone(), (b - a) as f64 * 1000.0 / f, *px);
                            if *to_bb { bb_samples.push(v) } else { gpu_samples.push(v) }
                        }
                    }
                }
            }
            if last_report.elapsed() >= Duration::from_secs(5) {
                let el = last_report.elapsed().as_secs_f64();
                let mut s = format!("t={:.0}s presents/s {:.1}", start.elapsed().as_secs_f64(), presents as f64 / el);
                for c in caps.iter_mut() {
                    let _ = write!(s, " | {} frames/s {:.1} bb-copies/s {:.1} {}x{}", c.name, c.frames as f64 / el, c.copies as f64 / el, c.last_content.0, c.last_content.1);
                    c.frames = 0;
                    c.copies = 0;
                }
                if cpu_copy_n > 0 {
                    let _ = write!(s, " | cpu submit/copy {:.1} us", cpu_copy_ns as f64 / cpu_copy_n as f64 / 1000.0);
                }
                log(s);
                presents = 0;
                cpu_copy_ns = 0;
                cpu_copy_n = 0;
                last_report = Instant::now();
            }
        }
        let summarize = |what: &str, samples: &Vec<(String, f64, u64)>| {
            let mut names: Vec<String> = Vec::new();
            for (n, _, px) in samples { let k = format!("{n} {px}"); if !names.contains(&k) { names.push(k); } }
            for k in &names {
                let mut ms: Vec<f64> = samples.iter().filter(|s| format!("{} {}", s.0, s.2) == *k).map(|s| s.1).collect();
                ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
                let px: u64 = k.rsplit(' ').next().unwrap().parse().unwrap();
                log(format!(
                    "gpu {what} {k} px: {} samples, median {:.3} ms, p90 {:.3} ms, {:.2} Mpx, {:.2} GB/s at median",
                    ms.len(), ms[ms.len() / 2], ms[ms.len() * 9 / 10], px as f64 / 1e6, px as f64 * 4.0 / (ms[ms.len() / 2] / 1000.0) / 1e9
                ));
            }
        };
        summarize("frame->latest", &gpu_samples);
        summarize("latest->backbuffer", &bb_samples);
        if !present_cpu_ms.is_empty() {
            present_cpu_ms.sort_by(|a, b| a.partial_cmp(b).unwrap());
            log(format!("Present(1) cpu: median {:.2} ms, p90 {:.2} ms", present_cpu_ms[present_cpu_ms.len() / 2], present_cpu_ms[present_cpu_ms.len() * 9 / 10]));
        }
        Ok(())
    }

    struct Shelf {
        x: u32,
        y: u32,
        shelf_h: u32,
        aw: u32,
        ah: u32,
    }

    impl Shelf {
        fn place(&mut self, w: u32, h: u32) -> Option<(u32, u32)> {
            if self.x + w + 2 > self.aw {
                self.x = 2;
                self.y += self.shelf_h + 4;
                self.shelf_h = 0;
            }
            if self.y + h + 2 > self.ah || w + 4 > self.aw {
                return None;
            }
            let at = (self.x, self.y);
            self.x += w + 4;
            self.shelf_h = self.shelf_h.max(h);
            Some(at)
        }
    }

    fn start_capture(
        interop: &IGraphicsCaptureItemInterop,
        dev: &IDirect3DDevice,
        alloc: &mut Shelf,
        n: &str,
        h: HWND,
    ) -> Option<Cap> {
        if h.0.is_null() {
            return None;
        }
        let r = (|| -> Result<Option<Cap>> {
            let item: GraphicsCaptureItem = unsafe { interop.CreateForWindow(h)? };
            let size = item.Size()?;
            let Some(slot) = alloc.place(size.Width as u32, size.Height as u32) else {
                log(format!("capture {n}: {}x{} does not fit in the atlas", size.Width, size.Height));
                return Ok(None);
            };
            let pool = Direct3D11CaptureFramePool::CreateFreeThreaded(dev, DirectXPixelFormat::B8G8R8A8UIntNormalized, 2, size)?;
            let session = pool.CreateCaptureSession(&item)?;
            if let Err(e) = session.SetIsCursorCaptureEnabled(false) {
                log(format!("{n}: SetIsCursorCaptureEnabled(false) failed: {e:?}"));
            }
            match session.SetIsBorderRequired(false) {
                Ok(()) => log(format!("{n}: SetIsBorderRequired(false) ok, now {:?}", session.IsBorderRequired())),
                Err(e) => log(format!("{n}: SetIsBorderRequired(false) failed: {e:?}")),
            }
            session.StartCapture()?;
            log(format!("capture {n}: item {}x{} '{}' at atlas {},{}", size.Width, size.Height, item.DisplayName().unwrap_or_default(), slot.0, slot.1));
            Ok(Some(Cap {
                name: n.into(),
                hwnd: h,
                pool,
                _session: session,
                size,
                slot,
                frames: 0,
                copies: 0,
                last_content: (0, 0),
                alpha_logged: false,
                latest: None,
                pending: 0,
            }))
        })();
        match r {
            Ok(c) => c,
            Err(e) => {
                log(format!("capture {n} failed: {e:?}"));
                None
            }
        }
    }

    fn factory_interop() -> Result<IGraphicsCaptureItemInterop> {
        factory::<GraphicsCaptureItem, IGraphicsCaptureItemInterop>()
    }
}
