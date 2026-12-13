use anyhow::{Context, Result};
use image::{codecs::jpeg::JpegEncoder, RgbImage};
use objc2::{rc::Retained, AnyThread, ClassType};
use objc2_foundation::{NSArray, NSData, NSDictionary, NSString, NSURL};
use objc2_vision::{
    VNCalculateImageAestheticsScoresRequest, VNDetectFaceRectanglesRequest, VNImageRequestHandler,
    VNRecognizeTextRequest, VNRequest,
};
use std::path::Path;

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

/// 内存直通 Apple Vision OCR（供视频关键帧 100% 复用照片 OCR 管线，零临时文件落盘）。
pub fn recognize_rgb(frame: &RgbImage) -> Result<Vec<RecognizedText>> {
    objc2::rc::autoreleasepool(|_| {
        let mut jpeg_bytes = Vec::new();
        let mut encoder = JpegEncoder::new_with_quality(&mut jpeg_bytes, 85);
        encoder.encode_image(frame)?;
        let data = NSData::with_bytes(&jpeg_bytes);
        let options = NSDictionary::new();
        let handler = VNImageRequestHandler::initWithData_options(
            VNImageRequestHandler::alloc(),
            &data,
            &options,
        );
        let request = VNRecognizeTextRequest::new();
        request.setRecognitionLevel(objc2_vision::VNRequestTextRecognitionLevel::Fast);
        request.setAutomaticallyDetectsLanguage(true);
        request.setUsesLanguageCorrection(true);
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

    let (text, faces) = match run_text_and_faces_url(&url) {
        Ok(res) => res,
        Err(url_err) => {
            // URL 方式在外置盘或特殊 EXIF 下失败时，以全新请求改走内存 NSData 兜底，且绝不丢弃人脸检测
            let bytes = std::fs::read(path)
                .with_context(|| format!("读取图像失败 ({url_err:#}): {}", path.display()))?;
            run_text_and_faces_data(&bytes)
                .with_context(|| format!("Apple Vision OCR/人脸执行失败 (url_err={url_err:#})"))?
        }
    };

    // 美学评分独立执行，失败或不支持时静默降级为 None，绝不连累 OCR 与人脸检测
    let aesthetics = run_aesthetics_url(&url);

    Ok(ImageAnalysis {
        text,
        faces,
        aesthetics,
    })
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
    request.setAutomaticallyDetectsLanguage(!fast);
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
