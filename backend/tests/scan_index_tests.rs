//! End-to-end RPC/daemon fixtures only. Never enumerate actual camera rolls.
use potags_core::{
    rpc::{dispatch, Request},
    Engine,
};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{
    fs,
    path::Path,
    sync::{Arc, Barrier},
};
use tempfile::tempdir;

fn rpc(e: &Engine, method: &str, params: Value) -> Value {
    let r = dispatch(
        e,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(1),
            method: method.into(),
            params,
        },
    );
    assert!(r.error.is_none(), "{method}: {:?}", r.error);
    r.result.unwrap()
}
fn create(e: &Engine, path: &Path, roots: Value) -> Value {
    rpc(
        e,
        "library.create",
        json!({"name":"synthetic","db_dir":path,"initial_root_paths":roots}),
    )
}
fn count(c: &Connection, table: &str) -> i64 {
    c.query_row(&format!("SELECT count(*) FROM {table}"), [], |r| r.get(0))
        .unwrap()
}

#[test]
fn unchanged_empty_root_survives_restart_and_nested_changes_are_discovered() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("photos");
    let deep = root.join("2025/12");
    fs::create_dir_all(&deep).unwrap();
    let path = tmp.path().join("state.sqlite");
    let ctx = create(&Engine::open(&path).unwrap(), tmp.path(), json!([root]));
    let db = Connection::open(&path).unwrap();
    assert_eq!(count(&db, "scan_directories"), 3);
    assert_eq!(count(&db, "scan_events"), 1);
    let e = Engine::open(&path).unwrap();
    db.execute("UPDATE watch_roots SET last_scanned_at='unchanged'", [])
        .unwrap();
    assert_eq!(e.run_watch_roots_poll().unwrap(), 0);
    assert_eq!(count(&db, "watch_roots WHERE last_scanned_at='unchanged'"), 1);
    std::thread::sleep(std::time::Duration::from_millis(10));
    let photo = deep.join("hello.jpg");
    fs::write(&photo, b"first").unwrap();
    assert_eq!(e.run_watch_roots_poll().unwrap(), 1);
    assert_eq!(count(&db, "file_instances"), 1);
    // Dirty checkpoint forces comparison even though in-place writes leave
    // the parent directory's mtime alone. Not a mock of actual macOS delivery.
    fs::write(&photo, b"changed in place").unwrap();
    db.execute("UPDATE scan_events SET pending_flags=1", []).unwrap();
    e.run_watch_roots_poll().unwrap();
    assert_eq!(
        count(&db, "file_instances WHERE byte_size=16 AND hash_state='pending'"),
        1
    );
    assert_eq!(count(&db, "scan_events WHERE pending_flags=0"), 1);
    db.execute("UPDATE scan_events SET verified_at=0", []).unwrap();
    e.run_watch_roots_poll().unwrap();
    assert_eq!(count(&db, "scan_events WHERE verified_at>0"), 1);
    fs::remove_file(&photo).unwrap();
    assert_eq!(
        rpc(&e, "library.rescan_root", json!({"library_id":ctx["library_id"]}))["marked_missing"],
        1
    );
    assert_eq!(count(&db, "scan_files"), 0);
    fs::write(&photo, b"recovered").unwrap();
    assert_eq!(
        rpc(&e, "library.rescan_root", json!({"library_id":ctx["library_id"]}))["recovered_files"],
        1
    );
    assert_eq!(count(&db, "scan_files"), 1);
}

#[test]
fn unplug_and_different_drive_at_same_path_do_not_erase_index() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("Photos");
    let unplugged = tmp.path().join("unplugged");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("one.jpg"), b"original").unwrap();
    let path = tmp.path().join("state.sqlite");
    let e = Engine::open(&path).unwrap();
    let ctx = create(&e, tmp.path(), json!([root]));
    let db = Connection::open(&path).unwrap();
    fs::rename(&root, &unplugged).unwrap();
    e.run_watch_roots_poll().unwrap();
    assert_eq!(count(&db, "watch_roots WHERE is_online=0"), 1);
    fs::create_dir(&root).unwrap();
    fs::write(root.join("other.jpg"), b"unrelated").unwrap();
    e.run_watch_roots_poll().unwrap();
    assert_eq!(count(&db, "watch_roots WHERE is_online=0"), 1);
    assert_eq!(count(&db, "file_instances"), 1);
    assert_eq!(count(&db, "file_instances WHERE hash_state='missing'"), 0);
    fs::rename(&root, tmp.path().join("other")).unwrap();
    fs::rename(&unplugged, &root).unwrap();
    e.run_watch_roots_poll().unwrap();
    assert_eq!(count(&db, "watch_roots WHERE is_online=1"), 1);
    rpc(
        &e,
        "library.remove_root",
        json!({"library_id":ctx["library_id"],"root_id":ctx["watch_root_ids"][0]}),
    );
    for t in [
        "scan_files",
        "scan_roots",
        "scan_directories",
        "scan_events",
        "scan_aliases",
    ] {
        assert_eq!(count(&db, t), 0);
    }
    assert_eq!(fs::read(root.join("one.jpg")).unwrap(), b"original");
}

#[cfg(unix)]
#[test]
fn hard_links_nested_roots_aliases_and_companions_share_physical_ownership() {
    use std::os::unix::fs::symlink;
    for parent_first in [false, true] {
        let tmp = tempdir().unwrap();
        let root = tmp.path().join("photos");
        let trip = root.join("trip");
        fs::create_dir_all(&trip).unwrap();
        for ext in ["jpg", "xmp", "mov", "dng"] {
            fs::write(trip.join(format!("one.{ext}")), ext).unwrap();
        }
        symlink(&root, trip.join("cycle")).unwrap();
        let alias = tmp.path().join("link");
        symlink(&trip, &alias).unwrap();
        let photo = trip.join("one.jpg");
        fs::hard_link(&photo, trip.join("z.jpg")).unwrap();
        fs::copy(&photo, trip.join("copy.jpg")).unwrap();
        let path = tmp.path().join("db.sqlite");
        let e = Engine::open(&path).unwrap();
        let (first, second) = if parent_first {
            (&root, &trip)
        } else {
            (&trip, &root)
        };
        let ctx = create(&e, tmp.path(), json!([first]));
        let lib = ctx["library_id"].clone();
        e.run_hash_batch(lib.as_str().unwrap(), 20).unwrap();
        let mount = |dir: &Path| rpc(&e, "library.mount_root", json!({"library_id":lib,"abs_path":dir}));
        let second_id = mount(second)["root_id"].clone();
        let reused = mount(&alias);
        assert_eq!(reused["reused"], true);
        let db = Connection::open(&path).unwrap();
        assert_eq!(count(&db, "watch_roots"), 2);
        assert_eq!(count(&db, "scan_files"), 5);
        assert_eq!(count(&db, "file_instances"), 5);
        assert_eq!(
            count(&db, "logical_assets"),
            1,
            "no temp ghosts after BLAKE3 promotion"
        );
        assert_eq!(count(&db, "file_instances WHERE role!='primary'"), 3);
        rpc(&e, "library.rescan_root", json!({"library_id":lib}));
        let removed = rpc(
            &e,
            "library.remove_root",
            json!({"library_id":lib,"root_id":ctx["watch_root_ids"][0]}),
        );
        assert_eq!(removed["removed_assets"], 0);
        e.run_watch_roots_poll().unwrap();
        assert_eq!(count(&db, "file_instances"), 5);
        assert_eq!(count(&db, "scan_files"), 5);
        assert_eq!(count(&db, "logical_assets"), 1);
        assert_eq!(
            rpc(&e, "library.list_roots", json!({"library_id":lib}))["roots"][0]["root_id"],
            second_id
        );
        assert_eq!(fs::read(&photo).unwrap(), b"jpg");
        assert!(trip.join("cycle").is_symlink());
    }
}

#[test]
fn concurrent_mounts_share_a_root_even_across_connections() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("photos");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("x.jpg"), b"synthetic").unwrap();
    let path = tmp.path().join("db.sqlite");
    let e = Engine::open(&path).unwrap();
    let ctx = create(&e, tmp.path(), json!([]));
    let barrier = Arc::new(Barrier::new(6));
    let mut threads = Vec::new();
    for _ in 0..6 {
        let other = Engine::open(&path).unwrap();
        let request = json!({"library_id":ctx["library_id"],"abs_path":root});
        let barrier = barrier.clone();
        threads.push(std::thread::spawn(move || {
            barrier.wait();
            rpc(&other, "library.mount_root", request)["root_id"].clone()
        }));
    }
    let roots: Vec<_> = threads.into_iter().map(|t| t.join().unwrap()).collect();
    assert!(roots.iter().all(|r| r == &roots[0]));
    let c = Connection::open(&path).unwrap();
    for table in [
        "watch_roots",
        "scan_roots",
        "scan_events",
        "file_instances",
        "scan_files",
        "logical_assets",
    ] {
        assert_eq!(count(&c, table), 1);
    }
    assert_eq!(count(&c, "pragma_foreign_key_check"), 0);
}

#[cfg(unix)]
#[test]
fn uncertain_traversal_does_not_mark_files_missing_or_commit_a_clean_checkpoint() {
    use std::{ffi::OsString, os::unix::ffi::OsStringExt};
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("photos");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("original.jpg"), b"synthetic").unwrap();
    let path = tmp.path().join("db.sqlite");
    let e = Engine::open(&path).unwrap();
    let ctx = create(&e, tmp.path(), json!([root]));
    let c = Connection::open(&path).unwrap();
    fs::rename(root.join("original.jpg"), tmp.path().join("saved")).unwrap();
    // A filename that cannot be represented in SQLite's UTF-8 rel_path.
    let invalid = root.join(OsString::from_vec(b"invalid-\xff.jpg".to_vec()));
    if fs::write(&invalid, b"unreadable name").is_err() {
        // Some filesystems enforce UTF-8 at the directory entry level.
        return;
    }
    c.execute("UPDATE scan_events SET pending_flags=2", []).unwrap();
    e.run_watch_roots_poll().unwrap();
    assert_eq!(count(&c, "file_instances WHERE hash_state='missing'"), 0);
    assert_eq!(count(&c, "scan_events WHERE pending_flags=2"), 1);
    fs::remove_file(invalid).unwrap();
    assert_eq!(
        rpc(&e, "library.rescan_root", json!({"library_id":ctx["library_id"]}))["marked_missing"],
        1
    );
}

#[test]
fn older_indexes_are_backfilled_without_losing_labels_and_auto_ingest_is_respected() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("photos");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("x.jpg"), b"original").unwrap();
    let path = tmp.path().join("db.sqlite");
    let e = Engine::open(&path).unwrap();
    let ctx = create(&e, tmp.path(), json!([]));
    let lib = ctx["library_id"].clone();
    rpc(
        &e,
        "library.mount_root",
        json!({"library_id":lib,"abs_path":root,"auto_ingest_new":false}),
    );
    let c = Connection::open(&path).unwrap();
    c.execute_batch(
        "UPDATE logical_assets SET rating=4; DELETE FROM scan_roots; DELETE FROM scan_files;
                     DELETE FROM scan_events; DELETE FROM scan_directories;",
    )
    .unwrap();
    drop(e);
    let e = Engine::open(&path).unwrap();
    fs::write(root.join("new.jpg"), b"another").unwrap();
    assert_eq!(e.run_watch_roots_poll().unwrap(), 0);
    assert_eq!(count(&c, "file_instances"), 1);
    assert_eq!(
        rpc(&e, "library.rescan_root", json!({"library_id":lib}))["added_assets"],
        1
    );
    assert_eq!(count(&c, "logical_assets WHERE rating=4"), 1);
    assert_eq!(count(&c, "scan_files"), 2);
}

#[test]
fn additive_upgrade_real_v1_database_and_cache_rollback_round_trip() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("originals");
    fs::create_dir(&root).unwrap();
    fs::write(root.join("photo.jpg"), b"sample").unwrap();
    let db_path = tmp.path().join("v1.sqlite");
    let c = Connection::open(&db_path).unwrap();
    c.execute_batch(potags_core::db::SCHEMA_V1).unwrap();
    c.execute_batch(
        "INSERT INTO libraries(library_id,name,is_primary,created_at,updated_at)
      VALUES('legacy','Existing library',1,'2025','2025');",
    )
    .unwrap();
    c.execute(
        "INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,created_at) VALUES
      ('r','legacy','media',?1,'2025')",
        [root.canonicalize().unwrap().to_string_lossy()],
    )
    .unwrap();
    c.execute_batch("INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,rating,updated_at)
        VALUES('temp:test','legacy','photo','photo.jpg','2025',5,'2025');
        INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,quick_hash,created_at)
        VALUES('f','temp:test','r','photo.jpg','primary','image/jpeg',6,0,'original','2025');").unwrap();
    let public_ddl = || {
        c.query_row(
            "SELECT group_concat(sql) FROM (SELECT sql FROM sqlite_master WHERE name IN
        ('watch_roots','file_instances','logical_assets','libraries') ORDER BY name)",
            [],
            |r| r.get::<_, String>(0),
        )
        .unwrap()
    };
    let initial = public_ddl();
    for _ in 0..2 {
        let e = Engine::open(&db_path).unwrap();
        e.run_watch_roots_poll().unwrap();
        drop(e);
        assert_eq!(count(&c, "scan_files"), 1);
        assert_eq!(count(&c, "logical_assets WHERE rating=5"), 1);
        assert_eq!(count(&c, "file_instances WHERE file_id='f'"), 1);
        assert_eq!(public_ddl(), initial);
        // Exercise a cache-only rollback on this throwaway database.
        c.execute_batch(
            "BEGIN;
            DROP TRIGGER scan_forget_remapped;
            DROP TRIGGER scan_forget_missing;
            DROP TABLE scan_aliases; DROP TABLE scan_files;
            DROP TABLE scan_roots; DROP TABLE scan_events; DROP TABLE scan_directories;
            COMMIT;",
        )
        .unwrap();
        c.execute_batch(potags_core::db::SCHEMA_V1).unwrap();
        assert_eq!(count(&c, "pragma_foreign_key_check"), 0);
        assert_eq!(public_ddl(), initial);
    }
    assert_eq!(fs::read(root.join("photo.jpg")).unwrap(), b"sample");
}

#[cfg(unix)]
#[test]
fn portable_package_excludes_local_keys_and_overlapping_remap_rebuilds_them() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("source");
    let inner = root.join("trip");
    fs::create_dir_all(&inner).unwrap();
    fs::write(inner.join("one.jpg"), b"sample").unwrap();
    let source = Engine::open(tmp.path().join("source.sqlite")).unwrap();
    let context = create(&source, tmp.path(), json!([root]));
    let package = tmp.path().join("index.potags");
    rpc(
        &source,
        "library.export_index",
        json!({"library_id":context["library_id"],"output_path":package}),
    );
    let payload: Value = serde_json::from_slice(&fs::read(&package).unwrap()).unwrap();
    assert_eq!(payload["schema_version"], "1.0.0");
    assert!(payload
        .as_object()
        .unwrap()
        .keys()
        .all(|k| !k.starts_with("scan_")));
    assert!(payload["file_instances"][0].get("identity").is_none());
    assert!(payload["watch_roots"][0].get("stream_uuid").is_none());
    let alias = tmp.path().join("link");
    std::os::unix::fs::symlink(&inner, &alias).unwrap();
    let migrated = tmp.path().join("remap.sqlite");
    let e = Engine::open(&migrated).unwrap();
    let remap = rpc(
        &e,
        "library.import_remap",
        json!({"package_path":package,"target_root_paths":[root,alias,inner],"auto_link_untracked":true}),
    );
    assert_eq!(remap["remapped_files"], 1);
    assert_eq!(remap["untracked_discovered_paths"], json!([]));
    let c = Connection::open(&migrated).unwrap();
    assert_eq!(count(&c, "scan_roots"), 2);
    assert_eq!(count(&c, "scan_files"), 1);
    assert_eq!(count(&c, "scan_aliases"), 1);
    e.run_watch_roots_poll().unwrap();
    assert_eq!(count(&c, "file_instances"), 1);
    assert_eq!(count(&c, "logical_assets"), 1);
}

#[test]
fn incremental_companions_attach_to_existing_primary_across_batches() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("photos");
    let sub = root.join("trip");
    fs::create_dir_all(&sub).unwrap();
    fs::write(sub.join("IMG_1001.JPG"), b"primary-photo-bytes").unwrap();
    let db_path = tmp.path().join("state.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let ctx = create(&engine, tmp.path(), json!([root]));
    let lib = ctx["library_id"].as_str().unwrap();
    let db = Connection::open(&db_path).unwrap();
    assert_eq!(count(&db, "logical_assets"), 1);
    assert_eq!(count(&db, "file_instances"), 1);

    // 模拟主图已通过 BLAKE3 升级后，后续增量补拷同 stem 的 Live Photo .mov 与 .xmp sidecar
    engine.run_hash_batch(lib, 10).unwrap();
    std::thread::sleep(std::time::Duration::from_millis(15));
    fs::write(sub.join("img_1001.mov"), b"live-video-companion").unwrap();
    fs::write(sub.join("IMG_1001.xmp"), b"<x:xmpmeta/>").unwrap();
    let rescan = rpc(&engine, "library.rescan_root", json!({"library_id": lib}));
    assert_eq!(rescan["added_assets"], 0, "伴生文件不应拆出新的 logical_asset");
    assert_eq!(count(&db, "logical_assets"), 1);
    assert_eq!(count(&db, "file_instances"), 3);
    assert_eq!(count(&db, "file_instances WHERE role = 'live_video'"), 1);
    assert_eq!(count(&db, "file_instances WHERE role = 'xmp_sidecar'"), 1);
    assert_eq!(
        count(&db, "logical_assets WHERE media_kind = 'live_photo'"),
        1,
        "后续补入 .mov 应将主照片自动升级为 live_photo"
    );
}
