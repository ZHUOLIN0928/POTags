use anyhow::Result;
use blake3::Hasher;
use rusqlite::{params, OptionalExtension, Transaction};
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, BufWriter, Cursor, Read, Write};
use std::path::Path;

const PNG_SIG: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
const XMP_ITXT_PREFIX: &[u8] = b"XML:com.adobe.xmp\0\0\0\0\0";
const MAX_CHUNK_BYTES: u64 = 256 * 1024 * 1024;
const COPY_BUF_LEN: usize = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PayloadHash { pub hex: String, pub kind: &'static str }

struct TeeReader<'a, R> {
    inner: R,
    hasher: Option<&'a mut Hasher>,
}

impl<R: Read> Read for TeeReader<'_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        let n = self.inner.read(buf)?;
        if n > 0 {
            if let Some(h) = self.hasher.as_deref_mut() {
                h.update(&buf[..n]);
            }
        }
        Ok(n)
    }
}

/// 单遍流式计算整文件 `full_blake3` 与去元数据 `PayloadHash`，避免对视频/HEIC/RAW 重复读盘两次。
pub fn hash_file_both(path: &Path) -> Result<(String, Option<PayloadHash>)> {
    let mut file = File::open(path)?;
    let mut magic = [0u8; 8];
    let n = file.read(&mut magic)?;
    let mut full_hasher = Hasher::new();
    full_hasher.update(&magic[..n]);
    if n >= 2 && magic[0] == 0xFF && magic[1] == 0xD8 {
        let parsed = {
            let chain = Cursor::new(&magic[2..n]).chain(TeeReader { inner: &mut file, hasher: Some(&mut full_hasher) });
            let mut r = BufReader::with_capacity(COPY_BUF_LEN, chain);
            hash_jpeg_payload(&mut r)?
        };
        drain_eof(&mut TeeReader { inner: &mut file, hasher: Some(&mut full_hasher) })?;
        let full_hex = full_hasher.finalize().to_hex().to_string();
        return Ok(match parsed {
            Some(hex) => (full_hex, Some(PayloadHash { hex, kind: "jpeg_payload" })),
            None => (full_hex.clone(), Some(PayloadHash { hex: full_hex, kind: "full" })),
        });
    }
    if n == 8 && &magic == PNG_SIG {
        let parsed = {
            let mut r = BufReader::with_capacity(COPY_BUF_LEN, TeeReader { inner: &mut file, hasher: Some(&mut full_hasher) });
            hash_png_payload(&mut r)?
        };
        drain_eof(&mut TeeReader { inner: &mut file, hasher: Some(&mut full_hasher) })?;
        let full_hex = full_hasher.finalize().to_hex().to_string();
        return Ok(match parsed {
            Some(hex) => (full_hex, Some(PayloadHash { hex, kind: "png_payload" })),
            None => (full_hex.clone(), Some(PayloadHash { hex: full_hex, kind: "full" })),
        });
    }
    let mut buf = vec![0u8; 1024 * 1024];
    loop {
        let count = file.read(&mut buf)?;
        if count == 0 { break; }
        full_hasher.update(&buf[..count]);
    }
    let full_hex = full_hasher.finalize().to_hex().to_string();
    Ok((full_hex.clone(), Some(PayloadHash { hex: full_hex, kind: "full" })))
}

/// 仅对 JPEG/PNG 计算元数据无关 PayloadHash；其余格式直接返回 `Ok(None)`，避免在增量扫盘中读大文件。
pub fn payload_blake3_if_invariant(path: &Path) -> Result<Option<PayloadHash>> {
    let mut file = File::open(path)?;
    let mut magic = [0u8; 8];
    let n = file.read(&mut magic)?;
    if n >= 2 && magic[0] == 0xFF && magic[1] == 0xD8 {
        let mut r = BufReader::with_capacity(COPY_BUF_LEN, Cursor::new(&magic[2..n]).chain(file));
        return Ok(hash_jpeg_payload(&mut r)?.map(|hex| PayloadHash { hex, kind: "jpeg_payload" }));
    }
    if n == 8 && &magic == PNG_SIG {
        let mut r = BufReader::with_capacity(COPY_BUF_LEN, file);
        return Ok(hash_png_payload(&mut r)?.map(|hex| PayloadHash { hex, kind: "png_payload" }));
    }
    Ok(None)
}

/// 计算跳过 EXIF/IPTC/XMP 等元数据段后的媒体主体 BLAKE3 指纹；异常结构回退全文件哈希。
pub fn payload_blake3(path: &Path) -> Result<PayloadHash> {
    if let Some(ph) = payload_blake3_if_invariant(path)? {
        return Ok(ph);
    }
    Ok(PayloadHash { hex: crate::scanner::full_blake3(path)?, kind: "full" })
}

fn hash_jpeg_payload(r: &mut impl BufRead) -> Result<Option<String>> {
    let (mut hasher, mut pending): (_, Option<u8>) = (Hasher::new(), None);
    hasher.update(&[0xFF, 0xD8]);
    loop {
        let marker = match pending.take() {
            Some(m) => m,
            None => match read_next_jpeg_marker(r)? {
                Some(m) => m,
                None => return Ok(None),
            },
        };
        if marker == 0xD9 { hasher.update(&[0xFF, 0xD9]); return Ok(Some(hasher.finalize().to_hex().to_string())); }
        if marker == 0xD8 || marker == 0x01 || (0xD0..=0xD7).contains(&marker) { hasher.update(&[0xFF, marker]); continue; }
        let mut len_buf = [0u8; 2];
        if r.read_exact(&mut len_buf).is_err() { return Ok(None); }
        let seg_len = u16::from_be_bytes(len_buf) as u64;
        if seg_len < 2 { return Ok(None); }
        let payload_len = seg_len - 2;
        if matches!(marker, 0xE1 | 0xED | 0xFE) {
            if !skip_exact(r, payload_len)? { return Ok(None); }
            continue;
        }
        hasher.update(&[0xFF, marker, len_buf[0], len_buf[1]]);
        if !stream_hash_exact(r, &mut hasher, payload_len)? { return Ok(None); }
        if marker == 0xDA {
            pending = hash_jpeg_scan(r, &mut hasher)?;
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

fn hash_jpeg_scan(r: &mut impl BufRead, hasher: &mut Hasher) -> Result<Option<u8>> {
    let mut pending_ff = false;
    loop {
        let buf = r.fill_buf()?;
        let n = buf.len();
        if n == 0 { return Ok(None); }
        let (mut start, mut i) = (0usize, 0usize);
        while i < n {
            let byte = buf[i];
            if pending_ff {
                if byte == 0xFF { hasher.update(&[0xFF]); i += 1; continue; }
                pending_ff = false;
                if byte == 0x00 || (0xD0..=0xD7).contains(&byte) {
                    hasher.update(&[0xFF, byte]);
                    start = i + 1;
                } else {
                    r.consume(i + 1);
                    return Ok(Some(byte));
                }
            } else if byte == 0xFF {
                if i > start { hasher.update(&buf[start..i]); }
                start = i + 1; pending_ff = true;
            }
            i += 1;
        }
        if !pending_ff && start < n { hasher.update(&buf[start..n]); }
        r.consume(n);
    }
}

fn hash_png_payload(r: &mut impl BufRead) -> Result<Option<String>> {
    let (mut hasher, mut hdr) = (Hasher::new(), [0u8; 8]);
    hasher.update(PNG_SIG);
    while r.read_exact(&mut hdr).is_ok() {
        let chunk_len = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]) as u64;
        let total = chunk_len.saturating_add(4);
        if chunk_len > MAX_CHUNK_BYTES { return Ok(None); }
        let kind = &hdr[4..8];
        if matches!(kind, b"tEXt" | b"zTXt" | b"iTXt" | b"eXIf" | b"tIME") {
            if !skip_exact(r, total)? { return Ok(None); }
            continue;
        }
        hasher.update(&hdr);
        if !stream_hash_exact(r, &mut hasher, total)? { return Ok(None); }
        if kind == b"IEND" { return Ok(Some(hasher.finalize().to_hex().to_string())); }
    }
    Ok(None)
}

fn skip_exact(r: &mut impl Read, mut rem: u64) -> Result<bool> {
    let mut buf = [0u8; 8192];
    while rem > 0 {
        let take = rem.min(buf.len() as u64) as usize;
        let n = r.read(&mut buf[..take])?;
        if n == 0 { return Ok(false); }
        rem -= n as u64;
    }
    Ok(true)
}

fn drain_eof(r: &mut impl Read) -> Result<()> {
    let mut buf = [0u8; COPY_BUF_LEN];
    while r.read(&mut buf)? != 0 {}
    Ok(())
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

pub fn matches_precomputed_payload_hash(tx: &Transaction<'_>, file_id: &str, actual: &PayloadHash) -> Result<bool> {
    if actual.kind == "full" { return Ok(false); }
    let stored: Option<(String, String, Option<String>)> = tx.prepare_cached(
        "SELECT ph.payload_hash, ph.hash_kind, f.blake3_hash FROM analysis_payload_hashes ph
         JOIN file_instances f ON f.file_id = ph.file_id WHERE ph.file_id = ?1",
    )?.query_row([file_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?))).optional()?;
    let Some((expected, kind, Some(_))) = stored else { return Ok(false); };
    Ok(actual.kind == kind && actual.hex == expected)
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
    if !supports_in_place_note_embed(path) { return Ok(false); }
    let Ok(meta) = fs::symlink_metadata(path) else { return Ok(false); };
    if meta.file_type().is_symlink() || !meta.is_file() || meta.permissions().readonly() {
        return Ok(false);
    }
    let ext = path.extension().and_then(|e| e.to_str()).unwrap_or("jpg");
    let is_png = ext.eq_ignore_ascii_case("png");
    if !is_png && !cfg!(target_os = "macos") { return Ok(false); }
    let tmp = path.parent().unwrap_or_else(|| Path::new(".")).join(format!(".potags-note.{}.tmp.{ext}", crate::engine::uuid()));
    let res = if is_png { write_png_note(path, &tmp, note) } else { write_imageio_note(path, &tmp, note) };
    if !matches!(res, Ok(true)) { let _ = fs::remove_file(&tmp); return res; }
    if let Err(err) = fs::set_permissions(&tmp, meta.permissions())
        .and_then(|_| File::open(&tmp))
        .and_then(|f| f.sync_all())
        .and_then(|_| fs::rename(&tmp, path))
    {
        let _ = fs::remove_file(&tmp);
        return Err(err.into());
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
    let row: Option<(String, String, String, Option<String>, String)> = tx.prepare_cached(
        "SELECT f.file_id, r.abs_path, f.rel_path, f.blake3_hash, f.hash_state FROM file_instances f
         JOIN watch_roots r ON r.root_id = f.watch_root_id
         JOIN logical_assets a ON a.asset_id = f.asset_id
         WHERE f.asset_id = ?1 AND f.role = 'primary' AND f.hash_state != 'missing'
           AND r.is_online = 1 AND a.vault_state = 'none' AND a.is_deleted = 0
           AND COALESCE(a.ai_provenance_kind, '') != 'c2pa_verified'
           AND NOT EXISTS (SELECT 1 FROM asset_signals s WHERE s.asset_id = a.asset_id AND s.signal_type = 'c2pa_manifest')
         LIMIT 1",
    )?.query_row([asset_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?))).optional()?;
    let Some((file_id, root_abs, rel_path, old_blake3, hash_state)) = row else { return Ok(false); };
    if !crate::vault_ops::is_safe_rel_path(&rel_path) { return Ok(false); }
    let abs_path = Path::new(&root_abs).join(rel_path);
    if !supports_in_place_note_embed(&abs_path) || !abs_path.is_file() { return Ok(false); }
    let existing_kind: Option<String> = tx.prepare_cached(
        "SELECT hash_kind FROM analysis_payload_hashes WHERE file_id = ?1",
    )?.query_row([&file_id], |r| r.get(0)).optional()?;
    let ph_kind = match existing_kind {
        Some(k) => k,
        None => upsert_payload_hash(tx, &file_id, asset_id, &abs_path, now)?
            .map(|h| h.kind.to_string())
            .unwrap_or_default(),
    };
    if ph_kind != "jpeg_payload" && ph_kind != "png_payload" { return Ok(false); }
    if !embed_note_into_image(&abs_path, note)? { return Ok(false); }
    let meta = fs::metadata(&abs_path)?;
    let (size, mtime) = (meta.len() as i64, crate::scanner::mtime_ns(&meta));
    let (quick, _) = crate::scanner::quick_hash(&abs_path, meta.len())?;
    let new_id = crate::scan_cache::identity(&abs_path, &meta);
    let need_full_rehash = old_blake3.is_some() || hash_state == "verified";
    let new_blake3 = if need_full_rehash {
        Some(crate::scanner::full_blake3(&abs_path)?)
    } else {
        None
    };
    if need_full_rehash {
        tx.prepare_cached(
            "UPDATE file_instances SET byte_size = ?1, mtime_ns = ?2, quick_hash = ?3, blake3_hash = ?4, last_verified_at = ?5 WHERE file_id = ?6",
        )?.execute(params![size, mtime, quick, new_blake3, now, file_id])?;
    } else {
        tx.prepare_cached(
            "UPDATE file_instances SET byte_size = ?1, mtime_ns = ?2, quick_hash = ?3, last_verified_at = ?4 WHERE file_id = ?5",
        )?.execute(params![size, mtime, quick, now, file_id])?;
    }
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

    #[test]
    fn hash_file_both_matches_full_and_payload_hashes() {
        let dir = tempfile::tempdir().unwrap();
        let img = image::RgbImage::from_fn(20, 12, |x, y| image::Rgb([(x * 11) as u8, (y * 17) as u8, 80]));
        let jpg_path = dir.path().join("both.jpg");
        let png_path = dir.path().join("both.png");
        let raw_path = dir.path().join("clip.mp4");
        let bad_jpg = dir.path().join("trunc.jpg");
        img.save(&jpg_path).unwrap();
        img.save(&png_path).unwrap();
        fs::write(&raw_path, b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom").unwrap();
        fs::write(&bad_jpg, b"\xFF\xD8\xFF\xE0\x00\x10JFIF").unwrap();

        for (p, expected_kind) in [(&jpg_path, "jpeg_payload"), (&png_path, "png_payload"), (&raw_path, "full"), (&bad_jpg, "full")] {
            let (full, payload) = hash_file_both(p).unwrap();
            assert_eq!(full, crate::scanner::full_blake3(p).unwrap());
            let payload = payload.unwrap();
            assert_eq!(payload.kind, expected_kind);
            assert_eq!(payload, payload_blake3(p).unwrap());
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn sync_note_recomputes_blake3_hash_for_full_hash_formats() {
        let dir = tempfile::tempdir().unwrap();
        let tiff_path = dir.path().join("sample.tiff");
        let jpg_c2pa_path = dir.path().join("c2pa.jpg");
        let jpg_c2pa_sig_path = dir.path().join("c2pa_sig.jpg");
        let jpg_ro_path = dir.path().join("readonly.jpg");
        let jpg_ok_path = dir.path().join("editable.jpg");
        let png_ok_path = dir.path().join("editable.png");
        let jpg_sym_path = dir.path().join("link.jpg");
        let img = image::RgbImage::from_fn(24, 16, |x, y| image::Rgb([(x * 9) as u8, (y * 14) as u8, 90]));
        img.save(&tiff_path).unwrap();
        img.save(&jpg_c2pa_path).unwrap();
        img.save(&jpg_c2pa_sig_path).unwrap();
        img.save(&jpg_ro_path).unwrap();
        img.save(&jpg_ok_path).unwrap();
        img.save(&png_ok_path).unwrap();
        std::os::unix::fs::symlink(&jpg_ok_path, &jpg_sym_path).unwrap();
        let mut ro_perm = fs::metadata(&jpg_ro_path).unwrap().permissions();
        ro_perm.set_readonly(true);
        fs::set_permissions(&jpg_ro_path, ro_perm).unwrap();

        let tiff_before = crate::scanner::full_blake3(&tiff_path).unwrap();
        let c2pa_before = crate::scanner::full_blake3(&jpg_c2pa_path).unwrap();
        let c2pa_sig_before = crate::scanner::full_blake3(&jpg_c2pa_sig_path).unwrap();
        let ro_before = crate::scanner::full_blake3(&jpg_ro_path).unwrap();
        let ok_payload_before = payload_blake3(&jpg_ok_path).unwrap();
        let png_payload_before = payload_blake3(&png_ok_path).unwrap();

        let mut db = crate::db::Database::memory().unwrap();
        let now = "2026-12-26T00:00:00Z";
        db.conn.execute(
            "INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at) VALUES('lib-1', '主库', 1, ?1, ?1)",
            [now],
        ).unwrap();
        db.conn.execute(
            "INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, is_online, auto_ingest_new, created_at)
             VALUES('root-1', 'lib-1', '测试', ?1, 1, 1, ?2)",
            params![dir.path().to_string_lossy().as_ref(), now],
        ).unwrap();
        for (aid, fid, name, mime, hash, prov) in [
            ("a-tiff", "f-tiff", "sample.tiff", "image/tiff", &tiff_before, "unknown"),
            ("a-c2pa", "f-c2pa", "c2pa.jpg", "image/jpeg", &c2pa_before, "c2pa_verified"),
            ("a-c2pa-sig", "f-c2pa-sig", "c2pa_sig.jpg", "image/jpeg", &c2pa_sig_before, "unknown"),
            ("a-ro", "f-ro", "readonly.jpg", "image/jpeg", &ro_before, "unknown"),
            ("a-sym", "f-sym", "link.jpg", "image/jpeg", &ok_payload_before.hex, "unknown"),
            ("a-ok", "f-ok", "editable.jpg", "image/jpeg", &ok_payload_before.hex, "unknown"),
            ("a-png", "f-png", "editable.png", "image/png", &png_payload_before.hex, "unknown"),
        ] {
            db.conn.execute(
                "INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename, ai_provenance_kind, imported_at, updated_at)
                 VALUES(?1, 'lib-1', 'photo', ?2, ?3, ?4, ?4)",
                params![aid, name, prov, now],
            ).unwrap();
            db.conn.execute(
                "INSERT INTO file_instances(file_id, asset_id, watch_root_id, rel_path, role, mime_type, byte_size, mtime_ns, quick_hash, blake3_hash, hash_state, created_at)
                 VALUES(?1, ?2, 'root-1', ?3, 'primary', ?4, 1, 1, 'q', ?5, 'verified', ?6)",
                params![fid, aid, name, mime, hash, now],
            ).unwrap();
        }
        db.conn.execute(
            "INSERT INTO asset_signals(signal_id, asset_id, signal_type, extractor_name, extractor_version, payload_json, created_at, updated_at)
             VALUES('sig-c2pa', 'a-c2pa-sig', 'c2pa_manifest', 'c2pa-rs', '0.92', '{}', ?1, ?1)",
            [now],
        ).unwrap();

        let tx = db.tx().unwrap();
        assert!(!sync_note_to_primary_photo(&tx, "a-tiff", "TIFF 原片备注", now).unwrap());
        assert!(!sync_note_to_primary_photo(&tx, "a-c2pa", "C2PA 备注", now).unwrap());
        assert!(!sync_note_to_primary_photo(&tx, "a-c2pa-sig", "C2PA 信号备注", now).unwrap());
        assert!(!sync_note_to_primary_photo(&tx, "a-ro", "只读备注", now).unwrap());
        assert!(!sync_note_to_primary_photo(&tx, "a-sym", "软链备注", now).unwrap());
        assert!(sync_note_to_primary_photo(&tx, "a-ok", "JPEG 安全备注", now).unwrap());
        assert!(sync_note_to_primary_photo(&tx, "a-png", "PNG 安全备注", now).unwrap());
        tx.commit().unwrap();

        assert_eq!(crate::scanner::full_blake3(&tiff_path).unwrap(), tiff_before);
        assert_eq!(crate::scanner::full_blake3(&jpg_c2pa_path).unwrap(), c2pa_before);
        assert_eq!(crate::scanner::full_blake3(&jpg_c2pa_sig_path).unwrap(), c2pa_sig_before);
        assert_eq!(crate::scanner::full_blake3(&jpg_ro_path).unwrap(), ro_before);
        assert_eq!(payload_blake3(&jpg_ok_path).unwrap(), ok_payload_before);
        assert_eq!(payload_blake3(&png_ok_path).unwrap(), png_payload_before);
        let mut restore_perm = fs::metadata(&jpg_ro_path).unwrap().permissions();
        restore_perm.set_readonly(false);
        let _ = fs::set_permissions(&jpg_ro_path, restore_perm);
    }
}
