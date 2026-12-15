import Foundation
import CoreGraphics
import ImageIO

/// 单张本地图片的感知哈希、锐度与曝光分析样本（纯 CoreGraphics + ImageIO 本地计算）
public struct LocalMediaQualitySample: Codable, Sendable, Equatable {
    public let assetId: String
    public let dhash64: UInt64
    public let ahash64: UInt64
    public let sharpnessScore: Double
    public let exposureScore: Double
    public let overallScore: Double
    public let isBlurry: Bool
    public let blurReason: String
    public let pixelArea: Int

    public init(
        assetId: String,
        dhash64: UInt64,
        ahash64: UInt64,
        sharpnessScore: Double,
        exposureScore: Double,
        overallScore: Double,
        isBlurry: Bool,
        blurReason: String,
        pixelArea: Int
    ) {
        self.assetId = assetId
        self.dhash64 = dhash64
        self.ahash64 = ahash64
        self.sharpnessScore = sharpnessScore
        self.exposureScore = exposureScore
        self.overallScore = overallScore
        self.isBlurry = isBlurry
        self.blurReason = blurReason
        self.pixelArea = pixelArea
    }
}

/// 本地真实画质评估（1024px 主体对焦平面多尺度锐度 + 曝光分布）与感知哈希（dHash + aHash）重复照片聚类服务。
/// 关键原则：
/// 1. 在 1024px 而非 256px 缩略图上做锐度评估，防止高倍降采样把真实失焦/手抖拖影抹平；
/// 2. 采用 6×6 空间分块 + 最高锐度前 25% 主体焦平面 + 1024px/512px 双尺度高频增益比，
///    精准识别真正失焦/手抖模糊片，绝不误杀浅景深虚化人像或极简画面；
/// 3. 暗光/亮调照片仅影响曝光分，绝不误归入「模糊照片」。
public struct LocalQualityDedupService: Sendable {
    public static let severeBlurSharpnessThreshold: Double = 42.0
    public static let defocusSharpnessCeiling: Double = 135.0
    public static let defocusFineToCoarseRatio: Double = 0.36
    public static let nearDuplicateMaxHamming: Int = 8
    @available(*, deprecated, message: "A perceptual distance cannot establish file equality.")
    public static let exactDuplicateMaxHamming: Int = 2

    public init() {}

    /// 异步解码 1024px 清晰分析图，计算真实焦点锐度、多尺度失焦比、曝光指标与 dHash/aHash。
    public func analyzeImage(assetId: String, filePath: String) async -> LocalMediaQualitySample? {
        guard !Task.isCancelled else { return nil }
        let worker = Task.detached(priority: .background) { () -> LocalMediaQualitySample? in
            guard !Task.isCancelled else { return nil }
            let url = URL(fileURLWithPath: filePath)
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }

            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else {
                return nil
            }

            var originalPixelArea = 0
            var thumbOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1024
            ]
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let pw = props[kCGImagePropertyPixelWidth] as? Int,
               let ph = props[kCGImagePropertyPixelHeight] as? Int,
               pw > 0, ph > 0 {
                originalPixelArea = pw * ph
                if max(pw, ph) >= 4096 {
                    thumbOptions[kCGImageSourceSubsampleFactor] = 2
                }
            }

            guard !Task.isCancelled else { return nil }
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOptions as CFDictionary) else {
                return nil
            }

            let pixelArea = originalPixelArea > 0 ? originalPixelArea : (cgImage.width * cgImage.height)
            guard let dhash64 = Self.computeDHash64(cgImage),
                  let ahash64 = Self.computeAHash64(cgImage),
                  let (sharpnessScore, exposureScore, exposureFlag, isFocusBlurry) = FocusSharpnessAnalyzer.analyze(cgImage) else {
                return nil
            }

            let blurReason: String
            if isFocusBlurry {
                blurReason = "motion_or_defocus"
            } else if exposureFlag == "underexposed" {
                blurReason = "underexposed"
            } else if exposureFlag == "overexposed" {
                blurReason = "overexposed"
            } else {
                blurReason = "none"
            }

            // 「模糊照片」仅纳入真正失焦或手抖拖影的照片，绝不把清晰夜景或高亮白底误判为模糊
            let isBlurry = isFocusBlurry
            let normSharp = min(1.0, max(0.0, sharpnessScore / 260.0))
            let overallScore = min(1.0, max(0.0, normSharp * 0.72 + exposureScore * 0.28))

            return LocalMediaQualitySample(
                assetId: assetId,
                dhash64: dhash64,
                ahash64: ahash64,
                sharpnessScore: sharpnessScore,
                exposureScore: exposureScore,
                overallScore: overallScore,
                isBlurry: isBlurry,
                blurReason: blurReason,
                pixelArea: pixelArea
            )
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    /// 汇总全库样本并生成与后端 100% 字段对齐的 `quality_score` 与 `phash` 信号字典。
    public static func buildSignals(from samples: [LocalMediaQualitySample]) -> [String: [AssetSignal]] {
        guard !samples.isEmpty else { return [:] }

        var signalsByAssetId: [String: [AssetSignal]] = [:]
        signalsByAssetId.reserveCapacity(samples.count)

        for sample in samples {
            signalsByAssetId[sample.assetId] = [makeQualitySignal(for: sample)]
        }

        let informativeIndices = samples.indices.filter { idx in
            let s = samples[idx]
            return isInformativeHash(s.dhash64) && isInformativeHash(s.ahash64)
        }
        guard informativeIndices.count >= 2 else { return signalsByAssetId }

        var parent = Array(0..<samples.count)
        func findRoot(_ x: Int) -> Int {
            var cur = x
            while parent[cur] != cur {
                parent[cur] = parent[parent[cur]]
                cur = parent[cur]
            }
            return cur
        }
        func unite(_ a: Int, _ b: Int) {
            let ra = findRoot(a)
            let rb = findRoot(b)
            if ra != rb {
                parent[rb] = ra
            }
        }

        // 鸽巢多段索引（64 位拆 9 段：8×7 bit + 1×8 bit），对 dDist <= 8 保证 100% 零漏召回
        var buckets: [[Int: [Int]]] = Array(repeating: [:], count: 9)
        for idx in informativeIndices {
            let d = samples[idx].dhash64
            for band in 0..<9 {
                let key = bandKey(d, band: band)
                if let peers = buckets[band][key] {
                    for peerIdx in peers {
                        let dDist = (d ^ samples[peerIdx].dhash64).nonzeroBitCount
                        guard dDist <= nearDuplicateMaxHamming else { continue }
                        let aDist = (samples[idx].ahash64 ^ samples[peerIdx].ahash64).nonzeroBitCount
                        if aDist <= nearDuplicateMaxHamming {
                            unite(idx, peerIdx)
                        }
                    }
                }
                buckets[band][key, default: []].append(idx)
            }
        }

        var groupsByRoot: [Int: [Int]] = [:]
        for idx in informativeIndices {
            groupsByRoot[findRoot(idx), default: []].append(idx)
        }

        for (_, memberIndices) in groupsByRoot where memberIndices.count >= 2 {
            let members = memberIndices.map { samples[$0] }
            let groupId = makeStableGroupId(for: members)
            let groupSize = members.count

            let keeper = members.max(by: { lhs, rhs in
                if lhs.isBlurry != rhs.isBlurry { return lhs.isBlurry }
                let lr = rankScore(lhs)
                let rr = rankScore(rhs)
                if lr != rr { return lr < rr }
                if lhs.pixelArea != rhs.pixelArea { return lhs.pixelArea < rhs.pixelArea }
                if lhs.sharpnessScore != rhs.sharpnessScore { return lhs.sharpnessScore < rhs.sharpnessScore }
                return lhs.assetId > rhs.assetId
            }) ?? members[0]

            let maxArea = members.map(\.pixelArea).max() ?? keeper.pixelArea
            let maxSharp = members.map(\.sharpnessScore).max() ?? keeper.sharpnessScore
            let keepReason: String = {
                let others = members.filter { $0.assetId != keeper.assetId }
                if others.contains(where: { $0.isBlurry == keeper.isBlurry && rankScore($0) == rankScore(keeper) }) {
                    return "综合评分并列，建议对比细节"
                }
                if !keeper.isBlurry && others.allSatisfy({ $0.isBlurry }) {
                    return "其他画面可能失焦或曝光异常"
                }
                let isTopArea = keeper.pixelArea == maxArea && members.contains(where: { $0.pixelArea < maxArea })
                let isTopSharp = keeper.sharpnessScore == maxSharp && members.contains(where: { $0.sharpnessScore < maxSharp })
                if isTopArea && isTopSharp { return "highest_quality" }
                if isTopArea { return "highest_resolution" }
                if isTopSharp { return "sharpest" }
                if others.allSatisfy({ $0.exposureScore < keeper.exposureScore }) { return "曝光评分最高" }
                return "highest_quality"
            }()

            for member in members {
                var bestCombined = 128
                for peer in members where peer.assetId != member.assetId {
                    let dDist = (member.dhash64 ^ peer.dhash64).nonzeroBitCount
                    let aDist = (member.ahash64 ^ peer.ahash64).nonzeroBitCount
                    let combined = dDist + aDist
                    if combined < bestCombined {
                        bestCombined = combined
                    }
                }
                let similarity = max(0.85, min(1.0, 1.0 - Double(bestCombined) / 128.0))
                let isKeeper = member.assetId == keeper.assetId

                let phashSignal = makePhashSignal(
                    sample: member,
                    groupId: groupId,
                    similarity: similarity,
                    groupSize: groupSize,
                    recommendedKeep: isKeeper,
                    keepReason: isKeeper ? keepReason : nil
                )
                signalsByAssetId[member.assetId, default: []].append(phashSignal)
            }
        }

        return signalsByAssetId
    }

    // MARK: - Signal Builders

    private static func makeQualitySignal(for sample: LocalMediaQualitySample) -> AssetSignal {
        let isLowQuality = sample.isBlurry || sample.overallScore < 0.32
        let sharpnessRounded = (sample.sharpnessScore * 10.0).rounded() / 10.0
        let exposureRounded = (sample.exposureScore * 100.0).rounded() / 100.0
        let overallRounded = (sample.overallScore * 100.0).rounded() / 100.0
        let summary = sample.isBlurry
            ? String(format: "画面模糊或曝光异常 (锐度 %.1f)", sharpnessRounded)
            : String(format: "画质清晰 (锐度 %.1f)", sharpnessRounded)

        return AssetSignal(
            signalId: "signal-\(sample.assetId)-quality",
            signalType: "quality_score",
            extractorName: "potags_local_quality",
            extractorVersion: "1",
            confidence: overallRounded,
            textSummary: summary,
            payloadJson: .object([
                "sharpness_score": .number(sharpnessRounded),
                "exposure_score": .number(exposureRounded),
                "overall_score": .number(overallRounded),
                "is_blurry": .bool(sample.isBlurry),
                "is_low_quality": .bool(isLowQuality),
                "blur_reason": .string(sample.blurReason)
            ])
        )
    }

    private static func makePhashSignal(
        sample: LocalMediaQualitySample,
        groupId: String,
        similarity: Double,
        groupSize: Int,
        recommendedKeep: Bool,
        keepReason: String?
    ) -> AssetSignal {
        let simRounded = (similarity * 1000.0).rounded() / 1000.0
        // Local hashes describe visual similarity, not byte identity.
        let kindLabel = "相似画面"
        let summary = "重复组 #\(groupId) (\(kindLabel) · \(groupSize) 张)"
        var payload: [String: JSONValue] = [
            "phash_hex": .string(String(format: "%016llx", sample.ahash64)),
            "dhash_hex": .string(String(format: "%016llx", sample.dhash64)),
            "is_duplicate": .bool(true),
            "group_id": .string(groupId),
            "duplicate_kind": .string("near"),
            "match_basis": .string("visual"),
            "similarity": .number(simRounded),
            "group_size": .number(Double(groupSize)),
            "recommended_keep": .bool(recommendedKeep)
        ]
        payload["keep_reason"] = keepReason.map { .string($0) } ?? .null

        return AssetSignal(
            signalId: "signal-\(sample.assetId)-phash",
            signalType: "phash",
            extractorName: "potags_local_dedup",
            extractorVersion: "2",
            confidence: simRounded,
            textSummary: summary,
            payloadJson: .object(payload)
        )
    }

    // MARK: - CoreGraphics Image Math

    private static func computeDHash64(_ image: CGImage) -> UInt64? {
        guard let pixels = FocusSharpnessAnalyzer.renderGrayscale(image, width: 9, height: 8) else { return nil }
        var hash: UInt64 = 0
        var bit = 0
        for row in 0..<8 {
            let offset = row * 9
            for col in 0..<8 {
                if pixels[offset + col] > pixels[offset + col + 1] {
                    hash |= (1 << bit)
                }
                bit += 1
            }
        }
        return hash
    }

    private static func computeAHash64(_ image: CGImage) -> UInt64? {
        guard let pixels = FocusSharpnessAnalyzer.renderGrayscale(image, width: 8, height: 8) else { return nil }
        var sum = 0
        for p in pixels { sum += Int(p) }
        let mean = Double(sum) / 64.0
        var hash: UInt64 = 0
        for i in 0..<64 {
            if Double(pixels[i]) >= mean {
                hash |= (1 << i)
            }
        }
        return hash
    }

    public static func analyzeFocusSharpnessAndExposure(_ image: CGImage) -> (Double, Double, String, Bool)? {
        FocusSharpnessAnalyzer.analyze(image)
    }

    private static func isInformativeHash(_ hash: UInt64) -> Bool {
        let ones = hash.nonzeroBitCount
        return ones >= 4 && ones <= 60
    }

    private static func bandKey(_ hash: UInt64, band: Int) -> Int {
        if band < 8 {
            return Int((hash >> (band * 7)) & 0x7F)
        }
        return Int((hash >> 56) & 0xFF)
    }

    private static func rankScore(_ sample: LocalMediaQualitySample) -> Double {
        let mp = min(2.0, max(0.0, Double(sample.pixelArea) / 12_000_000.0))
        let sharp = min(2.0, max(0.0, sample.sharpnessScore / 200.0))
        return mp * 0.40 + sharp * 0.45 + sample.exposureScore * 0.15
    }

    private static func makeStableGroupId(for members: [LocalMediaQualitySample]) -> String {
        let joined = members.map(\.assetId).sorted().joined(separator: "|")
        var hash: UInt32 = 2_166_136_261
        for byte in joined.utf8 {
            hash ^= UInt32(byte)
            hash = hash &* 16_777_619
        }
        return String(format: "dup-%08x", hash)
    }
}
