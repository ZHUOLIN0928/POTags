//! Opt-in, deterministic metadata-only benchmark. No home folders or model files.
use anyhow::{ensure, Result};
use potags_core::{db::Database, models::AssetsListParams, Engine};
use serde_json::json;
use std::{path::Path, time::Instant};

const SIZES: [usize; 5] = [5_000, 50_000, 100_000, 500_000, 1_000_000];
const PAGE: usize = 60;

// Every tenth item is deleted, the next one private. Equal dates exercise the
// asset-ID tiebreaker on every page. Do not use production assets in this example.
fn grow(db: &Database, from: usize, up_to: usize) -> Result<()> {
    for n in (from..up_to).step_by(2500) {
        db.conn.execute(
            "WITH RECURSIVE seq(i) AS (
                 SELECT ?1 + 1 UNION ALL SELECT i + 1 FROM seq WHERE i < ?2
             )
             INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,
                 primary_filename,imported_at,updated_at,is_deleted,vault_state)
             SELECT printf('%07d',i), 'a', 'photo', printf('%07d.jpg',i),
                    '2026-01-01', '2026-01-01', i % 10 = 0,
                    CASE WHEN i % 10 = 1 THEN 'encrypted_vault' ELSE 'none' END
             FROM seq",
            [n as i64, (n + 2500).min(up_to) as i64],
        )?;
    }
    db.conn.execute_batch("PRAGMA wal_checkpoint(TRUNCATE);")?;
    Ok(())
}

fn page(engine: &Engine, n: usize, offset: usize) -> Result<f64> {
    let params = AssetsListParams {
        library_id: "a".to_owned(),
        album_id: None,
        ai_provenance_kind: None,
        online_only: None,
        cursor: Some(offset.to_string()),
        limit: PAGE as i64,
    };
    let start = Instant::now();
    let result = engine.assets_list(params)?;
    let ms = start.elapsed().as_secs_f64() * 1_000.0;
    ensure!(
        result["total_count"] == n * 8 / 10,
        "incorrect visible count"
    );
    let items = result["items"].as_array().unwrap();
    ensure!(items.len() == PAGE, "incomplete page");
    for (index, row) in items.iter().enumerate() {
        let pos = offset + index;
        let expected = n - 1 - (pos / 8) * 10 - pos % 8;
        ensure!(
            row["asset_id"] == format!("{expected:07}"),
            "unexpected row at {pos}"
        );
    }
    Ok(ms)
}

fn sample(path: &Path, n: usize) -> Result<()> {
    let engine = Engine::open(path)?;
    let deep = n * 8 / 10 - PAGE;
    let first = page(&engine, n, 0)?;
    page(&engine, n, deep)?;
    let mut near_ms = Vec::new();
    let mut deep_ms = Vec::new();
    for _ in 0..7 {
        near_ms.push(page(&engine, n, 0)?);
        deep_ms.push(page(&engine, n, deep)?);
    }
    near_ms.sort_by(f64::total_cmp);
    deep_ms.sort_by(f64::total_cmp);
    println!(
        "{}",
        json!({
            "rows": n, "visible": n * 8 / 10, "page": PAGE,
            "database_bytes": std::fs::metadata(path)?.len(),
            "first_after_reopen_ms": first,
            "page_one_p50_ms": near_ms[3], "last_page_p50_ms": deep_ms[3],
            "page_one_samples_ms": near_ms, "last_page_samples_ms": deep_ms,
        })
    );
    Ok(())
}

fn main() -> Result<()> {
    let max_rows = match std::env::args().nth(1) {
        Some(arg) => arg.parse::<usize>()?,
        None => SIZES[0],
    };
    ensure!(SIZES.contains(&max_rows), "choose one of {SIZES:?}");
    let dir = tempfile::tempdir()?;
    let path = dir.path().join("catalog.sqlite");
    let mut from = 0;
    for n in SIZES.into_iter().take_while(|&n| n <= max_rows) {
        let db = Database::open(&path)?;
        if from == 0 {
            db.insert_library("a", "Synthetic")?;
        }
        grow(&db, from, n)?;
        drop(db);
        sample(&path, n)?;
        from = n;
    }
    Ok(())
}
