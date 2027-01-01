import Foundation
import POTagsCore

/// 视频时间轴单段关键帧预解析模型（对应后端 TASK-006 `potags_video_timeline` 信号的 `segments[]`）
public struct VideoTimelineSegmentPresentation: Identifiable, Equatable, Sendable {
    public let segmentIndex: Int
    public let startMs: Int
    public let endMs: Int
    public let keyframeMs: Int
    public let sharpnessScore: Double?
    public let hasAudioActivity: Bool
    public let ocrText: String?
    public let objects: [String]

    public var id: Int { segmentIndex }

    public var rangeLabel: String {
        "\(Self.formatTimestamp(ms: startMs)) – \(Self.formatTimestamp(ms: endMs))"
    }

    public var keyframeLabel: String {
        Self.formatTimestamp(ms: keyframeMs)
    }

    public static func formatTimestamp(ms: Int) -> String {
        let totalSec = max(0, ms / 1000)
        return String(format: "%02d:%02d", totalSec / 60, totalSec % 60)
    }
}

/// Apple Speech 离线语音转文字单句分段（对应后端 `potags_video_asr` 信号的 `segments[]`）
public struct VideoTranscriptSegmentPresentation: Identifiable, Equatable, Sendable {
    public let index: Int
    public let startMs: Int
    public let endMs: Int
    public let text: String
    public let confidence: Double

    public var id: Int { index }

    public var timestampLabel: String {
        VideoTimelineSegmentPresentation.formatTimestamp(ms: startMs)
    }
}

/// 视频语音字幕聚合模型（对应 `signal_type == "exif_extended"` 且 `extractor_name == "potags_video_asr"`）
public struct VideoTranscriptPresentation: Equatable, Sendable {
    public let status: String
    public let locale: String
    public let fullText: String
    public let segments: [VideoTranscriptSegmentPresentation]

    public var hasTranscript: Bool {
        !segments.isEmpty || !fullText.isEmpty
    }

    public var statusHint: String? {
        switch status {
        case "permission_required": return "需在系统设置授予语音识别权限"
        case "on_device_model_unavailable": return "离线语音包尚未就绪"
        case "no_speech_detected", "no_audio_activity": return nil
        case "skipped_too_long": return "视频超过 15 分钟，已跳过离线转写"
        default: return nil
        }
    }
}

/// 视频解析管线时间轴聚合展示模型（对应 `potags_video_timeline` + `potags_video_asr`）
public struct VideoTimelinePresentation: Equatable, Sendable {
    public let durationMs: Int
    public let width: Int?
    public let height: Int?
    public let fps: Double?
    public let hasAudio: Bool
    public let sampledFrames: Int
    public let keptSegments: Int
    public let segments: [VideoTimelineSegmentPresentation]
    public let transcript: VideoTranscriptPresentation?

    public var compressionSummary: String {
        if sampledFrames > 0 && keptSegments > 0 {
            return "抽帧 \(sampledFrames) → 精简 \(keptSegments) 关键段"
        }
        return "\(segments.count) 个关键段"
    }

    public var fpsDisplay: String? {
        guard let fps, fps > 0 else { return nil }
        if abs(fps - fps.rounded()) < 0.05 {
            return "\(Int(fps.rounded())) fps"
        }
        return String(format: "%.1f fps", fps)
    }

    public static func parse(from signals: [AssetSignal]) -> VideoTimelinePresentation? {
        let timelineSig = signals.first(where: {
            $0.signalType == "exif_extended" && $0.extractorName == "potags_video_timeline"
        })
        let transcript = parseTranscript(from: signals)

        guard let obj = timelineSig?.payloadJson?.objectValue else {
            guard let transcript, transcript.hasTranscript || transcript.statusHint != nil else {
                return nil
            }
            return VideoTimelinePresentation(
                durationMs: 0,
                width: nil,
                height: nil,
                fps: nil,
                hasAudio: true,
                sampledFrames: 0,
                keptSegments: 0,
                segments: [],
                transcript: transcript
            )
        }

        let durationMs = intVal(obj["duration_ms"]) ?? 0
        let width = intVal(obj["width"])
        let height = intVal(obj["height"])
        let fps = doubleVal(obj["fps"])
        let hasAudio = obj["has_audio"]?.boolValue ?? false
        let sampledFrames = intVal(obj["sampled_frames"]) ?? 0
        let keptSegments = intVal(obj["kept_segments"]) ?? 0

        let rawSegments = obj["segments"]?.arrayValue ?? []
        var parsedSegments: [VideoTimelineSegmentPresentation] = []
        parsedSegments.reserveCapacity(rawSegments.count)

        for (idx, entry) in rawSegments.enumerated() {
            guard let seg = entry.objectValue else { continue }
            let segIdx = intVal(seg["segment_idx"]) ?? idx
            let startMs = intVal(seg["start_ms"]) ?? 0
            let endMs = intVal(seg["end_ms"]) ?? startMs
            let keyframeMs = intVal(seg["keyframe_ms"]) ?? startMs
            let sharpness = doubleVal(seg["sharpness_score"])
            let audioActive = seg["has_audio_activity"]?.boolValue ?? false
            let rawOCR = seg["ocr_text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let ocrText = (rawOCR?.isEmpty == false) ? rawOCR : nil
            let rawObjects = seg["objects"]?.arrayValue?
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []
            var objects: [String] = []
            objects.reserveCapacity(rawObjects.count)
            for raw in rawObjects {
                let localized = localizeDetectedObject(raw)
                if !localized.isEmpty && !objects.contains(localized) {
                    objects.append(localized)
                }
            }

            parsedSegments.append(
                VideoTimelineSegmentPresentation(
                    segmentIndex: segIdx,
                    startMs: startMs,
                    endMs: endMs,
                    keyframeMs: keyframeMs,
                    sharpnessScore: sharpness,
                    hasAudioActivity: audioActive,
                    ocrText: ocrText,
                    objects: objects
                )
            )
        }

        return VideoTimelinePresentation(
            durationMs: durationMs,
            width: width,
            height: height,
            fps: fps,
            hasAudio: hasAudio,
            sampledFrames: sampledFrames,
            keptSegments: max(keptSegments, parsedSegments.count),
            segments: parsedSegments,
            transcript: transcript
        )
    }

    private static func parseTranscript(from signals: [AssetSignal]) -> VideoTranscriptPresentation? {
        guard let sig = signals.first(where: {
            $0.signalType == "exif_extended" && $0.extractorName == "potags_video_asr"
        }), let obj = sig.payloadJson?.objectValue else {
            return nil
        }

        let status = obj["status"]?.stringValue ?? "completed"
        let locale = obj["locale"]?.stringValue ?? "zh-CN"
        let rawSegments = obj["segments"]?.arrayValue ?? []
        var segs: [VideoTranscriptSegmentPresentation] = []
        segs.reserveCapacity(rawSegments.count)
        for (idx, entry) in rawSegments.enumerated() {
            guard let s = entry.objectValue,
                  let text = s["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty else { continue }
            let startMs = intVal(s["start_ms"]) ?? 0
            let endMs = intVal(s["end_ms"]) ?? startMs
            let conf = doubleVal(s["confidence"]) ?? 0.85
            if isLikelyCorruptedTranscript(text: text, locale: locale, confidence: conf) {
                continue
            }
            segs.append(
                VideoTranscriptSegmentPresentation(
                    index: idx,
                    startMs: startMs,
                    endMs: endMs,
                    text: text,
                    confidence: conf
                )
            )
        }
        let rawFull = (obj["full_text"]?.stringValue ?? sig.textSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let fullText: String
        if !segs.isEmpty {
            fullText = segs.map(\.text).joined(separator: " ")
        } else if !rawFull.isEmpty && !isLikelyCorruptedTranscript(text: rawFull, locale: locale, confidence: 0.5) {
            fullText = rawFull
        } else {
            fullText = ""
        }
        return VideoTranscriptPresentation(status: status, locale: locale, fullText: fullText, segments: segs)
    }

    /// 过滤旧版 zh-CN ASR 对外语/噪声产生的日文假名混杂乱码（如「中山大学員の料団…」）
    private static func isLikelyCorruptedTranscript(text: String, locale: String, confidence: Double) -> Bool {
        if confidence < 0.38 { return true }
        let lowerLocale = locale.lowercased()
        let hasKana = text.unicodeScalars.contains { ($0.value >= 0x3040 && $0.value <= 0x30FF) }
        let hasHangul = text.unicodeScalars.contains { ($0.value >= 0xAC00 && $0.value <= 0xD7AF) }
        if lowerLocale.hasPrefix("zh") && (hasKana || hasHangul) {
            return true
        }
        if lowerLocale.hasPrefix("en") && (hasKana || hasHangul) {
            return true
        }
        return false
    }

    /// COCO 80 类英文物体标签本地化（兼容已入库旧数据，彻底消除时间轴里裸露的英文 `person` 等）
    private static func localizeDetectedObject(_ raw: String) -> String {
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return cocoZhMap[key] ?? raw
    }

    private static let cocoZhMap: [String: String] = [
        "person": "人物", "bicycle": "自行车", "car": "汽车", "motorcycle": "摩托车",
        "airplane": "飞机", "bus": "公交车", "train": "火车", "truck": "卡车",
        "boat": "船只", "traffic light": "红绿灯", "fire hydrant": "消防栓",
        "stop sign": "停车标志", "parking meter": "停车计时器", "bench": "长椅",
        "bird": "鸟", "cat": "猫", "dog": "狗", "horse": "马", "sheep": "羊",
        "cow": "牛", "elephant": "大象", "bear": "熊", "zebra": "斑马", "giraffe": "长颈鹿",
        "backpack": "背包", "umbrella": "雨伞", "handbag": "手提包", "tie": "领带",
        "suitcase": "行李箱", "frisbee": "飞盘", "skis": "滑雪板", "snowboard": "单板滑雪",
        "sports ball": "球类", "kite": "风筝", "baseball bat": "棒球棒",
        "baseball glove": "棒球手套", "skateboard": "滑板", "surfboard": "冲浪板",
        "tennis racket": "网球拍", "bottle": "瓶子", "wine glass": "红酒杯",
        "cup": "杯子", "fork": "叉子", "knife": "餐刀", "spoon": "勺子", "bowl": "碗",
        "banana": "香蕉", "apple": "苹果", "sandwich": "三明治", "orange": "橙子",
        "broccoli": "西兰花", "carrot": "胡萝卜", "hot dog": "热狗", "pizza": "披萨",
        "donut": "甜甜圈", "cake": "蛋糕", "chair": "椅子", "couch": "沙发",
        "potted plant": "盆栽", "bed": "床", "dining table": "餐桌", "toilet": "马桶",
        "tv": "电视", "laptop": "笔记本电脑", "mouse": "鼠标", "remote": "遥控器",
        "keyboard": "键盘", "cell phone": "手机", "microwave": "微波炉", "oven": "烤箱",
        "toaster": "烤面包机", "sink": "水槽", "refrigerator": "冰箱", "book": "书籍",
        "clock": "时钟", "vase": "花瓶", "scissors": "剪刀", "teddy bear": "毛绒玩具",
        "hair drier": "吹风机", "toothbrush": "牙刷"
    ]

    private static func intVal(_ v: JSONValue?) -> Int? {
        guard let v else { return nil }
        if case .number(let n) = v { return Int(n.rounded()) }
        if case .string(let s) = v { return Int(s) }
        return nil
    }

    private static func doubleVal(_ v: JSONValue?) -> Double? {
        guard let v else { return nil }
        if case .number(let n) = v { return n }
        if case .string(let s) = v { return Double(s) }
        return nil
    }
}
