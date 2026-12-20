use crate::scanner::{initial_role, role_priority, scan_single_file, ScannedFile};
use anyhow::{anyhow, Result};
use exif::{Exif, Reader};
use std::collections::{BTreeMap, VecDeque};
use std::fs::File;
use std::io::{BufReader, Cursor, Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

pub(crate) const QUICK_HASH_HEAD_BYTES: usize = 64 * 1024;

/// 分批流式扫盘器：按目录逐层遍历并按 `(stem)` 聚合伴生文件（Live Photo + XMP 永不跨批拆分），
/// 支撑大外置盘首屏秒回 + 后台分批落库，彻底消除 RPC 超时与全局锁阻塞。
pub struct StreamingRootScanner {
    root: PathBuf,
    dir_queue: VecDeque<PathBuf>,
    pending_groups: VecDeque<Vec<PathBuf>>,
    pub(crate) snapshot: crate::scan_cache::Snapshot,
    pub(crate) incomplete: bool,
}

impl StreamingRootScanner {
    pub fn new(root: PathBuf) -> Result<Self> {
        if !root.is_dir() {
            return Err(anyhow!("ROOT_OFFLINE"));
        }
        let mut dir_queue = VecDeque::new();
        dir_queue.push_back(root.clone());
        let snapshot = crate::scan_cache::Snapshot::new(&root)?;
        Ok(Self { root, dir_queue, pending_groups: VecDeque::new(), snapshot, incomplete:false })
    }

    /// 从持久化断点目录队列恢复流式扫盘器，跳过已完成的目录直接续扫。
    pub fn from_dirs(root: PathBuf, remaining_dirs: Vec<PathBuf>) -> Result<Self> {
        if !root.is_dir() {
            return Err(anyhow!("ROOT_OFFLINE"));
        }
        let mut dir_queue = VecDeque::new();
        for dir in remaining_dirs {
            if std::fs::symlink_metadata(&dir).map(|m| m.is_dir()).unwrap_or(false) {
                dir_queue.push_back(dir);
            }
        }
        if dir_queue.is_empty() {
            dir_queue.push_back(root.clone());
        }
        let snapshot = crate::scan_cache::Snapshot::new(&root)?;
        Ok(Self { root, dir_queue, pending_groups: VecDeque::new(), snapshot, incomplete: false })
    }

    /// 导出尚未完成扫描的目录清单（含当前尚未出队完毕的分组所属目录），用于落库断点续传。
    pub fn remaining_dirs(&self) -> Vec<String> {
        let mut seen = std::collections::BTreeSet::new();
        for group in &self.pending_groups {
            if let Some(parent) = group.first().and_then(|p| p.parent()) {
                seen.insert(parent.to_string_lossy().into_owned());
            }
        }
        for dir in &self.dir_queue {
            seen.insert(dir.to_string_lossy().into_owned());
        }
        seen.into_iter().collect()
    }

    pub(crate) fn check_online(&self) -> Result<()> { self.snapshot.check_online(&self.root) }

    pub fn is_done(&self) -> bool {
        self.dir_queue.is_empty() && self.pending_groups.is_empty()
    }

    pub fn next_batch(&mut self, max_files: usize, max_duration: Option<Duration>) -> Vec<ScannedFile> {
        let started = Instant::now();
        let mut batch = Vec::with_capacity(max_files.min(256));
        while batch.len() < max_files {
            if let Some(limit) = max_duration {
                if !batch.is_empty() && started.elapsed() >= limit {
                    break;
                }
            }
            if let Some(group) = self.pending_groups.pop_front() {
                for path in group {
                    if let Some(item) = scan_single_file(&self.root, path) {
                        batch.push(item);
                    } else {
                        self.incomplete = true;
                    }
                }
                continue;
            }
            let Some(dir) = self.dir_queue.pop_front() else { break };
            self.enqueue_directory(&dir);
        }
        batch.sort_by(|a, b| role_priority(&a.role).cmp(&role_priority(&b.role)).then_with(|| a.rel_path.cmp(&b.rel_path)));
        batch
    }

    fn enqueue_directory(&mut self, dir: &Path) {
        match self.snapshot.visit(&self.root,dir) {
            Ok(true) => (),
            Ok(false) => return,
            Err(_) => { self.incomplete = true; return; }
        }
        let Ok(entries) = std::fs::read_dir(dir) else { self.incomplete = true; return };
        let mut subdirs = Vec::new();
        let mut groups = BTreeMap::<String, Vec<PathBuf>>::new();
        for entry in entries {
            let Ok(entry) = entry else { self.incomplete = true; continue };
            let name = entry.file_name();
            if name.to_str().is_some_and(should_skip_name) {
                continue;
            }
            let Ok(ft) = entry.file_type() else { self.incomplete = true; continue };
            if ft.is_symlink() {
                continue;
            }
            let path = entry.path();
            if ft.is_dir() {
                subdirs.push(path);
            } else if ft.is_file() {
                let ext = path.extension().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
                if initial_role(&ext).is_some() {
                    let stem = path.file_stem().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
                    groups.entry(stem).or_default().push(path);
                }
            }
        }
        subdirs.sort();
        for sub in subdirs {
            self.dir_queue.push_back(sub);
        }
        for (_, group) in groups {
            self.pending_groups.push_back(group);
        }
    }
}

/// 跳过隐藏文件/目录（`.Trashes`、`.Spotlight-V100`、`.fseventsd`、`._*` AppleDouble）及 Windows 回收站目录。
pub(crate) fn should_skip_name(name: &str) -> bool {
    name.starts_with('.')
        || name.eq_ignore_ascii_case("$RECYCLE.BIN")
        || name.eq_ignore_ascii_case("System Volume Information")
}

/// 仅解析文件头读取图片像素宽高，绝不对 JPEG 执行全文件 `read_to_end`。
pub(crate) fn read_fast_dimensions(path: &Path, ext: &str, head: &[u8]) -> Option<(u32, u32)> {
    let from_head = match ext {
        "png" => parse_png_dims(head),
        "jpg" | "jpeg" => match parse_jpeg_dims_slice(head) {
            JpegProbe::Found(dims) => Some(dims),
            JpegProbe::NeedMore => parse_jpeg_dims_seek(path),
            JpegProbe::Invalid => None,
        },
        "webp" => parse_webp_dims(head),
        _ => None,
    };
    if let Some(dims) = from_head.filter(|&(w, h)| w > 0 && h > 0) {
        return Some(dims);
    }
    #[cfg(target_os = "macos")]
    {
        if let Ok(dims) = crate::pixels::header_dimensions(path) {
            if dims.0 > 0 && dims.1 > 0 {
                return Some(dims);
            }
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        if !matches!(ext, "jpg" | "jpeg") {
            if let Ok(dims) = image::image_dimensions(path) {
                if dims.0 > 0 && dims.1 > 0 {
                    return Some(dims);
                }
            }
        }
    }
    None
}

/// 优先直接从已读入内存的 64KB `head` 解析 EXIF，避免二次打开磁盘文件；
/// 仅当 `head` 满 64KB 且未包含完整 EXIF 时（如 HEIC/RAW/超大 XMP）才回退文件句柄。
pub(crate) fn parse_exif_fast(path: &Path, head: &[u8]) -> Option<Exif> {
    if let Ok(exif) = Reader::new().read_from_container(&mut Cursor::new(head)) {
        return Some(exif);
    }
    if head.len() < QUICK_HASH_HEAD_BYTES {
        return None;
    }
    let file = File::open(path).ok()?;
    let limited = file.take(8 * 1024 * 1024);
    Reader::new().read_from_container(&mut BufReader::new(limited)).ok()
}

fn parse_png_dims(head: &[u8]) -> Option<(u32, u32)> {
    if head.len() < 24 || &head[0..8] != b"\x89PNG\r\n\x1a\n" || &head[12..16] != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes([head[16], head[17], head[18], head[19]]);
    let h = u32::from_be_bytes([head[20], head[21], head[22], head[23]]);
    Some((w, h))
}

fn parse_webp_dims(head: &[u8]) -> Option<(u32, u32)> {
    if head.len() < 30 || &head[0..4] != b"RIFF" || &head[8..12] != b"WEBP" {
        return None;
    }
    match &head[12..16] {
        b"VP8X" if head.len() >= 30 => {
            let w = 1 + (head[24] as u32 | ((head[25] as u32) << 8) | ((head[26] as u32) << 16));
            let h = 1 + (head[27] as u32 | ((head[28] as u32) << 8) | ((head[29] as u32) << 16));
            Some((w, h))
        }
        b"VP8L" if head.len() >= 25 && head[20] == 0x2F => {
            let bits = u32::from_le_bytes([head[21], head[22], head[23], head[24]]);
            let w = (bits & 0x3FFF) + 1;
            let h = ((bits >> 14) & 0x3FFF) + 1;
            Some((w, h))
        }
        b"VP8 " if head.len() >= 30 && head[23..26] == [0x9D, 0x01, 0x2A] => {
            let w = u16::from_le_bytes([head[26], head[27]]) as u32 & 0x3FFF;
            let h = u16::from_le_bytes([head[28], head[29]]) as u32 & 0x3FFF;
            Some((w, h))
        }
        _ => None,
    }
}

enum JpegProbe {
    Found((u32, u32)),
    NeedMore,
    Invalid,
}

fn is_sof_marker(m: u8) -> bool {
    matches!(m, 0xC0..=0xC3 | 0xC5..=0xC7 | 0xC9..=0xCB | 0xCD..=0xCF)
}

fn parse_jpeg_dims_slice(data: &[u8]) -> JpegProbe {
    if data.len() < 4 || data[0] != 0xFF || data[1] != 0xD8 {
        return JpegProbe::Invalid;
    }
    let mut i = 2usize;
    while i < data.len() {
        while i < data.len() && data[i] != 0xFF {
            i += 1;
        }
        while i < data.len() && data[i] == 0xFF {
            i += 1;
        }
        if i >= data.len() {
            return JpegProbe::NeedMore;
        }
        let marker = data[i];
        i += 1;
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        if marker == 0xD9 || marker == 0xDA {
            return JpegProbe::Invalid;
        }
        if i + 2 > data.len() {
            return JpegProbe::NeedMore;
        }
        let seg_len = u16::from_be_bytes([data[i], data[i + 1]]) as usize;
        if seg_len < 2 {
            return JpegProbe::Invalid;
        }
        if is_sof_marker(marker) {
            if i + 7 > data.len() {
                return JpegProbe::NeedMore;
            }
            let h = u16::from_be_bytes([data[i + 3], data[i + 4]]) as u32;
            let w = u16::from_be_bytes([data[i + 5], data[i + 6]]) as u32;
            return if w > 0 && h > 0 { JpegProbe::Found((w, h)) } else { JpegProbe::Invalid };
        }
        let next = i + seg_len;
        if next > data.len() {
            return JpegProbe::NeedMore;
        }
        i = next;
    }
    JpegProbe::NeedMore
}

fn parse_jpeg_dims_seek(path: &Path) -> Option<(u32, u32)> {
    let mut file = File::open(path).ok()?;
    let mut sig = [0u8; 2];
    file.read_exact(&mut sig).ok()?;
    if sig != [0xFF, 0xD8] {
        return None;
    }
    for _ in 0..256 {
        let mut b = [0u8; 1];
        loop {
            file.read_exact(&mut b).ok()?;
            if b[0] == 0xFF {
                break;
            }
        }
        let marker = loop {
            file.read_exact(&mut b).ok()?;
            if b[0] != 0xFF {
                break b[0];
            }
        };
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        if marker == 0xD9 || marker == 0xDA {
            return None;
        }
        let mut len_buf = [0u8; 2];
        file.read_exact(&mut len_buf).ok()?;
        let seg_len = u16::from_be_bytes(len_buf) as usize;
        if seg_len < 2 {
            return None;
        }
        if is_sof_marker(marker) {
            let mut sof = [0u8; 5];
            file.read_exact(&mut sof).ok()?;
            let h = u16::from_be_bytes([sof[1], sof[2]]) as u32;
            let w = u16::from_be_bytes([sof[3], sof[4]]) as u32;
            return (w > 0 && h > 0).then_some((w, h));
        }
        file.seek(SeekFrom::Current((seg_len - 2) as i64)).ok()?;
    }
    None
}
