use potags_core::{rpc::dispatch_line, Engine};
use rusqlite::{params, Connection};
use serde_json::{json, Value};
use std::fs;

fn call(engine: &Engine, method: &str, params: Value) -> Result<Value, String> {
    let frame = json!({"jsonrpc":"2.0","id":"clock","method":method,"params":params});
    let reply = dispatch_line(engine, &frame.to_string());
    reply.result.ok_or_else(|| reply.error.unwrap().message)
}

// Minimal self-contained little-endian TIFF with two IFDs; no real photos.
fn photo(model: &str, serial: &str, time: &str, offset: &str) -> Vec<u8> {
    let mut bytes = vec![0u8; 92];
    bytes[..8].copy_from_slice(b"II\x2a\x00\x08\x00\x00\x00");
    bytes[8] = 3;
    bytes[50] = 3;
    bytes[34..46].copy_from_slice(&[0x69, 0x87, 4, 0, 1, 0, 0, 0, 50, 0, 0, 0]);
    for (index, tag, field) in [
        (10, 0x010fu16, "Sample"),
        (22, 0x0110, model),
        (52, 0x9003, time),
        (64, 0x9011, offset),
        (76, 0xa431, serial),
    ] {
        assert!(field.len() > 4);
        let position = bytes.len() as u32;
        bytes[index..index + 2].copy_from_slice(&tag.to_le_bytes());
        bytes[index + 2] = 2; // ASCII
        bytes[index + 4] = (field.len() + 1) as u8;
        bytes[index + 8..index + 12].copy_from_slice(&position.to_le_bytes());
        bytes.extend_from_slice(field.as_bytes());
        bytes.push(0);
    }
    bytes
}

fn request() -> Value {
    json!({
        "library_id":"L", "reference":{"asset_id":"A"}, "target":{"asset_id":"B"},
        "before_minutes":0, "after_minutes":3, "utc_offset_minutes":0
    })
}

fn apply_args(req: &Value, preview: &Value) -> Value {
    let ids: Vec<_> = preview["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| &v["asset_id"])
        .collect();
    json!({"request":req, "preview_token":preview["token"], "asset_ids":ids})
}

#[test]
fn real_ingestion_crosses_midnight_and_survives_reopen_without_file_writes() {
    let t = tempfile::tempdir().unwrap();
    let media = t.path().join("shoot");
    let path = t.path().join("clock.sqlite");
    fs::create_dir(&media).unwrap();
    let mut anchors = vec![];
    let mut before = vec![];
    for (name, model, serial, time, offset) in [
        (
            "reference",
            "Phone",
            "phone-1",
            "2026:07:01 01:03:00",
            "+01:00",
        ),
        (
            "target",
            "Photo",
            "camera-1",
            "2026:06:30 23:56:00",
            "+00:00",
        ),
        (
            "second",
            "Photo",
            "camera-1",
            "2026:06:30 23:59:00",
            "+00:00",
        ),
        (
            "other",
            "Photo",
            "camera-2",
            "2026:06:30 23:58:00",
            "+00:00",
        ),
        (
            "later",
            "Photo",
            "camera-1",
            "2026:07:01 00:00:00",
            "+00:00",
        ),
    ] {
        let file = media.join(format!("{name}.tiff"));
        let data = photo(model, serial, time, offset);
        fs::write(&file, &data).unwrap();
        anchors.push(json!({"path":file,"byte_size":data.len()}));
        before.push((file, data));
    }
    let e = Engine::open(&path).unwrap();
    let lib = call(
        &e,
        "library.create",
        json!({"name":"trip","db_dir":t.path(),"initial_root_paths":[media]}),
    )
    .unwrap();
    let lib = &lib["library_id"];
    let mut req = request();
    req["library_id"] = lib.clone();
    req["reference"] = anchors[0].clone();
    req["target"] = anchors[1].clone();
    let p = call(&e, "clock.preview", req.clone()).unwrap();
    assert_eq!(p["offset_ms"], 420_000);
    assert_eq!(p["items"].as_array().unwrap().len(), 2);
    assert_eq!(p["needs_device_confirmation"], false);
    assert_eq!(p["needs_zone_confirmation"], false);
    assert!(!p.to_string().contains("camera-1"));
    assert_eq!(p["items"][0]["corrected_at"], "2026-07-01T00:03:00.000Z");
    assert_eq!(p["items"][1]["corrected_at"], "2026-07-01T00:06:00.000Z");
    let args = apply_args(&req, &p);
    let saved = call(&e, "clock.apply", args.clone()).unwrap();
    assert_eq!(saved["count"], 2);
    assert!(call(&e, "clock.apply", args).is_err());
    drop(e);
    let e = Engine::open(&path).unwrap();
    let listed = call(&e, "assets.list", json!({"library_id":lib,"limit":5})).unwrap();
    assert_eq!(listed["items"][0]["primary_filename"], "second.tiff");
    let history = call(
        &e,
        "clock.history",
        json!({"library_id":lib,"include_projection":true}),
    )
    .unwrap();
    assert_eq!(history["changes"].as_array().unwrap().len(), 2);
    assert_eq!(history["batches"][0]["count"], 2);
    let query = |text: &str| {
        call(
            &e,
            "search.query",
            json!({"library_id":lib,"query":text,"limit":10,
        "filters":{"date_from":"2026-07-01","date_to":"2026-07-01"}}),
        )
        .unwrap()
    };
    assert_eq!(query("")["total_matched"], 4);
    assert_eq!(
        query("target")["items"][0]["primary_filename"],
        "target.tiff"
    );
    let undo = json!({"library_id":lib,"batch_id":saved["batch_id"]});
    assert_eq!(call(&e, "clock.undo", undo.clone()).unwrap()["count"], 2);
    assert!(call(&e, "clock.undo", undo).is_err());
    assert_eq!(query("")["total_matched"], 2);
    assert_eq!(query("target")["total_matched"], 0);
    assert_eq!(call(&e, "clock.preview", req).unwrap()["items"], p["items"]);
    assert_eq!(fs::read_dir(&media).unwrap().count(), 5);
    for (file, bytes) in before {
        assert_eq!(fs::read(file).unwrap(), bytes);
    }
}

fn fixture() -> (tempfile::TempDir, Engine, Connection) {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("db.sqlite");
    let engine = Engine::open(&path).unwrap();
    let c = Connection::open(&path).unwrap();
    c.execute_batch(
        "INSERT INTO libraries(library_id,name,created_at,updated_at)
        VALUES('L','test','t','t'),('X','other','t','t');
        INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,created_at)
        VALUES('D','L','drive','/sample','t')",
    )
    .unwrap();
    for (id, lib, model, stamp, folder) in [
        ("A", "L", "Phone", "2026-11-01T01:00:15-05:00", "phone"),
        ("B", "L", "Camera", "2026-11-01T01:59:45-04:00", "camera"),
        ("C", "L", "Camera", "2026-11-01T01:00:00-05:00", "camera"),
        ("D", "L", "Camera", "2026-11-01T01:00:10-05:00", "other"),
        ("E", "X", "Camera", "2026-11-01T01:00:09-05:00", "camera"),
        ("F", "L", "Camera", "2026-11-01T01:00:05-05:00", "camera"),
        ("G", "L", "Camera", "2026-11-01T01:00:06-05:00", "camera"),
    ] {
        c.execute(
            "INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,
            captured_at,imported_at,camera_make,camera_model,updated_at,is_deleted,vault_state)
            VALUES(?1,?2,'photo',?1,?3,?3,'Sample',?4,'t',?5,?6)",
            params![
                id,
                lib,
                stamp,
                model,
                id == "G",
                if id == "F" { "encrypted_vault" } else { "none" }
            ],
        )
        .unwrap();
        c.execute("INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,
            byte_size,mtime_ns,quick_hash,created_at) VALUES(?1,?1,'D',?2,'primary','image/jpeg',9,0,?1,'t')",
            params![id,format!("{folder}/{id}")]).unwrap();
    }
    (dir, engine, c)
}

#[test]
fn dst_fold_uses_real_elapsed_time_and_unverified_body_needs_consent() {
    let (_dir, e, c) = fixture();
    let p = call(&e, "clock.preview", request()).unwrap();
    assert_eq!(p["offset_ms"], 30_000);
    assert_eq!(p["items"].as_array().unwrap().len(), 2);
    assert_eq!(p["items"][1]["asset_id"], "C");
    assert_eq!(p["needs_device_confirmation"], true);
    let mut args = apply_args(&request(), &p);
    assert!(call(&e, "clock.apply", args.clone()).is_err());
    args["confirm_device"] = json!(true);
    for selection in [
        json!(["B", "D"]),
        json!(["C"]),
        json!(["B", "B"]),
        json!(["B", "E"]),
        json!(["B", "F"]),
    ] {
        args["asset_ids"] = selection;
        assert!(call(&e, "clock.apply", args.clone()).is_err());
    }
    args["asset_ids"] = json!(["B"]);
    assert_eq!(call(&e, "clock.apply", args).unwrap()["count"], 1);
    let current: String = c
        .query_row(
            "SELECT captured_at FROM logical_assets WHERE asset_id='C'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(current, "2026-11-01T01:00:00-05:00");
}

#[test]
fn unzoned_exif_and_stale_preview_fail_closed_then_undo_is_atomic() {
    let (_dir, e, c) = fixture();
    let mut req = request();
    req["utc_offset_minutes"] = json!(-240);
    c.execute(
        "UPDATE logical_assets SET captured_at='2026:11:01 01:59:45' WHERE asset_id='B'",
        [],
    )
    .unwrap();
    let p = call(&e, "clock.preview", req.clone()).unwrap();
    assert_eq!(p["needs_zone_confirmation"], true);
    assert_eq!(p["offset_ms"], 30_000);
    let mut args = apply_args(&req, &p);
    args["confirm_device"] = json!(true);
    assert!(call(&e, "clock.apply", args.clone()).is_err());
    args["confirm_timezone"] = json!(true);
    c.execute(
        "UPDATE logical_assets SET captured_at='2026-11-01T01:00:01-05:00' WHERE asset_id='C'",
        [],
    )
    .unwrap();
    assert!(call(&e, "clock.apply", args.clone()).is_err());
    args["preview_token"] = call(&e, "clock.preview", req.clone()).unwrap()["token"].clone();
    let saved = call(&e, "clock.apply", args).unwrap();
    let undo = json!({"batch_id":saved["batch_id"],"library_id":"L"});
    c.execute(
        "UPDATE logical_assets SET is_deleted=1 WHERE asset_id='C'",
        [],
    )
    .unwrap();
    assert!(call(&e, "clock.undo", undo.clone()).is_err());
    assert_eq!(
        call(&e, "clock.history", json!({"library_id":"L"})).unwrap()["batches"],
        json!([])
    );
    let current: String = c
        .query_row(
            "SELECT captured_at FROM logical_assets WHERE asset_id='B'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(current, "2026-11-01T06:00:15.000Z");
    c.execute(
        "UPDATE logical_assets SET is_deleted=0 WHERE asset_id='C'",
        [],
    )
    .unwrap();
    assert_eq!(call(&e, "clock.undo", undo).unwrap()["count"], 2);
    let restored: String = c
        .query_row(
            "SELECT captured_at FROM logical_assets WHERE asset_id='B'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(restored, "2026:11:01 01:59:45");
}

#[test]
fn rejects_missing_or_ambiguous_inputs() {
    let (_dir, e, c) = fixture();
    for bad in ["C", "E", "F", "G", "B"] {
        let mut req = request();
        req["reference"] = json!({"asset_id":bad});
        assert!(call(&e, "clock.preview", req).is_err());
    }
    let mut req = request();
    req["reference"] = json!({"path":"/sample/phone/A","byte_size":10});
    assert!(call(&e, "clock.preview", req).is_err());
    let mut req = request();
    req["before_minutes"] = json!(-1);
    assert!(call(&e, "clock.preview", req).is_err());
    for invalid in [
        "not-a-date",
        "2026-02-30T12:00:00Z",
        "2026-12-05",
        "2026-11-01T01:00:15-05:00",
    ] {
        c.execute(
            "UPDATE logical_assets SET captured_at=?1 WHERE asset_id='B'",
            [invalid],
        )
        .unwrap();
        assert!(call(&e, "clock.preview", request()).is_err());
    }
    c.execute(
        "UPDATE logical_assets SET camera_model='Unknown', captured_at='2026-11-01T01:59:45-04:00' WHERE asset_id='B'",
        [],
    )
    .unwrap();
    assert!(call(&e, "clock.preview", request()).is_err());
}

#[test]
fn unzoned_reference_and_calibrated_target_stay_together_in_date_queries() {
    let (_dir, e, c) = fixture();
    c.execute(
        "UPDATE logical_assets SET captured_at='2026:11:01 14:00:15' WHERE asset_id='A'",
        [],
    )
    .unwrap();
    let mut req = request();
    req["utc_offset_minutes"] = json!(480);
    let plan = call(&e, "clock.preview", req.clone()).unwrap();
    assert_eq!(plan["offset_ms"], 30_000);
    assert_eq!(plan["reference_at"], "2026-11-01T06:00:15.000Z");
    let mut args = apply_args(&req, &plan);
    args["confirm_device"] = json!(true);
    args["confirm_timezone"] = json!(true);
    call(&e, "clock.apply", args).unwrap();
    let at = "2026-11-01T14:00:15";
    let assets = call(
        &e,
        "search.query",
        json!({"library_id":"L","query":"","limit":5,
        "filters":{"date_from":at,"date_to":at}}),
    )
    .unwrap();
    assert_eq!(assets["total_matched"], 2);
    let raw: String = c
        .query_row(
            "SELECT captured_at FROM logical_assets WHERE asset_id='A'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert_eq!(raw, "2026:11:01 14:00:15");
}
