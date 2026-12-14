//! Program icons for `GetIcon` (WP6.8b): the platform-neutral parts.
//!
//! The Win32 side (`win_icon`) asks the shell for a program's image at the
//! requested size and hands over its BGRA pixels; this module turns them
//! into a PNG ([`png_from_bgra`]) and keeps a few answers ([`IconCache`]).
//! A host still checks every PNG it gets (`AppHostIcon`: PNG signature,
//! at most 512 KiB, at most 1024 px): the guest is untrusted.

use std::collections::VecDeque;

/// Sizes a host may ask for inline (`IconImage`); 512 needs the bulk
/// channel, which does not exist yet.
pub const INLINE_SIZES: [u32; 3] = [32, 64, 256];

/// Largest PNG the agent sends (the host's own limit, AppHostIcon).
pub const MAX_ICON_PNG: usize = 512 * 1024;

/// Icons kept, newest last.
const CACHE_ENTRIES: usize = 32;

/// The shell's name for an app key: an exe path as it is, an
/// AppUserModelID (`Package_publisher!App`) through the Apps folder, which
/// gives the package's logo. `None` for a key the shell cannot name.
pub fn shell_name(app_key: &str) -> Option<String> {
    let key = app_key.trim();
    if key.is_empty() || key.len() > 1024 || key.contains('\0') {
        return None;
    }
    let is_path = key.contains('\\') && key.len() > 3 && key.as_bytes()[1] == b':';
    if is_path {
        return Some(key.to_string());
    }
    // A listed program (crate::programs): already the shell's name.
    if key.len() > crate::programs::APPS_FOLDER.len() && key[..crate::programs::APPS_FOLDER.len()].eq_ignore_ascii_case(crate::programs::APPS_FOLDER) {
        return Some(key.to_string());
    }
    if key.contains('!') && !key.contains(['\\', '/']) {
        return Some(format!("shell:AppsFolder\\{key}"));
    }
    None
}

/// Turns premultiplied BGRA (as the shell's bitmaps are) into straight
/// RGBA. Pixels where a colour channel exceeds alpha were not
/// premultiplied (some icons are not), and then the whole image is taken
/// as straight alpha.
pub fn rgba_from_bgra(bgra: &[u8]) -> Vec<u8> {
    let premultiplied = bgra.chunks_exact(4).all(|p| p[0] <= p[3] && p[1] <= p[3] && p[2] <= p[3]);
    let mut out = Vec::with_capacity(bgra.len());
    for p in bgra.chunks_exact(4) {
        let (b, g, r, a) = (p[0], p[1], p[2], p[3]);
        if premultiplied && a != 0 && a != 255 {
            let un = |c: u8| ((c as u32 * 255 + a as u32 / 2) / a as u32).min(255) as u8;
            out.extend_from_slice(&[un(r), un(g), un(b), a]);
        } else if premultiplied && a == 0 {
            out.extend_from_slice(&[0, 0, 0, 0]);
        } else {
            out.extend_from_slice(&[r, g, b, a]);
        }
    }
    out
}

/// True when no pixel is drawn (the shell returns an empty image for an
/// app it cannot find).
pub fn is_blank(bgra: &[u8]) -> bool {
    bgra.chunks_exact(4).all(|p| p[3] == 0)
}

fn crc32(data: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &b in data {
        crc ^= b as u32;
        for _ in 0..8 {
            crc = if crc & 1 != 0 { (crc >> 1) ^ 0xEDB8_8320 } else { crc >> 1 };
        }
    }
    !crc
}

fn adler32(data: &[u8]) -> u32 {
    let (mut a, mut b) = (1u32, 0u32);
    for &x in data {
        a = (a + x as u32) % 65_521;
        b = (b + a) % 65_521;
    }
    (b << 16) | a
}

fn chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
    out.extend_from_slice(&(data.len() as u32).to_be_bytes());
    let start = out.len();
    out.extend_from_slice(kind);
    out.extend_from_slice(data);
    let crc = crc32(&out[start..]);
    out.extend_from_slice(&crc.to_be_bytes());
}

/// A zlib stream of `raw` in stored (uncompressed) deflate blocks. Icons
/// are small: 256² RGBA is 257 KiB, under the 512 KiB cap.
fn zlib_stored(raw: &[u8]) -> Vec<u8> {
    let mut out = vec![0x78, 0x01];
    let mut blocks = raw.chunks(65_535).peekable();
    if blocks.peek().is_none() {
        out.extend_from_slice(&[1, 0, 0, 0xFF, 0xFF]);
    }
    while let Some(block) = blocks.next() {
        out.push(if blocks.peek().is_none() { 1 } else { 0 });
        let len = block.len() as u16;
        out.extend_from_slice(&len.to_le_bytes());
        out.extend_from_slice(&(!len).to_le_bytes());
        out.extend_from_slice(block);
    }
    out.extend_from_slice(&adler32(raw).to_be_bytes());
    out
}

/// An RGBA PNG (8 bits per channel, no filtering) of `width`×`height`
/// BGRA pixels, top row first. `None` if the sizes don't match.
pub fn png_from_bgra(width: u32, height: u32, bgra: &[u8]) -> Option<Vec<u8>> {
    if width == 0 || height == 0 || width > 1024 || height > 1024 || bgra.len() != (width * height * 4) as usize {
        return None;
    }
    let rgba = rgba_from_bgra(bgra);
    let row = width as usize * 4;
    let mut raw = Vec::with_capacity((row + 1) * height as usize);
    for line in rgba.chunks_exact(row) {
        raw.push(0); // filter: none
        raw.extend_from_slice(line);
    }
    let mut out = b"\x89PNG\r\n\x1a\n".to_vec();
    let mut ihdr = Vec::with_capacity(13);
    ihdr.extend_from_slice(&width.to_be_bytes());
    ihdr.extend_from_slice(&height.to_be_bytes());
    ihdr.extend_from_slice(&[8, 6, 0, 0, 0]); // 8-bit RGBA, deflate, no filter, no interlace
    chunk(&mut out, b"IHDR", &ihdr);
    chunk(&mut out, b"IDAT", &zlib_stored(&raw));
    chunk(&mut out, b"IEND", &[]);
    Some(out)
}

/// The last few icons, by (icon id, size).
#[derive(Default)]
pub struct IconCache {
    entries: VecDeque<((u64, u32), Vec<u8>)>,
}

impl IconCache {
    pub fn get(&self, id: u64, size: u32) -> Option<&[u8]> {
        self.entries.iter().find(|(k, _)| *k == (id, size)).map(|(_, v)| v.as_slice())
    }

    pub fn put(&mut self, id: u64, size: u32, png: Vec<u8>) {
        self.entries.retain(|(k, _)| *k != (id, size));
        if self.entries.len() >= CACHE_ENTRIES {
            self.entries.pop_front();
        }
        self.entries.push_back(((id, size), png));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn shell_names() {
        assert_eq!(shell_name(r"c:\windows\explorer.exe").as_deref(), Some(r"c:\windows\explorer.exe"));
        assert_eq!(
            shell_name("Microsoft.WindowsCalculator_8wekyb3d8bbwe!App").as_deref(),
            Some(r"shell:AppsFolder\Microsoft.WindowsCalculator_8wekyb3d8bbwe!App")
        );
        assert_eq!(shell_name(""), None);
        assert_eq!(shell_name("notepad.exe"), None);
        assert_eq!(shell_name("a!b\\..\\c"), None);
        assert_eq!(shell_name("x\0y!z"), None);
        let listed = r"shell:AppsFolder\{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\cmd.exe";
        assert_eq!(shell_name(listed).as_deref(), Some(listed));
        assert_eq!(shell_name(r"shell:AppsFolder\"), None);
    }

    #[test]
    fn unpremultiplies() {
        // Half-transparent red, premultiplied: r = 128 of alpha 128.
        assert_eq!(rgba_from_bgra(&[0, 0, 128, 128]), vec![255, 0, 0, 128]);
        assert_eq!(rgba_from_bgra(&[9, 9, 9, 0]), vec![9, 9, 9, 0], "a channel above alpha: straight alpha");
        assert_eq!(rgba_from_bgra(&[0, 0, 0, 0, 10, 20, 30, 255]), vec![0, 0, 0, 0, 30, 20, 10, 255]);
        // Straight alpha (a channel above alpha somewhere) stays as it is.
        assert_eq!(rgba_from_bgra(&[0, 0, 200, 100, 0, 0, 0, 0]), vec![200, 0, 0, 100, 0, 0, 0, 0]);
        assert!(is_blank(&[1, 2, 3, 0, 4, 5, 6, 0]));
        assert!(!is_blank(&[0, 0, 0, 1]));
    }

    /// Decodes our own stored-block PNG back to RGBA, checking every CRC.
    fn decode(png: &[u8]) -> (u32, u32, Vec<u8>) {
        assert_eq!(&png[..8], b"\x89PNG\r\n\x1a\n");
        let mut i = 8;
        let (mut w, mut h, mut idat) = (0, 0, Vec::new());
        while i < png.len() {
            let len = u32::from_be_bytes(png[i..i + 4].try_into().unwrap()) as usize;
            let kind = &png[i + 4..i + 8];
            let data = &png[i + 8..i + 8 + len];
            let crc = u32::from_be_bytes(png[i + 8 + len..i + 12 + len].try_into().unwrap());
            assert_eq!(crc, crc32(&png[i + 4..i + 8 + len]), "crc of {:?}", std::str::from_utf8(kind));
            match kind {
                b"IHDR" => {
                    w = u32::from_be_bytes(data[0..4].try_into().unwrap());
                    h = u32::from_be_bytes(data[4..8].try_into().unwrap());
                    assert_eq!(&data[8..], &[8, 6, 0, 0, 0]);
                }
                b"IDAT" => idat.extend_from_slice(data),
                _ => {}
            }
            i += 12 + len;
        }
        let mut raw = Vec::new();
        let mut j = 2;
        loop {
            let last = idat[j] & 1 == 1;
            let len = u16::from_le_bytes([idat[j + 1], idat[j + 2]]) as usize;
            assert_eq!(!len as u16, u16::from_le_bytes([idat[j + 3], idat[j + 4]]));
            raw.extend_from_slice(&idat[j + 5..j + 5 + len]);
            j += 5 + len;
            if last {
                break;
            }
        }
        assert_eq!(u32::from_be_bytes(idat[j..j + 4].try_into().unwrap()), adler32(&raw));
        let mut rgba = Vec::new();
        for line in raw.chunks_exact(w as usize * 4 + 1) {
            assert_eq!(line[0], 0);
            rgba.extend_from_slice(&line[1..]);
        }
        (w, h, rgba)
    }

    #[test]
    fn png_round_trips() {
        let (w, h) = (256u32, 256u32);
        let bgra: Vec<u8> = (0..w * h).flat_map(|i| [(i % 7) as u8, (i % 5) as u8, (i % 3) as u8, 255]).collect();
        let png = png_from_bgra(w, h, &bgra).unwrap();
        assert!(png.len() <= MAX_ICON_PNG, "{} bytes", png.len());
        let (dw, dh, rgba) = decode(&png);
        assert_eq!((dw, dh), (w, h));
        assert_eq!(rgba, rgba_from_bgra(&bgra));
        assert_eq!(png_from_bgra(2, 2, &[0; 15]), None);
        assert_eq!(png_from_bgra(0, 0, &[]), None);
        assert_eq!(crc32(b"IEND"), 0xAE42_6082);
    }

    #[test]
    fn cache_keeps_the_newest() {
        let mut c = IconCache::default();
        for id in 0..40u64 {
            c.put(id, 256, vec![id as u8]);
        }
        assert_eq!(c.get(0, 256), None);
        assert_eq!(c.get(39, 256), Some(&[39u8][..]));
        assert_eq!(c.get(39, 32), None);
        c.put(39, 256, vec![1]);
        assert_eq!(c.get(39, 256), Some(&[1u8][..]));
    }
}
