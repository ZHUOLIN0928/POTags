use crate::{
    db::Database,
    engine::{uuid, Engine},
    export_crypto::{
        build_xmp, encrypt_manifest_to_file, normalize_rel_key, path_to_slash, safe_rel_path,
        write_tar,
    },
    export_restore::load_export_assets,
    models::ExportCreateParams,
};
use anyhow::{anyhow, Result};
use rusqlite::{params, Connection, OptionalExtension};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::{
    collections::HashSet,
    fs::{self, File},
    path::{Path, PathBuf},
};

#[derive(Serialize, Deserialize)]
pub(crate) struct ExportManifest {
    pub library_id: String,
    pub library_name: String,
    pub assets: Vec<ExportAsset>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct ExportAsset {
    pub asset_id: String,
    pub media_kind: String,
    pub primary_filename: String,
    pub captured_at: Option<String>,
    pub imported_at: String,
    #[serde(default)]
    pub width: Option<i64>,
    #[serde(default)]
    pub height: Option<i64>,
    #[serde(default)]
    pub duration_ms: Option<i64>,
    #[serde(default = "default_orientation")]
    pub orientation: i64,
    #[serde(default)]
    pub gps_lat: Option<f64>,
    #[serde(default)]
    pub gps_lon: Option<f64>,
    pub location_label: Option<String>,
    pub camera_make: Option<String>,
    pub camera_model: Option<String>,
    #[serde(default)]
    pub lens_model: Option<String>,
    pub is_favorite: bool,
    pub rating: i64,
    pub ai_provenance_kind: String,
    #[serde(default = "default_vault_state")]
    pub vault_state: String,
    pub files: Vec<ExportFile>,
    pub signals: Vec<ExportSignal>,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct ExportFile {
    pub rel_path: String,
    pub role: String,
    pub mime_type: String,
    pub byte_size: i64,
    pub mtime_ns: i64,
    pub quick_hash: String,
    pub blake3_hash: Option<String>,
    #[serde(skip)]
    pub watch_root_id: String,
    #[serde(skip)]
    pub abs_path: PathBuf,
}

#[derive(Serialize, Deserialize)]
pub(crate) struct ExportSignal {
    pub signal_type: String,
    pub extractor_name: String,
    pub extractor_version: String,
    pub confidence: Option<f64>,
    pub text_summary: Option<String>,
    pub payload_json: String,
}

fn default_orientation() -> i64 {
    1
}

fn default_vault_state() -> String {
    "none".to_string()
}

fn short_hash(value: &str) -> String {
    blake3::hash(value.as_bytes()).to_hex()[..8].to_string()
}

impl Engine {
    pub fn export_create(&self, p: ExportCreateParams) -> Result<Value> {
        let mode = p.mode.as_str();
        if !matches!(
            mode,
            "files_only" | "embed_metadata" | "bundle_with_index" | "encrypted_archive"
        ) || p.target_path.trim().is_empty()
        {
            return Err(anyhow!("INVALID_PARAMS"));
        }
        let secret = p.passphrase_ref.as_deref().filter(|s| s.trim().len() >= 4);
        if mode == "encrypted_archive" && secret.is_none() {
            return Err(anyhow!("CRYPTO_AUTH_FAILED"));
        }

        let (library_name, assets) = self.with_read_conn(|conn| {
            let name: String = conn
                .query_row(
                    "SELECT name FROM libraries WHERE library_id = ?1",
                    [&p.library_id],
                    |row| row.get(0),
                )
                .optional()?
                .ok_or_else(|| anyhow!("LIBRARY_NOT_FOUND"))?;
            let assets = load_export_assets(conn, &p.library_id, &p.asset_ids)?;
            Ok((name, assets))
        })?;

        let export_id = format!("exp-{}", uuid());
        let count = assets.len() as i64;
        let manifest = ExportManifest {
            library_id: p.library_id.clone(),
            library_name,
            assets,
        };
        let target = Path::new(&p.target_path);
        let (recorded_target, cipher, kdf, blake3, recovery_key) = match mode {
            "files_only" | "embed_metadata" => {
                fs::create_dir_all(target)?;
                export_to_dir(&manifest.assets, target, mode == "embed_metadata")?;
                let hash = blake3::hash(&serde_json::to_vec(&manifest)?)
                    .to_hex()
                    .to_string();
                (p.target_path.clone(), None, None, hash, None)
            }
            "bundle_with_index" => {
                fs::create_dir_all(target)?;
                let tar_path = target.join("potags-bundle.tar");
                write_tar(File::create(&tar_path)?, &manifest)?;
                let hash = crate::scanner::full_blake3(&tar_path)?;
                (p.target_path.clone(), None, None, hash, None)
            }
            _ => {
                let archive_path = resolve_encrypted_target(target)?;
                let (kdf_params, recovery_key) =
                    encrypt_manifest_to_file(&manifest, &archive_path, secret.unwrap())?;
                let hash = crate::scanner::full_blake3(&archive_path)?;
                (
                    archive_path.to_string_lossy().into_owned(),
                    Some("xchacha20-poly1305-pq4".to_string()),
                    Some(kdf_params.to_string()),
                    hash,
                    Some(recovery_key),
                )
            }
        };

        let db = self.db_lock();
        db.conn.execute(
            "INSERT INTO export_manifests(
                export_id, library_id, mode, target_path, cipher_suite,
                kdf_params_json, asset_count, manifest_blake3, created_at
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            params![
                export_id,
                p.library_id,
                p.mode,
                recorded_target,
                cipher,
                kdf,
                count,
                blake3,
                Database::now(),
            ],
        )?;
        let job_id = self.insert_job(
            &db,
            &p.library_id,
            "export_bundle",
            &format!("导出 ({mode})"),
            count,
            count,
            "completed",
        )?;
        let resp = if let Some(recovery_key) = recovery_key {
            json!({
                "job_id": job_id,
                "export_id": export_id,
                "recovery_key": recovery_key,
                "archive_path": recorded_target,
            })
        } else {
            json!({ "job_id": job_id, "export_id": export_id })
        };
        Ok(resp)
    }
}

fn resolve_encrypted_target(target: &Path) -> Result<PathBuf> {
    if !target.is_dir() && target.extension().is_some() {
        if let Some(parent) = target.parent().filter(|p| !p.as_os_str().is_empty()) {
            fs::create_dir_all(parent)?;
        }
        Ok(target.to_path_buf())
    } else {
        fs::create_dir_all(target)?;
        Ok(target.join("archive.potagsenc"))
    }
}

pub(crate) fn assign_unique_export_paths(assets: &mut [ExportAsset]) {
    let mut used = HashSet::<String>::new();
    for asset in assets.iter_mut() {
        let clean_rels: Vec<String> = asset
            .files
            .iter()
            .map(|f| path_to_slash(&safe_rel_path(&f.rel_path)))
            .collect();
        let any_collision = clean_rels
            .iter()
            .any(|rel| used.contains(&rel.to_ascii_lowercase()));
        let asset_short = short_hash(&asset.asset_id);
        for (file, clean) in asset.files.iter_mut().zip(clean_rels) {
            let root_short = short_hash(&file.watch_root_id);
            let mut candidate = if !any_collision && !used.contains(&clean.to_ascii_lowercase()) {
                clean.clone()
            } else {
                format!("r-{root_short}/{clean}")
            };
            if used.contains(&candidate.to_ascii_lowercase()) {
                candidate = format!("a-{asset_short}/{clean}");
            }
            let mut seq = 1usize;
            while used.contains(&candidate.to_ascii_lowercase()) {
                candidate = format!("r-{root_short}-{seq}/{clean}");
                seq += 1;
            }
            used.insert(candidate.to_ascii_lowercase());
            file.rel_path = candidate;
        }
    }
}

fn ensure_no_symlink_under(root: &Path, dest: &Path) -> Result<()> {
    let rel = dest.strip_prefix(root).map_err(|_| anyhow!("INVALID_PARAMS"))?;
    let mut cur = root.to_path_buf();
    if let Ok(meta) = fs::symlink_metadata(&cur) {
        if meta.file_type().is_symlink() {
            return Err(anyhow!("INVALID_PARAMS"));
        }
    }
    for comp in rel.components() {
        cur.push(comp);
        if let Ok(meta) = fs::symlink_metadata(&cur) {
            if meta.file_type().is_symlink() {
                return Err(anyhow!("INVALID_PARAMS"));
            }
        }
    }
    Ok(())
}

fn export_to_dir(assets: &[ExportAsset], target_dir: &Path, write_xmp: bool) -> Result<()> {
    let mut occupied: HashSet<String> = assets
        .iter()
        .flat_map(|a| &a.files)
        .filter(|f| f.abs_path.is_file())
        .map(|f| normalize_rel_key(&safe_rel_path(&f.rel_path)))
        .collect();

    for asset in assets {
        for file in asset.files.iter().filter(|f| f.abs_path.is_file()) {
            let dest = target_dir.join(safe_rel_path(&file.rel_path));
            ensure_no_symlink_under(target_dir, &dest)?;
            fs::create_dir_all(dest.parent().unwrap_or(target_dir))?;
            fs::copy(&file.abs_path, &dest)?;
        }
        if write_xmp {
            let primary = asset
                .files
                .iter()
                .find(|f| f.role == "primary")
                .or_else(|| asset.files.first());
            if let Some(primary) = primary {
                let primary_rel = safe_rel_path(&primary.rel_path);
                let primary_dest = target_dir.join(&primary_rel);
                if let Some(note) = extract_asset_user_note(asset) {
                    if primary_dest.is_file() {
                        ensure_no_symlink_under(target_dir, &primary_dest)?;
                        if let Err(err) = crate::payload_hash::embed_note_into_image(&primary_dest, &note) {
                            eprintln!("[export] warning: failed to embed note into {}: {err}", primary_dest.display());
                        }
                    }
                }
                let xmp_rel = choose_xmp_path(&primary_rel, &asset.asset_id, &mut occupied);
                let xmp_dest = target_dir.join(xmp_rel);
                ensure_no_symlink_under(target_dir, &xmp_dest)?;
                fs::create_dir_all(xmp_dest.parent().unwrap_or(target_dir))?;
                fs::write(xmp_dest, build_xmp(asset))?;
            }
        }
    }
    Ok(())
}

fn extract_asset_user_note(asset: &ExportAsset) -> Option<String> {
    asset
        .signals
        .iter()
        .find(|s| s.extractor_name == "user_tags")
        .and_then(|s| serde_json::from_str::<Value>(&s.payload_json).ok())
        .and_then(|v| v.get("note").and_then(Value::as_str).map(|s| s.trim().to_string()))
        .filter(|s| !s.is_empty())
}

fn choose_xmp_path(
    primary_rel: &Path,
    asset_id: &str,
    occupied: &mut HashSet<String>,
) -> PathBuf {
    let default_xmp = primary_rel.with_extension("xmp");
    if occupied.insert(normalize_rel_key(&default_xmp)) {
        return default_xmp;
    }
    let potags_xmp = primary_rel.with_extension("potags.xmp");
    if occupied.insert(normalize_rel_key(&potags_xmp)) {
        return potags_xmp;
    }
    let fallback = primary_rel.with_extension(format!("potags-{}.xmp", short_hash(asset_id)));
    occupied.insert(normalize_rel_key(&fallback));
    fallback
}

pub(crate) fn resolve_alias_chain(conn: &Connection, raw_id: &str) -> Result<String> {
    let mut id = raw_id.to_string();
    for _ in 0..4 {
        let next: Option<String> = conn
            .query_row(
                "SELECT canonical_asset_id FROM asset_id_aliases WHERE old_asset_id = ?1",
                [&id],
                |row| row.get(0),
            )
            .optional()?;
        match next {
            Some(canon) if canon != id => id = canon,
            _ => break,
        }
    }
    Ok(id)
}
