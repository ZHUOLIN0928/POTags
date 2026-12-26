use crate::db::Database;
use crate::engine::{uuid, Engine};
use crate::library_ops::{
    group_by_asset, insert_fts_fresh, insert_rows, query_rows, row_exists, str_val, JsonMap,
};
use crate::models::{LibraryMergeParams, LibraryUnmergeParams};
use anyhow::{anyhow, Result};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;

const ATTACHED_ASSET_IDS_SQL: &str = "
    SELECT la.asset_id FROM logical_assets la
    WHERE la.origin_library_id = ?1
       OR EXISTS (
           SELECT 1 FROM file_instances fi
           JOIN watch_roots wr ON wr.root_id = fi.watch_root_id
           WHERE fi.asset_id = la.asset_id AND wr.library_id = ?1
       )";

impl Engine {
    pub fn merge(&self, p: LibraryMergeParams) -> Result<Value> {
        if !Path::new(&p.source_library_db_path).is_file() {
            return Err(anyhow!("LIBRARY_NOT_FOUND"));
        }
        let src = Connection::open_with_flags(&p.source_library_db_path, OpenFlags::SQLITE_OPEN_READ_ONLY)
            .map_err(|_| anyhow!("LIBRARY_NOT_FOUND"))?;
        let (src_lib, src_name, src_created): (String, String, String) = src
            .query_row(
                "SELECT library_id, name, created_at FROM libraries
                 ORDER BY is_primary DESC, created_at ASC LIMIT 1",
                [],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
            )
            .optional()?
            .ok_or_else(|| anyhow!("LIBRARY_NOT_FOUND"))?;

        // 锁外一次性读取外部源库（可能位于慢速外置盘），避免持有目标库全局写锁阻塞前台与后台任务
        let mut files_by = group_by_asset(query_rows(&src, "SELECT * FROM file_instances", &[])?);
        let mut sigs_by = group_by_asset(query_rows(&src, "SELECT * FROM asset_signals", &[])?);
        let mut fts_by = group_by_asset(query_rows(&src, "SELECT * FROM fts_asset_search", &[])?);
        let src_roots = query_rows(&src, "SELECT * FROM watch_roots", &[])?;
        let src_assets = query_rows(&src, "SELECT * FROM logical_assets WHERE is_deleted = 0 AND vault_state = 'none'", &[])?;
        let src_albums = query_rows(&src, "SELECT * FROM albums", &[])?;
        let src_links = query_rows(&src, "SELECT * FROM album_assets", &[])?;
        drop(src);

        let mut db = self.db_lock();
        if !db.library_exists(&p.target_library_id)? {
            return Err(anyhow!("LIBRARY_NOT_FOUND"));
        }
        let state: Option<String> = db
            .conn
            .query_row("SELECT merge_state FROM libraries WHERE library_id = ?1", [&src_lib], |r| r.get(0))
            .optional()?;
        if src_lib == p.target_library_id
            || matches!(state.as_deref(), Some("merged_attached" | "active"))
        {
            return Err(anyhow!("MERGE_CONFLICT"));
        }

        let now = Database::now();
        let tx = db.tx()?;
        tx.execute(
            "INSERT INTO libraries(library_id, name, is_primary, merge_state, merged_at, created_at, updated_at)
             VALUES(?1, ?2, 0, 'merged_attached', ?3, ?4, ?3)
             ON CONFLICT(library_id) DO UPDATE SET
                name = excluded.name, is_primary = 0, merge_state = 'merged_attached',
                merged_at = excluded.merged_at, detached_at = NULL, updated_at = excluded.updated_at",
            params![src_lib, src_name, now, src_created],
        )?;
        insert_rows(&tx, "watch_roots", src_roots, Some(("library_id", &src_lib)))?;

        let (mut imported, mut deduped, mut id_map) = (0i64, 0i64, HashMap::new());
        let (mut new_assets, mut all_files, mut all_sigs) = (Vec::new(), Vec::new(), Vec::new());
        for mut asset in src_assets {
            let src_id = str_val(&asset, "asset_id").to_string();
            let mut files = files_by.remove(&src_id).unwrap_or_default();
            let mut sigs = sigs_by.remove(&src_id).unwrap_or_default();
            let tags_text = collect_tags_text(fts_by.remove(&src_id));
            let target_id = if let Some(canon) = find_duplicate(&tx, &src_id, &files)? {
                deduped += 1;
                if src_id != canon {
                    tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_id_aliases(old_asset_id, canonical_asset_id, reason, created_at)
                         VALUES(?1, ?2, 'library_merge_dedup', ?3)",
                    )?
                    .execute(params![src_id, canon, now])?;
                }
                canon
            } else {
                imported += 1;
                asset.insert("origin_library_id".into(), json!(src_lib));
                insert_fts_fresh(&tx, &asset, &sigs, &tags_text)?;
                new_assets.push(asset);
                src_id.clone()
            };
            id_map.insert(src_id, target_id.clone());
            for f in &mut files {
                f.insert("asset_id".into(), json!(target_id));
            }
            for s in &mut sigs {
                s.insert("asset_id".into(), json!(target_id));
            }
            all_files.extend(files);
            all_sigs.extend(sigs);
        }
        // 整批 3 次 insert_rows（替代每资产 3 次 PRAGMA table_info + prepare 写放大）
        insert_rows(&tx, "logical_assets", new_assets, None)?;
        insert_rows(&tx, "file_instances", all_files, None)?;
        insert_rows(&tx, "asset_signals", all_sigs, None)?;
        restore_albums(&tx, &src_lib, src_albums, src_links, &id_map)?;
        tx.commit()?;
        Ok(json!({
            "attached_library_id": src_lib,
            "imported_assets": imported,
            "deduped_assets": deduped
        }))
    }

    pub fn unmerge(&self, p: LibraryUnmergeParams) -> Result<Value> {
        let (name, created) = self.with_read_conn(|conn| {
            let target_ok = conn
                .query_row("SELECT 1 FROM libraries WHERE library_id = ?1", [&p.target_library_id], |_| Ok(()))
                .optional()?
                .is_some();
            if !target_ok {
                return Err(anyhow!("LIBRARY_NOT_FOUND"));
            }
            let (name, state, created): (String, String, String) = conn
                .query_row(
                    "SELECT name, merge_state, created_at FROM libraries WHERE library_id = ?1",
                    [&p.attached_library_id],
                    |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)),
                )
                .optional()?
                .ok_or_else(|| anyhow!("LIBRARY_NOT_FOUND"))?;
            if p.attached_library_id == p.target_library_id || state != "merged_attached" {
                return Err(anyhow!("MERGE_CONFLICT"));
            }
            // 在 WAL 读连接上导出拆分出的独立数据库文件，不阻塞目标库写通道
            if let Some(path) = &p.export_detached_db_path {
                export_detached_db(conn, &p.attached_library_id, &name, &created, path)?;
            }
            Ok((name, created))
        })?;
        let _ = (name, created);

        let mut db = self.db_lock();
        let state: Option<String> = db
            .conn
            .query_row("SELECT merge_state FROM libraries WHERE library_id = ?1", [&p.attached_library_id], |r| r.get(0))
            .optional()?;
        if state.as_deref() != Some("merged_attached") {
            return Err(anyhow!("MERGE_CONFLICT"));
        }

        let tx = db.tx()?;
        let (detached_assets, detached_albums): (i64, i64) = tx.query_row(
            "SELECT (SELECT count(*) FROM logical_assets WHERE origin_library_id = ?1),
                    (SELECT count(*) FROM albums WHERE origin_library_id = ?1)",
            [&p.attached_library_id],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )?;

        let alias_sql = format!(
            "DELETE FROM asset_id_aliases WHERE reason = 'library_merge_dedup'
               AND (old_asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)
                    OR canonical_asset_id IN ({ATTACHED_ASSET_IDS_SQL}))"
        );
        for sql in [
            alias_sql.as_str(),
            "DELETE FROM analysis_face_observations
             WHERE library_id = ?1
                OR asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)
                OR identity_id IN (SELECT identity_id FROM analysis_face_identities WHERE library_id = ?1)",
            "DELETE FROM analysis_face_prefs
             WHERE identity_id IN (SELECT identity_id FROM analysis_face_identities WHERE library_id = ?1)",
            "DELETE FROM analysis_face_rejections
             WHERE rejected_identity_id IN (SELECT identity_id FROM analysis_face_identities WHERE library_id = ?1)
                OR asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_face_identities WHERE library_id = ?1",
            "DELETE FROM album_assets WHERE origin_library_id = ?1",
            "DELETE FROM albums WHERE origin_library_id = ?1",
            "DELETE FROM fts_asset_search
             WHERE asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_fts_rowid
             WHERE asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_semantic_vectors
             WHERE library_id = ?1 OR asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_media_fingerprints
             WHERE library_id = ?1 OR asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_video_segments
             WHERE library_id = ?1 OR asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_video_transcripts
             WHERE library_id = ?1 OR asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_user_tags
             WHERE asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_capability_state
             WHERE asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_payload_hashes
             WHERE asset_id IN (SELECT asset_id FROM logical_assets WHERE origin_library_id = ?1)",
            "DELETE FROM analysis_personal_concepts WHERE library_id = ?1",
            "DELETE FROM analysis_library_policy WHERE library_id = ?1",
            "DELETE FROM background_jobs WHERE library_id = ?1",
            "DELETE FROM job_checkpoints WHERE library_id = ?1",
            "DELETE FROM export_manifests WHERE library_id = ?1",
            "DELETE FROM resumable_export_items
             WHERE export_id IN (SELECT export_id FROM resumable_exports WHERE library_id = ?1)",
            "DELETE FROM resumable_exports WHERE library_id = ?1",
            "DELETE FROM file_instances
             WHERE watch_root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1)",
            "DELETE FROM watch_roots WHERE library_id = ?1",
            "DELETE FROM logical_assets WHERE origin_library_id = ?1",
        ] {
            tx.execute(sql, [&p.attached_library_id])?;
        }
        tx.execute(
            "UPDATE libraries SET merge_state = 'detached', detached_at = ?2, updated_at = ?2
             WHERE library_id = ?1",
            params![p.attached_library_id, Database::now()],
        )?;
        tx.commit()?;
        crate::siglip2_vectors::clear_vector_cache();
        Ok(json!({ "detached_assets": detached_assets, "detached_albums": detached_albums }))
    }
}

fn export_detached_db(src: &Connection, lib_id: &str, name: &str, created: &str, path: &str) -> Result<()> {
    let mut out = Database::open(path)?;
    let tx = out.tx()?;
    tx.execute(
        "INSERT OR REPLACE INTO libraries(library_id, name, is_primary, merge_state, created_at, updated_at)
         VALUES(?1, ?2, 1, 'active', ?3, ?4)",
        params![lib_id, name, created, Database::now()],
    )?;
    let roots = query_rows(src, "SELECT * FROM watch_roots WHERE library_id = ?1", &[&lib_id])?;
    let assets_sql = format!(
        "SELECT * FROM logical_assets WHERE asset_id IN ({ATTACHED_ASSET_IDS_SQL}) ORDER BY asset_id ASC"
    );
    let mut assets = query_rows(src, &assets_sql, &[&lib_id])?;
    for asset in &mut assets {
        asset.insert("origin_library_id".into(), json!(lib_id));
    }
    let id_map: HashMap<String, String> = assets
        .iter()
        .map(|a| (str_val(a, "asset_id").to_string(), str_val(a, "asset_id").to_string()))
        .collect();
    let files = query_rows(
        src,
        "SELECT * FROM file_instances WHERE watch_root_id IN (SELECT root_id FROM watch_roots WHERE library_id = ?1)",
        &[&lib_id],
    )?;
    let signals_sql = format!("SELECT * FROM asset_signals WHERE asset_id IN ({ATTACHED_ASSET_IDS_SQL})");
    let signals = query_rows(src, &signals_sql, &[&lib_id])?;
    let fts_sql = format!("SELECT asset_id, tags_text FROM fts_asset_search WHERE asset_id IN ({ATTACHED_ASSET_IDS_SQL})");
    let mut fts_by = group_by_asset(query_rows(src, &fts_sql, &[&lib_id])?);
    let sigs_by = group_by_asset(signals.clone());

    insert_rows(&tx, "watch_roots", roots, None)?;
    for asset in &assets {
        let aid = str_val(asset, "asset_id");
        let asset_sigs = sigs_by.get(aid).map(Vec::as_slice).unwrap_or(&[]);
        insert_fts_fresh(&tx, asset, asset_sigs, &collect_tags_text(fts_by.remove(aid)))?;
    }
    insert_rows(&tx, "logical_assets", assets, None)?;
    insert_rows(&tx, "file_instances", files, None)?;
    insert_rows(&tx, "asset_signals", signals, None)?;
    let albums = query_rows(src, "SELECT * FROM albums WHERE origin_library_id = ?1", &[&lib_id])?;
    let links = query_rows(src, "SELECT * FROM album_assets WHERE origin_library_id = ?1", &[&lib_id])?;
    restore_albums(&tx, lib_id, albums, links, &id_map)?;
    tx.commit()?;
    Ok(())
}

pub(crate) fn restore_albums(
    tx: &Connection,
    lib_id: &str,
    albums: Vec<JsonMap>,
    links: Vec<JsonMap>,
    id_map: &HashMap<String, String>,
) -> Result<()> {
    let mut album_id_map = HashMap::<String, String>::new();
    let mut used_albums = HashSet::<String>::new();
    let mut out_albums = Vec::with_capacity(albums.len());
    for mut album in albums {
        let old_id = str_val(&album, "album_id").to_string();
        if old_id.is_empty() {
            continue;
        }
        let collides = row_exists(tx, "SELECT 1 FROM albums WHERE album_id = ?1", &old_id)?
            || used_albums.contains(&old_id);
        let new_id = if collides { format!("album-{}", uuid()) } else { old_id.clone() };
        used_albums.insert(new_id.clone());
        album_id_map.insert(old_id, new_id.clone());
        let cover = album
            .get("cover_asset_id")
            .and_then(Value::as_str)
            .and_then(|id| id_map.get(id))
            .cloned();
        album.insert("album_id".into(), json!(new_id));
        album.insert("origin_library_id".into(), json!(lib_id));
        album.insert("cover_asset_id".into(), cover.map(Value::String).unwrap_or(Value::Null));
        out_albums.push(album);
    }
    let mut out_links = Vec::with_capacity(links.len());
    for mut link in links {
        let Some(new_album_id) = album_id_map.get(str_val(&link, "album_id")) else { continue };
        let Some(new_asset_id) = id_map.get(str_val(&link, "asset_id")) else { continue };
        link.insert("album_id".into(), json!(new_album_id));
        link.insert("asset_id".into(), json!(new_asset_id));
        link.insert("origin_library_id".into(), json!(lib_id));
        out_links.push(link);
    }
    insert_rows(tx, "albums", out_albums, None)?;
    insert_rows(tx, "album_assets", out_links, None)
}

fn find_duplicate(tx: &Connection, src_id: &str, files: &[JsonMap]) -> Result<Option<String>> {
    for sql in [
        "SELECT asset_id FROM logical_assets WHERE asset_id = ?1",
        "SELECT canonical_asset_id FROM asset_id_aliases WHERE old_asset_id = ?1",
    ] {
        if let Some(id) = tx.prepare_cached(sql)?.query_row([src_id], |r| r.get(0)).optional()? {
            return Ok(Some(id));
        }
    }
    let hashes = files
        .iter()
        .filter_map(|f| f.get("blake3_hash").and_then(Value::as_str))
        .chain(src_id.strip_prefix("b3:"))
        .filter(|h| !h.is_empty());
    let mut stmt = tx.prepare_cached(
        "SELECT fi.asset_id FROM file_instances fi
         JOIN logical_assets la ON la.asset_id = fi.asset_id
         WHERE fi.blake3_hash = ?1 AND fi.hash_state = 'verified' AND la.is_deleted = 0
         LIMIT 1",
    )?;
    for hash in hashes {
        if let Some(id) = stmt.query_row([hash], |r| r.get(0)).optional()? {
            return Ok(Some(id));
        }
    }
    Ok(None)
}

fn collect_tags_text(rows: Option<Vec<JsonMap>>) -> String {
    rows.unwrap_or_default()
        .iter()
        .map(|r| str_val(r, "tags_text"))
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ")
}
