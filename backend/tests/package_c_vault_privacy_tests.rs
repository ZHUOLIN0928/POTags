use potags_core::{
    models::{
        AlbumsListParams, AssetsDetailParams, AssetsListParams, LibraryCreateParams, SearchFilters,
        SearchQueryParams,
    },
    privacy_guard::{evaluate_privacy_and_documents, persist_privacy_report},
    rpc::{dispatch, Request},
    Engine,
};
use rusqlite::Connection;
use serde_json::json;
use std::{fs, path::Path};
use tempfile::tempdir;

fn rpc_call(engine: &Engine, method: &str, params: serde_json::Value) -> potags_core::rpc::Response {
    dispatch(
        engine,
        Request {
            jsonrpc: Some("2.0".into()),
            id: json!(1),
            method: method.into(),
            params,
        },
    )
}

#[test]
fn vault_end_to_end_encrypt_hide_touch_id_preview_and_lossless_restore() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    let secret_bytes = b"TOP_SECRET_PRIVATE_PHOTO_BYTES_1234567890_EXACT_MATCH";
    let public_bytes = b"PUBLIC_LANDSCAPE_PHOTO_BYTES_STAYS_IN_PLACE";
    let secret_path = media.join("private_shot.jpg");
    let public_path = media.join("public_shot.jpg");
    fs::write(&secret_path, secret_bytes).unwrap();
    fs::write(&public_path, public_bytes).unwrap();

    let db_path = dir.path().join("vault_test.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "保险箱测试库".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let listed = engine
        .assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    let mut by_name = std::collections::HashMap::new();
    for item in listed["items"].as_array().unwrap() {
        by_name.insert(
            item["primary_filename"].as_str().unwrap().to_string(),
            item["asset_id"].as_str().unwrap().to_string(),
        );
    }
    let secret_id = by_name["private_shot.jpg"].clone();

    // 1. 初始状态未配置、锁定
    let st0 = rpc_call(&engine, "vault.status", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(st0["configured"], false);
    assert_eq!(st0["locked"], true);

    // 2. 初始化保险箱（密码 + Touch ID 凭据）
    let setup = rpc_call(
        &engine,
        "vault.setup",
        json!({
            "library_id": lib_id,
            "passphrase": "my-vault-pass-2026",
            "enable_touch_id": true,
            "biometric_secret": "keychain-touchid-wrapped-token-xyz"
        }),
    )
    .result
    .unwrap();
    assert_eq!(setup["configured"], true);
    assert_eq!(setup["locked"], false);

    // 3. 移入私密照片：原路径明文被安全加密移除，普通照片寸步不动
    let moved_in = rpc_call(
        &engine,
        "vault.move_in",
        json!({ "library_id": lib_id, "asset_ids": [secret_id] }),
    )
    .result
    .unwrap();
    assert_eq!(moved_in["moved_in"], 1);
    assert!(!secret_path.exists(), "plaintext original must be removed after verified AEAD encryption");
    assert!(public_path.exists(), "normal photo must stay untouched in place");

    // 加密密文落盘且不含明文片段
    let vault_files_dir = dir.path().join("vault/files");
    let vault_files: Vec<_> = fs::read_dir(&vault_files_dir).unwrap().flatten().collect();
    assert_eq!(vault_files.len(), 1);
    let cipher_bytes = fs::read(vault_files[0].path()).unwrap();
    assert!(cipher_bytes.starts_with(b"POTAGSVAULT1|"));
    assert!(!cipher_bytes.windows(secret_bytes.len()).any(|w| w == secret_bytes));

    // 主照片墙与搜索彻底不可见
    let wall = engine
        .assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(wall["total_count"], 1);
    assert_eq!(wall["items"][0]["primary_filename"], "public_shot.jpg");

    let search = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "private_shot".into(),
            filters: Some(SearchFilters::default()),
            limit: 10,
        })
        .unwrap();
    assert_eq!(search["total_matched"], 0);

    // 4. 上锁后所有保险箱接口与 detail 均强制返回 -32004 VAULT_LOCKED
    let _ = rpc_call(&engine, "vault.lock", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(
        rpc_call(&engine, "vault.list", json!({ "library_id": lib_id })).error.unwrap().code,
        -32004
    );
    assert_eq!(
        rpc_call(&engine, "assets.detail", json!({ "asset_id": secret_id })).error.unwrap().code,
        -32004
    );
    // 错误密码返回 -32005
    assert_eq!(
        rpc_call(
            &engine,
            "vault.unlock",
            json!({ "library_id": lib_id, "passphrase": "wrong-password" })
        )
        .error
        .unwrap()
        .code,
        -32005
    );

    // 5. Touch ID 凭据解锁 -> 可列出、可预览（上锁后自动销毁临时预览文件）
    let unlocked = rpc_call(
        &engine,
        "vault.unlock",
        json!({ "library_id": lib_id, "biometric_secret": "keychain-touchid-wrapped-token-xyz" }),
    )
    .result
    .unwrap();
    assert_eq!(unlocked["locked"], false);

    let vlist = rpc_call(&engine, "vault.list", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(vlist["total_count"], 1);
    assert_eq!(vlist["items"][0]["asset_id"], secret_id);

    let prev = rpc_call(
        &engine,
        "vault.preview",
        json!({ "library_id": lib_id, "asset_id": secret_id }),
    )
    .result
    .unwrap();
    let prev_path = Path::new(prev["preview_path"].as_str().unwrap()).to_path_buf();
    assert_eq!(fs::read(&prev_path).unwrap(), secret_bytes);

    // 上锁应立即清理临时解密预览
    let _ = rpc_call(&engine, "vault.lock", json!({ "library_id": lib_id })).result.unwrap();
    assert!(!prev_path.exists(), "locking vault must wipe decrypted preview immediately");

    // 6. 修改密码并无损移出保险箱 -> 原文件字节完全一致地回到原路径
    let _ = rpc_call(
        &engine,
        "vault.change_passphrase",
        json!({
            "library_id": lib_id,
            "old_passphrase": "my-vault-pass-2026",
            "new_passphrase": "new-vault-pass-2027"
        }),
    )
    .result
    .unwrap();
    assert_eq!(
        rpc_call(
            &engine,
            "vault.unlock",
            json!({ "library_id": lib_id, "passphrase": "my-vault-pass-2026" })
        )
        .error
        .unwrap()
        .code,
        -32005
    );
    let _ = rpc_call(
        &engine,
        "vault.unlock",
        json!({ "library_id": lib_id, "passphrase": "new-vault-pass-2027" })
    )
    .result
    .unwrap();

    let moved_out = rpc_call(
        &engine,
        "vault.move_out",
        json!({ "library_id": lib_id, "asset_ids": [secret_id] }),
    )
    .result
    .unwrap();
    assert_eq!(moved_out["moved_out"], 1);
    assert_eq!(fs::read(&secret_path).unwrap(), secret_bytes, "restored file must be byte-exact");
    assert_eq!(fs::read_dir(&vault_files_dir).unwrap().count(), 0, "vault ciphertext must be cleaned up");

    // 恢复后主照片墙与搜索立即可见
    let wall_after = engine
        .assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    assert_eq!(wall_after["total_count"], 2);
}

#[test]
fn privacy_guard_classifies_documents_receipts_and_sensitive_ids_with_smart_albums() {
    let dir = tempdir().unwrap();
    let media = dir.path().join("media");
    fs::create_dir_all(&media).unwrap();
    fs::write(media.join("id_card.jpg"), b"id-bytes").unwrap();
    fs::write(media.join("invoice.jpg"), b"invoice-bytes").unwrap();
    fs::write(media.join("ticket.jpg"), b"ticket-bytes").unwrap();

    let db_path = dir.path().join("privacy.sqlite");
    let engine = Engine::open(&db_path).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: "票据证件测试".into(),
            db_dir: dir.path().join("db").to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();

    let listed = engine
        .assets_list(AssetsListParams {
            library_id: lib_id.clone(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 10,
        })
        .unwrap();
    let mut ids = std::collections::HashMap::new();
    for item in listed["items"].as_array().unwrap() {
        ids.insert(
            item["primary_filename"].as_str().unwrap().to_string(),
            item["asset_id"].as_str().unwrap().to_string(),
        );
    }

    {
        let mut conn = Connection::open(&db_path).unwrap();
        let tx = conn.transaction().unwrap();
        let now = "2026-12-13T15:20:00Z";
        let r_id = evaluate_privacy_and_documents("居民身份证 公民身份号码 11010519900101123X", &[], None);
        persist_privacy_report(&tx, &ids["id_card.jpg"], &r_id, now).unwrap();

        let r_inv = evaluate_privacy_and_documents("增值税电子普通发票 价税合计 288.00", &[], None);
        persist_privacy_report(&tx, &ids["invoice.jpg"], &r_inv, now).unwrap();

        let r_tkt = evaluate_privacy_and_documents("登机牌 BOARDING PASS 检票口 A08", &[], None);
        persist_privacy_report(&tx, &ids["ticket.jpg"], &r_tkt, now).unwrap();
        tx.commit().unwrap();
    }

    let albums = engine.albums(AlbumsListParams { library_id: lib_id.clone() }).unwrap();
    let count_of = |aid: &str| -> i64 {
        albums["smart_albums"]
            .as_array()
            .unwrap()
            .iter()
            .find(|a| a["album_id"] == aid)
            .unwrap()["asset_count"]
            .as_i64()
            .unwrap()
    };
    assert_eq!(count_of("smart-documents-receipts"), 3);
    assert_eq!(count_of("smart-privacy-review"), 1);

    // 搜「身份证」和「登机牌/车票机票」都可直接命中
    let hit_id = engine
        .search(SearchQueryParams {
            library_id: lib_id.clone(),
            query: "身份证".into(),
            filters: Some(SearchFilters::default()),
            limit: 10,
        })
        .unwrap();
    assert_eq!(hit_id["items"][0]["asset_id"], ids["id_card.jpg"]);

    // 用户标记身份证为「安全/忽略建议」后，待检私密建议归零
    let _ = engine
        .upsert_signal(json!({
            "asset_id": ids["id_card.jpg"],
            "signal_type": "exif_extended",
            "extractor_name": "potags_privacy_guard",
            "extractor_version": "1",
            "payload_json": { "action": "mark_safe" }
        }))
        .unwrap();
    let albums_after = engine.albums(AlbumsListParams { library_id: lib_id.clone() }).unwrap();
    let review_cnt = albums_after["smart_albums"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["album_id"] == "smart-privacy-review")
        .unwrap()["asset_count"]
        .as_i64()
        .unwrap();
    assert_eq!(review_cnt, 0);

    let detail = engine
        .asset_detail(AssetsDetailParams { asset_id: ids["invoice.jpg"].clone() })
        .unwrap();
    let sig = detail["signals"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["extractor_name"] == "potags_privacy_guard")
        .unwrap();
    assert_eq!(sig["payload_json"]["is_document_or_receipt"], true);
}
