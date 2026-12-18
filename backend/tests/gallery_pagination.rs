//! Compare real assets.list pages to a separately sorted, in-memory gallery.
//! Synthetic metadata only: the fixture never creates or opens any media files.
use potags_core::{models::AssetsListParams, Engine};
use rusqlite::{params, Connection};
use serde_json::json;
use std::cmp::Reverse;
use tempfile::{tempdir, TempDir};

struct Asset {
    id: String,
    library: String,
    media: &'static str,
    provenance: &'static str,
    favorite: bool,
    manual: bool,
    instant: usize,
    imported: usize,
    online: bool,
    hash_state: &'static str,
}

fn fixture(count: usize) -> (TempDir, Engine, Connection, Vec<Asset>) {
    let dir = tempdir().unwrap();
    let db = dir.path().join("gallery.sqlite");
    let engine = Engine::open(&db).unwrap();
    let mut conn = Connection::open(db).unwrap();
    let tx = conn.transaction().unwrap();
    let dates = [
        "2026-02-28T00:00:00Z",
        "2026-03-01T00:00:00Z",
        "2026-03-02T00:00:00Z",
    ];
    for (library, state) in [
        ("main", "active"),
        ("east", "merged_attached"),
        ("west", "merged_attached"),
        ("solo", "active"),
        ("empty", "active"),
    ] {
        tx.execute(
            "INSERT INTO libraries(library_id,name,is_primary,merge_state,created_at,updated_at)
             VALUES (?1,?1,?2,?3,?4,?4)",
            params![library, library == "main", state, dates[0]],
        )
        .unwrap();
        for online in [false, true] {
            tx.execute(
                "INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,created_at)
                 VALUES (?1,?2,?1,'/fixture/'||?1,?3,?4)",
                params![format!("{library}-{online}"), library, online, dates[0]],
            ).unwrap();
        }
    }
    tx.execute(
        "INSERT INTO albums(album_id,origin_library_id,title,album_kind,created_at,updated_at)
         VALUES ('manual','main','Manual','user_manual',?1,?1)",
        [dates[0]],
    )
    .unwrap();

    let mut visible = Vec::new();
    for i in 0..count {
        // Lexicographic ID order differs from insertion order. Equal instants cross library
        // and page boundaries; invalid dates sort after valid instants, not by import time.
        let id = format!("asset-{i}");
        let library = ["main", "east", "solo", "west", "main"][i % 5];
        let media = ["photo", "live_photo", "video"][i % 3];
        let provenance = ["unknown", "camera_original", "ai_generated", "ai_assisted"][i / 3 % 4];
        let imported = i / 7 % dates.len();
        let (capture, instant) = match i % 8 {
            0 => (Some("2026-03-01T08:00:00+08:00"), 2),
            1 => (Some("2026:03:01 00:00:00"), 2),
            2 => (Some("2026-02-28T19:00:00-05:00"), 2),
            3 => (Some("2026-03-01T00:00:00.125Z"), 3),
            4 => (Some("broken"), 0),
            5 => (Some("2026-99-99"), 0),
            6 => (Some("2026-03-02T00:00:00Z"), 4),
            _ => (None, [1, 2, 4][imported]),
        };
        let deleted = i % 11 == 0;
        let vaulted = i % 13 == 0;
        let favorite = i % 7 == 3;
        let manual = i % 7 <= 3;
        tx.execute(
            "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,
               captured_at,imported_at,is_favorite,ai_provenance_kind,is_deleted,vault_state,updated_at)
             VALUES (?1,?2,?3,?1,?4,?5,?6,?7,?8,?9,?5)",
            params![id, library, media, capture, dates[imported], favorite, provenance, deleted,
                if vaulted { "encrypted_vault" } else { "none" }],
        ).unwrap();
        if manual {
            tx.execute(
                "INSERT INTO album_assets(album_id,asset_id,origin_library_id,added_at)
                 VALUES ('manual',?1,?2,?3)",
                params![id, library, dates[imported]],
            )
            .unwrap();
        }
        // No copies, offline only, online only, or two copies with conflicting status.
        let copies = i / 5 % 4;
        for (mask, online, hash) in [(1, false, "missing"), (2, true, "verified")] {
            if copies & mask != 0 {
                tx.execute(
                    "INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,
                       mime_type,byte_size,mtime_ns,quick_hash,hash_state,created_at)
                     VALUES (?1,?2,?3,?2,'primary','image/jpeg',10,1,?1,?4,?5)",
                    params![
                        format!("{id}-{online}"),
                        id,
                        format!("{library}-{online}"),
                        hash,
                        dates[imported]
                    ],
                )
                .unwrap();
            }
        }
        if !deleted && !vaulted {
            visible.push(Asset {
                id,
                library: library.into(),
                media,
                provenance,
                favorite,
                manual,
                instant,
                imported,
                online: copies >= 2,
                hash_state: ["pending", "missing", "verified", "pending"][copies],
            });
        }
    }
    tx.commit().unwrap();
    (dir, engine, conn, visible)
}

fn request(library: &str, album: Option<&str>) -> AssetsListParams {
    AssetsListParams {
        library_id: library.into(),
        album_id: album.map(str::to_owned),
        ai_provenance_kind: None,
        online_only: None,
        cursor: None,
        limit: 17,
    }
}

fn expected<'a>(rows: &'a [Asset], p: &AssetsListParams) -> Vec<&'a Asset> {
    let album = p.album_id.as_deref();
    let mut result: Vec<_> = rows
        .iter()
        .filter(|a| {
            let scoped = a.library == p.library_id
                || (p.library_id == "main"
                    && (matches!(a.library.as_str(), "east" | "west")
                        || a.library.starts_with("extra-")));
            let matches_album = match album {
                None | Some("smart-recent") => true,
                Some("smart-favorites") => a.favorite,
                Some("smart-photos") => a.media != "video",
                Some("smart-videos") => a.media == "video",
                Some("smart-offline") => !a.online,
                Some("smart-ai-generated") => {
                    matches!(a.provenance, "ai_generated" | "ai_assisted")
                }
                Some("manual") => a.manual,
                _ => false,
            };
            let provenance = p.ai_provenance_kind.as_deref().unwrap_or("").trim();
            scoped
                && matches_album
                && (provenance.is_empty() || a.provenance == provenance)
                && (p.online_only != Some(true) || a.online)
        })
        .collect();
    result.sort_by_key(|a| {
        let time = if album == Some("smart-recent") {
            a.imported
        } else {
            a.instant
        };
        Reverse((time, &a.id))
    });
    result
}

fn check_page(engine: &Engine, p: &AssetsListParams, rows: &[&Asset], offset: usize) {
    let response = engine.assets_list(p.clone()).unwrap();
    let items = response["items"].as_array().unwrap();
    let start = offset.min(rows.len());
    let end = (start + p.limit.clamp(1, 1000) as usize).min(rows.len());
    let next = (end < rows.len()).then(|| end.to_string());
    assert_eq!(response["total_count"], rows.len(), "{p:?}");
    assert_eq!(response.get("next_cursor"), Some(&json!(next)), "{p:?}");
    assert_eq!(items.len(), end - start, "{p:?}");
    for (item, a) in items.iter().zip(&rows[start..end]) {
        assert_eq!(item["asset_id"], a.id, "{p:?}");
        assert_eq!(item["origin_library_id"], a.library, "{p:?}");
        assert_eq!(item["is_online"], a.online, "{p:?} {}", a.id);
        assert_eq!(item["hash_state"], a.hash_state, "{p:?} {}", a.id);
    }
}

#[test]
fn random_access_and_cursor_boundaries_match_independent_order() {
    let (_dir, engine, _conn, rows) = fixture(1800);
    for library in ["main", "east", "solo", "empty"] {
        let mut p = request(library, None);
        let sorted = expected(&rows, &p);
        let n = sorted.len();
        if library == "main" {
            assert!(n > 1000);
        }
        for (offset, limit) in [
            (0, i64::MAX),
            (83, 0),
            (1, 33),
            (n / 2, 41),
            (n.saturating_sub(1), 7),
            (n, 5),
            (n + 1, 1),
            (17, i64::MIN),
            (83, 23),
            (1000, 999),
        ] {
            p.cursor = Some(offset.to_string());
            p.limit = limit;
            check_page(&engine, &p, &sorted, offset);
        }
        for cursor in ["-42", "garbage", "9223372036854775808", ""] {
            p.cursor = Some(cursor.into());
            p.limit = 3;
            check_page(&engine, &p, &sorted, 0);
        }
        p.cursor = Some(i64::MAX.to_string());
        check_page(&engine, &p, &sorted, n);
    }
    let err = engine.assets_list(request("missing", None)).unwrap_err();
    assert_eq!(err.to_string(), "LIBRARY_NOT_FOUND");
}

#[test]
fn filtered_and_combined_libraries_have_no_gaps_or_duplicate_rows() {
    let (_dir, engine, _conn, rows) = fixture(240);
    for album in [
        None,
        Some("smart-recent"),
        Some("smart-offline"),
        Some("smart-photos"),
        Some("smart-videos"),
        Some("smart-favorites"),
        Some("smart-ai-generated"),
        Some("manual"),
        Some("missing"),
    ] {
        for (library, online, provenance) in [
            ("main", None, None),
            ("east", Some(false), Some("  ")),
            ("main", Some(true), Some(" camera_original ")),
        ] {
            let mut p = request(library, album);
            p.online_only = online;
            p.ai_provenance_kind = provenance.map(str::to_owned);
            let sorted = expected(&rows, &p);
            for offset in (0..=sorted.len()).step_by(p.limit as usize) {
                p.cursor = (offset > 0).then(|| offset.to_string());
                check_page(&engine, &p, &sorted, offset);
            }
        }
    }
}

#[test]
fn repeated_offsets_observe_committed_visibility_and_sort_changes() {
    let (_dir, engine, conn, mut rows) = fixture(180);
    let p = request("main", None);
    check_page(&engine, &p, &expected(&rows, &p), 0);
    conn.execute_batch(
        "BEGIN;
         UPDATE libraries SET merge_state='detached' WHERE library_id='west';
         UPDATE watch_roots SET is_online=0 WHERE library_id='east';
         UPDATE logical_assets SET is_deleted=1 WHERE asset_id='asset-5';
         UPDATE logical_assets SET vault_state='encrypted_vault' WHERE asset_id='asset-9';
         UPDATE logical_assets SET captured_at='2030-01-01' WHERE asset_id='asset-1';",
    )
    .unwrap();
    check_page(&engine, &p, &expected(&rows, &p), 0);
    conn.execute_batch("COMMIT;").unwrap();
    rows.retain(|a| !matches!(a.id.as_str(), "asset-5" | "asset-9"));
    for a in &mut rows {
        if a.library == "east" {
            a.online = false;
        }
        if a.id == "asset-1" {
            a.instant = 5;
        }
    }
    for album in [None, Some("smart-offline")] {
        let mut p = request("main", album);
        let mut sorted = expected(&rows, &p);
        sorted.retain(|a| a.library != "west");
        for offset in [0, 33, 1, 0] {
            p.cursor = Some(offset.to_string());
            check_page(&engine, &p, &sorted, offset);
        }
    }
    conn.execute(
        "UPDATE libraries SET merge_state='merged_attached' WHERE library_id='west'",
        [],
    )
    .unwrap();
    check_page(&engine, &p, &expected(&rows, &p), 0);
}

#[test]
fn overlapping_and_wide_library_scopes_keep_set_semantics() {
    let (_dir, engine, conn, mut rows) = fixture(120);
    // The primary is selected explicitly and also appears in the attached set.
    conn.execute(
        "UPDATE libraries SET merge_state='merged_attached' WHERE is_primary=1",
        [],
    )
    .unwrap();
    let date = "2026-03-02T00:00:00Z";
    for i in 0..=40 {
        if i > 0 {
            let library = format!("extra-{i:02}");
            conn.execute(
                "INSERT INTO libraries(library_id,name,merge_state,created_at,updated_at)
                 VALUES (?1,?1,'merged_attached',?2,?2)",
                params![library, date],
            )
            .unwrap();
            conn.execute(
                "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,
                   imported_at,updated_at) VALUES (?1,?1,'photo',?1,?2,?2)",
                params![library, date],
            )
            .unwrap();
            rows.push(Asset {
                id: library.clone(),
                library,
                media: "photo",
                provenance: "unknown",
                favorite: false,
                manual: false,
                instant: 4,
                imported: 2,
                online: false,
                hash_state: "pending",
            });
        }
        // 3, 16, 17 and 43 distinct libraries, each containing at least one visible asset.
        if [0, 13, 14, 40].contains(&i) {
            for album in [None, Some("smart-recent")] {
                let mut p = request("main", album);
                let sorted = expected(&rows, &p);
                for offset in (0..sorted.len()).step_by(p.limit as usize) {
                    p.cursor = Some(offset.to_string());
                    check_page(&engine, &p, &sorted, offset);
                }
            }
        }
    }
}

#[test]
fn single_origin_counts_survive_visibility_changes_and_scope_expansion() {
    let (dir, engine, conn, _) = fixture(0);
    let mcp = Engine::open_for_mcp(dir.path().join("gallery.sqlite")).unwrap();
    // Sparse rowids, tied timestamps, and overlapping vault + trash states.
    conn.execute_batch(
        "WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<1024)
         INSERT INTO logical_assets(rowid,asset_id,origin_library_id,media_kind,primary_filename,
                                   imported_at,updated_at,is_deleted,vault_state)
         SELECT i*i, printf('id-%04d',i), 'main','photo','test.jpg','2026-01-01','2026-01-01',
                i%11=0, CASE WHEN i%13=0 THEN 'encrypted_vault' ELSE 'none' END FROM seq;",
    )
    .unwrap();

    let mut ids: Vec<_> = (1..=1024)
        .rev()
        .filter(|i| i % 11 != 0 && i % 13 != 0)
        .map(|i| format!("id-{i:04}"))
        .collect();
    let check = |ids: &[String]| {
        for album in [None, Some("smart-recent")] {
            let mut p = request("main", album);
            for offset in [0, ids.len().saturating_sub(3), ids.len()] {
                p.cursor = Some(offset.to_string());
                let page = engine.assets_list(p.clone()).unwrap();
                assert_eq!(page, mcp.assets_list(p.clone()).unwrap());
                assert_eq!(page["total_count"], ids.len());
                let end = (offset + p.limit as usize).min(ids.len());
                assert_eq!(page["next_cursor"], json!((end < ids.len()).then(|| end.to_string())));
                let items: Vec<_> = page["items"].as_array().unwrap().iter()
                    .map(|item| item["asset_id"].as_str().unwrap())
                    .collect();
                assert_eq!(items, &ids[offset..end]);
            }
        }
    };
    check(&ids);
    // An independent library must not inflate the total or displace rows on a reverse page.
    conn.execute_batch(
        "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,
                                    imported_at,updated_at)
         VALUES ('z-last','solo','photo','other.jpg','2026-01-01','2026-01-01');",
    )
    .unwrap();
    check(&ids);
    conn.execute("UPDATE libraries SET merge_state='merged_attached' WHERE library_id='solo'", []).unwrap();
    ids.insert(0, "z-last".into());
    check(&ids);
    conn.execute_batch(
        "DELETE FROM logical_assets WHERE asset_id='z-last';
         UPDATE logical_assets SET is_deleted=(asset_id!='id-0001');"
    ).unwrap();
    check(&["id-0001".into()]);
    conn.execute("UPDATE logical_assets SET is_deleted=1", []).unwrap();
    check(&[]);
}
