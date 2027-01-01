use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

#[derive(Debug, Clone)]
pub struct ExtractedPreview {
    pub jpeg_bytes: Vec<u8>,
    pub orientation: u16,
    pub original_width: u32,
    pub original_height: u32,
}

#[derive(Debug, Clone, Copy)]
struct EmbeddedJpegCandidate {
    offset: u64,
    length: u64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Endian {
    Little,
    Big,
}

impl Endian {
    fn u16(self, b: &[u8]) -> u16 {
        match self {
            Endian::Little => u16::from_le_bytes([b[0], b[1]]),
            Endian::Big => u16::from_be_bytes([b[0], b[1]]),
        }
    }
    fn u32(self, b: &[u8]) -> u32 {
        match self {
            Endian::Little => u32::from_le_bytes([b[0], b[1], b[2], b[3]]),
            Endian::Big => u32::from_be_bytes([b[0], b[1], b[2], b[3]]),
        }
    }
}

/// Fast (<0.5ms) zero-FFI extractor for embedded EXIF thumbnails and full-size camera previews
/// across Sony ARW, Nikon NEF, Fujifilm RAF, Canon CR2/CR3, DNG, ORF, RW2, and standard JPEGs.
/// Only seeks/reads the tiny embedded JPEG byte ranges — never loads the 50 MB RAW sensor payload!
pub fn extract_embedded_jpeg(path: &Path, want_large_preview: bool) -> Option<ExtractedPreview> {
    let mut file = File::open(path).ok()?;
    let file_len = file.metadata().ok()?.len();
    if file_len < 32 {
        return None;
    }

    let mut head = [0u8; 32];
    file.read_exact(&mut head).ok()?;

    // 1) Standard JPEG (.jpg / .jpeg): read orientation + return file (or embedded thumb)
    if head[0] == 0xFF && head[1] == 0xD8 {
        return extract_from_jpeg(&mut file, file_len, want_large_preview);
    }

    // 2) Fujifilm RAF ("FUJIFILMCCD-RAW ")
    if head.starts_with(b"FUJIFILMCCD-RAW ") && file_len >= 128 {
        return extract_from_fujifilm_raf(&mut file, file_len);
    }

    // 3) TIFF-based RAW containers (Sony ARW/SR2/SRF, Nikon NEF/NRW, Canon CR2, DNG, ORF, RW2, PEF, SRW, 3FR)
    if let Some(endian) = detect_tiff_endian(&head) {
        if let Some(res) = extract_from_tiff(&mut file, file_len, endian, want_large_preview) {
            return Some(res);
        }
    }

    // 4) Fallback (e.g. Canon CR3 / ISO BMFF or exotic RAW): scan first 3 MB for embedded JPEG SOI..EOI
    extract_by_jpeg_scan(&mut file, file_len, want_large_preview)
}

fn detect_tiff_endian(head: &[u8; 32]) -> Option<Endian> {
    let endian = if head[0] == b'I' && head[1] == b'I' {
        Endian::Little
    } else if head[0] == b'M' && head[1] == b'M' {
        Endian::Big
    } else {
        return None;
    };
    let magic = endian.u16(&head[2..4]);
    // 42 = standard TIFF/ARW/NEF/CR2/DNG, 0x0055 = Panasonic RW2, 0x4F52/0x5352 = Olympus ORF
    if matches!(magic, 42 | 0x0055 | 0x4F52 | 0x5352) {
        Some(endian)
    } else {
        None
    }
}

fn extract_from_fujifilm_raf(file: &mut File, file_len: u64) -> Option<ExtractedPreview> {
    let mut header = [0u8; 100];
    file.seek(SeekFrom::Start(0)).ok()?;
    file.read_exact(&mut header).ok()?;
    let jpeg_off = u32::from_be_bytes([header[84], header[85], header[86], header[87]]) as u64;
    let jpeg_len = u32::from_be_bytes([header[88], header[89], header[90], header[91]]) as u64;
    if jpeg_off > 0 && jpeg_len >= 1024 && jpeg_off + jpeg_len <= file_len && jpeg_len <= 16 * 1024 * 1024 {
        let mut buf = vec![0u8; jpeg_len as usize];
        file.seek(SeekFrom::Start(jpeg_off)).ok()?;
        file.read_exact(&mut buf).ok()?;
        if buf.len() >= 4 && buf[0] == 0xFF && buf[1] == 0xD8 {
            let ori = parse_jpeg_exif_orientation(&buf).unwrap_or(1);
            let (w, h) = parse_jpeg_sof_dimensions(&buf).unwrap_or((0, 0));
            return Some(ExtractedPreview {
                jpeg_bytes: buf,
                orientation: ori,
                original_width: w,
                original_height: h,
            });
        }
    }
    None
}

fn extract_from_jpeg(file: &mut File, file_len: u64, _want_large_preview: bool) -> Option<ExtractedPreview> {
    if file_len > 25 * 1024 * 1024 {
        return None;
    }
    file.seek(SeekFrom::Start(0)).ok()?;
    let mut buf = Vec::with_capacity(file_len as usize);
    file.read_to_end(&mut buf).ok()?;
    let ori = parse_jpeg_exif_orientation(&buf).unwrap_or(1);
    let (w, h) = parse_jpeg_sof_dimensions(&buf).unwrap_or((0, 0));
    Some(ExtractedPreview {
        jpeg_bytes: buf,
        orientation: ori,
        original_width: w,
        original_height: h,
    })
}

fn extract_from_tiff(
    file: &mut File,
    file_len: u64,
    endian: Endian,
    want_large_preview: bool,
) -> Option<ExtractedPreview> {
    let mut head = [0u8; 8];
    file.seek(SeekFrom::Start(0)).ok()?;
    file.read_exact(&mut head).ok()?;
    let first_ifd = endian.u32(&head[4..8]) as u64;

    let mut orientation: u16 = 1;
    let mut max_w: u32 = 0;
    let mut max_h: u32 = 0;
    let mut candidates: Vec<EmbeddedJpegCandidate> = Vec::new();
    let mut visited_ifds: Vec<u64> = Vec::new();
    let mut ifd_queue: Vec<u64> = Vec::new();

    if first_ifd >= 8 && first_ifd < file_len {
        ifd_queue.push(first_ifd);
    }

    let mut ifd_steps = 0;
    while let Some(ifd_off) = ifd_queue.pop() {
        if ifd_steps >= 24 || visited_ifds.contains(&ifd_off) || ifd_off + 2 > file_len {
            continue;
        }
        visited_ifds.push(ifd_off);
        ifd_steps += 1;

        if file.seek(SeekFrom::Start(ifd_off)).is_err() {
            continue;
        }
        let mut cnt_buf = [0u8; 2];
        if file.read_exact(&mut cnt_buf).is_err() {
            continue;
        }
        let entry_count = endian.u16(&cnt_buf) as usize;
        if entry_count == 0 || entry_count > 512 {
            continue;
        }
        let table_bytes = entry_count * 12 + 4;
        if ifd_off + 2 + table_bytes as u64 > file_len {
            continue;
        }
        let mut table = vec![0u8; table_bytes];
        if file.read_exact(&mut table).is_err() {
            continue;
        }

        let mut jpg_off: Option<u64> = None;
        let mut jpg_len: Option<u64> = None;
        let mut strip_off: Option<u64> = None;
        let mut strip_len: Option<u64> = None;
        let mut compression: u16 = 0;

        for i in 0..entry_count {
            let e = &table[i * 12..(i + 1) * 12];
            let tag = endian.u16(&e[0..2]);
            let field_type = endian.u16(&e[2..4]);
            let count = endian.u32(&e[4..8]);
            let val_u32 = endian.u32(&e[8..12]);
            let val_u16 = endian.u16(&e[8..10]);

            match tag {
                0x0100 => {
                    let w = if field_type == 3 { val_u16 as u32 } else { val_u32 };
                    if w > max_w && w < 30_000 { max_w = w; }
                }
                0x0101 => {
                    let h = if field_type == 3 { val_u16 as u32 } else { val_u32 };
                    if h > max_h && h < 30_000 { max_h = h; }
                }
                0x0103 => {
                    compression = val_u16;
                }
                0x0112 => {
                    // Orientation from IFD0 (or first non-default)
                    if (1..=8).contains(&val_u16) && (ifd_off == first_ifd || orientation == 1) {
                        orientation = val_u16;
                    }
                }
                0x0201 => jpg_off = Some(val_u32 as u64),
                0x0202 => jpg_len = Some(val_u32 as u64),
                0x0111 if count == 1 => strip_off = Some(val_u32 as u64),
                0x0117 if count == 1 => strip_len = Some(val_u32 as u64),
                0x014A => {
                    // SubIFDs (may be 1 inline offset or array of offsets)
                    if count == 1 {
                        let sub = val_u32 as u64;
                        if sub >= 8 && sub < file_len {
                            ifd_queue.push(sub);
                        }
                    } else if count > 1 && count <= 16 {
                        let arr_off = val_u32 as u64;
                        let arr_bytes = (count as usize) * 4;
                        if arr_off + arr_bytes as u64 <= file_len {
                            let mut abuf = vec![0u8; arr_bytes];
                            if file.seek(SeekFrom::Start(arr_off)).is_ok() && file.read_exact(&mut abuf).is_ok() {
                                for k in 0..(count as usize) {
                                    let sub = endian.u32(&abuf[k * 4..(k + 1) * 4]) as u64;
                                    if sub >= 8 && sub < file_len {
                                        ifd_queue.push(sub);
                                    }
                                }
                            }
                        }
                    }
                }
                0x8769 => {
                    // ExifIFD (contains ExifImageWidth / ExifImageHeight)
                    let exif_off = val_u32 as u64;
                    if exif_off >= 8 && exif_off < file_len {
                        ifd_queue.push(exif_off);
                    }
                }
                0xA002 => {
                    let w = if field_type == 3 { val_u16 as u32 } else { val_u32 };
                    if w > max_w && w < 30_000 { max_w = w; }
                }
                0xA003 => {
                    let h = if field_type == 3 { val_u16 as u32 } else { val_u32 };
                    if h > max_h && h < 30_000 { max_h = h; }
                }
                _ => {}
            }
        }

        if let (Some(off), Some(len)) = (jpg_off, jpg_len) {
            if len >= 2_000 && len <= 12 * 1024 * 1024 && off + len <= file_len {
                candidates.push(EmbeddedJpegCandidate { offset: off, length: len });
            }
        }
        if let (Some(off), Some(len)) = (strip_off, strip_len) {
            // Compression 6/7 = JPEG or unknown strip that starts with FF D8
            if (compression == 6 || compression == 7 || compression == 0)
                && len >= 4_000
                && len <= 12 * 1024 * 1024
                && off + len <= file_len
            {
                candidates.push(EmbeddedJpegCandidate { offset: off, length: len });
            }
        }

        let next_ifd = endian.u32(&table[entry_count * 12..entry_count * 12 + 4]) as u64;
        if next_ifd >= 8 && next_ifd < file_len {
            ifd_queue.push(next_ifd);
        }
    }

    // Filter to genuinely valid JPEG SOI candidates (FF D8 FF)
    let mut valid: Vec<EmbeddedJpegCandidate> = Vec::new();
    for c in candidates {
        if file.seek(SeekFrom::Start(c.offset)).is_ok() {
            let mut sig = [0u8; 3];
            if file.read_exact(&mut sig).is_ok() && sig[0] == 0xFF && sig[1] == 0xD8 && sig[2] == 0xFF {
                valid.push(c);
            }
        }
    }

    if valid.is_empty() {
        return None;
    }

    valid.sort_by_key(|c| c.length);
    let chosen = if want_large_preview {
        *valid.last()?
    } else {
        // For sidebar thumbnails, pick the smallest JPEG >= 6 KB (typically 160x120 or 320x240, ~10-40 KB)
        valid.iter().copied().find(|c| c.length >= 6_000).unwrap_or(valid[0])
    };

    let mut jpeg = vec![0u8; chosen.length as usize];
    file.seek(SeekFrom::Start(chosen.offset)).ok()?;
    file.read_exact(&mut jpeg).ok()?;

    // If dimensions weren't found in TIFF IFDs, inspect the JPEG SOF marker
    if max_w == 0 || max_h == 0 {
        if let Some((jw, jh)) = parse_jpeg_sof_dimensions(&jpeg) {
            max_w = jw;
            max_h = jh;
        }
    }

    Some(ExtractedPreview {
        jpeg_bytes: jpeg,
        orientation,
        original_width: max_w,
        original_height: max_h,
    })
}

/// Fallback scanner for ISO BMFF (Canon CR3) or exotic containers: finds embedded JPEG SOI..EOI in first 4 MB.
fn extract_by_jpeg_scan(file: &mut File, file_len: u64, want_large_preview: bool) -> Option<ExtractedPreview> {
    let scan_len = file_len.min(4 * 1024 * 1024) as usize;
    file.seek(SeekFrom::Start(0)).ok()?;
    let mut data = vec![0u8; scan_len];
    file.read_exact(&mut data).ok()?;

    let mut slices: Vec<(usize, usize)> = Vec::new();
    let mut i = 0;
    while i + 4 < data.len() {
        if data[i] == 0xFF && data[i + 1] == 0xD8 && data[i + 2] == 0xFF && matches!(data[i + 3], 0xE0 | 0xE1 | 0xDB | 0xC0) {
            let start = i;
            let mut j = i + 4;
            while j + 1 < data.len() {
                if data[j] == 0xFF && data[j + 1] == 0xD9 {
                    let end = j + 2;
                    if end - start >= 4_000 {
                        slices.push((start, end));
                    }
                    i = end;
                    break;
                }
                j += 1;
            }
            if j + 1 >= data.len() {
                break;
            }
        } else {
            i += 1;
        }
    }

    if slices.is_empty() {
        return None;
    }
    slices.sort_by_key(|(s, e)| e - s);
    let (s, e) = if want_large_preview {
        *slices.last()?
    } else {
        slices[0]
    };
    let jpeg = data[s..e].to_vec();
    let ori = parse_jpeg_exif_orientation(&jpeg).unwrap_or(1);
    let (w, h) = parse_jpeg_sof_dimensions(&jpeg).unwrap_or((0, 0));
    Some(ExtractedPreview {
        jpeg_bytes: jpeg,
        orientation: ori,
        original_width: w,
        original_height: h,
    })
}

fn parse_jpeg_sof_dimensions(jpeg: &[u8]) -> Option<(u32, u32)> {
    let mut i = 2;
    while i + 9 < jpeg.len() {
        if jpeg[i] != 0xFF {
            i += 1;
            continue;
        }
        while i < jpeg.len() && jpeg[i] == 0xFF {
            i += 1;
        }
        if i >= jpeg.len() {
            break;
        }
        let marker = jpeg[i];
        i += 1;
        if marker == 0xD9 || marker == 0xDA {
            break;
        }
        if i + 2 > jpeg.len() {
            break;
        }
        let seg_len = u16::from_be_bytes([jpeg[i], jpeg[i + 1]]) as usize;
        if seg_len < 2 || i + seg_len > jpeg.len() {
            break;
        }
        if matches!(marker, 0xC0 | 0xC1 | 0xC2) && seg_len >= 7 {
            let h = u16::from_be_bytes([jpeg[i + 3], jpeg[i + 4]]) as u32;
            let w = u16::from_be_bytes([jpeg[i + 5], jpeg[i + 6]]) as u32;
            return Some((w, h));
        }
        i += seg_len;
    }
    None
}

fn parse_jpeg_exif_orientation(jpeg: &[u8]) -> Option<u16> {
    let mut i = 2;
    while i + 4 < jpeg.len() {
        if jpeg[i] != 0xFF {
            break;
        }
        let marker = jpeg[i + 1];
        i += 2;
        if marker == 0xD9 || marker == 0xDA {
            break;
        }
        let seg_len = u16::from_be_bytes([jpeg[i], jpeg[i + 1]]) as usize;
        if seg_len < 2 || i + seg_len > jpeg.len() {
            break;
        }
        if marker == 0xE1 && seg_len > 16 && &jpeg[i + 2..i + 8] == b"Exif\0\0" {
            let tiff = &jpeg[i + 8..i + seg_len];
            if tiff.len() >= 14 {
                let endian = if &tiff[0..2] == b"II" {
                    Endian::Little
                } else if &tiff[0..2] == b"MM" {
                    Endian::Big
                } else {
                    return None;
                };
                let ifd0 = endian.u32(&tiff[4..8]) as usize;
                if ifd0 + 2 <= tiff.len() {
                    let count = endian.u16(&tiff[ifd0..ifd0 + 2]) as usize;
                    for k in 0..count {
                        let off = ifd0 + 2 + k * 12;
                        if off + 12 > tiff.len() {
                            break;
                        }
                        if endian.u16(&tiff[off..off + 2]) == 0x0112 {
                            let ori = endian.u16(&tiff[off + 8..off + 10]);
                            if (1..=8).contains(&ori) {
                                return Some(ori);
                            }
                        }
                    }
                }
            }
        }
        i += seg_len;
    }
    None
}
