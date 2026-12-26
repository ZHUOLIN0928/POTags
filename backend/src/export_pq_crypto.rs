//! 4-tier post-quantum streaming encrypted archive (`POTAGSENC4`).
//! Zero-compression TAR wrapped in XChaCha20-Poly1305 chunks with dual unlock slots:
//! Argon2id (64 MiB, t=3, p=1) passphrase + 256-bit recovery key (BLAKE3 KDF).
use crate::{
    export_crypto::{safe_unpack_tar_reader, write_tar},
    export_ops::ExportManifest,
    export_stream_crypto::{unique_archive_tmp, ChunkedDecryptReader, ChunkedEncryptWriter},
    vault_crypto::{zeroize_bytes, ZeroizingKey, ZeroizingVec},
};
use anyhow::{anyhow, Result};
use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{aead::{Aead, KeyInit, Payload}, XChaCha20Poly1305, XNonce};
use rand::{rngs::OsRng, RngCore};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{fs::{self, File}, io::{BufRead, BufReader, BufWriter, Read, Write}, path::Path};

pub(crate) const PQ_MAGIC_V4: &[u8; 11] = b"POTAGSENC4\n";
pub(crate) const PQ_HEADER_DELIM: &[u8; 5] = b"\n---\n";
pub(crate) const PQ_MAX_HEADER_BYTES: usize = 8192;
pub(crate) const PQ_V4_CHUNK_BYTES: usize = 65_536;
pub(crate) const PQ_ARGON2_M_COST: u32 = 65_536;
pub(crate) const PQ_ARGON2_T_COST: u32 = 3;
pub(crate) const PQ_ARGON2_P_COST: u32 = 1;

const PQ_FORMAT_V4: &str = "potags-age-pq4";
const PQ_TIER_V4: &str = "4-tier-256bit-quantum-resistant";
const REC_CHK_DOMAIN: &[u8] = b"potags-rec-chk:";
const REC_KDF_DOMAIN: &[u8] = b"potags-enc4-recovery-key-v1:";

#[derive(Serialize, Deserialize)]
struct PqHeader {
    version: u32,
    format: String,
    pq_tier: String,
    compression: String,
    cipher: String,
    chunk_size: usize,
    base_nonce_hex: String,
    slots: Vec<PqSlot>,
}

#[derive(Serialize, Deserialize)]
struct PqSlot {
    #[serde(rename = "type")]
    slot_type: String,
    kdf: String,
    #[serde(skip_serializing_if = "Option::is_none")] m_cost: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")] t_cost: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")] p_cost: Option<u32>,
    salt_hex: String,
    wrap_nonce_hex: String,
    wrapped_key_hex: String,
}

fn recovery_checksum(raw: &[u8; 32]) -> [u8; 2] {
    let mut input = ZeroizingVec(Vec::with_capacity(REC_CHK_DOMAIN.len() + 32));
    input.0.extend_from_slice(REC_CHK_DOMAIN);
    input.0.extend_from_slice(raw);
    let b = *blake3::hash(&input).as_bytes();
    [b[0], b[1]]
}

pub(crate) fn format_recovery_key(raw: &[u8; 32]) -> String {
    let h = hex::encode_upper(raw);
    let chk = hex::encode_upper(recovery_checksum(raw));
    let groups: Vec<&str> = (0..8).map(|i| &h[i * 8..(i + 1) * 8]).collect();
    format!("POTAGS-REC-{}-{chk}", groups.join("-"))
}

fn normalize_secret_compact(input: &str) -> ZeroizingVec {
    let mut out = ZeroizingVec(Vec::with_capacity(input.len()));
    for c in input.chars().filter(|c| !c.is_ascii_whitespace() && *c != '-') {
        let mut buf = [0u8; 4];
        out.0.extend_from_slice(c.to_ascii_uppercase().encode_utf8(&mut buf).as_bytes());
    }
    out
}

fn parse_recovery_key_from_compact(cleaned: &[u8]) -> Option<ZeroizingKey> {
    let hex_part = cleaned.strip_prefix(b"POTAGSREC")?;
    if hex_part.len() != 68 || !hex_part.iter().all(|b| b.is_ascii_hexdigit()) { return None; }
    let decoded = ZeroizingVec(hex::decode(hex_part).ok()?);
    let mut raw = ZeroizingKey([0u8; 32]);
    raw.0.copy_from_slice(&decoded[..32]);
    let expected = recovery_checksum(&raw);
    if ((decoded[32] ^ expected[0]) | (decoded[33] ^ expected[1])) != 0 { return None; }
    Some(raw)
}

fn wrap_aad(slot_type: &str, salt_hex: &str, base_nonce_hex: &str) -> Vec<u8> {
    format!("potags-enc4-wrap:{slot_type}:{salt_hex}:{base_nonce_hex}").into_bytes()
}

fn derive_argon2_key(pass: &str, salt: &[u8], m: u32, t: u32, p: u32) -> Result<ZeroizingKey> {
    if !(8..=262_144).contains(&m) || !(1..=16).contains(&t) || !(1..=8).contains(&p) {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let params = Params::new(m, t, p, Some(32)).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let mut key = ZeroizingKey([0u8; 32]);
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
        .hash_password_into(pass.as_bytes(), salt, &mut key.0)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    Ok(key)
}

fn derive_recovery_kek(raw_key: &[u8; 32], salt: &[u8]) -> ZeroizingKey {
    let mut input = ZeroizingVec(Vec::with_capacity(REC_KDF_DOMAIN.len() + 32 + salt.len()));
    input.0.extend_from_slice(REC_KDF_DOMAIN);
    input.0.extend_from_slice(raw_key);
    input.0.extend_from_slice(salt);
    ZeroizingKey(*blake3::hash(&input).as_bytes())
}

fn wrap_mfk(kek: &[u8; 32], mfk: &[u8; 32], stype: &str, salt_h: &str, bn_h: &str) -> Result<(String, String)> {
    let mut wn = [0u8; 24];
    OsRng.fill_bytes(&mut wn);
    let cipher = XChaCha20Poly1305::new_from_slice(kek).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let aad = wrap_aad(stype, salt_h, bn_h);
    let ct = cipher.encrypt(XNonce::from_slice(&wn), Payload { msg: mfk, aad: &aad })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    Ok((hex::encode(wn), hex::encode(ct)))
}

fn unwrap_mfk(kek: &[u8; 32], slot: &PqSlot, bn_h: &str) -> Result<ZeroizingKey> {
    let wn = hex::decode(&slot.wrap_nonce_hex).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let ct = hex::decode(&slot.wrapped_key_hex).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if wn.len() != 24 || ct.len() != 48 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let cipher = XChaCha20Poly1305::new_from_slice(kek).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let aad = wrap_aad(&slot.slot_type, &slot.salt_hex, bn_h);
    let plain = ZeroizingVec(cipher.decrypt(XNonce::from_slice(&wn), Payload { msg: &ct, aad: &aad })
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?);
    if plain.len() != 32 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let mut mfk = ZeroizingKey([0u8; 32]);
    mfk.0.copy_from_slice(&plain);
    Ok(mfk)
}

pub(crate) fn encrypt_manifest_pq_v4(
    manifest: &ExportManifest,
    archive_path: &Path,
    passphrase: &str,
    chunk_size: usize,
) -> Result<(Value, String)> {
    let cs = chunk_size.clamp(1024, 4_194_304);
    let (mut mfk, mut raw_rec) = (ZeroizingKey([0u8; 32]), ZeroizingKey([0u8; 32]));
    let (mut base_nonce, mut p_salt, mut r_salt) = ([0u8; 24], [0u8; 32], [0u8; 32]);
    OsRng.fill_bytes(&mut mfk.0); OsRng.fill_bytes(&mut base_nonce);
    OsRng.fill_bytes(&mut p_salt); OsRng.fill_bytes(&mut r_salt); OsRng.fill_bytes(&mut raw_rec.0);

    let (bn_h, p_salt_h, r_salt_h) = (hex::encode(base_nonce), hex::encode(p_salt), hex::encode(r_salt));
    let recovery_key = format_recovery_key(&raw_rec);

    let p_kek = derive_argon2_key(passphrase, &p_salt, PQ_ARGON2_M_COST, PQ_ARGON2_T_COST, PQ_ARGON2_P_COST)?;
    let (p_wn, p_wk) = wrap_mfk(&p_kek, &mfk, "passphrase", &p_salt_h, &bn_h)?;
    drop(p_kek);

    let r_kek = derive_recovery_kek(&raw_rec, &r_salt);
    let (r_wn, r_wk) = wrap_mfk(&r_kek, &mfk, "recovery_key", &r_salt_h, &bn_h)?;
    drop(r_kek);
    drop(raw_rec);
    zeroize_bytes(&mut p_salt);
    zeroize_bytes(&mut r_salt);

    let header = PqHeader {
        version: 4, format: PQ_FORMAT_V4.into(), pq_tier: PQ_TIER_V4.into(),
        compression: "none".into(), cipher: "xchacha20-poly1305".into(),
        chunk_size: cs, base_nonce_hex: bn_h,
        slots: vec![
            PqSlot {
                slot_type: "passphrase".into(), kdf: "argon2id".into(),
                m_cost: Some(PQ_ARGON2_M_COST), t_cost: Some(PQ_ARGON2_T_COST), p_cost: Some(PQ_ARGON2_P_COST),
                salt_hex: p_salt_h.clone(), wrap_nonce_hex: p_wn, wrapped_key_hex: p_wk,
            },
            PqSlot {
                slot_type: "recovery_key".into(), kdf: "blake3-kdf-v1".into(),
                m_cost: None, t_cost: None, p_cost: None,
                salt_hex: r_salt_h, wrap_nonce_hex: r_wn, wrapped_key_hex: r_wk,
            },
        ],
    };
    let header_bytes = serde_json::to_vec(&header)?;
    let cipher = XChaCha20Poly1305::new_from_slice(&*mfk).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    drop(mfk);

    let tmp = unique_archive_tmp(archive_path);
    let res = (|| -> Result<()> {
        let mut file = BufWriter::new(File::create(&tmp)?);
        file.write_all(PQ_MAGIC_V4)?;
        file.write_all(&header_bytes)?;
        file.write_all(PQ_HEADER_DELIM)?;
        let mut file = write_tar(ChunkedEncryptWriter::new(file, cipher, header_bytes, base_nonce, cs), manifest)?.finish()?;
        file.flush()?;
        file.get_ref().sync_all()?;
        drop(file);
        fs::rename(&tmp, archive_path)?;
        Ok(())
    })();
    if res.is_err() { let _ = fs::remove_file(&tmp); }
    res?;
    Ok((json!({
        "version": 4, "format": PQ_FORMAT_V4, "pq_tier": PQ_TIER_V4, "compression": "none",
        "algorithm": "argon2id", "m_cost": PQ_ARGON2_M_COST, "t_cost": PQ_ARGON2_T_COST,
        "p_cost": PQ_ARGON2_P_COST, "salt": p_salt_h, "chunk_size": cs,
        "recovery_slot": true, "streaming": true,
    }), recovery_key))
}

fn read_pq_header<R: BufRead>(reader: &mut R) -> Result<(Vec<u8>, PqHeader, [u8; 24])> {
    let mut magic = [0u8; 11];
    reader.read_exact(&mut magic).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if &magic != PQ_MAGIC_V4 { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let mut hdr_bytes = Vec::new();
    let n = reader.by_ref().take((PQ_MAX_HEADER_BYTES + 1) as u64).read_until(b'\n', &mut hdr_bytes)?;
    if n == 0 || hdr_bytes.len() > PQ_MAX_HEADER_BYTES || hdr_bytes.last() != Some(&b'\n') {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    hdr_bytes.pop();
    let mut sep = [0u8; 4];
    reader.read_exact(&mut sep).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if &sep != b"---\n" { return Err(anyhow!("CRYPTO_AUTH_FAILED")); }
    let header: PqHeader = serde_json::from_slice(&hdr_bytes).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let bn = hex::decode(&header.base_nonce_hex).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if header.version != 4 || header.format != PQ_FORMAT_V4 || header.compression != "none"
        || header.cipher != "xchacha20-poly1305" || !(1024..=4_194_304).contains(&header.chunk_size)
        || bn.len() != 24 || header.slots.is_empty() || header.slots.len() > 8
    {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let mut base_nonce = [0u8; 24];
    base_nonce.copy_from_slice(&bn);
    Ok((hdr_bytes, header, base_nonce))
}

fn unlock_mfk(header: &PqHeader, secret: &str) -> Result<ZeroizingKey> {
    let compact = normalize_secret_compact(secret);
    if compact.starts_with(b"POTAGSREC") {
        // 看似恢复密钥但校验和/格式不合法时直接失败，避免误走 64 MiB Argon2id
        let raw_rec = parse_recovery_key_from_compact(&compact)
            .ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
        drop(compact);
        for slot in header.slots.iter().filter(|s| s.slot_type == "recovery_key" && s.kdf == "blake3-kdf-v1") {
            let Ok(salt) = hex::decode(&slot.salt_hex) else { continue };
            if salt.len() != 32 { continue; }
            let kek = derive_recovery_kek(&raw_rec, &salt);
            if let Ok(mfk) = unwrap_mfk(&kek, slot, &header.base_nonce_hex) { return Ok(mfk); }
        }
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    drop(compact);
    for slot in header.slots.iter().filter(|s| s.slot_type == "passphrase" && s.kdf == "argon2id") {
        let (Some(m), Some(t), Some(p)) = (slot.m_cost, slot.t_cost, slot.p_cost) else { continue };
        let Ok(salt) = hex::decode(&slot.salt_hex) else { continue };
        if salt.len() != 32 { continue; }
        let Ok(kek) = derive_argon2_key(secret, &salt, m, t, p) else { continue };
        if let Ok(mfk) = unwrap_mfk(&kek, slot, &header.base_nonce_hex) { return Ok(mfk); }
    }
    Err(anyhow!("CRYPTO_AUTH_FAILED"))
}

pub(crate) fn unpack_pq_v4_archive(archive_path: &Path, secret: &str, restore_dir: &Path) -> Result<()> {
    let mut reader = BufReader::new(File::open(archive_path).map_err(|_| anyhow!("INVALID_PARAMS"))?);
    let (hdr_bytes, header, base_nonce) = read_pq_header(&mut reader)?;
    let mfk = unlock_mfk(&header, secret)?;
    let cipher = XChaCha20Poly1305::new_from_slice(&*mfk).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    drop(mfk);
    safe_unpack_tar_reader(ChunkedDecryptReader::new(reader, cipher, hdr_bytes, base_nonce, header.chunk_size + 16), restore_dir)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::export_ops::{ExportAsset, ExportFile};
    use tempfile::tempdir;

    #[test]
    fn pq_v4_dual_slot_roundtrip_and_tamper_suite() {
        let dir = tempdir().unwrap();
        let media = dir.path().join("clip.bin");
        let payload: Vec<u8> = (0..(16_384 * 3 + 333)).map(|i| (i % 251) as u8).collect();
        fs::write(&media, &payload).unwrap();
        let manifest = ExportManifest {
            library_id: "lib-pq".into(), library_name: "PQ Demo".into(),
            assets: vec![ExportAsset {
                asset_id: "b3:pq".into(), media_kind: "photo".into(), primary_filename: "clip.bin".into(),
                captured_at: None, imported_at: "2026-12-20T00:00:00Z".into(),
                width: None, height: None, duration_ms: None, orientation: 1,
                gps_lat: None, gps_lon: None, location_label: None, camera_make: None, camera_model: None, lens_model: None,
                is_favorite: true, rating: 5, ai_provenance_kind: "camera_original".into(), vault_state: "none".into(),
                files: vec![ExportFile {
                    rel_path: "clip.bin".into(), role: "primary".into(), mime_type: "application/octet-stream".into(),
                    byte_size: payload.len() as i64, mtime_ns: 0, quick_hash: "q".into(), blake3_hash: None,
                    watch_root_id: "r1".into(), abs_path: media.clone(),
                }],
                signals: Vec::new(),
            }],
        };
        let archive = dir.path().join("pq.potagsenc");
        let (kdf, rec_key) = encrypt_manifest_pq_v4(&manifest, &archive, "pq-pass-42", 16_384).unwrap();
        if let Ok(out_dir) = std::env::var("POTAGS_INTEROP_OUT_DIR") {
            let p = Path::new(&out_dir);
            let _ = fs::create_dir_all(p);
            let _ = fs::copy(&archive, p.join("rust_pq4.potagsenc"));
            let _ = fs::write(p.join("rust_payload.bin"), &payload);
            let _ = fs::write(p.join("rust_recovery_key.txt"), &rec_key);
        }
        assert_eq!(kdf["version"], 4);
        assert!(rec_key.starts_with("POTAGS-REC-") && rec_key.split('-').count() == 11);
        let raw = fs::read(&archive).unwrap();
        assert!(raw.starts_with(PQ_MAGIC_V4));

        let messy = format!("  {} \n", rec_key.to_lowercase());
        for (i, key) in ["pq-pass-42", messy.as_str()].iter().enumerate() {
            let out = dir.path().join(format!("ok_{i}"));
            unpack_pq_v4_archive(&archive, key, &out).unwrap();
            assert_eq!(fs::read(out.join("files/clip.bin")).unwrap(), payload);
        }
        let mut bad_rec = rec_key.clone();
        bad_rec.pop();
        bad_rec.push(if rec_key.ends_with('0') { '1' } else { '0' });
        assert!(unpack_pq_v4_archive(&archive, "wrong-pass", &dir.path().join("e1")).is_err());
        assert!(unpack_pq_v4_archive(&archive, &bad_rec, &dir.path().join("e2")).is_err());

        let mut hdr_bad = raw.clone();
        let pos = hdr_bad.windows(12).position(|w| w == b"\"chunk_size\"").unwrap() + 13;
        hdr_bad[pos] = if hdr_bad[pos] == b'1' { b'2' } else { b'1' };
        let mut ct_bad = raw.clone();
        let last = ct_bad.len() - 1;
        ct_bad[last] ^= 0xAA;
        let mut trail = raw.clone();
        trail.push(0x00);
        for (i, bytes) in [hdr_bad, ct_bad, raw[..raw.len() - 5].to_vec(), trail].into_iter().enumerate() {
            let p = dir.path().join(format!("bad_{i}.potagsenc"));
            fs::write(&p, bytes).unwrap();
            assert!(unpack_pq_v4_archive(&p, "pq-pass-42", &dir.path().join(format!("eb_{i}"))).is_err());
        }
    }
}
