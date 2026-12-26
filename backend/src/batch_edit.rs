//! Transactional manual batch edits. The journal and metadata share one SQLite commit;
//! the source media never need to be opened, even for path-based local-folder clients.
use crate::{
    db::Database,
    engine::{uuid, Engine},
    library_tools::asset_id_for_path,
    personal_concepts::{recompute_personal_prototype, sync_user_tags_signal},
    query_ops::resolve_alias,
    semantic_tags::rebuild_asset_tags_fts,
    vault_ops::req_str,
};
use anyhow::{anyhow, ensure, Result};
use rusqlite::{params, OptionalExtension, Transaction};
use serde_json::{json, Value};
use std::collections::BTreeSet;

fn prune_empty_batches(tx: &Transaction<'_>, library: &str) -> Result<usize> {
    Ok(tx.execute(
        "DELETE FROM manual_batches WHERE library_id=?1
           AND NOT EXISTS (SELECT 1 FROM manual_changes c WHERE c.batch_id=manual_batches.batch_id)",
        [library],
    )?)
}

fn check_library(tx: &Transaction<'_>, library: &str) -> Result<()> {
    ensure!(
        tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM libraries WHERE library_id=?1 AND merge_state='active')",
            [library],
            |r| r.get::<_, bool>(0),
        )?,
        "LIBRARY_NOT_FOUND"
    );
    Ok(())
}

fn resolve_targets(tx: &Transaction<'_>, library: &str, p: &Value) -> Result<BTreeSet<String>> {
    let (values, paths) = match (p.get("asset_ids"), p.get("paths")) {
        (Some(Value::Array(ids)), None) => (ids, false),
        (None, Some(Value::Array(paths))) => (paths, true),
        _ => return Err(anyhow!("INVALID_PARAMS")),
    };
    ensure!(
        !values.is_empty() && values.len() <= 50_000,
        "INVALID_PARAMS"
    );
    values
        .iter()
        .map(|v| {
            let key = v
                .as_str()
                .filter(|s| !s.is_empty())
                .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
            if paths {
                asset_id_for_path(tx, library, key)
            } else {
                resolve_alias(tx, key)
            }
        })
        .collect()
}

fn read_value(tx: &Transaction<'_>, library: &str, id: &str, tag: Option<&str>) -> Result<i64> {
    tx.prepare_cached(
        "SELECT CASE WHEN ?3 IS NULL THEN a.rating ELSE COALESCE(t.polarity,0) END
         FROM logical_assets a LEFT JOIN analysis_user_tags t ON t.asset_id=a.asset_id AND t.tag=?3
         WHERE a.asset_id=?1 AND a.origin_library_id=?2 AND a.is_deleted=0 AND a.vault_state='none'",
    )?
    .query_row(params![id, library, tag], |r| r.get(0))
    .optional()?
    .ok_or_else(|| anyhow!("ASSET_NOT_FOUND"))
}

fn write_value(
    tx: &Transaction<'_>,
    id: &str,
    tag: Option<&str>,
    value: i64,
    now: &str,
) -> Result<()> {
    if let Some(tag) = tag {
        if value == 0 {
            tx.execute(
                "DELETE FROM analysis_user_tags WHERE asset_id=?1 AND tag=?2",
                params![id, tag],
            )?;
        } else {
            ensure!(matches!(value, -1 | 1), "INVALID_PARAMS");
            let source = if value == 1 {
                "user_manual"
            } else {
                "user_reject"
            };
            tx.execute(
                "INSERT OR REPLACE INTO analysis_user_tags(asset_id,tag,polarity,source,note,updated_at)
                 VALUES(?1,?2,?3,?4,'',?5)",
                params![id, tag, value, source, now],
            )?;
        }
        sync_user_tags_signal(tx, id, now)?;
        rebuild_asset_tags_fts(tx, id)?;
    } else {
        tx.prepare_cached("UPDATE logical_assets SET rating=?1,updated_at=?2 WHERE asset_id=?3")?
            .execute(params![value, now, id])?;
    }
    Ok(())
}

fn change(tx: &Transaction<'_>, id: &str, before: i64, after: i64) -> Result<Value> {
    let mut stmt = tx.prepare_cached(
        "SELECT rtrim(r.abs_path,'/') || '/' || f.rel_path
         FROM file_instances f JOIN watch_roots r ON r.root_id=f.watch_root_id
         WHERE f.asset_id=?1 AND f.role='primary' ORDER BY f.file_id",
    )?;
    let paths = stmt
        .query_map([id], |r| r.get::<_, String>(0))?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(json!({"asset_id": id, "paths": paths, "before_value": before, "after_value": after}))
}

// Use the very same eligibility check in the preview and in the confirming transaction.
const DIFF: &str = "
    SELECT b.batch_id, b.created_at, b.tag, b.after_value, c.before_value, c.asset_id,
           a.primary_filename, (c.superseded=0 AND b.after_value=CASE WHEN b.tag IS NULL
              THEN a.rating ELSE COALESCE(t.polarity,0) END) AS eligible
    FROM manual_batches b JOIN manual_changes c ON c.batch_id=b.batch_id
    JOIN logical_assets a ON a.asset_id=c.asset_id
    LEFT JOIN analysis_user_tags t ON t.asset_id=a.asset_id AND t.tag=b.tag
    WHERE b.library_id=?1 AND a.origin_library_id=?1 AND a.is_deleted=0 AND a.vault_state='none'";

impl Engine {
    pub(crate) fn assets_batch_edit(&self, p: Value) -> Result<Value> {
        let library = req_str(&p, "library_id")?;
        let (tag, target) = match (p.get("tag"), p.get("rating")) {
            (Some(_), None) => {
                let tag = req_str(&p, "tag")?;
                ensure!(
                    tag != "__note__" && tag.chars().count() <= 256,
                    "INVALID_PARAMS"
                );
                (Some(tag), 1)
            }
            (None, Some(r)) => (
                None,
                r.as_i64()
                    .filter(|n| (0..=5).contains(n))
                    .ok_or_else(|| anyhow!("INVALID_PARAMS"))?,
            ),
            _ => return Err(anyhow!("INVALID_PARAMS")),
        };
        let mut db = self.db_lock();
        let tx = db.tx()?;
        check_library(&tx, library)?;
        prune_empty_batches(&tx, library)?;
        let ids = resolve_targets(&tx, library, &p)?;
        let batch = uuid();
        let now = Database::now();
        let mut changes = Vec::new();
        for id in &ids {
            let old = read_value(&tx, library, id, tag)?;
            if old == target {
                continue;
            }
            if changes.is_empty() {
                tx.execute(
                    "INSERT INTO manual_batches(batch_id,library_id,tag,after_value,created_at)
                     VALUES(?1,?2,?3,?4,?5)",
                    params![batch, library, tag, target, now],
                )?;
            }
            write_value(&tx, id, tag, target, &now)?;
            tx.prepare_cached(
                "INSERT INTO manual_changes(batch_id,asset_id,before_value) VALUES(?1,?2,?3)",
            )?
            .execute(params![batch, id, old])?;
            changes.push(change(&tx, id, old, target)?);
        }
        let mut prototype = None;
        if !changes.is_empty() {
            // One prototype rebuild per batch, not one full-library search per photo.
            if let Some(tag) = tag {
                prototype = Some(recompute_personal_prototype(&tx, library, tag, &now)?);
            }
            tx.execute(
                "DELETE FROM manual_batches WHERE library_id=?1 AND seq IN
                (SELECT seq FROM manual_batches WHERE library_id=?1 ORDER BY seq DESC LIMIT -1 OFFSET 50)",
                [library],
            )?;
        }
        tx.commit()?;
        Ok(
            json!({"batch_id": (!changes.is_empty()).then_some(batch), "tag": tag,
            "changes": changes, "skipped": ids.len() - changes.len(), "prototype": prototype}),
        )
    }

    pub(crate) fn assets_batch_undo_preview(&self, p: Value) -> Result<Value> {
        let library = req_str(&p, "library_id")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        check_library(&tx, library)?;
        let pruned = prune_empty_batches(&tx, library)?;
        let mut stmt = tx.prepare(&format!(
            "SELECT batch_id,created_at,tag,after_value,sum(n),sum(restorable),min(sample),
                    json_group_object(before_value,restorable) FILTER (WHERE restorable>0)
             FROM (
                SELECT batch_id,created_at,tag,after_value,before_value,count(*) AS n,
                       sum(eligible) AS restorable,min(CASE WHEN eligible THEN primary_filename END) AS sample
                FROM ({DIFF}) GROUP BY batch_id,before_value
             ) GROUP BY batch_id ORDER BY created_at DESC,batch_id DESC"
        ))?;
        let mut rows = stmt.query([library])?;
        let mut items = Vec::new();
        while let Some(row) = rows.next()? {
            let restore_counts: Value = serde_json::from_str(&row.get::<_, String>(7)?)?;
            items.push(json!({
                "batch_id": row.get::<_, String>(0)?, "created_at": row.get::<_, String>(1)?,
                "tag": row.get::<_, Option<String>>(2)?, "after_value": row.get::<_, i64>(3)?,
                "total": row.get::<_, i64>(4)?, "eligible": row.get::<_, i64>(5)?,
                "sample": row.get::<_, Option<String>>(6)?, "restore_counts": restore_counts,
            }));
        }
        drop(rows);
        drop(stmt);
        if pruned > 0 {
            tx.commit()?;
        }
        Ok(json!({ "items": items }))
    }

    pub(crate) fn assets_batch_undo(&self, p: Value) -> Result<Value> {
        let library = req_str(&p, "library_id")?;
        let batch = req_str(&p, "batch_id")?;
        let mut db = self.db_lock();
        let tx = db.tx()?;
        check_library(&tx, library)?;
        prune_empty_batches(&tx, library)?;
        let mut stmt = tx.prepare(&format!("{DIFF} AND b.batch_id=?2 ORDER BY c.asset_id"))?;
        // Materialize before writing: the metadata triggers invalidate history in the same DB.
        let rows = stmt
            .query_map(params![library, batch], |row| {
                Ok((
                    row.get::<_, Option<String>>(2)?,
                    row.get::<_, i64>(3)?,
                    row.get::<_, i64>(4)?,
                    row.get::<_, String>(5)?,
                    row.get::<_, bool>(7)?,
                ))
            })?
            .collect::<rusqlite::Result<Vec<_>>>()?;
        drop(stmt);
        let tag = rows
            .first()
            .ok_or_else(|| anyhow!("INVALID_PARAMS"))?
            .0
            .as_deref();
        let now = Database::now();
        let mut changes = Vec::new();
        for (_, target, old, id, eligible) in &rows {
            if *eligible {
                write_value(&tx, id, tag, *old, &now)?;
                changes.push(change(&tx, id, *target, *old)?);
            }
        }
        if let Some(tag) = tag.filter(|_| !changes.is_empty()) {
            recompute_personal_prototype(&tx, library, tag, &now)?;
        }
        tx.execute(
            "DELETE FROM manual_batches WHERE batch_id=?1 AND library_id=?2",
            params![batch, library],
        )?;
        tx.commit()?;
        Ok(
            json!({"batch_id": batch, "tag": tag, "changes": changes, "skipped": rows.len() - changes.len()}),
        )
    }
}
