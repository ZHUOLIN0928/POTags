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

    /// 按 Apple Vision FeaturePrint 多原型距离将真实人脸聚类为 `PersonCluster`：
    /// - 默认阈值 `0.66`（支持用户调节），每簇维护最多 6 个多角度/光照原型避免同人碎片化；
    /// - 支持 `learnedMergeLinks`（用户手动合并后将双方原型融合，自动吸纳匹配碎片实现本地自更新）。
    public static func clusterFaces(
        _ samples: [DetectedFaceSample],
        distanceThreshold: Float = 0.60,
        learnedMergeLinks: [Set<String>] = []
    ) -> [PersonCluster] {
        guard !samples.isEmpty else { return [] }

        struct MutableCluster {
            var prototypes: [DetectedFaceSample]
            var bestCover: DetectedFaceSample
            var assetIds: [String]
            var seenAssets: Set<String>
            var faceRects: [String: FaceNormalizedRect]
        }

        let sorted = samples.sorted { $0.faceArea > $1.faceArea }
        var clusters: [MutableCluster] = []

        for sample in sorted {
            var bestClusterIdx: Int?
            var bestDistance: Float = distanceThreshold

            for (idx, cluster) in clusters.enumerated() {
                // 同图互斥约束（Cannot-Link）：同一张合照中的两张不同人脸绝不合并为同一人物
                if cluster.seenAssets.contains(sample.assetId) { continue }
                for proto in cluster.prototypes {
                    var dist: Float = .greatestFiniteMagnitude
                    if (try? sample.featurePrint.computeDistance(&dist, to: proto.featurePrint)) != nil,
                       dist < bestDistance {
                        bestDistance = dist
                        bestClusterIdx = idx
                    }
                }
            }

            if let idx = bestClusterIdx {
                if !clusters[idx].seenAssets.contains(sample.assetId) {
                    clusters[idx].seenAssets.insert(sample.assetId)
                    clusters[idx].assetIds.append(sample.assetId)
                }
                if clusters[idx].faceRects[sample.assetId] == nil {
                    clusters[idx].faceRects[sample.assetId] = sample.faceRect
                }
                if clusters[idx].prototypes.count < 6 && bestDistance > distanceThreshold * 0.45 {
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

        // 应用用户手动合并反馈：合并关联簇并融合其多原型，再做一轮跨簇自吸收
        for linkGroup in learnedMergeLinks where !linkGroup.isEmpty {
            let matchingIndices = clusters.indices.filter { !clusters[$0].seenAssets.isDisjoint(with: linkGroup) }
            guard matchingIndices.count >= 2, let anchor = matchingIndices.first else { continue }
            for idx in matchingIndices.dropFirst().reversed() {
                let merged = clusters.remove(at: idx)
                for aid in merged.assetIds where !clusters[anchor].seenAssets.contains(aid) {
                    clusters[anchor].seenAssets.insert(aid)
                    clusters[anchor].assetIds.append(aid)
                }
                for (aid, rect) in merged.faceRects where clusters[anchor].faceRects[aid] == nil {
                    clusters[anchor].faceRects[aid] = rect
                }
                for proto in merged.prototypes where clusters[anchor].prototypes.count < 10 {
                    clusters[anchor].prototypes.append(proto)
                }
                if merged.bestCover.faceArea > clusters[anchor].bestCover.faceArea {
                    clusters[anchor].bestCover = merged.bestCover
                }
            }
        }

        // 二次跨簇凝聚（多原型融合后将原本拆散的同人子簇自动并拢）
        var didMerge = true
        while didMerge && clusters.count > 1 {
            didMerge = false
            outer: for i in 0..<clusters.count {
                for j in (i + 1)..<clusters.count {
                    // 同图互斥约束：若两簇共同出现在同一张合照中，绝不自动合并
                    if !clusters[i].seenAssets.isDisjoint(with: clusters[j].seenAssets) { continue }
                    var minDist: Float = .greatestFiniteMagnitude
                    for p1 in clusters[i].prototypes {
                        for p2 in clusters[j].prototypes {
                            var d: Float = .greatestFiniteMagnitude
                            if (try? p1.featurePrint.computeDistance(&d, to: p2.featurePrint)) != nil, d < minDist {
                                minDist = d
                            }
                        }
                    }
                    if minDist < distanceThreshold * 0.96 {
                        let merged = clusters.remove(at: j)
                        for aid in merged.assetIds where !clusters[i].seenAssets.contains(aid) {
                            clusters[i].seenAssets.insert(aid)
                            clusters[i].assetIds.append(aid)
                        }
                        for (aid, rect) in merged.faceRects where clusters[i].faceRects[aid] == nil {
                            clusters[i].faceRects[aid] = rect
                        }
                        for proto in merged.prototypes where clusters[i].prototypes.count < 10 {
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
