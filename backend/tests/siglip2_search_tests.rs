use anyhow::Result;
use potags_core::{
    db::Database,
    siglip2::{dot_product_le_bytes, encode_f32_blob, search_vectors, SIGLIP2_MODEL_NAME},
};
use rusqlite::{params, Connection};
use std::time::Instant;

fn add_vector(conn: &Connection, id: &str, library: &str, vec: &[f32]) -> Result<()> {
    conn.prepare_cached(
        "INSERT INTO logical_assets (asset_id, origin_library_id, media_kind, primary_filename, imported_at, updated_at)
         VALUES (?1, ?2, 'photo', 'synthetic.jpg', 'now', 'now')",
    )?.execute(params![id, library])?;
    conn.prepare_cached(
        "INSERT INTO analysis_semantic_vectors (asset_id, library_id, model_name, dim, vector_blob, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, 'now')",
    )?.execute(params![id, library, SIGLIP2_MODEL_NAME, vec.len(), encode_f32_blob(vec)])?;
    Ok(())
}

#[test]
fn unaligned_little_endian_dot_keeps_four_lane_rounding_and_tails() {
    let q: Vec<_> = (0..771).map(|i| (i as f32 * 0.321).cos()).collect();
    let v: Vec<_> = (0..771).map(|i| (i as f32 * 0.123).sin()).collect();
    let mut bytes = vec![0x7f];
    bytes.extend(encode_f32_blob(&v));
    for n in [0, 1, 2, 3, 4, 5, 7, 19, 768, 769, 770, 771] {
        let mut lanes = [0.0f32; 4];
        let full = n / 4 * 4;
        for i in 0..full {
            lanes[i % 4] += q[i] * v[i];
        }
        let mut expected = (lanes[0] + lanes[1]) + (lanes[2] + lanes[3]);
        for i in full..n {
            expected += q[i] * v[i];
        }
        let actual = dot_product_le_bytes(&q[..n], &bytes[1..1 + 4 * n]);
        assert_eq!(actual.to_bits(), expected.to_bits(), "n={n}");
    }
    assert_eq!(dot_product_le_bytes(&q, &bytes), 0.0);
    assert_eq!(dot_product_le_bytes(&q, &bytes[2..]), 0.0);
}

#[test]
fn top_k_respects_visibility_threshold_and_model_before_ranking() -> Result<()> {
    let db = Database::memory()?;
    for id in ["primary", "attached", "other"] {
        db.insert_library(id, id)?;
    }
    let conn = &db.conn;
    for (id, lib, score) in [
        ("low", "primary", 0.25),
        ("match", "primary", 0.5),
        ("merged", "attached", 0.75),
        ("hidden", "attached", 1.0),
        ("removed", "primary", 1.0),
        ("unrelated", "other", 1.0),
        ("different-model", "primary", 1.0),
        ("invalid", "primary", f32::NAN),
    ] {
        add_vector(conn, id, lib, &[score])?;
    }
    conn.execute_batch(
        "UPDATE libraries SET merge_state = 'merged_attached' WHERE library_id = 'attached';
         UPDATE logical_assets SET vault_state = 'encrypted_vault' WHERE asset_id = 'hidden';
         UPDATE logical_assets SET is_deleted = 1 WHERE asset_id = 'removed';
         UPDATE analysis_semantic_vectors SET model_name = 'other' WHERE asset_id = 'different-model';
         UPDATE analysis_semantic_vectors SET library_id = 'primary' WHERE asset_id = 'unrelated';"
    )?;
    let search = |lib, k| search_vectors(conn, lib, &[1.0], 0.5, k);
    assert!(search("primary", 0)?.is_empty());
    assert_eq!(search("primary", 1)?, vec![("merged".into(), 0.75)]);
    assert_eq!(
        search("primary", 60)?,
        vec![("merged".into(), 0.75), ("match".into(), 0.5)]
    );
    assert_eq!(search("other", 60)?, vec![("unrelated".into(), 1.0)]);
    conn.execute_batch(
        "UPDATE libraries SET merge_state = 'detached' WHERE library_id = 'attached';",
    )?;
    assert_eq!(search("primary", 60)?, vec![("match".into(), 0.5)]);
    Ok(())
}

#[test]
fn bounded_top_k_matches_full_sort_on_a_mixed_score_stream() -> Result<()> {
    let db = Database::memory()?;
    db.insert_library("p", "p")?;
    let mut expected = Vec::new();
    for i in 0..997 {
        let id = format!("asset-{i}");
        let score = ((i * 53) % 997) as f32 / 997.0;
        add_vector(&db.conn, &id, "p", &[score])?;
        if score >= 0.08 {
            expected.push((id, score));
        }
    }
    expected.sort_by(|a, b| b.1.total_cmp(&a.1));
    for k in [1, 60, 300, 1500] {
        let hits = search_vectors(&db.conn, "p", &[1.0], 0.08, k)?;
        assert_eq!(hits, expected[..k.min(expected.len())]);
    }
    Ok(())
}

// Run with cargo test --release --test siglip2_search_tests bench_vector_scan -- --ignored --nocapture.
// Seeded 768-d normalized vectors, broad matches, precomputed query. Time only
// search_vectors, including SQLite eligibility checks and ranking, not inference.
#[test]
#[ignore = "manual benchmark; needs ~250 MiB for the 50K in-memory database"]
fn bench_vector_scan() -> Result<()> {
    const DIM: usize = 768;
    let mut db = Database::memory()?;
    db.insert_library("p", "p")?;
    db.insert_library("secondary", "secondary")?;
    db.conn.execute_batch(
        "UPDATE libraries SET merge_state = 'merged_attached' WHERE library_id = 'secondary';",
    )?;
    let mut seed = 7u32;
    let query = [1.0 / (DIM as f32).sqrt(); DIM];
    let mut start = 0;
    for count in [5_000, 50_000] {
        let tx = db.conn.transaction()?;
        for i in start..count {
            let mut vector = [0.0; DIM];
            for x in &mut vector {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                *x = seed as f32 / u32::MAX as f32 - 0.475;
            }
            let norm = vector.iter().map(|x| x * x).sum::<f32>().sqrt();
            for x in &mut vector {
                *x /= norm;
            }
            let prefix = (i as u64).wrapping_mul(0x7163_bfc3_21fa_3447);
            let id = format!("b3:{prefix:016x}{i:048x}");
            let origin = if i % 10 == 0 { "secondary" } else { "p" };
            add_vector(&tx, &id, origin, &vector)?;
        }
        tx.commit()?;
        start = count;
        // All rows via the primary scope, then just the 10% in one origin.
        for (lib, eligible) in [("p", count), ("secondary", count / 10)] {
            let search = || search_vectors(&db.conn, lib, &query, 0.08, 60);
            let reference = search()?;
            assert_eq!(reference.len(), 60);
            let mut samples = Vec::new();
            for _ in 0..11 {
                let t = Instant::now();
                let hits = search()?;
                samples.push(t.elapsed());
                assert_eq!(hits, reference);
            }
            samples.sort();
            eprintln!(
                "SigLIP2 {eligible}/{count} eligible: median {:?} (11 warm runs)",
                samples[5]
            );
        }
    }
    Ok(())
}
