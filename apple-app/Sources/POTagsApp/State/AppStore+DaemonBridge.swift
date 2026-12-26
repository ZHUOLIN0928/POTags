import Foundation
import SwiftUI
import POTagsCore

/// 本地模式与 Rust `potagsd` 后端的无缝镜像桥接：
/// 1. 直接按当前资源库目录启动独立 `potagsd --db <dbDir>/potags.sqlite --socket /tmp/potagsd-<hash>.sock`，
///    通过 `library.list` 发现库内真实 `library_id`（彻底废弃脆弱的 `UserDefaults` `rootsKey` 映射）；
/// 2. 优先按标准化绝对路径 `abs_path` 对齐本地资产与后端 `asset_id`，消除多子目录同名文件串图；
/// 3. 融合 SigLIP2 + FTS5 + 个人原型混合搜索、视频直出跳转时间戳与真实后台任务进度。
@MainActor
public extension AppStore {
    /// 派发视频时间轴跳转指令（点击检视器关键段或搜索命中角标时秒跳对应画面）
    func dispatchVideoSeek(assetId: String, milliseconds: Int, autoPlay: Bool = true) {
        let sec = max(0, Double(milliseconds) / 1000.0)
        let nextNonce = daemonBridge.videoSeekCommand.nonce &+ 1
        daemonBridge.videoSeekCommand = VideoSeekCommand(
            nonce: nextNonce,
            assetId: assetId,
            targetSeconds: sec,
            autoPlay: autoPlay
        )
    }

    /// 启动/同步当前资源库绑定的 `potagsd`，按 `library.list` 获取真实 `library_id` 并补挂新增监听目录
    func syncLocalLibraryToDaemon(rootPaths: [String], forceRestart: Bool = false) async {
        let normalizedRoots = Array(
            Set(rootPaths.map { POTagsDaemonPaths.standardizeDirectory($0) }.filter { !$0.isEmpty })
        ).sorted()

        let started = await ensureBackendDaemonStarted(forDbDir: activeLibraryDbDir, forceRestart: forceRestart)
        guard started, rpcConnected else { return }

        daemonBridge.isSyncingLibrary = true
        defer { daemonBridge.isSyncingLibrary = false }

        var resolvedLibId: String?
        do {
            let listRes = try await rpcBackend.libraryList()
            if let existingId = listRes.defaultLibraryId, !existingId.isEmpty {
                resolvedLibId = existingId
            } else if let firstActive = listRes.libraries.first(where: { $0.mergeState == "active" }) {
                resolvedLibId = firstActive.libraryId
            }
        } catch {
            daemonBridge.lastSyncMessage = "读取资源库清单失败：\(error.localizedDescription)"
            daemonBridge.lastDaemonError = error.localizedDescription
            return
        }

        if resolvedLibId == nil {
            do {
                let created = try await rpcBackend.libraryCreate(
                    LibraryCreateParams(
                        name: activeLibraryName,
                        dbDir: activeLibraryDbDir,
                        initialRootPaths: normalizedRoots
                    )
                )
                resolvedLibId = created.libraryId
            } catch {
                daemonBridge.lastSyncMessage = "初始化后端资源库失败：\(error.localizedDescription)"
                daemonBridge.lastDaemonError = error.localizedDescription
                return
            }
        }

        guard let libId = resolvedLibId else { return }
        daemonBridge.daemonLibraryId = libId
        daemonBridge.lastDaemonError = nil

        // 拉取后端真实监听目录，补挂尚未链接的原图目录
        var existingRootPaths: Set<String> = []
        if let rootsRes = try? await rpcBackend.libraryListRoots(LibraryListRootsParams(libraryId: libId)) {
            let mappedRoots = rootsRes.roots.map { $0.toWatchRootInfo() }
            daemonBridge.daemonRoots = mappedRoots
            existingRootPaths = Set(mappedRoots.map { POTagsDaemonPaths.standardizeDirectory($0.absPath) })
        }

        for path in normalizedRoots where !existingRootPaths.contains(path) {
            do {
                _ = try await rpcBackend.libraryMountRoot(
                    LibraryMountRootParams(
                        libraryId: libId,
                        absPath: path,
                        displayName: URL(fileURLWithPath: path).lastPathComponent,
                        autoIngestNew: true
                    )
                )
            } catch {
                NSLog("[POTags] libraryMountRoot failed (%@): %@", path, error.localizedDescription)
                daemonBridge.lastDaemonError = "挂载目录失败：\(error.localizedDescription)"
            }
        }

        await refreshDaemonRoots(libraryId: libId)
        daemonBridge.lastSyncMessage = "已同步至本地 Rust 引擎"

        // 将当前调度策略与性能/闲时规则同步至 Rust 后端
        let desiredPolicy = jobsState.status.globalPolicy
        do {
            _ = try await rpcBackend.jobsSetPolicy(JobsSetPolicyParams(libraryId: libId, policy: desiredPolicy))
        } catch {
            NSLog("[POTags] jobsSetPolicy sync failed: %@", error.localizedDescription)
        }
        await syncPerformanceConfigToDaemon()

        await refreshDaemonAssetLookup(libraryId: libId, force: true)
        await restoreClockProjection(refreshVisible: true)
        await syncDaemonPrivacySignals()
        await refreshVaultStatus()
        await refreshJobs()
        ensureJobTickerRunning()
        persistActiveLibrarySnapshotToRegistry()
    }

    /// 刷新后端真实 Watch Roots 列表并同步更新 `daemonBridge.syncedRootPaths`
    func refreshDaemonRoots(libraryId: String? = nil) async {
        guard rpcConnected, let libId = libraryId ?? daemonBridge.daemonLibraryId else { return }
        guard let res = try? await rpcBackend.libraryListRoots(LibraryListRootsParams(libraryId: libId)) else {
            return
        }
        let mapped = res.roots.map { $0.toWatchRootInfo() }
        daemonBridge.daemonRoots = mapped
        daemonBridge.syncedRootPaths = mapped.map { POTagsDaemonPaths.standardizeDirectory($0.absPath) }
        if dataSourceMode == .unixSocketRPC {
            watchRoots = mapped
        }
    }

    /// 新增挂载只读目录时同步挂载到 `potagsd`
    func syncMountedRootToDaemon(path: String) async {
        guard rpcConnected, let libId = daemonBridge.daemonLibraryId else {
            let roots = watchRoots.map(\.absPath)
            await syncLocalLibraryToDaemon(rootPaths: roots)
            return
        }
        let stdPath = POTagsDaemonPaths.standardizeDirectory(path)
        guard !daemonBridge.syncedRootPaths.contains(stdPath) else { return }
        if (try? await rpcBackend.libraryMountRoot(
            LibraryMountRootParams(
                libraryId: libId,
                absPath: stdPath,
                displayName: URL(fileURLWithPath: stdPath).lastPathComponent,
                autoIngestNew: true
            )
        )) != nil {
            await refreshDaemonRoots(libraryId: libId)
            await refreshDaemonAssetLookup(libraryId: libId, force: true)
            await refreshJobs()
            ensureJobTickerRunning()
            persistActiveLibrarySnapshotToRegistry()
        }
    }

    /// 将用户在界面上切换的调度策略（暂停 / 闲时 / 全力）同步透传给 Rust `potagsd`
    func syncJobPolicyToDaemon(_ policy: JobPolicy) async {
        guard rpcConnected, let libId = daemonBridge.daemonLibraryId else { return }
        do {
            _ = try await rpcBackend.jobsSetPolicy(JobsSetPolicyParams(libraryId: libId, policy: policy))
        } catch {
            NSLog("[POTags] syncJobPolicyToDaemon failed: %@", error.localizedDescription)
            daemonBridge.lastDaemonError = "同步调度策略失败：\(error.localizedDescription)"
        }
    }

    /// 将用户自定义的内存上限、并发度、闲时规则、模型目录与分包启用开关实时同步至 `potagsd`
    func syncPerformanceConfigToDaemon() async {
        guard rpcConnected else { return }
        let perf = performancePrefs
        let params = JobsPerformanceConfigParams(
            maxMemoryMb: perf.maxMemoryBudgetMB,
            workerConcurrency: perf.workerConcurrency,
            idleThresholdSecs: Double(perf.idleThresholdSeconds),
            idleRequireAcPower: perf.idleRequireACPower,
            idleMaxCpuPct: Double(perf.idleMaxCPUPercent),
            modelTtlSecs: perf.modelUnloadTTLSeconds,
            modelDir: resolveDaemonModelDir(),
            enableYolox: perf.enableYOLOXPack,
            enableFaces: perf.enableFacesONNXPack,
            enableSiglip2: perf.enableSigLIP2Pack,
            enableNsfw: perf.enableNSFWPack
        )
        do {
            let applied = try await rpcBackend.jobsSetPerformance(params)
            if let modelsStatus = applied.modelsStatus {
                daemonBridge.daemonModelsStatus = modelsStatus
            }
        } catch {
            NSLog("[POTags] syncPerformanceConfigToDaemon failed: %@", error.localizedDescription)
            daemonBridge.lastDaemonError = "同步性能配置失败：\(error.localizedDescription)"
        }
    }

    // MARK: - Standardized Absolute-Path Asset Mapping (Collision-Safe)

    /// 记录 `assets.detail` 返回的真实 `files[].abs_path` 到双轨精准路径索引表
    func recordDaemonDetailPaths(_ detail: AssetsDetailResult) {
        let daemonAssetId = detail.asset.assetId
        daemonBridge.cacheDaemonDetail(detail, for: daemonAssetId)
        for file in detail.files {
            guard let rawAbs = file.absPath, !rawAbs.isEmpty else { continue }
            let stdAbs = POTagsDaemonPaths.standardizeFile(rawAbs)
            daemonBridge.daemonAssetIdByAbsPath[stdAbs] = daemonAssetId
            if file.role == .primary || daemonBridge.daemonAbsPathByAssetId[daemonAssetId] == nil {
                daemonBridge.daemonAbsPathByAssetId[daemonAssetId] = stdAbs
            }
        }
    }

    /// 刷新后端资产索引：建立文件名分组，并对所有撞名文件按 `assets.detail` 的 `abs_path` 精确消歧
    func refreshDaemonAssetLookup(libraryId: String, force: Bool = false) async {
        if !force, Date().timeIntervalSince(daemonBridge.lastIndexedAssetMapRefreshAt) < 12 {
            return
        }
        var byFilename: [String: [String]] = [:]
        var cursor: String? = nil
        var pages = 0
        while pages < 200 {
            guard let page = try? await rpcBackend.assetsList(
                AssetsListParams(libraryId: libraryId, cursor: cursor, limit: 1000)
            ) else { break }
            for item in page.items {
                byFilename[item.primaryFilename.lowercased(), default: []].append(item.assetId)
            }
            pages += 1
            guard let next = page.nextCursor, !next.isEmpty else { break }
            cursor = next
        }

        guard !byFilename.isEmpty else { return }
        daemonBridge.daemonAssetIdsByFilename = byFilename
        daemonBridge.lastIndexedAssetMapRefreshAt = Date()

        // 统计本地资产同名次数（复用缓存避免每次 resolveDaemonAssetId 执行 O(N) 扫描）
        let localFilenameCounts = daemonBridge.cachedLocalFilenameCounts(for: cachedAllAssets)

        var collisionDaemonIds: [String] = []
        for (fname, ids) in byFilename {
            if ids.count > 1 || (localFilenameCounts[fname] ?? 0) > 1 {
                collisionDaemonIds.append(contentsOf: ids)
            }
        }

        // 16k+ 大图库存在大量跨年同名 `IMG_xxxx.JPG`，仅预水合前 60 项，其余按需懒解析防 RPC 风暴
        for daemonId in collisionDaemonIds.prefix(60) where daemonBridge.daemonAbsPathByAssetId[daemonId] == nil {
            if let cached = daemonBridge.daemonDetailCache[daemonId] {
                recordDaemonDetailPaths(cached)
            } else if let fetched = try? await rpcBackend.assetsDetail(AssetsDetailParams(assetId: daemonId)) {
                recordDaemonDetailPaths(fetched)
            }
        }
    }

    /// 精准解析本地资产对应的后端 `asset_id`：优先标准化 `abs_path` 精确对齐，严禁同名串图
    func resolveDaemonAssetId(for localAsset: AssetSummary, libraryId: String) async -> String? {
        let localStdPath: String? = {
            if let raw = allFilePathMap[localAsset.assetId] ?? localFilePathMap[localAsset.assetId], !raw.isEmpty {
                return POTagsDaemonPaths.standardizeFile(raw)
            }
            return nil
        }()

        if let localStdPath, let exact = daemonBridge.daemonAssetIdByAbsPath[localStdPath] {
            return exact
        }

        let filenameKey = localAsset.primaryFilename.lowercased()
        if daemonBridge.daemonAssetIdsByFilename[filenameKey] == nil {
            await refreshDaemonAssetLookup(libraryId: libraryId, force: false)
        }
        if let localStdPath, let exact = daemonBridge.daemonAssetIdByAbsPath[localStdPath] {
            return exact
        }

        guard let candidates = daemonBridge.daemonAssetIdsByFilename[filenameKey], !candidates.isEmpty else {
            return nil
        }

        let localSameNameCount = daemonBridge.cachedLocalFilenameCounts(for: cachedAllAssets)[filenameKey] ?? 0

        // 若存在任何同名冲突，必须逐一核对标准化 `abs_path` 后才返回，绝不猜测串图
        if candidates.count > 1 || localSameNameCount > 1 {
            guard let localStdPath else { return nil }
            for daemonId in candidates {
                if let cachedPath = daemonBridge.daemonAbsPathByAssetId[daemonId] {
                    if cachedPath == localStdPath { return daemonId }
                    continue
                }
                if let detail = try? await rpcBackend.assetsDetail(AssetsDetailParams(assetId: daemonId)) {
                    recordDaemonDetailPaths(detail)
                    if daemonBridge.daemonAssetIdByAbsPath[localStdPath] == daemonId {
                        return daemonId
                    }
                }
            }
            return nil
        }

        // 文件名在两端均唯一，验证并缓存
        let uniqueDaemonId = candidates[0]
        if let localStdPath {
            daemonBridge.daemonAssetIdByAbsPath[localStdPath] = uniqueDaemonId
            daemonBridge.daemonAbsPathByAssetId[uniqueDaemonId] = localStdPath
        }
        return uniqueDaemonId
    }

    /// 反向解析后端 `AssetSummary` 对应的本地资产：优先 `abs_path` 精确对齐，消除搜索与同步串图
    func resolveLocalAsset(
        forDaemonItem rpcItem: AssetSummary,
        localByFilename: [String: [AssetSummary]]
    ) async -> AssetSummary? {
        if let knownPath = daemonBridge.daemonAbsPathByAssetId[rpcItem.assetId],
           let localId = assetIdByStandardizedPath[knownPath],
           let cIdx = cachedAllAssetIndexById[localId],
           cIdx < cachedAllAssets.count {
            return cachedAllAssets[cIdx]
        }

        let key = rpcItem.primaryFilename.lowercased()
        guard let localMatches = localByFilename[key], !localMatches.isEmpty else {
            return nil
        }
        if localMatches.count == 1 {
            let only = localMatches[0]
            if let path = allFilePathMap[only.assetId] {
                let std = POTagsDaemonPaths.standardizeFile(path)
                daemonBridge.daemonAssetIdByAbsPath[std] = rpcItem.assetId
                daemonBridge.daemonAbsPathByAssetId[rpcItem.assetId] = std
            }
            return only
        }

        // 本地存在多个同名文件：拉取 `assets.detail` 取 `files[].abs_path` 精确消歧
        let detail: AssetsDetailResult?
        if let cached = daemonBridge.daemonDetailCache[rpcItem.assetId] {
            detail = cached
        } else {
            detail = try? await rpcBackend.assetsDetail(AssetsDetailParams(assetId: rpcItem.assetId))
        }
        if let detail {
            recordDaemonDetailPaths(detail)
            for file in detail.files {
                guard let rawAbs = file.absPath, !rawAbs.isEmpty else { continue }
                let std = POTagsDaemonPaths.standardizeFile(rawAbs)
                if let localId = assetIdByStandardizedPath[std],
                   let cIdx = cachedAllAssetIndexById[localId],
                   cIdx < cachedAllAssets.count {
                    return cachedAllAssets[cIdx]
                }
            }
        }
        return nil
    }
}
