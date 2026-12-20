use crate::{
    db::Database,
    engine::{uuid, Engine},
    export_crypto::{join_signals, path_to_slash, safe_rel_path, unpack_encrypted_archive_file},
    export_ops::{assign_unique_export_paths, resolve_alias_chain, ExportAsset, ExportFile, ExportManifest, ExportSignal},
    models::RestoreParams,
    text_index::tokenize,
};
use anyhow::{anyhow, Result};
use rusqlite::{params, Connection, OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::{collections::HashSet, fs, path::Path};

impl Engine {
    pub fn restore(&self, p: RestoreParams) -> Result<Value> {
        let archive_path = Path::new(&p.archive_path);
        if p.archive_path.trim().is_empty()
            || !archive_path.is_file()
            || p.restore_dir.trim().is_empty()
        {
            return Err(anyhow!("INVALID_PARAMS"));
        }
        if p.passphrase_ref.is_empty() {
            return Err(anyhow!("CRYPTO_AUTH_FAILED"));
        }

        let restore_dir = Path::new(&p.restore_dir);
        unpack_encrypted_archive_file(archive_path, &p.passphrase_ref, restore_dir)?;
        let archive_b3 = crate::scanner::full_blake3(archive_path)?;
        let lib_id = format!("lib-{}", uuid());
        let root_id = format!("root-{}", uuid());
        let manifest = fs::read(restore_dir.join("potags-manifest.json"))
            .ok()
            .and_then(|bytes| serde_json::from_slice::<ExportManifest>(&bytes).ok());
        let legacy = manifest
            .is_none()
            .then(|| crate::scanner::scan_root(restore_dir))
            .transpose()?;
        let files_root = if manifest.is_some() && restore_dir.join("files").is_dir() {
            restore_dir.join("files")
        } else {
            restore_dir.to_path_buf()
        };
        let lib_name = manifest
            .as_ref()
            .map(|m| m.library_name.trim())
            .filter(|n| !n.is_empty())
            .map(|n| format!("{n} (Restored)"))
            .unwrap_or_else(|| "Restored Archive".to_string());

        let mut db = self.db.lock().unwrap();
        db.insert_library(&lib_id, &lib_name)?;
        db.conn.execute(
            "UPDATE libraries SET source_manifest_blake3 = ?1 WHERE library_id = ?2",
            params![archive_b3, lib_id],
        )?;
        db.insert_root(
            &root_id,
            &lib_id,
            "Restored Archive",
            &files_root.to_string_lossy(),
            true,
        )?;
        let tx = db.tx()?;
        let restored = match &manifest {
            Some(m) => restore_from_manifest(&tx, &lib_id, &root_id, &files_root, m)?,
            None => crate::scanner::insert_scanned(
                &tx,
                &lib_id,
                &root_id,
                legacy.as_deref().unwrap_or(&[]),
            )?,
        } as i64;
        tx.commit()?;
        let job_id = self.insert_job(
            &db,
            &lib_id,
            "remap_import",
            "恢复加密归档",
            restored,
            restored,
            "completed",
        )?;
        self.insert_job(
            &db,
            &lib_id,
            "thumbnail_gen",
            "离线缩略图生成",
            restored,
            0,
            "queued",
        )?;
        Ok(json!({ "job_id": job_id, "restored_library_id": lib_id }))
    }
}

pub(crate) fn load_export_assets(
    conn: &Connection,
    library_id: &str,
    ids: &[String],
) -> Result<Vec<ExportAsset>> {
    let mut seen = HashSet::new();
    let mut assets = Vec::new();
    let mut fstmt = conn.prepare(
        "SELECT fi.watch_root_id, fi.rel_path, fi.role, fi.mime_type, fi.byte_size,
                fi.mtime_ns, fi.quick_hash, fi.blake3_hash, wr.abs_path
         FROM file_instances fi
         JOIN watch_roots wr ON wr.root_id = fi.watch_root_id
         WHERE fi.asset_id = ?1 AND wr.is_online = 1 AND fi.hash_state != 'missing'
         ORDER BY fi.role != 'primary', fi.rel_path, fi.watch_root_id",
    )?;
    let mut sstmt = conn.prepare(
        "SELECT signal_type, extractor_name, extractor_version, confidence, text_summary, payload_json
         FROM asset_signals WHERE asset_id = ?1 ORDER BY signal_type, extractor_name",
    )?;
    let asset_sql = "
        SELECT a.asset_id, a.media_kind, a.primary_filename,
               COALESCE((SELECT c.original_at FROM clock_adjustments c
                         WHERE c.asset_id = a.asset_id AND c.corrected_at = a.captured_at), a.captured_at),
               a.imported_at,
               a.width, a.height, a.duration_ms, a.orientation, a.gps_lat, a.gps_lon,
               a.location_label, a.camera_make, a.camera_model, a.lens_model,
               a.is_favorite, a.rating, a.ai_provenance_kind, a.vault_state
        FROM logical_assets a
        WHERE a.asset_id = ?1 AND a.is_deleted = 0
          AND (a.origin_library_id = ?2 OR EXISTS (
              SELECT 1 FROM libraries l
              WHERE l.library_id = a.origin_library_id AND l.merge_state = 'merged_attached'
                AND EXISTS (
                    SELECT 1 FROM libraries p WHERE p.library_id = ?2 AND p.is_primary = 1
                )
          ))";

    for raw_id in ids {
        let id = resolve_alias_chain(conn, raw_id)?;
        if !seen.insert(id.clone()) {
            continue;
        }
        let mut asset = conn
            .query_row(asset_sql, params![&id, library_id], |r| {
                Ok(ExportAsset {
                    asset_id: r.get(0)?,
                    media_kind: r.get(1)?,
                    primary_filename: r.get(2)?,
                    captured_at: r.get(3)?,
                    imported_at: r.get(4)?,
                    width: r.get(5)?,
                    height: r.get(6)?,
                    duration_ms: r.get(7)?,
                    orientation: r.get(8)?,
                    gps_lat: r.get(9)?,
                    gps_lon: r.get(10)?,
                    location_label: r.get(11)?,
                    camera_make: r.get(12)?,
                    camera_model: r.get(13)?,
                    lens_model: r.get(14)?,
                    is_favorite: r.get::<_, i64>(15)? != 0,
                    rating: r.get(16)?,
                    ai_provenance_kind: r.get(17)?,
                    vault_state: r.get(18)?,
                    files: Vec::new(),
                    signals: Vec::new(),
                })
            })
            .optional()?
            .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
        if asset.vault_state != "none" {
            return Err(anyhow!("VAULT_LOCKED"));
        }

        let raw_files = fstmt
            .query_map([&asset.asset_id], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, String>(3)?,
                    r.get::<_, i64>(4)?,
                    r.get::<_, i64>(5)?,
                    r.get::<_, String>(6)?,
                    r.get::<_, Option<String>>(7)?,
                    r.get::<_, String>(8)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        let mut files = Vec::with_capacity(raw_files.len());
        for (watch_root_id, rel_path, role, mime_type, byte_size, mtime_ns, quick_hash, blake3_hash, root_abs) in raw_files {
            if !crate::vault_ops::is_safe_rel_path(&rel_path) {
                return Err(anyhow!("INVALID_PARAMS"));
            }
            let abs_path = Path::new(&root_abs).join(&rel_path);
            if abs_path.is_file() {
                files.push(ExportFile {
                    abs_path,
                    watch_root_id,
                    rel_path,
                    role,
                    mime_type,
                    byte_size,
                    mtime_ns,
                    quick_hash,
                    blake3_hash,
                });
            }
        }
        asset.files = files;
        if asset.files.is_empty() {
            return Err(anyhow!("ROOT_OFFLINE"));
        }

        asset.signals = sstmt
            .query_map([&asset.asset_id], |r| {
                Ok(ExportSignal {
                    signal_type: r.get(0)?,
                    extractor_name: r.get(1)?,
                    extractor_version: r.get(2)?,
                    confidence: r.get(3)?,
                    text_summary: r.get(4)?,
                    payload_json: r.get(5)?,
                })
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        assets.push(asset);
    }

    assign_unique_export_paths(&mut assets);
    Ok(assets)
}

fn restore_from_manifest(
    tx: &Transaction<'_>,
    lib_id: &str,
    root_id: &str,
    files_root: &Path,
    manifest: &ExportManifest,
) -> Result<usize> {
    let now = Database::now();
    for asset in &manifest.assets {
        let exists = tx
            .query_row(
                "SELECT 1 FROM logical_assets WHERE asset_id = ?1",
                [&asset.asset_id],
                |_| Ok(()),
            )
            .optional()?
            .is_some();
        let asset_id = if exists {
            format!("{}#{}", asset.asset_id, &uuid()[..8])
        } else {
            asset.asset_id.clone()
        };
        tx.execute(
            "INSERT INTO logical_assets(
                asset_id, origin_library_id, media_kind, primary_filename,
                captured_at, imported_at, width, height, duration_ms, orientation,
                gps_lat, gps_lon, location_label, camera_make, camera_model, lens_model,
                is_favorite, rating, ai_provenance_kind, vault_state, updated_at
             ) VALUES(
                ?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10,
                ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19, 'none', ?20
             )",
            params![
                asset_id,
                lib_id,
                asset.media_kind,
                asset.primary_filename,
                asset.captured_at,
                asset.imported_at,
                asset.width,
                asset.height,
                asset.duration_ms,
                asset.orientation,
                asset.gps_lat,
                asset.gps_lon,
                asset.location_label,
                asset.camera_make,
                asset.camera_model,
                asset.lens_model,
                i64::from(asset.is_favorite),
                asset.rating,
                asset.ai_provenance_kind,
                now,
            ],
        )?;

        for file in &asset.files {
            let clean = safe_rel_path(&file.rel_path);
            let state = if !files_root.join(&clean).is_file() {
                "missing"
            } else if file.blake3_hash.is_some() {
                "verified"
            } else {
                "pending"
            };
            tx.execute(
                "INSERT OR IGNORE INTO file_instances(
                    file_id, asset_id, watch_root_id, rel_path, role, mime_type,
                    byte_size, mtime_ns, quick_hash, blake3_hash, hash_state, created_at
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)",
                params![
                    format!("file-{}", uuid()),
                    asset_id,
                    root_id,
                    path_to_slash(&clean),
                    file.role,
                    file.mime_type,
                    file.byte_size,
                    file.mtime_ns,
                    file.quick_hash,
                    file.blake3_hash,
                    state,
                    now,
                ],
            )?;
        }

        for sig in &asset.signals {
            tx.execute(
                "INSERT OR REPLACE INTO asset_signals(
                    signal_id, asset_id, signal_type, extractor_name, extractor_version,
                    confidence, text_summary, payload_json, created_at, updated_at
                 ) VALUES(?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?9)",
                params![
                    format!("sig-{}", uuid()),
                    asset_id,
                    sig.signal_type,
                    sig.extractor_name,
                    sig.extractor_version,
                    sig.confidence,
                    sig.text_summary,
                    sig.payload_json,
                    now,
                ],
            )?;
        }

        let ocr = join_signals(&asset.signals, "ocr_text").unwrap_or_default();
        let ai_prov = join_signals(&asset.signals, "ai_provenance")
            .unwrap_or_else(|| asset.ai_provenance_kind.clone());
        let tags = [
            join_signals(&asset.signals, "c2pa_manifest").unwrap_or_default(),
            join_signals(&asset.signals, "face_summary").unwrap_or_default(),
            if asset.is_favorite {
                "favorite".to_string()
            } else {
                String::new()
            },
        ]
        .join(" ");
        tx.execute(
            "INSERT INTO fts_asset_search(
                asset_id, primary_filename, location_label,
                ocr_text, ai_provenance_text, tags_text
             ) VALUES(?1, ?2, ?3, ?4, ?5, ?6)",
            params![
                asset_id,
                tokenize(&asset.primary_filename),
                tokenize(asset.location_label.as_deref().unwrap_or("")),
                tokenize(&ocr),
                tokenize(&ai_prov),
                tokenize(&tags),
            ],
        )?;
        crate::db::fts_upsert_rowid(tx, &asset_id, tx.last_insert_rowid())?;
        let _ = crate::semantic_tags::rebuild_asset_tags_fts(tx, &asset_id);
    }
    Ok(manifest.assets.len())
}
