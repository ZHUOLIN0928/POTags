use anyhow::{ensure, Result};
use potags_core::{rpc::dispatch_line, Engine};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{
    fs,
    os::unix::fs::{symlink, MetadataExt},
    path::{Path, PathBuf},
    thread::sleep,
    time::Duration,
};

fn rpc(engine: &Engine, method: &str, params: Value) -> Result<Value> {
    let line = json!({"id":"test","method":method,"params":params,"jsonrpc":"2.0"}).to_string();
    let response = dispatch_line(engine, &line);
    ensure!(response.error.is_none(), "{:?}", response.error);
    Ok(response.result.unwrap())
}

fn wait(engine: &Engine, lib: &str, id: &str) -> Result<Value> {
    for _ in 0..500 {
        let list = rpc(engine, "export.list_resumable", json!({"library_id": lib}))?;
        let task = list["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|v| v["export_id"] == id)
            .unwrap();
        if task["running"] == false {
            return Ok(task.clone());
        }
        sleep(Duration::from_millis(10));
    }
    anyhow::bail!("export did not settle")
}

fn files(path: &Path) -> Vec<PathBuf> {
    let mut result: Vec<_> = walkdir::WalkDir::new(path)
        .into_iter()
        .map(Result::unwrap)
        .filter(|e| e.file_type().is_file())
        .map(|e| e.into_path())
        .collect();
    result.sort();
    result
}

fn library(engine: &Engine, base: &Path, roots: &[&Path]) -> Result<String> {
    let reply = rpc(
        engine,
        "library.create",
        json!({"name":"test","db_dir":base,"initial_root_paths":roots}),
    )?;
    Ok(reply["library_id"].as_str().unwrap().into())
}

#[test]
fn two_drives_same_name_user_resumes_after_restart_and_hash_promotion() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let base = tmp.path().canonicalize()?;
    let (a, b, out, detached) = (
        base.join("A"),
        base.join("B"),
        base.join("output"),
        base.join("unplugged"),
    );
    for d in [&a, &b, &out] {
        fs::create_dir(d)?;
    }
    fs::write(a.join("a.jpg"), b"one")?;
    fs::write(b.join("a.jpg"), b"two")?;
    let path = base.join("index.sqlite");
    let engine = Engine::open(&path)?;
    let lib = library(&engine, &base, &[&a, &b])?;
    fs::rename(&b, &detached)?;
    let start = json!({"library_id":lib,"source_paths":[a.join("a.jpg"),b.join("a.jpg"),b.join("a.jpg")],"target_path":out});
    let id = rpc(&engine, "export.start_resumable", start.clone())?["export_id"]
        .as_str()
        .unwrap()
        .to_owned();
    let task = json!({"library_id":lib,"export_id":id});
    let first = wait(&engine, &lib, &id)?;
    assert_eq!(first["total"], 2);
    assert_eq!(first["done"], 1);
    assert_eq!(first["offline"], 1);
    let first_path = files(&out)[0].clone();
    let inode = first_path.metadata()?.ino();
    assert_eq!(fs::read(&first_path)?, b"one");
    drop(engine);
    fs::rename(&detached, &b)?;
    let engine = Engine::open(&path)?;
    engine.run_hash_batch(&lib, 10)?;
    assert_eq!(wait(&engine, &lib, &id)?["done"], 1);
    assert_eq!(files(&out).len(), 1);
    rpc(&engine, "export.resume", task.clone())?;
    assert_eq!(wait(&engine, &lib, &id)?["done"], 2);
    assert_eq!(files(&out).len(), 2);
    assert!(files(&out).iter().any(|f| fs::read(f).unwrap() == b"two"));
    assert_eq!(first_path.metadata()?.ino(), inode);
    // A fresh selection after promotion reuses the same two groups.
    let rerun = rpc(&engine, "export.start_resumable", start)?;
    assert_eq!(
        wait(&engine, &lib, rerun["export_id"].as_str().unwrap())?["done"],
        2
    );
    assert_eq!(files(&out).len(), 2);
    assert_eq!(first_path.metadata()?.ino(), inode);
    rpc(&engine, "export.dismiss", task)?;
    assert_eq!(files(&out).len(), 2);
    Ok(())
}

#[test]
fn missing_live_companion_wrong_media_and_vault_never_publish_a_partial_group() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let base = tmp.path().canonicalize()?;
    let (root, out) = (base.join("photos"), base.join("out"));
    fs::create_dir(&root)?;
    fs::create_dir(&out)?;
    let mov = root.join("pair.mov");
    fs::write(root.join("pair.jpg"), b"image")?;
    fs::write(root.join("pair.xmp"), b"metadata")?;
    fs::write(&mov, b"movie")?;
    let db = base.join("index.sqlite");
    let engine = Engine::open(&db)?;
    let lib = library(&engine, &base, &[&root])?;
    engine.run_hash_batch(&lib, 10)?;
    let conn = Connection::open(&db)?;
    let asset: String = conn.query_row(
        "SELECT asset_id FROM logical_assets WHERE media_kind='live_photo'",
        [],
        |r| r.get(0),
    )?;
    fs::rename(&mov, base.join("hidden"))?;
    let start = json!({"library_id":lib,"asset_ids":[asset],"target_path":out});
    let reply = rpc(&engine, "export.start_resumable", start)?;
    let id = reply["export_id"].as_str().unwrap();
    let task = json!({"library_id":lib,"export_id":id});
    assert_eq!(wait(&engine, &lib, id)?["offline"], 1);
    assert_eq!(out.read_dir()?.count(), 0);
    fs::write(&mov, b"wrong")?;
    rpc(&engine, "export.resume", task.clone())?;
    assert_eq!(wait(&engine, &lib, id)?["changed"], 1);
    assert_eq!(out.read_dir()?.count(), 0);
    fs::rename(base.join("hidden"), &mov)?;
    conn.execute(
        "UPDATE logical_assets SET vault_state='encrypted_vault'",
        [],
    )?;
    rpc(&engine, "export.resume", task.clone())?;
    assert_eq!(wait(&engine, &lib, id)?["changed"], 1);
    assert!(files(&out).is_empty());
    conn.execute("UPDATE logical_assets SET vault_state='none'", [])?;
    rpc(&engine, "export.resume", task)?;
    assert_eq!(wait(&engine, &lib, id)?["done"], 1);
    assert_eq!(out.read_dir()?.count(), 1);
    assert_eq!(files(&out).len(), 3);
    Ok(())
}

#[test]
fn interrupted_after_publish_recovers_and_conflicting_file_is_not_overwritten() -> Result<()> {
    let tmp = tempfile::tempdir()?;
    let base = tmp.path().canonicalize()?;
    let (root, out) = (base.join("photos"), base.join("out"));
    fs::create_dir(&root)?;
    fs::create_dir(&out)?;
    let src = root.join("pic.jpg");
    fs::write(&src, b"real")?;
    let path = base.join("index.sqlite");
    let engine = Engine::open(&path)?;
    let lib = library(&engine, &base, &[&root])?;
    let start = json!({"library_id":lib,"source_paths":[src],"target_path":out});
    let reply = rpc(&engine, "export.start_resumable", start)?;
    let id = reply["export_id"].as_str().unwrap();
    let task = json!({"library_id":lib,"export_id":id});
    assert_eq!(wait(&engine, &lib, id)?["done"], 1);
    drop(engine);
    let output = files(&out)[0].clone();
    let inode = output.metadata()?.ino();
    let conn = Connection::open(&path)?;
    conn.execute("UPDATE resumable_export_items SET state='pending'", [])?;
    fs::rename(&root, base.join("offline"))?;
    let engine = Engine::open(&path)?;
    rpc(&engine, "export.resume", task.clone())?;
    assert_eq!(wait(&engine, &lib, id)?["done"], 1);
    assert_eq!(output.metadata()?.ino(), inode);
    conn.execute("UPDATE resumable_export_items SET state='pending'", [])?;
    fs::write(&output, b"mine")?;
    rpc(&engine, "export.resume", task.clone())?;
    assert_eq!(wait(&engine, &lib, id)?["conflict"], 1);
    assert_eq!(fs::read(&output)?, b"mine");
    fs::rename(&out, base.join("old"))?;
    fs::create_dir(&out)?;
    assert!(rpc(&engine, "export.resume", task.clone()).is_err());
    assert!(rpc(
        &engine,
        "export.resume",
        json!({"library_id":"elsewhere","export_id":id})
    )
    .is_err());
    assert!(files(&out).is_empty());
    Ok(())
}

#[test]
fn original_directories_ambiguous_or_missing_selection_and_symlink_escape_fail_closed() -> Result<()>
{
    let tmp = tempfile::tempdir()?;
    let base = tmp.path().canonicalize()?;
    let (root, out) = (base.join("photos"), base.join("out"));
    fs::create_dir(&root)?;
    fs::create_dir(&out)?;
    let image = root.join("pic.jpg");
    fs::write(&image, b"real")?;
    let engine = Engine::open(base.join("index.sqlite"))?;
    let lib = library(&engine, &base, &[&root])?;
    let start = |dest: &Path| json!({"library_id":lib,"source_paths":[image],"target_path":dest});
    symlink(&root, base.join("alias"))?;
    assert!(rpc(
        &engine,
        "export.start_resumable",
        start(&base.join("alias"))
    )
    .is_err());
    assert!(rpc(
        &engine,
        "export.start_resumable",
        json!({"library_id":lib,"source_paths":[image,"/other/pic.jpg"],"target_path":out})
    )
    .is_err());
    assert!(rpc(
        &engine,
        "export.start_resumable",
        json!({"library_id":lib,"asset_ids":[],"target_path":out})
    )
    .is_err());
    assert_eq!(
        rpc(&engine, "export.list_resumable", json!({"library_id":lib}))?["items"],
        json!([])
    );
    fs::rename(&image, base.join("outside"))?;
    symlink(base.join("outside"), &image)?;
    let reply = rpc(&engine, "export.start_resumable", start(&out))?;
    assert_eq!(
        wait(&engine, &lib, reply["export_id"].as_str().unwrap())?["changed"],
        1
    );
    assert!(files(&out).is_empty());
    assert_eq!(fs::read(&image)?, b"real");
    Ok(())
}
