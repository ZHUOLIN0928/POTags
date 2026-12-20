//! 视频的分析与进度按逻辑资产计数，不按备份盘上的文件实例计数。
use anyhow::Result;
use rusqlite::{params, Connection};
use std::path::{Path, PathBuf};

pub const CAP_VIDEO_TIMELINE: (&str, &str) = ("video_timeline", "v1");
pub const CAP_VIDEO_SIGLIP2: (&str, &str) = ("video_siglip2", crate::siglip2::SIGLIP2_MODEL_NAME);

// 每个资产最多试四份，避免损坏的多副本视频无界占用解码器。
const MAX_COPIES: usize = 4;

pub(crate) struct PendingVideo {
    asset_id: String,
    paths: Vec<PathBuf>,
}

impl PendingVideo {
    // 不持有读连接。首个成功结果即为该资产在本批唯一的写回结果。
    pub(crate) fn try_copies<T>(
        self,
        mut extract: impl FnMut(&Path) -> Result<T>,
    ) -> (String, Option<T>) {
        let result = self.paths.iter().find_map(|path| match extract(path) {
            Ok(val) => Some(val),
            Err(err) => {
                eprintln!("[video_pending] 提取副本失败 ({}): {err:#}", path.display());
                None
            }
        });
        (self.asset_id, result)
    }
}

const ELIGIBLE: &str = "
    FROM file_instances f
    JOIN watch_roots r ON r.root_id = f.watch_root_id
    JOIN logical_assets a ON a.asset_id = f.asset_id
    WHERE r.library_id = ?1 AND r.is_online = 1 AND f.role = 'primary'
      AND f.hash_state = 'verified' AND a.media_kind = 'video'
      AND a.vault_state = 'none' AND a.is_deleted = 0";

pub(crate) fn select_batch(
    conn: &Connection,
    library_id: &str,
    max: usize,
    use_semantic: bool,
) -> Result<Vec<PendingVideo>> {
    // 与旧查询一样只拼入固定的能力常量；库 ID 等运行时数据仍使用绑定参数。
    let missing = |(cap, version): (&str, &str)| {
        format!(
            "NOT EXISTS (
                 SELECT 1 FROM analysis_capability_state c
                 WHERE c.asset_id = f.asset_id AND c.capability = '{cap}' AND c.model_version = '{version}'
                   AND c.status IN ('done', 'failed')
             )"
        )
    };
    let timeline = missing(CAP_VIDEO_TIMELINE);
    let semantic = if use_semantic {
        format!(" OR {}", missing(CAP_VIDEO_SIGLIP2))
    } else {
        String::new()
    };
    // 只在小窗口内去重，不对整个媒体库 GROUP BY。重复副本异常多时允许本批少取。
    let sql = format!(
        "SELECT f.asset_id {ELIGIBLE}
           AND ({timeline}{semantic})
         ORDER BY f.created_at LIMIT ?2"
    );
    let mut candidates = conn.prepare(&sql)?;
    let limit = max.saturating_mul(MAX_COPIES).min(i64::MAX as usize) as i64;
    let ids = candidates.query_map(params![library_id, limit], |row| row.get::<_, String>(0))?;
    // 副本可能来自稍后加入的另一块盘，不一定在候选窗口内。按 asset_id 索引查找。
    let mut copies = conn.prepare(&format!(
        "SELECT r.abs_path, f.rel_path, f.blake3_hash {ELIGIBLE}
           AND f.asset_id = ?2
         ORDER BY CASE WHEN f.asset_id = 'b3:' || f.blake3_hash THEN 0 ELSE 1 END,
                  f.created_at, f.file_id LIMIT ?3"
    ))?;
    let mut batch = Vec::<PendingVideo>::new();
    for id in ids {
        let asset_id = id?;
        if batch.iter().any(|v| v.asset_id == asset_id) {
            continue;
        }
        let mut paths = Vec::new();
        let mut digest = None;
        for row in copies.query_map(params![library_id, asset_id, MAX_COPIES], |r| {
            let path = PathBuf::from(r.get::<_, String>(0)?).join(r.get::<_, String>(1)?);
            Ok((path, r.get::<_, Option<String>>(2)?))
        })? {
            // 原路径上的文件可能已被替换。旧库仍可处理首选文件，但只有完整
            // BLAKE3 相同的副本才能替代它，不能仅凭相同的逻辑 ID 切换内容。
            let (path, hash) = row?;
            if paths.is_empty() {
                digest = hash.filter(|h| !h.is_empty());
            } else if digest.is_none() || digest != hash {
                continue;
            }
            if !paths.contains(&path) {
                paths.push(path);
            }
        }
        if !paths.is_empty() {
            batch.push(PendingVideo { asset_id, paths });
            if batch.len() == max {
                break;
            }
        }
    }
    Ok(batch)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Database;

    fn database() -> Result<Connection> {
        let conn = Database::open(":memory:")?.conn;
        conn.execute_batch(
            "INSERT INTO libraries(library_id,name,created_at,updated_at)
             VALUES ('l','main','t','t'),('x','other','t','t');
             INSERT INTO watch_roots(root_id,library_id,display_name,abs_path,is_online,created_at)
             VALUES ('a','l','disk1','/one',1,'t'),('b','l','disk2','/two',1,'t'),
                    ('c','l','offline','/offline',0,'t'),('d','x','foreign','/other',1,'t');",
        )?;
        Ok(conn)
    }

    fn copy(conn: &Connection, id: &str, root: &str, file: &str) -> Result<()> {
        conn.execute(
            "INSERT OR IGNORE INTO logical_assets
                (asset_id,origin_library_id,media_kind,primary_filename,imported_at,updated_at)
             VALUES (?1,'l','video',?2,'t','t')",
            params![id, file],
        )?;
        conn.execute(
            "INSERT INTO file_instances
                (file_id,asset_id,watch_root_id,rel_path,role,mime_type,byte_size,mtime_ns,
                 quick_hash,hash_state,created_at,blake3_hash)
             VALUES (?1,?2,?3,?1,'primary','video/mp4',1,1,'q','verified',?1,?2)",
            params![file, id, root],
        )?;
        Ok(())
    }

    #[test]
    fn four_backups_decode_once_and_others_can_share_the_batch() -> Result<()> {
        let conn = database()?;
        for id in ["A", "B", "C", "D"] {
            for n in 1..=4 {
                copy(&conn, id, "a", &format!("{id}{n}"))?;
            }
        }
        assert!(select_batch(&conn, "l", 0, false)?.is_empty());
        let mut visits = Vec::new();
        let mut ids = Vec::new();
        for item in select_batch(&conn, "l", 4, false)? {
            let (id, ok) = item.try_copies(|path| {
                visits.push(path.to_path_buf());
                Ok(())
            });
            assert_eq!(ok, Some(()));
            ids.push(id);
        }
        assert_eq!(ids, ["A", "B", "C", "D"]);
        assert_eq!(
            visits,
            ["A1", "B1", "C1", "D1"].map(|file| Path::new("/one").join(file))
        );
        Ok(())
    }

    #[test]
    fn single_slot_falls_back_outside_window_only_to_eligible_copies() -> Result<()> {
        let conn = database()?;
        copy(&conn, "A", "a", "01")?;
        for n in 2..=5 {
            copy(&conn, "B", "a", &format!("0{n}"))?;
        }
        copy(&conn, "A", "c", "06")?;
        copy(&conn, "A", "d", "07")?;
        copy(&conn, "A", "a", "08")?;
        copy(&conn, "A", "a", "09")?;
        copy(&conn, "A", "b", "10")?;
        copy(&conn, "A", "b", "11")?;
        conn.execute_batch(
            "UPDATE file_instances SET hash_state='pending' WHERE file_id='08';
             UPDATE file_instances SET role='live_video' WHERE file_id='09';",
        )?;
        let mut visits = Vec::new();
        let (id, result) = select_batch(&conn, "l", 1, false)?
            .pop()
            .unwrap()
            .try_copies(|path| {
                visits.push(path.to_path_buf());
                anyhow::ensure!(path == Path::new("/two/10"), "unreadable");
                Ok(42)
            });
        assert_eq!(id, "A");
        assert_eq!(result, Some(42));
        assert_eq!(visits, [Path::new("/one/01"), Path::new("/two/10")]);
        Ok(())
    }

    #[test]
    fn prefer_canonical_content_and_never_substitute_a_different_digest() -> Result<()> {
        let conn = database()?;
        copy(&conn, "b3:original", "a", "01")?;
        copy(&conn, "b3:original", "b", "02")?;
        copy(&conn, "b3:original", "b", "03")?;
        conn.execute_batch(
            "UPDATE file_instances SET blake3_hash = CASE file_id
                WHEN '01' THEN 'replacement' WHEN '02' THEN 'original' END;",
        )?;
        let mut batch = select_batch(&conn, "l", 1, false)?;
        assert_eq!(batch.pop().unwrap().paths, [Path::new("/two/02")]);
        // Missing/mismatched hashes do not starve legacy single-copy assets.
        conn.execute("UPDATE watch_roots SET is_online=0 WHERE root_id='b'", [])?;
        let mut batch = select_batch(&conn, "l", 1, false)?;
        assert_eq!(batch.pop().unwrap().paths, [Path::new("/one/01")]);
        Ok(())
    }

    #[test]
    fn failure_is_bounded_and_existing_capability_filters_still_apply() -> Result<()> {
        let conn = database()?;
        for n in 1..=8 {
            copy(&conn, "A", "a", &n.to_string())?;
        }
        let mut failures = 0;
        let mut batch = select_batch(&conn, "l", 4, true)?;
        assert_eq!(batch.len(), 1);
        let (_, result) = batch.pop().unwrap().try_copies::<()>(|_| {
            failures += 1;
            anyhow::bail!("decode failed")
        });
        assert_eq!(failures, MAX_COPIES);
        assert!(result.is_none());
        conn.execute(
            "INSERT INTO analysis_capability_state VALUES ('A',?1,?2,'failed','t')",
            CAP_VIDEO_TIMELINE,
        )?;
        assert!(select_batch(&conn, "l", 4, false)?.is_empty());
        assert_eq!(select_batch(&conn, "l", 4, true)?.len(), 1);
        conn.execute(
            "INSERT INTO analysis_capability_state VALUES ('A',?1,?2,'done','t')",
            CAP_VIDEO_SIGLIP2,
        )?;
        assert!(select_batch(&conn, "l", 4, true)?.is_empty());
        conn.execute(
            "UPDATE analysis_capability_state SET model_version='old'",
            [],
        )?;
        assert_eq!(select_batch(&conn, "l", 4, false)?.len(), 1);
        conn.execute("UPDATE logical_assets SET is_deleted=1", [])?;
        assert!(select_batch(&conn, "l", 4, true)?.is_empty());
        conn.execute(
            "UPDATE logical_assets SET is_deleted=0,vault_state='encrypted_vault'",
            [],
        )?;
        assert!(select_batch(&conn, "l", 4, true)?.is_empty());
        Ok(())
    }
}
