//! The Windows clipboard (clipboard.v1, WP4.5a; docs/06 "Session agent:
//! clipboard").
//!
//! One thread owns a hidden message-only window: `EmptyClipboard` makes
//! the opener the clipboard owner, and Windows later *sends* the owner
//! `WM_DESTROYCLIPBOARD`, so the owner's thread must pump messages or other
//! programs' clipboard calls would hang. Jobs come over a channel, with a
//! `WM_APP` posted to wake the thread; results go back to the main loop.
//! The checking is sans-IO in the `clip` crate; this is only Win32.

use std::mem::{size_of, zeroed};
use std::ptr::null_mut;
use std::sync::mpsc;
use std::time::Duration;

use clip::{Content, OwnWrites};
use proto::v1::error::Code;
use windows_sys::Win32::Foundation::{GlobalFree, HANDLE, HGLOBAL, HWND, LPARAM, LRESULT, WPARAM};
use windows_sys::Win32::System::DataExchange::{
    CloseClipboard, EmptyClipboard, GetClipboardSequenceNumber, OpenClipboard, RegisterClipboardFormatW, SetClipboardData,
};
use windows_sys::Win32::System::LibraryLoader::GetModuleHandleW;
use windows_sys::Win32::System::Memory::{GlobalAlloc, GlobalLock, GlobalUnlock, GMEM_MOVEABLE};
use windows_sys::Win32::System::Ole::{CF_DIB, CF_UNICODETEXT};
use windows_sys::Win32::UI::WindowsAndMessaging::{
    CreateWindowExW, DefWindowProcW, DispatchMessageW, GetMessageW, PostMessageW, RegisterClassExW, TranslateMessage, HWND_MESSAGE, MSG,
    WM_APP, WNDCLASSEXW,
};

/// The result of one job: a line for the log, or the error code and why.
pub type Outcome = Result<String, (Code, String)>;

/// How long to wait for another program to close the clipboard.
const OPEN_TRIES: u32 = 25;
const OPEN_WAIT: Duration = Duration::from_millis(20);

struct Job {
    reply_to: u64,
    content: Content,
}

/// The clipboard thread.
pub struct Clipboard {
    jobs: mpsc::Sender<Job>,
    hwnd: usize,
}

impl Clipboard {
    /// Queues `content` for the clipboard; the outcome reaches the main loop.
    pub fn set(&self, reply_to: u64, content: Content) -> bool {
        if self.jobs.send(Job { reply_to, content }).is_err() {
            return false;
        }
        unsafe { PostMessageW(self.hwnd as HWND, WM_APP, 0, 0) != 0 }
    }
}

unsafe extern "system" fn window_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe { DefWindowProcW(hwnd, msg, wparam, lparam) }
}

/// Starts the clipboard thread. `done(reply_to, outcome)` is called on that
/// thread after each job.
pub fn spawn(done: impl Fn(u64, Outcome) + Send + 'static) -> std::io::Result<Clipboard> {
    let (jobs, rx) = mpsc::channel::<Job>();
    let (ready_tx, ready_rx) = mpsc::sync_channel::<Result<usize, String>>(1);
    std::thread::Builder::new().name("clipboard".into()).spawn(move || {
        // WIC is COM; an apartment of our own on this thread.
        let _ = unsafe { windows::Win32::System::Com::CoInitializeEx(None, windows::Win32::System::Com::COINIT_APARTMENTTHREADED) };
        let class: Vec<u16> = "SeemlessClipboard\0".encode_utf16().collect();
        let instance = unsafe { GetModuleHandleW(null_mut()) };
        let mut wc: WNDCLASSEXW = unsafe { zeroed() };
        wc.cbSize = size_of::<WNDCLASSEXW>() as u32;
        wc.lpfnWndProc = Some(window_proc);
        wc.hInstance = instance;
        wc.lpszClassName = class.as_ptr();
        unsafe { RegisterClassExW(&wc) };
        let hwnd = unsafe { CreateWindowExW(0, class.as_ptr(), null_mut(), 0, 0, 0, 0, 0, HWND_MESSAGE, null_mut(), instance, null_mut()) };
        if hwnd.is_null() {
            let _ = ready_tx.send(Err(format!("CreateWindowEx failed ({})", std::io::Error::last_os_error())));
            return;
        }
        let _ = ready_tx.send(Ok(hwnd as usize));
        let mut own = OwnWrites::default();
        let mut msg: MSG = unsafe { zeroed() };
        while unsafe { GetMessageW(&mut msg, null_mut(), 0, 0) } > 0 {
            if msg.message == WM_APP {
                while let Ok(job) = rx.try_recv() {
                    done(job.reply_to, write(hwnd, &job.content, &mut own));
                }
                continue;
            }
            unsafe {
                TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        }
    })?;
    match ready_rx.recv() {
        Ok(Ok(hwnd)) => Ok(Clipboard { jobs, hwnd }),
        Ok(Err(e)) => Err(std::io::Error::other(e)),
        Err(_) => Err(std::io::Error::other("clipboard thread ended")),
    }
}

/// Moveable global memory holding `bytes`, as `SetClipboardData` wants it.
struct Global(HGLOBAL);

impl Global {
    fn new(bytes: &[u8]) -> Result<Self, (Code, String)> {
        let h = unsafe { GlobalAlloc(GMEM_MOVEABLE, bytes.len().max(1)) };
        if h.is_null() {
            return Err((Code::Internal, format!("GlobalAlloc of {} bytes failed", bytes.len())));
        }
        let g = Global(h);
        let p = unsafe { GlobalLock(h) } as *mut u8;
        if p.is_null() {
            return Err((Code::Internal, "GlobalLock failed".into()));
        }
        unsafe {
            std::ptr::copy_nonoverlapping(bytes.as_ptr(), p, bytes.len());
            GlobalUnlock(h);
        }
        Ok(g)
    }

    /// Hands the memory to the clipboard; on success the system owns it.
    fn put(mut self, format: u32) -> bool {
        let h = std::mem::replace(&mut self.0, null_mut());
        if unsafe { SetClipboardData(format, h as HANDLE) }.is_null() {
            self.0 = h;
            return false;
        }
        true
    }
}

impl Drop for Global {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { GlobalFree(self.0) };
        }
    }
}

/// Replaces the clipboard with `content` (docs/06): text as
/// `CF_UNICODETEXT`, an image as the registered `PNG` format and a `CF_DIB`.
fn write(hwnd: HWND, content: &Content, own: &mut OwnWrites) -> Outcome {
    // Everything is prepared before the clipboard is opened, so other
    // programs wait as little as possible.
    let text = match &content.text {
        Some(units) => Some(Global::new(unsafe { std::slice::from_raw_parts(units.as_ptr().cast::<u8>(), units.len() * 2) })?),
        None => None,
    };
    let (png, dib) = match &content.png {
        Some(bytes) => {
            let dib = decode_png_to_dib(bytes).map_err(|e| (Code::Invalid, format!("image not decoded: {e}")))?;
            (Some(Global::new(bytes)?), Some(Global::new(&dib)?))
        }
        None => (None, None),
    };
    let mut opened = false;
    for _ in 0..OPEN_TRIES {
        if unsafe { OpenClipboard(hwnd) } != 0 {
            opened = true;
            break;
        }
        std::thread::sleep(OPEN_WAIT);
    }
    if !opened {
        return Err((Code::Busy, "another program holds the clipboard".into()));
    }
    let mut failed = Vec::new();
    if unsafe { EmptyClipboard() } == 0 {
        unsafe { CloseClipboard() };
        return Err((Code::Internal, format!("EmptyClipboard failed ({})", std::io::Error::last_os_error())));
    }
    if let Some(g) = text
        && !g.put(u32::from(CF_UNICODETEXT))
    {
        failed.push("text");
    }
    if let Some(g) = png {
        let name: Vec<u16> = "PNG\0".encode_utf16().collect();
        let format = unsafe { RegisterClipboardFormatW(name.as_ptr()) };
        if format == 0 || !g.put(format) {
            failed.push("PNG");
        }
    }
    if let Some(g) = dib
        && !g.put(u32::from(CF_DIB))
    {
        failed.push("DIB");
    }
    unsafe { CloseClipboard() };
    own.wrote(unsafe { GetClipboardSequenceNumber() });
    if failed.is_empty() {
        Ok(format!("{} set", content.describe()))
    } else {
        Err((Code::Internal, format!("SetClipboardData failed for {}", failed.join(", "))))
    }
}

/// A `CF_DIB` from PNG bytes, decoded with WIC (a system component).
fn decode_png_to_dib(png: &[u8]) -> Result<Vec<u8>, String> {
    use windows::Win32::Graphics::Imaging::{
        CLSID_WICImagingFactory, GUID_WICPixelFormat32bppBGRA, IWICImagingFactory, WICBitmapDitherTypeNone, WICBitmapPaletteTypeCustom,
        WICDecodeMetadataCacheOnDemand,
    };
    use windows::Win32::System::Com::{CoCreateInstance, CLSCTX_INPROC_SERVER};
    let e = |what: &str, err: windows::core::Error| format!("{what}: {err}");
    unsafe {
        let factory: IWICImagingFactory = CoCreateInstance(&CLSID_WICImagingFactory, None, CLSCTX_INPROC_SERVER).map_err(|x| e("WIC", x))?;
        let stream = factory.CreateStream().map_err(|x| e("stream", x))?;
        // The stream reads `png` in place: it must not outlive this function.
        stream.InitializeFromMemory(png).map_err(|x| e("stream", x))?;
        let decoder = factory.CreateDecoderFromStream(&stream, std::ptr::null(), WICDecodeMetadataCacheOnDemand).map_err(|x| e("decoder", x))?;
        let frame = decoder.GetFrame(0).map_err(|x| e("frame", x))?;
        let (mut w, mut h) = (0u32, 0u32);
        frame.GetSize(&mut w, &mut h).map_err(|x| e("size", x))?;
        if !clip::image_size_ok(w, h) {
            return Err(format!("{w}×{h} is too large"));
        }
        let converter = factory.CreateFormatConverter().map_err(|x| e("converter", x))?;
        converter
            .Initialize(&frame, &GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, None, 0.0, WICBitmapPaletteTypeCustom)
            .map_err(|x| e("converter", x))?;
        let mut pixels = vec![0u8; w as usize * h as usize * 4];
        converter.CopyPixels(std::ptr::null(), w * 4, &mut pixels).map_err(|x| e("pixels", x))?;
        clip::dib_from_bgra(w, h, &pixels).ok_or_else(|| "bad pixel buffer".to_string())
    }
}
