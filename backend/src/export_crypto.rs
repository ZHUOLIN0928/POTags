use crate::export_ops::{ExportAsset, ExportManifest, ExportSignal};
use anyhow::{anyhow, Result};
use argon2::{Algorithm, Argon2, Params, Version};
use chacha20poly1305::{
    aead::{Aead, KeyInit, Payload},
    XChaCha20Poly1305, XNonce,
};
use rand::{rngs::OsRng, RngCore};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    fs::{self, File},
    io::{self, Cursor, Read, Write},
    path::{Component, Path, PathBuf},
};
use tar::{Archive, Builder, Header};

const ENC_MAGIC_V1: &[u8] = b"POTAGSENC1";
const ENC_MAGIC_V2: &str = "POTAGSENC2";
pub(crate) const ARGON2_M_COST: u32 = 19_456;
pub(crate) const ARGON2_T_COST: u32 = 2;
pub(crate) const ARGON2_P_COST: u32 = 1;

pub(crate) use crate::export_stream_crypto::{encrypt_manifest_to_file, unpack_encrypted_archive_file};

pub(crate) fn derive_cipher(
    passphrase: &str,
    salt: &[u8],
    m_cost: u32,
    t_cost: u32,
    p_cost: u32,
) -> Result<XChaCha20Poly1305> {
    let params = Params::new(m_cost, t_cost, p_cost, Some(32))
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let argon2 = Argon2::new(Algorithm::Argon2id, Version::V0x13, params);
    let mut key = [0u8; 32];
    argon2
        .hash_password_into(passphrase.as_bytes(), salt, &mut key)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    XChaCha20Poly1305::new_from_slice(&key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

fn derive_cipher_v1(passphrase: &str, salt: &[u8]) -> Result<XChaCha20Poly1305> {
    let mut key = [0u8; 32];
    Argon2::default()
        .hash_password_into(passphrase.as_bytes(), salt, &mut key)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    XChaCha20Poly1305::new_from_slice(&key).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

pub(crate) fn encrypt_archive(plaintext: &[u8], passphrase: &str) -> Result<(Vec<u8>, Value)> {
    let mut salt_raw = [0u8; 16];
    let mut nonce = [0u8; 24];
    OsRng.fill_bytes(&mut salt_raw);
    OsRng.fill_bytes(&mut nonce);

    let salt_hex = hex::encode(salt_raw);
    let header = format!(
        "{ENC_MAGIC_V2}|{ARGON2_M_COST},{ARGON2_T_COST},{ARGON2_P_COST}|{salt_hex}"
    );
    let cipher = derive_cipher(
        passphrase,
        salt_hex.as_bytes(),
        ARGON2_M_COST,
        ARGON2_T_COST,
        ARGON2_P_COST,
    )?;
    let payload = Payload {
        msg: plaintext,
        aad: header.as_bytes(),
    };
    let ciphertext = cipher
        .encrypt(XNonce::from_slice(&nonce), payload)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;

    let mut archive = Vec::with_capacity(header.len() + 1 + nonce.len() + ciphertext.len());
    archive.extend_from_slice(header.as_bytes());
    archive.push(0);
    archive.extend_from_slice(&nonce);
    archive.extend_from_slice(&ciphertext);

    let kdf_params = json!({
        "algorithm": "argon2id",
        "version": "0x13",
        "m_cost": ARGON2_M_COST,
        "t_cost": ARGON2_T_COST,
        "p_cost": ARGON2_P_COST,
        "salt": salt_hex,
    });
    Ok((archive, kdf_params))
}

pub(crate) fn decrypt_archive(raw: &[u8], passphrase: &str) -> Result<Vec<u8>> {
    if raw.starts_with(b"POTAGSENC2|") {
        return decrypt_archive_v2(raw, passphrase);
    }
    if let Some(rest) = raw.strip_prefix(ENC_MAGIC_V1) {
        return decrypt_archive_v1(rest, passphrase);
    }
    Err(anyhow!("CRYPTO_AUTH_FAILED"))
}

fn decrypt_archive_v2(raw: &[u8], passphrase: &str) -> Result<Vec<u8>> {
    let nul = raw
        .iter()
        .position(|&b| b == 0)
        .ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if raw.len() < nul + 41 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let header_bytes = &raw[..nul];
    let header = std::str::from_utf8(header_bytes).map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let mut parts = header.split('|');
    let magic = parts.next().ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let cost_part = parts.next().ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let salt_hex = parts.next().ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if magic != ENC_MAGIC_V2 || parts.next().is_some() || salt_hex.len() < 16 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    if hex::decode(salt_hex).is_err() {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let (m_cost, t_cost, p_cost) = parse_kdf_costs(cost_part)?;
    let cipher = derive_cipher(passphrase, salt_hex.as_bytes(), m_cost, t_cost, p_cost)?;
    let nonce = XNonce::from_slice(&raw[nul + 1..nul + 25]);
    let payload = Payload {
        msg: &raw[nul + 25..],
        aad: header_bytes,
    };
    cipher
        .decrypt(nonce, payload)
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

fn decrypt_archive_v1(rest: &[u8], passphrase: &str) -> Result<Vec<u8>> {
    let nul = rest
        .iter()
        .position(|&b| b == 0)
        .ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if nul == 0 || rest.len() < nul + 41 {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    let cipher = derive_cipher_v1(passphrase, &rest[..nul])?;
    let nonce = XNonce::from_slice(&rest[nul + 1..nul + 25]);
    cipher
        .decrypt(nonce, &rest[nul + 25..])
        .map_err(|_| anyhow!("CRYPTO_AUTH_FAILED"))
}

pub(crate) fn parse_kdf_costs(spec: &str) -> Result<(u32, u32, u32)> {
    let mut nums = spec.split(',');
    let m_cost = nums
        .next()
        .and_then(|s| s.parse::<u32>().ok())
        .ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let t_cost = nums
        .next()
        .and_then(|s| s.parse::<u32>().ok())
        .ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    let p_cost = nums
        .next()
        .and_then(|s| s.parse::<u32>().ok())
        .ok_or_else(|| anyhow!("CRYPTO_AUTH_FAILED"))?;
    if nums.next().is_some()
        || !(8..=262_144).contains(&m_cost)
        || !(1..=16).contains(&t_cost)
        || !(1..=8).contains(&p_cost)
    {
        return Err(anyhow!("CRYPTO_AUTH_FAILED"));
    }
    Ok((m_cost, t_cost, p_cost))
}

pub(crate) fn write_tar<W: Write>(writer: W, manifest: &ExportManifest) -> Result<W> {
    let mut builder = Builder::new(writer);
    let bytes = serde_json::to_vec_pretty(manifest)?;
    let mut header = Header::new_gnu();
    header.set_size(bytes.len() as u64);
    header.set_mode(0o644);
    header.set_mtime(chrono::Utc::now().timestamp().max(0) as u64);
    header.set_cksum();
    builder.append_data(&mut header, "potags-manifest.json", bytes.as_slice())?;

    let mut archived = HashSet::new();
    for file in manifest
        .assets
        .iter()
        .flat_map(|asset| &asset.files)
        .filter(|file| file.abs_path.is_file())
    {
        let tar_rel = Path::new("files").join(safe_rel_path(&file.rel_path));
        if archived.insert(tar_rel.clone()) {
            builder.append_path_with_name(&file.abs_path, &tar_rel)?;
        }
    }
    Ok(builder.into_inner()?)
}

pub(crate) fn safe_unpack_tar(tar_bytes: &[u8], restore_dir: &Path) -> Result<()> {
    safe_unpack_tar_reader(Cursor::new(tar_bytes), restore_dir)
}

pub(crate) fn safe_unpack_tar_reader<R: Read>(reader: R, restore_dir: &Path) -> Result<()> {
    fs::create_dir_all(restore_dir)?;
    let mut archive = Archive::new(reader);
    for entry_res in archive.entries()? {
        let mut entry = entry_res.map_err(|e| {
            if e.to_string().contains("CRYPTO_AUTH_FAILED") {
                anyhow!("CRYPTO_AUTH_FAILED")
            } else {
                anyhow!(e)
            }
        })?;
        if !entry.header().entry_type().is_file() {
            continue;
        }
        let rel = entry.path()?.into_owned();
        let unsafe_path = rel.as_os_str().is_empty()
            || rel.is_absolute()
            || rel.components().any(|c| {
                matches!(
                    c,
                    Component::ParentDir | Component::RootDir | Component::Prefix(_)
                )
            });
        if unsafe_path {
            return Err(anyhow!("INVALID_PARAMS"));
        }
        let mut cur = restore_dir.to_path_buf();
        for comp in rel.components() {
            if let Component::Normal(part) = comp {
                cur.push(part);
                if let Ok(meta) = fs::symlink_metadata(&cur) {
                    if meta.file_type().is_symlink() {
                        return Err(anyhow!("INVALID_PARAMS"));
                    }
                }
            }
        }
        let dest = cur;
        fs::create_dir_all(dest.parent().unwrap_or(restore_dir))?;
        io::copy(&mut entry, &mut File::create(&dest)?).map_err(|e| {
            if e.to_string().contains("CRYPTO_AUTH_FAILED") {
                anyhow!("CRYPTO_AUTH_FAILED")
            } else {
                anyhow!(e)
            }
        })?;
    }
    Ok(())
}

pub(crate) fn safe_rel_path(rel: &str) -> PathBuf {
    let normalized = rel.replace('\\', "/");
    let out: PathBuf = Path::new(&normalized)
        .components()
        .filter_map(|c| match c {
            Component::Normal(part) => {
                let raw = part.to_string_lossy();
                let cleaned: String = raw
                    .chars()
                    .map(|ch| {
                        if ch.is_control() || matches!(ch, ':' | '*' | '?' | '"' | '<' | '>' | '|') {
                            '_'
                        } else {
                            ch
                        }
                    })
                    .collect();
                let trimmed = cleaned.trim_end_matches(|ch| ch == '.' || ch == ' ');
                if trimmed.is_empty() || trimmed == "." || trimmed == ".." {
                    Some(PathBuf::from("_"))
                } else {
                    Some(PathBuf::from(trimmed))
                }
            }
            _ => None,
        })
        .collect();
    if out.as_os_str().is_empty() {
        PathBuf::from("file.bin")
    } else {
        out
    }
}

pub(crate) fn path_to_slash(path: &Path) -> String {
    path.to_string_lossy().replace('\\', "/")
}

pub(crate) fn normalize_rel_key(path: &Path) -> String {
    path_to_slash(path).to_ascii_lowercase()
}

pub(crate) fn build_xmp(asset: &ExportAsset) -> String {
    let ocr = join_signals(&asset.signals, "ocr_text");
    let ai_sig = join_signals(&asset.signals, "ai_provenance");
    let c2pa = join_signals(&asset.signals, "c2pa_manifest");
    let ai_val = ai_sig
        .as_deref()
        .filter(|&s| s != asset.ai_provenance_kind)
        .map(|s| format!("{} ({s})", asset.ai_provenance_kind))
        .unwrap_or_else(|| asset.ai_provenance_kind.clone());

    let mut xml = format!(
        concat!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n",
            "<x:xmpmeta xmlns:x=\"adobe:ns:meta/\">\n",
            "  <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n",
            "    <rdf:Description rdf:about=\"\"",
            " xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\"",
            " xmlns:dc=\"http://purl.org/dc/elements/1.1/\"",
            " xmlns:photoshop=\"http://ns.adobe.com/photoshop/1.0/\"",
            " xmlns:tiff=\"http://ns.adobe.com/tiff/1.0/\"",
            " xmlns:exif=\"http://ns.adobe.com/exif/1.0/\"",
            " xmlns:potags=\"https://potags.local/ns/1.0/\">\n",
            "      <xmp:Rating>{}</xmp:Rating>\n",
            "      <potags:AssetID>{}</potags:AssetID>\n",
            "      <potags:AIProvenance>{}</potags:AIProvenance>\n",
        ),
        asset.rating,
        xml_escape(&asset.asset_id),
        xml_escape(&ai_val),
    );

    let optional_fields = [
        ("photoshop:City", asset.location_label.as_deref()),
        ("tiff:Make", asset.camera_make.as_deref()),
        ("tiff:Model", asset.camera_model.as_deref()),
        ("potags:LensModel", asset.lens_model.as_deref()),
        ("exif:DateTimeOriginal", asset.captured_at.as_deref()),
        ("potags:OCRText", ocr.as_deref()),
        ("potags:C2PASummary", c2pa.as_deref()),
    ];
    for (tag, val) in optional_fields {
        if let Some(text) = val.filter(|s| !s.is_empty()) {
            xml.push_str(&format!("      <{tag}>{}</{tag}>\n", xml_escape(text)));
        }
    }

    let mut subjects = Vec::new();
    let mut push_subject = |val: String| {
        let t = val.trim();
        if !t.is_empty() && !subjects.iter().any(|s| s == t) {
            subjects.push(t.to_string());
        }
    };
    for item in [
        (asset.ai_provenance_kind != "unknown").then(|| asset.ai_provenance_kind.clone()),
        asset.is_favorite.then(|| "favorite".to_string()),
        ai_sig,
        asset.location_label.clone(),
    ]
    .into_iter()
    .flatten()
    {
        push_subject(item);
    }
    // 写入真实物体/自动场景标签与已命名人物姓名（剔除“检测到 N 张人脸”模板噪音）
    for sig in &asset.signals {
        if matches!(sig.extractor_name.as_str(), "potags_auto_tags" | "opencv_zoo_yolox_s") {
            if let Some(summary) = sig.text_summary.as_deref() {
                for tok in summary.split(|c: char| c.is_whitespace() || matches!(c, ',' | '，' | '·' | '/')) {
                    push_subject(tok.to_string());
                }
            }
        } else if sig.signal_type == "face_summary" {
            if let Ok(v) = serde_json::from_str::<Value>(&sig.payload_json) {
                if let Some(faces) = v["faces"].as_array() {
                    for f in faces {
                        if let Some(name) = f["display_name"].as_str() {
                            push_subject(name.to_string());
                        }
                    }
                }
            }
        }
    }
    if !subjects.is_empty() {
        xml.push_str("      <dc:subject>\n        <rdf:Bag>\n");
        for item in &subjects {
            xml.push_str(&format!("          <rdf:li>{}</rdf:li>\n", xml_escape(item)));
        }
        xml.push_str("        </rdf:Bag>\n      </dc:subject>\n");
    }

    xml.push_str("    </rdf:Description>\n  </rdf:RDF>\n</x:xmpmeta>\n");
    xml
}

pub(crate) fn join_signals(signals: &[ExportSignal], kind: &str) -> Option<String> {
    let parts: Vec<&str> = signals
        .iter()
        .filter(|s| s.signal_type == kind)
        .filter_map(|s| s.text_summary.as_deref().map(str::trim))
        .filter(|s| !s.is_empty())
        .collect();
    (!parts.is_empty()).then(|| parts.join("\n"))
}

pub(crate) fn xml_escape(input: &str) -> String {
    input
        .chars()
        .filter(|&c| !c.is_control() || matches!(c, '\t' | '\n' | '\r'))
        .collect::<String>()
        .replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
        .replace('\'', "&apos;")
}
