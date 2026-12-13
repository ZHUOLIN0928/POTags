//! Build a bounded, read-only proposal from indexed photos only. Rebuild it
//! under a transaction on apply; never trust a client-provided delta or count.
use crate::library_tools::asset_id_for_path;
use crate::query_ops::resolve_alias;
use anyhow::{anyhow, ensure, Result};
use chrono::{DateTime, FixedOffset, NaiveDateTime, SecondsFormat, TimeDelta, TimeZone, Utc};
use rusqlite::{params, Connection, OptionalExtension, Row};
use serde::{Deserialize, Serialize};

#[derive(Deserialize, Serialize)]
#[serde(untagged, deny_unknown_fields)]
pub(crate) enum Anchor {
    Catalog { asset_id: String },
    Local { path: String, byte_size: i64 },
}

#[derive(Deserialize, Serialize)]
pub(crate) struct Request {
    pub library_id: String,
    reference: Anchor,
    target: Anchor,
    before_minutes: i64,
    after_minutes: i64,
    // Only for images with *no* recorded offset. A separate confirmation is required.
    utc_offset_minutes: i32,
}

#[derive(Serialize)]
pub(crate) struct Preview {
    pub token: String,
    pub offset_ms: i64,
    pub needs_device_confirmation: bool,
    pub needs_zone_confirmation: bool,
    pub target_id: String,
    reference_at: String,
    target_at: String,
    start_at: String,
    end_at: String,
    pub items: Vec<Change>,
}

#[derive(Serialize)]
pub(crate) struct Change {
    pub asset_id: String,
    name: String,
    pub original_at: String,
    corrected_at: String,
    #[serde(skip)]
    pub catalog_at: String,
    assumed_zone: bool,
}

#[derive(Serialize)]
struct Photo {
    id: String,
    name: String,
    source: String,
    make: String,
    model: String,
    body: Option<String>,
    adjusted: bool,
}

const PHOTO: &str = "SELECT a.asset_id, a.primary_filename, a.captured_at,
     a.camera_make, a.camera_model, b.body_token, c.asset_id IS NOT NULL
     FROM logical_assets a
     LEFT JOIN clock_camera_bodies b ON b.asset_id = a.asset_id
     LEFT JOIN clock_adjustments c ON c.asset_id = a.asset_id
     WHERE a.origin_library_id = ?1 AND a.is_deleted = 0 AND a.vault_state = 'none'
       AND a.media_kind IN ('photo','live_photo')";

fn read_photo(r: &Row<'_>) -> rusqlite::Result<Photo> {
    let value = |i| r.get::<_, Option<String>>(i).map(Option::unwrap_or_default);
    Ok(Photo {
        id: r.get(0)?,
        name: r.get(1)?,
        source: value(2)?,
        make: value(3)?,
        model: value(4)?,
        body: r.get(5)?,
        adjusted: r.get(6)?,
    })
}

pub(crate) fn meaningful(text: &str) -> bool {
    let normalized = text.trim().to_lowercase();
    !matches!(
        normalized.as_str(),
        "n/a" | "none" | "unknown" | "null" | "undefined" | "未知" | "未指定"
    ) && normalized.chars().any(|c| c.is_alphanumeric() && c != '0')
}

pub(crate) fn valid_offset(zone: &str) -> bool {
    let b = zone.as_bytes();
    b.len() == 6
        && matches!(b[0], b'+' | b'-')
        && b[3] == b':'
        && b[1..3].iter().all(u8::is_ascii_digit)
        && b[4..].iter().all(u8::is_ascii_digit)
        && &b[4..] < &b"60"[..]
        && (&b[1..3] < &b"14"[..] || &b[1..] == b"14:00")
}

fn anchor(conn: &Connection, library: &str, input: &Anchor) -> Result<Photo> {
    let id = match input {
        Anchor::Catalog { asset_id } => resolve_alias(conn, asset_id)?,
        Anchor::Local { path, byte_size } => {
            let (resolved_path, id) = match asset_id_for_path(conn, library, path) {
                Ok(id) => (path.clone(), id),
                Err(err) => {
                    let canonical = std::fs::canonicalize(path)
                        .ok()
                        .map(|p| p.to_string_lossy().into_owned())
                        .filter(|p| p != path);
                    if let Some(canon) = canonical {
                        let id = asset_id_for_path(conn, library, &canon)?;
                        (canon, id)
                    } else {
                        return Err(err);
                    }
                }
            };
            let matches: bool = conn.query_row(
                "SELECT EXISTS(SELECT 1 FROM file_instances f JOIN watch_roots r ON r.root_id = f.watch_root_id
                    WHERE f.asset_id = ?1 AND f.role = 'primary' AND f.byte_size = ?2
                      AND rtrim(r.abs_path, '/') || '/' || f.rel_path = ?3)",
                params![id, byte_size, resolved_path], |row| row.get(0),
            )?;
            ensure!(matches, "对时：索引与所选文件不一致，请先重新扫描");
            id
        }
    };
    let shot = conn
        .query_row(
            &format!("{PHOTO} AND a.asset_id = ?2"),
            params![library, id],
            read_photo,
        )
        .optional()?
        .ok_or_else(|| anyhow!("对时：请选择当前资源库中的两张普通或实况照片"))?;
    ensure!(!shot.adjusted, "对时：照片已经校准，请先撤销原来的对时");
    ensure!(
        meaningful(&shot.make) && meaningful(&shot.model),
        "对时：照片缺少可核实的相机厂商或型号"
    );
    Ok(shot)
}

// Compare absolute instants, never subtract civil time fields or use host TZ.
// EXIF with no zone is interpreted in an explicitly confirmed fixed offset.
fn instant(raw: &str, fallback: FixedOffset) -> Option<(DateTime<Utc>, bool)> {
    let mut iso = raw.trim().to_owned();
    if iso.len() < 19 || !iso.is_ascii() {
        return None;
    }
    if &iso[4..5] == ":" && &iso[7..8] == ":" {
        iso.replace_range(4..5, "-");
        iso.replace_range(7..8, "-");
    }
    if &iso[10..11] == " " {
        iso.replace_range(10..11, "T");
    }
    if iso.ends_with("-00:00") {
        iso.truncate(iso.len() - 6);
    }
    if let Ok(date) = DateTime::parse_from_rfc3339(&iso) {
        return Some((date.to_utc(), false));
    }
    let naive = NaiveDateTime::parse_from_str(&iso, "%Y-%m-%dT%H:%M:%S%.f").ok()?;
    Some((
        fallback.from_local_datetime(&naive).single()?.to_utc(),
        true,
    ))
}

fn iso(date: DateTime<Utc>) -> String {
    date.to_rfc3339_opts(SecondsFormat::Millis, true)
}

// If no serial was present, restrict suggestions to one unambiguous primary
// folder. Do not guess across cards or between two bodies of the same model.
fn parent(conn: &Connection, id: &str) -> Result<Option<(String, String)>> {
    let mut stmt = conn.prepare_cached(
        "SELECT watch_root_id, rel_path FROM file_instances
         WHERE asset_id = ?1 AND role = 'primary' LIMIT 2",
    )?;
    let mut rows = stmt.query([id])?;
    let Some(row) = rows.next()? else {
        return Ok(None);
    };
    let root = row.get::<_, String>(0)?;
    let rel = row.get::<_, String>(1)?;
    let folder = rel.rsplit_once('/').map(|x| x.0).unwrap_or("").to_owned();
    Ok(rows.next()?.is_none().then_some((root, folder)))
}

pub(crate) fn build(conn: &Connection, request: &Request) -> Result<Preview> {
    ensure!(
        (0..=1440).contains(&request.before_minutes)
            && (0..=1440).contains(&request.after_minutes)
            && (-720..=840).contains(&request.utc_offset_minutes),
        "对时：拍摄范围或时区无效"
    );
    let lib = &request.library_id;
    let reference = anchor(conn, lib, &request.reference)?;
    let target = anchor(conn, lib, &request.target)?;
    let same_model = reference.model.trim().to_lowercase() == target.model.trim().to_lowercase();
    ensure!(
        target.id != reference.id
            && (!same_model
                || matches!((&target.body, &reference.body), (Some(a), Some(b)) if a != b)),
        "对时：无法区分两台设备，请选不同机型或带不同机身编号的照片"
    );
    let zone = FixedOffset::east_opt(request.utc_offset_minutes * 60)
        .ok_or_else(|| anyhow!("INVALID_PARAMS"))?;
    let parse = |photo: &Photo| {
        instant(&photo.source, zone).ok_or_else(|| anyhow!("对时：缺少有效的原始拍摄时间"))
    };
    let (a, a_guess) = parse(&reference)?;
    let (b, b_guess) = parse(&target)?;
    let delta = a - b;
    ensure!(
        delta.num_milliseconds() != 0,
        "对时：两张照片的拍摄时间已同步"
    );
    ensure!(
        delta.abs() <= TimeDelta::hours(48),
        "对时：两张照片相差超过 48 小时，请核对拍摄时间"
    );
    let start = b - TimeDelta::minutes(request.before_minutes);
    let end = b + TimeDelta::minutes(request.after_minutes);
    let folder = if target.body.is_none() {
        parent(conn, &target.id)?
    } else {
        None
    };
    let sql = format!(
        "{PHOTO} AND a.camera_make = ?2 AND a.camera_model = ?3
        AND b.body_token IS ?4 AND c.asset_id IS NULL"
    );
    let mut stmt = conn.prepare(&sql)?;
    let candidates = stmt.query_map(
        params![lib, target.make, target.model, target.body],
        read_photo,
    )?;
    let mut items = Vec::new();
    for shot in candidates {
        let shot = shot?;
        let Some((when, assumed)) = instant(&shot.source, zone) else {
            continue;
        };
        if when < start || when > end || shot.id == reference.id {
            continue;
        }
        if target.body.is_none()
            && shot.id != target.id
            && (folder.is_none() || parent(conn, &shot.id)? != folder)
        {
            continue;
        }
        ensure!(
            items.len() < 5000,
            "对时：候选照片超过 5000 张，请缩小拍摄范围"
        );
        items.push(Change {
            asset_id: shot.id,
            name: shot.name,
            original_at: shot.source,
            corrected_at: iso(when + delta),
            // SQLite treats an unzoned reference as a floating wall time.
            // Keep its basis for the index, or a +08:00 shoot would still
            // be eight hours apart in list/date filters after alignment.
            catalog_at: if a_guess {
                (when + delta)
                    .with_timezone(&zone)
                    .format("%Y-%m-%dT%H:%M:%S%.3f")
                    .to_string()
            } else {
                iso(when + delta)
            },
            assumed_zone: assumed,
        });
    }
    items.sort_by(|a, b| {
        a.corrected_at
            .cmp(&b.corrected_at)
            .then_with(|| a.asset_id.cmp(&b.asset_id))
    });
    ensure!(
        items.iter().any(|x| x.asset_id == target.id),
        "ASSET_NOT_FOUND"
    );
    let needs_zone_confirmation = a_guess || b_guess || items.iter().any(|item| item.assumed_zone);
    let mut plan = Preview {
        token: String::new(),
        offset_ms: delta.num_milliseconds(),
        needs_device_confirmation: target.body.is_none(),
        needs_zone_confirmation,
        target_id: target.id.clone(),
        reference_at: iso(a),
        target_at: iso(b),
        start_at: iso(start),
        end_at: iso(end),
        items,
    };
    plan.token = blake3::hash(&serde_json::to_vec(&(request, &reference, &target, &plan))?)
        .to_hex()
        .to_string();
    Ok(plan)
}
