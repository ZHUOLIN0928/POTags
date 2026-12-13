import Foundation

/// 单张照片的持久化 OCR 结果（`hasText == false` 亦落盘，重启不再重跑无字图）
public struct CachedOCREntry: Codable, Sendable, Equatable {
    public let hasText: Bool
    public let lines: [String]
    public let blocks: [VisionTextBlock]
    public let averageConfidence: Double
    public let fullText: String

    public init(result: VisionOCRResult) {
        self.hasText = !result.lines.isEmpty
        self.lines = result.lines
        self.blocks = result.blocks
        self.averageConfidence = result.averageConfidence
        self.fullText = result.fullText
    }

    public static let empty = CachedOCREntry(
        hasText: false,
        lines: [],
        blocks: [],
        averageConfidence: 0,
        fullText: ""
    )

    public init(hasText: Bool, lines: [String], blocks: [VisionTextBlock], averageConfidence: Double, fullText: String) {
        self.hasText = hasText
        self.lines = lines
        self.blocks = blocks
        self.averageConfidence = averageConfidence
        self.fullText = fullText
    }
}

/// 单张照片的持久化人脸特征记录（保存 `VNFeaturePrintObservation` 安全归档数据，重启零重算且支持滑块秒级重聚类）
public struct CachedFaceRecord: Codable, Sendable, Equatable {
    public let faceRect: FaceNormalizedRect
    public let faceArea: Double
    public let featurePrintData: Data

    public init(faceRect: FaceNormalizedRect, faceArea: Double, featurePrintData: Data) {
        self.faceRect = faceRect
        self.faceArea = faceArea
        self.featurePrintData = featurePrintData
    }
}

/// 单张照片的持久化用户标签、否决纠错与备注记录（重启不丢失）
public struct CachedUserTagRecord: Codable, Sendable, Equatable {
    public var tags: [String]
    public var rejectedTags: [String]
    public var note: String

    public init(tags: [String] = [], rejectedTags: [String] = [], note: String = "") {
        self.tags = tags
        self.rejectedTags = rejectedTags
        self.note = note
    }

    public var isEmpty: Bool {
        tags.isEmpty && rejectedTags.isEmpty && note.isEmpty
    }
}

public struct LocalAnalysisCacheSnapshot: Codable, Sendable {
    public static let currentFaceSchemaVersion = 2
    public static let currentQualitySchemaVersion = 2

    public var schemaVersion: Int
    public var faceSchemaVersion: Int
    public var qualitySchemaVersion: Int
    public var updatedAt: String
    public var ocrByFileKey: [String: CachedOCREntry]
    public var qualityByFileKey: [String: LocalMediaQualitySample]
    public var facesByFileKey: [String: [CachedFaceRecord]]
    public var ratingsByFileKey: [String: Int] = [:]
    public var userTagsByFileKey: [String: CachedUserTagRecord]
    public var qrPayloadsByFileKey: [String: [String]]

    public init(
        schemaVersion: Int = 1,
        faceSchemaVersion: Int = LocalAnalysisCacheSnapshot.currentFaceSchemaVersion,
        qualitySchemaVersion: Int = LocalAnalysisCacheSnapshot.currentQualitySchemaVersion,
        updatedAt: String = ISO8601DateFormatter().string(from: Date()),
        ocrByFileKey: [String: CachedOCREntry] = [:],
        qualityByFileKey: [String: LocalMediaQualitySample] = [:],
        facesByFileKey: [String: [CachedFaceRecord]] = [:],
        userTagsByFileKey: [String: CachedUserTagRecord] = [:],
        qrPayloadsByFileKey: [String: [String]] = [:]
    ) {
        self.schemaVersion = schemaVersion
        self.faceSchemaVersion = faceSchemaVersion
        self.qualitySchemaVersion = qualitySchemaVersion
        self.updatedAt = updatedAt
        self.ocrByFileKey = ocrByFileKey
        self.qualityByFileKey = qualityByFileKey
        self.facesByFileKey = facesByFileKey
        self.userTagsByFileKey = userTagsByFileKey
        self.qrPayloadsByFileKey = qrPayloadsByFileKey
    }

    enum CodingKeys: String, CodingKey {
        case ratingsByFileKey
        case schemaVersion, faceSchemaVersion, qualitySchemaVersion, updatedAt, ocrByFileKey, qualityByFileKey, facesByFileKey, userTagsByFileKey, qrPayloadsByFileKey
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decode(Int.self, forKey: .schemaVersion)
        let decodedFaceVer = try c.decodeIfPresent(Int.self, forKey: .faceSchemaVersion) ?? 1
        let decodedQualityVer = try c.decodeIfPresent(Int.self, forKey: .qualitySchemaVersion) ?? 1
        self.faceSchemaVersion = Self.currentFaceSchemaVersion
        self.qualitySchemaVersion = Self.currentQualitySchemaVersion
        self.updatedAt = try c.decode(String.self, forKey: .updatedAt)
        self.ocrByFileKey = try c.decodeIfPresent([String: CachedOCREntry].self, forKey: .ocrByFileKey) ?? [:]
        // 旧版 v1 画质缓存基于 256px 缩略图且误将暗/亮图判为模糊，升级 v2 自动重算画质，保留 OCR/人脸/标签
        if decodedQualityVer < Self.currentQualitySchemaVersion {
            self.qualityByFileKey = [:]
        } else {
            self.qualityByFileKey = try c.decodeIfPresent([String: LocalMediaQualitySample].self, forKey: .qualityByFileKey) ?? [:]
        }
        if decodedFaceVer < Self.currentFaceSchemaVersion {
            self.facesByFileKey = [:]
        } else {
            self.facesByFileKey = try c.decodeIfPresent([String: [CachedFaceRecord]].self, forKey: .facesByFileKey) ?? [:]
        }
        self.ratingsByFileKey = try c.decodeIfPresent([String: Int].self, forKey: .ratingsByFileKey) ?? [:]
        self.userTagsByFileKey = try c.decodeIfPresent([String: CachedUserTagRecord].self, forKey: .userTagsByFileKey) ?? [:]
        self.qrPayloadsByFileKey = try c.decodeIfPresent([String: [String]].self, forKey: .qrPayloadsByFileKey) ?? [:]
    }
}

/// 外置盘本地识别结果持久化缓存（OCR / 人脸特征 / 画质与重复哈希）：
/// - 按 `标准路径|字节大小|修改时间戳` 索引，文件未改动时重启 100% 命中缓存、零重复推理；
/// - 统一落盘至外置盘图库目录，绝不写入内置 256GB SSD，采用原子写入防中途强退损坏。
public actor LocalAnalysisCacheStore {
    public static let defaultCacheFileName = "local-analysis-cache-v1.json"

    private var fileURL: URL
    private var snapshot: LocalAnalysisCacheSnapshot = LocalAnalysisCacheSnapshot()
    private var loadedPath: String?
    private var isDirty: Bool = false
    private var memoizedFileKeys: [String: String] = [:]

    public static var defaultDirectoryPath: String {
        if let custom = ProcessInfo.processInfo.environment["POTAGS_LIBRARY_DIR"], !custom.isEmpty {
            return custom
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return appSupport?.appendingPathComponent("POTags/Library").path ?? NSTemporaryDirectory()
    }

    public init(directoryPath: String = LocalAnalysisCacheStore.defaultDirectoryPath) {
        let dir = URL(fileURLWithPath: directoryPath, isDirectory: true)
        self.fileURL = dir.appendingPathComponent(Self.defaultCacheFileName)
    }

    public func configure(directoryPath: String) async {
        let trimmed = directoryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveDir = trimmed.isEmpty
            ? Self.defaultDirectoryPath
            : trimmed
        let nextURL = URL(fileURLWithPath: effectiveDir, isDirectory: true)
            .appendingPathComponent(Self.defaultCacheFileName)
        if nextURL.path != fileURL.path {
            if isDirty {
                await flush()
            }
            fileURL = nextURL
            loadedPath = nil
            snapshot = LocalAnalysisCacheSnapshot()
            isDirty = false
        }
        ensureLoaded()
    }

    public func cacheFilePath() -> String {
        fileURL.path
    }

    /// 计算文件稳定指纹键：`standardizedPath|byteSize|mtimeSec`（读取失败时退回路径本身）
    public static func fileKey(for filePath: String) -> String {
        let std = URL(fileURLWithPath: filePath).standardizedFileURL.path
        if let attrs = try? FileManager.default.attributesOfItem(atPath: std) {
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = Int64((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
            return "\(std)|\(size)|\(mtime)"
        }
        return std
    }

    /// 离主线程批量解析文件路径指纹并跨任务共享缓存，消除启动时 3×N 次主线程同步 `stat()` 阻塞
    public func batchResolveFileKeys(for paths: [String]) async -> [String: String] {
        var resolved: [String: String] = [:]
        resolved.reserveCapacity(paths.count)
        var missing: [String] = []

        for path in paths {
            if let hit = memoizedFileKeys[path] {
                resolved[path] = hit
            } else {
                missing.append(path)
            }
        }

        if !missing.isEmpty {
            let uncached = missing
            let computed = await Task.detached(priority: .utility) { () -> [String: String] in
                var out: [String: String] = [:]
                out.reserveCapacity(uncached.count)
                for p in uncached {
                    out[p] = LocalAnalysisCacheStore.fileKey(for: p)
                }
                return out
            }.value
            for (k, v) in computed {
                memoizedFileKeys[k] = v
                resolved[k] = v
            }
        }
        return resolved
    }

    public func clearFileKeyMemo() {
        memoizedFileKeys.removeAll()
    }

    // MARK: - OCR Cache

    public func ocrEntry(for fileKey: String) -> CachedOCREntry? {
        ensureLoaded()
        return snapshot.ocrByFileKey[fileKey]
    }

    public func batchOCREntries(for fileKeys: [String]) -> [String: CachedOCREntry] {
        ensureLoaded()
        var hits: [String: CachedOCREntry] = [:]
        hits.reserveCapacity(min(fileKeys.count, snapshot.ocrByFileKey.count))
        for key in fileKeys {
            if let entry = snapshot.ocrByFileKey[key] {
                hits[key] = entry
            }
        }
        return hits
    }

    public func setOCREntry(_ entry: CachedOCREntry, for fileKey: String) {
        ensureLoaded()
        snapshot.ocrByFileKey[fileKey] = entry
        isDirty = true
    }

    public func clearOCR() async {
        ensureLoaded()
        snapshot.ocrByFileKey.removeAll()
        isDirty = true
        await flush()
    }

    // MARK: - Quality & Dedup Cache

    public func qualitySample(for fileKey: String, remappedAssetId: String) -> LocalMediaQualitySample? {
        ensureLoaded()
        guard let cached = snapshot.qualityByFileKey[fileKey] else { return nil }
        if cached.assetId == remappedAssetId { return cached }
        return LocalMediaQualitySample(
            assetId: remappedAssetId,
            dhash64: cached.dhash64,
            ahash64: cached.ahash64,
            sharpnessScore: cached.sharpnessScore,
            exposureScore: cached.exposureScore,
            overallScore: cached.overallScore,
            isBlurry: cached.isBlurry,
            blurReason: cached.blurReason,
            pixelArea: cached.pixelArea
        )
    }

    public func batchQualitySamples(for pairs: [(assetId: String, fileKey: String)]) -> [String: LocalMediaQualitySample] {
        ensureLoaded()
        var hits: [String: LocalMediaQualitySample] = [:]
        hits.reserveCapacity(min(pairs.count, snapshot.qualityByFileKey.count))
        for pair in pairs {
            guard let cached = snapshot.qualityByFileKey[pair.fileKey] else { continue }
            if cached.assetId == pair.assetId {
                hits[pair.assetId] = cached
            } else {
                hits[pair.assetId] = LocalMediaQualitySample(
                    assetId: pair.assetId,
                    dhash64: cached.dhash64,
                    ahash64: cached.ahash64,
                    sharpnessScore: cached.sharpnessScore,
                    exposureScore: cached.exposureScore,
                    overallScore: cached.overallScore,
                    isBlurry: cached.isBlurry,
                    blurReason: cached.blurReason,
                    pixelArea: cached.pixelArea
                )
            }
        }
        return hits
    }

    public func setQualitySample(_ sample: LocalMediaQualitySample, for fileKey: String) {
        ensureLoaded()
        snapshot.qualityByFileKey[fileKey] = sample
        isDirty = true
    }

    public func clearQuality() async {
        ensureLoaded()
        snapshot.qualityByFileKey.removeAll()
        isDirty = true
        await flush()
    }

    // MARK: - Face FeaturePrint Cache

    /// 返回 `nil` 表示该文件尚未检测过；返回空数组 `[]` 表示已检测且确认无人脸
    public func faceSamples(for fileKey: String, remappedAssetId: String) -> [DetectedFaceSample]? {
        ensureLoaded()
        guard let records = snapshot.facesByFileKey[fileKey] else { return nil }
        if records.isEmpty { return [] }
        let restored = records.compactMap { rec in
            DetectedFaceSample.restore(
                assetId: remappedAssetId,
                faceRect: rec.faceRect,
                faceArea: rec.faceArea,
                archivedFeaturePrintData: rec.featurePrintData
            )
        }
        // 若反序列化异常丢弃了全部样本，则按未命中处理以安全重算
        return restored.isEmpty ? nil : restored
    }

    public func batchFaceSamples(for pairs: [(assetId: String, fileKey: String)]) -> [String: [DetectedFaceSample]] {
        ensureLoaded()
        var hits: [String: [DetectedFaceSample]] = [:]
        hits.reserveCapacity(min(pairs.count, snapshot.facesByFileKey.count))
        for pair in pairs {
            guard let records = snapshot.facesByFileKey[pair.fileKey] else { continue }
            if records.isEmpty {
                hits[pair.assetId] = []
                continue
            }
            let restored = records.compactMap { rec in
                DetectedFaceSample.restore(
                    assetId: pair.assetId,
                    faceRect: rec.faceRect,
                    faceArea: rec.faceArea,
                    archivedFeaturePrintData: rec.featurePrintData
                )
            }
            if !restored.isEmpty {
                hits[pair.assetId] = restored
            }
        }
        return hits
    }

    public func setFaceSamples(_ samples: [DetectedFaceSample], for fileKey: String) {
        ensureLoaded()
        let records = samples.compactMap { sample -> CachedFaceRecord? in
            guard let data = sample.archivedFeaturePrintData() else { return nil }
            return CachedFaceRecord(
                faceRect: sample.faceRect,
                faceArea: sample.faceArea,
                featurePrintData: data
            )
        }
        snapshot.facesByFileKey[fileKey] = records
        isDirty = true
    }

    public func clearFaces() async {
        ensureLoaded()
        snapshot.facesByFileKey.removeAll()
        isDirty = true
        await flush()
    }

    // MARK: - QR Code Cache

    /// 返回 `nil` 表示尚未扫描过二维码；返回空数组 `[]` 表示已确认不含二维码
    public func batchQRPayloads(for pairs: [(assetId: String, fileKey: String)]) -> [String: [String]] {
        ensureLoaded()
        var hits: [String: [String]] = [:]
        for pair in pairs {
            if let list = snapshot.qrPayloadsByFileKey[pair.fileKey] {
                hits[pair.assetId] = list
            }
        }
        return hits
    }

    public func setQRPayloads(_ payloads: [String], for fileKey: String) {
        ensureLoaded()
        snapshot.qrPayloadsByFileKey[fileKey] = payloads
        isDirty = true
    }

    // MARK: - User Tags & Notes Cache

    public func userTagRecord(for fileKey: String) -> CachedUserTagRecord? {
        ensureLoaded()
        return snapshot.userTagsByFileKey[fileKey]
    }

    public func batchUserTagRecords(for pairs: [(assetId: String, fileKey: String)]) -> [String: CachedUserTagRecord] {
        ensureLoaded()
        var hits: [String: CachedUserTagRecord] = [:]
        for pair in pairs {
            if let rec = snapshot.userTagsByFileKey[pair.fileKey], !rec.isEmpty {
                hits[pair.assetId] = rec
            }
        }
        return hits
    }

    public func setUserTagRecord(_ record: CachedUserTagRecord, for fileKey: String) {
        ensureLoaded()
        if record.isEmpty {
            snapshot.userTagsByFileKey.removeValue(forKey: fileKey)
        } else {
            snapshot.userTagsByFileKey[fileKey] = record
        }
        isDirty = true
    }

    public func batchRatings(for pairs: [(assetId: String, fileKey: String)]) -> [String: Int] {
        ensureLoaded()
        var hits: [String: Int] = [:]
        for pair in pairs {
            if let rating = snapshot.ratingsByFileKey[pair.fileKey], (0...5).contains(rating) {
                hits[pair.assetId] = rating
            }
        }
        return hits
    }

    /// Persist a mirror in one flush, not one rewrite of the full analysis cache per photo.
    public func storeManualEdits(
        directory: String, ratings: [String: Int], records: [String: CachedUserTagRecord]
    ) async {
        let expected = URL(fileURLWithPath: directory, isDirectory: true).standardizedFileURL
        guard fileURL.deletingLastPathComponent().standardizedFileURL.path == expected.path else { return }
        ensureLoaded()
        for (key, rating) in ratings where (0...5).contains(rating) {
            snapshot.ratingsByFileKey[key] = rating
            isDirty = true
        }
        for (key, record) in records { setUserTagRecord(record, for: key) }
        await flush()
    }

    // MARK: - Persistence

    public func flush() async {
        guard isDirty else { return }
        snapshot.updatedAt = ISO8601DateFormatter().string(from: Date())
        let snapshotCopy = snapshot
        let targetURL = fileURL
        isDirty = false

        let succeeded = await Task.detached(priority: .utility) { () -> Bool in
            let dir = targetURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            guard let data = try? encoder.encode(snapshotCopy) else { return false }
            do {
                try data.write(to: targetURL, options: [.atomic])
                return true
            } catch {
                return false
            }
        }.value

        if !succeeded {
            isDirty = true
        }
    }

    private func ensureLoaded() {
        guard loadedPath != fileURL.path else { return }
        loadedPath = fileURL.path
        guard FileManager.default.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode(LocalAnalysisCacheSnapshot.self, from: data),
              decoded.schemaVersion == 1 else {
            snapshot = LocalAnalysisCacheSnapshot()
            return
        }
        snapshot = decoded
    }
}
