//! Non-Apple builds can still do real sharpness and near-duplicate analysis.
//! Do not complete Vision, provenance or semantic jobs from this worker.
use crate::{db::Database, media_quality, scheduler::pending_asset_paths, Engine};
use anyhow::Result;
use image::imageops::FilterType;
use rusqlite::params;

// Apple Vision also contributes aesthetic scores. Preserve its results, but use
// a different version here so opening this library on macOS can enrich them.
const ELIGIBLE: &str = "
    FROM file_instances f
    JOIN watch_roots r ON r.root_id = f.watch_root_id
    JOIN logical_assets a ON a.asset_id = f.asset_id
    WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
      AND f.hash_state = 'verified' AND a.media_kind != 'video'
      AND a.vault_state = 'none' AND a.is_deleted = 0
      AND NOT EXISTS (
          SELECT 1 FROM analysis_capability_state c
          WHERE c.asset_id = f.asset_id AND c.capability = 'quality_dedup'
            AND c.model_version IN ('v2', 'portable-v2') AND c.status IN ('done', 'failed')
      )";

impl Engine {
    pub(crate) fn run_image_analysis_batch(&self, library_id: &str, max: usize) -> Result<usize> {
        let sql = format!(
            "SELECT f.asset_id, r.abs_path, f.rel_path {ELIGIBLE}
             GROUP BY f.asset_id ORDER BY MIN(f.created_at), f.asset_id LIMIT ?2"
        );
        let pending = pending_asset_paths(&self.db.lock().unwrap().conn, &sql, library_id, max)?;
        let mut processed = 0;
        for (asset_id, path) in pending {
            // Keep decoding and the CPU-bound perceptual hash outside the SQLite lock.
            let fingerprint = image::open(path).ok().map(|image| {
                let preview = if image.width().max(image.height()) > 640 {
                    image.resize(640, 640, FilterType::Triangle)
                } else {
                    image
                };
                media_quality::compute_fingerprint(&preview.into_rgb8(), None)
            });

            let mut db = self.db.lock().unwrap();
            let tx = db.tx()?;
            // A simultaneous trash, vault or unmount operation can invalidate a queued item.
            let eligible: bool = tx.query_row(
                &format!("SELECT EXISTS(SELECT 1 {ELIGIBLE} AND f.asset_id = ?2)"),
                params![library_id, asset_id],
                |row| row.get(0),
            )?;
            if !eligible {
                continue;
            }
            let now = Database::now();
            let status = if let Some(fp) = fingerprint {
                media_quality::persist_fingerprint_and_cluster(
                    &tx, library_id, &asset_id, &fp, &now,
                )?;
                "done"
            } else {
                // Invalid/unsupported inputs must not be decoded again on every tick.
                "failed"
            };
            tx.execute(
                "INSERT OR REPLACE INTO analysis_capability_state
                    (asset_id, capability, model_version, status, updated_at)
                 VALUES(?1, 'quality_dedup', 'portable-v2', ?2, ?3)",
                params![asset_id, status, now],
            )?;
            tx.commit()?;
            processed += 1;
        }
        Ok(processed)
    }
}

#[cfg(test)]
mod tests {
    use crate::{models::LibraryCreateParams, Engine};
    use image::{Rgb, RgbImage};
    use tempfile::tempdir;

    #[test]
    fn portable_quality_skips_private_and_deleted_assets_and_preserves_apple_state() {
        let media = tempdir().unwrap();
        let engine = Engine::memory().unwrap();
        for (index, name) in ["open", "vault", "deleted", "apple"].iter().enumerate() {
            let pixels = RgbImage::from_pixel(64, 64, Rgb([index as u8, 128, 96]));
            pixels
                .save(media.path().join(format!("{name}.png")))
                .unwrap();
        }
        let result = engine
            .library_create(LibraryCreateParams {
                name: "portable".into(),
                db_dir: media.path().to_string_lossy().into_owned(),
                initial_root_paths: vec![media.path().to_string_lossy().into_owned()],
            })
            .unwrap();
        let library = result["library_id"].as_str().unwrap();
        assert_eq!(engine.run_hash_batch(library, 8).unwrap(), 4);
        engine.db.lock().unwrap().conn.execute_batch(
            "UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE primary_filename = 'vault.png';
             UPDATE logical_assets SET is_deleted = 1 WHERE primary_filename = 'deleted.png';
             INSERT INTO analysis_capability_state(asset_id, capability, model_version, status, updated_at)
             SELECT asset_id, 'quality_dedup', 'v2', 'done', updated_at FROM logical_assets
             WHERE primary_filename = 'apple.png';",
        ).unwrap();
        assert_eq!(engine.run_scheduler_once().unwrap(), 1);
        assert_eq!(engine.run_scheduler_once().unwrap(), 0);
        let db = engine.db.lock().unwrap();
        let mut stmt = db
            .conn
            .prepare(
                "SELECT a.primary_filename, c.capability, c.model_version, c.status
             FROM analysis_capability_state c JOIN logical_assets a USING(asset_id)
             ORDER BY a.primary_filename",
            )
            .unwrap();
        let states = stmt
            .query_map([], |row| {
                Ok([
                    row.get::<_, String>(0)?,
                    row.get(1)?,
                    row.get(2)?,
                    row.get(3)?,
                ])
            })
            .unwrap()
            .collect::<rusqlite::Result<Vec<_>>>()
            .unwrap();
        assert_eq!(
            states,
            vec![
                ["apple.png", "quality_dedup", "v2", "done"],
                ["open.png", "quality_dedup", "portable-v2", "done"],
            ]
        );
    }
}
