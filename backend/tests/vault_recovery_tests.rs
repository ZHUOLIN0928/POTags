use potags_core::{
    models::LibraryCreateParams,
    vault_crypto::{
        format_vault_recovery_key, generate_recovery_key, parse_vault_recovery_key,
        recovery_key_fingerprint, unwrap_master_key, unwrap_master_key_with_recovery,
        wrap_master_key, wrap_master_key_with_recovery,
    },
    Engine,
};
use rusqlite::{params, Connection};
use serde_json::json;
use std::fs;
use tempfile::tempdir;

fn setup_test_engine(root: &std::path::Path, name: &str, files: &[(&str, &[u8])]) -> (Engine, std::path::PathBuf, String, Vec<(String, std::path::PathBuf)>) {
    let media = root.join(format!("media_{name}"));
    fs::create_dir_all(&media).unwrap();
    let mut created_files = Vec::new();
    for (fname, bytes) in files {
        let p = media.join(fname);
        fs::write(&p, bytes).unwrap();
        created_files.push(((*fname).to_string(), p));
    }
    let db_path = root.join(format!("{name}.sqlite"));
    let engine = Engine::open(&db_path).unwrap();
    let lib_id = engine
        .library_create(LibraryCreateParams {
            name: name.into(),
            db_dir: root.join(format!("db_{name}")).to_string_lossy().into(),
            initial_root_paths: vec![media.to_string_lossy().into()],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();
    (engine, db_path, lib_id, created_files)
}

fn asset_ids_by_name(engine: &Engine, lib_id: &str) -> std::collections::HashMap<String, String> {
    let listed = engine
        .assets_list(potags_core::models::AssetsListParams {
            library_id: lib_id.into(),
            album_id: None,
            ai_provenance_kind: None,
            online_only: None,
            cursor: None,
            limit: 20,
        })
        .unwrap();
    listed["items"]
        .as_array()
        .unwrap()
        .iter()
        .map(|it| {
            (
                it["primary_filename"].as_str().unwrap().to_string(),
                it["asset_id"].as_str().unwrap().to_string(),
            )
        })
        .collect()
}

#[test]
fn legacy_vault_without_recovery_columns_remains_compatible() {
    let dir = tempdir().unwrap();
    let payload = b"LEGACY_VAULT_SECRET_IMAGE_BYTES_2026";
    let (engine, db_path, lib_id, files) =
        setup_test_engine(dir.path(), "legacy", &[("legacy.jpg", payload)]);
    let ids = asset_ids_by_name(&engine, &lib_id);
    let aid = ids["legacy.jpg"].clone();

    engine
        .vault_setup(json!({
            "library_id": lib_id,
            "passphrase": "legacy-pass-1234",
            "enable_touch_id": false
        }))
        .unwrap();
    engine
        .vault_move_in(json!({ "library_id": lib_id, "asset_ids": [aid] }))
        .unwrap();
    assert!(!files[0].1.exists());

    // Ensure analysis_vault_config has strictly the pre-recovery 12 columns.
    {
        let conn = Connection::open(&db_path).unwrap();
        let mut stmt = conn.prepare("PRAGMA table_info('analysis_vault_config')").unwrap();
        let cols: Vec<String> = stmt
            .query_map([], |r| r.get(1))
            .unwrap()
            .collect::<rusqlite::Result<_>>()
            .unwrap();
        assert_eq!(cols.len(), 12);
        assert!(!cols.iter().any(|c| c.contains("recovery")));
    }

    assert!(!engine.has_recovery_key(&lib_id).unwrap());
    let rec_status = engine.recovery_key_status(&lib_id).unwrap();
    assert!(rec_status.configured);
    assert!(!rec_status.has_recovery_key);
    assert_eq!(rec_status.fingerprint, None);
    assert_eq!(rec_status.updated_at, None);
    assert_eq!(rec_status.key_version, None);

    let vstatus = engine.vault_status(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(vstatus["configured"], true);
    assert_eq!(vstatus["has_recovery_key"], false);
    assert!(vstatus["recovery_key_fingerprint"].is_null());

    // Lock, unlock with original passphrase, and verify decryption works untouched.
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    let (fake_key, _, _) = generate_recovery_key();
    let err = engine
        .recover_passphrase_with_recovery_key(&lib_id, &fake_key, "new-pass-9999")
        .unwrap_err();
    assert_eq!(err.to_string(), "CRYPTO_AUTH_FAILED");

    engine
        .vault_unlock(json!({ "library_id": lib_id, "passphrase": "legacy-pass-1234" }))
        .unwrap();
    let prev = engine
        .vault_preview(json!({ "library_id": lib_id, "asset_id": aid }))
        .unwrap();
    assert_eq!(fs::read(prev["preview_path"].as_str().unwrap()).unwrap(), payload);

    // Lazily migrate when generating the first recovery key; old passphrase remains valid.
    let issued = engine.generate_recovery_key(&lib_id).unwrap();
    assert_eq!(issued.key_version, 1);
    assert!(!issued.rotated);
    assert!(engine.has_recovery_key(&lib_id).unwrap());
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    engine
        .vault_unlock(json!({ "library_id": lib_id, "passphrase": "legacy-pass-1234" }))
        .unwrap();
    engine
        .vault_move_out(json!({ "library_id": lib_id, "asset_ids": [aid] }))
        .unwrap();
    assert_eq!(fs::read(&files[0].1).unwrap(), payload);
}

#[test]
fn end_to_end_move_in_generate_lock_forget_recover_and_restore() {
    let dir = tempdir().unwrap();
    let small_payload = b"SMALL_V1_VAULT_FILE_BYTES_EXACT_ROUNDTRIP";
    let large_payload: Vec<u8> = (0..(4 * 1024 * 1024 + 4096))
        .map(|i| ((i * 31) % 251) as u8)
        .collect();
    let (engine, db_path, lib_id, files) = setup_test_engine(
        dir.path(),
        "e2e",
        &[("small.jpg", small_payload), ("large.mov", &large_payload)],
    );
    let ids = asset_ids_by_name(&engine, &lib_id);
    let small_id = ids["small.jpg"].clone();
    let large_id = ids["large.mov"].clone();

    engine
        .vault_setup(json!({
            "library_id": lib_id,
            "passphrase": "old-pass-1234",
            "enable_touch_id": false
        }))
        .unwrap();
    engine
        .vault_move_in(json!({ "library_id": lib_id, "asset_ids": [small_id, large_id] }))
        .unwrap();
    assert!(!files[0].1.exists());
    assert!(!files[1].1.exists());

    // Snapshot ciphertext blobs to prove recovery never re-encrypts vault media files.
    let vault_files_dir = dir.path().join("vault/files");
    let mut before_cipher_hashes: Vec<(String, String)> = fs::read_dir(&vault_files_dir)
        .unwrap()
        .map(|e| {
            let p = e.unwrap().path();
            let h = blake3::hash(&fs::read(&p).unwrap()).to_hex().to_string();
            (p.file_name().unwrap().to_string_lossy().into_owned(), h)
        })
        .collect();
    before_cipher_hashes.sort();
    assert_eq!(before_cipher_hashes.len(), 2);

    let issued = engine.generate_recovery_key(&lib_id).unwrap();
    assert!(issued.recovery_key.starts_with("POTAGS-VLT-"));
    assert_eq!(issued.recovery_key.split('-').count(), 19); // POTAGS + VLT + 16 data + 1 chk
    assert_eq!(issued.key_version, 1);
    assert!(!issued.rotated);
    let dbg = format!("{issued:?}");
    assert!(dbg.contains("[REDACTED]"));
    assert!(!dbg.contains(&issued.recovery_key));

    // Plaintext recovery key must never be stored in SQLite, and recovery salt must be isolated.
    let compact_hex: String = issued
        .recovery_key
        .strip_prefix("POTAGS-VLT-")
        .unwrap()
        .replace('-', "");
    {
        let conn = Connection::open(&db_path).unwrap();
        let (pass_salt, rec_salt, rec_fp, rec_ver, rec_blob): (String, String, String, i64, Vec<u8>) = conn
            .query_row(
                "SELECT salt_hex, recovery_salt_hex, recovery_key_fingerprint,
                        recovery_key_version, wrapped_key_recovery
                 FROM analysis_vault_config WHERE library_id = ?1",
                [&lib_id],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
            )
            .unwrap();
        assert_ne!(pass_salt, rec_salt);
        assert_eq!(rec_salt.len(), 64);
        assert_eq!(rec_fp, issued.fingerprint);
        assert_eq!(rec_ver, 1);
        assert_eq!(rec_blob.len(), 72);
        let db_bytes = fs::read(&db_path).unwrap();
        assert!(!db_bytes.windows(issued.recovery_key.len()).any(|w| w == issued.recovery_key.as_bytes()));
        assert!(!db_bytes.windows(compact_hex.len()).any(|w| w == compact_hex.as_bytes()));
    }

    let st = engine.vault_status(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(st["has_recovery_key"], true);
    assert_eq!(st["recovery_key_fingerprint"], issued.fingerprint);
    assert_eq!(st["recovery_key_version"], 1);
    assert_eq!(st["recovery_key_updated_at"], issued.updated_at);

    // Lock, forget old passphrase, and recover using messy normalized input.
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    let messy_key = format!(
        "  \n\t{} \r\n",
        issued.recovery_key.to_lowercase().replace('-', " -- ")
    );
    let rec = engine
        .recover_passphrase_with_recovery_key(&lib_id, &messy_key, "new-pass-5678")
        .unwrap();
    assert!(rec.recovered);
    assert!(!rec.locked);
    assert_eq!(rec.key_version, 1);

    // Vault must already be unlocked and both v1/v2 encrypted files readable.
    let vlist = engine.vault_list(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(vlist["total_count"], 2);
    let prev_small = engine
        .vault_preview(json!({ "library_id": lib_id, "asset_id": small_id }))
        .unwrap();
    let prev_large = engine
        .vault_preview(json!({ "library_id": lib_id, "asset_id": large_id }))
        .unwrap();
    assert_eq!(fs::read(prev_small["preview_path"].as_str().unwrap()).unwrap(), small_payload);
    assert_eq!(fs::read(prev_large["preview_path"].as_str().unwrap()).unwrap(), large_payload);

    // Verify encrypted media files were never re-encrypted.
    let mut after_cipher_hashes: Vec<(String, String)> = fs::read_dir(&vault_files_dir)
        .unwrap()
        .map(|e| {
            let p = e.unwrap().path();
            let h = blake3::hash(&fs::read(&p).unwrap()).to_hex().to_string();
            (p.file_name().unwrap().to_string_lossy().into_owned(), h)
        })
        .collect();
    after_cipher_hashes.sort();
    assert_eq!(after_cipher_hashes, before_cipher_hashes);

    // Old passphrase must fail; new passphrase must unlock and move out byte-for-byte.
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(
        engine
            .vault_unlock(json!({ "library_id": lib_id, "passphrase": "old-pass-1234" }))
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );
    engine
        .vault_unlock(json!({ "library_id": lib_id, "passphrase": "new-pass-5678" }))
        .unwrap();
    engine
        .vault_move_out(json!({ "library_id": lib_id, "asset_ids": [small_id, large_id] }))
        .unwrap();
    assert_eq!(fs::read(&files[0].1).unwrap(), small_payload);
    assert_eq!(fs::read(&files[1].1).unwrap(), large_payload);

    // Normal passphrase change preserves recovery key usability.
    engine
        .vault_change_passphrase(json!({
            "library_id": lib_id,
            "old_passphrase": "new-pass-5678",
            "new_passphrase": "newer-pass-9012"
        }))
        .unwrap();
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    let rec2 = engine
        .recover_passphrase_with_recovery_key(&lib_id, &issued.recovery_key.replace('-', ""), "final-pass-3456")
        .unwrap();
    assert!(rec2.recovered);
}

#[test]
fn locked_vault_blocks_generation_and_rotation_invalidates_old_key() {
    let dir = tempdir().unwrap();
    let (engine, _db_path, lib_id, _files) = setup_test_engine(dir.path(), "rotate", &[]);

    assert_eq!(engine.generate_recovery_key(&lib_id).unwrap_err().to_string(), "VAULT_LOCKED");
    assert_eq!(engine.rotate_recovery_key(&lib_id).unwrap_err().to_string(), "VAULT_LOCKED");

    engine
        .vault_setup(json!({
            "library_id": lib_id,
            "passphrase": "init-pass-1234",
            "enable_touch_id": false
        }))
        .unwrap();
    let k1 = engine.generate_recovery_key(&lib_id).unwrap();
    assert_eq!(k1.key_version, 1);
    assert!(!k1.rotated);

    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(engine.generate_recovery_key(&lib_id).unwrap_err().to_string(), "VAULT_LOCKED");
    assert_eq!(engine.rotate_recovery_key(&lib_id).unwrap_err().to_string(), "VAULT_LOCKED");

    engine
        .vault_unlock(json!({ "library_id": lib_id, "passphrase": "init-pass-1234" }))
        .unwrap();
    let k2 = engine.rotate_recovery_key(&lib_id).unwrap();
    assert_eq!(k2.key_version, 2);
    assert!(k2.rotated);
    assert_ne!(k1.recovery_key, k2.recovery_key);
    assert_ne!(k1.fingerprint, k2.fingerprint);

    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(
        engine
            .recover_passphrase_with_recovery_key(&lib_id, &k1.recovery_key, "hijack-pass")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );
    let ok = engine
        .recover_passphrase_with_recovery_key(&lib_id, &k2.recovery_key, "after-rotate-pass")
        .unwrap();
    assert!(ok.recovered);
    assert_eq!(ok.key_version, 2);

    // Calling generate_recovery_key when already unlocked & active bumps version and invalidates k2.
    let k3 = engine.generate_recovery_key(&lib_id).unwrap();
    assert_eq!(k3.key_version, 3);
    assert!(k3.rotated);
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    assert_eq!(
        engine
            .recover_passphrase_with_recovery_key(&lib_id, &k2.recovery_key, "stale-k2-pass")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );
    assert!(
        engine
            .recover_passphrase_with_recovery_key(&lib_id, &k3.recovery_key, "after-k3-pass")
            .unwrap()
            .recovered
    );
}

#[test]
fn rejects_wrong_key_tampered_ciphertext_aad_mismatch_and_invalid_inputs() {
    // 1. Primitive format, normalization, checksum, and domain-separation tests.
    let (fmt, raw, fp) = generate_recovery_key();
    assert_eq!(format_vault_recovery_key(&raw), fmt);
    assert_eq!(recovery_key_fingerprint(&raw), fp);
    assert_eq!(*parse_vault_recovery_key(&format!("  {}  ", fmt.to_lowercase())).unwrap(), *raw);
    assert_eq!(*parse_vault_recovery_key(&fmt.replace('-', "")).unwrap(), *raw);

    // Reject export-archive recovery prefix, invalid chars, wrong length, and flipped checksum/digit.
    let export_prefix_key = fmt.replacen("POTAGS-VLT-", "POTAGS-REC-", 1);
    assert!(parse_vault_recovery_key(&export_prefix_key).is_err());
    assert!(parse_vault_recovery_key(&fmt[..fmt.len() - 4]).is_err());
    assert!(parse_vault_recovery_key(&fmt.replace('A', "_")).is_err());
    let mut flipped = fmt.clone();
    let last_ch = flipped.pop().unwrap();
    flipped.push(if last_ch == '0' { '1' } else { '0' });
    assert!(parse_vault_recovery_key(&flipped).is_err());

    let master_dek = [77u8; 32];
    let (_, wrong_raw, _) = generate_recovery_key();
    let wrapped = wrap_master_key_with_recovery(&master_dek, &raw, "lib-alpha", 1).unwrap();
    let unwrapped = unwrap_master_key_with_recovery(
        &wrapped.blob, &raw, &wrapped.salt_hex, "lib-alpha", 1,
        wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
    )
    .unwrap();
    assert_eq!(*unwrapped, master_dek);

    assert!(unwrap_master_key_with_recovery(
        &wrapped.blob, &wrong_raw, &wrapped.salt_hex, "lib-alpha", 1,
        wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
    ).is_err());
    // Cross-library and version-rollback AAD checks.
    assert!(unwrap_master_key_with_recovery(
        &wrapped.blob, &raw, &wrapped.salt_hex, "lib-beta", 1,
        wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
    ).is_err());
    assert!(unwrap_master_key_with_recovery(
        &wrapped.blob, &raw, &wrapped.salt_hex, "lib-alpha", 2,
        wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
    ).is_err());
    let fake_salt = hex::encode([9u8; 32]);
    assert!(unwrap_master_key_with_recovery(
        &wrapped.blob, &raw, &fake_salt, "lib-alpha", 1,
        wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
    ).is_err());
    // Cross-domain wrap confusion checks.
    let (pass_salt, pass_blob) = wrap_master_key(&master_dek, &fmt).unwrap();
    assert!(unwrap_master_key(&wrapped.blob, &fmt, &wrapped.salt_hex, wrapped.m_cost, wrapped.t_cost, wrapped.p_cost).is_err());
    assert!(unwrap_master_key_with_recovery(
        &pass_blob, &raw, &pass_salt, "lib-alpha", 1,
        wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
    ).is_err());
    // Single-bit flips across nonce, ciphertext, and tag.
    for pos in [0usize, 24, 50, wrapped.blob.len() - 1] {
        let mut tampered = wrapped.blob.clone();
        tampered[pos] ^= 0x01;
        assert!(unwrap_master_key_with_recovery(
            &tampered, &raw, &wrapped.salt_hex, "lib-alpha", 1,
            wrapped.m_cost, wrapped.t_cost, wrapped.p_cost,
        ).is_err());
    }
    // Out-of-bounds KDF cost rejection (DoS protection).
    assert!(unwrap_master_key_with_recovery(
        &wrapped.blob, &raw, &wrapped.salt_hex, "lib-alpha", 1,
        999_999_999, wrapped.t_cost, wrapped.p_cost,
    ).is_err());

    // 2. Database-level tamper tests across two vaults in the same DB.
    let dir = tempdir().unwrap();
    let (engine_a, db_path, lib_a, _) = setup_test_engine(dir.path(), "tamper", &[]);
    let lib_b = engine_a
        .library_create(LibraryCreateParams {
            name: "other".into(),
            db_dir: dir.path().join("db_other").to_string_lossy().into(),
            initial_root_paths: vec![],
        })
        .unwrap()["library_id"]
        .as_str()
        .unwrap()
        .to_string();
    engine_a.vault_setup(json!({ "library_id": lib_a, "passphrase": "pass-a-1234" })).unwrap();
    engine_a.vault_setup(json!({ "library_id": lib_b, "passphrase": "pass-b-1234" })).unwrap();
    let key_a = engine_a.generate_recovery_key(&lib_a).unwrap();
    let _key_b = engine_a.generate_recovery_key(&lib_b).unwrap();
    engine_a.vault_lock(json!({ "library_id": lib_a })).unwrap();
    engine_a.vault_lock(json!({ "library_id": lib_b })).unwrap();

    // Short passphrase rejected with INVALID_PARAMS.
    assert_eq!(
        engine_a
            .recover_passphrase_with_recovery_key(&lib_a, &key_a.recovery_key, "123")
            .unwrap_err()
            .to_string(),
        "INVALID_PARAMS"
    );

    // Transplant lib_a recovery blob into lib_b: must fail AAD check.
    let orig_row: (String, Vec<u8>, i64, i64, i64, i64) = {
        let conn = Connection::open(&db_path).unwrap();
        let row = conn
            .query_row(
                "SELECT recovery_salt_hex, wrapped_key_recovery, recovery_key_version,
                        recovery_m_cost, recovery_t_cost, recovery_p_cost
                 FROM analysis_vault_config WHERE library_id = ?1",
                [&lib_a],
                |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?, r.get(5)?)),
            )
            .unwrap();
        conn.execute(
            "UPDATE analysis_vault_config
             SET recovery_salt_hex = ?1, wrapped_key_recovery = ?2, recovery_key_version = ?3,
                 recovery_m_cost = ?4, recovery_t_cost = ?5, recovery_p_cost = ?6
             WHERE library_id = ?7",
            params![row.0, row.1, row.2, row.3, row.4, row.5, lib_b],
        )
        .unwrap();
        row
    };
    assert_eq!(
        engine_a
            .recover_passphrase_with_recovery_key(&lib_b, &key_a.recovery_key, "steal-pass")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );

    // Tamper version on lib_a: must fail AAD check.
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE analysis_vault_config SET recovery_key_version = 2 WHERE library_id = ?1",
            [&lib_a],
        )
        .unwrap();
    }
    assert_eq!(
        engine_a
            .recover_passphrase_with_recovery_key(&lib_a, &key_a.recovery_key, "ver-tamper-pass")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );

    // Restore version, flip 1 byte in wrapped_key_recovery blob: must fail AEAD auth.
    {
        let mut bad_blob = orig_row.1.clone();
        let last = bad_blob.len() - 1;
        bad_blob[last] ^= 0x80;
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE analysis_vault_config SET recovery_key_version = 1, wrapped_key_recovery = ?1 WHERE library_id = ?2",
            params![bad_blob, lib_a],
        )
        .unwrap();
    }
    assert_eq!(
        engine_a
            .recover_passphrase_with_recovery_key(&lib_a, &key_a.recovery_key, "blob-tamper-pass")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );

    // Tamper recovery_m_cost to extreme value: rejected cleanly before Argon2 allocation.
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE analysis_vault_config SET wrapped_key_recovery = ?1, recovery_m_cost = 999999999 WHERE library_id = ?2",
            params![orig_row.1, lib_a],
        )
        .unwrap();
    }
    assert_eq!(
        engine_a
            .recover_passphrase_with_recovery_key(&lib_a, &key_a.recovery_key, "dos-cost-pass")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );

    // Restore valid row, trigger backoff via 5 failed attempts; valid key must still be blocked during wait window.
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE analysis_vault_config SET recovery_m_cost = ?1 WHERE library_id = ?2",
            params![orig_row.3, lib_a],
        )
        .unwrap();
    }
    for _ in 0..3 {
        assert_eq!(
            engine_a
                .recover_passphrase_with_recovery_key(&lib_a, "POTAGS-VLT-BAD", "nope-pass")
                .unwrap_err()
                .to_string(),
            "CRYPTO_AUTH_FAILED"
        );
    }
    assert_eq!(
        engine_a
            .recover_passphrase_with_recovery_key(&lib_a, &key_a.recovery_key, "blocked-by-backoff")
            .unwrap_err()
            .to_string(),
        "CRYPTO_AUTH_FAILED"
    );
}

#[test]
fn rpc_vault_recovery_validates_params_and_enforces_lock_state() {
    use potags_core::rpc::{dispatch, Request};

    let dir = tempdir().unwrap();
    let (engine, _db_path, lib_id, _files) = setup_test_engine(dir.path(), "rpc_err", &[]);
    let call = |method: &str, params: serde_json::Value| {
        dispatch(
            &engine,
            Request {
                jsonrpc: Some("2.0".into()),
                id: json!(1),
                method: method.into(),
                params,
            },
        )
    };

    assert_eq!(call("vault.generate_recovery_key", json!({})).error.unwrap().code, -32602);
    assert_eq!(call("vault.rotate_recovery_key", json!({ "library_id": "   " })).error.unwrap().code, -32602);
    assert_eq!(
        call("vault.recover_passphrase", json!({ "library_id": lib_id, "recovery_key": "" }))
            .error
            .unwrap()
            .code,
        -32602
    );
    assert_eq!(
        call("vault.generate_recovery_key", json!({ "library_id": lib_id }))
            .error
            .unwrap()
            .code,
        -32004
    );
    assert_eq!(
        call("vault.rotate_recovery_key", json!({ "library_id": lib_id }))
            .error
            .unwrap()
            .code,
        -32004
    );
    assert_eq!(
        call(
            "vault.recover_passphrase",
            json!({ "library_id": lib_id, "recovery_key": "POTAGS-VLT-FAKE", "new_passphrase": "new-pass-1234" })
        )
        .error
        .unwrap()
        .code,
        -32005
    );
    let (valid_key, _, _) = generate_recovery_key();
    assert_eq!(
        call(
            "vault.recover_passphrase",
            json!({ "library_id": lib_id, "recovery_key": valid_key, "new_passphrase": "new-pass-1234" })
        )
        .error
        .unwrap()
        .code,
        -32004
    );
}

#[test]
fn rpc_vault_recovery_full_generate_rotate_lock_recover_flow() {
    use potags_core::rpc::{dispatch, Request};

    let dir = tempdir().unwrap();
    let (engine, _db_path, lib_id, _files) = setup_test_engine(dir.path(), "rpc_flow", &[]);
    let call = |method: &str, params: serde_json::Value| {
        dispatch(
            &engine,
            Request {
                jsonrpc: Some("2.0".into()),
                id: json!(2),
                method: method.into(),
                params,
            },
        )
    };

    let setup = call(
        "vault.setup",
        json!({ "library_id": lib_id, "passphrase": "init-pass-1234", "enable_touch_id": false }),
    );
    assert!(setup.error.is_none());

    let st0 = call("vault.status", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(st0["has_recovery_key"], false);
    assert!(st0["recovery_key_fingerprint"].is_null());

    let gen1 = call("vault.generate_recovery_key", json!({ "library_id": lib_id }))
        .result
        .unwrap();
    let k1 = gen1["recovery_key"].as_str().unwrap().to_string();
    assert!(k1.starts_with("POTAGS-VLT-"));
    assert_eq!(gen1["key_version"], 1);
    assert_eq!(gen1["rotated"], false);

    let rot2 = call("vault.rotate_recovery_key", json!({ "library_id": lib_id }))
        .result
        .unwrap();
    let k2 = rot2["recovery_key"].as_str().unwrap().to_string();
    assert_eq!(rot2["key_version"], 2);
    assert_eq!(rot2["rotated"], true);
    assert_ne!(k1, k2);

    let st1 = call("vault.status", json!({ "library_id": lib_id })).result.unwrap();
    assert_eq!(st1["has_recovery_key"], true);
    assert_eq!(st1["recovery_key_fingerprint"], rot2["fingerprint"]);
    assert_eq!(st1["recovery_key_version"], 2);
    assert_eq!(st1["recovery_key_updated_at"], rot2["updated_at"]);

    assert!(call("vault.lock", json!({ "library_id": lib_id })).error.is_none());
    assert_eq!(
        call(
            "vault.recover_passphrase",
            json!({ "library_id": lib_id, "recovery_key": k1, "new_passphrase": "hijack-pass-9999" })
        )
        .error
        .unwrap()
        .code,
        -32005
    );

    let rec = call(
        "vault.recover_passphrase",
        json!({ "library_id": lib_id, "recovery_key": k2, "new_passphrase": "reset-pass-5678" }),
    )
    .result
    .unwrap();
    assert_eq!(rec["recovered"], true);
    assert_eq!(rec["locked"], false);
    assert_eq!(rec["key_version"], 2);

    assert!(call("vault.lock", json!({ "library_id": lib_id })).error.is_none());
    assert_eq!(
        call("vault.unlock", json!({ "library_id": lib_id, "passphrase": "init-pass-1234" }))
            .error
            .unwrap()
            .code,
        -32005
    );
    assert!(call("vault.unlock", json!({ "library_id": lib_id, "passphrase": "reset-pass-5678" })).error.is_none());
}

#[test]
fn vault_change_passphrase_backoff_kdf_upgrade_and_bio_preservation() {
    use potags_core::vault_crypto::wrap_master_key_with_costs;
    let dir = tempdir().unwrap();
    let (engine, db_path, lib_id, _) = setup_test_engine(dir.path(), "chpass", &[]);
    engine
        .vault_setup(json!({ "library_id": lib_id, "passphrase": "old-pass-1234", "enable_touch_id": false }))
        .unwrap();

    // 1. 无 bio 时：先写入旧弱 KDF 参数，改密后应升级为当前默认 Argon2id 参数 (19456, 2, 1)
    let master = [23u8; 32];
    let (weak_salt, weak_wrap) = wrap_master_key_with_costs(&master, "old-pass-1234", 64, 1, 1).unwrap();
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE analysis_vault_config SET m_cost = 64, t_cost = 1, p_cost = 1, salt_hex = ?1, wrapped_key_pass = ?2 WHERE library_id = ?3",
            params![weak_salt, weak_wrap, lib_id],
        )
        .unwrap();
    }
    engine
        .vault_change_passphrase(json!({
            "library_id": lib_id, "old_passphrase": "old-pass-1234", "new_passphrase": "new-pass-5678"
        }))
        .unwrap();
    {
        let conn = Connection::open(&db_path).unwrap();
        let (m, t, p): (u32, u32, u32) = conn
            .query_row("SELECT m_cost, t_cost, p_cost FROM analysis_vault_config WHERE library_id = ?1", [&lib_id], |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?)))
            .unwrap();
        assert_eq!((m, t, p), (19_456, 2, 1));
    }

    // 2. 有 bio 时：改密必须保留与 wrapped_key_bio 一致的 KDF 参数，防止生物识别解锁失效
    let (bio_salt, bio_wrap) = wrap_master_key_with_costs(&master, "bio-secret-xyz", 64, 1, 1).unwrap();
    let (pass_salt, pass_wrap) = wrap_master_key_with_costs(&master, "new-pass-5678", 64, 1, 1).unwrap();
    {
        let conn = Connection::open(&db_path).unwrap();
        conn.execute(
            "UPDATE analysis_vault_config
             SET m_cost = 64, t_cost = 1, p_cost = 1, salt_hex = ?1, wrapped_key_pass = ?2,
                 touch_id_enabled = 1, bio_salt_hex = ?3, wrapped_key_bio = ?4
             WHERE library_id = ?5",
            params![pass_salt, pass_wrap, bio_salt, bio_wrap, lib_id],
        )
        .unwrap();
    }
    engine
        .vault_change_passphrase(json!({
            "library_id": lib_id, "old_passphrase": "new-pass-5678", "new_passphrase": "bio-safe-9012"
        }))
        .unwrap();
    engine.vault_lock(json!({ "library_id": lib_id })).unwrap();
    assert!(engine.vault_unlock(json!({ "library_id": lib_id, "biometric_secret": "bio-secret-xyz" })).is_ok());

    // 3. 连续 5 次输错旧密码后触发退避，退避窗口内即便传入正确旧密码也必须拒绝
    for _ in 0..5 {
        let err = engine
            .vault_change_passphrase(json!({
                "library_id": lib_id, "old_passphrase": "wrong-old-pass", "new_passphrase": "blocked-pass"
            }))
            .unwrap_err();
        assert_eq!(err.to_string(), "CRYPTO_AUTH_FAILED");
    }
    let blocked = engine
        .vault_change_passphrase(json!({
            "library_id": lib_id, "old_passphrase": "bio-safe-9012", "new_passphrase": "blocked-pass-2"
        }))
        .unwrap_err();
    assert_eq!(blocked.to_string(), "CRYPTO_AUTH_FAILED");
}

#[test]
fn vault_rejects_symlinks_and_preserves_watch_root_permissions_on_restore() {
    #[cfg(unix)]
    {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let dir = tempdir().unwrap();
        let payload = b"VAULT_PERM_AND_SYMLINK_CHECK";
        let (engine, _db_path, lib_id, files) =
            setup_test_engine(dir.path(), "perms", &[("normal.jpg", payload)]);
        let media_dir = files[0].1.parent().unwrap();
        fs::set_permissions(media_dir, fs::Permissions::from_mode(0o755)).unwrap();

        let ids = asset_ids_by_name(&engine, &lib_id);
        let aid = ids["normal.jpg"].clone();
        engine
            .vault_setup(json!({ "library_id": lib_id, "passphrase": "perm-pass-1234", "enable_touch_id": false }))
            .unwrap();
        engine.vault_move_in(json!({ "library_id": lib_id, "asset_ids": [aid] })).unwrap();
        engine.vault_move_out(json!({ "library_id": lib_id, "asset_ids": [aid] })).unwrap();
        let mode_after = fs::metadata(media_dir).unwrap().permissions().mode() & 0o777;
        assert_eq!(mode_after, 0o755, "vault_move_out must not chmod 0o700 watch-root");

        // Replace original file with symlink to external target: move_in must reject it
        let outside = dir.path().join("outside_secret.txt");
        fs::write(&outside, b"DO_NOT_VAULT").unwrap();
        fs::remove_file(&files[0].1).unwrap();
        symlink(&outside, &files[0].1).unwrap();
        let err = engine
            .vault_move_in(json!({ "library_id": lib_id, "asset_ids": [aid] }))
            .unwrap_err();
        assert_eq!(err.to_string(), "INVALID_PARAMS");
        assert!(outside.is_file());
    }
}
