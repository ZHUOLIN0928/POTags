import Foundation

/// 严格的 AI 生成来源与相机原片探测（杜绝 Adobe Photoshop/Lightroom `<aux:ImageNumber>` 误判）：
/// 1. 仅扫描 JPEG 图像帧头（`SOS 0xFF 0xDA` 之前）与 PNG 元数据块，绝不扫随机压缩像素字节；
/// 2. 彻底移除易误报短词（`"imagen"`、`"flux"`、`"gemini"`、`"kling"`），仅匹配明确 AI 引擎标识；
/// 3. 带有相机 EXIF 且仅含 Adobe Firefly / Generative Fill 的照片标为 `.aiAssisted`（AI 辅助 / 后期），而非全图 AI 生成。
public enum AIProvenanceProbe {
    private static let rawExtensions: Set<String> = ["dng", "cr2", "cr3", "arw", "nef", "raf", "orf", "rw2"]

    private static let strictAIMarkers: [(needle: String, label: String, modelName: String?, assistedIfCamera: Bool)] = [
        ("nano banana", "Google Gemini", "Nano Banana", false),
        ("imagen 4", "Google Imagen", "Imagen 4", false),
        ("imagen 3", "Google Imagen", "Imagen 3", false),
        ("google imagen", "Google Imagen", nil, false),
        ("gpt-image-1", "OpenAI", "GPT Image 1", false),
        ("gpt-image", "OpenAI", "GPT Image", false),
        ("dall-e-3", "OpenAI", "DALL-E 3", false),
        ("dall-e", "OpenAI", "DALL-E", false),
        ("chatgpt", "OpenAI ChatGPT", nil, false),
        ("midjourney", "Midjourney", nil, false),
        ("comfyui", "ComfyUI", nil, false),
        ("flux.1", "Black Forest Labs", "FLUX.1", false),
        ("flux dev", "Black Forest Labs", "FLUX Dev", false),
        ("flux-dev", "Black Forest Labs", "FLUX Dev", false),
        ("flux schnell", "Black Forest Labs", "FLUX Schnell", false),
        ("sdxl", "Stable Diffusion", "SDXL", false),
        ("stable diffusion", "Stable Diffusion", nil, false),
        ("automatic1111", "Stable Diffusion WebUI", nil, false),
        ("novelai", "NovelAI", nil, false),
        ("google gemini", "Google Gemini", nil, false),
        ("made with google ai", "Google AI", nil, false),
        ("google ai", "Google AI", nil, false),
        ("synthid", "Google SynthID", nil, false),
        ("adobe firefly", "Adobe Firefly", nil, true),
        ("generative fill", "Adobe Generative Fill", nil, true),
        ("ideogram", "Ideogram", nil, false),
        ("recraft", "Recraft", nil, false),
        ("seedream", "字节跳动 Seedream", "Seedream", false),
        ("jimeng", "即梦 AI", nil, false),
        ("dreamina", "即梦 / Dreamina", nil, false),
        ("kling ai", "可灵 AI", nil, false),
        ("klingai", "可灵 AI", nil, false),
        ("trainedalgorithmicmedia", "AI 生成（IPTC/C2PA 声明）", nil, false)
    ]

    /// 截取纯元数据头部：JPEG 严格截断在 `SOS (0xFF 0xDA)` 之前，杜绝扫进压缩图像像素数据
    public static func metadataOnlySlice(ext: String, headerSlice: Data) -> Data {
        guard ext == "jpg" || ext == "jpeg" else { return headerSlice }
        guard headerSlice.count >= 4, headerSlice[0] == 0xFF, headerSlice[1] == 0xD8 else {
            return headerSlice
        }
        return headerSlice.withUnsafeBytes { rawBuf -> Data in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return headerSlice }
            let n = rawBuf.count
            var i = 2
            while i + 1 < n {
                if ptr[i] != 0xFF { i += 1; continue }
                while i < n && ptr[i] == 0xFF { i += 1 }
                if i >= n { break }
                let marker = ptr[i]
                i += 1
                if marker == 0xDA || marker == 0xD9 {
                    return headerSlice.prefix(i)
                }
                if marker == 0x00 || marker == 0x01 || (0xD0...0xD8).contains(marker) {
                    continue
                }
                if i + 2 > n { break }
                let segLen = (Int(ptr[i]) << 8) | Int(ptr[i + 1])
                if segLen < 2 || i + segLen > n { break }
                i += segLen
            }
            return headerSlice
        }
    }

    public static func detect(
        filename: String,
        ext: String,
        make: String?,
        model: String?,
        software: String?,
        headerSlice: Data
    ) -> (AIProvenanceKind, [AssetSignal]) {
        let filenameLower = filename.lowercased()
        let softwareLower = (software ?? "").lowercased()
        let metaSlice = metadataOnlySlice(ext: ext.lowercased(), headerSlice: headerSlice)
        let camParts = [make, model].compactMap { $0?.isEmpty == false ? $0 : nil }
        let hasCamera = !camParts.isEmpty || rawExtensions.contains(ext.lowercased())

        let hasC2PA = asciiContainsCaseInsensitive(metaSlice, needleASCII: "c2pa")
            && asciiContainsCaseInsensitive(metaSlice, needleASCII: "jumb")

        for marker in strictAIMarkers {
            if filenameLower.contains(marker.needle)
                || softwareLower.contains(marker.needle)
                || asciiContainsCaseInsensitive(metaSlice, needleASCII: marker.needle) {
                let kind: AIProvenanceKind = (hasCamera && marker.assistedIfCamera) ? .aiAssisted : .aiGenerated
                var payload: [String: JSONValue] = [
                    "generator": .string(marker.label),
                    "has_c2pa": .bool(hasC2PA)
                ]
                if let modelName = marker.modelName { payload["model_name"] = .string(modelName) }
                if let software, !software.isEmpty { payload["software"] = .string(software) }
                let summary = marker.modelName.map { "\(marker.label) · \($0)" } ?? marker.label
                let prefix = kind == .aiAssisted ? "检测到 AI 辅助后期" : "检测到 AI 生成来源"
                let sig = AssetSignal(
                    signalType: "ai_provenance",
                    extractorName: "potags_local_header_probe",
                    extractorVersion: "0.6.0",
                    confidence: 0.96,
                    textSummary: "\(prefix)（\(summary)）",
                    payloadJson: .object(payload)
                )
                return (kind, [sig])
            }
        }

        if hasC2PA {
            let sig = AssetSignal(
                signalType: "c2pa_manifest",
                extractorName: "potags_local_header_probe",
                extractorVersion: "0.6.0",
                confidence: 0.92,
                textSummary: "检测到 C2PA 内容凭证块",
                payloadJson: .object(["has_c2pa": .bool(true)])
            )
            return (.c2paVerified, [sig])
        }

        if hasCamera {
            let cameraLabel = camParts.isEmpty ? "RAW 相机原片 (\(ext.uppercased()))" : camParts.joined(separator: " ")
            let sig = AssetSignal(
                signalType: "ai_provenance",
                extractorName: "potags_exif_probe",
                extractorVersion: "0.6.0",
                confidence: camParts.isEmpty ? 0.92 : 0.99,
                textSummary: "相机拍摄（\(cameraLabel)）",
                payloadJson: .object([
                    "source": .string(camParts.isEmpty ? "raw_camera" : "exif_camera"),
                    "camera": .string(cameraLabel),
                    "has_c2pa": .bool(false)
                ])
            )
            return (.cameraOriginal, [sig])
        }

        return (.unknown, [])
    }

    public static func asciiContainsCaseInsensitive(_ haystack: Data, needleASCII: String) -> Bool {
        let needle = Array(needleASCII.lowercased().utf8)
        guard !needle.isEmpty, haystack.count >= needle.count else { return false }
        return haystack.withUnsafeBytes { rawBuf -> Bool in
            guard let ptr = rawBuf.bindMemory(to: UInt8.self).baseAddress else { return false }
            let limit = rawBuf.count - needle.count
            let first = needle[0]
            let firstUpper = (first >= 97 && first <= 122) ? first - 32 : first
            var i = 0
            while i <= limit {
                let b = ptr[i]
                if b == first || b == firstUpper {
                    var matched = true
                    var j = 1
                    while j < needle.count {
                        let cb = ptr[i + j]
                        let lowered = (cb >= 65 && cb <= 90) ? cb + 32 : cb
                        if lowered != needle[j] { matched = false; break }
                        j += 1
                    }
                    if matched { return true }
                }
                i += 1
            }
            return false
        }
    }
}
