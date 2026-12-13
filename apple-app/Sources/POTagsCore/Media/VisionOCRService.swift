import Foundation
import Vision
import ImageIO
import CoreGraphics

public struct VisionTextBlock: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let text: String
    public let confidence: Double
    /// 左上角为原点的归一化矩形坐标 (0...1)，可直接叠加在照片上做 iOS 实况文本高亮交互
    public let normalizedRect: FaceNormalizedRect

    public init(id: String = UUID().uuidString, text: String, confidence: Double, normalizedRect: FaceNormalizedRect) {
        self.id = id
        self.text = text
        self.confidence = confidence
        self.normalizedRect = normalizedRect
    }
}

public struct VisionOCRResult: Sendable, Equatable {
    public let lines: [String]
    public let blocks: [VisionTextBlock]
    public let averageConfidence: Double
    public let fullText: String

    public init(lines: [String], blocks: [VisionTextBlock] = [], averageConfidence: Double) {
        self.lines = lines
        self.blocks = blocks
        self.averageConfidence = averageConfidence
        self.fullText = lines.joined(separator: "\n")
    }
}

/// 真实调用 macOS 原生 Apple Vision 执行中英文 OCR：
/// - 必须使用 `.accurate`（macOS Apple Vision 的 `.fast` 模式不支持中文，会静默漏检全部汉字！）；
/// - 同步输出逐行归一化坐标框 `blocks`，支持大图内 iOS 相册式「实况文本」直接高亮选中拷贝；
/// - 超大图自动启用 `SubsampleFactor` 防 48MP RAW 内存尖峰。
public struct VisionOCRService: Sendable {
    public init() {}

    public func recognizeText(
        atFilePath path: String,
        priority: TaskPriority = .userInitiated,
        fastMode: Bool = false
    ) async throws -> VisionOCRResult {
        try Task.checkCancellation()
        let worker = Task.detached(priority: priority) { () throws -> VisionOCRResult in
            try Task.checkCancellation()
            let url = URL(fileURLWithPath: path)
            guard FileManager.default.fileExists(atPath: url.path) else {
                throw POTagsBackendError.rpc(
                    code: .rootOffline,
                    rawCode: RPCErrorCode.rootOffline.rawValue,
                    message: "原图文件当前离线或不可访问"
                )
            }

            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                throw POTagsBackendError.invalidState("无法读取图像")
            }
            let maxPx = fastMode ? 1920 : 2800
            var thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPx
            ]
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let pw = props[kCGImagePropertyPixelWidth] as? Int,
               let ph = props[kCGImagePropertyPixelHeight] as? Int,
               max(pw, ph) >= maxPx * 4 {
                thumbOptions[kCGImageSourceSubsampleFactor] = 4
            }

            try Task.checkCancellation()
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                throw POTagsBackendError.invalidState("图像降采样失败")
            }

            try Task.checkCancellation()
            let request = VNRecognizeTextRequest()
            // 始终使用 .accurate，否则 Apple Vision 会完全跳过简体/繁体中文！
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            request.automaticallyDetectsLanguage = false
            request.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
            request.minimumTextHeight = 0.004

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            try Task.checkCancellation()
            let observations = request.results ?? []
            var lines: [String] = []
            var blocks: [VisionTextBlock] = []
            var totalConfidence: Double = 0
            for (idx, obs) in observations.enumerated() {
                if let candidate = obs.topCandidates(1).first {
                    let conf = Double(candidate.confidence)
                    let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard conf >= 0.48, Self.isMeaningfulText(text, confidence: conf) else { continue }
                    let vb = obs.boundingBox
                    let topY = max(0, 1.0 - vb.origin.y - vb.size.height)
                    let rect = FaceNormalizedRect(
                        x: Double(vb.origin.x),
                        y: Double(topY),
                        width: Double(vb.size.width),
                        height: Double(vb.size.height)
                    )
                    lines.append(text)
                    blocks.append(VisionTextBlock(id: "ocr-\(idx)-\(text.prefix(8))", text: text, confidence: conf, normalizedRect: rect))
                    totalConfidence += conf
                }
            }

            let avg = lines.isEmpty ? 0.0 : (totalConfidence / Double(lines.count))
            return VisionOCRResult(lines: lines, blocks: blocks, averageConfidence: avg)
        }

        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func isMeaningfulText(_ text: String, confidence: Double) -> Bool {
        guard !text.isEmpty, confidence >= 0.48 else { return false }
        var cjkCount = 0
        var alnumCount = 0
        var kanaCount = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) {
                kanaCount += 1
            } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                cjkCount += 1
            } else if CharacterSet.alphanumerics.contains(scalar) {
                alnumCount += 1
            }
        }
        if kanaCount > 0 && confidence < 0.85 { return false }
        if cjkCount >= 2 || alnumCount >= 3 { return true }
        if kanaCount >= 2 && confidence >= 0.85 { return true }
        if cjkCount == 1 && confidence >= 0.72 { return true }
        return false
    }
}
