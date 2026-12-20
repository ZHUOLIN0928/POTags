use anyhow::Result;
use image::{
    codecs::jpeg::JpegEncoder, imageops::FilterType, DynamicImage, ExtendedColorType, ImageEncoder,
};
use std::{
    fs::{self, File},
    io::{BufWriter, Write},
    path::Path,
};

const MAX_THUMB_EDGE: u32 = 512;
const JPEG_QUALITY: u8 = 82;

pub fn generate_offline_thumbnail(
    db_path: &Path,
    asset_id: &str,
    source_path: &Path,
) -> Result<Option<(String, u32, u32)>> {
    if db_path == Path::new(":memory:") || !source_path.is_file() {
        return Ok(None);
    }

    let Some(img) = decode_source(source_path) else {
        return Ok(None);
    };

    let resized = if img.width().max(img.height()) > MAX_THUMB_EDGE {
        img.resize(MAX_THUMB_EDGE, MAX_THUMB_EDGE, FilterType::Triangle)
    } else {
        img
    };

    let rgb = resized.to_rgb8();
    let (width, height) = rgb.dimensions();
    if width == 0 || height == 0 {
        return Ok(None);
    }

    let base_dir = db_path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let thumbs_dir = base_dir.join("thumbs");
    fs::create_dir_all(&thumbs_dir)?;

    let hash = blake3::hash(asset_id.as_bytes()).to_hex();
    let stem = &hash[..24];
    let rel_path = format!("thumbs/{stem}.jpg");
    let final_path = thumbs_dir.join(format!("{stem}.jpg"));
    let tmp_path = thumbs_dir.join(format!("{stem}.{}.tmp", crate::engine::uuid()));

    let write_result = (|| -> Result<()> {
        let file = File::create(&tmp_path)?;
        let mut writer = BufWriter::new(file);
        let encoder = JpegEncoder::new_with_quality(&mut writer, JPEG_QUALITY);
        encoder.write_image(rgb.as_raw(), width, height, ExtendedColorType::Rgb8)?;
        writer.flush()?;
        Ok(())
    })();

    if let Err(err) = write_result {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }

    fs::rename(&tmp_path, &final_path)?;
    Ok(Some((rel_path, width, height)))
}

fn decode_source(source_path: &Path) -> Option<DynamicImage> {
    let ext = source_path
        .extension()
        .and_then(|e| e.to_str())
        .unwrap_or("")
        .to_ascii_lowercase();
    if matches!(
        ext.as_str(),
        "mov" | "mp4" | "m4v" | "mkv" | "avi" | "webm" | "3gp" | "mts" | "m2ts" | "ts" | "flv" | "wmv"
    ) {
        let time_ms = crate::video_io::probe(source_path)
            .map(|p| (p.duration_ms / 7).min(2_000))
            .unwrap_or(0);
        if let Ok(rgb) = crate::video_io::extract_frame(source_path, time_ms, MAX_THUMB_EDGE)
            .or_else(|_| crate::video_io::extract_frame(source_path, 0, MAX_THUMB_EDGE))
        {
            if rgb.width() > 0 && rgb.height() > 0 {
                return Some(DynamicImage::ImageRgb8(rgb));
            }
        }
        return None;
    }

    #[cfg(target_os = "macos")]
    {
        if let Ok(rgb) = crate::pixels::preview_edge(source_path, MAX_THUMB_EDGE) {
            if rgb.width() > 0 && rgb.height() > 0 {
                return Some(DynamicImage::ImageRgb8(rgb));
            }
        }
    }

    image::open(source_path).ok()
}
