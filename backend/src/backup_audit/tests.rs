use super::*;
use crate::{
    models::{AssetsListParams, LibraryCreateParams},
    rpc::dispatch_line,
};
use serde_json::json;
use std::os::unix::fs::MetadataExt;
use std::{fs, os::unix::fs::symlink, path::Path};
use tempfile::tempdir;

fn file(root: &str, role: &str, hash: &str) -> IndexedFile {
    IndexedFile {
        root: root.into(),
        relative: role.into(),
        location: root.into(),
        role: role.into(),
        online: true,
        size: 5,
        mtime: 1,
        state: "verified".into(),
        hash: hash.into(),
        verified_at: String::new(),
    }
}

fn issues(files: Vec<IndexedFile>, live: bool) -> BTreeSet<Issue> {
    let asset = Asset {
        id: "example".into(),
        live,
        files,
    };
    classify(&asset, &mut |f| match f.location.as_str() {
        "A" | "Partition2" => Ok(1),
        "B" => Ok(2),
        "C" => Ok(3),
        "offline" => Err(CopyState::Offline),
        "missing" => Err(CopyState::Missing),
        "pending" => Err(CopyState::Unverified),
        _ => Err(CopyState::UnknownDevice),
    })
    .issues
}

#[test]
fn roots_and_partitions_do_not_prove_an_independent_backup() {
    use Issue::*;
    let photo = |root| file(root, "primary", "same");
    assert_eq!(
        issues(vec![photo("A"), photo("Partition2")], false),
        BTreeSet::from([SingleDisk])
    );
    assert!(issues(vec![photo("A"), photo("B")], false).is_empty());
    assert_eq!(
        issues(
            vec![
                photo("A"),
                photo("unknown"),
                photo("pending"),
                photo("offline")
            ],
            false
        ),
        BTreeSet::from([SingleDisk, UnknownDevice, Unverified, Offline])
    );
    assert_eq!(
        issues(vec![photo("A"), file("B", "primary", "changed")], false),
        BTreeSet::from([HashConflict])
    );
    assert_eq!(
        issues(vec![photo("A"), photo("B"), photo("offline")], false),
        BTreeSet::from([Offline])
    );
    assert_eq!(
        issues(vec![photo("unknown")], false),
        BTreeSet::from([UnknownDevice])
    );
}

#[test]
fn live_and_raw_require_matching_sets_and_do_not_confuse_offline_with_missing() {
    use Issue::*;
    let photo = |root| file(root, "primary", "jpg");
    let mov = |root| file(root, "live_video", "mov");
    assert_eq!(
        issues(vec![photo("A")], true),
        BTreeSet::from([SingleDisk, MissingLiveVideo])
    );
    assert_eq!(
        issues(vec![mov("A")], true),
        BTreeSet::from([MissingPrimary])
    );
    assert_eq!(
        issues(vec![photo("A"), mov("offline")], true),
        BTreeSet::from([SingleDisk, Offline])
    );
    assert_eq!(
        issues(vec![photo("A"), mov("B")], true),
        BTreeSet::from([SingleDisk, SplitSet])
    );
    assert_eq!(
        issues(vec![photo("A"), photo("B"), mov("missing"), mov("A")], true),
        BTreeSet::from([SingleDisk, MissingLiveVideo])
    );
    assert!(issues(vec![photo("A"), photo("B"), mov("B"), mov("A")], true).is_empty());
    assert_eq!(
        issues(vec![photo("A"), photo("B"), file("B", "raw", "raw")], false),
        BTreeSet::from([SingleDisk, SplitSet])
    );
    assert_eq!(
        issues(
            vec![photo("A"), photo("B"), mov("A"), mov("B"), photo("C")],
            true
        ),
        BTreeSet::from([SplitSet])
    );
    assert_eq!(
        issues(
            vec![photo("A"), photo("B"), file("missing", "raw", "raw")],
            false
        ),
        BTreeSet::from([MissingRaw])
    );
}

fn library(engine: &Engine, root: &Path) -> Result<String> {
    Ok(engine.library_create(LibraryCreateParams {
        name: "test".into(),
        db_dir: root.join("db").to_string_lossy().into(),
        initial_root_paths: vec![root.to_string_lossy().into()],
    })?["library_id"]
        .as_str()
        .unwrap()
        .to_owned())
}

fn dispatch(engine: &Engine, lib: &str, items: Value) -> Result<Value> {
    let response = dispatch_line(
        engine,
        &json!({
            "jsonrpc":"2.0","method":"assets.backup_audit","id":"check",
            "params":{"library_id":lib,"items":items}
        })
        .to_string(),
    );
    response
        .result
        .ok_or_else(|| anyhow::anyhow!("{:?}", response.error))
}

#[test]
fn album_to_rpc_is_read_only_and_excludes_foreign_deleted_and_private_assets() -> Result<()> {
    let root = tempdir()?;
    let primary = root.path().canonicalize()?.join("旅游.jpg");
    let video = root.path().join("旅游.mov");
    fs::write(&primary, b"image")?;
    fs::write(&video, b"movie")?;
    fs::write(root.path().join("旅游.xmp"), b"metadata")?;
    let engine = Engine::memory()?;
    let lib = library(&engine, root.path())?;
    engine.run_hash_batch(&lib, 10)?;
    let id: String = engine.db.lock().unwrap().conn.query_row(
        "SELECT asset_id FROM logical_assets",
        [],
        |r| r.get(0),
    )?;
    let album = engine.albums_create(json!({"library_id":lib,"title":"检查"}))?;
    engine.albums_add_assets(json!({"album_id":album["album_id"],"asset_ids":[id]}))?;
    let list = engine.assets_list(AssetsListParams {
        library_id: lib.clone(),
        album_id: Some(album["album_id"].as_str().unwrap().into()),
        ai_provenance_kind: None,
        online_only: None,
        cursor: None,
        limit: 128,
    })?;
    assert_eq!(list["total_count"], 1);
    fs::remove_file(&video)?;
    let by_id = json!({"asset_id":list["items"][0]["asset_id"]});
    let by_path = json!({"primary_path": primary});
    let changes = || engine.db.lock().unwrap().conn.total_changes();
    let before = changes();
    let findings = dispatch(&engine, &lib, json!([by_id, by_path]))?;
    assert_eq!(changes(), before);
    assert_eq!(findings["items"][0], findings["items"][1]);
    assert!(findings["items"][0]["issues"]
        .as_array()
        .unwrap()
        .contains(&json!("missing_live_video")));
    assert_eq!(findings["items"][0]["copies"].as_array().unwrap().len(), 2);
    assert!(!findings.to_string().contains(root.path().to_str().unwrap()));
    assert_eq!(fs::read(&primary)?, b"image");
    engine
        .db
        .lock()
        .unwrap()
        .insert_library("other", "另一库")?;
    let hidden = json!({"issues":["unverified"],"copies":[]});
    let check_hidden = |lib: &str| -> Result<()> {
        assert_eq!(
            dispatch(&engine, lib, json!([by_id, by_path]))?["items"],
            json!([hidden, hidden])
        );
        Ok(())
    };
    check_hidden("other")?;
    engine
        .db
        .lock()
        .unwrap()
        .conn
        .execute("UPDATE logical_assets SET is_deleted=1", [])?;
    check_hidden(&lib)?;
    engine.db.lock().unwrap().conn.execute(
        "UPDATE logical_assets SET is_deleted=0, vault_state='encrypted_vault'",
        [],
    )?;
    check_hidden(&lib)?;
    assert!(dispatch(
        &engine,
        &lib,
        json!([{"asset_id":id,"primary_path":primary}])
    )
    .is_err());
    assert!(dispatch(&engine, &lib, json!(vec![by_id; 129])).is_err());
    Ok(())
}

#[test]
fn hard_links_share_one_disk_and_unverified_changes_cannot_clear_a_warning() -> Result<()> {
    let root = tempdir()?;
    let image = root.path().canonicalize()?.join("a.jpg");
    fs::write(&image, b"photo")?;
    let engine = Engine::memory()?;
    let library_id = library(&engine, root.path())?;
    // Model a pre-existing catalog with both links. Newer scanners can
    // legitimately collapse aliases by inode before the audit runs.
    fs::hard_link(&image, root.path().join("b.jpg"))?;
    let inserted = engine.db.lock().unwrap().conn.execute(
        "INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,
                                    byte_size,mtime_ns,quick_hash,hash_state,created_at)
         SELECT 'legacy-link',asset_id,watch_root_id,'b.jpg',role,mime_type,
                byte_size,mtime_ns,quick_hash,hash_state,created_at
         FROM file_instances WHERE rel_path='a.jpg'",
        [],
    )?;
    assert_eq!(inserted, 1);
    let params = || {
        serde_json::from_value(json!({"library_id":library_id,"items":[{"primary_path":image}]}))
            .unwrap()
    };
    let audit = || {
        let mut probe = probe::Probe::default();
        probe
            .disks
            .insert(fs::metadata(&image).unwrap().dev(), Some(1));
        engine
            .audit_with(params(), |file| probe.inspect(file))
            .unwrap()
    };
    assert_eq!(audit()["items"][0]["issues"], json!(["unverified"]));
    engine.run_hash_batch(&library_id, 10)?;
    let result = audit();
    assert_eq!(result["items"][0]["issues"], json!(["single_disk"]));
    assert_eq!(result["items"][0]["copies"].as_array().unwrap().len(), 2);
    fs::write(&image, b"changed")?;
    assert_eq!(audit()["items"][0]["issues"], json!(["unverified"]));
    fs::remove_file(&image)?;
    symlink(root.path().join("b.jpg"), &image)?;
    assert_eq!(audit()["items"][0]["issues"], json!(["unverified"]));
    Ok(())
}

#[test]
fn database_is_unlocked_during_probes_and_vault_transition_redacts_results() -> Result<()> {
    let root = tempdir()?;
    let image = root.path().canonicalize()?.join("a.jpg");
    fs::write(&image, b"photo")?;
    let engine = Engine::memory()?;
    let library_id = library(&engine, root.path())?;
    let params =
        serde_json::from_value(json!({"library_id":library_id,"items":[{"primary_path":image}]}))?;
    let result = engine.audit_with(params, |_| {
        engine
            .db
            .try_lock()
            .unwrap()
            .conn
            .execute(
                "UPDATE logical_assets SET vault_state='encrypted_vault'",
                [],
            )
            .unwrap();
        Ok(1)
    })?;
    assert_eq!(
        result["items"][0],
        json!({"issues":["unverified"],"copies":[]})
    );
    Ok(())
}
