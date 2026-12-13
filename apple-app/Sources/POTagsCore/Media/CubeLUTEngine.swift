import Foundation
import CoreGraphics
import CoreImage
import AVFoundation
import ImageIO

// MARK: - Parsed 3D .cube LUT

public struct ParsedCubeLUT: Sendable {
    public let title: String
    public let dimension: Int
    public let domainMin: SIMD3<Float>
    public let domainMax: SIMD3<Float>
    /// Float32 RGBA 数据块（R 最快、G 次之、B 最慢），可直接传入 `CIColorCubeWithColorSpace`
    public let cubeData: Data

    public init(title: String, dimension: Int, domainMin: SIMD3<Float>, domainMax: SIMD3<Float>, cubeData: Data) {
        self.title = title
        self.dimension = dimension
        self.domainMin = domainMin
        self.domainMax = domainMax
        self.cubeData = cubeData
    }
}

public enum CubeLUTError: Error, LocalizedError, Sendable {
    case unreadableFile(String)
    case invalidHeader(String)
    case dataCountMismatch(expected: Int, actual: Int)

    public var errorDescription: String? {
        switch self {
        case .unreadableFile(let path): return "无法读取 LUT 文件：\(path)"
        case .invalidHeader(let reason): return "无效的 .cube 文件头：\(reason)"
        case .dataCountMismatch(let expected, let actual):
            return ".cube 色彩表点数不匹配（期望 \(expected)，实际 \(actual)）"
        }
    }
}

// MARK: - Media Device & Log Color Profile Probe

public struct DetectedMediaColorProfile: Equatable, Sendable {
    public let make: String?
    public let model: String?
    public let transferFunction: String?
    public let colorPrimaries: String?
    public let isLogFootage: Bool
    public let detectedDeviceKey: String?
    public let displayDeviceLabel: String
    public let logConfidenceReason: String?

    public init(
        make: String? = nil,
        model: String? = nil,
        transferFunction: String? = nil,
        colorPrimaries: String? = nil,
        isLogFootage: Bool = false,
        detectedDeviceKey: String? = nil,
        displayDeviceLabel: String = "",
        logConfidenceReason: String? = nil
    ) {
        self.make = make
        self.model = model
        self.transferFunction = transferFunction
        self.colorPrimaries = colorPrimaries
        self.isLogFootage = isLogFootage
        self.detectedDeviceKey = detectedDeviceKey
        self.displayDeviceLabel = displayDeviceLabel
        self.logConfidenceReason = logConfidenceReason
    }
}

/// 3D `.cube` LUT 解析与 Apple Silicon CoreImage GPU 实时色彩还原引擎：
/// - 支持标准 17/33/65 点 Adobe/DaVinci/DJI/Apple `.cube` 文件；
/// - 照片采用 `CIColorCubeWithColorSpace` 实时渲染，视频采用 `AVVideoComposition` 60fps 硬件实时还原；
/// - 100% 非破坏性预览，原图与原视频文件零修改。
public final class CubeLUTEngine: @unchecked Sendable {
    public static let shared = CubeLUTEngine()

    private let lock = NSLock()
    private var cache: [String: ParsedCubeLUT] = [:]
    private var lruOrder: [String] = []
    private let maxCachedLUTs = 12
    private let ciContext = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB) as Any,
        .useSoftwareRenderer: false
    ])

    public init() {}

    /// 解析标准 3D `.cube` 文件并缓存 Float32 RGBA 数据块
    public func loadLUT(atPath path: String) throws -> ParsedCubeLUT {
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        lock.lock()
        if let hit = cache[stdPath] {
            lock.unlock()
            return hit
        }
        lock.unlock()

        let parsed = try Self.parseCubeFile(atPath: stdPath)
        lock.lock()
        cache[stdPath] = parsed
        lruOrder.removeAll { $0 == stdPath }
        lruOrder.append(stdPath)
        while lruOrder.count > maxCachedLUTs {
            let evicted = lruOrder.removeFirst()
            cache.removeValue(forKey: evicted)
        }
        lock.unlock()
        return parsed
    }

    public static func parseCubeFile(atPath path: String) throws -> ParsedCubeLUT {
        guard let rawText = (try? String(contentsOfFile: path, encoding: .utf8))
            ?? (try? String(contentsOfFile: path, encoding: .ascii)) else {
            throw CubeLUTError.unreadableFile(path)
        }
        let fallbackTitle = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        return try parseCubeString(rawText, fallbackTitle: fallbackTitle)
    }

    public static func parseCubeString(_ content: String, fallbackTitle: String = "LUT") throws -> ParsedCubeLUT {
        var title = fallbackTitle
        var dimension = 0
        var domainMin = SIMD3<Float>(0, 0, 0)
        var domainMax = SIMD3<Float>(1, 1, 1)
        var floats: [Float] = []

        for rawLine in content.split(whereSeparator: \.isNewline) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty || trimmed.hasPrefix("#") { continue }

            if trimmed.hasPrefix("TITLE") {
                let rest = trimmed.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines)
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                if !rest.isEmpty { title = rest }
                continue
            }
            if trimmed.hasPrefix("LUT_3D_SIZE") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2, let n = Int(parts[1]), n >= 2, n <= 129 {
                    dimension = n
                    floats.reserveCapacity(n * n * n * 4)
                }
                continue
            }
            if trimmed.hasPrefix("DOMAIN_MIN") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4, let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    domainMin = SIMD3(x, y, z)
                }
                continue
            }
            if trimmed.hasPrefix("DOMAIN_MAX") {
                let parts = trimmed.split(whereSeparator: \.isWhitespace)
                if parts.count >= 4, let x = Float(parts[1]), let y = Float(parts[2]), let z = Float(parts[3]) {
                    domainMax = SIMD3(x, y, z)
                }
                continue
            }
            if trimmed.hasPrefix("LUT_1D") {
                throw CubeLUTError.invalidHeader("暂仅支持 3D .cube LUT")
            }

            let parts = trimmed.split(whereSeparator: \.isWhitespace)
            if parts.count >= 3,
               let r = Float(parts[0]),
               let g = Float(parts[1]),
               let b = Float(parts[2]) {
                floats.append(min(max(r, 0), 1))
                floats.append(min(max(g, 0), 1))
                floats.append(min(max(b, 0), 1))
                floats.append(1.0)
            }
        }

        guard dimension >= 2 else {
            throw CubeLUTError.invalidHeader("缺少合法的 LUT_3D_SIZE")
        }
        let expectedPoints = dimension * dimension * dimension
        let actualPoints = floats.count / 4
        guard actualPoints == expectedPoints else {
            throw CubeLUTError.dataCountMismatch(expected: expectedPoints, actual: actualPoints)
        }

        let data = floats.withUnsafeBufferPointer { Data(buffer: $0) }
        return ParsedCubeLUT(
            title: title,
            dimension: dimension,
            domainMin: domainMin,
            domainMax: domainMax,
            cubeData: data
        )
    }

    /// 对单张 CGImage 实时应用 3D `.cube` LUT（支持强度 0...1 混合）
    public func applyLUT(to cgImage: CGImage, lutPath: String, intensity: Float = 1.0) -> CGImage? {
        guard intensity > 0.01 else { return cgImage }
        guard let lut = try? loadLUT(atPath: lutPath) else { return nil }
        let input = CIImage(cgImage: cgImage)
        guard let output = applyLUT(to: input, lut: lut, intensity: intensity) else { return nil }
        return ciContext.createCGImage(output, from: input.extent)
    }

    /// 为 AVAsset 创建实时 GPU CoreImage 视频 LUT 渲染管线（零转码、60fps 非破坏性预览）
    public func makeVideoComposition(for asset: AVAsset, lutPath: String, intensity: Float = 1.0) async -> AVVideoComposition? {
        guard let lut = try? loadLUT(atPath: lutPath) else { return nil }
        let clampedIntensity = min(max(intensity, 0), 1)
        let engine = self
        return try? await AVVideoComposition.videoComposition(with: asset) { request in
            let source = request.sourceImage.clampedToExtent()
            if let filtered = engine.applyLUT(to: source, lut: lut, intensity: clampedIntensity) {
                request.finish(with: filtered.cropped(to: request.sourceImage.extent), context: engine.ciContext)
            } else {
                request.finish(with: request.sourceImage, context: engine.ciContext)
            }
        }
    }

    private func applyLUT(to image: CIImage, lut: ParsedCubeLUT, intensity: Float) -> CIImage? {
        guard let filter = CIFilter(name: "CIColorCubeWithColorSpace") else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(lut.dimension, forKey: "inputCubeDimension")
        filter.setValue(lut.cubeData, forKey: "inputCubeData")
        filter.setValue(CGColorSpace(name: CGColorSpace.sRGB), forKey: "inputColorSpace")
        guard let mapped = filter.outputImage else { return nil }
        if intensity >= 0.99 {
            return mapped
        }
        guard let blend = CIFilter(name: "CIDissolveTransition") else { return mapped }
        blend.setValue(image, forKey: kCIInputImageKey)
        blend.setValue(mapped, forKey: kCIInputTargetImageKey)
        blend.setValue(intensity, forKey: kCIInputTimeKey)
        return blend.outputImage ?? mapped
    }

    // MARK: - Device & Log Profile Detection (Photo EXIF + Video AVFoundation)

    public static func probeColorProfile(
        filePath: String,
        mediaKind: MediaKind,
        cameraMake: String?,
        cameraModel: String?,
        sampleImage: CGImage? = nil
    ) async -> DetectedMediaColorProfile {
        let filename = URL(fileURLWithPath: filePath).lastPathComponent
        var make = cameraMake?.trimmingCharacters(in: .whitespacesAndNewlines)
        var model = cameraModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        var transfer: String?
        var primaries: String?
        var extraHints = filename
        var atomScan = MediaLogDetector.ContainerScanResult(
            matchedHints: [],
            explicitLogMarker: nil,
            explicitSDRMarker: false,
            detectedDeviceTokens: []
        )

        if mediaKind == .video {
            atomScan = MediaLogDetector.scanContainerAtoms(filePath: filePath)
            if !atomScan.matchedHints.isEmpty {
                extraHints += " " + atomScan.matchedHints.joined(separator: " ")
            }
            let url = URL(fileURLWithPath: filePath)
            let asset = AVURLAsset(url: url)
            if let metaItems = try? await asset.load(.metadata) {
                for item in metaItems {
                    let keyStr = (item.identifier?.rawValue ?? item.commonKey?.rawValue ?? "").lowercased()
                    guard let val = try? await item.load(.stringValue)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          !val.isEmpty else { continue }
                    if keyStr.contains("make"), (make == nil || make?.isEmpty == true) { make = val }
                    if keyStr.contains("model") || keyStr.contains("cameramodel"), (model == nil || model?.isEmpty == true) { model = val }
                    if keyStr.contains("software") || keyStr.contains("comment") || keyStr.contains("description") || keyStr.contains("profile") || keyStr.contains("gamma") || keyStr.contains("color") {
                        extraHints += " \(val)"
                    }
                }
            }
            if let videoTrack = try? await asset.loadTracks(withMediaType: .video).first,
               let descs = try? await videoTrack.load(.formatDescriptions) {
                for desc in descs {
                    if let exts = CMFormatDescriptionGetExtensions(desc) as? [String: Any] {
                        if let tf = exts[kCMFormatDescriptionExtension_TransferFunction as String] as? String {
                            transfer = tf
                        }
                        if let pr = exts[kCMFormatDescriptionExtension_ColorPrimaries as String] as? String {
                            primaries = pr
                        }
                    }
                }
            }
        } else if let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: filePath) as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] {
            if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
                if make == nil { make = tiff[kCGImagePropertyTIFFMake] as? String }
                if model == nil { model = tiff[kCGImagePropertyTIFFModel] as? String }
                if let sw = tiff[kCGImagePropertyTIFFSoftware] as? String { extraHints += " \(sw)" }
            }
            if let profile = props[kCGImagePropertyProfileName] as? String {
                transfer = profile
                extraHints += " \(profile)"
            }
        }

        let combined = [make, model, transfer, primaries, extraHints].compactMap { $0 }.joined(separator: " ")
        let lower = combined.lowercased()

        let isLogByTransfer: Bool = {
            guard let tf = transfer?.lowercased() else { return false }
            return tf.contains("applelog") || tf.contains("apple_log") || tf.contains("log") || tf.contains("linear")
        }()
        let isExplicitHDRorSDR: Bool = {
            if atomScan.explicitSDRMarker { return true }
            guard let tf = transfer?.lowercased() else { return false }
            return tf.contains("hlg") || tf.contains("smpte_st_2084") || tf.contains("pq")
        }()
        let isLogByNameOrMeta: Bool = {
            if atomScan.explicitLogMarker != nil { return true }
            return lower.contains("d-log") || lower.contains("dlog") || lower.contains("d_log")
                || lower.contains("apple log") || lower.contains("applelog")
                || lower.contains("s-log") || lower.contains("slog3") || lower.contains("slog2")
                || lower.contains("c-log") || lower.contains("clog3") || lower.contains("clog2")
                || lower.contains("f-log") || lower.contains("flog2")
                || lower.contains("n-log") || lower.contains("v-log")
        }()

        let deviceKey = Self.classifyDeviceKey(combinedLower: lower)

        var isLogByPixels = false
        if !isLogByTransfer && !isLogByNameOrMeta && !isExplicitHDRorSDR && mediaKind == .video {
            let probeImg: CGImage?
            if let sampleImage {
                probeImg = sampleImage
            } else {
                probeImg = await MediaLogDetector.extractFirstVideoFrame(atPath: filePath)
            }
            if let probeImg {
                isLogByPixels = MediaLogDetector.analyzePixelLogFlatness(cgImage: probeImg)
            }
        }

        let isLog = isLogByTransfer || isLogByNameOrMeta || isLogByPixels
        let reason: String? = {
            if let marker = atomScan.explicitLogMarker { return "检测到 \(marker) 拍摄元数据" }
            if isLogByTransfer { return "检测到 Log 色彩传递曲线" }
            if isLogByNameOrMeta { return "检测到 Log 色彩标记" }
            if isLogByPixels { return "检测到 Log 灰片画面特征" }
            return nil
        }()

        let displayLabel: String = {
            let parts = [make, model].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            if !parts.isEmpty { return parts.joined(separator: " ") }
            if let deviceKey, let pack = LUTCatalogManager.builtInDevicePacks.first(where: { $0.id == deviceKey }) {
                return pack.title
            }
            if let deviceKey { return deviceKey }
            return "未知设备"
        }()

        return DetectedMediaColorProfile(
            make: make,
            model: model,
            transferFunction: transfer,
            colorPrimaries: primaries,
            isLogFootage: isLog,
            detectedDeviceKey: deviceKey,
            displayDeviceLabel: displayLabel,
            logConfidenceReason: reason
        )
    }

    public static func classifyDeviceKey(combinedLower lower: String) -> String? {
        if lower.contains("pocket 4") || lower.contains("pocket4") || lower.contains("osmo pocket 4") || lower.contains("op-041") { return "dji-pocket4" }
        if lower.contains("pocket 3") || lower.contains("pocket3") || lower.contains("osmo pocket 3") || lower.contains("pp-101") { return "dji-pocket3" }
        if lower.contains("action 5") || lower.contains("action5") { return "dji-action5" }
        if lower.contains("action 4") || lower.contains("action4") { return "dji-action4" }
        if lower.contains("apple log") || lower.contains("applelog") || (lower.contains("iphone") && lower.contains("log")) { return "apple-log" }
        if lower.contains("dji") && (lower.contains("dlog") || lower.contains("d-log") || lower.contains("d_log")) { return "dji-pocket3" }
        if lower.contains("sony") || lower.contains("slog") || lower.contains("s-log") || lower.contains("fx3") || lower.contains("a7") { return "sony-slog3" }
        if lower.contains("fujifilm") || lower.contains("fuji") || lower.contains("f-log") || lower.contains("flog") { return "fujifilm-flog2" }
        if lower.contains("canon") || lower.contains("c-log") || lower.contains("clog") { return "canon-clog3" }
        if lower.contains("nikon") || lower.contains("n-log") || lower.contains("nlog") { return "nikon-nlog" }
        if lower.contains("panasonic") || lower.contains("lumix") || lower.contains("v-log") || lower.contains("vlog") { return "panasonic-vlog" }
        return nil
    }
}
