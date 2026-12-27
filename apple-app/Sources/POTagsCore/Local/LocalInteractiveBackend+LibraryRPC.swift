import Foundation

extension LocalInteractiveBackend {
    // MARK: - Library & Export Contract Methods (POTagsBackendClient)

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
}
