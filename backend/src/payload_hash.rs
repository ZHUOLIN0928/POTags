use anyhow::Result;
use blake3::Hasher;
use rusqlite::{params, OptionalExtension, Transaction};
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::Path;

const PNG_SIG: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
const XMP_ITXT_PREFIX: &[u8] = b"XML:com.adobe.xmp\0\0\0\0\0";
const MAX_CHUNK_BYTES: u64 = 256 * 1024 * 1024;
const COPY_BUF_LEN: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PayloadHash { pub hex: String, pub kind: &'static str }

/// 计算跳过 EXIF/IPTC/XMP 等元数据段后的媒体主体 BLAKE3 指纹；异常结构回退全文件哈希。
pub fn payload_blake3(path: &Path) -> Result<PayloadHash> {
    let mut file = File::open(path)?;
    let (file_len, mut magic) = (file.metadata()?.len(), [0u8; 8]);
    let n = file.read(&mut magic)?;
    if n >= 2 && magic[0] == 0xFF && magic[1] == 0xD8 {
        if let Some(hex) = hash_jpeg_payload(&mut file, file_len)? { return Ok(PayloadHash { hex, kind: "jpeg_payload" }); }
    } else if n == 8 && &magic == PNG_SIG {
        if let Some(hex) = hash_png_payload(&mut file, file_len)? { return Ok(PayloadHash { hex, kind: "png_payload" }); }
    }
    Ok(PayloadHash { hex: crate::scanner::full_blake3(path)?, kind: "full" })
}

fn hash_jpeg_payload(file: &mut File, file_len: u64) -> Result<Option<String>> {
    file.seek(SeekFrom::Start(2))?;
    let (mut r, mut hasher, mut pending): (_, _, Option<u8>) = (BufReader::with_capacity(COPY_BUF_LEN, file), Hasher::new(), None);
    hasher.update(&[0xFF, 0xD8]);
    loop {
        let marker = match pending.take() {
            Some(m) => m,
            None => match read_next_jpeg_marker(&mut r)? {
                Some(m) => m,
                None => return Ok(None),
            },
        };
        if marker == 0xD9 { hasher.update(&[0xFF, 0xD9]); return Ok(Some(hasher.finalize().to_hex().to_string())); }
        if marker == 0xD8 || marker == 0x01 || (0xD0..=0xD7).contains(&marker) { hasher.update(&[0xFF, marker]); continue; }
        let mut len_buf = [0u8; 2];
        if r.read_exact(&mut len_buf).is_err() { return Ok(None); }
        let seg_len = u16::from_be_bytes(len_buf) as u64;
        if seg_len < 2 || r.stream_position()?.saturating_add(seg_len - 2) > file_len { return Ok(None); }
        let payload_len = seg_len - 2;
        if matches!(marker, 0xE1 | 0xED | 0xFE) { r.seek(SeekFrom::Current(payload_len as i64))?; continue; }
        hasher.update(&[0xFF, marker, len_buf[0], len_buf[1]]);
        if !stream_hash_exact(&mut r, &mut hasher, payload_len)? { return Ok(None); }
        if marker == 0xDA {
            pending = hash_jpeg_scan(&mut r, &mut hasher)?;
            if pending.is_none() { return Ok(None); }
        }
    }
}

fn read_next_jpeg_marker(r: &mut impl Read) -> Result<Option<u8>> {
    let mut b = [0u8; 1];
    while r.read(&mut b)? != 0 { if b[0] == 0xFF { break; } }
    while r.read(&mut b)? != 0 {
        if b[0] == 0xFF { continue; }
        return Ok(if b[0] == 0x00 { None } else { Some(b[0]) });
    }
    Ok(None)
}

fn hash_jpeg_scan(r: &mut BufReader<&mut File>, hasher: &mut Hasher) -> Result<Option<u8>> {
    let (mut buf, mut pending_ff) = (vec![0u8; COPY_BUF_LEN], false);
    loop {
        let n = r.read(&mut buf)?;
        if n == 0 { return Ok(None); }
        let (mut start, mut i) = (0usize, 0usize);
        while i < n {
            let byte = buf[i];
            if pending_ff {
                if byte == 0xFF { hasher.update(&[0xFF]); i += 1; continue; }
                pending_ff = false;
                if byte == 0x00 || (0xD0..=0xD7).contains(&byte) { hasher.update(&[0xFF, byte]); start = i + 1; } else {
                    if n - i - 1 > 0 { r.seek(SeekFrom::Current(-((n - i - 1) as i64)))?; }
                    return Ok(Some(byte));
                }
            } else if byte == 0xFF {
                if i > start { hasher.update(&buf[start..i]); }
                start = i + 1; pending_ff = true;
            }
            i += 1;
        }
        if !pending_ff && start < n { hasher.update(&buf[start..n]); }
    }
}

fn hash_png_payload(file: &mut File, file_len: u64) -> Result<Option<String>> {
    file.seek(SeekFrom::Start(8))?;
    let (mut r, mut hasher, mut hdr) = (BufReader::with_capacity(COPY_BUF_LEN, file), Hasher::new(), [0u8; 8]);
    hasher.update(PNG_SIG);
    while r.read_exact(&mut hdr).is_ok() {
        let chunk_len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let total = chunk_len.saturating_add(4);
        if chunk_len > MAX_CHUNK_BYTES || r.stream_position()?.saturating_add(total) > file_len { return Ok(None); }
        let kind = &hdr[4..8];
        if matches!(kind, b"tEXt" | b"zTXt" | b"iTXt" | b"eXIf" | b"tIME") { r.seek(SeekFrom::Current(total as i64))?; continue; }
        hasher.update(&hdr);
        if !stream_hash_exact(&mut r, &mut hasher, total)? { return Ok(None); }
        if kind == b"IEND" { return Ok(Some(hasher.finalize().to_hex().to_string())); }
    }
    Ok(None)
}

fn stream_hash_exact(r: &mut impl Read, hasher: &mut Hasher, mut rem: u64) -> Result<bool> {
    let mut buf = vec![0u8; COPY_BUF_LEN];
    while rem > 0 {
        let take = rem.min(buf.len() as u64) as usize;
        let n = r.read(&mut buf[..take])?;
        if n == 0 { return Ok(false); }
        hasher.update(&buf[..n]);
        rem -= n as u64;
    }
    Ok(true)
}

pub fn store_payload_hash(tx: &Transaction<'_>, file_id: &str, asset_id: &str, hash: &PayloadHash, now: &str) -> Result<()> {
    tx.prepare_cached(
        "INSERT OR REPLACE INTO analysis_payload_hashes(file_id, asset_id, payload_hash, hash_kind, updated_at)
         VALUES(?1, ?2, ?3, ?4, ?5)",
    )?.execute(params![file_id, asset_id, hash.hex, hash.kind, now])?;
    Ok(())
}

pub fn upsert_payload_hash(tx: &Transaction<'_>, file_id: &str, asset_id: &str, path: &Path, now: &str) -> Result<Option<PayloadHash>> {
    let Ok(hash) = payload_blake3(path) else { return Ok(None); };
    store_payload_hash(tx, file_id, asset_id, &hash, now)?;
    Ok(Some(hash))
}

pub fn find_asset_by_payload_hash(tx: &Transaction<'_>, library_id: &str, path: &Path) -> Result<Option<String>> {
    let Ok(hash) = payload_blake3(path) else { return Ok(None); };
    find_asset_by_hash_value(tx, library_id, &hash)
}

fn find_asset_by_hash_value(tx: &Transaction<'_>, library_id: &str, hash: &PayloadHash) -> Result<Option<String>> {
    if hash.kind == "full" { return Ok(None); }
    Ok(tx.prepare_cached(
        "SELECT ph.asset_id FROM analysis_payload_hashes ph
         JOIN file_instances f ON f.file_id = ph.file_id
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN logical_assets a ON a.asset_id = ph.asset_id
         WHERE r.library_id = ?1 AND ph.payload_hash = ?2
           AND ph.asset_id NOT LIKE 'temp:%' AND a.is_deleted = 0 LIMIT 1",
    )?.query_row(params![library_id, hash.hex], |r| r.get(0)).optional()?)
}

pub fn pick_canonical_id(tx: &Transaction<'_>, library_id: &str, full_hash: &str, payload: Option<&PayloadHash>) -> Result<String> {
    if let Some(existing) = payload.and_then(|ph| find_asset_by_hash_value(tx, library_id, ph).ok().flatten()) {
        return Ok(existing);
    }
    Ok(format!("b3:{full_hash}"))
}

pub fn matches_existing_payload_hash(tx: &Transaction<'_>, file_id: &str, path: &Path) -> Result<bool> {
    let stored: Option<(String, String, Option<String>)> = tx.prepare_cached(
        "SELECT ph.payload_hash, ph.hash_kind, f.blake3_hash FROM analysis_payload_hashes ph
         JOIN file_instances f ON f.file_id = ph.file_id WHERE ph.file_id = ?1",
    )?.query_row([file_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional()?;
    let Some((expected, kind, Some(_))) = stored else { return Ok(false); };
    if kind == "full" { return Ok(false); }
    Ok(payload_blake3(path).is_ok_and(|a| a.kind == kind && a.hex == expected))
}

pub fn supports_in_place_note_embed(path: &Path) -> bool {
    path.extension().and_then(|e| e.to_str()).is_some_and(|ext| {
        matches!(ext.to_ascii_lowercase().as_str(), "jpg" | "jpeg" | "png" | "heic" | "heif" | "webp" | "tif" | "tiff")
    })
}

/// 原子写回备注到照片元数据（PNG 无损重写 iTXt XMP；其余支持格式在 macOS 走 ImageIO 零重编码拷贝）。
pub fn embed_note_into_image(path: &Path, note: &str) -> Result<bool> {
    if !supports_in_place_note_embed(path) || !path.is_file() { return Ok(false); }
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("jpg");
    let is_png = ext.eq_ignore_ascii_case("png");
    if !is_png && !cfg!(target_os = "macos") { return Ok(false); }
    let tmp = path.parent().unwrap_or_else(|| Path::new(".")).join(format!(".potags-note.{}.tmp.{ext}", crate::engine::uuid()));
    let res = if is_png { write_png_note(path, &tmp, note) } else { write_imageio_note(path, &tmp, note) };
    if !matches!(res, Ok(true)) { let _ = fs::remove_file(&tmp); return res; }
    if let Err(err) = File::open(&tmp).and_then(|f| f.sync_all()).and_then(|_| fs::rename(&tmp, path)) {
        let _ = fs::remove_file(&tmp); return Err(err.into());
    }
    Ok(true)
}

#[cfg(target_os = "macos")]
fn write_imageio_note(src: &Path, dst: &Path, note: &str) -> Result<bool> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    unsafe extern "C" {
        fn potags_write_image_note(src: *const std::ffi::c_char, dst: *const std::ffi::c_char, note: *const std::ffi::c_char) -> bool;
    }
    let (s, d, n) = (CString::new(src.as_os_str().as_bytes())?, CString::new(dst.as_os_str().as_bytes())?, CString::new(note)?);
    Ok(unsafe { potags_write_image_note(s.as_ptr(), d.as_ptr(), n.as_ptr()) })
}

#[cfg(not(target_os = "macos"))]
fn write_imageio_note(_src: &Path, _dst: &Path, _note: &str) -> Result<bool> { Ok(false) }

fn write_png_note(src: &Path, dst: &Path, note: &str) -> Result<bool> {
    let mut r = BufReader::with_capacity(COPY_BUF_LEN, File::open(src)?);
    let mut sig = [0u8; 8];
    if r.read_exact(&mut sig).is_err() || &sig != PNG_SIG { return Ok(false); }
    let mut w = BufWriter::with_capacity(COPY_BUF_LEN, File::create(dst)?);
    w.write_all(PNG_SIG)?;
    let (mut hdr, mut buf, mut wrote_iend, mut wrote_xmp) = ([0u8; 8], vec![0u8; COPY_BUF_LEN], false, false);
    while r.read_exact(&mut hdr).is_ok() {
        let len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as usize;
        if len as u64 > MAX_CHUNK_BYTES { return Ok(false); }
        let kind = [hdr[4], hdr[5], hdr[6], hdr[7]];
        if &kind == b"iTXt" && len >= 18 {
            let (mut data, mut crc) = (vec![0u8; len], [0u8; 4]);
            r.read_exact(&mut data)?; r.read_exact(&mut crc)?;
            if data.starts_with(b"XML:com.adobe.xmp\0") { continue; }
            w.write_all(&hdr)?; w.write_all(&data)?; w.write_all(&crc)?;
            continue;
        }
        // Insert XMP iTXt before the first IDAT so Apple ImageIO & Windows WIC read it without scanning past pixels.
        if (&kind == b"IDAT" || &kind == b"IEND") && !wrote_xmp && !note.is_empty() {
            let payload = [XMP_ITXT_PREFIX, build_xmp_packet(note).as_bytes()].concat();
            w.write_all(&(payload.len() as u32).to_be_bytes())?; w.write_all(b"iTXt")?;
            w.write_all(&payload)?; w.write_all(&png_crc32(b"iTXt", &payload).to_be_bytes())?;
            wrote_xmp = true;
        }
        w.write_all(&hdr)?;
        let mut rem = len as u64 + 4;
        while rem > 0 {
            let n = r.read(&mut buf[..rem.min(COPY_BUF_LEN as u64) as usize])?;
            if n == 0 { return Ok(false); }
            w.write_all(&buf[..n])?;
            rem -= n as u64;
        }
        if &kind == b"IEND" { wrote_iend = true; break; }
    }
    w.flush()?;
    Ok(wrote_iend)
}

fn build_xmp_packet(note: &str) -> String {
    let mut esc = String::with_capacity(note.len());
    for c in note.chars() {
        match c { '&' => esc.push_str("&amp;"), '<' => esc.push_str("&lt;"), '>' => esc.push_str("&gt;"), '"' => esc.push_str("&quot;"), '\'' => esc.push_str("&apos;"), _ => esc.push(c) }
    }
    format!("<?xpacket begin=\"\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?><x:xmpmeta xmlns:x=\"adobe:ns:meta/\"><rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\"><rdf:Description rdf:about=\"\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:tiff=\"http://ns.adobe.com/tiff/1.0/\" xmlns:exif=\"http://ns.adobe.com/exif/1.0/\" tiff:ImageDescription=\"{esc}\"><dc:description><rdf:Alt><rdf:li xml:lang=\"x-default\">{esc}</rdf:li></rdf:Alt></dc:description><exif:UserComment><rdf:Alt><rdf:li xml:lang=\"x-default\">{esc}</rdf:li></rdf:Alt></exif:UserComment></rdf:Description></rdf:RDF></x:xmpmeta><?xpacket end=\"w\"?>")
}

fn png_crc32(kind: &[u8; 4], data: &[u8]) -> u32 {
    let mut crc = !0u32;
    for &b in kind.iter().chain(data.iter()) {
        crc ^= b as u32;
        for _ in 0..8 { crc = if (crc & 1) != 0 { (crc >> 1) ^ 0xEDB8_8320 } else { crc >> 1 }; }
    }
    !crc
}

pub fn sync_note_to_primary_photo(tx: &Transaction<'_>, asset_id: &str, note: &str, now: &str) -> Result<bool> {
    let row: Option<(String, String, String)> = tx.prepare_cached(
        "SELECT f.file_id, r.abs_path, f.rel_path FROM file_instances f
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE f.asset_id = ?1 AND f.role = 'primary' AND f.hash_state != 'missing'
           AND r.is_online = 1 AND a.vault_state = 'none' AND a.is_deleted = 0 LIMIT 1",
    )?.query_row([asset_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional()?;
    let Some((file_id, root_abs, rel_path)) = row else { return Ok(false); };
    let abs_path = Path::new(&root_abs).join(rel_path);
    if !supports_in_place_note_embed(&abs_path) || !abs_path.is_file() { return Ok(false); }
    let has_ph: bool = tx.query_row("SELECT EXISTS(SELECT 1 FROM analysis_payload_hashes WHERE file_id = ?1)", [&file_id], |r| r.get(0))?;
    if !has_ph { upsert_payload_hash(tx, &file_id, asset_id, &abs_path, now)?; }
    if !embed_note_into_image(&abs_path, note)? { return Ok(false); }
    let meta = fs::metadata(&abs_path)?;
    let (size, mtime) = (meta.len() as i64, crate::scanner::mtime_ns(&meta));
    let (quick, _) = crate::scanner::quick_hash(&abs_path, meta.len())?;
    let new_id = crate::scan_cache::identity(&abs_path, &meta);
    tx.prepare_cached("UPDATE file_instances SET byte_size = ?1, mtime_ns = ?2, quick_hash = ?3, last_verified_at = ?4 WHERE file_id = ?5")?
        .execute(params![size, mtime, quick, now, file_id])?;
    tx.prepare_cached("UPDATE OR IGNORE scan_files SET identity = ?1 WHERE file_id = ?2")?
        .execute(params![new_id, file_id])?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn seg(m: u8, b: &[u8]) -> Vec<u8> { [vec![0xFF, m], ((b.len() + 2) as u16).to_be_bytes().to_vec(), b.to_vec()].concat() }
    fn chunk(k: &[u8; 4], d: &[u8]) -> Vec<u8> { [(d.len() as u32).to_be_bytes().to_vec(), k.to_vec(), d.to_vec(), png_crc32(k, d).to_be_bytes().to_vec()].concat() }

    #[test]
    fn jpeg_and_png_payload_invariance_and_unsupported_exts() {
        let dir = tempfile::tempdir().unwrap();
        let jpg = |meta: &[u8], scan: &[u8]| [vec![0xFF, 0xD8], seg(0xE0, b"JFIF\0\x01\x01"), meta.to_vec(), seg(0xDA, b"\x01\x01\0\0\x3F\0"), scan.to_vec(), vec![0xFF, 0xD9]].concat();
        let (j1, j2, j3) = (dir.path().join("1.jpg"), dir.path().join("2.jpg"), dir.path().join("3.jpg"));
        fs::write(&j1, jpg(&seg(0xE1, b"Exif\0\0old"), &[0x12, 0xFF, 0x00, 0x34])).unwrap();
        fs::write(&j2, jpg(&[seg(0xE1, b"XMP\0longer-note"), seg(0xED, b"IPTC"), seg(0xFE, b"cmt")].concat(), &[0x12, 0xFF, 0x00, 0x34])).unwrap();
        fs::write(&j3, jpg(&seg(0xE1, b"Exif\0\0old"), &[0x12, 0xFF, 0x00, 0x99])).unwrap();
        let (h1, h2, h3) = (payload_blake3(&j1).unwrap(), payload_blake3(&j2).unwrap(), payload_blake3(&j3).unwrap());
        assert_eq!(h1.kind, "jpeg_payload"); assert_eq!(h1, h2); assert_ne!(h1.hex, h3.hex);
        let png = |extra: &[u8], idat: &[u8]| [PNG_SIG.to_vec(), chunk(b"IHDR", &[0; 13]), extra.to_vec(), chunk(b"IDAT", idat), chunk(b"IEND", &[])].concat();
        let (p1, p2, p3) = (dir.path().join("1.png"), dir.path().join("2.png"), dir.path().join("3.png"));
        fs::write(&p1, png(&chunk(b"tEXt", b"Comment\0old"), b"px-1")).unwrap();
        fs::write(&p2, png(&[chunk(b"iTXt", b"XML:com.adobe.xmp\0\0\0\0\0<x/>"), chunk(b"eXIf", b"II*\0\x08\0\0\0")].concat(), b"px-1")).unwrap();
        fs::write(&p3, png(&[], b"px-2")).unwrap();
        let (ph1, ph2, ph3) = (payload_blake3(&p1).unwrap(), payload_blake3(&p2).unwrap(), payload_blake3(&p3).unwrap());
        assert_eq!(ph1.kind, "png_payload"); assert_eq!(ph1, ph2); assert_ne!(ph1.hex, ph3.hex);
        for name in ["clip.mp4", "raw.dng"] {
            let p = dir.path().join(name);
            fs::write(&p, b"keep").unwrap();
            assert!(!supports_in_place_note_embed(&p) && !embed_note_into_image(&p, "x").unwrap() && fs::read(&p).unwrap() == b"keep");
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn macos_embed_note_roundtrip_preserves_payload_hash() {
        use std::{ffi::CString, os::unix::ffi::OsStrExt};
        unsafe extern "C" { fn potags_xmp(path: *const std::ffi::c_char, buffer: *mut u8, capacity: usize) -> usize; }
        let read_xmp = |p: &Path| {
            let (c, mut buf) = (CString::new(p.as_os_str().as_bytes()).unwrap(), vec![0u8; 65536]);
            let n = unsafe { potags_xmp(c.as_ptr(), buf.as_mut_ptr(), buf.len()) };
            String::from_utf8_lossy(&buf[..n.min(buf.len())]).into_owned()
        };
        let dir = tempfile::tempdir().unwrap();
        let img = image::RgbImage::from_fn(24, 16, |x, y| image::Rgb([(x * 9) as u8, (y * 14) as u8, 120]));
        let note = "灏灏测试备注 2026 Windows/macOS 兼容";
        for (name, kind) in [("t.jpg", "jpeg_payload"), ("t.png", "png_payload")] {
            let p = dir.path().join(name);
            img.save(&p).unwrap();
            let before = payload_blake3(&p).unwrap();
            assert_eq!(before.kind, kind);
            let ok = embed_note_into_image(&p, note).unwrap();
            let xmp = read_xmp(&p);
            assert!(ok && xmp.contains(note), "embed failed for {name}: ok={ok}, xmp={xmp}");
            assert_eq!(payload_blake3(&p).unwrap(), before, "payload hash drifted after embed on {name}");
            let clr = embed_note_into_image(&p, "").unwrap();
            let xmp_after = read_xmp(&p);
            assert!(clr && !xmp_after.contains(note), "clear failed for {name}: clr={clr}, xmp={xmp_after}");
            assert_eq!(payload_blake3(&p).unwrap(), before, "payload hash drifted after clear on {name}");
        }
    }
}
