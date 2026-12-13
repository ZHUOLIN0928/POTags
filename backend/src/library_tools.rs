//! Local Swift snapshots and the daemon use different asset identifiers.
//! Resolve a snapshot path in the caller's transaction. Never stat the file
//! (offline volumes must work), guess by basename or query another library.
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, Connection};

pub(crate) fn asset_id_for_path(conn: &Connection, library_id: &str, path: &str) -> Result<String> {
    ensure!(
        path.starts_with('/')
            && !path.contains('\0')
            && path
                .split('/')
                .skip(1)
                .all(|component| !matches!(component, "" | "." | "..")),
        "ASSET_NOT_FOUND"
    );

    // Root-first join: one indexed (watch_root_id, rel_path) lookup per
    // matching root, rather than concatenating paths across the entire catalog.
    // No LIKE: names may contain %, _, spaces and Unicode. A nested mount may
    // expose the same path twice; ambiguous, deleted or private rows fail closed.
    let mut lookup = conn.prepare_cached(
        "SELECT a.asset_id,
                a.origin_library_id = ?1 AND a.vault_state = 'none'
                AND a.is_deleted = 0 AND f.role = 'primary'
         FROM watch_roots AS r
         CROSS JOIN file_instances AS f ON f.watch_root_id = r.root_id
             AND f.rel_path = substr(?2, length(rtrim(r.abs_path, '/')) + 2)
         CROSS JOIN logical_assets AS a ON a.asset_id = f.asset_id
         WHERE r.library_id = ?1 AND r.abs_path <> ''
           AND substr(?2, 1, length(rtrim(r.abs_path, '/')) + 1) = rtrim(r.abs_path, '/') || '/'
           AND EXISTS (SELECT 1 FROM libraries WHERE library_id = ?1 AND merge_state = 'active')
         LIMIT 2",
    )?;
    let mut rows = lookup.query(params![library_id, path])?;
    let row = rows.next()?.ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))?;
    let asset_id = row.get::<_, String>(0)?;
    ensure!(
        row.get::<_, bool>(1)? && rows.next()?.is_none(),
        "ASSET_NOT_FOUND"
    );
    Ok(asset_id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Database;

    fn catalog(size: usize) -> Result<Database> {
        let db = Database::memory()?;
        db.insert_library("main", "Synthetic")?;
        db.insert_root("root", "main", "Card", "/Volumes/光影_%/", false)?;
        db.conn.execute_batch(&format!(
            "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i+1 FROM n WHERE i<{size})
             INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,updated_at)
             SELECT 'a'||i,'main','photo',i||'.jpg','now','now' FROM n;
             INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,quick_hash,created_at)
             SELECT 'f'||asset_id,asset_id,'root','活动/'||primary_filename,'primary','image/jpeg',1,0,asset_id,'now'
             FROM logical_assets;
             UPDATE watch_roots SET is_online=0;"
        ))?;
        Ok(db)
    }

    #[test]
    fn exact_offline_path_ignores_unrelated_names_and_rejects_ambiguous_mounts() -> Result<()> {
        let db = catalog(2)?;
        let path = "/Volumes/光影_%/活动/1.jpg";
        let resolve = |p| asset_id_for_path(&db.conn, "main", p);
        assert_eq!(resolve(path)?, "a1");
        for invalid in [
            "1.jpg",
            "/Volumes/光影_a/活动/1.jpg",
            "/Volumes/光影_%/活动/../活动/1.jpg",
            "/Volumes/光影_%//活动/1.jpg",
            "/Volumes/光影_%/活动/1.jpg\0",
        ] {
            assert_eq!(resolve(invalid).unwrap_err().to_string(), "ASSET_NOT_FOUND");
        }
        db.insert_library("other", "Independent")?;
        assert!(asset_id_for_path(&db.conn, "other", path).is_err());
        db.insert_root("inner", "main", "Nested", "/Volumes/光影_%/活动", false)?;
        db.conn.execute(
            "INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,quick_hash,created_at)
             VALUES('ambiguous','a2','inner','1.jpg','primary','image/jpeg',1,0,'a2','now')", [])?;
        assert!(resolve(path).is_err());
        Ok(())
    }

    #[test]
    fn hidden_or_non_primary_instance_never_becomes_a_local_target() -> Result<()> {
        let db = catalog(1)?;
        let path = "/Volumes/光影_%/活动/1.jpg";
        for sql in [
            "UPDATE logical_assets SET is_deleted=1",
            "UPDATE logical_assets SET is_deleted=0,vault_state='encrypted_vault'",
            "UPDATE logical_assets SET vault_state='none';UPDATE file_instances SET role='raw'",
            "UPDATE file_instances SET role='primary';UPDATE libraries SET merge_state='detached'",
        ] {
            db.conn.execute_batch(sql)?;
            assert!(asset_id_for_path(&db.conn, "main", path).is_err());
        }
        Ok(())
    }

    #[test]
    #[ignore = "manual timing: cargo test --lib lookup_scaling -- --ignored --nocapture"]
    fn lookup_scaling() -> Result<()> {
        use std::time::Instant;
        for size in [5_000, 50_000] {
            let db = catalog(size)?;
            let paths: Vec<_> = (1..=100)
                .map(|i| format!("/Volumes/光影_%/活动/{}.jpg", i * (size / 100)))
                .collect();
            let mut naive = db.conn.prepare(
                "SELECT f.asset_id FROM file_instances f JOIN watch_roots r ON f.watch_root_id=r.root_id
                 WHERE r.library_id='main' AND rtrim(r.abs_path,'/') || '/' || f.rel_path = ?1 AND f.role='primary'")?;
            let mut indexed_us = Vec::new();
            let mut scan_us = Vec::new();
            for _ in 0..5 {
                let start = Instant::now();
                let expected: Vec<String> = paths
                    .iter()
                    .map(|p| naive.query_row([p], |r| r.get(0)))
                    .collect::<rusqlite::Result<_>>()?;
                scan_us.push(start.elapsed().as_micros());
                let start = Instant::now();
                let actual: Vec<String> = paths
                    .iter()
                    .map(|p| asset_id_for_path(&db.conn, "main", p))
                    .collect::<Result<_>>()?;
                indexed_us.push(start.elapsed().as_micros());
                assert_eq!(actual, expected);
            }
            indexed_us.sort_unstable();
            scan_us.sort_unstable();
            eprintln!(
                "{size} assets, 100 exact lookups: median scan={} us; indexed={} us",
                scan_us[2], indexed_us[2]
            );
        }
        Ok(())
    }
}
