import Foundation

/// v0.5 默认本地交互引擎：
/// - 完整实现 `POTagsBackendClient` 全部 16 个协议方法；
/// - 支持双模式数据源：① 严格只读扫描本地真实照片目录（如 test-media/）；② 载入冻结的 Golden Fixtures；
/// - 内置完整状态机：拔盘离线模拟、自定义相簿管理、收藏与评分、可逆多库合并/拆库、跨设备导出与重映射、
///   4 种导出模式与解密恢复、以及受 `JobPolicy` 驱动的真实可动态推进任务队列。
public actor LocalInteractiveBackend: POTagsBackendClient {
    public static let defaultTestMediaPath: String = {
        if let env = ProcessInfo.processInfo.environment["POTAGS_TEST_MEDIA"], !env.isEmpty {
            return env
        }
        return FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first?.path
            ?? "\(NSHomeDirectory())/Pictures"
    }()
    public static let defaultFixturesDir: String = {
        if let env = ProcessInfo.processInfo.environment["POTAGS_FIXTURES_DIR"], !env.isEmpty {
            return env
        }
        let cwd = FileManager.default.currentDirectoryPath
        let candidates = [
            "\(cwd)/contracts/fixtures",
            "\(cwd)/../contracts/fixtures",
            URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("contracts/fixtures").path
        ]
        return candidates.first(where: { FileManager.default.fileExists(atPath: $0) }) ?? candidates[0]
    }()

    let startedAt = Date()
    let scanner = LocalMediaScanner()

    var activeLibraryId: String = "lib-0001-main"
    var activeLibraryName: String = "主记忆库"
    var activeLibraryDbDir: String = LocalAnalysisCacheStore.defaultDirectoryPath

    var assetsById: [String: AssetSummary] = [:]
    var assetOrder: [String] = []
    var searchCorpusByAssetId: [String: String] = [:]
    var assetFileURLById: [String: String] = [:]
    var assetLiveVideoURLById: [String: String] = [:]
    var assetRootById: [String: String] = [:]
    var people: [PersonCluster] = []

    var watchRoots: [WatchRootInfo] = []
    var removedRootIds: Set<String> = []
    var activeMountTasks: [String: Task<Void, Never>] = [:]
    var attachedLibraries: [AttachedLibraryInfo] = []
    var userAlbums: [AlbumSummary] = []
    var albumMembers: [String: Set<String>] = [:]

    var globalPolicy: JobPolicy = .idleOnly
    var jobs: [BackgroundJob] = []
    var resourceBudget = ResourceBudget(memoryFootprintMb: 118, externalCacheUsedMb: 42, onAcPower: true)
    var taskLogs: [TaskLogEntry] = []

    private var sequenceCounter: Int = 100
    var pendingHashCursor: Int = 0
    var personNameOverrides: [String: String] = [:]
    var hiddenPersonIds: Set<String> = []
    var favoritePersonIds: Set<String> = []
    var vaultedAssetIds: Set<String> = []
    var localVaultPassphrase: String? = nil
    var localVaultLocked: Bool = true
    var localVaultTouchIdEnabled: Bool = false
    var localVaultAutoLockSecs: Int = 600
    private let cachedISOFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    private let cachedTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    public init() {}

    // MARK: - Bootstrap Modes (Golden Fixtures vs Real Read-Only Local Directory)

    public func loadGoldenFixtures(from directoryPath: String = LocalInteractiveBackend.defaultFixturesDir) throws {
        let dirURL = URL(fileURLWithPath: directoryPath, isDirectory: true)
        let decoder = JSONDecoder()

        let assetsData = try Data(contentsOf: dirURL.appendingPathComponent("sample_assets.json"))
        let albumsData = try Data(contentsOf: dirURL.appendingPathComponent("sample_albums.json"))
        let jobsData = try Data(contentsOf: dirURL.appendingPathComponent("sample_jobs.json"))

        let assetsPayload = try decoder.decode(AssetsFixturePayload.self, from: assetsData)
        let albumsPayload = try decoder.decode(AlbumsFixturePayload.self, from: albumsData)
        let jobsPayload = try decoder.decode(JobsFixturePayload.self, from: jobsData)

        activeLibraryId = assetsPayload.libraryId
        activeLibraryName = "内置资料库"
        assetsById.removeAll()
        assetOrder.removeAll()
        searchCorpusByAssetId.removeAll()
        assetFileURLById.removeAll()
        assetLiveVideoURLById.removeAll()
        assetRootById.removeAll()
        people.removeAll()
        personNameOverrides.removeAll()
        hiddenPersonIds.removeAll()
        favoritePersonIds.removeAll()
        pendingHashCursor = 0

        watchRoots = [
            WatchRootInfo(
                rootId: "root-main-local",
                originLibraryId: "lib-0001-main",
                displayName: "本机主相册目录",
                absPath: "\(NSHomeDirectory())/Pictures/Main-Library",
                isOnline: true,
                assetCount: 3,
                autoIngestNew: true
            ),
            WatchRootInfo(
                rootId: "root-ext-archive",
                originLibraryId: "lib-0002-external-hdd-archive",
                displayName: "外置归档硬盘（已拔出示例）",
                absPath: "/Volumes/Archive-HDD/2025-Hangzhou",
                isOnline: false,
                assetCount: 1,
                autoIngestNew: true
            )
        ]

        attachedLibraries = [
            AttachedLibraryInfo(
                libraryId: "lib-0002-external-hdd-archive",
                name: "外置归档硬盘库（2025）",
                sourceDbPath: "/Volumes/Archive-HDD/potags-archive.db",
                mergedAt: "2026-12-12T09:50:00Z",
                assetCount: 1,
                albumCount: 1
            )
        ]

        for item in assetsPayload.items {
            var enriched = item
            if enriched.assetId == assetsPayload.items.first?.assetId,
               !(enriched.signals ?? []).contains(where: { $0.signalType == "person_tag" }) {
                var sigs = enriched.signals ?? []
                sigs.append(
                    AssetSignal(
                        signalId: "fixture-person-01",
                        signalType: "person_tag",
                        extractorName: "potags_fixture_seed",
                        extractorVersion: "1.0.0",
                        confidence: 0.99,
                        textSummary: "灏灏",
                        payloadJson: .object(["names": .array([.string("灏灏")])])
                    )
                )
                enriched.signals = sigs
            }
            assetsById[enriched.assetId] = enriched
            assetOrder.append(enriched.assetId)
            let mappedRoot = enriched.originLibraryId == "lib-0002-external-hdd-archive"
                ? "root-ext-archive"
                : "root-main-local"
            assetRootById[enriched.assetId] = mappedRoot
        }
        rebuildPeopleClusters()

        userAlbums = albumsPayload.userAlbums
        albumMembers = [
            "album-2026-summer": Set([assetsPayload.items.first?.assetId].compactMap { $0 }),
            "album-hangzhou-merged": Set(
                assetsPayload.items
                    .filter { $0.originLibraryId == "lib-0002-external-hdd-archive" }
                    .map(\.assetId)
            )
        ]

        globalPolicy = jobsPayload.globalPolicy
        jobs = jobsPayload.jobs
        resourceBudget = jobsPayload.resourceBudget ?? ResourceBudget(memoryFootprintMb: 142, externalCacheUsedMb: 318, onAcPower: true)
        taskLogs = [
            TaskLogEntry(timestamp: nowTimeString(), jobId: "job-001", message: "已加载 v1.0.0 已载入内置资料")
        ]
    }

    public func loadLocalDirectories(
        libraryName: String,
        dbDir: String,
        rootPaths: [String],
        onBatchReady: (@Sendable () -> Void)? = nil,
        onProgress: (@Sendable (Int, Int, Int, Int) -> Void)? = nil
    ) async -> LibraryCreateResult {
        activeLibraryId = "lib-local-\(nextSeq())"
        activeLibraryName = libraryName.isEmpty ? "我的记忆库" : libraryName
        activeLibraryDbDir = dbDir

        assetsById.removeAll()
        assetOrder.removeAll()
        searchCorpusByAssetId.removeAll()
        assetFileURLById.removeAll()
        assetLiveVideoURLById.removeAll()
        assetRootById.removeAll()
        watchRoots.removeAll()
        attachedLibraries.removeAll()
        people.removeAll()
        personNameOverrides.removeAll()
        hiddenPersonIds.removeAll()
        favoritePersonIds.removeAll()
        pendingHashCursor = 0
        userAlbums = [
            AlbumSummary(
                albumId: "album-curated-picks",
                originLibraryId: activeLibraryId,
                title: "精选留档",
                albumKind: .userManual,
                systemSymbol: "photo.stack",
                assetCount: 0
            )
        ]
        albumMembers = ["album-curated-picks": []]
        taskLogs.removeAll()

        var rootIds: [String] = []
        let loading = activeLibraryId
        var seen = Set<String>()
        for path in rootPaths {
            let url = LocalScanIndex.canonical(URL(fileURLWithPath: path))
            guard seen.insert(url.path).inserted else { continue }
            let rootId = "root-\(nextSeq())"
            let scanned = await scanner.scanDirectoryReadOnly(
                rootURL: url,
                rootId: rootId,
                libraryId: loading,
                indexDirectory: dbDir,
                onBatch: makeStreamingBatchHandler(rootId: rootId, expectedLibraryId: loading, onBatchReady: onBatchReady),
                onProgress: onProgress
            )
            guard loading == activeLibraryId, !Task.isCancelled else {
                return LibraryCreateResult(libraryId: loading, watchRootIds: [], initialScanJobId: "job-quick-scan")
            }
            rootIds.append(rootId)
            let added = registerScanned(scanned, rootId: rootId)
            if !added.isEmpty {
                assetOrder.append(contentsOf: added)
            }
            let rootAssetCount = assetRootById.values.filter { $0 == rootId }.count
            watchRoots.append(WatchRootInfo(
                rootId: rootId, originLibraryId: loading, displayName: url.lastPathComponent, absPath: url.path,
                isOnline: FileManager.default.fileExists(atPath: url.path), assetCount: rootAssetCount, autoIngestNew: true
            ))
            appendLog("只读索引：\(url.lastPathComponent) 共 \(rootAssetCount) 项媒体资产", jobId: "job-scan")
        }
        rebuildPeopleClusters()

        let totalCount = assetOrder.count
        let nowISO = isoNow()
        // Opening the index is not equivalent to verifying a file's hash.
        let blakeProcessed = assetsById.values.lazy.filter { $0.hashState == .verified }.count
        let aiProcessed = assetsById.values.lazy.filter { $0.aiProvenanceKind != .unknown }.count
        let firstPendingName = assetOrder.first.flatMap { assetsById[$0]?.primaryFilename } ?? "准备就绪"

        let photoCount = assetOrder.reduce(0) { acc, id in acc + (assetsById[id]?.mediaKind == .video ? 0 : 1) }
        let videoCount = totalCount - photoCount
        jobs = buildInitialLocalJobs(
            totalCount: totalCount,
            photoCount: photoCount,
            videoCount: videoCount,
            blakeProcessed: blakeProcessed,
            aiProcessed: aiProcessed,
            firstPendingName: firstPendingName,
            policy: globalPolicy,
            nowISO: nowISO
        )

        let snap = SystemResourceMetrics.sample()
        resourceBudget = ResourceBudget(
            memoryFootprintMb: snap.processFootprintMB,
            externalCacheUsedMb: max(12, ThumbnailCache.shared.diskCacheUsageMB()),
            onAcPower: snap.onACPower,
            cpuUsagePct: snap.systemCPUUsagePct,
            availableMemoryPct: snap.availableMemoryPct
        )

        return LibraryCreateResult(
            libraryId: activeLibraryId,
            watchRootIds: rootIds,
            initialScanJobId: "job-quick-scan"
        )
    }

    func registerScanned(_ scanned: [LocalMediaScanner.ScannedAsset], rootId: String) -> [String] {
        var inserted: [String] = []
        inserted.reserveCapacity(scanned.count)
        let registeredPaths = Set(assetFileURLById.values)
        for item in scanned where assetsById[item.summary.assetId] == nil && !registeredPaths.contains(item.primaryAbsPath) {
            var enriched = item.summary
            if enriched.assetId.hasPrefix("temp:qh_") { applySeedMetadataIfMatched(&enriched) }
            assetsById[enriched.assetId] = enriched
            inserted.append(enriched.assetId)
            assetFileURLById[enriched.assetId] = item.primaryAbsPath
            assetLiveVideoURLById[enriched.assetId] = item.liveVideoAbsPath
            assetRootById[enriched.assetId] = rootId
        }
        return inserted
    }

    private func applySeedMetadataIfMatched(_ asset: inout AssetSummary) {
        guard let seed = RealMediaSeedMetadata.byFilename[asset.primaryFilename] else { return }
        if let loc = seed.locationLabel, asset.locationLabel == nil {
            asset.locationLabel = loc
        }
        var sigs = asset.signals ?? []
        if !seed.people.isEmpty {
            sigs.append(
                AssetSignal(
                    signalId: "seed-person-\(asset.primaryFilename)",
                    signalType: "person_tag",
                    extractorName: "potags_multimodal_seed",
                    extractorVersion: "0.5.0",
                    confidence: 0.99,
                    textSummary: seed.people.joined(separator: "、"),
                    payloadJson: .object(["names": .array(seed.people.map { .string($0) })])
                )
            )
        }
        if !seed.sceneTags.isEmpty {
            sigs.append(
                AssetSignal(
                    signalId: "seed-scene-\(asset.primaryFilename)",
                    signalType: "scene_tag",
                    extractorName: "potags_multimodal_seed",
                    extractorVersion: "0.5.0",
                    confidence: 0.97,
                    textSummary: seed.sceneTags.joined(separator: "、"),
                    payloadJson: .object(["tags": .array(seed.sceneTags.map { .string($0) })])
                )
            )
        }
        if let ocr = seed.ocrText, !ocr.isEmpty {
            sigs.append(
                AssetSignal(
                    signalId: "seed-ocr-\(asset.primaryFilename)",
                    signalType: "ocr_text",
                    extractorName: "apple_vision_ocr",
                    extractorVersion: "macOS27",
                    confidence: 0.98,
                    textSummary: ocr,
                    payloadJson: .object(["lines": .array([.string(ocr)])])
                )
            )
        }
        asset.signals = sigs
    }

    func rebuildPeopleClusters() {
        var bucket: [String: [String]] = [:]
        var peopleCountByAsset: [String: Int] = [:]
        for id in assetOrder {
            guard let asset = assetsById[id], let sigs = asset.signals else { continue }
            var namesInAsset: [String] = []
            for sig in sigs where sig.signalType == "person_tag" {
                if let arr = sig.payloadJson?.objectValue?["names"]?.arrayValue {
                    for val in arr {
                        if let name = val.stringValue, !name.isEmpty {
                            namesInAsset.append(name)
                            bucket[name, default: []].append(id)
                        }
                    }
                }
            }
            if !namesInAsset.isEmpty {
                peopleCountByAsset[id] = namesInAsset.count
            }
        }
        var usedCovers: Set<String> = []
        people = bucket
            .sorted { $0.value.count > $1.value.count }
            .compactMap { (rawName, ids) in
                guard !ids.isEmpty else { return nil }
                let personId = "person-\(rawName)"
                let displayName = personNameOverrides[personId] ?? rawName
                let preferredName = RealMediaSeedMetadata.preferredCoverFilenameByPerson[rawName]
                let cover: String
                if let preferredName,
                   let match = ids.first(where: { assetsById[$0]?.primaryFilename == preferredName }) {
                    cover = match
                } else {
                    let ranked = ids.sorted { lhs, rhs in
                        let lhsUsed = usedCovers.contains(lhs) ? 1 : 0
                        let rhsUsed = usedCovers.contains(rhs) ? 1 : 0
                        if lhsUsed != rhsUsed { return lhsUsed < rhsUsed }
                        let lhsCount = peopleCountByAsset[lhs] ?? 99
                        let rhsCount = peopleCountByAsset[rhs] ?? 99
                        return lhsCount < rhsCount
                    }
                    cover = ranked.first ?? ids[0]
                }
                usedCovers.insert(cover)
                return PersonCluster(
                    personId: personId,
                    name: displayName,
                    coverAssetId: cover,
                    assetIds: ids
                )
            }
    }

    // MARK: - Core Library & Log Helpers

    func syncUserAlbumCounts() {
        for idx in userAlbums.indices {
            let aid = userAlbums[idx].albumId
            let visibleCount = (albumMembers[aid] ?? []).filter { memberId in
                !vaultedAssetIds.contains(memberId) && assetsById[memberId]?.isOnline == true
            }.count
            userAlbums[idx].assetCount = visibleCount
        }
    }

    func nextSeq() -> Int {
        sequenceCounter += 1
        return sequenceCounter
    }

    func isoNow() -> String {
        cachedISOFormatter.string(from: Date())
    }

    private func nowTimeString() -> String {
        cachedTimeFormatter.string(from: Date())
    }

    func appendLog(_ message: String, jobId: String? = nil, isError: Bool = false) {
        taskLogs.insert(
            TaskLogEntry(timestamp: nowTimeString(), jobId: jobId, message: message, isError: isError),
            at: 0
        )
        if taskLogs.count > 80 {
            taskLogs.removeLast(taskLogs.count - 80)
        }
    }
}
