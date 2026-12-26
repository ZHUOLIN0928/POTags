use crate::db::Database;
use crate::engine::{uuid, Engine};
use crate::library_merge::restore_albums;
use crate::library_ops::{
    group_by_asset, insert_fts_fresh, insert_rows, path_name, query_rows, row_exists, str_val, JsonMap,
};
use crate::models::{LibraryExportIndexParams, LibraryImportRemapParams};
use crate::scanner::{self, ScannedFile};
use anyhow::{anyhow, Result};
use rusqlite::{params, OptionalExtension};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;

type RootEntry = (String, String, String, Option<String>);
type PhysicalAlias = (usize, String, String);
type RemapIndex = HashMap<(u8, String), Vec<usize>>;

impl Engine {
    pub fn export_index(&self, p: LibraryExportIndexParams) -> Result<Value> {
        let payload = self.with_read_conn(|conn| {
            let name: String = conn
                .query_row(
                    "SELECT name FROM libraries WHERE library_id = ?1",
                    [&p.library_id],
                    |r| r.get(0),
                )
                .optional()?
                .ok_or_else(|| anyhow!("LIBRARY_NOT_FOUND"))?;
            let roots = query_rows(
                conn,
                "SELECT * FROM watch_roots WHERE library_id = ?1 ORDER BY root_id ASC",
                &[&p.library_id],
            )?;
            let lib_asset_subq = "SELECT la.asset_id FROM logical_assets la WHERE la.is_deleted = 0 AND la.vault_state = 'none'
                AND (la.origin_library_id = ?1 OR EXISTS (
                     SELECT 1 FROM file_instances fi
                     JOIN watch_roots wr ON wr.root_id = fi.watch_root_id
                     WHERE fi.asset_id = la.asset_id AND wr.library_id = ?1
                ))";
            let mut assets = query_rows(
                conn,
                &format!("SELECT * FROM logical_assets WHERE asset_id IN ({lib_asset_subq}) ORDER BY asset_id ASC"),
                &[&p.library_id],
            )?;
            if !p.include_thumbnails {
                for asset in &mut assets {
                    for field in ["thumb_rel_path", "thumb_width", "thumb_height"] {
                        asset.insert(field.into(), Value::Null);
                    }
                }
            }
            // SQL 级过滤仅拉取目标库关联的文件与信号，避免多库场景下全表拉取几十万行再丢弃
            let files = query_rows(
                conn,
                &format!("SELECT * FROM file_instances WHERE asset_id IN ({lib_asset_subq}) ORDER BY file_id ASC"),
                &[&p.library_id],
            )?;
            let signals = query_rows(
                conn,
                &format!("SELECT * FROM asset_signals WHERE asset_id IN ({lib_asset_subq}) ORDER BY signal_id ASC"),
                &[&p.library_id],
            )?;
            let albums = query_rows(
                conn,
                "SELECT * FROM albums WHERE origin_library_id = ?1 ORDER BY album_id ASC",
                &[&p.library_id],
            )?;
            let links = query_rows(
                conn,
                "SELECT * FROM album_assets WHERE origin_library_id = ?1 ORDER BY album_id ASC, asset_id ASC",
                &[&p.library_id],
            )?;
            Ok(json!({
                "schema_version": "1.0.0",
                "library_id": p.library_id,
                "library_name": name,
                "include_thumbnails": p.include_thumbnails,
                "watch_roots": roots,
                "logical_assets": assets,
                "file_instances": files,
                "asset_signals": signals,
                "albums": albums,
                "album_assets": links,
            }))
        })?;
        // 锁外完成 JSON 序列化、原子磁盘落盘与 BLAKE3 计算
        let bytes = serde_json::to_vec_pretty(&payload)?;
        let out_path = Path::new(&p.output_path);
        if let Some(dir) = out_path.parent().filter(|d| !d.as_os_str().is_empty()) {
            std::fs::create_dir_all(dir)?;
        }
        let fname = out_path.file_name().and_then(|s| s.to_str()).unwrap_or("index.json");
        let tmp_path = out_path.with_file_name(format!(".{fname}.{}.tmp", uuid()));
        let write_res = (|| -> Result<()> {
            use std::io::Write;
            let mut f = std::fs::File::create(&tmp_path)?;
            f.write_all(&bytes)?;
            f.sync_all()?;
            drop(f);
            std::fs::rename(&tmp_path, out_path)?;
            Ok(())
        })();
        if write_res.is_err() {
            let _ = std::fs::remove_file(&tmp_path);
        }
        write_res?;
        Ok(json!({
            "output_path": p.output_path,
            "manifest_blake3": blake3::hash(&bytes).to_hex().to_string()
        }))
    }

    pub fn import_remap(&self, p: LibraryImportRemapParams) -> Result<Value> {
        let bytes = std::fs::read(&p.package_path).map_err(|_| anyhow!("INVALID_PARAMS"))?;
        let pkg: Value = serde_json::from_slice(&bytes).map_err(|_| anyhow!("INVALID_PARAMS"))?;
        let src_lib = pkg
            .get("library_id")
            .and_then(Value::as_str)
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
        let lib_name = pkg
            .get("library_name")
            .and_then(Value::as_str)
            .unwrap_or("Remapped Library");
        let assets = json_maps(&pkg, "logical_assets")?;
        let mut files_by = group_by_asset(json_maps(&pkg, "file_instances")?);
        let mut sigs_by = group_by_asset(json_maps(&pkg, "asset_signals").unwrap_or_default());
        let (roots, cands, index, aliases) = scan_remap_targets(&p.target_root_paths)?;
        let mut claimed = vec![false; cands.len()];
        let now = Database::now();
        let mut db = self.db_lock();
        let library_id = if db.library_exists(src_lib)? {
            format!("lib-{}", uuid())
        } else {
            src_lib.into()
        };
        let tx = db.tx()?;
        tx.execute(
            "INSERT INTO libraries(library_id, name, is_primary, merge_state, source_manifest_blake3, created_at, updated_at)
             VALUES(?1, ?2, (SELECT count(*) = 0 FROM libraries WHERE is_primary = 1 AND merge_state = 'active'),
                    'active', ?3, ?4, ?4)",
            params![
                library_id,
                lib_name,
                blake3::hash(&bytes).to_hex().to_string(),
                now
            ],
        )?;
        for (rid, name, abs_path, key) in &roots {
            tx.execute(
                "INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, is_online, auto_ingest_new, last_scanned_at, last_seen_at, created_at)
                 VALUES(?1, ?2, ?3, ?4, ?5, ?5, ?6, ?6, ?6)",
                params![rid, library_id, name, abs_path, key.is_some(), now],
            )?;
            if let Some(identity) = key {
                tx.execute(
                    "INSERT INTO scan_roots(root_id,library_id,identity) VALUES(?1,?2,?3)",
                    params![rid, library_id, identity],
                )?;
            }
        }
        let mut local_files = Vec::new();
        let (mut remapped, mut missing) = (0i64, 0i64);
        let (mut id_map, mut used_assets, mut used_sigs) =
            (HashMap::new(), HashSet::new(), HashSet::new());
        let (mut asset_rows, mut file_rows, mut sig_rows) = (Vec::new(), Vec::new(), Vec::new());

        for mut asset in assets.into_iter().filter(|a| !str_val(a, "asset_id").is_empty()) {
            let old_id = str_val(&asset, "asset_id").to_string();
            let collides =
                row_exists(&tx, "SELECT 1 FROM logical_assets WHERE asset_id = ?1", &old_id)?
                    || used_assets.contains(&old_id);
            let new_id = if collides {
                format!("remap-{}", uuid())
            } else {
                old_id.clone()
            };
            used_assets.insert(new_id.clone());
            id_map.insert(old_id.clone(), new_id.clone());
            asset.insert("asset_id".into(), json!(new_id));
            asset.insert("origin_library_id".into(), json!(library_id));
            asset.entry("updated_at").or_insert_with(|| json!(now));

            let mut sigs = sigs_by.remove(&old_id).unwrap_or_default();
            for sig in &mut sigs {
                sig.insert("asset_id".into(), json!(new_id));
                let sid = str_val(sig, "signal_id").to_string();
                let sig_collides = sid.is_empty()
                    || row_exists(&tx, "SELECT 1 FROM asset_signals WHERE signal_id = ?1", &sid)?
                    || used_sigs.contains(&sid);
                let final_sid = if sig_collides {
                    format!("sig-{}", uuid())
                } else {
                    sid
                };
                used_sigs.insert(final_sid.clone());
                sig.insert("signal_id".into(), json!(final_sid));
            }
            insert_fts_fresh(&tx, &asset, &sigs, "")?;
            asset_rows.push(asset);
            sig_rows.extend(sigs);

            for mut file in files_by.remove(&old_id).unwrap_or_default() {
                let sz = file.get("byte_size").and_then(Value::as_i64).unwrap_or(-1);
                let hit = remap_keys(str_val(&file, "rel_path"), sz, str_val(&file, "quick_hash"))
                    .into_iter()
                    .find_map(|k| {
                        let pos = index.get(&k)?.iter().copied().find(|&i| !claimed[i])?;
                        claimed[pos] = true;
                        Some(pos)
                    });
                file.insert("file_id".into(), json!(format!("file-{}", uuid())));
                file.insert("asset_id".into(), json!(new_id));
                file.entry("created_at").or_insert_with(|| json!(now));
                if let Some(idx) = hit {
                    remapped += 1;
                    let (ridx, ref sf) = cands[idx];
                    local_files.push((sf.identity.clone(), str_val(&file, "file_id").to_string()));
                    // remap_keys 仅匹配路径/quick_hash/文件名+大小，并非完整 BLAKE3 校验；统一置 pending 等待后台核验
                    file.insert("watch_root_id".into(), json!(roots[ridx].0));
                    file.insert("rel_path".into(), json!(sf.rel_path));
                    file.insert("byte_size".into(), json!(sf.byte_size));
                    file.insert("mtime_ns".into(), json!(sf.mtime_ns));
                    file.insert("quick_hash".into(), json!(sf.quick_hash));
                    file.insert("blake3_hash".into(), Value::Null);
                    file.insert("hash_state".into(), json!("pending"));
                } else {
                    missing += 1;
                    file.insert("watch_root_id".into(), json!(roots[0].0));
                    file.insert("hash_state".into(), json!("missing"));
                }
                file_rows.push(file);
            }
        }
        insert_rows(&tx, "logical_assets", asset_rows, None)?;
        insert_rows(&tx, "file_instances", file_rows, None)?;
        // Package metadata is portable. Device/inode ownership is not: derive
        // it exclusively from this machine's successfully remapped files.
        for (identity, file_id) in local_files {
            tx.prepare_cached(
                "INSERT INTO scan_files(library_id,identity,file_id)
                 SELECT ?1,?2,file_id FROM file_instances WHERE file_id=?3"
            )?.execute(params![library_id,identity,file_id])?;
        }
        insert_rows(&tx, "asset_signals", sig_rows, None)?;
        for aid in &used_assets {
            crate::semantic_tags::rebuild_asset_tags_fts(&tx, aid)?;
        }
        restore_albums(
            &tx,
            &library_id,
            json_maps(&pkg, "albums").unwrap_or_default(),
            json_maps(&pkg, "album_assets").unwrap_or_default(),
            &id_map,
        )?;
        let (mut untracked, mut by_root) = (Vec::new(), HashMap::<usize, Vec<ScannedFile>>::new());
        for (idx, (ridx, sf)) in cands.into_iter().enumerate() {
            if !claimed[idx] {
                untracked.push(sf.path.to_string_lossy().into_owned());
                if p.auto_link_untracked {
                    by_root.entry(ridx).or_default().push(sf);
                }
            }
        }
        untracked.sort();
        for (ridx, list) in by_root {
            scanner::insert_scanned(&tx, &library_id, &roots[ridx].0, &list)?;
        }
        for (ridx, key, rel) in aliases {
            crate::scan_index::alias(&tx, &library_id, &key, &roots[ridx].0, &rel)?;
        }
        tx.commit()?;
        Ok(json!({
            "library_id": library_id,
            "remapped_files": remapped,
            "missing_files": missing,
            "untracked_discovered_paths": untracked
        }))
    }
}

fn scan_remap_targets(
    paths: &[String],
) -> Result<(Vec<RootEntry>, Vec<(usize, ScannedFile)>, RemapIndex, Vec<PhysicalAlias>)> {
    let (mut roots, mut cands, mut index) = (Vec::new(), Vec::new(), RemapIndex::new());
    let mut aliases = Vec::new();
    let mut root_keys = HashSet::new();
    let mut file_keys = HashSet::new();
    for path in paths {
        let dir = Path::new(path).canonicalize().map_err(|_| anyhow!("ROOT_OFFLINE"))?;
        let key = crate::scan_cache::root_key(&dir).ok_or_else(|| anyhow!("ROOT_OFFLINE"))?;
        if !root_keys.insert(key.clone()) { continue; }
        let abs_path = dir.to_str().ok_or_else(|| anyhow!("ROOT_OFFLINE"))?;
        let ridx = roots.len();
        roots.push((
            format!("root-{}", uuid()),
            path_name(abs_path).into(),
            abs_path.to_string(),
            Some(key),
        ));
        for file in scanner::scan_root(&dir)? {
            if !file_keys.insert(file.identity.clone()) {
                aliases.push((ridx, file.identity, file.rel_path));
                continue;
            }
            let pos = cands.len();
            for key in remap_keys(&file.rel_path, file.byte_size, &file.quick_hash) {
                index.entry(key).or_default().push(pos);
            }
            cands.push((ridx, file));
        }
    }
    if roots.is_empty() {
        roots.push((format!("root-{}", uuid()), "离线目录".into(), String::new(), None));
    }
    Ok((roots, cands, index, aliases))
}

fn remap_keys(rel: &str, size: i64, quick_hash: &str) -> [(u8, String); 3] {
    [
        (0, format!("{rel}\0{size}")),
        (1, quick_hash.to_string()),
        (2, format!("{}\0{size}", path_name(rel).to_ascii_lowercase())),
    ]
}

fn json_maps(obj: &Value, key: &str) -> Result<Vec<JsonMap>> {
    let arr = obj
        .get(key)
        .and_then(Value::as_array)
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    Ok(arr.iter().filter_map(Value::as_object).cloned().collect())
}
