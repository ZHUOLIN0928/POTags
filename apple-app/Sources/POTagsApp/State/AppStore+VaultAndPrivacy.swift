import Foundation
import SwiftUI
import POTagsCore

/// 私密保险箱（Argon2id + XChaCha20-Poly1305 + Touch ID）与隐私/票据保护闭环动作扩展
@MainActor
public extension AppStore {
    /// 当前生效的保险箱目标库 ID（优先使用 Rust `potagsd` 镜像库以实现真实文件级 AEAD 加密）
    var effectiveVaultLibraryId: String? {
        if dataSourceMode == .unixSocketRPC {
            return activeLibraryId
        }
        if rpcConnected, let daemonId = daemonBridge.daemonLibraryId, !daemonId.isEmpty {
            return daemonId
        }
        return nil
    }

    var isUsingRealEncryptedVault: Bool {
        effectiveVaultLibraryId != nil
    }

    /// 判断某资产在当前设置下是否应显示「小眼睛 + 高斯模糊」敏感媒体保护遮罩
    func isSensitiveContentProtected(for asset: AssetSummary, detail: AssetsDetailResult? = nil) -> Bool {
        guard preferences.enableSensitiveContentBlur else { return false }
        guard !vaultState.isSensitiveRevealed(asset.assetId) else { return false }
        return PrivacyGuardPresentation.requiresSensitiveBlur(for: asset, detail: detail)
    }

    func refreshVaultStatus() async {
        let bio = VaultBiometricKeychain.probeBiometry()
        if let libId = effectiveVaultLibraryId {
            do {
                let res = try await rpcBackend.vaultStatus(VaultStatusParams(libraryId: libId))
                vaultState.status = res
                if res.locked {
                    vaultState.clearUnlockedData()
                }
                return
            } catch {
                // Fall back to local status when daemon is restarting or unavailable
            }
        }
        vaultState.status = await localBackend.localVaultStatus(
            libraryId: activeLibraryId,
            touchIdSupported: bio.supported,
            biometryType: bio.typeName
        )
        if vaultState.status.locked {
            vaultState.clearUnlockedData()
        }
    }

    @discardableResult
    func setupVault(passphrase: String, enableTouchId: Bool, autoLockSecs: Int) async -> Bool {
        let trimmed = passphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else {
            vaultState.triggerAuthErrorShake("主口令至少需要 4 个字符")
            return false
        }
        vaultState.isBusy = true
        vaultState.errorMessage = nil
        defer { vaultState.isBusy = false }

        let targetKeyId = effectiveVaultLibraryId ?? activeLibraryId
        var bioEnabled = enableTouchId
        var bioSecret = enableTouchId ? VaultBiometricKeychain.generateRandomSecretHex() : nil
        var keychainUnavailable = false
        if let secret = bioSecret {
            if !VaultBiometricKeychain.storeSecret(secret, forLibrary: targetKeyId) {
                bioSecret = nil
                bioEnabled = false
                keychainUnavailable = true
            }
        } else {
            VaultBiometricKeychain.deleteSecret(forLibrary: targetKeyId)
        }

        do {
            if let libId = effectiveVaultLibraryId {
                _ = try await rpcBackend.vaultSetup(
                    VaultSetupParams(
                        libraryId: libId,
                        passphrase: trimmed,
                        enableTouchId: bioEnabled,
                        biometricSecret: bioSecret,
                        autoLockSecs: autoLockSecs
                    )
                )
            } else {
                _ = try await localBackend.localVaultSetup(
                    passphrase: trimmed,
                    enableTouchId: bioEnabled,
                    autoLockSecs: autoLockSecs
                )
            }
            await refreshVaultStatus()
            await refreshVaultItems()
            armVaultAutoLockTimer()
            showSuccessToast(keychainUnavailable ? "保险箱已启用（钥匙串不可用，已回退主口令解锁）" : "私密保险箱已启用")
            await flushPendingVaultMoveIfNeeded()
            return true
        } catch {
            vaultState.triggerAuthErrorShake(friendlyVaultError(error))
            return false
        }
    }

    @discardableResult
    func unlockVault(passphrase: String) async -> Bool {
        guard !passphrase.isEmpty else {
            vaultState.triggerAuthErrorShake("请输入主口令")
            return false
        }
        vaultState.isBusy = true
        vaultState.errorMessage = nil
        defer { vaultState.isBusy = false }

        do {
            if let libId = effectiveVaultLibraryId {
                _ = try await rpcBackend.vaultUnlock(
                    VaultUnlockParams(libraryId: libId, passphrase: passphrase)
                )
            } else {
                _ = try await localBackend.localVaultUnlock(passphrase: passphrase, biometricVerified: false)
            }
            await refreshVaultStatus()
            await refreshVaultItems()
            armVaultAutoLockTimer()
            await flushPendingVaultMoveIfNeeded()
            return true
        } catch {
            vaultState.triggerAuthErrorShake(friendlyVaultError(error))
            return false
        }
    }

    @discardableResult
    func unlockVaultWithTouchID() async -> Bool {
        vaultState.isBusy = true
        vaultState.errorMessage = nil
        defer { vaultState.isBusy = false }

        let targetKeyId = effectiveVaultLibraryId ?? activeLibraryId
        let (secret, _) = await VaultBiometricKeychain.retrieveSecretWithTouchID(forLibrary: targetKeyId)
        guard let secret, !secret.isEmpty else {
            vaultState.triggerAuthErrorShake("触控 ID 验证未通过或尚未绑定，请使用主口令解锁")
            return false
        }

        do {
            if let libId = effectiveVaultLibraryId {
                _ = try await rpcBackend.vaultUnlock(
                    VaultUnlockParams(
                        libraryId: libId,
                        biometricSecret: secret,
                        useSystemBiometric: false
                    )
                )
            } else {
                _ = try await localBackend.localVaultUnlock(passphrase: nil, biometricVerified: true)
            }
            await refreshVaultStatus()
            await refreshVaultItems()
            armVaultAutoLockTimer()
            await flushPendingVaultMoveIfNeeded()
            return true
        } catch {
            vaultState.triggerAuthErrorShake(friendlyVaultError(error))
            return false
        }
    }

    func lockVault(silent: Bool = false) async {
        vaultState.cancelAutoLockTimer()
        if let libId = effectiveVaultLibraryId {
            _ = try? await rpcBackend.vaultLock(VaultLockParams(libraryId: libId))
        } else {
            _ = await localBackend.localVaultLock()
        }
        withAnimation(POTagsTheme.springRecede) {
            vaultState.clearUnlockedData()
        }
        await refreshVaultStatus()
        if !silent {
            showToast("私密保险箱已锁定")
        }
    }

    @discardableResult
    func changeVaultPassphrase(oldPassphrase: String, newPassphrase: String) async -> (Bool, String) {
        let newTrimmed = newPassphrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard newTrimmed.count >= 4 else {
            return (false, "新口令至少需要 4 个字符")
        }
        do {
            if let libId = effectiveVaultLibraryId {
                _ = try await rpcBackend.vaultChangePassphrase(
                    VaultChangePassphraseParams(
                        libraryId: libId,
                        oldPassphrase: oldPassphrase,
                        newPassphrase: newTrimmed
                    )
                )
            } else {
                _ = try await localBackend.localVaultChangePassphrase(
                    oldPassphrase: oldPassphrase,
                    newPassphrase: newTrimmed
                )
            }
            showSuccessToast("私密保险箱主口令已更新")
            return (true, "主口令已更新")
        } catch {
            return (false, friendlyVaultError(error))
        }
    }

    func refreshVaultItems() async {
        guard !vaultState.status.locked else {
            vaultState.clearUnlockedData()
            return
        }
        do {
            let res: VaultListResult
            if let libId = effectiveVaultLibraryId {
                res = try await rpcBackend.vaultList(VaultListParams(libraryId: libId, limit: 500))
            } else {
                res = try await localBackend.localVaultList()
            }
            vaultState.items = res.items
            var paths = vaultState.previewPathsByAssetId
            let missingIds = res.items.map(\.assetId).filter { id in
                guard let cached = paths[id] else { return true }
                return !FileManager.default.fileExists(atPath: cached)
            }
            vaultState.gridItems = res.items.map { AssetGridItem(asset: $0, filePath: paths[$0.assetId]) }

            if !missingIds.isEmpty {
                let libId = effectiveVaultLibraryId; let rpc = rpcBackend; let local = localBackend
                await withTaskGroup(of: (String, String?).self) { group in
                    var nextIndex = 0
                    func enqueueNext() {
                        guard nextIndex < missingIds.count else { return }
                        let id = missingIds[nextIndex]; nextIndex += 1
                        group.addTask {
                            if let libId { return (id, (try? await rpc.vaultPreview(VaultPreviewParams(libraryId: libId, assetId: id)))?.previewPath) }
                            return (id, (try? await local.localVaultPreview(assetId: id))?.previewPath)
                        }
                    }
                    for _ in 0..<min(6, missingIds.count) { enqueueNext() }
                    for await (id, preview) in group { if let preview { paths[id] = preview }; enqueueNext() }
                }
                guard !vaultState.status.locked else { return }
                vaultState.previewPathsByAssetId = paths
                vaultState.gridItems = res.items.map { AssetGridItem(asset: $0, filePath: paths[$0.assetId]) }
            }
        } catch {
            if case POTagsBackendError.rpc(let code, _, _) = error, code == .vaultLocked {
                vaultState.clearUnlockedData()
                await refreshVaultStatus()
            } else {
                vaultState.errorMessage = friendlyVaultError(error)
            }
        }
    }

    func fetchVaultPreviewPath(assetId: String) async -> String? {
        if let cached = vaultState.previewPathsByAssetId[assetId],
           FileManager.default.fileExists(atPath: cached) {
            return cached
        }
        do {
            let res: VaultPreviewResult
            if let libId = effectiveVaultLibraryId {
                res = try await rpcBackend.vaultPreview(VaultPreviewParams(libraryId: libId, assetId: assetId))
            } else {
                res = try await localBackend.localVaultPreview(assetId: assetId)
            }
            vaultState.previewPathsByAssetId[assetId] = res.previewPath
            return res.previewPath
        } catch {
            return nil
        }
    }

    /// 统一移入保险箱入口：若未启用或已锁定，则唤起极简认证弹窗，认证完成后自动执行移入闭环
    func requestMoveAssetsToVault(_ assetIds: [String]) async {
        let uniqueIds = Array(Set(assetIds)).filter { !$0.isEmpty }
        guard !uniqueIds.isEmpty else { return }
        await refreshVaultStatus()
        if !vaultState.status.configured || vaultState.status.locked {
            vaultState.pendingMoveAssetIds = uniqueIds
            vaultState.errorMessage = nil
            vaultState.showAuthSheetForMove = true
            return
        }
        await performMoveAssetsToVault(uniqueIds)
    }

    func performMoveAssetsToVault(_ assetIds: [String]) async {
        guard !assetIds.isEmpty else { return }
        vaultState.isBusy = true
        defer { vaultState.isBusy = false }

        do {
            let movedCount: Int
            var usedRealEncryption = false
            let res: VaultMoveInResult
            if let libId = effectiveVaultLibraryId, dataSourceMode == .unixSocketRPC {
                res = try await rpcBackend.vaultMoveIn(VaultMoveParams(libraryId: libId, assetIds: assetIds))
                usedRealEncryption = true
            } else if let libId = effectiveVaultLibraryId {
                await refreshDaemonAssetLookup(libraryId: libId, force: false)
                var daemonIds: [String] = []; var mirroredLocalIds: [String] = []
                for localId in assetIds {
                    if let asset = lookupAnyAsset(localId), let dId = await resolveDaemonAssetId(for: asset, libraryId: libId) {
                        daemonIds.append(dId); mirroredLocalIds.append(localId)
                    }
                }
                if !daemonIds.isEmpty {
                    res = try await rpcBackend.vaultMoveIn(VaultMoveParams(libraryId: libId, assetIds: daemonIds))
                    usedRealEncryption = true
                    await localBackend.markAssetsVaulted(mirroredLocalIds, vaulted: true)
                } else { res = try await localBackend.localVaultMoveIn(assetIds: assetIds) }
            } else { res = try await localBackend.localVaultMoveIn(assetIds: assetIds) }
            movedCount = res.movedIn

            if let lbId = lightboxAssetId, assetIds.contains(lbId) {
                closeLightbox()
            }
            selectionState.exitMultiSelect()
            await refreshVaultStatus()
            await refreshVaultItems()
            await refreshAll()
            if usedRealEncryption {
                showSuccessToast("已加密移入私密保险箱 · \(movedCount) 项")
            } else {
                showToast("已隐藏至本地私密列表（未连接守护进程，原件未加密）· \(movedCount) 项", isError: true)
            }
        } catch {
            showToast("移入保险箱失败：\(friendlyVaultError(error))", isError: true)
        }
    }

    func moveAssetsOutOfVault(_ vaultAssetIds: [String]) async {
        guard !vaultAssetIds.isEmpty else { return }
        vaultState.isBusy = true
        defer { vaultState.isBusy = false }

        let targetFilenames = Set(
            vaultState.items
                .filter { vaultAssetIds.contains($0.assetId) }
                .map { $0.primaryFilename.lowercased() }
        )

        do {
            let restoredCount: Int
            if let libId = effectiveVaultLibraryId {
                let res = try await rpcBackend.vaultMoveOut(VaultMoveParams(libraryId: libId, assetIds: vaultAssetIds))
                restoredCount = res.movedOut
                if dataSourceMode != .unixSocketRPC {
                    let matchingLocalIds = cachedAllAssets
                        .filter { targetFilenames.contains($0.primaryFilename.lowercased()) }
                        .map(\.assetId)
                    await localBackend.markAssetsVaulted(matchingLocalIds, vaulted: false)
                }
            } else {
                let res = try await localBackend.localVaultMoveOut(assetIds: vaultAssetIds)
                restoredCount = res.movedOut
            }
            if let activeLb = vaultState.activeVaultLightboxAssetId, vaultAssetIds.contains(activeLb) {
                vaultState.activeVaultLightboxAssetId = nil
            }
            vaultState.selectedVaultAssetIds.subtract(vaultAssetIds)
            if vaultState.selectedVaultAssetIds.isEmpty {
                vaultState.isVaultMultiSelectMode = false
            }
            await refreshVaultStatus()
            await refreshVaultItems()
            await refreshAll()
            showSuccessToast("已无损还原至原路径 · \(restoredCount) 项")
        } catch {
            showToast("移出保险箱失败：\(friendlyVaultError(error))", isError: true)
        }
    }

    /// 标记为安全（移出「待检私密建议」并解除默认敏感模糊保护）
    func markAssetsPrivacySafe(_ assetIds: [String]) async {
        let uniqueIds = Array(Set(assetIds)).filter { !$0.isEmpty }
        guard !uniqueIds.isEmpty else { return }
        let payload: JSONValue = .object(["action": .string("mark_safe")])
        let isRPC = dataSourceMode == .unixSocketRPC
        let daemonLibId = (!isRPC && rpcConnected) ? daemonBridge.daemonLibraryId : nil
        var targets: [(localId: String, daemonId: String?)] = []
        targets.reserveCapacity(uniqueIds.count)
        for id in uniqueIds {
            var dId: String? = nil
            if let libId = daemonLibId, let asset = lookupAnyAsset(id) {
                dId = await resolveDaemonAssetId(for: asset, libraryId: libId)
            }
            targets.append((id, dId))
        }

        let rpc = rpcBackend; let local = localBackend; let active = activeClient
        var succeeded = 0; var failed = 0
        await withTaskGroup(of: (String, String?, Bool).self) { group in
            var idx = 0
            func enqueue() {
                guard idx < targets.count else { return }
                let t = targets[idx]; idx += 1
                group.addTask {
                    let p = AssetsUpsertSignalParams(assetId: t.localId, signalType: "exif_extended", extractorName: "potags_privacy_guard", extractorVersion: "1", payloadJson: payload)
                    do {
                        if isRPC { _ = try await active.assetsUpsertSignal(p) } else {
                            _ = try await local.assetsUpsertSignal(p)
                            if let dId = t.daemonId { _ = try await rpc.assetsUpsertSignal(AssetsUpsertSignalParams(assetId: dId, signalType: "exif_extended", extractorName: "potags_privacy_guard", extractorVersion: "1", payloadJson: payload)) }
                        }
                        return (t.localId, t.daemonId, true)
                    } catch { return (t.localId, t.daemonId, false) }
                }
            }
            for _ in 0..<min(6, targets.count) { enqueue() }
            for await (localId, dId, ok) in group {
                if ok { succeeded += 1; vaultState.hideSensitive(localId); if let dId { daemonBridge.daemonDetailCache.removeValue(forKey: dId) } } else { failed += 1 }
                enqueue()
            }
        }
        selectionState.exitMultiSelect()
        await refreshAlbumsAndRoots()
        await refreshAssets()
        if showInspector { triggerSelectedAssetDetailRefresh() }
        if failed == 0 { showSuccessToast("已标记 \(succeeded) 项为安全") }
        else if succeeded > 0 { showToast("已标记 \(succeeded) 项为安全，\(failed) 项失败", isError: true) }
        else { showToast("标记安全失败（\(failed) 项）", isError: true) }
    }

    /// 在本地镜像模式下同步 `potagsd` 的 `smart-documents-receipts` 与 `smart-privacy-review` 信号，使票据与敏感保护即时生效
    func syncDaemonPrivacySignals() async {
        guard dataSourceMode == .localFolder,
              rpcConnected,
              let libId = daemonBridge.daemonLibraryId else { return }

        var localByFilename: [String: [AssetSummary]] = [:]
        for asset in cachedAllAssets {
            localByFilename[asset.primaryFilename.lowercased(), default: []].append(asset)
        }
        guard !localByFilename.isEmpty else { return }

        var daemonIdsToHydrate: [(daemonId: String, localId: String)] = []
        var seenLocal: Set<String> = []

        for smartAlbumId in ["smart-documents-receipts", "smart-privacy-review"] {
            guard let res = try? await rpcBackend.assetsList(
                AssetsListParams(libraryId: libId, albumId: smartAlbumId, limit: 500)
            ) else { continue }
            for item in res.items {
                if let localAsset = await resolveLocalAsset(forDaemonItem: item, localByFilename: localByFilename),
                   seenLocal.insert(localAsset.assetId).inserted {
                    daemonIdsToHydrate.append((item.assetId, localAsset.assetId))
                }
            }
        }
        guard !daemonIdsToHydrate.isEmpty else { return }

        var detailsByLocalId: [String: AssetsDetailResult] = [:]
        var missingPairs: [(daemonId: String, localId: String)] = []
        for pair in daemonIdsToHydrate {
            if let cached = daemonBridge.daemonDetailCache[pair.daemonId] { detailsByLocalId[pair.localId] = cached }
            else { missingPairs.append(pair) }
        }
        if !missingPairs.isEmpty {
            let rpc = rpcBackend
            await withTaskGroup(of: (String, AssetsDetailResult?).self) { group in
                var idx = 0
                func enqueue() {
                    guard idx < missingPairs.count else { return }
                    let pair = missingPairs[idx]; idx += 1
                    group.addTask { (pair.localId, try? await rpc.assetsDetail(AssetsDetailParams(assetId: pair.daemonId))) }
                }
                for _ in 0..<min(6, missingPairs.count) { enqueue() }
                for await (localId, detail) in group {
                    if let detail { recordDaemonDetailPaths(detail); detailsByLocalId[localId] = detail }
                    enqueue()
                }
            }
        }
        var signalsByLocalId: [String: AssetSignal] = [:]
        for (localId, detail) in detailsByLocalId {
            guard let sig = detail.signals.first(where: { $0.extractorName == "potags_privacy_guard" }) else { continue }
            // 仅保留具备真实 OCR 证据的票据/证件分类，剔除纯视觉猜测把印章/海报误判进「票据与证件」
            let localOCRText: String? = {
                if let localAsset = lookupAnyAsset(localId),
                   let localOCR = localAsset.signals?.first(where: { $0.signalType == "ocr_text" })?.textSummary,
                   !localOCR.isEmpty { return localOCR }
                return detail.signals.first(where: { $0.signalType == "ocr_text" })?.textSummary
            }()
            signalsByLocalId[localId] = DocumentAndQRClassifier.sanitizeDaemonPrivacySignal(sig, ocrText: localOCRText)
        }
        guard !signalsByLocalId.isEmpty else { return }
        await localBackend.applyPrivacyGuardSignals(signalsByLocalId)
        patchLocalPrivacySignals(signalsByLocalId)
        await refreshAlbumsAndRoots()
        if case .album(let id) = selection, id == "smart-documents-receipts" || id == "smart-privacy-review" {
            await refreshAssets()
        }
    }

    // MARK: - Internal Helpers

    private func flushPendingVaultMoveIfNeeded() async {
        guard vaultState.showAuthSheetForMove, !vaultState.pendingMoveAssetIds.isEmpty else { return }
        let ids = vaultState.pendingMoveAssetIds
        vaultState.pendingMoveAssetIds = []
        vaultState.showAuthSheetForMove = false
        await performMoveAssetsToVault(ids)
    }

    private func armVaultAutoLockTimer() {
        let secs = max(30, vaultState.status.autoLockSecs)
        vaultState.scheduleAutoLock(seconds: secs) { [weak self] in
            await self?.lockVault(silent: false)
        }
    }

    private func lookupAnyAsset(_ assetId: String) -> AssetSummary? {
        if let idx = assetIndexById[assetId], idx < assets.count { return assets[idx] }
        if let cIdx = cachedAllAssetIndexById[assetId], cIdx < cachedAllAssets.count { return cachedAllAssets[cIdx] }
        return nil
    }

    private func friendlyVaultError(_ error: Error) -> String {
        if case POTagsBackendError.rpc(let code, _, let message) = error {
            switch code {
            case .cryptoAuthFailed: return "主口令不正确或认证失败"
            case .vaultLocked: return "私密保险箱处于锁定状态，请先解锁"
            case .rootOffline: return "原始照片目录离线，无法安全完成移入/移出"
            case .invalidParams: return "参数不合法（口令需至少 4 位）"
            default: return message
            }
        }
        return error.localizedDescription
    }
}
