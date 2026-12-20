use crate::{scan_cache::{identity, Snapshot}, scan_index};
pub use crate::scanner_probe::StreamingRootScanner;
use crate::scanner_probe::{
    parse_exif_fast, read_fast_dimensions, should_skip_name, QUICK_HASH_HEAD_BYTES,
};
use anyhow::{anyhow, Result};
use blake3::Hasher;
use exif::{In, Tag, Value as ExifValue};
use rusqlite::{params, Transaction};
use serde_json::json;
use std::collections::HashMap;
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use walkdir::WalkDir;

#[derive(Debug, Clone)]
pub struct ScannedFile {
    pub path: PathBuf,
    pub(crate) identity: String,
    pub rel_path: String,
    pub role: String,
    pub byte_size: i64,
    pub mtime_ns: i64,
    pub quick_hash: String,
    pub captured_at: Option<String>,
    pub width: Option<i64>,
    pub height: Option<i64>,
    pub duration_ms: Option<i64>,
    pub camera_make: Option<String>,
    pub camera_model: Option<String>,
    pub body_digest: Option<blake3::Hash>,
    pub gps_lat: Option<f64>,
    pub gps_lon: Option<f64>,
    pub location_label: Option<String>,
    pub ai_kind: String,
    pub signal_type: Option<String>,
    pub signal_text: Option<String>,
}

const PHOTO_EXTS: &[&str] = &["jpg", "jpeg", "png", "heic", "heif", "webp", "tif", "tiff"];
const RAW_EXTS: &[&str] = &["dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2"];
const VIDEO_EXTS: &[&str] = &["mov", "mp4", "m4v"];
const SIDECAR_EXTS: &[&str] = &["xmp"];

pub fn scan_root(root: &Path) -> Result<Vec<ScannedFile>> {
    let empty = HashMap::new();
    Ok(scan_root_incremental(root, &empty)?.0)
}

/// 高性能增量扫盘：仅用 `fs::metadata` 对比 `(byte_size, mtime_ns)`，
/// 对未变更的既有文件零打开、零哈希、零 EXIF/AVFoundation 探测，返回 `(新增或变更文件, 磁盘现存全部相对路径)`。
pub fn scan_root_incremental(
    root: &Path,
    known: &HashMap<String, (i64, i64)>,
) -> Result<(Vec<ScannedFile>, std::collections::HashSet<String>)> {
    let mut snapshot = Snapshot::new(root)?;
    let (files, present) = scan_selected(root, &mut snapshot, |rel, size, mtime, _| {
        known.get(rel) == Some(&(size, mtime))
    })?;
    Ok((files, present.into_keys().collect()))
}

pub(crate) fn scan_selected(
    root: &Path,
    snapshot: &mut Snapshot,
    known: impl Fn(&str, i64, i64, &str) -> bool,
) -> Result<(Vec<ScannedFile>, HashMap<String, String>)> {
    let mut files = Vec::new();
    let mut present_rels = HashMap::new();
    let mut iter = WalkDir::new(root).follow_links(false).follow_root_links(false).into_iter();
    while let Some(entry) = iter.next() {
        // A partial walk (unmount, I/O or permissions) is not evidence of deletion.
        let entry = entry?;
        if entry.depth() != 0 && entry.file_name().to_str().is_some_and(should_skip_name) {
            if entry.file_type().is_dir() { iter.skip_current_dir(); }
            continue;
        }
        if entry.file_type().is_dir() {
            if !snapshot.visit(root,entry.path())? { iter.skip_current_dir(); }
            continue;
        }
        if !entry.file_type().is_file() {
            continue;
        }
        let path = entry.path().to_path_buf();
        let ext = path.extension().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
        if initial_role(&ext).is_none() {
            continue;
        }
        let meta = std::fs::symlink_metadata(&path)?;
        anyhow::ensure!(meta.is_file(), "file changed while scanning");
        let rel_path = relative_path(root, &path)?;
        let byte_size = meta.len() as i64;
        let mtime = mtime_ns(&meta);
        let key = identity(&path, &meta);
        let skip = known(&rel_path,byte_size,mtime,&key);
        present_rels.insert(rel_path.clone(),key);
        if skip { continue; }
        let item = scan_single_file_with_meta(path, rel_path, &ext, &meta)
            .ok_or_else(|| anyhow!("file unavailable during scan"))?;
        files.push(item);
    }
    snapshot.check_online(root)?;
    files.sort_by(|a, b| {
        role_priority(&a.role)
            .cmp(&role_priority(&b.role))
            .then_with(|| b.captured_at.cmp(&a.captured_at))
            .then_with(|| b.mtime_ns.cmp(&a.mtime_ns))
            .then_with(|| a.rel_path.cmp(&b.rel_path))
    });
    Ok((files, present_rels))
}

fn relative_path(root:&Path,path:&Path) -> Result<String> {
    let rel = path.strip_prefix(root)?.to_str().ok_or_else(|| anyhow!("invalid file name"))?;
    Ok(if cfg!(windows) { rel.replace('\\', "/") } else { rel.to_owned() })
}

pub(crate) fn scan_single_file(root: &Path, path: PathBuf) -> Option<ScannedFile> {
    let ext = path.extension().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
    initial_role(&ext)?;
    let meta = std::fs::symlink_metadata(&path).ok()?;
    if !meta.is_file() { return None; }
    let rel_path = relative_path(root, &path).ok()?;
    scan_single_file_with_meta(path, rel_path, &ext, &meta)
}

fn scan_single_file_with_meta(
    path: PathBuf,
    rel_path: String,
    ext: &str,
    meta: &std::fs::Metadata,
) -> Option<ScannedFile> {
    let role = initial_role(ext)?;
    let byte_size = meta.len() as i64;
    let mtime = mtime_ns(meta);
    let (quick, head) = quick_hash(&path, meta.len()).ok()?;
    let mut item = ScannedFile {
        path: path.clone(),
        identity: identity(&path, meta),
        rel_path,
        role: role.into(),
        byte_size,
        mtime_ns: mtime,
        quick_hash: quick,
        captured_at: None,
        width: None,
        height: None,
        duration_ms: None,
        camera_make: None,
        camera_model: None,
        body_digest: None,
        gps_lat: None,
        gps_lon: None,
        location_label: None,
        ai_kind: "unknown".into(),
        signal_type: None,
        signal_text: None,
    };
    if PHOTO_EXTS.contains(&ext) || RAW_EXTS.contains(&ext) {
        if let Some((w, h)) = read_fast_dimensions(&path, ext, &head) {
            item.width = Some(w as i64);
            item.height = Some(h as i64);
        }
        read_exif(&path, &head, &mut item);
        detect_provenance(&head, &mut item);
    } else if VIDEO_EXTS.contains(&ext) {
        if let Ok(vp) = crate::video_io::probe(&path) {
            item.duration_ms = Some(vp.duration_ms as i64);
            item.width = Some(vp.width as i64);
            item.height = Some(vp.height as i64);
        }
    }
    Some(item)
}

pub fn quick_hash(path: &Path, size: u64) -> Result<(String, Vec<u8>)> {
    quick_hash_file(&mut File::open(path)?, size)
}

pub(crate) fn quick_hash_file(file: &mut File, size: u64) -> Result<(String, Vec<u8>)> {
    let sample = QUICK_HASH_HEAD_BYTES;
    let mut head = vec![0; sample.min(size as usize)];
    file.read_exact(&mut head)?;
    let mut tail = Vec::new();
    if size as usize > sample {
        file.seek(SeekFrom::Start(size.saturating_sub(sample as u64)))?;
        tail.resize(sample.min(size as usize), 0);
        file.read_exact(&mut tail)?;
    }
    let mut hasher = Hasher::new();
    hasher.update(&size.to_le_bytes());
    hasher.update(&head);
    hasher.update(&tail);
    Ok((hasher.finalize().to_hex()[..24].to_string(), head))
}

pub fn full_blake3(path: &Path) -> Result<String> {
    let mut file = File::open(path)?;
    let mut hasher = Hasher::new();
    let mut buf = vec![0u8; 1024 * 1024];
    loop {
        let count = file.read(&mut buf)?;
        if count == 0 { break; }
        hasher.update(&buf[..count]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

pub fn insert_scanned(tx: &Transaction<'_>, library_id: &str, root_id: &str, files: &[ScannedFile]) -> Result<usize> {
    let now = chrono::Utc::now().to_rfc3339();
    let mut ordered: Vec<&ScannedFile> = files.iter().collect();
    ordered.sort_by(|a, b| role_priority(&a.role).cmp(&role_priority(&b.role)).then_with(|| a.rel_path.cmp(&b.rel_path)));
    let mut primary_by_stem = HashMap::<(String, String), String>::new();
    let mut inserted = 0;

    for file in ordered {
        let path = Path::new(&file.rel_path);
        let stem = path.file_stem().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
        let parent = path.parent().map(|v| v.to_string_lossy().to_string()).unwrap_or_default();
        let ext = path.extension().and_then(|v| v.to_str()).unwrap_or("").to_ascii_lowercase();
        let key = (parent.clone(), stem.clone());
        if let Some(aid) = scan_index::alias(tx,library_id,&file.identity,root_id,&file.rel_path)? {
            if file.role == "primary" { primary_by_stem.insert(key, aid); }
            continue;
        }
        if file.role != "primary" && !primary_by_stem.contains_key(&key) {
            if let Some(existing_aid) = find_existing_primary_by_stem(tx, root_id, &parent, &stem)? {
                primary_by_stem.insert(key.clone(), existing_aid);
            }
        }
        let is_companion = file.role != "primary" && primary_by_stem.contains_key(&key);
        if !is_companion && file.role == "xmp_sidecar" {
            continue;
        }
        let asset_id = if is_companion {
            primary_by_stem.get(&key).cloned().unwrap_or_else(|| format!("temp:{}", file.quick_hash))
        } else {
            let id = format!("temp:{}", file.quick_hash);
            primary_by_stem.insert(key, id.clone());
            id
        };
        let filename = path.file_name().and_then(|v| v.to_str()).unwrap_or("");
        if !is_companion {
            let media_kind = if VIDEO_EXTS.contains(&ext.as_str()) { "video" } else { "photo" };
            let created = tx.prepare_cached(
                "INSERT OR IGNORE INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, captured_at, imported_at, width, height, duration_ms, gps_lat, gps_lon, location_label, camera_make, camera_model, ai_provenance_kind, updated_at)
                 VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?6)"
                )?.execute(params![asset_id, library_id, media_kind, filename, file.captured_at, now, file.width, file.height, file.duration_ms, file.gps_lat, file.gps_lon, file.location_label, file.camera_make, file.camera_model, file.ai_kind])?;
            if created > 0 {
                inserted += 1;
                if let Some(digest) = file.body_digest {
                    let key = blake3::hash(library_id.as_bytes());
                    let token = blake3::keyed_hash(key.as_bytes(), digest.as_bytes());
                    tx.execute(
                        "INSERT INTO clock_camera_bodies (asset_id, body_token) VALUES (?1, ?2)",
                        params![asset_id, token.to_hex().as_str()],
                    )?;
                }
                if let Some(signal_type) = &file.signal_type {
                    tx.prepare_cached(
                        "INSERT OR REPLACE INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json, created_at, updated_at)
                         VALUES(?1, ?2, ?3, 'potags-rust', '0.1', ?4, ?5, ?6, ?7, ?7)"
                        )?.execute(params![format!("signal-{asset_id}-{signal_type}"), asset_id, signal_type, 0.95f64, file.signal_text, json!({"source": "metadata_probe"}).to_string(), now])?;
                }
                let fts_filename = crate::text_index::tokenize(filename);
                let fts_location =
                    crate::text_index::tokenize(file.location_label.as_deref().unwrap_or(""));
                let fts_signal =
                    crate::text_index::tokenize(file.signal_text.as_deref().unwrap_or(""));
                let mut meta_tags = Vec::new();
                if let Some(ref mk) = file.camera_make {
                    meta_tags.push(mk.as_str());
                }
                if let Some(ref md) = file.camera_model {
                    meta_tags.push(md.as_str());
                }
                if let Some(ref cap) = file.captured_at {
                    if cap.len() >= 7 {
                        meta_tags.push(&cap[..4]);
                        meta_tags.push(&cap[..7]);
                    }
                }
                let fts_meta = crate::text_index::tokenize(&meta_tags.join(" "));
                tx.prepare_cached(
                    "INSERT INTO fts_asset_search(asset_id, primary_filename, location_label, ocr_text, ai_provenance_text, tags_text)
                     VALUES(?1, ?2, ?3, '', ?4, ?5)"
                    )?.execute(params![asset_id, fts_filename, fts_location, fts_signal, fts_meta])?;
                crate::db::fts_upsert_rowid(tx, &asset_id, tx.last_insert_rowid())?;
            }
        } else if file.role == "live_video" {
            tx.prepare_cached(
                "UPDATE logical_assets SET media_kind = 'live_photo', updated_at = ?1 WHERE asset_id = ?2 AND media_kind = 'photo'"
                )?.execute(params![now, asset_id])?;
        }
        let stored_role = if is_companion { file.role.as_str() } else { "primary" };
        let path_hash = blake3::hash(file.rel_path.as_bytes()).to_hex();
        let file_id = format!("file-{root_id}-{}", &path_hash[..24]);
        let written = tx.prepare_cached(
            "INSERT OR IGNORE INTO file_instances(file_id, asset_id, watch_root_id, rel_path, role, mime_type, byte_size, mtime_ns, quick_hash, hash_state, created_at)
             VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, 'pending', ?10)"
            )?.execute(params![file_id, asset_id, root_id, file.rel_path, stored_role, mime_for(&ext), file.byte_size, file.mtime_ns, file.quick_hash, now])?;
        if written != 0 {
            scan_index::claim(tx, library_id, &file.identity, &file_id)?;
        }
    }
    Ok(inserted)
}

pub(crate) fn initial_role(ext: &str) -> Option<&'static str> {
    if PHOTO_EXTS.contains(&ext) { Some("primary") }
    else if RAW_EXTS.contains(&ext) { Some("raw") }
    else if VIDEO_EXTS.contains(&ext) { Some("live_video") }
    else if SIDECAR_EXTS.contains(&ext) { Some("xmp_sidecar") }
    else { None }
}

pub(crate) fn role_priority(role: &str) -> u8 {
    match role { "primary" => 0, "raw" => 1, "live_video" => 2, "xmp_sidecar" => 3, _ => 4 }
}

/// 跨批次增量伴生挂载：当 `.mov`/`.dng`/`.xmp` 晚于主图到达时，在同一 watch_root 同目录下按 stem（不区分大小写）查找已有主文件。
fn find_existing_primary_by_stem(
    tx: &Transaction<'_>,
    root_id: &str,
    parent: &str,
    stem_lower: &str,
) -> Result<Option<String>> {
    if stem_lower.is_empty() {
        return Ok(None);
    }
    // SQLite's built-in lower() only folds ASCII A-Z; match that exact range to hit idx_files_root_role_lower_rel.
    let parent_ascii = parent.to_ascii_lowercase();
    let stem_ascii = stem_lower.to_ascii_lowercase();
    let lower_bound = if parent_ascii.is_empty() {
        format!("{stem_ascii}.")
    } else {
        format!("{parent_ascii}/{stem_ascii}.")
    };
    let upper_bound = if parent_ascii.is_empty() {
        format!("{stem_ascii}/")
    } else {
        format!("{parent_ascii}/{stem_ascii}/")
    };
    let parent_cmp = parent.to_lowercase();
    let stem_cmp = stem_lower.to_lowercase();
    let mut stmt = tx.prepare_cached(
        "SELECT f.asset_id, f.rel_path
         FROM file_instances f
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE f.watch_root_id = ?1 AND f.role = 'primary'
           AND a.is_deleted = 0 AND a.vault_state = 'none'
           AND lower(f.rel_path) >= ?2 AND lower(f.rel_path) < ?3",
    )?;
    let rows = stmt.query_map(params![root_id, lower_bound, upper_bound], |r| {
        Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?))
    })?;
    for row in rows {
        let (aid, rel_path) = row?;
        let cand_path = Path::new(&rel_path);
        let cand_parent = cand_path.parent().map(|v| v.to_string_lossy().to_string()).unwrap_or_default();
        let cand_stem = cand_path
            .file_stem()
            .and_then(|v| v.to_str())
            .unwrap_or("")
            .to_lowercase();
        if cand_parent.to_lowercase() == parent_cmp && cand_stem == stem_cmp {
            return Ok(Some(aid));
        }
    }
    Ok(None)
}

pub(crate) fn mtime_ns(meta: &std::fs::Metadata) -> i64 {
    meta.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_nanos() as i64).unwrap_or_default()
}

fn read_exif(path: &Path, head: &[u8], item: &mut ScannedFile) {
    let Some(exif) = parse_exif_fast(path, head) else { return };
    let field = |tag| {
        exif.get_field(tag, In::PRIMARY).and_then(|f| match &f.value {
            ExifValue::Ascii(values) => values
                .first()
                .map(|v| {
                    String::from_utf8_lossy(v)
                        .trim_matches(|c: char| c == '\0' || c.is_whitespace())
                        .to_string()
                })
                .filter(|s| !s.is_empty()),
            _ => None,
        })
    };
    item.camera_make = field(Tag::Make);
    item.camera_model = field(Tag::Model);
    item.body_digest = field(Tag::BodySerialNumber)
        .filter(|s| crate::clock_preview::meaningful(s))
        .map(|s| blake3::hash(s.as_bytes()));
    item.captured_at = field(Tag::DateTimeOriginal).and_then(|v| normalize_exif_datetime(&v));
    if let (Some(raw), Some(zone)) = (&mut item.captured_at, field(Tag::OffsetTimeOriginal)) {
        // Older cameras omit the offset. Don't invent a UTC timestamp in that case.
        if !raw.ends_with('Z') && raw.get(19..).is_some_and(|s| !s.contains(['+', '-']))
            && crate::clock_preview::valid_offset(&zone)
        {
            raw.push_str(&zone);
        }
    }
    if let Some((lat, lon)) = crate::geo_offline::extract_gps_coords(&exif) {
        item.gps_lat = Some(lat);
        item.gps_lon = Some(lon);
        item.location_label = crate::geo_offline::reverse_geocode_offline(lat, lon);
    }
}

fn normalize_exif_datetime(raw: &str) -> Option<String> {
    let trimmed = raw.trim_matches(|c: char| c == '\0' || c.is_whitespace());
    if trimmed.is_empty() {
        return None;
    }
    let bytes = trimmed.as_bytes();
    if bytes.len() >= 10
        && bytes[0..4].iter().all(u8::is_ascii_digit)
        && (bytes[4] == b':' || bytes[4] == b'-')
        && bytes[5..7].iter().all(u8::is_ascii_digit)
        && (bytes[7] == b':' || bytes[7] == b'-')
        && bytes[8..10].iter().all(u8::is_ascii_digit)
    {
        let date = format!("{}-{}-{}", &trimmed[0..4], &trimmed[5..7], &trimmed[8..10]);
        let rest = trimmed[10..].trim_start();
        if rest.is_empty() {
            return Some(date);
        }
        let rest = rest
            .strip_prefix('T')
            .or_else(|| rest.strip_prefix('t'))
            .unwrap_or(rest);
        return Some(format!("{date}T{rest}"));
    }
    Some(trimmed.to_string())
}

fn detect_provenance(head: &[u8], item: &mut ScannedFile) {
    if let Some(label) = crate::metadata::generator(&String::from_utf8_lossy(head)) {
        item.ai_kind = "ai_generated".into();
        item.signal_type = Some("ai_provenance".into());
        item.signal_text = Some(format!("AI 生成来源 {label}"));
    } else if item.camera_model.is_some() {
        item.ai_kind = "camera_original".into();
        item.signal_type = Some("ai_provenance".into());
        item.signal_text = Some("相机 EXIF 原片".into());
    }
}

fn mime_for(ext: &str) -> &'static str {
    match ext {
        "jpg" | "jpeg" => "image/jpeg", "png" => "image/png", "heic" | "heif" => "image/heic",
        "webp" => "image/webp", "tif" | "tiff" => "image/tiff", "dng" => "image/x-adobe-dng",
        "cr2" => "image/x-canon-cr2", "cr3" => "image/x-canon-cr3", "nef" => "image/x-nikon-nef",
        "orf" => "image/x-olympus-orf", "rw2" => "image/x-panasonic-rw2",
        "arw" => "image/x-sony-arw", "raf" => "image/x-fuji-raf", "mov" => "video/quicktime",
        "mp4" | "m4v" => "video/mp4", "xmp" => "application/rdf+xml", _ => "application/octet-stream",
    }
}
