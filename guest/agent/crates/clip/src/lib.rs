//! Clipboard bridging, sans-IO (docs/06 "Session agent: clipboard").
//!
//! WP4.5a, Mac → Windows: [`check`] turns a host's `ClipboardData` into what
//! the session agent puts on the Windows clipboard, or refuses it. The host
//! is trusted more than the guest, but the message still crosses a process
//! boundary and a frame decoder, so every field is checked: nothing here
//! panics on any input. [`dib_from_bgra`] builds the `CF_DIB` for an image
//! that WIC decoded. Win32 lives in the session crate (`win_clipboard`).

use proto::v1::{ClipboardData, DataFormat};

/// Most items in one `ClipboardData`.
pub const MAX_ITEMS: usize = 4;
/// Largest text item, UTF-8 bytes.
pub const MAX_TEXT: usize = 512 * 1024;
/// Largest PNG item.
pub const MAX_PNG: usize = 768 * 1024;
/// All items together: one control frame (1 MiB) with room for the envelope.
pub const MAX_TOTAL: usize = 960 * 1024;
/// Largest decoded image side, and pixel count (a 32-bit DIB of 32 MP is 128 MiB).
pub const MAX_SIDE: u32 = 16384;
pub const MAX_PIXELS: u64 = 32 * 1024 * 1024;

const PNG_SIGNATURE: [u8; 8] = [0x89, b'P', b'N', b'G', b'\r', b'\n', 0x1a, b'\n'];
/// The last chunk of every PNG: length 0, "IEND", its CRC.
const PNG_IEND: [u8; 12] = [0, 0, 0, 0, b'I', b'E', b'N', b'D', 0xAE, 0x42, 0x60, 0x82];

/// What goes on the Windows clipboard.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Content {
    pub serial: u64,
    /// `CF_UNICODETEXT`: UTF-16, CRLF line endings, NUL-terminated.
    pub text: Option<Vec<u16>>,
    /// The registered `PNG` format, and the source of `CF_DIB`.
    pub png: Option<Vec<u8>>,
}

impl Content {
    /// For the log: what was set, never the data itself.
    pub fn describe(&self) -> String {
        let mut parts = Vec::new();
        if let Some(t) = &self.text {
            parts.push(format!("text ({} UTF-16 units)", t.len().saturating_sub(1)));
        }
        if let Some(p) = &self.png {
            parts.push(format!("image ({} KiB PNG)", p.len().div_ceil(1024)));
        }
        format!("clipboard {}: {}", self.serial, parts.join(" + "))
    }
}

/// Checks a host's `ClipboardData` (docs/06): serial ≠ 0, 1–4 items, each
/// format once, only TEXT and PNG, size caps, valid UTF-8, a whole PNG.
pub fn check(msg: &ClipboardData) -> Result<Content, String> {
    if msg.serial == 0 {
        return Err("serial 0".into());
    }
    if msg.items.is_empty() {
        return Err("no items".into());
    }
    if msg.items.len() > MAX_ITEMS {
        return Err(format!("{} items (at most {MAX_ITEMS})", msg.items.len()));
    }
    let total: usize = msg.items.iter().map(|i| i.data.len()).sum();
    if total > MAX_TOTAL {
        return Err(format!("{total} bytes (at most {MAX_TOTAL})"));
    }
    let mut content = Content { serial: msg.serial, text: None, png: None };
    for item in &msg.items {
        match DataFormat::try_from(item.format) {
            Ok(DataFormat::Text) => {
                if content.text.is_some() {
                    return Err("text twice".into());
                }
                if item.data.len() > MAX_TEXT {
                    return Err(format!("text of {} bytes (at most {MAX_TEXT})", item.data.len()));
                }
                let s = std::str::from_utf8(&item.data).map_err(|_| "text is not UTF-8".to_string())?;
                content.text = Some(windows_text(s));
            }
            Ok(DataFormat::Png) => {
                if content.png.is_some() {
                    return Err("image twice".into());
                }
                if item.data.len() > MAX_PNG {
                    return Err(format!("image of {} bytes (at most {MAX_PNG})", item.data.len()));
                }
                if !is_whole_png(&item.data) {
                    return Err("image is not a whole PNG".into());
                }
                content.png = Some(item.data.clone());
            }
            Ok(other) => return Err(format!("format {} not supported", other.as_str_name())),
            Err(_) => return Err(format!("unknown format {}", item.format)),
        }
    }
    Ok(content)
}

/// `CF_UNICODETEXT` for `s`: cut at the first NUL, every line ending
/// (`\r\n`, lone `\n`, lone `\r`) as CRLF, UTF-16, NUL-terminated.
pub fn windows_text(s: &str) -> Vec<u16> {
    let s = s.split('\0').next().unwrap_or("");
    let mut out = Vec::with_capacity(s.len() + s.len() / 16 + 1);
    let mut chars = s.chars().peekable();
    while let Some(c) = chars.next() {
        match c {
            '\r' => {
                if chars.peek() == Some(&'\n') {
                    chars.next();
                }
                out.extend_from_slice(&[0x0D, 0x0A]);
            }
            '\n' => out.extend_from_slice(&[0x0D, 0x0A]),
            c => {
                let mut buf = [0u16; 2];
                out.extend_from_slice(c.encode_utf16(&mut buf));
            }
        }
    }
    out.push(0);
    out
}

/// A PNG signature at the start and the `IEND` chunk at the end.
pub fn is_whole_png(data: &[u8]) -> bool {
    data.len() >= PNG_SIGNATURE.len() + PNG_IEND.len() && data.starts_with(&PNG_SIGNATURE) && data.ends_with(&PNG_IEND)
}

/// Whether a decoded image of this size may become a DIB.
pub fn image_size_ok(width: u32, height: u32) -> bool {
    width > 0 && height > 0 && width <= MAX_SIDE && height <= MAX_SIDE && u64::from(width) * u64::from(height) <= MAX_PIXELS
}

/// A `CF_DIB` (packed `BITMAPINFOHEADER` + pixels, bottom-up, 32 bits per
/// pixel, `BI_RGB`) from top-down BGRA rows of `width * 4` bytes. `None`
/// when the size is refused or `bgra` is not exactly that long.
pub fn dib_from_bgra(width: u32, height: u32, bgra: &[u8]) -> Option<Vec<u8>> {
    if !image_size_ok(width, height) {
        return None;
    }
    let stride = width as usize * 4;
    if bgra.len() != stride * height as usize {
        return None;
    }
    let mut out = Vec::with_capacity(40 + bgra.len());
    out.extend_from_slice(&40u32.to_le_bytes()); // biSize
    out.extend_from_slice(&(width as i32).to_le_bytes()); // biWidth
    out.extend_from_slice(&(height as i32).to_le_bytes()); // biHeight > 0: bottom-up
    out.extend_from_slice(&1u16.to_le_bytes()); // biPlanes
    out.extend_from_slice(&32u16.to_le_bytes()); // biBitCount
    out.extend_from_slice(&0u32.to_le_bytes()); // biCompression = BI_RGB
    out.extend_from_slice(&(bgra.len() as u32).to_le_bytes()); // biSizeImage
    out.extend_from_slice(&2835i32.to_le_bytes()); // 72 dpi
    out.extend_from_slice(&2835i32.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes()); // biClrUsed
    out.extend_from_slice(&0u32.to_le_bytes()); // biClrImportant
    for row in bgra.chunks_exact(stride).rev() {
        out.extend_from_slice(row);
    }
    Some(out)
}

/// The Windows clipboard sequence numbers this agent wrote itself, so the
/// Windows → Mac direction (WP4.5b) never sends a Mac copy back (echo).
#[derive(Debug, Default)]
pub struct OwnWrites {
    last: Option<u32>,
}

impl OwnWrites {
    /// After a successful write: `GetClipboardSequenceNumber()`.
    pub fn wrote(&mut self, sequence: u32) {
        self.last = Some(sequence);
    }

    /// Whether a clipboard change with this sequence number is our own.
    pub fn is_own(&self, sequence: u32) -> bool {
        self.last == Some(sequence)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use proto::v1::ClipboardItem;

    fn item(format: DataFormat, data: &[u8]) -> ClipboardItem {
        ClipboardItem { format: format as i32, data: data.to_vec() }
    }

    fn msg(items: Vec<ClipboardItem>) -> ClipboardData {
        ClipboardData { serial: 7, items }
    }

    fn png(body: usize) -> Vec<u8> {
        let mut p = PNG_SIGNATURE.to_vec();
        p.extend(std::iter::repeat_n(0x55, body));
        p.extend_from_slice(&PNG_IEND);
        p
    }

    fn utf16(s: &str) -> Vec<u16> {
        let mut v: Vec<u16> = s.encode_utf16().collect();
        v.push(0);
        v
    }

    #[test]
    fn text_becomes_crlf_utf16() {
        let c = check(&msg(vec![item(DataFormat::Text, "a\nb\r\nc\rd\n\ne – ünï 😀".as_bytes())])).unwrap();
        assert_eq!(c.serial, 7);
        assert_eq!(c.text.unwrap(), utf16("a\r\nb\r\nc\r\nd\r\n\r\ne – ünï 😀"));
        assert_eq!(c.png, None);
    }

    #[test]
    fn text_is_cut_at_nul_and_may_be_empty() {
        assert_eq!(windows_text("ab\0cd"), utf16("ab"));
        assert_eq!(windows_text(""), vec![0]);
        assert_eq!(windows_text("\r"), utf16("\r\n"));
        assert_eq!(windows_text("x\r\r\ny"), utf16("x\r\n\r\ny"));
    }

    #[test]
    fn text_and_image_together() {
        let p = png(100);
        let c = check(&msg(vec![item(DataFormat::Png, &p), item(DataFormat::Text, b"hi")])).unwrap();
        assert_eq!(c.png.as_deref(), Some(&p[..]));
        assert_eq!(c.text.unwrap(), utf16("hi"));
        assert_eq!(check(&msg(vec![item(DataFormat::Png, &p)])).unwrap().describe(), "clipboard 7: image (1 KiB PNG)");
    }

    #[test]
    fn refusals() {
        let refused = |m: ClipboardData| check(&m).unwrap_err();
        assert_eq!(refused(ClipboardData { serial: 0, items: vec![item(DataFormat::Text, b"x")] }), "serial 0");
        assert_eq!(refused(msg(vec![])), "no items");
        assert!(refused(msg(vec![item(DataFormat::Text, b"x"); 5])).contains("5 items"));
        assert_eq!(refused(msg(vec![item(DataFormat::Text, b"x"), item(DataFormat::Text, b"y")])), "text twice");
        assert_eq!(refused(msg(vec![item(DataFormat::Png, &png(1)), item(DataFormat::Png, &png(1))])), "image twice");
        assert_eq!(refused(msg(vec![item(DataFormat::Text, &[0xff, 0xfe])])), "text is not UTF-8");
        assert_eq!(refused(msg(vec![item(DataFormat::Png, b"not a png at all, really")])), "image is not a whole PNG");
        let mut cut = png(50);
        cut.truncate(cut.len() - 1);
        assert_eq!(refused(msg(vec![item(DataFormat::Png, &cut)])), "image is not a whole PNG");
        assert_eq!(refused(msg(vec![item(DataFormat::Html, b"<b>")])), "format DATA_FORMAT_HTML not supported");
        assert_eq!(refused(msg(vec![item(DataFormat::Unspecified, b"x")])), "format DATA_FORMAT_UNSPECIFIED not supported");
        assert_eq!(refused(msg(vec![ClipboardItem { format: 99, data: vec![1] }])), "unknown format 99");
    }

    #[test]
    fn size_caps() {
        let text = vec![b'a'; MAX_TEXT];
        assert!(check(&msg(vec![item(DataFormat::Text, &text)])).is_ok());
        let over = vec![b'a'; MAX_TEXT + 1];
        assert!(check(&msg(vec![item(DataFormat::Text, &over)])).err().is_some_and(|e| e.contains("text of")));
        let big = png(MAX_PNG - 19);
        assert!(check(&msg(vec![item(DataFormat::Png, &big)])).err().is_some_and(|e| e.contains("image of")));
        let ok = png(MAX_PNG - 20);
        assert_eq!(ok.len(), MAX_PNG);
        assert!(check(&msg(vec![item(DataFormat::Png, &ok)])).is_ok());
        // Each under its cap, together over the frame budget.
        assert!(check(&msg(vec![item(DataFormat::Png, &ok), item(DataFormat::Text, &text)])).err().is_some_and(|e| e.contains("at most 983040")));
    }

    #[test]
    fn dib_is_bottom_up_32_bit() {
        // 2×2: top row blue, red; bottom row green, white (BGRA).
        let px = [255, 0, 0, 255, 0, 0, 255, 255, 0, 255, 0, 255, 255, 255, 255, 255];
        let dib = dib_from_bgra(2, 2, &px).unwrap();
        assert_eq!(dib.len(), 40 + 16);
        assert_eq!(&dib[0..4], &40u32.to_le_bytes());
        assert_eq!(&dib[4..8], &2i32.to_le_bytes());
        assert_eq!(&dib[8..12], &2i32.to_le_bytes());
        assert_eq!(&dib[14..16], &32u16.to_le_bytes());
        assert_eq!(&dib[40..48], &px[8..16], "bottom row first");
        assert_eq!(&dib[48..56], &px[0..8]);
        assert_eq!(dib_from_bgra(2, 2, &px[..15]), None);
        assert_eq!(dib_from_bgra(0, 2, &[]), None);
        assert!(!image_size_ok(MAX_SIDE + 1, 1));
        assert!(!image_size_ok(8193, 4097));
        assert!(image_size_ok(8192, 4096));
    }

    #[test]
    fn own_writes_are_recognised() {
        let mut w = OwnWrites::default();
        assert!(!w.is_own(5));
        w.wrote(5);
        assert!(w.is_own(5));
        assert!(!w.is_own(6));
    }
}
