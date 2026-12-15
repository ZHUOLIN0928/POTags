use anyhow::{ensure, Result};
use image::RgbImage;
use std::{
    ffi::{c_char, CString},
    path::Path,
};

#[cfg(any(target_os = "macos", test))]
pub(crate) mod audio;

#[derive(Debug, Clone, Copy)]
pub struct VideoProbe {
    pub duration_ms: u64,
    pub width: u32,
    pub height: u32,
    pub fps: f32,
    pub has_audio: bool,
}

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn potags_video_probe(
        path: *const c_char,
        out_duration_ms: *mut u64,
        out_width: *mut u32,
        out_height: *mut u32,
        out_fps_x100: *mut u32,
        out_has_audio: *mut bool,
    ) -> bool;

    fn potags_video_frame_rgbx(
        path: *const c_char,
        time_ms: u64,
        buffer: *mut u8,
        max_edge: usize,
        out_size: *mut u32,
    ) -> bool;

    fn potags_video_frames_batch(
        path: *const c_char,
        times_ms: *const u64,
        count: usize,
        max_edge: usize,
        cb: extern "C" fn(*mut std::ffi::c_void, usize, u32, u32, *const u8),
        ctx: *mut std::ffi::c_void,
    ) -> usize;

    fn potags_video_audio_activity(
        path: *const c_char,
        out_pairs_ms: *mut u64,
        max_segments: usize,
    ) -> usize;
}

#[cfg(target_os = "macos")]
pub fn probe(path: &Path) -> Result<VideoProbe> {
    let cpath = CString::new(path.as_os_str().as_encoded_bytes())?;
    let (mut dur, mut w, mut h, mut fps_x100, mut has_audio) = (0u64, 0u32, 0u32, 0u32, false);
    let ok = unsafe {
        potags_video_probe(
            cpath.as_ptr(),
            &mut dur,
            &mut w,
            &mut h,
            &mut fps_x100,
            &mut has_audio,
        )
    };
    ensure!(ok, "AVFoundation 读取视频元数据失败: {}", path.display());
    Ok(VideoProbe {
        duration_ms: dur,
        width: w,
        height: h,
        fps: fps_x100 as f32 / 100.0,
        has_audio,
    })
}

#[cfg(target_os = "macos")]
pub fn extract_frame(path: &Path, time_ms: u64, max_edge: u32) -> Result<RgbImage> {
    let edge = max_edge.clamp(64, 1024) as usize;
    let cpath = CString::new(path.as_os_str().as_encoded_bytes())?;
    let mut data = vec![0u8; edge * edge * 4];
    let mut size = [0u32; 2];
    let ok = unsafe {
        potags_video_frame_rgbx(
            cpath.as_ptr(),
            time_ms,
            data.as_mut_ptr(),
            edge,
            size.as_mut_ptr(),
        )
    };
    ensure!(
        ok && size[0] > 0 && size[1] > 0,
        "AVFoundation 抽取视频帧失败 ({} @ {}ms)",
        path.display(),
        time_ms
    );
    let (width, height) = (size[0], size[1]);
    let mut rgb = RgbImage::new(width, height);
    for (pixel, src) in rgb.pixels_mut().zip(data.chunks_exact(4)) {
        pixel.0.copy_from_slice(&src[..3]);
    }
    Ok(rgb)
}

/// 复用单个 AVAssetImageGenerator 流式批量抽取多时间点视频帧，消除逐帧重建硬件解码器的开销。
#[cfg(target_os = "macos")]
pub fn extract_frames_streaming<F>(path: &Path, times_ms: &[u64], max_edge: u32, mut on_frame: F) -> Result<usize>
where
    F: FnMut(usize, RgbImage),
{
    if times_ms.is_empty() {
        return Ok(0);
    }
    let edge = max_edge.clamp(64, 1024) as usize;
    let cpath = CString::new(path.as_os_str().as_encoded_bytes())?;

    extern "C" fn trampoline<F: FnMut(usize, RgbImage)>(
        ctx: *mut std::ffi::c_void,
        idx: usize,
        width: u32,
        height: u32,
        rgbx: *const u8,
    ) {
        let cb = unsafe { &mut *(ctx as *mut F) };
        let pixels = (width as usize) * (height as usize);
        let slice = unsafe { std::slice::from_raw_parts(rgbx, pixels * 4) };
        let mut rgb = RgbImage::new(width, height);
        for (pixel, src) in rgb.pixels_mut().zip(slice.chunks_exact(4)) {
            pixel.0.copy_from_slice(&src[..3]);
        }
        cb(idx, rgb);
    }

    let extracted = unsafe {
        potags_video_frames_batch(
            cpath.as_ptr(),
            times_ms.as_ptr(),
            times_ms.len(),
            edge,
            trampoline::<F>,
            (&mut on_frame as *mut F).cast(),
        )
    };
    Ok(extracted)
}

/// Legacy callers consume only ranges. The analysis pipeline distinguishes
/// unavailable/failed decoding from a successfully decoded silent track.
pub fn extract_audio_activity(path: &Path, max_segments: usize) -> Vec<(u64, u64)> {
    checked_audio_activity(path, max_segments).unwrap_or_default()
}

#[cfg(target_os = "macos")]
pub(crate) fn checked_audio_activity(path: &Path, max_segments: usize) -> Result<Vec<(u64, u64)>> {
    let cpath = CString::new(path.as_os_str().as_encoded_bytes())?;
    let cap = max_segments.clamp(1, 256);
    let mut buf = vec![0u64; cap * 2];
    let count = unsafe { potags_video_audio_activity(cpath.as_ptr(), buf.as_mut_ptr(), cap) };
    ensure!(count <= cap, "AVAssetReader 音轨解码失败");
    Ok(buf[..2 * count].chunks_exact(2).map(|p| (p[0], p[1])).collect())
}

#[cfg(not(target_os = "macos"))]
pub fn probe(_path: &Path) -> Result<VideoProbe> {
    anyhow::bail!("视频 AVFoundation 解析仅支持 macOS")
}

#[cfg(not(target_os = "macos"))]
pub fn extract_frame(_path: &Path, _time_ms: u64, _max_edge: u32) -> Result<RgbImage> {
    anyhow::bail!("视频 AVFoundation 抽帧仅支持 macOS")
}

#[cfg(not(target_os = "macos"))]
pub fn extract_frames_streaming<F>(_path: &Path, _times_ms: &[u64], _max_edge: u32, _on_frame: F) -> Result<usize>
where
    F: FnMut(usize, RgbImage),
{
    anyhow::bail!("视频 AVFoundation 抽帧仅支持 macOS")
}

#[cfg(not(target_os = "macos"))]
pub(crate) fn checked_audio_activity(_path: &Path, _max_segments: usize) -> Result<Vec<(u64, u64)>> {
    anyhow::bail!("AVFoundation 音轨解码仅支持 macOS")
}
