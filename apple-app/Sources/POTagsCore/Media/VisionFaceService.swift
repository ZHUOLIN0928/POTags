import Foundation
import Vision
import CoreML
import ImageIO
import CoreGraphics

public struct FaceNormalizedRect: Codable, Sendable, Hashable {
    /// 左上角为原点的归一化坐标 (0...1)，直接用于 SwiftUI 头像裁剪居中对焦人脸
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct DetectedFaceSample: @unchecked Sendable {
    public let assetId: String
    public let faceRect: FaceNormalizedRect
    public let faceArea: Double
    let featurePrint: VNFeaturePrintObservation

    public func archivedFeaturePrintData() -> Data? {
        try? NSKeyedArchiver.archivedData(withRootObject: featurePrint, requiringSecureCoding: true)
    }

    public static func restore(
        assetId: String,
        faceRect: FaceNormalizedRect,
        faceArea: Double,
        archivedFeaturePrintData: Data
    ) -> DetectedFaceSample? {
        guard let obs = try? NSKeyedUnarchiver.unarchivedObject(
            ofClass: VNFeaturePrintObservation.self,
            from: archivedFeaturePrintData
        ) else {
            return nil
        }
        return DetectedFaceSample(
            assetId: assetId,
            faceRect: faceRect,
            faceArea: faceArea,
            featurePrint: obs
        )
    }
}

/// 原生 macOS Apple Vision 人脸检测与特征聚类引擎（100% 本地 ANE 加速，零下载，绝不使用假数据猜人）：
/// - `VNDetectFaceRectanglesRequest` 过滤无脸/风景/餐桌/截图，仅保留真实清晰人脸；
/// - `VNGenerateImageFeaturePrintRequest` 对裁剪后的人脸区域提取特征向量并按余弦距离聚合；
/// - 输出真实归一化 `FaceNormalizedRect` 供人物页圆形头像精准对焦人脸。
public struct VisionFaceService: Sendable {
    public init() {}

    public func detectFaces(assetId: String, filePath: String) async -> [DetectedFaceSample] {
        guard !Task.isCancelled else { return [] }
        let worker = Task.detached(priority: .background) { () -> [DetectedFaceSample] in
            guard !Task.isCancelled else { return [] }
            let url = URL(fileURLWithPath: filePath)
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }

            guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                return []
            }
            var opts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600
            ]
            if let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let pw = props[kCGImagePropertyPixelWidth] as? Int,
               let ph = props[kCGImagePropertyPixelHeight] as? Int,
               max(pw, ph) >= 4000 {
                opts[kCGImageSourceSubsampleFactor] = 2
            }
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, opts as CFDictionary) else {
                return []
            }
            guard !Task.isCancelled else { return [] }

            let faceRequest = VNDetectFaceRectanglesRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            do {
                try handler.perform([faceRequest])
            } catch {
                Self.assignCPUComputeDevice(to: faceRequest)
                do {
                    try handler.perform([faceRequest])
                } catch {
                    return []
                }
            }

            let faces = (faceRequest.results ?? [])
                .filter { obs in
                    let box = obs.boundingBox
                    let area = Double(box.width * box.height)
                    return obs.confidence >= 0.52 && area >= 0.0009 && box.width >= 0.022 && box.height >= 0.022
                }
                .sorted { lhs, rhs in
                    let lArea = lhs.boundingBox.width * lhs.boundingBox.height
                    let rArea = rhs.boundingBox.width * rhs.boundingBox.height
                    if abs(lArea - rArea) > 0.0005 { return lArea > rArea }
                    return lhs.confidence > rhs.confidence
                }
            guard !faces.isEmpty else { return [] }

            let imgW = CGFloat(cgImage.width)
            let imgH = CGFloat(cgImage.height)
            var samples: [DetectedFaceSample] = []

            for face in faces.prefix(32) {
                guard !Task.isCancelled else { break }
                let vb = face.boundingBox
                // Convert Vision bottom-left origin to top-left CGImage/SwiftUI coordinates
                let topY = max(0, 1.0 - vb.origin.y - vb.size.height)
                let normRect = FaceNormalizedRect(
                    x: Double(vb.origin.x),
                    y: Double(topY),
                    width: Double(vb.size.width),
                    height: Double(vb.size.height)
                )

                // Expand slightly around face for feature print extraction
                let padX = vb.width * 0.15
                let padY = vb.height * 0.15
                let cropX = max(0, (vb.origin.x - padX) * imgW)
                let cropY = max(0, (topY - padY) * imgH)
                let cropW = min(imgW - cropX, (vb.width + padX * 2) * imgW)
                let cropH = min(imgH - cropY, (vb.height + padY * 2) * imgH)
                let cropRect = CGRect(x: cropX, y: cropY, width: cropW, height: cropH).integral
                guard cropRect.width >= 20, cropRect.height >= 20,
                      let faceCrop = cgImage.cropping(to: cropRect) else {
                    continue
                }

                let fpRequest = VNGenerateImageFeaturePrintRequest()
                let fpHandler = VNImageRequestHandler(cgImage: faceCrop, options: [:])
                var fpOK = (try? fpHandler.perform([fpRequest])) != nil
                if !fpOK {
                    Self.assignCPUComputeDevice(to: fpRequest)
                    fpOK = (try? fpHandler.perform([fpRequest])) != nil
                }
                if fpOK, let observation = fpRequest.results?.first {
                    samples.append(
                        DetectedFaceSample(
                            assetId: assetId,
                            faceRect: normRect,
                            faceArea: Double(vb.width * vb.height),
                            featurePrint: observation
                        )
                    )
                }
            }
            return samples
        }

        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func assignCPUComputeDevice(to request: VNRequest) {
        if let cpu = (try? request.supportedComputeStageDevices)?[.main]?.first(where: {
            if case .cpu = $0 { return true }
            return false
        }) {
            request.setComputeDevice(cpu, for: .main)
        }
    }

    /// 离线兜底 Apple Vision FeaturePrint 聚类（当未下载 YuNet+SFace ONNX 人脸包时使用）：
    /// - 用全簇一致性（限制核心子原型数<=3 + 要求最远原型距离也在安全带内）替代易串人的单链接滚雪球；
    /// - 强制同图互斥（Cannot-Link）+ 支持负样本排斥表（`rejectedPairs`），移出错误人物后不再被吸回。
    public static func clusterFaces(
        _ samples: [DetectedFaceSample],
        distanceThreshold: Float = 0.56,
        learnedMergeLinks: [Set<String>] = [],
        rejectedAssetPairs: Set<String> = []
    ) -> [PersonCluster] {
        guard !samples.isEmpty else { return [] }

        func pairKey(_ a: String, _ b: String) -> String {
            a < b ? "\(a)|\(b)" : "\(b)|\(a)"
        }
        func hasRejectionConflict(_ aAssets: Set<String>, _ bAssets: Set<String>) -> Bool {
            guard !rejectedAssetPairs.isEmpty else { return false }
            for a in aAssets {
                for b in bAssets where rejectedAssetPairs.contains(pairKey(a, b)) {
                    return true
                }
            }
            return false
        }

        struct MutableCluster {
            var prototypes: [DetectedFaceSample]
            var bestCover: DetectedFaceSample
            var assetIds: [String]
            var seenAssets: Set<String>
            var faceRects: [String: FaceNormalizedRect]
        }

        let sorted = samples.sorted { $0.faceArea > $1.faceArea }
        var clusters: [MutableCluster] = []
        // 离线兜底默认收严 6%，并强制全簇一致性检验，防止不同人因相似背景串并
        let strictThreshold = min(distanceThreshold, 0.58)
        let maxAllowedWorstDist = strictThreshold * 1.18

        for sample in sorted {
            var bestClusterIdx: Int?
            var bestScore: Float = strictThreshold
            var secondScore: Float = .greatestFiniteMagnitude

            for (idx, cluster) in clusters.enumerated() {
                if cluster.seenAssets.contains(sample.assetId) { continue }
                if !rejectedAssetPairs.isEmpty && cluster.seenAssets.contains(where: { rejectedAssetPairs.contains(pairKey(sample.assetId, $0)) }) {
                    continue
                }
                var minDist: Float = .greatestFiniteMagnitude
                var maxDist: Float = 0
                var sumDist: Float = 0
                var validCount = 0
                for proto in cluster.prototypes {
                    var dist: Float = .greatestFiniteMagnitude
                    if (try? sample.featurePrint.computeDistance(&dist, to: proto.featurePrint)) != nil {
                        minDist = min(minDist, dist)
                        maxDist = max(maxDist, dist)
                        sumDist += dist
                        validCount += 1
                    }
                }
                guard validCount > 0 else { continue }
                let avgDist = sumDist / Float(validCount)
                // 核心防串人门控：禁止仅贴近某一个边缘原型而远离其余原型
                guard maxDist <= maxAllowedWorstDist else { continue }
                let combined = 0.55 * avgDist + 0.45 * minDist
                if combined < bestScore {
                    secondScore = bestScore
                    bestScore = combined
                    bestClusterIdx = idx
                } else if combined < secondScore {
                    secondScore = combined
                }
            }

            // Margin 保护：若两个候选人物非常接近，不冒险合并
            if let idx = bestClusterIdx, (secondScore - bestScore) >= 0.035 {
                if !clusters[idx].seenAssets.contains(sample.assetId) {
                    clusters[idx].seenAssets.insert(sample.assetId)
                    clusters[idx].assetIds.append(sample.assetId)
                }
                if clusters[idx].faceRects[sample.assetId] == nil {
                    clusters[idx].faceRects[sample.assetId] = sample.faceRect
                }
                if clusters[idx].prototypes.count < 3 && sample.faceArea >= 0.004 && bestScore > strictThreshold * 0.50 {
                    clusters[idx].prototypes.append(sample)
                }
                if sample.faceArea > clusters[idx].bestCover.faceArea {
                    clusters[idx].bestCover = sample
                }
            } else {
                clusters.append(
                    MutableCluster(
                        prototypes: [sample],
                        bestCover: sample,
                        assetIds: [sample.assetId],
                        seenAssets: [sample.assetId],
                        faceRects: [sample.assetId: sample.faceRect]
                    )
                )
            }
        }

        // 应用用户显式手动合并反馈（尊重负样本冲突）
        for linkGroup in learnedMergeLinks where !linkGroup.isEmpty {
            let matchingIndices = clusters.indices.filter { !clusters[$0].seenAssets.isDisjoint(with: linkGroup) }
            guard matchingIndices.count >= 2, let anchor = matchingIndices.first else { continue }
            for idx in matchingIndices.dropFirst().reversed() {
                if hasRejectionConflict(clusters[anchor].seenAssets, clusters[idx].seenAssets) { continue }
                let merged = clusters.remove(at: idx)
                for aid in merged.assetIds where !clusters[anchor].seenAssets.contains(aid) {
                    clusters[anchor].seenAssets.insert(aid)
                    clusters[anchor].assetIds.append(aid)
                }
                for (aid, rect) in merged.faceRects where clusters[anchor].faceRects[aid] == nil {
                    clusters[anchor].faceRects[aid] = rect
                }
                for proto in merged.prototypes where clusters[anchor].prototypes.count < 4 {
                    clusters[anchor].prototypes.append(proto)
                }
                if merged.bestCover.faceArea > clusters[anchor].bestCover.faceArea {
                    clusters[anchor].bestCover = merged.bestCover
                }
            }
        }

        // 保守全连接二次凝聚（所有原型两两距离均达标且无同图/负样本冲突才合并，杜绝单链接滚雪球）
        var didMerge = true
        let completeMergeMax = strictThreshold * 0.90
        while didMerge && clusters.count > 1 {
            didMerge = false
            outer: for i in 0..<clusters.count {
                for j in (i + 1)..<clusters.count {
                    if !clusters[i].seenAssets.isDisjoint(with: clusters[j].seenAssets) { continue }
                    if hasRejectionConflict(clusters[i].seenAssets, clusters[j].seenAssets) { continue }
                    var worstDist: Float = 0
                    var validPairs = 0
                    for p1 in clusters[i].prototypes {
                        for p2 in clusters[j].prototypes {
                            var d: Float = .greatestFiniteMagnitude
                            if (try? p1.featurePrint.computeDistance(&d, to: p2.featurePrint)) != nil {
                                worstDist = max(worstDist, d)
                                validPairs += 1
                            }
                        }
                    }
                    if validPairs > 0 && worstDist < completeMergeMax {
                        let merged = clusters.remove(at: j)
                        for aid in merged.assetIds where !clusters[i].seenAssets.contains(aid) {
                            clusters[i].seenAssets.insert(aid)
                            clusters[i].assetIds.append(aid)
                        }
                        for (aid, rect) in merged.faceRects where clusters[i].faceRects[aid] == nil {
                            clusters[i].faceRects[aid] = rect
                        }
                        for proto in merged.prototypes where clusters[i].prototypes.count < 4 {
                            clusters[i].prototypes.append(proto)
                        }
                        if merged.bestCover.faceArea > clusters[i].bestCover.faceArea {
                            clusters[i].bestCover = merged.bestCover
                        }
                        didMerge = true
                        break outer
                    }
                }
            }
        }

        // 保留全部真实识别到的人物簇（不再丢弃合照中仅出现 1 次的亲友），按出镜次数与人脸面积排序
        let chosen = clusters.sorted { lhs, rhs in
            if lhs.assetIds.count != rhs.assetIds.count {
                return lhs.assetIds.count > rhs.assetIds.count
            }
            return lhs.bestCover.faceArea > rhs.bestCover.faceArea
        }

        return chosen.enumerated().map { idx, cluster in
            let rect = cluster.bestCover.faceRect
            let rx = Int((rect.x * 1000).rounded())
            let ry = Int((rect.y * 1000).rounded())
            return PersonCluster(
                personId: "vision-person-\(cluster.bestCover.assetId)-\(rx)x\(ry)",
                name: "人物 \(idx + 1)",
                coverAssetId: cluster.bestCover.assetId,
                coverFaceRect: rect,
                assetIds: cluster.assetIds,
                faceRectsByAssetId: cluster.faceRects
            )
        }
    }
}
