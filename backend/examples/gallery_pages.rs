//! Reproducible gallery benchmark. Run in each checkout, with identical build flags:
//! cargo run --locked --example gallery_pages -- 50000 1 5
//! Arguments: assets, libraries (primary + merged), odd timed rounds per page.
//! Compare rows for matching inputs + page keys; response_blake3 must match exactly.
//! This measures Engine::assets_list, not RPC, file scanning or thumbnail generation.
use anyhow::{ensure, Result};
use potags_core::{models::AssetsListParams, Engine};
use rusqlite::{params, Connection};
use serde_json::json;
use std::{cmp::Reverse, time::Instant};

const LIMIT: usize = 120;

fn seed(db: &mut Connection, rows: usize, libraries: usize) -> Result<()> {
    db.execute_batch(
        "PRAGMA foreign_keys=ON; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-32000;",
    )?;
    for id in 0..libraries {
        let name = format!("lib-{id}");
        db.execute(
            "INSERT INTO libraries(library_id, name, is_primary, merge_state, created_at, updated_at)
             VALUES (?1, ?1, ?2, CASE WHEN ?2 THEN 'active' ELSE 'merged_attached' END, '2026', '2026')",
            params![name, id == 0],
        )?;
        db.execute(
            "INSERT INTO watch_roots(root_id, library_id, display_name, abs_path, created_at)
             VALUES (?1, ?1, ?1, '/synthetic/'||?1, '2026')",
            [&name],
        )?;
    }
    // Shuffled captures in 1024-row batches, many equal timestamps, some import fallback.
    // Every 20 IDs: one deleted and one vaulted. Sparse file metadata, no actual media.
    for start in (0..rows).step_by(10_000) {
        let end = (start + 10_000).min(rows);
        let tx = db.transaction()?;
        tx.execute(
            "WITH RECURSIVE seq(i) AS (
                 VALUES (?1) UNION ALL SELECT i+1 FROM seq WHERE i+1 < ?2
             )
             INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,
                                        captured_at,imported_at,is_deleted,vault_state,updated_at)
             SELECT printf('a%08d', i), 'lib-'||(i%?3), 'photo', printf('IMG_%08d.jpg', i),
                CASE WHEN i%37 != 0 THEN strftime('%Y-%m-%dT%H:%M:%SZ',
                    1700000000 + (i/1024*1024 + i*307%1024)/11, 'unixepoch') END,
                strftime('%Y-%m-%dT%H:%M:%SZ', 1700000000 + i/5, 'unixepoch'),
                i%20=0, CASE WHEN i%20=1 THEN 'encrypted_vault' ELSE 'none' END, '2026'
             FROM seq",
            params![start, end, libraries],
        )?;
        tx.execute(
            "INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,
                                        byte_size,mtime_ns,quick_hash,hash_state,created_at)
             SELECT asset_id,asset_id,origin_library_id,primary_filename,'primary','image/jpeg',
                    2048,1700000000,asset_id,'verified',imported_at
             FROM logical_assets WHERE rowid > ?1 AND rowid <= ?2 AND rowid%10=6",
            params![start, end],
        )?;
        tx.commit()?;
    }
    db.execute_batch("PRAGMA wal_checkpoint(TRUNCATE)")?;
    Ok(())
}

fn main() -> Result<()> {
    let args = std::env::args()
        .skip(1)
        .map(|s| s.parse::<usize>())
        .collect::<Result<Vec<_>, _>>()?;
    ensure!(
        args.len() == 3,
        "expected <assets> <libraries> <odd rounds>"
    );
    let (rows, libraries, rounds) = (args[0], args[1], args[2]);
    ensure!((1_000..=1_000_000).contains(&rows));
    ensure!((1..=32).contains(&libraries) && (1..=101).contains(&rounds) && rounds % 2 == 1);

    let tmp = tempfile::tempdir()?;
    let path = tmp.path().join("gallery.sqlite");
    let engine = Engine::open(&path)?;
    let mut db = Connection::open(&path)?;
    let start = Instant::now();
    seed(&mut db, rows, libraries)?;
    let seed_ms = start.elapsed().as_secs_f64() * 1e3;
    drop(db);
    println!(
        "{}",
        json!({
            "rows": rows, "libraries": libraries, "seed_ms": seed_ms,
            "db_bytes": path.metadata()?.len(), "sqlite": rusqlite::version(),
            "debug_assertions": cfg!(debug_assertions),
        })
    );

    for recent in [false, true] {
        let mut ids: Vec<_> = (0..rows).filter(|i| i % 20 >= 2).collect();
        ids.sort_unstable_by_key(|&i| {
            let time = if recent || i % 37 == 0 {
                i / 5
            } else {
                (i / 1024 * 1024 + i * 307 % 1024) / 11
            };
            Reverse((time, i))
        });
        let total = ids.len();
        for (page, offset) in [
            ("first", 0),
            ("middle", total / 2),
            ("oldest", total - LIMIT),
            ("partial", total - 37),
        ] {
            let end = (offset + LIMIT).min(total);
            let next = (end < total).then(|| end.to_string());
            let mut samples = Vec::new();
            let mut digest = None;
            for round in 0..=rounds {
                let request = AssetsListParams {
                    library_id: "lib-0".into(),
                    album_id: recent.then(|| "smart-recent".into()),
                    ai_provenance_kind: None,
                    online_only: None,
                    cursor: (offset != 0).then(|| offset.to_string()),
                    limit: LIMIT as i64,
                };
                let start = Instant::now();
                let result = engine.assets_list(request)?;
                let ms = start.elapsed().as_secs_f64() * 1e3;
                if round != 0 {
                    samples.push(ms);
                }
                // A separate in-memory oracle checks the order, count and pagination boundaries.
                ensure!(result["total_count"] == total && result["next_cursor"] == json!(next));
                let items = result["items"].as_array().expect("missing items");
                ensure!(items.len() == end - offset);
                for (item, &i) in items.iter().zip(&ids[offset..end]) {
                    ensure!(
                        item["asset_id"] == format!("a{i:08}"),
                        "unexpected row: {item}"
                    );
                }
                let hash = blake3::hash(&serde_json::to_vec(&result)?);
                ensure!(
                    *digest.get_or_insert(hash) == hash,
                    "unstable page response"
                );
            }
            let mut sorted = samples.clone();
            sorted.sort_unstable_by(f64::total_cmp);
            println!(
                "{}",
                json!({
                    "rows": rows, "libraries": libraries, "total": total,
                    "order": if recent { "smart-recent" } else { "gallery" }, "page": page,
                    "offset": offset, "items": end - offset, "next_cursor": next,
                    "samples_ms": samples, "p50_ms": sorted[rounds/2],
                    "response_blake3": digest.unwrap().to_hex().as_str(),
                })
            );
        }
    }
    Ok(())
}
