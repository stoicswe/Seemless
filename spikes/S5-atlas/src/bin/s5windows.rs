//! WP5.4 acceptance helper (throwaway): two overlapping, constantly
//! repainting windows ("WP54 A" red, "WP54 B" blue, each with a frame
//! counter), so the atlas can be checked for "both live" from the Mac.
//! Copied as `s5resize.exe` it also resizes its own windows every 1.5 s
//! (A grows, B grows, A shrinks, B shrinks), so the atlas moves slots:
//! `vm open` starts it elevated, where the agent's SetWindowRect can't
//! reach it (UIPI).
#![windows_subsystem = "windows"]

use windows::Win32::Foundation::*;
use windows::Win32::Graphics::Gdi::*;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::WindowsAndMessaging::*;
use windows::core::*;

static mut COUNT: [u32; 2] = [0, 0];
static mut WINDOWS: [isize; 2] = [0, 0];
static mut STEP: u32 = 0;

extern "system" fn proc_(h: HWND, msg: u32, wp: WPARAM, lp: LPARAM) -> LRESULT {
    unsafe {
        let which = GetWindowLongPtrW(h, GWLP_USERDATA) as usize;
        match msg {
            WM_TIMER if wp.0 == 2 => {
                let k = STEP % 4;
                STEP += 1;
                let (i, big) = [(0, true), (1, true), (0, false), (1, false)][k as usize];
                let (w, hh) = if big { (1120, 720) } else { (900, 600) };
                let _ = SetWindowPos(HWND(WINDOWS[i] as _), None, 0, 0, w, hh, SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
                LRESULT(0)
            }
            WM_TIMER => {
                COUNT[which] = COUNT[which].wrapping_add(1);
                let _ = InvalidateRect(Some(h), None, false);
                LRESULT(0)
            }
            WM_ERASEBKGND => LRESULT(1),
            WM_PAINT => {
                let mut ps = PAINTSTRUCT::default();
                let dc = BeginPaint(h, &mut ps);
                let mut rc = RECT::default();
                let _ = GetClientRect(h, &mut rc);
                let n = COUNT[which];
                let color = if which == 0 { 0x002020C0 } else { 0x00C02020 };
                let b = CreateSolidBrush(COLORREF(color));
                FillRect(dc, &rc, b);
                let _ = DeleteObject(b.into());
                // A bar that moves every frame: "live" is visible in screenshots.
                let x = (n * 7) % (rc.right.max(1) as u32);
                let bar = RECT { left: x as i32, top: rc.bottom - 40, right: x as i32 + 30, bottom: rc.bottom };
                let w = CreateSolidBrush(COLORREF(0x00FFFFFF));
                FillRect(dc, &bar, w);
                let _ = DeleteObject(w.into());
                SetBkMode(dc, TRANSPARENT);
                SetTextColor(dc, COLORREF(0x00FFFFFF));
                let font = CreateFontW(64, 0, 0, 0, 700, 0, 0, 0, DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, DEFAULT_QUALITY, 0, w!("Segoe UI"));
                let old = SelectObject(dc, font.into());
                let mut t: Vec<u16> = format!("WP54 {}  frame {n}", if which == 0 { "A" } else { "B" }).encode_utf16().collect();
                let mut tr = RECT { left: 20, top: 20, right: rc.right, bottom: rc.bottom };
                DrawTextW(dc, &mut t, &mut tr, DT_LEFT | DT_TOP);
                SelectObject(dc, old);
                let _ = DeleteObject(font.into());
                let _ = EndPaint(h, &ps);
                LRESULT(0)
            }
            WM_DESTROY => {
                PostQuitMessage(0);
                LRESULT(0)
            }
            _ => DefWindowProcW(h, msg, wp, lp),
        }
    }
}

fn main() {
    unsafe {
        let _ = windows::Win32::UI::HiDpi::SetProcessDpiAwarenessContext(windows::Win32::UI::HiDpi::DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
        let inst = GetModuleHandleW(None).unwrap();
        let class = w!("WP54Test");
        let wc = WNDCLASSW { lpfnWndProc: Some(proc_), hInstance: inst.into(), lpszClassName: class, hCursor: LoadCursorW(None, IDC_ARROW).unwrap(), ..Default::default() };
        RegisterClassW(&wc);
        for (i, (title, x, y)) in [("WP54 A", 300, 200), ("WP54 B", 700, 450)].into_iter().enumerate() {
            let t: Vec<u16> = title.encode_utf16().chain([0]).collect();
            let h = CreateWindowExW(WINDOW_EX_STYLE(0), class, PCWSTR(t.as_ptr()), WS_OVERLAPPEDWINDOW | WS_VISIBLE, x, y, 900, 600, None, None, Some(inst.into()), None).unwrap();
            SetWindowLongPtrW(h, GWLP_USERDATA, i as isize);
            SetTimer(Some(h), 1, 33, None);
            WINDOWS[i] = h.0 as isize;
        }
        let me = std::env::current_exe().ok().and_then(|p| p.file_name().map(|n| n.to_string_lossy().to_lowercase()));
        if me.is_some_and(|n| n.contains("resize")) {
            SetTimer(Some(HWND(WINDOWS[0] as _)), 2, 1500, None);
        }
        let mut m = MSG::default();
        while GetMessageW(&mut m, None, 0, 0).as_bool() {
            let _ = TranslateMessage(&m);
            DispatchMessageW(&m);
        }
    }
}
