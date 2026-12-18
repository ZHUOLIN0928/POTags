//! File-backed recovery and library isolation. Uses only throwaway catalogs and generated media.
use anyhow::{ensure, Result};
use potags_core::{
    db::{Database, SCHEMA_V1},
    job_checkpoints::{load_checkpoint, save_checkpoint},
    models::{AssetsDetailParams, LibraryCreateParams},
    rpc, Engine,
};
use rusqlite::Connection;
use serde_json::{json, Value};
use std::{fs, path::Path, process::Command, time::Duration};
use tempfile::tempdir;
use tokio::{
    io::{AsyncBufReadExt, AsyncWriteExt, BufReader},
    net::UnixStream,
    time::{sleep, timeout},
};

const LEGACY_ASSET: &str = "
    INSERT INTO libraries(library_id, name, is_primary, created_at, updated_at)
      VALUES('a', '旅行', 1, '2026-01-01', '2026-01-01');
    INSERT INTO logical_assets(asset_id, origin_library_id, media_kind, primary_filename,
                               imported_at, rating, is_favorite, updated_at)
      VALUES('photo', 'a', 'photo', 'one.jpg', '2026-01-01', 4, 1, '2026-01-01');";

fn assert_healthy(conn: &Connection) -> Result<()> {
    let status: String = conn.query_row("PRAGMA integrity_check", [], |r| r.get(0))?;
    assert_eq!(status, "ok");
    assert!(!conn.prepare("PRAGMA foreign_key_check")?.exists([])?);
    Ok(())
}

#[test]
fn upgrade_can_resume_after_an_earlier_partial_migration() -> Result<()> {
    let dir = tempdir()?;
    let path = dir.path().join("legacy.sqlite");
    {
        let conn = Connection::open(&path)?;
        conn.execute_batch(SCHEMA_V1)?;
        conn.execute_batch(LEGACY_ASSET)?;
        // Preserve a row in the old analysis table, with only the first extension applied.
        conn.execute_batch(
            "CREATE TABLE analysis_face_identities (
               identity_id TEXT PRIMARY KEY, library_id TEXT NOT NULL, display_name TEXT,
               embedding_json TEXT NOT NULL, sample_count INTEGER NOT NULL,
               user_labeled INTEGER NOT NULL DEFAULT 0, created_at TEXT NOT NULL, updated_at TEXT NOT NULL);
             INSERT INTO analysis_face_identities VALUES
               ('person', 'a', '旅行伙伴', '[1,0]', 1, 1, '2026-01-01', '2026-01-01');
             ALTER TABLE analysis_face_identities ADD COLUMN embedding_blob BLOB;
             UPDATE analysis_face_identities SET embedding_blob = x'0000803F00000000';
             INSERT INTO albums(album_id,origin_library_id,title,album_kind,created_at,updated_at)
               VALUES ('album','a','珍藏','user_manual','2026-01-01','2026-01-01');
             INSERT INTO album_assets(album_id,asset_id,origin_library_id,added_at)
               VALUES ('album','photo','a','2026-01-01');",
        )?;
    }
    for _ in 0..2 {
        let engine = Engine::open(&path)?;
        let item = engine.asset_detail(AssetsDetailParams {
            asset_id: "photo".into(),
        })?;
        assert_eq!(item["asset"]["rating"], 4);
        assert_eq!(item["asset"]["is_favorite"], true);
        let conn = Database::open_readonly(&path)?;
        let saved: bool = conn.query_row(
            "SELECT EXISTS(SELECT 1 FROM analysis_face_identities
              WHERE identity_id='person' AND display_name='旅行伙伴' AND user_labeled=1
                AND embedding_json='[1,0]' AND embedding_blob=x'0000803F00000000'
                AND negative_count=0 AND adaptive_threshold IS NULL AND sub_prototypes_blob IS NULL)",
            [], |r| r.get(0)
        )?;
        assert!(saved);
        let members: i64 = conn.query_row(
            "SELECT count(*) FROM album_assets WHERE album_id='album' AND asset_id='photo'",
            [],
            |r| r.get(0),
        )?;
        assert_eq!(members, 1);
        assert_healthy(&conn)?;
    }
    Ok(())
}

// Exit without dropping the connection or transaction. The parent owns this new directory.
fn interrupted_writer() -> Result<()> {
    fs::File::create_new("wal.sqlite")?;
    let db = Database::open("wal.sqlite")?;
    let conn = db.conn;
    conn.execute_batch("PRAGMA wal_autocheckpoint=0; BEGIN IMMEDIATE;")?;
    conn.execute_batch(LEGACY_ASSET)?;
    conn.execute_batch(
        "INSERT INTO background_jobs(job_id,library_id,job_type,title,status,
                                      processed_items,total_items,created_at,updated_at)
           VALUES('j','a','quick_scan','扫描','running',1,3,'2026-01-01','2026-01-01'),
                 ('p','a','thumbnail_gen','缩略图','paused',0,3,'2026-01-01','2026-01-01');",
    )?;
    save_checkpoint(&conn, "a", "quick_scan", "scanning", r#"{"batch":1}"#, 1, 3)?;
    conn.execute_batch(
        "COMMIT;
         BEGIN IMMEDIATE;
         UPDATE logical_assets SET rating=1;
         UPDATE background_jobs SET processed_items=2 WHERE job_id='j';",
    )?;
    save_checkpoint(&conn, "a", "quick_scan", "scanning", r#"{"batch":2}"#, 2, 3)?;
    std::process::exit(91);
}

#[test]
fn wal_recovers_one_atomic_batch_after_process_exit() -> Result<()> {
    const CHILD: &str = "POTAGS_INTEGRITY_CHILD";
    if std::env::var(CHILD).as_deref() == Ok("wal") {
        return interrupted_writer();
    }
    let dir = tempdir()?;
    let status = Command::new(std::env::current_exe()?)
        .current_dir(dir.path())
        .arg("--exact")
        .arg("wal_recovers_one_atomic_batch_after_process_exit")
        .env(CHILD, "wal")
        .output()?;
    assert_eq!(status.status.code(), Some(91), "{status:?}");
    assert!(fs::metadata(dir.path().join("wal.sqlite-wal"))?.len() > 32);
    let path = dir.path().join("wal.sqlite");
    let engine = Engine::open(&path)?;
    let item = engine.asset_detail(AssetsDetailParams {
        asset_id: "photo".into(),
    })?;
    assert_eq!(item["asset"]["rating"], 4);
    let conn = Database::open_readonly(&path)?;
    let cursor = load_checkpoint(&conn, "a", "quick_scan")?.unwrap();
    assert_eq!(cursor.cursor_json, r#"{"batch":1}"#);
    assert_eq!((cursor.processed_items, cursor.total_items), (1, 3));
    let row = |id| {
        conn.query_row(
            "SELECT status, processed_items FROM background_jobs WHERE job_id=?1",
            [id],
            |r| Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)?)),
        )
    };
    assert_eq!(row("j")?, ("queued".into(), 1));
    assert_eq!(row("p")?, ("paused".into(), 0));
    assert_healthy(&conn)
}

#[test]
fn mcp_read_view_tracks_visibility_across_commits() -> Result<()> {
    let dir = tempdir()?;
    let path = dir.path().join("mcp.sqlite");
    let db = Database::open(&path)?;
    db.conn.execute_batch(LEGACY_ASSET)?;
    let mcp = Engine::open_for_mcp(&path)?;
    let read = || {
        mcp.asset_detail(AssetsDetailParams {
            asset_id: "photo".into(),
        })
    };
    assert_eq!(read()?["asset"]["rating"], 4);
    // Simulate catalog metadata changes, not vault encryption or restoration.
    db.conn
        .execute_batch("UPDATE logical_assets SET vault_state='encrypted_vault'")?;
    assert_eq!(read().unwrap_err().to_string(), "ASSET_NOT_FOUND");
    db.conn
        .execute_batch("UPDATE logical_assets SET vault_state='none', is_deleted=1")?;
    assert_eq!(read().unwrap_err().to_string(), "ASSET_NOT_FOUND");
    db.conn
        .execute_batch("UPDATE logical_assets SET is_deleted=0")?;
    assert_eq!(read()?["asset"]["rating"], 4);
    assert_healthy(&db.conn)
}

struct Library {
    id: String,
    original: std::path::PathBuf,
    bytes: Vec<u8>,
    rating: u8,
}

fn mount(engine: &Engine, dir: &Path, name: &str, rating: u8) -> Result<Library> {
    let root = dir.join(name);
    fs::create_dir(&root)?;
    let original = root.join("same.png");
    image::RgbImage::from_pixel(12, 12, image::Rgb([rating * 30, 55, 78])).save(&original)?;
    let bytes = fs::read(&original)?;
    let result = engine.library_create(LibraryCreateParams {
        name: name.into(),
        db_dir: dir.to_string_lossy().into_owned(),
        initial_root_paths: vec![root.to_string_lossy().into_owned()],
    })?;
    Ok(Library {
        id: result["library_id"].as_str().unwrap().into(),
        original,
        bytes,
        rating,
    })
}

enum Session {
    Direct(Engine),
    Socket(BufReader<UnixStream>),
}

impl Session {
    async fn connect(path: &Path) -> Result<Self> {
        loop {
            match UnixStream::connect(path).await {
                Ok(stream) => return Ok(Self::Socket(BufReader::new(stream))),
                Err(err)
                    if matches!(
                        err.kind(),
                        std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
                    ) =>
                {
                    sleep(Duration::from_millis(10)).await;
                }
                Err(err) => return Err(err.into()),
            }
        }
    }

    async fn call(&mut self, request: String) -> Result<Value> {
        match self {
            Self::Direct(engine) => {
                let engine = engine.clone();
                let response =
                    tokio::task::spawn_blocking(move || rpc::dispatch_line(&engine, &request))
                        .await?;
                Ok(serde_json::to_value(response)?)
            }
            Self::Socket(stream) => {
                stream.get_mut().write_all(request.as_bytes()).await?;
                let mut line = String::new();
                ensure!(stream.read_line(&mut line).await? > 0, "RPC disconnected");
                Ok(serde_json::from_str(&line)?)
            }
        }
    }
}

async fn exercise_client(mut client: Session, library: &Library) -> Result<String> {
    let mut asset_id = String::new();
    // Deliberately overlap request numbers across independent connections.
    for id in 0..18 {
        let (method, params) = match id % 3 {
            0 => ("assets.list", json!({"library_id": library.id})),
            1 => (
                "assets.update",
                json!({"asset_id": asset_id, "rating": library.rating}),
            ),
            _ => ("assets.detail", json!({"asset_id": asset_id})),
        };
        let request = json!({"jsonrpc":"2.0", "id":id, "method":method, "params":params});
        let response = client.call(format!("{request}\n")).await?;
        assert_eq!(response["id"], id);
        ensure!(response.get("error").is_none(), "RPC failed: {response}");
        let reply = &response["result"];
        let asset = if method == "assets.list" {
            assert_eq!(reply["total_count"], 1);
            &reply["items"][0]
        } else {
            &reply["asset"]
        };
        assert_eq!(asset["origin_library_id"], library.id);
        if id == 0 {
            asset_id = asset["asset_id"].as_str().unwrap().to_owned();
        } else {
            assert_eq!(asset["asset_id"], asset_id);
            assert_eq!(asset["rating"], library.rating);
        }
        if method == "assets.detail" {
            let path = reply["files"][0]["abs_path"].as_str().unwrap();
            assert_eq!(Path::new(path).canonicalize()?, library.original);
        }
    }
    Ok(asset_id)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn concurrent_rpc_dispatch_keeps_same_named_photos_separate() -> Result<()> {
    verify_clients(false).await
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires permission to bind Unix-domain sockets"]
async fn concurrent_socket_clients_keep_same_named_photos_separate() -> Result<()> {
    verify_clients(true).await
}

async fn verify_clients(use_socket: bool) -> Result<()> {
    let dir = tempdir()?;
    let base = dir.path().canonicalize()?;
    let path = base.join("index.sqlite");
    let engine = Engine::open(&path)?;
    let a = mount(&engine, &base, "相机甲", 5)?;
    let b = mount(&engine, &base, "相机乙", 2)?;
    let socket = base.join("test.sock");
    let name = socket.to_str().unwrap().to_owned();
    let server = use_socket.then(|| {
        let engine = engine.clone();
        tokio::spawn(async move { rpc::serve_unix(engine, &name).await })
    });
    let calls = async {
        let (ca, cb) = if use_socket {
            tokio::try_join!(Session::connect(&socket), Session::connect(&socket))?
        } else {
            (
                Session::Direct(engine.clone()),
                Session::Direct(engine.clone()),
            )
        };
        tokio::try_join!(exercise_client(ca, &a), exercise_client(cb, &b))
    };
    let result = timeout(Duration::from_secs(10), calls).await;
    if let Some(server) = server {
        server.abort();
        match server.await {
            Err(error) if error.is_cancelled() => (),
            Err(error) => return Err(error.into()),
            Ok(status) => status?,
        }
    }
    let (id_a, id_b) = result??;
    assert_ne!(id_a, id_b);
    let conn = Database::open_readonly(&path)?;
    for (id, lib) in [(id_a, a), (id_b, b)] {
        let rating: u8 = conn.query_row(
            "SELECT rating FROM logical_assets WHERE asset_id=?1 AND origin_library_id=?2",
            [&id, &lib.id],
            |r| r.get(0),
        )?;
        assert_eq!(rating, lib.rating);
        assert_eq!(fs::read(&lib.original)?, lib.bytes);
        assert_eq!(fs::read_dir(lib.original.parent().unwrap())?.count(), 1);
    }
    assert_healthy(&conn)
}
