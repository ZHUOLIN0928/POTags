//! 4 MiB 分块流式加密归档（`POTAGSENC3` 兼容解包与 `POTAGSENC4` 默认导出），支持多 GB 4K 视频与大批量原片恒定内存（~8MB）导出与恢复。
use crate::{
    export_crypto::{
        decrypt_archive, derive_cipher, parse_kdf_costs, safe_unpack_tar, safe_unpack_tar_reader,
    },
    export_ops::ExportManifest,
    export_pq_crypto::{encrypt_manifest_pq_v4, unpack_pq_v4_archive, PQ_MAGIC_V4, PQ_V4_CHUNK_BYTES},
    vault_crypto::ZeroizingVec,
};
use anyhow::{anyhow, Result};
use chacha20poly1305::{
    aead::{Aead, Payload},
    XChaCha20Poly1305, XNonce,
};
use serde_json::Value;
use std::{
    fs::{self, File},
    io::{self, BufReader, Read, Write},
    path::{Path, PathBuf},
};

pub(crate) fn unique_archive_tmp(dst: &Path) -> PathBuf {
    let fname = dst.file_name().and_then(|s| s.to_str()).unwrap_or("archive");
    dst.with_file_name(format!(".{fname}.{}.tmp", uuid::Uuid::new_v4().simple()))
}

const ENC_MAGIC_V3: &str = "POTAGSENC3";
pub(crate) const ENC_STREAM_CHUNK_BYTES: usize = 4 * 1024 * 1024;
const MAX_INMEM_LEGACY_ARCHIVE_BYTES: u64 = 512 * 1024 * 1024;

pub(crate) fn enc_chunk_nonce(base: &[u8; 24], index: u64) -> [u8; 24] {
    let mut n = *base;
    let idx_bytes = index.to_le_bytes();
    for i in 0..8 {
        n[16 + i] ^= idx_bytes[i];
    }
    n
}

pub(crate) fn enc_chunk_aad(header: &[u8], index: u64, is_final: bool) -> Vec<u8> {
    let mut aad = Vec::with_capacity(header.len() + 9);
    aad.extend_from_slice(header);
    aad.extend_from_slice(&index.to_le_bytes());
    aad.push(u8::from(is_final));
    aad
}

pub(crate) struct ChunkedEncryptWriter<W: Write> {
    inner: W,
    cipher: XChaCha20Poly1305,
    header_bytes: Vec<u8>,
    base_nonce: [u8; 24],
    buf: ZeroizingVec,
    chunk_size: usize,
    chunk_idx: u64,
    finished: bool,
}

impl<W: Write> ChunkedEncryptWriter<W> {
    pub(crate) fn new(
        inner: W,
        cipher: XChaCha20Poly1305,
        header_bytes: Vec<u8>,
        base_nonce: [u8; 24],
        chunk_size: usize,
    ) -> Self {
        let cs = chunk_size.max(1024);
        Self {
            inner,
            cipher,
            header_bytes,
            base_nonce,
            buf: ZeroizingVec(Vec::with_capacity(cs.min(ENC_STREAM_CHUNK_BYTES))),
            chunk_size: cs,
            chunk_idx: 0,
            finished: false,
        }
    }

    fn emit_chunk(&mut self, data: &[u8], is_final: bool) -> io::Result<()> {
        let nonce = enc_chunk_nonce(&self.base_nonce, self.chunk_idx);
        let aad = enc_chunk_aad(&self.header_bytes, self.chunk_idx, is_final);
        let ct = self
            .cipher
            .encrypt(XNonce::from_slice(&nonce), Payload { msg: data, aad: &aad })
            .map_err(|_| io::Error::other("CRYPTO_AUTH_FAILED"))?;
        self.inner.write_all(&[u8::from(is_final)])?;
        self.inner.write_all(&(ct.len() as u32).to_le_bytes())?;
        self.inner.write_all(&ct)?;
        self.chunk_idx += 1;
        Ok(())
    }

    pub(crate) fn finish(mut self) -> io::Result<W> {
        if !self.finished {
            let tail = ZeroizingVec(std::mem::take(&mut self.buf.0));
            self.emit_chunk(&tail, true)?;
            self.inner.flush()?;
            self.finished = true;
        }
        Ok(self.inner)
    }
}

impl<W: Write> Write for ChunkedEncryptWriter<W> {
    fn write(&mut self, mut input: &[u8]) -> io::Result<usize> {
        let total = input.len();
        while !input.is_empty() {
            if self.buf.len() == self.chunk_size {
                let nonce = enc_chunk_nonce(&self.base_nonce, self.chunk_idx);
                let aad = enc_chunk_aad(&self.header_bytes, self.chunk_idx, false);
                let ct = self
                    .cipher
                    .encrypt(XNonce::from_slice(&nonce), Payload { msg: &self.buf, aad: &aad })
                    .map_err(|_| io::Error::other("CRYPTO_AUTH_FAILED"))?;
                self.inner.write_all(&[0u8])?;
                self.inner.write_all(&(ct.len() as u32).to_le_bytes())?;
                self.inner.write_all(&ct)?;
                self.chunk_idx += 1;
                self.buf.0.clear();
            }
            let take = (self.chunk_size - self.buf.len()).min(input.len());
            self.buf.0.extend_from_slice(&input[..take]);
            input = &input[take..];
        }
        Ok(total)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.inner.flush()
    }
}

pub(crate) struct ChunkedDecryptReader<R: Read> {
    inner: R,
    cipher: XChaCha20Poly1305,
    header_bytes: Vec<u8>,
    base_nonce: [u8; 24],
    max_ct_len: usize,
    chunk_idx: u64,
    eof: bool,
    ct_buf: Vec<u8>,
    plain_buf: ZeroizingVec,
    plain_pos: usize,
}

impl<R: Read> ChunkedDecryptReader<R> {
    pub(crate) fn new(
        inner: R,
        cipher: XChaCha20Poly1305,
        header_bytes: Vec<u8>,
        base_nonce: [u8; 24],
        max_ct_len: usize,
    ) -> Self {
        Self {
            inner,
            cipher,
            header_bytes,
            base_nonce,
            max_ct_len,
            chunk_idx: 0,
            eof: false,
            ct_buf: Vec::new(),
            plain_buf: ZeroizingVec(Vec::new()),
            plain_pos: 0,
        }
    }
}

impl<R: Read> Read for ChunkedDecryptReader<R> {
    fn read(&mut self, out: &mut [u8]) -> io::Result<usize> {
        while self.plain_pos >= self.plain_buf.len() {
            if self.eof {
                return Ok(0);
            }
            let mut frame = [0u8; 5];
            self.inner
                .read_exact(&mut frame)
                .map_err(|_| io::Error::other("CRYPTO_AUTH_FAILED"))?;
            let is_final = match frame[0] {
                0 => false,
                1 => true,
                _ => return Err(io::Error::other("CRYPTO_AUTH_FAILED")),
            };
            let ct_len = u32::from_le_bytes([frame[1], frame[2], frame[3], frame[4]]) as usize;
            if ct_len < 16 || ct_len > self.max_ct_len {
                return Err(io::Error::other("CRYPTO_AUTH_FAILED"));
            }
            self.ct_buf.resize(ct_len, 0);
            self.inner
                .read_exact(&mut self.ct_buf)
                .map_err(|_| io::Error::other("CRYPTO_AUTH_FAILED"))?;
            let nonce = enc_chunk_nonce(&self.base_nonce, self.chunk_idx);
            let aad = enc_chunk_aad(&self.header_bytes, self.chunk_idx, is_final);
            self.plain_buf = ZeroizingVec(self
                .cipher
                .decrypt(XNonce::from_slice(&nonce), Payload { msg: &self.ct_buf, aad: &aad })
                .map_err(|_| io::Error::other("CRYPTO_AUTH_FAILED"))?);
            self.plain_pos = 0;
            self.chunk_idx += 1;
            if is_final {
                let mut trailing = [0u8; 1];
                if self.inner.read(&mut trailing)? != 0 {
                    return Err(io::Error::other("CRYPTO_AUTH_FAILED"));
                }
                self.eof = true;
            }
        }
        let avail = self.plain_buf.len() - self.plain_pos;
        let n = avail.min(out.len());
        out[..n].copy_from_slice(&self.plain_buf[self.plain_pos..self.plain_pos + n]);
        self.plain_pos += n;
        Ok(n)
    }
}

pub(crate) fn encrypt_manifest_to_file(
    manifest: &ExportManifest,
    archive_path: &Path,
    passphrase: &str,
) -> Result<(Value, String)> {
    encrypt_manifest_pq_v4(manifest, archive_path, passphrase, PQ_V4_CHUNK_BYTES)
}

pub(crate) fn unpack_encrypted_archive_file(
    archive_path: &Path,
    passphrase: &str,
    restore_dir: &Path,
) -> Result<()> {
    let mut peek = [0u8; 11];
    let n = File::open(archive_path)
        .map_err(|_| anyhow!("INVALID_PARAMS"))?
        .read(&mut peek)?;
    if n == 11 && &peek == PQ_MAGIC_V4 {
        return unpack_pq_v4_archive(archive_path, passphrase, restore_dir);
    }
    if n == 11 && &peek == b"POTAGSENC3|" {
        let mut reader = BufReader::new(File::open(archive_path).map_err(|_| anyhow!("INVALID_PARAMS"))?);
        let mut header_bytes = Vec::new();
        let mut b = [0u8; 1];
        loop {
            if reader.read(&mut b)? == 0 || header_bytes.len() > 512 {
                return Err(anyhow!("CRYPTO_AUTH_FAILED"));
            }
            if b[0] == 0 {
                break;
            }
            header_bytes.push(b[0]);
        }
        let header = std::str::from_utf8(&header_bytes).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let mut parts = header.split('|');
        let magic = parts.next().ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let cost_part = parts.next().ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let salt_hex = parts.next().ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
        if magic != ENC_MAGIC_V3 || parts.next().is_some() || salt_hex.len() < 16 || hex::decode(salt_hex).is_err() {
            return Err(anyhow!("CRYPTO_AUTH_FAILED"));
        }
        let (m_cost, t_cost, p_cost) = parse_kdf_costs(cost_part)?;
        let cipher = derive_cipher(passphrase, salt_hex.as_bytes(), m_cost, t_cost, p_cost)?;
        let mut base_nonce = [0u8; 24];
        reader.read_exact(&mut base_nonce).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
        let dec_reader = ChunkedDecryptReader::new(
            reader,
            cipher,
            header_bytes,
            base_nonce,
            ENC_STREAM_CHUNK_BYTES + 1024,
        );
        return safe_unpack_tar_reader(dec_reader, restore_dir);
    }
    let is_legacy_v2 = n == 11 && &peek == b"POTAGSENC2|";
    let is_legacy_v1 = n >= 10 && &peek[..10] == b"POTAGSENC1";
    if !is_legacy_v2 && !is_legacy_v1 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let file_len = fs::metadata(archive_path)
        .map_err(|_| anyhow!("INVALID_PARAMS"))?
        .len();
    if file_len > MAX_INMEM_LEGACY_ARCHIVE_BYTES {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let raw = fs::read(archive_path).map_err(|_| anyhow!("INVALID_PARAMS"))?;
    safe_unpack_tar(&decrypt_archive(&raw, passphrase)?, restore_dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export_crypto::write_tar;
    use crate::export_ops::{ExportAsset, ExportFile};
    use rand::{rngs::OsRng, RngCore};
    use std::io::BufWriter;
    use tempfile::tempdir;

    fn encrypt_manifest_streaming_v3(
        manifest: &ExportManifest,
        archive_path: &Path,
        passphrase: &str,
        chunk_size: usize,
    ) -> Result<()> {
        const M_COST: u32 = 19_456;
        const T_COST: u32 = 2;
        const P_COST: u32 = 1;
        let mut salt_raw = [0u8; 16];
        let mut base_nonce = [0u8; 24];
        OsRng.fill_bytes(&mut salt_raw);
        OsRng.fill_bytes(&mut base_nonce);
        let salt_hex = hex::encode(salt_raw);
        let header = format!("{ENC_MAGIC_V3}|{M_COST},{T_COST},{P_COST}|{salt_hex}");
        let cipher = derive_cipher(passphrase, salt_hex.as_bytes(), M_COST, T_COST, P_COST)?;
        let tmp = unique_archive_tmp(archive_path);
        let res = (|| -> Result<()> {
            let mut file = BufWriter::new(File::create(&tmp)?);
            file.write_all(header.as_bytes())?;
            file.write_all(&[0])?;
            file.write_all(&base_nonce)?;
            let writer = ChunkedEncryptWriter::new(
                file,
                cipher,
                header.into_bytes(),
                base_nonce,
                chunk_size,
            );
            let writer = write_tar(writer, manifest)?;
            let mut file = writer.finish()?;
            file.flush()?;
            file.get_ref().sync_all()?;
            drop(file);
            fs::rename(&tmp, archive_path)?;
            Ok(())
        })();
        if res.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        res
    }

    #[test]
    fn streaming_v3_archive_roundtrip_and_tamper_rejected() {
        let dir = tempdir().unwrap();
        let media = dir.path().join("clip.bin");
        let payload: Vec<u8> = (0..(16_384 * 3 + 333)).map(|i| (i % 239) as u8).collect();
        fs::write(&media, &payload).unwrap();
        let manifest = ExportManifest {
            library_id: "lib-1".into(),
            library_name: "Demo".into(),
            assets: vec![ExportAsset {
                asset_id: "b3:1".into(),
                media_kind: "video".into(),
                primary_filename: "clip.bin".into(),
                captured_at: None,
                imported_at: "2026-12-14T00:00:00Z".into(),
                width: None,
                height: None,
                duration_ms: None,
                orientation: 1,
                gps_lat: None,
                gps_lon: None,
                location_label: None,
                camera_make: None,
                camera_model: None,
                lens_model: None,
                is_favorite: false,
                rating: 0,
                ai_provenance_kind: "camera_original".into(),
                vault_state: "none".into(),
                files: vec![ExportFile {
                    rel_path: "clip.bin".into(),
                    role: "primary".into(),
                    mime_type: "video/mp4".into(),
                    byte_size: payload.len() as i64,
                    mtime_ns: 0,
                    quick_hash: "q".into(),
                    blake3_hash: None,
                    watch_root_id: "root-1".into(),
                    abs_path: media.clone(),
                }],
                signals: Vec::new(),
            }],
        };
        let archive = dir.path().join("out.potagsenc");
        encrypt_manifest_streaming_v3(&manifest, &archive, "secret-pass", 16_384).unwrap();
        assert!(fs::read(&archive).unwrap().starts_with(b"POTAGSENC3|"));

        let restore = dir.path().join("restored");
        unpack_encrypted_archive_file(&archive, "secret-pass", &restore).unwrap();
        assert_eq!(fs::read(restore.join("files/clip.bin")).unwrap(), payload);

        // 错误密码或尾部篡改必须失败
        assert!(unpack_encrypted_archive_file(&archive, "wrong-pass", &dir.path().join("r2")).is_err());
        let mut tampered = fs::read(&archive).unwrap();
        let last = tampered.len() - 1;
        tampered[last] ^= 0x55;
        fs::write(&archive, &tampered).unwrap();
        assert!(unpack_encrypted_archive_file(&archive, "secret-pass", &dir.path().join("r3")).is_err());
    }
}
