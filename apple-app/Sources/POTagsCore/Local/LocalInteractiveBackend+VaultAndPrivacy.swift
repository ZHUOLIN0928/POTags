import Foundation

/// 本地交互引擎的私密保险箱与隐私/票据保护扩展（与 Rust `potagsd` 包 C 100% 行为对齐）
public extension LocalInteractiveBackend {
    // MARK: - Privacy Guard Signal Helpers

    func applyLocalPrivacyGuardAction(asset: inout AssetSummary, payload: JSONValue) -> AssetsUpsertSignalResult {
        let action = payload.objectValue?["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var signals = asset.signals ?? []
        let sigId = "signal-\(asset.assetId)-privacy-guard"
        var existingObj = signals.first(where: { $0.extractorName == "potags_privacy_guard" })?.payloadJson?.objectValue ?? [
            "nsfw_level": .string("safe"),
            "document_types": .array([]),
            "is_document_or_receipt": .bool(false),
            "has_sensitive_id": .bool(false),
            "reasons": .array([])
        ]
        if action == "mark_safe" {
            existingObj["user_reviewed_safe"] = .bool(true)
            existingObj["suggest_vault"] = .bool(false)
        }
        let updatedSig = AssetSignal(
            signalId: sigId,
            signalType: "exif_extended",
            extractorName: "potags_privacy_guard",
            extractorVersion: "1",
            confidence: action == "mark_safe" ? 0.0 : 0.9,
            textSummary: existingObj["document_types"]?.arrayValue?.compactMap(\.stringValue).joined(separator: " ") ?? "",
            payloadJson: .object(existingObj)
        )
        signals.removeAll { $0.extractorName == "potags_privacy_guard" }
        signals.append(updatedSig)
        asset.signals = signals
        assetsById[asset.assetId] = asset
        searchCorpusByAssetId.removeValue(forKey: asset.assetId)
        appendLog("已更新隐私保护状态：\(asset.primaryFilename)")
        return AssetsUpsertSignalResult(signalId: sigId)
    }

    /// 批量合入来自 `potagsd` 或本地 OCR 的隐私/票据信号
    func applyPrivacyGuardSignals(_ signalsByAssetId: [String: AssetSignal]) {
        guard !signalsByAssetId.isEmpty else { return }
        for (aid, sig) in signalsByAssetId {
            guard var asset = assetsById[aid] else { continue }
            var sigs = asset.signals ?? []
            sigs.removeAll { $0.extractorName == "potags_privacy_guard" }
            sigs.append(sig)
            asset.signals = sigs
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
        }
    }

    /// 批量合入 Apple Vision 检测到的二维码信号（供「二维码」智能相簿与关键词检索立即可用）
    func applyQRCodeSignals(_ signalsByAssetId: [String: AssetSignal]) {
        guard !signalsByAssetId.isEmpty else { return }
        for (aid, sig) in signalsByAssetId {
            guard var asset = assetsById[aid] else { continue }
            var sigs = asset.signals ?? []
            sigs.removeAll { $0.signalType == "qr_code" }
            sigs.append(sig)
            asset.signals = sigs
            assetsById[aid] = asset
            searchCorpusByAssetId.removeValue(forKey: aid)
        }
    }

    /// 统计并构建全部智能分类相簿（含新增的「二维码」分类）
    func buildSmartAlbumsListResult() -> AlbumsListResult {
        var total = 0
        var cameraCount = 0
        var aiCount = 0
        var ocrCount = 0
        var qrCount = 0
        var offlineCount = 0
        var favCount = 0
        var dupCount = 0
        var blurryCount = 0
        var docsReceiptsCount = 0
        var privacyReviewCount = 0
        var photoOnlyCount = 0
        var videoOnlyCount = 0

        for id in assetOrder {
            guard !vaultedAssetIds.contains(id), let asset = assetsById[id] else { continue }
            if !asset.isOnline {
                offlineCount += 1
                continue
            }
            total += 1
            if asset.mediaKind == .video { videoOnlyCount += 1 } else { photoOnlyCount += 1 }
            if asset.aiProvenanceKind == .cameraOriginal || asset.aiProvenanceKind == .c2paVerified {
                cameraCount += 1
            } else if asset.aiProvenanceKind == .aiGenerated || asset.aiProvenanceKind == .aiAssisted {
                aiCount += 1
            }
            if asset.hasOCRText { ocrCount += 1 }
            if asset.isFavorite { favCount += 1 }
            if asset.signals?.contains(where: { $0.signalType == "phash" && $0.payloadJson?.objectValue?["is_duplicate"]?.boolValue == true }) == true { dupCount += 1 }
            if asset.signals?.contains(where: { $0.signalType == "quality_score" && $0.payloadJson?.objectValue?["is_blurry"]?.boolValue == true }) == true { blurryCount += 1 }
            if asset.signals?.contains(where: { $0.signalType == "qr_code" && $0.payloadJson?.objectValue?["has_qr_code"]?.boolValue == true }) == true { qrCount += 1 }
            if let privObj = asset.signals?.first(where: { $0.extractorName == "potags_privacy_guard" })?.payloadJson?.objectValue {
                if privObj["is_document_or_receipt"]?.boolValue == true { docsReceiptsCount += 1 }
                if privObj["suggest_vault"]?.boolValue == true { privacyReviewCount += 1 }
            }
        }

        let favPeopleCount = people.filter { !hiddenPersonIds.contains($0.personId) && favoritePersonIds.contains($0.personId) }.count
        let smartAlbums: [AlbumSummary] = [
            AlbumSummary(albumId: "smart-photos", title: "照片", albumKind: .smartCategory, systemSymbol: "photo", assetCount: photoOnlyCount),
            AlbumSummary(albumId: "smart-videos", title: "视频", albumKind: .smartCategory, systemSymbol: "video", assetCount: videoOnlyCount),
            AlbumSummary(albumId: "smart-recent", title: "最近导入", albumKind: .smartCategory, systemSymbol: "clock", assetCount: min(total, 50)),
            AlbumSummary(albumId: "smart-camera", title: "相机拍摄", albumKind: .smartCategory, systemSymbol: "camera", assetCount: cameraCount),
            AlbumSummary(albumId: "smart-ai-generated", title: "AI 生成与辅助", albumKind: .smartCategory, systemSymbol: "sparkles", assetCount: aiCount),
            AlbumSummary(albumId: "smart-has-ocr", title: "含文字", albumKind: .smartCategory, systemSymbol: "text.viewfinder", assetCount: ocrCount),
            AlbumSummary(albumId: "smart-qrcodes", title: "二维码", albumKind: .smartCategory, systemSymbol: "qrcode", assetCount: qrCount),
            AlbumSummary(albumId: "smart-documents-receipts", title: "票据与证件", albumKind: .smartCategory, systemSymbol: "doc.text.viewfinder", assetCount: docsReceiptsCount),
            AlbumSummary(albumId: "smart-offline", title: "离线项目", albumKind: .smartCategory, systemSymbol: "externaldrive.badge.minus", assetCount: offlineCount),
            AlbumSummary(albumId: "smart-favorites", title: "个人收藏", albumKind: .smartCategory, systemSymbol: "heart", assetCount: favCount + favPeopleCount),
            AlbumSummary(albumId: "smart-duplicates", title: "重复照片", albumKind: .smartCategory, systemSymbol: "square.on.square", assetCount: dupCount),
            AlbumSummary(albumId: "smart-blurry", title: "模糊照片", albumKind: .smartCategory, systemSymbol: "aqi.medium", assetCount: blurryCount),
            AlbumSummary(albumId: "smart-privacy-review", title: "待检私密建议", albumKind: .smartCategory, systemSymbol: "lock.shield", assetCount: privacyReviewCount)
        ]

        syncUserAlbumCounts()
        return AlbumsListResult(smartAlbums: smartAlbums, userAlbums: userAlbums)
    }

    // MARK: - Local Fallback & Mirror State for Private Vault

    func syncVaultedAssetIds(_ ids: Set<String>) {
        vaultedAssetIds = ids
    }

    func markAssetsVaulted(_ ids: [String], vaulted: Bool) {
        for id in ids {
            guard assetsById[id] != nil else { continue }
            if vaulted {
                vaultedAssetIds.insert(id)
            } else {
                vaultedAssetIds.remove(id)
            }
            searchCorpusByAssetId.removeValue(forKey: id)
        }
        syncUserAlbumCounts()
    }

    func localVaultStatus(libraryId: String, touchIdSupported: Bool, biometryType: String) -> VaultStatusResult {
        VaultStatusResult(
            libraryId: libraryId,
            configured: localVaultPassphrase != nil,
            locked: localVaultLocked,
            touchIdSupported: touchIdSupported,
            biometryType: biometryType,
            touchIdEnabled: localVaultTouchIdEnabled,
            autoLockSecs: localVaultAutoLockSecs,
            vaultedAssetCount: vaultedAssetIds.count
        )
    }

    func localVaultSetup(
        passphrase: String,
        enableTouchId: Bool,
        autoLockSecs: Int?
    ) throws -> VaultSetupResult {
        guard passphrase.count >= 4 else {
            throw POTagsBackendError.rpc(code: .invalidParams, rawCode: -32602, message: "主口令至少需要 4 个字符")
        }
        localVaultPassphrase = passphrase
        localVaultTouchIdEnabled = enableTouchId
        if let secs = autoLockSecs {
            localVaultAutoLockSecs = max(30, secs)
        }
        localVaultLocked = false
        appendLog("已初始化本地私密保险箱")
        return VaultSetupResult(configured: true, locked: false, touchIdEnabled: enableTouchId)
    }

    func localVaultUnlock(passphrase: String?, biometricVerified: Bool = false) throws -> VaultUnlockResult {
        guard let stored = localVaultPassphrase else {
            throw POTagsBackendError.rpc(code: .vaultLocked, rawCode: -32004, message: "私密保险箱尚未初始化")
        }
        if biometricVerified {
            guard localVaultTouchIdEnabled else {
                throw POTagsBackendError.rpc(code: .cryptoAuthFailed, rawCode: -32005, message: "尚未启用触控 ID 解锁")
            }
        } else if passphrase != stored {
            throw POTagsBackendError.rpc(code: .cryptoAuthFailed, rawCode: -32005, message: "口令不正确")
        }
        localVaultLocked = false
        return VaultUnlockResult(locked: false, autoLockSecs: localVaultAutoLockSecs)
    }

    func localVaultLock() -> VaultLockResult {
        let wasUnlocked = !localVaultLocked
        localVaultLocked = true
        return VaultLockResult(locked: true, wasUnlocked: wasUnlocked)
    }

    func localVaultChangePassphrase(oldPassphrase: String, newPassphrase: String) throws -> VaultChangePassphraseResult {
        guard let stored = localVaultPassphrase else {
            throw POTagsBackendError.rpc(code: .vaultLocked, rawCode: -32004, message: "私密保险箱尚未初始化")
        }
        guard oldPassphrase == stored else {
            throw POTagsBackendError.rpc(code: .cryptoAuthFailed, rawCode: -32005, message: "当前口令不正确")
        }
        guard newPassphrase.count >= 4 else {
            throw POTagsBackendError.rpc(code: .invalidParams, rawCode: -32602, message: "新口令至少需要 4 个字符")
        }
        localVaultPassphrase = newPassphrase
        return VaultChangePassphraseResult(updated: true)
    }

    func localVaultMoveIn(assetIds: [String]) throws -> VaultMoveInResult {
        guard !localVaultLocked else {
            throw POTagsBackendError.rpc(code: .vaultLocked, rawCode: -32004, message: "私密保险箱处于锁定状态")
        }
        var moved = 0
        for id in assetIds where assetsById[id] != nil && !vaultedAssetIds.contains(id) {
            vaultedAssetIds.insert(id)
            moved += 1
        }
        syncUserAlbumCounts()
        return VaultMoveInResult(movedIn: moved)
    }

    func localVaultMoveOut(assetIds: [String]) throws -> VaultMoveOutResult {
        guard !localVaultLocked else {
            throw POTagsBackendError.rpc(code: .vaultLocked, rawCode: -32004, message: "私密保险箱处于锁定状态")
        }
        var restored = 0
        for id in assetIds where vaultedAssetIds.contains(id) {
            vaultedAssetIds.remove(id)
            restored += 1
        }
        syncUserAlbumCounts()
        return VaultMoveOutResult(movedOut: restored)
    }

    func localVaultList() throws -> VaultListResult {
        guard !localVaultLocked else {
            throw POTagsBackendError.rpc(code: .vaultLocked, rawCode: -32004, message: "私密保险箱处于锁定状态")
        }
        let items = assetOrder.filter { vaultedAssetIds.contains($0) }.compactMap { assetsById[$0] }
        return VaultListResult(items: items, totalCount: items.count)
    }

    func localVaultPreview(assetId: String) throws -> VaultPreviewResult {
        guard !localVaultLocked else {
            throw POTagsBackendError.rpc(code: .vaultLocked, rawCode: -32004, message: "私密保险箱处于锁定状态")
        }
        guard vaultedAssetIds.contains(assetId), let path = assetFileURLById[assetId] else {
            throw POTagsBackendError.rpc(code: .assetNotFound, rawCode: -32003, message: "未找到保险箱资产")
        }
        return VaultPreviewResult(assetId: assetId, previewPath: path)
    }
}
