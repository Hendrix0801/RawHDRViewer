use chrono::{DateTime, Datelike, Local, Timelike};
use serde::Serialize;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs;
use std::path::PathBuf;
use std::time::UNIX_EPOCH;

pub const RAW_EXTENSIONS: &[&str] = &[
    "arw", "srf", "sr2", "dng", "cr2", "cr3", "nef", "nrw",
    "raf", "orf", "rw2", "pef", "srw", "3fr", "fff", "iiq", "raw", "rwl",
];

pub const FALLBACK_IMAGE_EXTENSIONS: &[&str] = &[
    "hif", "heic", "heif", "avif", "jpg", "jpeg", "png", "tif", "tiff", "exr", "webp",
];

const IGNORED_DIR_NAMES: &[&str] = &[
    "system volume information",
    "$recycle.bin",
    "avf_info",
    "private",
    "mp_root",
    "misc",
    "backups.backupdb",
    "node_modules",
    "deriveddata",
    ".build",
    "library",
    "applications",
    "__macosx",
    "lost+found",
    "trash",
    "trashes",
];

const GENERIC_CONTAINER_NAMES: &[&str] = &[
    "raw", "raws", "arw", "nef", "raf", "cr2", "cr3", "dng", "orf", "rw2",
    "originals", "original", "photo", "photos", "dcim", "原图", "底片", "原始",
];

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderDto {
    pub id: String,
    pub raw_folder_name: String,
    pub display_title: String,
    pub subtitle: Option<String>,
    pub photo_count: usize,
    pub sort_key: String,
    pub modified_unix: i64,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PhotoDto {
    pub id: String,
    pub name: String,
    pub ext: String,
    pub size_bytes: u64,
    pub modified_unix: i64,
    pub is_raw: bool,
}

#[derive(Debug, Clone)]
pub struct IndexedPhoto {
    pub dto: PhotoDto,
    pub full_path: PathBuf,
}

#[derive(Debug, Clone)]
pub struct PhotoLibraryIndex {
    pub folders: Vec<FolderDto>,
    pub folder_photos: HashMap<String, Vec<PhotoDto>>,
    pub photo_by_id: HashMap<String, IndexedPhoto>,
    pub total_photos: usize,
}

pub fn fnv1a_hex(input: &str) -> String {
    let mut hash: u64 = 0xcbf29ce484222325;
    for b in input.as_bytes() {
        hash ^= *b as u64;
        hash = hash.wrapping_mul(0x100000001b3);
    }
    format!("{:016x}", hash)
}

pub fn scan_roots(roots: &[PathBuf], max_depth: usize) -> PhotoLibraryIndex {
    let ignored: HashSet<&str> = IGNORED_DIR_NAMES.iter().copied().collect();
    let raw_exts: HashSet<&str> = RAW_EXTENSIONS.iter().copied().collect();
    let img_exts: HashSet<&str> = FALLBACK_IMAGE_EXTENSIONS.iter().copied().collect();

    let mut raw_entries: Vec<(FolderDto, Vec<IndexedPhoto>)> = Vec::new();
    let mut fallback_entries: Vec<(FolderDto, Vec<IndexedPhoto>)> = Vec::new();

    for root in roots {
        if !root.is_dir() {
            continue;
        }
        let mut queue: VecDeque<(PathBuf, Vec<String>, usize)> = VecDeque::new();
        queue.push_back((root.clone(), Vec::new(), 0));
        let mut visited = 0usize;

        while let Some((dir, rel, depth)) = queue.pop_front() {
            if visited >= 6000 {
                break;
            }
            visited += 1;

            let Ok(read_dir) = fs::read_dir(&dir) else {
                continue;
            };

            let mut raw_files: Vec<(PathBuf, String, String, u64, i64)> = Vec::new();
            let mut img_files: Vec<(PathBuf, String, String, u64, i64)> = Vec::new();
            let mut child_dirs: Vec<(PathBuf, String)> = Vec::new();

            for entry in read_dir.flatten() {
                let name = entry.file_name().to_string_lossy().into_owned();
                if name.starts_with('.') {
                    continue;
                }
                let Ok(ft) = entry.file_type() else {
                    continue;
                };
                if ft.is_symlink() {
                    continue;
                }
                let path = entry.path();
                if ft.is_dir() {
                    if !ignored.contains(name.to_lowercase().as_str()) && depth < max_depth {
                        child_dirs.push((path, name));
                    }
                    continue;
                }
                if !ft.is_file() {
                    continue;
                }
                let ext = path
                    .extension()
                    .and_then(|e| e.to_str())
                    .unwrap_or("")
                    .to_lowercase();
                if ext.is_empty() {
                    continue;
                }
                let is_raw = raw_exts.contains(ext.as_str());
                let is_img = !is_raw && img_exts.contains(ext.as_str());
                if !is_raw && !is_img {
                    continue;
                }

                let meta = entry.metadata().ok();
                let size_bytes = meta.as_ref().map(|m| m.len()).unwrap_or(0);
                let modified_unix = meta
                    .and_then(|m| m.modified().ok())
                    .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                    .map(|d| d.as_secs() as i64)
                    .unwrap_or(0);

                if is_raw {
                    raw_files.push((path, name, ext, size_bytes, modified_unix));
                } else {
                    img_files.push((path, name, ext, size_bytes, modified_unix));
                }
            }

            child_dirs.sort_by(|a, b| natural_cmp(&a.1, &b.1));
            for (cpath, cname) in child_dirs {
                let mut next_rel = rel.clone();
                next_rel.push(cname);
                queue.push_back((cpath, next_rel, depth + 1));
            }

            let chosen = if !raw_files.is_empty() {
                Some((raw_files, true))
            } else if !img_files.is_empty() {
                Some((img_files, false))
            } else {
                None
            };

            if let Some((mut files, is_raw_folder)) = chosen {
                files.sort_by(|a, b| natural_cmp(&a.1, &b.1));
                let mut ext_counts: HashMap<String, usize> = HashMap::new();
                let mut latest_unix = 0i64;
                let mut indexed_photos = Vec::with_capacity(files.len());

                for (fpath, fname, fext, fsize, fmod) in files {
                    *ext_counts.entry(fext.clone()).or_insert(0) += 1;
                    if fmod > latest_unix {
                        latest_unix = fmod;
                    }
                    let id = fnv1a_hex(&fpath.to_string_lossy());
                    indexed_photos.push(IndexedPhoto {
                        dto: PhotoDto {
                            id,
                            name: fname,
                            ext: fext.to_uppercase(),
                            size_bytes: fsize,
                            modified_unix: fmod,
                            is_raw: is_raw_folder,
                        },
                        full_path: fpath,
                    });
                }

                let dominant_ext = ext_counts
                    .into_iter()
                    .max_by_key(|(_, c)| *c)
                    .map(|(e, _)| e);
                let folder_name = dir
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| "Photos".to_string());
                let (title, subtitle, sort_key) =
                    format_folder(&folder_name, &rel, dominant_ext.as_deref(), latest_unix);

                let folder_id = fnv1a_hex(&dir.to_string_lossy());
                let dto = FolderDto {
                    id: folder_id,
                    raw_folder_name: folder_name,
                    display_title: title,
                    subtitle,
                    photo_count: indexed_photos.len(),
                    sort_key,
                    modified_unix: latest_unix,
                };

                if is_raw_folder {
                    raw_entries.push((dto, indexed_photos));
                } else {
                    fallback_entries.push((dto, indexed_photos));
                }
            }
        }
    }

    let mut chosen = if !raw_entries.is_empty() {
        raw_entries
    } else {
        fallback_entries
    };
    chosen.sort_by(|a, b| b.0.sort_key.cmp(&a.0.sort_key));

    let mut folders = Vec::with_capacity(chosen.len());
    let mut folder_photos = HashMap::with_capacity(chosen.len());
    let mut photo_by_id = HashMap::new();
    let mut total_photos = 0usize;

    for (folder, photos) in chosen {
        total_photos += photos.len();
        let mut dtos = Vec::with_capacity(photos.len());
        for p in photos {
            dtos.push(p.dto.clone());
            photo_by_id.insert(p.dto.id.clone(), p);
        }
        folder_photos.insert(folder.id.clone(), dtos);
        folders.push(folder);
    }

    PhotoLibraryIndex {
        folders,
        folder_photos,
        photo_by_id,
        total_photos,
    }
}

fn format_folder(
    folder_name: &str,
    rel: &[String],
    dominant_ext: Option<&str>,
    latest_unix: i64,
) -> (String, Option<String>, String) {
    let dt: DateTime<Local> = DateTime::from_timestamp(latest_unix, 0)
        .map(|u| u.with_timezone(&Local))
        .unwrap_or_else(Local::now);

    // 1) Sony 8-digit DCF date folder (e.g. 11661226 -> 2026-12-26)
    if let Some((title, sort_key)) = parse_sony_dcf(folder_name, dt.year()) {
        let ancestors = if rel.len() > 1 { &rel[..rel.len() - 1] } else { &[] };
        let sub = if ancestors.is_empty() {
            folder_name.to_string()
        } else {
            format!("{} · {}", compact_breadcrumb(ancestors), folder_name)
        };
        return (title, Some(sub), sort_key);
    }

    // 2) Generic container disambiguation (e.g. "2026-05-01 京都清水寺 / RAW")
    let lower = folder_name.to_lowercase();
    let (display_title, ancestors): (String, &[String]) =
        if GENERIC_CONTAINER_NAMES.contains(&lower.as_str()) && rel.len() >= 2 {
            (
                format!("{} / {}", rel[rel.len() - 2], folder_name),
                &rel[..rel.len() - 2],
            )
        } else {
            (
                folder_name.to_string(),
                if rel.len() > 1 { &rel[..rel.len() - 1] } else { &[] },
            )
        };

    let mut sub_parts: Vec<String> = Vec::new();
    if !ancestors.is_empty() {
        sub_parts.push(compact_breadcrumb(ancestors));
    }
    if let Some(ext) = dominant_ext {
        sub_parts.push(ext.to_uppercase());
    }
    let subtitle = if sub_parts.is_empty() {
        None
    } else {
        Some(sub_parts.join(" · "))
    };

    let full_rel = rel.join("/");
    let primary_date = extract_explicit_date(&display_title)
        .or_else(|| extract_explicit_date(&full_rel))
        .unwrap_or_else(|| {
            format!(
                "{:04}{:02}{:02}_{:02}{:02}{:02}",
                dt.year(),
                dt.month(),
                dt.day(),
                dt.hour(),
                dt.minute(),
                dt.second()
            )
        });
    let sort_key = format!("{}_{}", primary_date, display_title.to_lowercase());
    (display_title, subtitle, sort_key)
}

fn parse_sony_dcf(name: &str, ref_year: i32) -> Option<(String, String)> {
    let b = name.as_bytes();
    if b.len() != 8 || !b.iter().all(|c| c.is_ascii_digit()) {
        return None;
    }
    let folder_num = &name[0..3];
    let y_digit = (b[3] - b'0') as i32;
    let month: u32 = name[4..6].parse().ok()?;
    let day: u32 = name[6..8].parse().ok()?;
    if !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    let cur_year = Local::now().year();
    let clamped_ref = ref_year.clamp(2015, cur_year + 1);
    let base_decade = (clamped_ref / 10) * 10;
    let resolved_year = [base_decade - 10 + y_digit, base_decade + y_digit, base_decade + 10 + y_digit]
        .into_iter()
        .filter(|&y| y >= 2010 && y <= cur_year + 1)
        .min_by_key(|&y| (y - ref_year).abs())
        .unwrap_or(2020 + y_digit);

    let title = format!("{:04}-{:02}-{:02}", resolved_year, month, day);
    let sort_key = format!("{:04}{:02}{:02}_{}", resolved_year, month, day, folder_num);
    Some((title, sort_key))
}

fn compact_breadcrumb(ancestors: &[String]) -> String {
    if ancestors.len() <= 2 {
        ancestors.join("/")
    } else {
        format!("…/{}", ancestors[ancestors.len() - 2..].join("/"))
    }
}

fn extract_explicit_date(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    for i in 0..bytes.len() {
        if i + 8 <= bytes.len() && bytes[i] == b'2' && bytes[i + 1] == b'0'
            && bytes[i + 2].is_ascii_digit() && bytes[i + 3].is_ascii_digit()
        {
            let year = &text[i..i + 4];
            let mut pos = i + 4;
            if pos < bytes.len() && matches!(bytes[pos], b'-' | b'.' | b'_' | b'/') {
                pos += 1;
            }
            if pos + 2 <= bytes.len() && bytes[pos].is_ascii_digit() && bytes[pos + 1].is_ascii_digit() {
                let month_str = &text[pos..pos + 2];
                let m: u32 = month_str.parse().unwrap_or(0);
                pos += 2;
                if pos < bytes.len() && matches!(bytes[pos], b'-' | b'.' | b'_' | b'/') {
                    pos += 1;
                }
                if (1..=12).contains(&m)
                    && pos + 2 <= bytes.len()
                    && bytes[pos].is_ascii_digit()
                    && bytes[pos + 1].is_ascii_digit()
                {
                    let day_str = &text[pos..pos + 2];
                    let d: u32 = day_str.parse().unwrap_or(0);
                    if (1..=31).contains(&d) {
                        return Some(format!("{}{}{}_999999", year, month_str, day_str));
                    }
                }
            }
        }
    }
    None
}

/// Natural numeric comparison ("DSC0002.ARW" < "DSC0010.ARW")
pub fn natural_cmp(a: &str, b: &str) -> std::cmp::Ordering {
    let mut ai = a.chars().peekable();
    let mut bi = b.chars().peekable();
    while let (Some(&ac), Some(&bc)) = (ai.peek(), bi.peek()) {
        if ac.is_ascii_digit() && bc.is_ascii_digit() {
            let mut an = 0u128;
            while let Some(&c) = ai.peek() {
                if c.is_ascii_digit() {
                    an = an.saturating_mul(10).saturating_add((c as u32 - '0' as u32) as u128);
                    ai.next();
                } else {
                    break;
                }
            }
            let mut bn = 0u128;
            while let Some(&c) = bi.peek() {
                if c.is_ascii_digit() {
                    bn = bn.saturating_mul(10).saturating_add((c as u32 - '0' as u32) as u128);
                    bi.next();
                } else {
                    break;
                }
            }
            if an != bn {
                return an.cmp(&bn);
            }
        } else {
            let al = ac.to_ascii_lowercase();
            let bl = bc.to_ascii_lowercase();
            if al != bl {
                return al.cmp(&bl);
            }
            ai.next();
            bi.next();
        }
    }
    ai.count().cmp(&bi.count())
}
