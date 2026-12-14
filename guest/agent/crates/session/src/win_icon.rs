//! The Win32 side of `GetIcon` (WP6.8b): the shell's image of a program.
//!
//! `IShellItemImageFactory::GetImage` with `SIIGBF_ICONONLY` gives an exe's
//! own icon for a path and the package logo for `shell:AppsFolder\<AUMID>`
//! ([`crate::icon::shell_name`]), at the size asked, as a 32-bit bitmap
//! with alpha. Shell extensions run in-process and may hang, so the work
//! runs on its own STA thread and the agent waits at most [`TIMEOUT`].

use std::sync::mpsc;
use std::time::Duration;

use windows::core::HSTRING;
use windows::Win32::Foundation::SIZE;
use windows::Win32::Graphics::Gdi::{DeleteObject, GetDC, GetDIBits, GetObjectW, ReleaseDC, BITMAP, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS, HGDIOBJ};
use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_APARTMENTTHREADED, COINIT_DISABLE_OLE1DDE};
use windows::Win32::UI::Shell::{IShellItemImageFactory, SHCreateItemFromParsingName, SIIGBF_ICONONLY};

use crate::icon::{is_blank, png_from_bgra, shell_name};

/// Longest wait for the shell.
pub const TIMEOUT: Duration = Duration::from_secs(3);

/// The program's icon for `app_key` as a `size`×`size` PNG.
pub fn icon_png(app_key: &str, size: u32) -> Result<Vec<u8>, String> {
    let name = shell_name(app_key).ok_or_else(|| "the shell cannot name this program".to_string())?;
    let (tx, rx) = mpsc::channel();
    std::thread::Builder::new()
        .name("icon".into())
        .spawn(move || {
            let _ = tx.send(on_sta(&name, size));
        })
        .map_err(|e| format!("icon thread: {e}"))?;
    rx.recv_timeout(TIMEOUT).map_err(|_| "the shell did not answer in time".to_string())?
}

fn on_sta(name: &str, size: u32) -> Result<Vec<u8>, String> {
    let hr = unsafe { CoInitializeEx(None, COINIT_APARTMENTTHREADED | COINIT_DISABLE_OLE1DDE) };
    if hr.is_err() {
        return Err(format!("CoInitializeEx: {hr:?}"));
    }
    let result = image(name, size);
    unsafe { CoUninitialize() };
    result
}

fn image(name: &str, size: u32) -> Result<Vec<u8>, String> {
    let factory: IShellItemImageFactory = unsafe { SHCreateItemFromParsingName(&HSTRING::from(name), None) }.map_err(|e| format!("no shell item: {e}"))?;
    let side = size as i32;
    let bitmap = unsafe { factory.GetImage(SIZE { cx: side, cy: side }, SIIGBF_ICONONLY) }.map_err(|e| format!("GetImage: {e}"))?;
    let object = HGDIOBJ(bitmap.0);
    let pixels = bgra_pixels(object);
    unsafe {
        let _ = DeleteObject(object);
    }
    let (w, h, bgra) = pixels?;
    let bgra = centred(w, h, size, &bgra)?;
    if is_blank(&bgra) {
        return Err("the shell gave an empty image".into());
    }
    png_from_bgra(size, size, &bgra).ok_or_else(|| "could not encode the icon".to_string())
}

/// The bitmap's pixels, top row first, as BGRA.
fn bgra_pixels(object: HGDIOBJ) -> Result<(u32, u32, Vec<u8>), String> {
    let mut bm = BITMAP::default();
    let got = unsafe { GetObjectW(object, std::mem::size_of::<BITMAP>() as i32, Some((&mut bm as *mut BITMAP).cast())) };
    if got == 0 || bm.bmWidth <= 0 || bm.bmHeight <= 0 || bm.bmWidth > 1024 || bm.bmHeight > 1024 {
        return Err("unusable bitmap".into());
    }
    let (w, h) = (bm.bmWidth as u32, bm.bmHeight as u32);
    let mut info = BITMAPINFO::default();
    info.bmiHeader = BITMAPINFOHEADER {
        biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
        biWidth: w as i32,
        biHeight: -(h as i32), // top-down
        biPlanes: 1,
        biBitCount: 32,
        biCompression: BI_RGB.0,
        ..Default::default()
    };
    let mut buf = vec![0u8; (w * h * 4) as usize];
    let dc = unsafe { GetDC(None) };
    let lines = unsafe { GetDIBits(dc, windows::Win32::Graphics::Gdi::HBITMAP(object.0), 0, h, Some(buf.as_mut_ptr().cast()), &mut info, DIB_RGB_COLORS) };
    unsafe { ReleaseDC(None, dc) };
    if lines != h as i32 {
        return Err("GetDIBits failed".into());
    }
    Ok((w, h, buf))
}

/// `w`×`h` BGRA placed in the middle of a transparent `size`×`size` square
/// (the shell keeps the aspect ratio).
fn centred(w: u32, h: u32, size: u32, bgra: &[u8]) -> Result<Vec<u8>, String> {
    if w == size && h == size {
        return Ok(bgra.to_vec());
    }
    if w > size || h > size {
        return Err(format!("the shell gave {w}x{h} for {size}"));
    }
    let mut out = vec![0u8; (size * size * 4) as usize];
    let (x0, y0) = ((size - w) / 2, (size - h) / 2);
    for y in 0..h {
        let src = (y * w * 4) as usize;
        let dst = (((y + y0) * size + x0) * 4) as usize;
        out[dst..dst + (w * 4) as usize].copy_from_slice(&bgra[src..src + (w * 4) as usize]);
    }
    Ok(out)
}
