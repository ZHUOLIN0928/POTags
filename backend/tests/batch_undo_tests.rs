use potags_core::{rpc::dispatch_line, Engine};
use rusqlite::Connection;
use serde_json::{json, Value};
use tempfile::tempdir;

fn call(engine: &Engine, method: &str, params: Value) -> Value {
    let frame = json!({"id":1, "jsonrpc":"2.0", "method":method, "params":params});
    serde_json::to_value(dispatch_line(engine, &frame.to_string())).unwrap()
}

fn setup(conn: &Connection) {
    conn.execute_batch(
        "INSERT INTO libraries (library_id,name,created_at,updated_at)
             VALUES ('lib','A','t','t'), ('other','B','t','t');
         INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,rating,updated_at)
             VALUES ('a','lib','photo','same.jpg','t',2,'t'),('b','lib','photo','same.jpg','t',3,'t'),
                    ('c','lib','photo','c.jpg','t',0,'t'),('d','other','photo','d.jpg','t',1,'t');
         INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,created_at)
             VALUES ('r','lib','Test','/offline',0,'t');
         INSERT INTO file_instances(file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,quick_hash,created_at)
             VALUES ('f1','a','r','west/same.jpg','primary','image/jpeg',5,0,'x','t'),
                    ('f2','b','r','east/same.jpg','primary','image/jpeg',5,0,'y','t');"
    ).unwrap();
}

fn preview(engine: &Engine) -> Value {
    call(
        engine,
        "assets.batch_undo_preview",
        json!({"library_id":"lib"}),
    )["result"]["items"]
        .clone()
}

fn undo(engine: &Engine, batch: &Value) -> Value {
    call(
        engine,
        "assets.batch_undo",
        json!({"library_id":"lib", "batch_id":batch}),
    )
}

fn tag(engine: &Engine, id: &str, action: &str, name: &str) {
    let v = call(
        engine,
        "assets.upsert_signal",
        json!({"asset_id":id, "extractor_name":"user_tags",
        "signal_type":"exif_extended","extractor_version":"1","payload_json":{"action":action, "tags":[name]}}),
    );
    assert!(v["result"].is_object(), "{v}");
}

#[test]
fn rating_undo_survives_restart_and_skips_later_writes_even_if_value_returns() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("library.sqlite");
    let engine = Engine::open(&path).unwrap();
    let db = Connection::open(&path).unwrap();
    setup(&db);
    let edit = call(
        &engine,
        "assets.batch_edit",
        json!({"library_id":"lib","rating":1,"asset_ids":["a","b","c","a"]}),
    );
    assert_eq!(edit["result"]["changes"].as_array().unwrap().len(), 3);
    let batch = &edit["result"]["batch_id"];
    drop(engine);
    let engine = Engine::open(&path).unwrap();
    assert_eq!(preview(&engine)[0]["eligible"], 3);
    assert_eq!(
        preview(&engine)[0]["restore_counts"],
        json!({"0":1,"2":1,"3":1})
    );
    for rating in [5, 1] {
        call(
            &engine,
            "assets.update",
            json!({"asset_id":"b","rating":rating}),
        );
    }
    assert_eq!(preview(&engine)[0]["eligible"], 2);
    // The second write arrives after the preview, before confirmation.
    call(&engine, "assets.update", json!({"asset_id":"c","rating":4}));
    call(
        &engine,
        "assets.update",
        json!({"asset_id":"a","is_favorite":true}),
    );
    assert!(call(
        &engine,
        "assets.batch_undo",
        json!({"library_id":"other","batch_id":batch})
    )["error"]
        .is_object());
    let done = undo(&engine, batch);
    assert_eq!(done["result"]["skipped"], 2, "{done}");
    assert_eq!(done["result"]["changes"][0]["after_value"], 2);
    let ratings: String = db.query_row("SELECT group_concat(rating) FROM (SELECT rating FROM logical_assets ORDER BY asset_id)",[],|r| r.get(0)).unwrap();
    assert_eq!(ratings, "2,1,4,1");
    assert_eq!(preview(&engine), json!([]));
    assert!(undo(&engine, batch)["error"].is_object());
}

#[test]
fn tag_undo_keeps_other_fields_rejections_and_search_in_sync() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("library.sqlite");
    let engine = Engine::open(&path).unwrap();
    let db = Connection::open(&path).unwrap();
    setup(&db);
    tag(&engine, "a", "reject", "trip");
    tag(&engine, "c", "add", "trip");
    let edit = call(
        &engine,
        "assets.batch_edit",
        json!({"library_id":"lib","tag":"trip","asset_ids":["a","b","c"]}),
    );
    assert_eq!(edit["result"]["skipped"], 1, "{edit}");
    assert_eq!(edit["result"]["changes"][0]["before_value"], -1);
    tag(&engine, "a", "add", "friend");
    tag(&engine, "b", "remove", "trip");
    tag(&engine, "b", "add", "trip");
    assert_eq!(preview(&engine)[0]["eligible"], 1);
    assert_eq!(preview(&engine)[0]["restore_counts"], json!({"-1":1}));
    let done = undo(&engine, &edit["result"]["batch_id"]);
    assert_eq!(done["result"]["skipped"], 1);
    let payload:String=db.query_row("SELECT payload_json FROM asset_signals WHERE asset_id='a' AND extractor_name='user_tags'",[],|r|r.get(0)).unwrap();
    assert_eq!(
        serde_json::from_str::<Value>(&payload).unwrap(),
        json!({"tags":["friend"],"rejected_tags":["trip"],"note":""})
    );
    let fts: String = db
        .query_row(
            "SELECT tags_text FROM fts_asset_search WHERE asset_id='a'",
            [],
            |r| r.get(0),
        )
        .unwrap();
    assert!(fts.contains("friend") && !fts.contains("trip"));
    let counts: (i64, i64) = db
        .query_row(
            "SELECT pos_count,neg_count FROM analysis_personal_concepts WHERE tag='trip'",
            [],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .unwrap();
    assert_eq!(counts, (2, 1));
}

#[test]
fn validate_before_commit_and_roll_back_the_whole_reverse_on_error() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("library.sqlite");
    let engine = Engine::open(&path).unwrap();
    let db = Connection::open(&path).unwrap();
    setup(&db);
    for params in [
        json!({"library_id":"lib","asset_ids":["a","d"],"rating":1}),
        json!({"library_id":"lib","asset_ids":["a"],"rating":6}),
        json!({"library_id":"lib","asset_ids":["a"],"tag":"__note__"}),
        json!({"library_id":"lib","asset_ids":["a"],"rating":2,"tag":"new"}),
        json!({"library_id":"lib","paths":["/offline/north/same.jpg"],"rating":2}),
    ] {
        assert!(call(&engine, "assets.batch_edit", params)["error"].is_object());
    }
    assert_eq!(preview(&engine), json!([]));
    let v = call(
        &engine,
        "assets.batch_edit",
        json!({"library_id":"lib","paths":["/offline/west/same.jpg"],"rating":2}),
    );
    assert_eq!(v["result"]["changes"], json!([]));
    assert_eq!(preview(&engine), json!([]));
    let edit = call(
        &engine,
        "assets.batch_edit",
        json!({"library_id":"lib","paths":["/offline/west/same.jpg","/offline/east/same.jpg"],"rating":0}),
    );
    let batch = &edit["result"]["batch_id"];
    assert_eq!(
        edit["result"]["changes"][1]["paths"],
        json!(["/offline/east/same.jpg"])
    );
    db.execute_batch("CREATE TRIGGER fail BEFORE UPDATE OF rating ON logical_assets WHEN OLD.asset_id='b' BEGIN SELECT RAISE(ABORT,'interrupted'); END;").unwrap();
    assert!(undo(&engine, batch)["error"].is_object());
    assert_eq!(preview(&engine)[0]["eligible"], 2);
    db.execute_batch("DROP TRIGGER fail; UPDATE logical_assets SET vault_state='encrypted_vault' WHERE asset_id='b'; BEGIN; PRAGMA defer_foreign_keys=ON;
        UPDATE logical_assets SET asset_id='b3:promoted' WHERE asset_id='a';
        UPDATE file_instances SET asset_id='b3:promoted' WHERE asset_id='a'; COMMIT;").unwrap();
    assert_eq!(preview(&engine)[0]["total"], 1);
    let done = undo(&engine, batch);
    assert_eq!(done["result"]["changes"][0]["asset_id"], "b3:promoted");
}

#[test]
fn three_thousand_ratings_round_trip_without_touching_an_original() {
    let dir = tempdir().unwrap();
    let path = dir.path().join("library.sqlite");
    let engine = Engine::open(&path).unwrap();
    let db = Connection::open(&path).unwrap();
    setup(&db);
    db.execute_batch("WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<3000)
        INSERT INTO logical_assets(asset_id,origin_library_id,media_kind,primary_filename,imported_at,rating,updated_at)
        SELECT 'test-'||i,'lib','photo',i||'.jpg','t',5,'t' FROM n;").unwrap();
    let ids = (1..=3000).map(|i| format!("test-{i}")).collect::<Vec<_>>();
    let edit = call(
        &engine,
        "assets.batch_edit",
        json!({"library_id":"lib","asset_ids":ids,"rating":1}),
    );
    assert_eq!(preview(&engine)[0]["eligible"], 3000);
    let done = undo(&engine, &edit["result"]["batch_id"]);
    assert_eq!(done["result"]["changes"].as_array().unwrap().len(), 3000);
    assert_eq!(
        db.query_row(
            "SELECT COUNT(*) FROM logical_assets WHERE rating=5",
            [],
            |r| r.get::<_, i64>(0)
        )
        .unwrap(),
        3000
    );
}
