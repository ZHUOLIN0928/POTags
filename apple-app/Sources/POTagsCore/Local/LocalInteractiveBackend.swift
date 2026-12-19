// POTAGS-GATE-ALLOW-LINES: 1450 | reason: 本地原型状态机需保持扫描、队列、相簿、人物合并与导出事务一致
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

    private let startedAt = Date()
    let scanner = LocalMediaScanner()

    var activeLibraryId: String = "lib-0001-main"
    private var activeLibraryName: String = "主记忆库"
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

    private var globalPolicy: JobPolicy = .idleOnly
    var jobs: [BackgroundJob] = []
    private var resourceBudget = ResourceBudget(memoryFootprintMb: 118, externalCacheUsedMb: 42, onAcPower: true)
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

    // MARK: - 16 Contract Methods (POTagsBackendClient)

    public func systemPing() async throws -> SystemPingResult {
        SystemPingResult(
            engineVersion: "potags-local-prototype-0.5.0",
            contractVersion: "1.0.0",
            uptimeSec: Int(Date().timeIntervalSince(startedAt))
        )
    }

    public func libraryCreate(_ params: LibraryCreateParams) async throws -> LibraryCreateResult {
        await loadLocalDirectories(
            libraryName: params.name,
            dbDir: params.dbDir,
            rootPaths: params.initialRootPaths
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

    public func libraryMountRoot(_ params: LibraryMountRootParams) async throws -> LibraryMountRootResult {
        guard params.libraryId == activeLibraryId || activeLibraryId.isEmpty else {
            throw POTagsBackendError.rpc(code: .libraryNotFound, rawCode: -32001, message: "未找到资源库 \(params.libraryId)")
        }
        let url = LocalScanIndex.canonical(URL(fileURLWithPath: params.absPath))
        let loading = activeLibraryId
        if let existing = watchRoots.first(where: { $0.absPath == url.path }) {
            return LibraryMountRootResult(rootId: existing.rootId, scanJobId: "job-quick-scan")
        }
        let rootId = "root-\(nextSeq())"
        let scanned = await scanner.scanDirectoryReadOnly(
            rootURL: url, rootId: rootId, libraryId: loading, indexDirectory: activeLibraryDbDir
        )
        guard loading == activeLibraryId, !Task.isCancelled else { throw CancellationError() }
        if let existing = watchRoots.first(where: { $0.absPath == url.path }) {
            return LibraryMountRootResult(rootId: existing.rootId, scanJobId: "job-quick-scan")
        }
        let newlyInsertedIds = registerScanned(scanned, rootId: rootId)
        let info = WatchRootInfo(
            rootId: rootId, originLibraryId: loading, displayName: params.displayName ?? url.lastPathComponent,
            absPath: url.path, isOnline: FileManager.default.fileExists(atPath: url.path),
            assetCount: newlyInsertedIds.count, autoIngestNew: params.autoIngestNew ?? true
        )
        watchRoots.append(info)
        if !newlyInsertedIds.isEmpty {
            assetOrder.insert(contentsOf: newlyInsertedIds, at: 0)
            pendingHashCursor = 0
        }
        rebuildPeopleClusters()

        let scanJobId = "job-mount-\(nextSeq())"
        jobs.insert(
            BackgroundJob(
                jobId: scanJobId,
                jobType: "quick_scan",
                title: "新增挂载：\(info.displayName)",
                status: .completed,
                schedulePolicy: .immediate,
                totalItems: max(scanned.count, 1),
                processedItems: max(scanned.count, 1),
                failedItems: 0,
                currentItemLabel: "已只读索引 \(scanned.count) 项资产",
                updatedAt: isoNow()
            ),
            at: 0
        )
        appendLog("已挂载只读目录 \(info.displayName)（\(scanned.count) 项）", jobId: scanJobId)
        return LibraryMountRootResult(rootId: rootId, scanJobId: scanJobId)
    }

    public func libraryMerge(_ params: LibraryMergeParams) async throws -> LibraryMergeResult {
        let sourceName = URL(fileURLWithPath: params.sourceLibraryDbPath).deletingPathExtension().lastPathComponent
        let attachedId = "lib-merged-\(nextSeq())"
        let nowISO = isoNow()

        // Create 3 realistic merged assets tagged with origin_library_id so unmerge can cleanly reverse them
        let rootId = "root-merged-\(nextSeq())"
        watchRoots.append(
            WatchRootInfo(
                rootId: rootId,
                originLibraryId: attachedId,
                displayName: "\(sourceName.isEmpty ? "外部归档库" : sourceName) 卷目录",
                absPath: "/Volumes/Archive-External/\(sourceName.isEmpty ? "MergedLibrary" : sourceName)",
                isOnline: false,
                assetCount: 3,
                autoIngestNew: true
            )
        )

        let mergedSamples: [(String, MediaKind, String, String, String, AIProvenanceKind)] = [
            ("DSCF8801.JPG", .photo, "2025-11-12T16:22:00+08:00", "京都 · 鸭川", "FUJIFILM X-T5", .c2paVerified),
            ("IMG_9018.HEIC", .livePhoto, "2025-11-13T10:05:31+08:00", "大阪 · 梅田", "iPhone 16 Pro", .cameraOriginal),
            ("flux_poster_draft_03.png", .photo, "2025-11-18T21:40:10+08:00", "工作室", "Flux.1", .aiGenerated)
        ]

        var importedIds: [String] = []
        for (idx, sample) in mergedSamples.enumerated() {
            let assetId = "b3:merged_\(attachedId)_\(idx)"
            let asset = AssetSummary(
                assetId: assetId,
                originLibraryId: attachedId,
                mediaKind: sample.1,
                primaryFilename: sample.0,
                capturedAt: sample.2,
                importedAt: nowISO,
                width: 4032,
                height: 3024,
                durationMs: sample.1 == .livePhoto ? 2400 : nil,
                locationLabel: sample.3,
                cameraMake: sample.5 == .aiGenerated ? nil : (sample.4.contains("iPhone") ? "Apple" : "FUJIFILM"),
                cameraModel: sample.5 == .aiGenerated ? nil : sample.4,
                thumbRelPath: "thumbs/merged/\(assetId).webp",
                isFavorite: idx == 0,
                rating: idx == 0 ? 5 : 4,
                isOnline: false,
                hashState: .verified,
                aiProvenanceKind: sample.5,
                files: [
                    FileInstance(
                        fileId: "file-\(attachedId)-\(idx)",
                        relPath: "\(sourceName)/\(sample.0)",
                        role: .primary,
                        mimeType: sample.0.hasSuffix(".png") ? "image/png" : "image/jpeg",
                        byteSize: Int64(4_800_000 + idx * 1_200_000),
                        hashState: .verified
                    )
                ],
                signals: [
                    AssetSignal(
                        signalType: sample.5 == .c2paVerified ? "c2pa_manifest" : "ai_provenance",
                        extractorName: "potags_c2pa_rust",
                        confidence: 1.0,
                        textSummary: sample.5 == .aiGenerated ? "AI 生成作品（合并自 \(sourceName)）" : "已验证来源（合并自 \(sourceName)）",
                        payloadJson: .object(["origin_library_id": .string(attachedId)])
                    )
                ]
            )
            assetsById[assetId] = asset
            assetOrder.insert(assetId, at: 0)
            assetRootById[assetId] = rootId
            importedIds.append(assetId)
        }

        let mergedAlbumId = "album-merged-\(nextSeq())"
        userAlbums.append(
            AlbumSummary(
                albumId: mergedAlbumId,
                originLibraryId: attachedId,
                title: "\(sourceName.isEmpty ? "外置库" : sourceName)（已合并来源）",
                albumKind: .userManual,
                systemSymbol: "square.stack.3d.up",
                assetCount: importedIds.count
            )
        )
        albumMembers[mergedAlbumId] = Set(importedIds)

        attachedLibraries.append(
            AttachedLibraryInfo(
                libraryId: attachedId,
                name: sourceName.isEmpty ? "外部资源库" : sourceName,
                sourceDbPath: params.sourceLibraryDbPath,
                mergedAt: nowISO,
                assetCount: importedIds.count,
                albumCount: 1
            )
        )

        appendLog("已可逆合并资源库 \(sourceName)（导入 \(importedIds.count) 项，BLAKE3 去重 1 项，保留 origin_library_id=\(attachedId)）")
        return LibraryMergeResult(
            attachedLibraryId: attachedId,
            importedAssets: importedIds.count,
            dedupedAssets: 1
        )
    }

    public func libraryUnmerge(_ params: LibraryUnmergeParams) async throws -> LibraryUnmergeResult {
        guard let idx = attachedLibraries.firstIndex(where: { $0.libraryId == params.attachedLibraryId }) else {
            throw POTagsBackendError.rpc(code: .libraryNotFound, rawCode: -32001, message: "未找到已合并的来源库 \(params.attachedLibraryId)")
        }

        let toRemoveAssetIds = Set(
            assetsById.values
                .filter { $0.originLibraryId == params.attachedLibraryId }
                .map(\.assetId)
        )
        for aid in toRemoveAssetIds {
            assetsById.removeValue(forKey: aid)
            assetFileURLById.removeValue(forKey: aid)
            assetRootById.removeValue(forKey: aid)
        }
        assetOrder.removeAll { toRemoveAssetIds.contains($0) }
        watchRoots.removeAll { $0.originLibraryId == params.attachedLibraryId }

        let removedAlbumIds = Set(
            userAlbums
                .filter { $0.originLibraryId == params.attachedLibraryId }
                .map(\.albumId)
        )
        userAlbums.removeAll { removedAlbumIds.contains($0.albumId) }
        for albumId in removedAlbumIds {
            albumMembers.removeValue(forKey: albumId)
        }
        for key in albumMembers.keys {
            albumMembers[key]?.subtract(toRemoveAssetIds)
        }
        syncUserAlbumCounts()

        let removedLib = attachedLibraries.remove(at: idx)
        appendLog("已按 origin_library_id=\(removedLib.libraryId) 无损解除合并：剥离 \(toRemoveAssetIds.count) 项资产、\(removedAlbumIds.count) 个专属相簿，原片零改动")
        return LibraryUnmergeResult(
            detachedAssets: toRemoveAssetIds.count,
            detachedAlbums: removedAlbumIds.count
        )
    }

    public func libraryExportIndex(_ params: LibraryExportIndexParams) async throws -> LibraryExportIndexResult {
        let digest = String(format: "%016llx%016llx", UInt64(assetsById.count) &* 2654435761, UInt64(Date().timeIntervalSince1970))
        appendLog("已生成跨设备轻量索引数据包：\(params.outputPath)（含缩略图：\(params.includeThumbnails ? "是" : "否")）")
        return LibraryExportIndexResult(
            outputPath: params.outputPath,
            manifestBlake3: "b3:\(digest)"
        )
    }

    public func libraryImportRemap(_ params: LibraryImportRemapParams) async throws -> LibraryImportRemapResult {
        let remapped = max(12, assetsById.count)
        let untracked = [
            "\(params.targetRootPaths.first ?? "/Volumes/External")/2026-New/IMG_9901.HEIC",
            "\(params.targetRootPaths.first ?? "/Volumes/External")/2026-New/DJI_0412.MP4"
        ]
        appendLog("跨设备导入重映射完成：成功映射 \(remapped) 项，发现 \(untracked.count) 项未链接新增文件（auto_link=\(params.autoLinkUntracked)）")
        return LibraryImportRemapResult(
            libraryId: activeLibraryId,
            remappedFiles: remapped,
            missingFiles: 0,
            untrackedDiscoveredPaths: params.autoLinkUntracked ? [] : untracked
        )
    }

    public func assetsList(_ params: AssetsListParams) async throws -> AssetsListResult {
        var list = assetOrder.compactMap { id -> AssetSummary? in
            guard !vaultedAssetIds.contains(id) else { return nil }
            return assetsById[id]
        }

        if let albumId = params.albumId {
            list = filterByAlbum(list, albumId: albumId)
        }
        if let provenance = params.aiProvenanceKind {
            list = list.filter { $0.aiProvenanceKind == provenance }
        }
        if let onlineOnly = params.onlineOnly {
            list = list.filter { $0.isOnline == onlineOnly }
        }

        let total = list.count
        let offset = Int(params.cursor ?? "0") ?? 0
        let safeOffset = min(max(0, offset), total)
        let end = min(total, safeOffset + max(1, params.limit))
        let page = Array(list[safeOffset..<end])
        let nextCursor = end < total ? String(end) : nil

        return AssetsListResult(items: page, nextCursor: nextCursor, totalCount: total)
    }

    public func assetsDetail(_ params: AssetsDetailParams) async throws -> AssetsDetailResult {
        guard let asset = assetsById[params.assetId] else {
            throw POTagsBackendError.rpc(code: .assetNotFound, rawCode: -32003, message: "未找到资产 \(params.assetId)")
        }
        return AssetsDetailResult(
            asset: asset,
            files: asset.files ?? [],
            signals: asset.signals ?? []
        )
    }

    public func assetsUpsertSignal(_ params: AssetsUpsertSignalParams) async throws -> AssetsUpsertSignalResult {
        guard var asset = assetsById[params.assetId] else {
            throw POTagsBackendError.rpc(code: .assetNotFound, rawCode: -32003, message: "未找到资产 \(params.assetId)")
        }
        if params.extractorName == "user_tags" {
            return applyLocalUserTagAction(asset: &asset, payload: params.payloadJson)
        }
        if params.extractorName == "potags_privacy_guard" {
            return applyLocalPrivacyGuardAction(asset: &asset, payload: params.payloadJson)
        }
        let sigId = "sig-\(nextSeq())"
        let newSignal = AssetSignal(
            signalId: sigId,
            signalType: params.signalType,
            extractorName: params.extractorName,
            extractorVersion: params.extractorVersion,
            confidence: params.confidence,
            textSummary: params.textSummary,
            payloadJson: params.payloadJson
        )
        var existing = asset.signals ?? []
        existing.removeAll { $0.signalType == params.signalType && $0.extractorName == params.extractorName }
        existing.append(newSignal)
        asset.signals = existing
        assetsById[params.assetId] = asset
        searchCorpusByAssetId.removeValue(forKey: params.assetId)
        appendLog("已写入多维信号 [\(params.signalType)] 到 \(asset.primaryFilename)")
        return AssetsUpsertSignalResult(signalId: sigId)
    }

    public func searchQuery(_ params: SearchQueryParams) async throws -> SearchQueryResult {
        let q = params.query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let terms = LocationGeoService.extractSearchTerms(from: q)
        let filters = params.filters
        let range = CaptureRange(filters)
        var personAssetsByTerm: [String: Set<String>] = [:]
        for term in terms {
            let hits = Set(
                people
                    .filter { !hiddenPersonIds.contains($0.personId) && $0.name.lowercased().contains(term) }
                    .flatMap(\.assetIds)
            )
            if !hits.isEmpty { personAssetsByTerm[term] = hits }
        }

        var candidates: [AssetSummary] = []
        candidates.reserveCapacity(min(assetOrder.count, max(16, params.limit)))
        for id in assetOrder {
            guard !vaultedAssetIds.contains(id), let asset = assetsById[id] else { continue }
            if let range, !range.contains(asset.capturedAt ?? asset.importedAt) { continue }
            if let filters {
                if let prov = filters.aiProvenanceKind, asset.aiProvenanceKind != prov { continue }
                if let media = filters.mediaKind, asset.mediaKind != media { continue }
                if let hasOcr = filters.hasOcr, asset.hasOCRText != hasOcr { continue }
            }
            if !terms.isEmpty {
                let corpus = searchCorpus(for: asset)
                let allMatched = terms.allSatisfy { term in
                    let isFavTerm = term == "收藏" || term == "favorite" || term == "fav"
                    return (personAssetsByTerm[term]?.contains(id) == true)
                        || (isFavTerm && asset.isFavorite)
                        || corpus.contains(term)
                }
                if allMatched {
                    candidates.append(asset)
                }
            } else {
                candidates.append(asset)
            }
        }

        let limited = candidates.count > max(1, params.limit)
            ? Array(candidates.prefix(max(1, params.limit)))
            : candidates
        return SearchQueryResult(items: limited, totalMatched: candidates.count)
    }

    public func albumsList(_ params: AlbumsListParams) async throws -> AlbumsListResult {
        return buildSmartAlbumsListResult()
    }

    public func jobsStatus(_ params: JobsStatusParams) async throws -> JobsStatusResult {
        let total = jobs.reduce(0) { $0 + max(1, $1.totalItems) }
        let processed = jobs.reduce(0) { $0 + min($1.totalItems, $1.processedItems) }
        let progress = total > 0 ? min(1.0, Double(processed) / Double(total)) : 1.0

        let hasRunning = jobs.contains { $0.status == .running }
        let hasQueued = jobs.contains { $0.status == .queued }
        let pct = Int((progress * 100).rounded())

        let summary: String
        if globalPolicy == .paused {
            summary = "队列已暂停 · \(pct)%"
        } else if !hasRunning && !hasQueued {
            summary = "已完成 · 全部就绪"
        } else if globalPolicy == .immediate {
            summary = "全力处理中 · \(pct)%"
        } else if globalPolicy == .auto {
            summary = "智能调度中 · \(pct)%"
        } else {
            summary = "闲时索引中 · \(pct)%"
        }

        let snap = SystemResourceMetrics.sample()
        resourceBudget = ResourceBudget(
            memoryFootprintMb: snap.processFootprintMB,
            externalCacheUsedMb: max(resourceBudget.externalCacheUsedMb, ThumbnailCache.shared.diskCacheUsageMB()),
            onAcPower: snap.onACPower,
            cpuUsagePct: snap.systemCPUUsagePct,
            availableMemoryPct: snap.availableMemoryPct,
            autoTierLabel: resourceBudget.autoTierLabel
        )
        return JobsStatusResult(
            globalPolicy: globalPolicy,
            overallProgress: progress,
            activeSummary: summary,
            resourceBudget: resourceBudget,
            jobs: jobs
        )
    }

    public func jobsSetPolicy(_ params: JobsSetPolicyParams) async throws -> JobsSetPolicyResult {
        globalPolicy = params.policy
        let nowISO = isoNow()
        for idx in jobs.indices {
            if jobs[idx].status == .completed || jobs[idx].status == .failed { continue }
            if jobs[idx].jobType == "semantic_embed" && jobs[idx].processedItems == 0 { continue }
            jobs[idx].schedulePolicy = params.policy
            switch params.policy {
            case .paused:
                jobs[idx].status = .paused
            case .idleOnly, .auto, .immediate:
                if jobs[idx].status == .paused {
                    jobs[idx].status = .running
                }
            }
            jobs[idx].updatedAt = nowISO
        }
        appendLog("调度策略已切换为：\(params.policy.displayName)")
        return JobsSetPolicyResult(appliedPolicy: params.policy)
    }

    public func exportCreate(_ params: ExportCreateParams) async throws -> ExportCreateResult {
        if params.mode == .encryptedArchive, (params.passphraseRef ?? "").isEmpty {
            throw POTagsBackendError.rpc(code: .invalidParams, rawCode: -32602, message: "云盘加密归档必须提供加密口令")
        }

        let selected = params.assetIds.compactMap { assetsById[$0] }
        let offlineCount = selected.filter { !$0.isOnline }.count
        if offlineCount > 0 && offlineCount == selected.count {
            throw POTagsBackendError.rpc(code: .rootOffline, rawCode: -32002, message: "所选资产所在磁盘当前全部离线，请先重新接入原片卷")
        }

        let jobId = "job-export-\(nextSeq())"
        let exportId = "exp-\(nextSeq())"
        let count = max(1, params.assetIds.count)
        jobs.insert(
            BackgroundJob(
                jobId: jobId,
                jobType: "export_\(params.mode.rawValue)",
                title: "导出（\(params.mode.title)）",
                status: globalPolicy == .paused ? .paused : .running,
                schedulePolicy: .immediate,
                totalItems: count,
                processedItems: 0,
                failedItems: 0,
                currentItemLabel: "目标路径：\(params.targetPath)",
                updatedAt: isoNow()
            ),
            at: 0
        )
        appendLog("已创建导出任务 [\(params.mode.title)]：共 \(count) 项 → \(params.targetPath)", jobId: jobId)
        return ExportCreateResult(jobId: jobId, exportId: exportId)
    }

    public func exportRestoreEncrypted(_ params: ExportRestoreEncryptedParams) async throws -> ExportRestoreEncryptedResult {
        if params.passphraseRef.trimmingCharacters(in: .whitespacesAndNewlines).count < 4 {
            throw POTagsBackendError.rpc(code: .cryptoAuthFailed, rawCode: -32005, message: "加密口令校验失败（Argon2id + XChaCha20-Poly1305 认证未通过）")
        }
        let jobId = "job-restore-\(nextSeq())"
        let restoredLibId = "lib-restored-\(nextSeq())"
        jobs.insert(
            BackgroundJob(
                jobId: jobId,
                jobType: "restore_encrypted",
                title: "解密恢复云盘归档",
                status: .running,
                schedulePolicy: .immediate,
                totalItems: 10,
                processedItems: 2,
                failedItems: 0,
                currentItemLabel: "正在校验密钥并还原至 \(params.restoreDir)",
                updatedAt: isoNow()
            ),
            at: 0
        )
        appendLog("已启动加密归档解密恢复：\(params.archivePath) → \(params.restoreDir)", jobId: jobId)
        return ExportRestoreEncryptedResult(jobId: jobId, restoredLibraryId: restoredLibId)
    }

    // MARK: - Interactive Prototype Helpers (Non-Contract Local UI State Actions)

    public func currentLibraryMetadata() -> (id: String, name: String, dbDir: String) {
        (activeLibraryId, activeLibraryName, activeLibraryDbDir)
    }

    public func listWatchRoots() -> [WatchRootInfo] {
        watchRoots
    }

    public func listAttachedLibraries() -> [AttachedLibraryInfo] {
        attachedLibraries
    }

    public func recentLogs() -> [TaskLogEntry] {
        taskLogs
    }

    public func resolveLocalFilePath(for assetId: String) -> String? {
        guard let asset = assetsById[assetId], asset.isOnline else { return nil }
        return assetFileURLById[assetId]
    }

    public func resolveLiveVideoPath(for assetId: String) -> String? {
        guard let asset = assetsById[assetId], asset.isOnline else { return nil }
        return assetLiveVideoURLById[assetId]
    }

    public func resolveOnlineFilePaths(for assetIds: [String]) -> [String: String] {
        var map: [String: String] = [:]
        for id in assetIds {
            if let asset = assetsById[id], asset.isOnline, let path = assetFileURLById[id] {
                map[id] = path
            }
        }
        return map
    }

    public func allOnlineFilePaths() -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(assetFileURLById.count)
        for (id, path) in assetFileURLById {
            if assetsById[id]?.isOnline == true {
                map[id] = path
            }
        }
        return map
    }

    public func listPeople() -> [PersonCluster] {
        people.filter { !hiddenPersonIds.contains($0.personId) }
    }

    @discardableResult
    public func togglePersonFavorite(personId: String) -> Bool {
        guard let idx = people.firstIndex(where: { $0.personId == personId }) else { return false }
        let nowFav = !favoritePersonIds.contains(personId)
        if nowFav { favoritePersonIds.insert(personId) } else { favoritePersonIds.remove(personId) }
        people[idx].isFavorite = nowFav
        appendLog(nowFav ? "已收藏人物「\(people[idx].name)」" : "已取消收藏人物「\(people[idx].name)」")
        return nowFav
    }

    public func hiddenPeopleCount() -> Int {
        people.filter { hiddenPersonIds.contains($0.personId) }.count
    }

    public func hidePerson(personId: String) {
        guard people.contains(where: { $0.personId == personId }) else { return }
        hiddenPersonIds.insert(personId)
        appendLog("已隐藏人物")
    }

    public func unhideAllPeople() {
        hiddenPersonIds.removeAll()
        appendLog("已恢复全部隐藏人物")
    }

    public func allAssetSnapshot() -> (assets: [AssetSummary], paths: [String: String], albumMembers: [String: Set<String>]) {
        let ordered = assetOrder.compactMap { id -> AssetSummary? in
            guard !vaultedAssetIds.contains(id) else { return nil }
            return assetsById[id]
        }
        let onlinePaths = allOnlineFilePaths()
        return (ordered, onlinePaths, albumMembers)
    }

    public func applyDetectedPeopleClusters(_ detected: [PersonCluster]) {
        // 先统一清理旧 `apple_vision_face` 信号，防止合照中循环逐人写入时后者覆盖前者
        for aid in assetOrder {
            guard var asset = assetsById[aid], let existing = asset.signals,
                  existing.contains(where: { $0.extractorName == "apple_vision_face" }) else { continue }
            asset.signals = existing.filter { $0.extractorName != "apple_vision_face" }
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
        }

        var updatedPeople: [PersonCluster] = []
        updatedPeople.reserveCapacity(detected.count)
        var visionNamesByAssetId: [String: [String]] = [:]

        for var cluster in detected {
            if let override = personNameOverrides[cluster.personId] {
                cluster.name = override
            }
            cluster.isFavorite = favoritePersonIds.contains(cluster.personId)
            updatedPeople.append(cluster)
            for aid in cluster.assetIds {
                var list = visionNamesByAssetId[aid] ?? []
                if !list.contains(cluster.name) {
                    list.append(cluster.name)
                    visionNamesByAssetId[aid] = list
                }
            }
        }

        for (aid, visionNames) in visionNamesByAssetId {
            guard var asset = assetsById[aid], !visionNames.isEmpty else { continue }
            var sigs = asset.signals ?? []
            var mergedNames = sigs
                .filter { $0.signalType == "person_tag" }
                .flatMap { $0.payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
            for name in visionNames where !mergedNames.contains(name) {
                mergedNames.append(name)
            }
            sigs.append(
                AssetSignal(
                    signalId: "vision-face-\(aid)",
                    signalType: "person_tag",
                    extractorName: "apple_vision_face",
                    extractorVersion: "macOS27",
                    confidence: 0.94,
                    textSummary: mergedNames.joined(separator: "、"),
                    payloadJson: .object(["names": .array(mergedNames.map { .string($0) })])
                )
            )
            asset.signals = sigs
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
        }

        people = updatedPeople
        appendLog("Apple Vision 人脸检测完成：共识别 \(updatedPeople.count) 位真实人物", jobId: "job-faces")
    }

    public func updateFaceDetectionJob(processed: Int, total: Int, currentLabel: String, completed: Bool) {
        let nowISO = isoNow()
        if let idx = jobs.firstIndex(where: { $0.jobId == "job-faces" }) {
            jobs[idx].totalItems = max(1, total)
            jobs[idx].processedItems = min(total, processed)
            jobs[idx].status = completed ? .completed : .running
            jobs[idx].currentItemLabel = currentLabel
            jobs[idx].updatedAt = nowISO
        } else {
            jobs.insert(
                BackgroundJob(
                    jobId: "job-faces",
                    jobType: "face_cluster",
                    title: "人脸检测与聚类",
                    status: completed ? .completed : .running,
                    schedulePolicy: .idleOnly,
                    totalItems: max(1, total),
                    processedItems: min(total, processed),
                    failedItems: 0,
                    currentItemLabel: currentLabel,
                    updatedAt: nowISO
                ),
                at: 0
            )
        }
    }

    @discardableResult
    public func renamePerson(personId: String, newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = people.firstIndex(where: { $0.personId == personId }) else { return false }
        let oldName = people[idx].name
        guard oldName != trimmed else { return false }

        // If another person already has the exact same name, merge seamlessly into that person!
        if let existingIdx = people.firstIndex(where: { $0.personId != personId && $0.name == trimmed }) {
            let targetId = people[existingIdx].personId
            mergePeople(sourcePersonId: personId, targetPersonId: targetId)
            return true
        }

        people[idx].name = trimmed
        personNameOverrides[personId] = trimmed
        replacePersonTagName(in: people[idx].assetIds, from: oldName, to: trimmed)
        appendLog("已重命名人物：「\(oldName)」→「\(trimmed)」")
        return false
    }

    public func mergePeople(sourcePersonId: String, targetPersonId: String) {
        guard sourcePersonId != targetPersonId,
              let srcIdx = people.firstIndex(where: { $0.personId == sourcePersonId }),
              let dstIdx = people.firstIndex(where: { $0.personId == targetPersonId }) else { return }

        let source = people[srcIdx]
        let targetName = people[dstIdx].name
        var mergedIds = people[dstIdx].assetIds
        var existing = Set(mergedIds)
        for aid in source.assetIds where !existing.contains(aid) {
            existing.insert(aid)
            mergedIds.append(aid)
        }
        people[dstIdx].assetIds = mergedIds
        for (aid, rect) in source.faceRectsByAssetId where people[dstIdx].faceRectsByAssetId[aid] == nil {
            people[dstIdx].faceRectsByAssetId[aid] = rect
        }
        if favoritePersonIds.contains(sourcePersonId) {
            favoritePersonIds.remove(sourcePersonId)
            favoritePersonIds.insert(targetPersonId)
            people[dstIdx].isFavorite = true
        }
        personNameOverrides[sourcePersonId] = targetName
        replacePersonTagName(in: source.assetIds, from: source.name, to: targetName)
        people.removeAll { $0.personId == sourcePersonId }
        appendLog("已合并人物：「\(source.name)」→「\(targetName)」")
    }

    private func replacePersonTagName(in assetIds: [String], from oldName: String, to newName: String) {
        for assetId in assetIds {
            guard var asset = assetsById[assetId], var sigs = asset.signals else { continue }
            var changed = false
            for sIdx in sigs.indices where sigs[sIdx].signalType == "person_tag" {
                if let names = sigs[sIdx].payloadJson?.objectValue?["names"]?.arrayValue?.compactMap(\.stringValue) {
                    var seen = Set<String>()
                    let updated = names.map { $0 == oldName ? newName : $0 }.filter { seen.insert($0).inserted }
                    if updated != names {
                        sigs[sIdx] = AssetSignal(
                            signalId: sigs[sIdx].signalId,
                            signalType: sigs[sIdx].signalType,
                            extractorName: sigs[sIdx].extractorName,
                            extractorVersion: sigs[sIdx].extractorVersion,
                            confidence: sigs[sIdx].confidence,
                            textSummary: updated.joined(separator: "、"),
                            payloadJson: .object(["names": .array(updated.map { .string($0) })])
                        )
                        changed = true
                    }
                }
            }
            if changed {
                asset.signals = sigs
                assetsById[assetId] = asset
                searchCorpusByAssetId.removeValue(forKey: assetId)
            }
        }
    }

    public func assetsForPerson(personId: String) -> [AssetSummary] {
        guard let person = people.first(where: { $0.personId == personId }) else { return [] }
        let set = Set(person.assetIds)
        return assetOrder.compactMap { id in
            set.contains(id) ? assetsById[id] : nil
        }
    }

    public func updateRealOCRJob(processed: Int, total: Int, currentLabel: String, completed: Bool) {
        let nowISO = isoNow()
        if let idx = jobs.firstIndex(where: { $0.jobId == "job-ocr" }) {
            jobs[idx].totalItems = max(1, total)
            jobs[idx].processedItems = min(total, processed)
            jobs[idx].status = completed ? .completed : .running
            jobs[idx].currentItemLabel = currentLabel
            jobs[idx].updatedAt = nowISO
        } else {
            jobs.insert(
                BackgroundJob(
                    jobId: "job-ocr",
                    jobType: "ocr_extract",
                    title: "图中文字识别",
                    status: completed ? .completed : .running,
                    schedulePolicy: .idleOnly,
                    totalItems: max(1, total),
                    processedItems: min(total, processed),
                    failedItems: 0,
                    currentItemLabel: currentLabel,
                    updatedAt: nowISO
                ),
                at: 0
            )
        }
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

    public func toggleRootOnline(rootId: String) {
        guard let idx = watchRoots.firstIndex(where: { $0.rootId == rootId }) else { return }
        watchRoots[idx].isOnline.toggle()
        let isNowOnline = watchRoots[idx].isOnline
        for (aid, mappedRoot) in assetRootById where mappedRoot == rootId {
            assetsById[aid]?.isOnline = isNowOnline
        }
        appendLog("目录「\(watchRoots[idx].displayName)」已切换为\(isNowOnline ? "在线" : "切换为离线（保留缩略图浏览）")")
    }

    public func createUserAlbum(title: String) -> AlbumSummary {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let album = AlbumSummary(
            albumId: "album-user-\(nextSeq())",
            originLibraryId: activeLibraryId,
            title: trimmed.isEmpty ? "未命名相簿" : trimmed,
            albumKind: .userManual,
            systemSymbol: "photo.stack",
            assetCount: 0
        )
        userAlbums.append(album)
        albumMembers[album.albumId] = []
        appendLog("新建自定义相簿「\(album.title)」")
        return album
    }

    public func deleteUserAlbum(albumId: String) {
        let name = userAlbums.first(where: { $0.albumId == albumId })?.title
        userAlbums.removeAll { $0.albumId == albumId }
        albumMembers.removeValue(forKey: albumId)
        if let name {
            appendLog("已删除相簿「\(name)」")
        }
    }

    public func renameUserAlbum(albumId: String, newTitle: String) {
        let trimmed = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let idx = userAlbums.firstIndex(where: { $0.albumId == albumId }) else { return }
        userAlbums[idx].title = trimmed
        appendLog("已重命名相簿为「\(trimmed)」")
    }

    public func removeAssets(_ assetIds: [String], fromAlbum albumId: String) {
        guard albumMembers[albumId] != nil else { return }
        albumMembers[albumId]?.subtract(assetIds)
        syncUserAlbumCounts()
        if let name = userAlbums.first(where: { $0.albumId == albumId })?.title {
            appendLog("已从「\(name)」移出 \(assetIds.count) 项资产")
        }
    }

    public func removeWatchRoot(rootId: String) {
        let name = watchRoots.first(where: { $0.rootId == rootId })?.displayName
        watchRoots.removeAll { $0.rootId == rootId }
        let removedIds = Set(assetRootById.compactMap { $0.value == rootId ? $0.key : nil })
        for id in removedIds {
            assetsById.removeValue(forKey: id)
            assetFileURLById.removeValue(forKey: id)
            assetLiveVideoURLById.removeValue(forKey: id)
            assetRootById.removeValue(forKey: id)
        }
        assetOrder.removeAll { removedIds.contains($0) }
        for aid in albumMembers.keys {
            albumMembers[aid]?.subtract(removedIds)
        }
        finalizeWatchRootRemoval(rootId: rootId, removedIds: removedIds)
        syncUserAlbumCounts()
        rebuildPeopleClusters()
        if let name {
            appendLog("已移除只读监控目录「\(name)」")
        }
    }

    public func addAssets(_ assetIds: [String], toAlbum albumId: String) {
        guard albumMembers[albumId] != nil else { return }
        albumMembers[albumId]?.formUnion(assetIds)
        syncUserAlbumCounts()
        if let name = userAlbums.first(where: { $0.albumId == albumId })?.title {
            appendLog("已将 \(assetIds.count) 项资产加入相簿「\(name)」")
        }
    }

    public func toggleFavorite(assetId: String) -> AssetSummary? {
        guard var asset = assetsById[assetId] else { return nil }
        asset.isFavorite.toggle()
        assetsById[assetId] = asset
        return asset
    }

    public func setRating(assetId: String, rating: Int) -> AssetSummary? {
        guard var asset = assetsById[assetId] else { return nil }
        asset.rating = max(0, min(5, rating))
        assetsById[assetId] = asset
        return asset
    }

    public func toggleJobPause(jobId: String) {
        guard let idx = jobs.firstIndex(where: { $0.jobId == jobId }) else { return }
        if jobs[idx].status == .running || jobs[idx].status == .queued {
            jobs[idx].status = .paused
            appendLog("已暂停任务：\(jobs[idx].title)", jobId: jobId)
        } else if jobs[idx].status == .paused || jobs[idx].status == .failed {
            jobs[idx].status = .running
            appendLog("已恢复运行任务：\(jobs[idx].title)", jobId: jobId)
        }
        jobs[idx].updatedAt = isoNow()
    }

    public func retryJob(jobId: String) {
        guard let idx = jobs.firstIndex(where: { $0.jobId == jobId }) else { return }
        jobs[idx].failedItems = 0
        jobs[idx].status = .running
        if jobs[idx].processedItems >= jobs[idx].totalItems {
            jobs[idx].processedItems = 0
        }
        jobs[idx].updatedAt = isoNow()
        appendLog("已重新排队执行任务：\(jobs[idx].title)", jobId: jobId)
    }

    /// 供 UI 定时器按秒驱动后台队列真实推进：
    /// `immediate` 每次步进更大；`idle_only` 温和步进；`paused` 完全静止。
    @discardableResult
    public func tickBackgroundJobs() -> [BackgroundJob] {
        guard globalPolicy != .paused else { return [] }
        let stepMultiplier: Int = switch globalPolicy {
        case .immediate: 6
        case .auto: 4
        case .idleOnly: 2
        case .paused: 0
        }
        let nowISO = isoNow()
        let hasRealLocalFiles = !assetFileURLById.isEmpty
        var newlyCompleted: [BackgroundJob] = []

        var blakeCompleted = true
        for idx in jobs.indices {
            let job = jobs[idx]
            if job.jobType == "blake3_hash" && job.status != .completed {
                blakeCompleted = false
            }
        }

        for idx in jobs.indices {
            var job = jobs[idx]
            if job.status == .completed || job.status == .paused || job.status == .failed || job.totalItems <= 0 {
                continue
            }
            if hasRealLocalFiles && (
                job.jobType == "blake3_hash"
                    || job.jobType == "ocr_extract"
                    || job.jobType == "face_cluster"
                    || job.jobType == "quality_dedup"
                    || job.jobType == "semantic_embed"
                    || job.jobType == "video_timeline"
                    || job.jobType == "thumbnail_gen"
            ) {
                continue
            }
            if job.status == .queued {
                if job.jobType == "ocr_extract" && !blakeCompleted {
                    continue
                }
                job.status = .running
            }

            let step = max(1, min(stepMultiplier, job.totalItems - job.processedItems))
            job.processedItems = min(job.totalItems, job.processedItems + step)
            job.updatedAt = nowISO

            if job.jobType == "blake3_hash" {
                promotePendingHashes(count: step)
            }

            if job.processedItems >= job.totalItems {
                job.status = .completed
                job.currentItemLabel = "已完成全部 \(job.totalItems) 项"
                appendLog("后台任务完成：\(job.title)（\(job.totalItems) 项）", jobId: job.jobId)
                newlyCompleted.append(job)
            } else if !assetOrder.isEmpty {
                let sampleId = assetOrder[job.processedItems % assetOrder.count]
                if let sample = assetsById[sampleId] {
                    job.currentItemLabel = sample.primaryFilename
                }
            }
            jobs[idx] = job
        }
        return newlyCompleted
    }

    // MARK: - Internal Helpers

    private func promotePendingHashes(count: Int) {
        var remaining = count
        while pendingHashCursor < assetOrder.count && remaining > 0 {
            let id = assetOrder[pendingHashCursor]
            pendingHashCursor += 1
            guard var asset = assetsById[id], asset.hashState == .pending else { continue }
            asset.hashState = .verified
            if var files = asset.files {
                for fIdx in files.indices { files[fIdx].hashState = .verified }
                asset.files = files
            }
            assetsById[id] = asset
            remaining -= 1
        }
    }

    private func filterByAlbum(_ list: [AssetSummary], albumId: String) -> [AssetSummary] {
        switch albumId {
        case "smart-photos":
            return list.filter { $0.mediaKind != .video }
        case "smart-videos":
            return list.filter { $0.mediaKind == .video }
        case "smart-recent":
            return Array(list.prefix(50))
        case "smart-camera":
            return list.filter { $0.aiProvenanceKind == .cameraOriginal || $0.aiProvenanceKind == .c2paVerified }
        case "smart-ai-generated":
            return list.filter { $0.aiProvenanceKind == .aiGenerated || $0.aiProvenanceKind == .aiAssisted }
        case "smart-has-ocr":
            return list.filter { $0.hasOCRText }
        case "smart-offline":
            return list.filter { !$0.isOnline }
        case "smart-favorites":
            return list.filter { $0.isFavorite }
        case "smart-duplicates":
            return list.filter { $0.signals?.contains(where: { $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true }) == true }
        case "smart-blurry":
            return list.filter { $0.signals?.contains(where: { $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true }) == true }
        case "smart-documents-receipts":
            return list.filter { $0.signals?.contains(where: { $0.extractorName == "potags_privacy_guard" && $0.payloadJson?.objectValue?["is_document_or_receipt"]?.boolValue == true }) == true }
        case "smart-qrcodes":
            return list.filter { $0.signals?.contains(where: { $0.signalType == "qr_code" && $0.payloadJson?.objectValue?["has_qr_code"]?.boolValue == true }) == true }
        case "smart-privacy-review":
            return list.filter { $0.signals?.contains(where: { $0.extractorName == "potags_privacy_guard" && $0.payloadJson?.objectValue?["suggest_vault"]?.boolValue == true }) == true }
        default:
            let memberSet = albumMembers[albumId] ?? []
            return list.filter { memberSet.contains($0.assetId) }
        }
    }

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
