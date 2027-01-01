import Foundation
import SwiftUI
import POTagsCore

/// 仿 Obsidian 多资源库管理、启动目录健康校验与失联兜底恢复扩展
@MainActor
public extension AppStore {
    // MARK: - Startup Validation & Recovery Guard

    /// App 启动唯一入口：
    /// 1. 清理历史遗留的 `potags.daemon.libraryMap.v1` 脆弱缓存；
    /// 2. 校验最近打开的资源库目录与 `potags.sqlite` 是否真实存在；
    /// 3. 若目录已删或外置盘未接入，绝不进入空白/损坏工作区，直接停留在「资源库管理器」引导恢复。
    func bootstrapOnAppLaunch() async {
        libraryRegistry.purgeLegacyDaemonLibraryMap()
        knownLibraries = libraryRegistry.loadRecords()
        Task { await refreshLocalLUTInventory() }
        Task { await bootstrapCloudServicesIfNeeded() }

        guard let savedActiveDir = libraryRegistry.loadActiveDbDir(), !savedActiveDir.isEmpty else {
            if !knownLibraries.isEmpty {
                startupLibraryIssue = nil
                launchPhase = .libraryManager
            } else {
                launchPhase = .onboarding
            }
            return
        }

        let health = LibraryDirectoryInspector.evaluateHealth(forDbDir: savedActiveDir)
        let savedRecord = knownLibraries.first {
            POTagsDaemonPaths.standardizeDirectory($0.dbDir) == savedActiveDir
        }

        if health.isHealthy {
            startupLibraryIssue = nil
            let err = await openExistingLibrary(dbDir: savedActiveDir, fallbackName: savedRecord?.name)
            if let err {
                enterLibraryRecoveryMode(dbDir: savedActiveDir, issue: err)
            }
        } else {
            let libName = savedRecord?.name ?? URL(fileURLWithPath: savedActiveDir).lastPathComponent
            activeLibraryName = libName
            enterLibraryRecoveryMode(
                dbDir: savedActiveDir,
                issue: "无法打开上次使用的资源库「\(libName)」：\(health.detailMessage)"
            )
        }
    }

    private func enterLibraryRecoveryMode(dbDir: String, issue: String) {
        cancelBackgroundWorkers()
        let process = daemonProcess
        Task { @MainActor in
            await process.terminateManagedDaemonAsync()
        }
        daemonBridge.resetForNewLibrary()
        rpcConnected = false
        activeLibraryDbDir = dbDir
        startupLibraryIssue = issue
        hasCompletedInitialSetup = false
        launchPhase = .libraryManager
    }

    // MARK: - Create / Open / Switch / Remove Library

    /// 当前活跃资源库的自定义 SF Symbol 图标名
    var activeLibraryIconSymbol: String {
        let std = POTagsDaemonPaths.standardizeDirectory(activeLibraryDbDir)
        return knownLibraries.first(where: {
            POTagsDaemonPaths.standardizeDirectory($0.dbDir) == std
        })?.resolvedIconSymbol ?? KnownLibraryRecord.defaultIconSymbol
    }

    /// 更新指定资源库的自定义图标（持久化到注册表并即时刷新侧栏/设置）
    func updateLibraryIcon(dbDir: String, iconSymbol: String) {
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        guard !std.isEmpty else { return }
        if !knownLibraries.contains(where: { POTagsDaemonPaths.standardizeDirectory($0.dbDir) == std }) {
            knownLibraries = libraryRegistry.upsert(
                name: activeLibraryName,
                dbDir: std,
                iconSymbol: iconSymbol,
                markActive: std == POTagsDaemonPaths.standardizeDirectory(activeLibraryDbDir)
            )
        } else {
            knownLibraries = libraryRegistry.updateIcon(dbDir: std, iconSymbol: iconSymbol)
        }
    }

    /// 新建独立资源库（选名称 + 数据库目录 + 初始只读原图目录）并优雅重启 `potagsd`
    @discardableResult
    func createAndOpenLibrary(
        name rawName: String,
        dbDir rawDbDir: String,
        rootPaths: [String],
        iconSymbol: String? = nil
    ) async -> String? {
        let stdDbDir = POTagsDaemonPaths.standardizeDirectory(rawDbDir)
        guard !stdDbDir.isEmpty else {
            return "请先选择资源库数据库存放目录"
        }
        let cleanName = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveName = cleanName.isEmpty ? URL(fileURLWithPath: stdDbDir).lastPathComponent : cleanName

        do {
            try FileManager.default.createDirectory(atPath: stdDbDir, withIntermediateDirectories: true)
        } catch {
            return "无法创建资源库目录：\(error.localizedDescription)"
        }

        let normalizedRoots = Array(
            Set(rootPaths.map { POTagsDaemonPaths.standardizeDirectory($0) }.filter { !$0.isEmpty })
        ).sorted()

        // 切库前先等待旧 `potagsd` 优雅退出释放锁与 socket，避免新库未建库就被体检为缺失
        await daemonProcess.terminateManagedDaemonAsync()
        daemonBridge.resetForNewLibrary()
        rpcConnected = false
        startupLibraryIssue = nil

        await startLibraryScanAndEnter(
            libraryName: effectiveName,
            dbDir: stdDbDir,
            rootPaths: normalizedRoots
        )
        guard rpcConnected else {
            return startupLibraryIssue ?? "无法连接本地引擎"
        }

        knownLibraries = libraryRegistry.upsert(
            name: effectiveName,
            dbDir: stdDbDir,
            rootPaths: normalizedRoots,
            assetCount: max(totalLibraryAssetCount, cachedAllAssets.count),
            iconSymbol: iconSymbol,
            markActive: true
        )
        showLibraryManagerSheet = false
        return nil
    }

    /// 打开或切换至已有资源库目录（校验含 `potags.sqlite` 后优雅重启 `potagsd` 并按 `library.list` 恢复）
    @discardableResult
    func openExistingLibrary(dbDir rawDbDir: String, fallbackName: String? = nil) async -> String? {
        let stdDbDir = POTagsDaemonPaths.standardizeDirectory(rawDbDir)
        let health = LibraryDirectoryInspector.evaluateHealth(forDbDir: stdDbDir)
        guard health.isHealthy else {
            return health.detailMessage
        }

        let inspected = LibraryDirectoryInspector.inspectReadOnly(dbDir: stdDbDir)
        let resolvedName = inspected?.name
            ?? fallbackName
            ?? knownLibraries.first(where: { POTagsDaemonPaths.standardizeDirectory($0.dbDir) == stdDbDir })?.name
            ?? URL(fileURLWithPath: stdDbDir).lastPathComponent
        let inspectedRoots = inspected?.roots.map(\.absPath) ?? []
        let cachedRoots = knownLibraries.first(where: {
            POTagsDaemonPaths.standardizeDirectory($0.dbDir) == stdDbDir
        })?.cachedRootPaths ?? []
        let rootPaths = !inspectedRoots.isEmpty ? inspectedRoots : cachedRoots

        await daemonProcess.terminateManagedDaemonAsync()
        daemonBridge.resetForNewLibrary()
        rpcConnected = false
        startupLibraryIssue = nil

        await startLibraryScanAndEnter(
            libraryName: resolvedName,
            dbDir: stdDbDir,
            rootPaths: rootPaths
        )
        guard rpcConnected else {
            return startupLibraryIssue ?? "无法连接本地引擎"
        }

        knownLibraries = libraryRegistry.upsert(
            name: resolvedName,
            dbDir: stdDbDir,
            rootPaths: rootPaths,
            assetCount: max(totalLibraryAssetCount, inspected?.assetCount ?? 0),
            markActive: true
        )
        showLibraryManagerSheet = false
        return nil
    }

    /// 仅从最近打开清单移除记录，绝不删除磁盘上的 `potags.sqlite` 或任何原图
    func removeLibraryFromRegistry(dbDir: String) {
        let std = POTagsDaemonPaths.standardizeDirectory(dbDir)
        knownLibraries = libraryRegistry.remove(dbDir: std)
        showToast("已从资源库清单移除（磁盘文件未改动）")
    }

    /// 将当前活跃资源库的名称、目录清单与资产计数同步持久化到注册表
    func persistActiveLibrarySnapshotToRegistry() {
        let stdDbDir = POTagsDaemonPaths.standardizeDirectory(activeLibraryDbDir)
        guard !stdDbDir.isEmpty else { return }
        let combinedRoots = (dataSourceMode == .localFolder ? (watchRoots + daemonBridge.daemonRoots) : daemonBridge.daemonRoots)
        let rootPaths = Array(
            Set(combinedRoots.map { POTagsDaemonPaths.standardizeDirectory($0.absPath) }.filter { !$0.isEmpty })
        ).sorted()
        knownLibraries = libraryRegistry.upsert(
            name: activeLibraryName,
            dbDir: stdDbDir,
            rootPaths: rootPaths,
            assetCount: max(totalLibraryAssetCount, cachedAllAssets.count),
            markActive: true
        )
    }

    // MARK: - Watch Roots Inspection & Operations (Package D library.*)

    /// 获取指定资源库的已链接原文件目录（活跃库优先走实时 `library.list_roots`，非活跃库只读探测 `potags.sqlite`）
    func loadWatchRootsForManager(dbDir rawDbDir: String) async -> [WatchRootInfo] {
        let stdTarget = POTagsDaemonPaths.standardizeDirectory(rawDbDir)
        let stdActive = POTagsDaemonPaths.standardizeDirectory(activeLibraryDbDir)

        let original = rpcBackend
        let libraryID = activeLibraryId

        if stdTarget == stdActive, rpcConnected, let libId = daemonBridge.daemonLibraryId {
            if let res = try? await original.libraryListRoots(LibraryListRootsParams(libraryId: libId)) {
                guard !Task.isCancelled, rpcBackend === original, activeLibraryId == libraryID,
                      rpcConnected, daemonBridge.daemonLibraryId == libId,
                      POTagsDaemonPaths.standardizeDirectory(activeLibraryDbDir) == stdTarget else { return [] }
                let mapped = res.roots.map { $0.toWatchRootInfo() }
                daemonBridge.daemonRoots = mapped
                daemonBridge.syncedRootPaths = mapped.map { POTagsDaemonPaths.standardizeDirectory($0.absPath) }
                if dataSourceMode == .localFolder && !watchRoots.isEmpty {
                    var seen = Set(mapped.map { POTagsDaemonPaths.standardizeDirectory($0.absPath) })
                    var merged = mapped
                    for localRoot in watchRoots where seen.insert(POTagsDaemonPaths.standardizeDirectory(localRoot.absPath)).inserted {
                        merged.append(localRoot)
                    }
                    return merged
                }
                if !mapped.isEmpty { return mapped }
            }
        }

        guard !Task.isCancelled, activeLibraryId == libraryID, rpcBackend === original else { return [] }
        let cached = knownLibraries.first(where: {
            POTagsDaemonPaths.standardizeDirectory($0.dbDir) == stdTarget
        })?.cachedRootPaths ?? []
        let snapshot = await LibraryHealthSnapshot.inspectRoots(
            directory: stdTarget, live: stdTarget == stdActive ? watchRoots : [], cached: cached
        )
        guard !Task.isCancelled, activeLibraryId == libraryID, rpcBackend === original,
              POTagsDaemonPaths.standardizeDirectory(activeLibraryDbDir) == stdActive else { return [] }
        return snapshot
    }

    /// 对指定监听目录（或全部在线目录）执行增量扫描（`library.rescan_root` + 同步本地视图）
    func rescanActiveLibraryRoot(rootId: String?) async -> Result<String, POTagsBackendError> {
        guard rpcConnected, let libId = daemonBridge.daemonLibraryId else {
            let roots = watchRoots.map(\.absPath)
            guard !roots.isEmpty else {
                return .failure(.invalidState("当前资源库尚未链接任何原图目录"))
            }
            await startLibraryScanAndEnter(libraryName: activeLibraryName, dbDir: activeLibraryDbDir, rootPaths: roots)
            return .success("已完成本地目录重新扫描")
        }

        do {
            let res = try await rpcBackend.libraryRescanRoot(
                LibraryRescanRootParams(libraryId: libId, rootId: rootId)
            )
            await refreshDaemonRoots(libraryId: libId)
            await refreshDaemonAssetLookup(libraryId: libId, force: true)
            await refreshJobs()

            if dataSourceMode == .localFolder, (res.addedAssets > 0 || res.markedMissing > 0 || res.recoveredFiles > 0) {
                let latestPaths = daemonBridge.daemonRoots.map(\.absPath)
                if !latestPaths.isEmpty {
                    _ = await localBackend.loadLocalDirectories(
                        libraryName: activeLibraryName,
                        dbDir: activeLibraryDbDir,
                        rootPaths: latestPaths
                    )
                }
            }
            await refreshAll()
            persistActiveLibrarySnapshotToRegistry()

            let summary = "增量扫描完成：新增 \(res.addedAssets) · 缺失 \(res.markedMissing) · 恢复 \(res.recoveredFiles)"
            showSuccessToast(summary)
            return .success(summary)
        } catch let err as POTagsBackendError {
            return .failure(err)
        } catch {
            return .failure(.invalidState(error.localizedDescription))
        }
    }

    /// 移除已链接的原文件目录（绝不删除磁盘物理原图），同步更新后端 `library.remove_root` 与本地状态
    func unlinkWatchRootFromActiveLibrary(root: WatchRootInfo) async -> Result<String, POTagsBackendError> {
        let stdTargetPath = POTagsDaemonPaths.standardizeDirectory(root.absPath)

        // 先停止本地内存状态与后台分析任务，避免移出期间继续注入旧目录资产
        if dataSourceMode != .unixSocketRPC {
            let localRootId = watchRoots.first(where: {
                $0.rootId == root.rootId || POTagsDaemonPaths.standardizeDirectory($0.absPath) == stdTargetPath
            })?.rootId ?? root.rootId
            await localBackend.removeWatchRoot(rootId: localRootId)
            watchRoots.removeAll {
                $0.rootId == root.rootId || POTagsDaemonPaths.standardizeDirectory($0.absPath) == stdTargetPath
            }
        }

        if let libId = await resolveOrConnectDaemonLibraryId() {
            let daemonRootId = daemonBridge.daemonRoots.first(where: {
                $0.rootId == root.rootId || POTagsDaemonPaths.standardizeDirectory($0.absPath) == stdTargetPath
            })?.rootId ?? root.rootId

            do {
                _ = try await rpcBackend.libraryRemoveRoot(
                    LibraryRemoveRootParams(libraryId: libId, rootId: daemonRootId)
                )
            } catch let err as POTagsBackendError {
                // 若后端已不存在该 root（例如此前已被删除），当且仅当剩余目录为空时继续执行清库同步，避免报假错卡死
                if !watchRoots.isEmpty {
                    return .failure(err)
                }
            } catch {
                if !watchRoots.isEmpty {
                    return .failure(.invalidState(error.localizedDescription))
                }
            }
            await refreshDaemonRoots(libraryId: libId)
            if watchRoots.isEmpty && daemonBridge.daemonRoots.isEmpty {
                _ = try? await rpcBackend.libraryClearIndex(LibraryClearIndexParams(libraryId: libId))
            }
            await refreshDaemonAssetLookup(libraryId: libId, force: true)
        }

        if watchRoots.isEmpty && daemonBridge.daemonRoots.isEmpty {
            cancelBackgroundWorkers()
            assets = []; cachedAllAssets = []; gridItems = []; offlineItemsInCurrentScope = []
            assetIndexById = [:]; cachedAllAssetIndexById = [:]
            localFilePathMap = [:]; allFilePathMap = [:]; assetIdByStandardizedPath = [:]
            people = []; selectionState.clear(); lightboxAssetId = nil
            totalLibraryAssetCount = 0; totalAssetCount = 0; photoCount = 0; videoCount = 0
            mediaCountSubtitle = "0 张照片"
        }

        await refreshAll()
        await refreshJobs()
        persistActiveLibrarySnapshotToRegistry()
        let msg = "已移除链接「\(root.displayName)」（原图未删除）"
        showToast(msg)
        return .success(msg)
    }

    /// 确保后端 `potagsd` 已拉起并返回真实 `library_id`，供移出目录/清空索引直达 SQLite 真相源。
    func resolveOrConnectDaemonLibraryId() async -> String? {
        if rpcConnected, let libId = daemonBridge.daemonLibraryId, !libId.isEmpty {
            return libId
        }
        guard !activeLibraryDbDir.isEmpty else { return nil }
        let started = await ensureBackendDaemonStarted(forDbDir: activeLibraryDbDir)
        guard started, rpcConnected else { return nil }
        if let listRes = try? await rpcBackend.libraryList() {
            if let existing = listRes.defaultLibraryId, !existing.isEmpty {
                daemonBridge.daemonLibraryId = existing
                await refreshDaemonRoots(libraryId: existing)
                return existing
            }
            if let first = listRes.libraries.first(where: { $0.mergeState == "active" }) {
                daemonBridge.daemonLibraryId = first.libraryId
                await refreshDaemonRoots(libraryId: first.libraryId)
                return first.libraryId
            }
        }
        return daemonBridge.daemonLibraryId
    }
}
