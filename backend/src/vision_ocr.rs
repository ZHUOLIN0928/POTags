use anyhow::{ensure, Context, Result};
use image::RgbImage;
use objc2::{rc::Retained, AnyThread, ClassType};
use objc2_foundation::{NSArray, NSData, NSDictionary, NSString, NSURL};
use objc2_vision::{
    VNCalculateImageAestheticsScoresRequest, VNDetectFaceRectanglesRequest, VNImageRequestHandler,
    VNRecognizeTextRequest, VNRequest,
};
use std::{ffi::c_void, path::Path, ptr};

#[repr(C)]
struct OpaqueCGImage {
    _private: [u8; 0],
}

unsafe impl objc2::RefEncode for OpaqueCGImage {
    const ENCODING_REF: objc2::Encoding =
        objc2::Encoding::Pointer(&objc2::Encoding::Struct("CGImage", &[]));
}

type CGColorSpaceRef = *mut c_void;
type CGDataProviderRef = *mut c_void;
type CGImageRef = *mut OpaqueCGImage;
type CFDataRef = *const c_void;

extern "C" {
    fn CGColorSpaceCreateDeviceRGB() -> CGColorSpaceRef;
    fn CGColorSpaceRelease(space: CGColorSpaceRef);
    fn CGDataProviderCreateWithCFData(data: CFDataRef) -> CGDataProviderRef;
    fn CGDataProviderRelease(provider: CGDataProviderRef);
    fn CGImageCreate(
        width: usize,
        height: usize,
        bits_per_component: usize,
        bits_per_pixel: usize,
        bytes_per_row: usize,
        space: CGColorSpaceRef,
        bitmap_info: u32,
        provider: CGDataProviderRef,
        decode: *const f64,
        should_interpolate: bool,
        intent: i32,
    ) -> CGImageRef;
    fn CGImageRelease(image: CGImageRef);
}

struct ColorSpaceGuard(CGColorSpaceRef);
impl Drop for ColorSpaceGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CGColorSpaceRelease(self.0) };
        }
    }
}

struct DataProviderGuard(CGDataProviderRef);
impl Drop for DataProviderGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CGDataProviderRelease(self.0) };
        }
    }
}

struct CGImageGuard(CGImageRef);
impl Drop for CGImageGuard {
    fn drop(&mut self) {
        if !self.0.is_null() {
            unsafe { CGImageRelease(self.0) };
        }
    }
}

#[derive(Debug, Clone)]
pub struct RecognizedText {
    pub text: String,
    pub confidence: f32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

#[derive(Debug, Clone)]
pub struct DetectedFace {
    pub confidence: f32,
    pub x: f32,
    pub y: f32,
    pub width: f32,
    pub height: f32,
}

#[derive(Debug, Clone)]
pub struct ImageAnalysis {
    pub text: Vec<RecognizedText>,
    pub faces: Vec<DetectedFace>,
    /// macOS 原生 ANE 美学与实用图评分：(overall_score [-1..1], is_utility)
    pub aesthetics: Option<(f32, bool)>,
}

/// 直接把文件 URL 交给 Vision，避免先把原图解码为 Rust 像素缓冲区。
pub fn recognize(path: impl AsRef<Path>) -> Result<Vec<RecognizedText>> {
    Ok(analyze(path)?.text)
}

pub fn analyze(path: impl AsRef<Path>) -> Result<ImageAnalysis> {
    objc2::rc::autoreleasepool(|_| analyze_image(path.as_ref()))
}

/// 内存直通 Apple Vision OCR（无损非压缩 TIFF 零有损模糊，支持 Fast 降级与 Accurate 视频高精度模式）。
pub fn recognize_rgb(frame: &RgbImage) -> Result<Vec<RecognizedText>> {
    recognize_rgb_with_level(frame, true)
}

/// 供视频关键帧复用的高精度内存直通 OCR（Accurate + 自动中英语言检测，无 JPEG 压缩模糊）。
pub fn recognize_rgb_accurate(frame: &RgbImage) -> Result<Vec<RecognizedText>> {
    recognize_rgb_with_level(frame, false)
}

fn recognize_rgb_with_level(frame: &RgbImage, fast: bool) -> Result<Vec<RecognizedText>> {
    let (w, h) = (frame.width() as usize, frame.height() as usize);
    ensure!(w > 0 && h > 0, "RGB 帧尺寸不可为 0");
    let raw = frame.as_raw();
    ensure!(raw.len() >= w * h * 3, "RGB 帧缓冲区长度不足");
    objc2::rc::autoreleasepool(|_| {
        let data = NSData::with_bytes(raw);
        let space = ColorSpaceGuard(unsafe { CGColorSpaceCreateDeviceRGB() });
        ensure!(!space.0.is_null(), "CGColorSpaceCreateDeviceRGB 返回空指针");
        let provider = DataProviderGuard(unsafe {
            CGDataProviderCreateWithCFData(Retained::as_ptr(&data).cast())
        });
        ensure!(!provider.0.is_null(), "CGDataProviderCreateWithCFData 返回空指针");
        let cg_image = CGImageGuard(unsafe {
            CGImageCreate(w, h, 8, 24, w * 3, space.0, 0, provider.0, ptr::null(), false, 0)
        });
        ensure!(!cg_image.0.is_null(), "CGImageCreate 返回空指针");
        let options = NSDictionary::<NSString, objc2::runtime::AnyObject>::new();
        let handler: Retained<VNImageRequestHandler> = unsafe {
            objc2::msg_send![
                VNImageRequestHandler::alloc(),
                initWithCGImage: cg_image.0,
                options: &*options
            ]
        };
        let request = build_ocr_request(fast);
        let req: Retained<VNRequest> = request.clone().into_super().into_super();
        let requests = NSArray::from_retained_slice(&[req]);
        handler
            .performRequests_error(&requests)
            .context("Apple Vision 内存帧 OCR 失败")?;
        Ok(collect_text_results(&request))
    })
}

fn collect_text_results(request: &VNRecognizeTextRequest) -> Vec<RecognizedText> {
    let mut output = Vec::new();
    if let Some(observations) = request.results() {
        for observation in observations.iter() {
            let Some(candidate) = observation.topCandidates(1).firstObject() else {
                continue;
            };
            let text = candidate.string().to_string();
            if !crate::text_index::useful(&text, candidate.confidence()) {
                continue;
            }
            let bounds = unsafe { observation.as_super().as_super().boundingBox() };
            output.push(RecognizedText {
                text,
                confidence: candidate.confidence(),
                x: bounds.origin.x as f32,
                y: (1.0 - bounds.origin.y - bounds.size.height) as f32,
                width: bounds.size.width as f32,
                height: bounds.size.height as f32,
            });
        }
    }
    output
}

fn analyze_image(path: &Path) -> Result<ImageAnalysis> {
    let path_string = NSString::from_str(&path.to_string_lossy());
    let url = NSURL::fileURLWithPath(&path_string);

    // 单次 VNImageRequestHandler 合并 OCR + 人脸 + 美学三路请求，避免同一张 12-48MP 原图被完整解码两次
    match run_all_url(&url) {
        Ok(res) => Ok(res),
        Err(url_err) => {
            // URL 方式在外置盘或特殊 EXIF 下失败时，以全新请求改走内存 NSData 兜底，且绝不丢弃人脸与美学检测
            let bytes = std::fs::read(path)
                .with_context(|| format!("读取图像失败 ({url_err:#}): {}", path.display()))?;
            let (text, faces) = run_text_and_faces_data(&bytes)
                .with_context(|| format!("Apple Vision OCR/人脸执行失败 (url_err={url_err:#})"))?;
            let aesthetics = run_aesthetics_url(&url);
            Ok(ImageAnalysis {
                text,
                faces,
                aesthetics,
            })
        }
    }
}

/// 当 Accurate Vision 因系统内存/ANE 压力持续失败时，从本地 RGB 预览图提取 Fast OCR、URL/人脸与美学分作为降级兜底。
pub fn analyze_preview_fallback(path: &Path, preview: &RgbImage) -> ImageAnalysis {
    objc2::rc::autoreleasepool(|_| {
        let path_string = NSString::from_str(&path.to_string_lossy());
        let url = NSURL::fileURLWithPath(&path_string);
        let text = recognize_rgb(preview).unwrap_or_default();
        let faces = run_faces_only_url(&url);
        let aesthetics = run_aesthetics_url(&url);
        ImageAnalysis {
            text,
            faces,
            aesthetics,
        }
    })
}

fn build_ocr_request(fast: bool) -> Retained<VNRecognizeTextRequest> {
    let request = VNRecognizeTextRequest::new();
    request.setRecognitionLevel(if fast {
        objc2_vision::VNRequestTextRecognitionLevel::Fast
    } else {
        objc2_vision::VNRequestTextRecognitionLevel::Accurate
    });
    if !fast {
        let langs = NSArray::from_retained_slice(&[
            NSString::from_str("zh-Hans"),
            NSString::from_str("en-US"),
        ]);
        request.setRecognitionLanguages(&langs);
    }
    request.setAutomaticallyDetectsLanguage(false);
    request.setUsesLanguageCorrection(true);
    request
}

fn run_faces_only_url(url: &NSURL) -> Vec<DetectedFace> {
    let options = NSDictionary::new();
    let handler = unsafe {
        VNImageRequestHandler::initWithURL_options(VNImageRequestHandler::alloc(), url, &options)
    };
    let face_request = unsafe { VNDetectFaceRectanglesRequest::new() };
    let requests = NSArray::from_retained_slice(&[face_request.clone().into_super().into_super()]);
    if handler.performRequests_error(&requests).is_ok() {
        collect_faces(&face_request)
    } else {
        Vec::new()
    }
}

fn run_faces_only_data(data: &NSData) -> Vec<DetectedFace> {
    let options = NSDictionary::new();
    let handler =
        VNImageRequestHandler::initWithData_options(VNImageRequestHandler::alloc(), data, &options);
    let face_request = unsafe { VNDetectFaceRectanglesRequest::new() };
    let requests = NSArray::from_retained_slice(&[face_request.clone().into_super().into_super()]);
    if handler.performRequests_error(&requests).is_ok() {
        collect_faces(&face_request)
    } else {
        Vec::new()
    }
}

fn collect_faces(face_request: &VNDetectFaceRectanglesRequest) -> Vec<DetectedFace> {
    let mut faces = Vec::new();
    if let Some(observations) = unsafe { face_request.results() } {
        for observation in observations.iter() {
            let bounds = unsafe { observation.boundingBox() };
            faces.push(DetectedFace {
                confidence: unsafe { observation.as_super().as_super().confidence() },
                x: bounds.origin.x as f32,
                y: (1.0 - bounds.origin.y - bounds.size.height) as f32,
                width: bounds.size.width as f32,
                height: bounds.size.height as f32,
            });
        }
    }
    faces
}

fn collect_aesthetics(aes_request: &VNCalculateImageAestheticsScoresRequest) -> Option<(f32, bool)> {
    unsafe { aes_request.results() }
        .and_then(|obs| obs.firstObject())
        .map(|obs| unsafe { (obs.overallScore(), obs.isUtility()) })
}

fn run_all_url(url: &NSURL) -> Result<ImageAnalysis> {
    let options = NSDictionary::new();
    let handler = unsafe {
        VNImageRequestHandler::initWithURL_options(VNImageRequestHandler::alloc(), url, &options)
    };
    let ocr_req = build_ocr_request(false);
    let face_req = unsafe { VNDetectFaceRectanglesRequest::new() };
    let aes_req = unsafe { VNCalculateImageAestheticsScoresRequest::new() };
    let requests = NSArray::from_retained_slice(&[
        ocr_req.clone().into_super().into_super(),
        face_req.clone().into_super().into_super(),
        aes_req.clone().into_super().into_super(),
    ]);
    if handler.performRequests_error(&requests).is_ok() {
        return Ok(ImageAnalysis {
            text: collect_text_results(&ocr_req),
            faces: collect_faces(&face_req),
            aesthetics: collect_aesthetics(&aes_req),
        });
    }
    // 若单请求（如美学模型在特殊格式上不兼容）拖累整批，则回退到 OCR+人脸 并单独尝试美学
    let (text, faces) = run_text_and_faces_url(url)?;
    let aesthetics = run_aesthetics_url(url);
    Ok(ImageAnalysis {
        text,
        faces,
        aesthetics,
    })
}

fn run_text_and_faces_url(url: &NSURL) -> Result<(Vec<RecognizedText>, Vec<DetectedFace>)> {
    let options = NSDictionary::new();
    let handler = unsafe {
        VNImageRequestHandler::initWithURL_options(VNImageRequestHandler::alloc(), url, &options)
    };
    let request = build_ocr_request(false);
    let face_request = unsafe { VNDetectFaceRectanglesRequest::new() };
    let requests = NSArray::from_retained_slice(&[
        request.clone().into_super().into_super(),
        face_request.clone().into_super().into_super(),
    ]);
    if let Err(batch_err) = handler.performRequests_error(&requests) {
        let fresh_ocr = build_ocr_request(false);
        let ocr_only = NSArray::from_retained_slice(&[fresh_ocr.clone().into_super().into_super()]);
        let fresh_handler = unsafe {
            VNImageRequestHandler::initWithURL_options(VNImageRequestHandler::alloc(), url, &options)
        };
        fresh_handler
            .performRequests_error(&ocr_only)
            .map_err(|e| anyhow::anyhow!("batch={batch_err:?}; ocr_only={e:?}"))?;
        let faces = run_faces_only_url(url);
        return Ok((collect_text_results(&fresh_ocr), faces));
    }
    Ok((collect_text_results(&request), collect_faces(&face_request)))
}

fn run_text_and_faces_data(bytes: &[u8]) -> Result<(Vec<RecognizedText>, Vec<DetectedFace>)> {
    let data = NSData::with_bytes(bytes);
    let options = NSDictionary::new();
    let handler = VNImageRequestHandler::initWithData_options(
        VNImageRequestHandler::alloc(),
        &data,
        &options,
    );
    let request = build_ocr_request(false);
    let face_request = unsafe { VNDetectFaceRectanglesRequest::new() };
    let requests = NSArray::from_retained_slice(&[
        request.clone().into_super().into_super(),
        face_request.clone().into_super().into_super(),
    ]);
    if let Err(batch_err) = handler.performRequests_error(&requests) {
        let fresh_ocr = build_ocr_request(false);
        let ocr_only = NSArray::from_retained_slice(&[fresh_ocr.clone().into_super().into_super()]);
        let fresh_handler = VNImageRequestHandler::initWithData_options(
            VNImageRequestHandler::alloc(),
            &data,
            &options,
        );
        fresh_handler
            .performRequests_error(&ocr_only)
            .map_err(|e| anyhow::anyhow!("data_batch={batch_err:?}; data_ocr={e:?}"))?;
        let faces = run_faces_only_data(&data);
        return Ok((collect_text_results(&fresh_ocr), faces));
    }
    Ok((collect_text_results(&request), collect_faces(&face_request)))
}

fn run_aesthetics_url(url: &NSURL) -> Option<(f32, bool)> {
    let options = NSDictionary::new();
    let handler = unsafe {
        VNImageRequestHandler::initWithURL_options(VNImageRequestHandler::alloc(), url, &options)
    };
    let aes_request = unsafe { VNCalculateImageAestheticsScoresRequest::new() };
    let requests = NSArray::from_retained_slice(&[aes_request.clone().into_super().into_super()]);
    handler.performRequests_error(&requests).ok()?;
    unsafe { aes_request.results() }
        .and_then(|obs| obs.firstObject())
        .map(|obs| unsafe { (obs.overallScore(), obs.isUtility()) })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn recognize_rgb_handles_synthetic_frame_via_cgimage() {
        let img = RgbImage::from_pixel(64, 64, image::Rgb([240, 240, 240]));
        let res = recognize_rgb(&img).expect("CGImage direct OCR should succeed on synthetic RGB8 image");
        assert!(res.is_empty());
    }
}
