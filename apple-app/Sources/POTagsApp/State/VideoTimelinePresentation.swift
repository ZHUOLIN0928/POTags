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
            let objects = seg["objects"]?.arrayValue?
                .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty } ?? []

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
        let fullText = (obj["full_text"]?.stringValue ?? sig.textSummary ?? segs.map(\.text).joined(separator: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return VideoTranscriptPresentation(status: status, locale: locale, fullText: fullText, segments: segs)
    }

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

/// 视频时间轴点击跳转指令（从检视器直达 LightboxVideoPlayerView）
public struct VideoSeekCommand: Equatable, Sendable {
    public let nonce: Int
    public let assetId: String
    public let targetSeconds: Double
    public let autoPlay: Bool

    public init(nonce: Int = 0, assetId: String = "", targetSeconds: Double = 0, autoPlay: Bool = true) {
        self.nonce = nonce
        self.assetId = assetId
        self.targetSeconds = targetSeconds
        self.autoPlay = autoPlay
    }
}
