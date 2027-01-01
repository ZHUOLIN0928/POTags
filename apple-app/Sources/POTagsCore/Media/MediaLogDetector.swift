import Foundation
import CoreGraphics
import AVFoundation
import ImageIO

/// 容器底层原子 + 色彩传递函数 + 像素灰片曲线三层 Log 原片探测引擎：
/// - 第 1 层：直接读取 MP4/MOV 头尾各 256KB 原始字节，捕获 DJI (`com.dji.camera.ColorGammaSxS` / `D-Log` / `OsmoPocket4` / `OP-041`)、Apple Log、Sony/Fuji/Canon/Nikon/Panasonic 厂商私有原子；同时识别已成片 SDR 标记（如 `standardSDR`）防止误判；
/// - 第 2 层：读取 `AVAsset` QuickTime 元数据与视频轨 `TransferFunction` / `ColorPrimaries` / 照片 ICC Profile；
/// - 第 3 层：当元数据缺失且属于支持 Log 拍摄的机型或视频时，对缩略图做 64×64 毫秒级灰片直方图评估（黑位抬升 + 高光滚降 + 低反差 + 低饱和度），精准识别剥离元数据后的 Log 灰片且绝不误伤标准 Rec.709 照片。
public enum MediaLogDetector {
    public struct ContainerScanResult: Sendable {
        public let matchedHints: [String]
        public let explicitLogMarker: String?
        public let explicitSDRMarker: Bool
        public let detectedDeviceTokens: [String]
    }

    public struct ColorDescriptionInfo: Sendable {
        public let isLog: Bool
        public let isHDR: Bool
        public let logLabel: String?
        public let colorSpaceLabel: String?

        public init(isLog: Bool, isHDR: Bool, logLabel: String?, colorSpaceLabel: String?) {
            self.isLog = isLog
            self.isHDR = isHDR
            self.logLabel = logLabel
            self.colorSpaceLabel = colorSpaceLabel
        }
    }

    private static let explicitLogTokens: [(needle: String, label: String)] = [
        ("apple log 2", "Apple Log 2"),
        ("applelog2", "Apple Log 2"),
        ("apple_log_2", "Apple Log 2"),
        ("com.apple.prores.log2", "Apple ProRes Log 2"),
        ("apple log", "Apple Log"),
        ("applelog", "Apple Log"),
        ("apple_log", "Apple Log"),
        ("com.apple.prores.log", "Apple ProRes Log"),
        ("d-log m", "DJI D-Log M"),
        ("d-logm", "DJI D-Log M"),
        ("d_log_m", "DJI D-Log M"),
        ("dlog_m", "DJI D-Log M"),
        ("dlogm", "DJI D-Log M"),
        ("d-log", "DJI D-Log"),
        ("dlog", "DJI D-Log"),
        ("s-log3", "Sony S-Log3"),
        ("slog3", "Sony S-Log3"),
        ("s-log2", "Sony S-Log2"),
        ("slog2", "Sony S-Log2"),
        ("s-gamut3", "Sony S-Gamut3"),
        ("sgamut3", "Sony S-Gamut3"),
        ("f-log2", "Fujifilm F-Log2"),
        ("flog2", "Fujifilm F-Log2"),
        ("f-log", "Fujifilm F-Log"),
        ("flog", "Fujifilm F-Log"),
        ("c-log3", "Canon C-Log3"),
        ("clog3", "Canon C-Log3"),
        ("c-log2", "Canon C-Log2"),
        ("clog2", "Canon C-Log2"),
        ("c-log", "Canon C-Log"),
        ("clog", "Canon C-Log"),
        ("n-log", "Nikon N-Log"),
        ("nlog", "Nikon N-Log"),
        ("v-log", "Panasonic V-Log"),
        ("vlog", "Panasonic V-Log"),
        ("arri logc4", "ARRI LogC4"),
        ("logc4", "ARRI LogC4"),
        ("arri logc3", "ARRI LogC3"),
        ("logc3", "ARRI LogC3"),
        ("arri logc", "ARRI LogC"),
        ("log-c", "ARRI LogC"),
        ("logc", "ARRI LogC"),
        ("red log3g10", "RED Log3G10"),
        ("log3g10", "RED Log3G10"),
        ("redwidegamut", "RED Log3G10")
    ]

    private static let boundaryGuardedTokens: Set<String> = [
        "vlog", "dlog", "nlog", "clog", "clog2", "clog3", "flog", "logc", "c-log"
    ]

    private static let deviceTokens: [String] = [
        "osmopocket4", "osmo pocket 4", "op-041", "pocket 4", "pocket4",
        "osmopocket3", "osmo pocket 3", "pp-101", "pocket 3", "pocket3",
        "osmoaction5", "osmo action 5", "action 5", "action5",
        "osmoaction4", "osmo action 4", "action 4", "action4",
        "mavic 4", "mavic 3", "air 3", "inspire 3", "ronin 4d",
        "iphone 17 pro", "iphone 16 pro", "iphone 15 pro",
        "fx30", "fx3", "fx6", "fx9", "a7s", "a7m4", "a7rv", "zv-e1", "zve1",
        "x-h2s", "x-h2", "x-t5", "x-s20", "gfx100",
        "eos r5c", "eos r5", "eos r6", "r5c", "c70", "c80", "c400",
        "nikon z8", "nikon z9", "z6iii",
        "lumix", "gh6", "gh7", "s5iix", "s5ii",
        "alexa", "amira", "v-raptor", "komodo"
    ]

    /// 扫描容器头尾 256KB 的可见 ASCII 字符串，捕获 AVFoundation 未暴露的私有 Log/设备原子
    public static func scanContainerAtoms(filePath: String) -> ContainerScanResult {
        guard let handle = FileHandle(forReadingAtPath: filePath) else {
            return ContainerScanResult(matchedHints: [], explicitLogMarker: nil, explicitSDRMarker: false, detectedDeviceTokens: [])
        }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else {
            return ContainerScanResult(matchedHints: [], explicitLogMarker: nil, explicitSDRMarker: false, detectedDeviceTokens: [])
        }

        let chunkSize: UInt64 = 262_144
        var chunks: [Data] = []
        try? handle.seek(toOffset: 0)
        if let head = try? handle.read(upToCount: Int(min(chunkSize, fileSize))) {
            chunks.append(head)
        }
        if fileSize > chunkSize {
            let tailOffset = fileSize > chunkSize * 2 ? (fileSize - chunkSize) : chunkSize
            try? handle.seek(toOffset: tailOffset)
            if let tail = try? handle.read(upToCount: Int(min(chunkSize, fileSize - tailOffset))) {
                chunks.append(tail)
            }
        }

        var matchedHints: [String] = []
        var explicitLogMarker: String?
        var explicitSDR = false
        var foundDevices: [String] = []

        for chunk in chunks {
            let runs = extractPrintableASCIIRuns(from: chunk, minLength: 4, maxLength: 140)
            for run in runs {
                let lower = run.lowercased()
                if lower.contains("standardsdr") || lower.contains("\"outputcolor\":\"standardsdr\"") {
                    explicitSDR = true
                }
                if explicitLogMarker == nil {
                    for entry in explicitLogTokens {
                        if matchesLogToken(lower: lower, needle: entry.needle) {
                            explicitLogMarker = entry.label
                            matchedHints.append(run)
                            break
                        }
                    }
                }
                for dev in deviceTokens where lower.contains(dev) {
                    if !foundDevices.contains(dev) {
                        foundDevices.append(dev)
                        matchedHints.append(run)
                    }
                }
                if lower.contains("colorgammasxs") || lower.contains("dji") && lower.contains("osmo") {
                    matchedHints.append(run)
                }
            }
        }

        return ContainerScanResult(
            matchedHints: matchedHints,
            explicitLogMarker: explicitLogMarker,
            explicitSDRMarker: explicitSDR,
            detectedDeviceTokens: foundDevices
        )
    }

    private static func matchesLogToken(lower: String, needle: String) -> Bool {
        guard lower.contains(needle) else { return false }
        // 避免 "catalog" / "dialog" / "analog" / "logic" / "vlogger" 误伤
        if boundaryGuardedTokens.contains(needle) {
            let pattern = "(^|[^a-z0-9])\(NSRegularExpression.escapedPattern(for: needle))([^a-z0-9]|$)"
            return lower.range(of: pattern, options: .regularExpression) != nil
        }
        return true
    }

    /// 规范化 CoreMedia / ImageIO 色彩传递函数与色域原色（识别 Apple Log/Log 2、HDR HLG/PQ、Rec.2020 等）
    public static func classifyColorDescription(
        transferFunction: String?,
        colorPrimaries: String?,
        ycbcrMatrix: String?
    ) -> ColorDescriptionInfo {
        let tf = transferFunction?.lowercased() ?? ""
        let pr = colorPrimaries?.lowercased() ?? ""
        let mx = ycbcrMatrix?.lowercased() ?? ""

        let logLabel: String? = {
            if tf.contains("applelog2") || tf.contains("apple_log_2") || tf.contains("apple log 2") { return "Apple Log 2" }
            if tf.contains("applelog") || tf.contains("apple_log") || tf.contains("apple log") { return "Apple Log" }
            if tf.contains("logc4") { return "ARRI LogC4" }
            if tf.contains("logc") || tf.contains("log-c") { return "ARRI LogC" }
            if tf.contains("log3g10") { return "RED Log3G10" }
            if tf.contains("slog3") || tf.contains("s-log3") { return "Sony S-Log3" }
            if tf.contains("slog2") || tf.contains("s-log2") { return "Sony S-Log2" }
            if tf.contains("clog3") || tf.contains("c-log3") { return "Canon C-Log3" }
            if tf.contains("clog2") || tf.contains("c-log2") { return "Canon C-Log2" }
            if tf.contains("flog2") || tf.contains("f-log2") { return "Fujifilm F-Log2" }
            if tf.contains("flog") || tf.contains("f-log") { return "Fujifilm F-Log" }
            if tf.contains("nlog") || tf.contains("n-log") { return "Nikon N-Log" }
            if tf.contains("vlog") || tf.contains("v-log") { return "Panasonic V-Log" }
            if tf.contains("dlog") || tf.contains("d-log") { return "DJI D-Log" }
            if tf.contains("log") || tf.contains("linear") { return "Log 色彩曲线" }
            return nil
        }()

        let isHLG = tf.contains("hlg") || tf.contains("2100_hlg") || tf.contains("arib_std_b67")
        let isPQ = tf.contains("2084") || tf.contains("pq")
        let isHDR = isHLG || isPQ

        let primariesLabel: String? = {
            if pr.contains("2020") || mx.contains("2020") { return "Rec.2020" }
            if pr.contains("p3") { return "Display P3" }
            if pr.contains("709") || mx.contains("709") { return "Rec.709" }
            if pr.contains("srgb") { return "sRGB" }
            return nil
        }()

        let colorSpaceLabel: String? = {
            if let logLabel {
                return primariesLabel != nil ? "\(logLabel) (\(primariesLabel!))" : logLabel
            }
            if isHLG { return primariesLabel != nil ? "\(primariesLabel!) · HLG" : "HLG HDR" }
            if isPQ { return primariesLabel != nil ? "\(primariesLabel!) · PQ" : "PQ HDR" }
            return primariesLabel
        }()

        return ColorDescriptionInfo(
            isLog: logLabel != nil,
            isHDR: isHDR,
            logLabel: logLabel,
            colorSpaceLabel: colorSpaceLabel
        )
    }

    private static func extractPrintableASCIIRuns(from data: Data, minLength: Int, maxLength: Int) -> [String] {
        var result: [String] = []
        var buffer: [UInt8] = []
        buffer.reserveCapacity(maxLength)

        for byte in data {
            if byte >= 0x20 && byte <= 0x7E {
                if buffer.count < maxLength {
                    buffer.append(byte)
                }
            } else {
                if buffer.count >= minLength, let str = String(bytes: buffer, encoding: .ascii) {
                    result.append(str)
                }
                buffer.removeAll(keepingCapacity: true)
            }
        }
        if buffer.count >= minLength, let str = String(bytes: buffer, encoding: .ascii) {
            result.append(str)
        }
        return result
    }

    /// 64×64 像素级 Log 灰片曲线分析：
    /// 真实 Log 灰片同时满足四项严格统计特征：
    /// 1. 暗部黑位明显抬升 (`p02 >= 0.055`)；
    /// 2. 高光柔和滚降未顶格 (`p98 <= 0.91`)；
    /// 3. 整体动态反差收窄 (`p95 - p05 <= 0.58`)；
    /// 4. 宽色域未还原前饱和度偏低 (`meanSaturation <= 0.24`)。
    public static func analyzePixelLogFlatness(cgImage: CGImage, gentle: Bool = false) -> Bool {
        let size = 64
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: &pixels,
                  width: size,
                  height: size,
                  bitsPerComponent: 8,
                  bytesPerRow: size * 4,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return false
        }
        ctx.interpolationQuality = .low
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        var luminances: [Float] = []
        luminances.reserveCapacity(size * size)
        var satSum: Float = 0
        var validCount = 0

        for idx in stride(from: 0, to: pixels.count, by: 4) {
            let a = pixels[idx + 3]
            if a < 16 { continue }
            let r = Float(pixels[idx]) / 255.0
            let g = Float(pixels[idx + 1]) / 255.0
            let b = Float(pixels[idx + 2]) / 255.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            luminances.append(luma)
            let mx = max(r, max(g, b))
            let mn = min(r, min(g, b))
            let sat = mx > 0.001 ? ((mx - mn) / mx) : 0
            satSum += sat
            validCount += 1
        }

        guard validCount >= 256 else { return false }
        luminances.sort()
        let count = luminances.count
        let p02 = luminances[Int(Float(count - 1) * 0.02)]
        let p05 = luminances[Int(Float(count - 1) * 0.05)]
        let p95 = luminances[Int(Float(count - 1) * 0.95)]
        let p98 = luminances[Int(Float(count - 1) * 0.98)]
        let meanSat = satSum / Float(validCount)

        if gentle {
            return p02 >= 0.045 && p98 <= 0.93 && (p95 - p05) <= 0.62 && meanSat <= 0.28
        }
        return p02 >= 0.055 && p98 <= 0.91 && (p95 - p05) <= 0.58 && meanSat <= 0.24
    }

    public static func extractFirstVideoFrame(atPath filePath: String) async -> CGImage? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: filePath))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 256, height: 256)
        let targetTime = CMTime(seconds: 0.2, preferredTimescale: 600)
        if let cg = try? await generator.image(at: targetTime).image {
            return cg
        }
        return try? await generator.image(at: .zero).image
    }
}
