import Foundation
import SwiftUI
import POTagsCore

/// 本地精准票据/证件 OCR 结构化分类 + Apple Vision 原生二维码分类后台管线
@MainActor
public extension AppStore {
    /// 批量基于已识别的 OCR 文本更新精准「票据与证件」信号（绝不因印章/红章/海报视觉相似误判）
    func applyLocalDocumentClassification(forOCREntries entries: [(assetId: String, fullText: String)]) async {
        guard !entries.isEmpty else { return }
        var docSignals: [String: AssetSignal] = [:]
        for entry in entries {
            let res = DocumentAndQRClassifier.classifyDocumentAndReceipt(ocrText: entry.fullText)
            if res.isDocumentOrReceipt {
                docSignals[entry.assetId] = DocumentAndQRClassifier.makeLocalDocumentSignal(
                    assetId: entry.assetId,
                    classification: res
                )
            }
        }
        guard !docSignals.isEmpty else { return }
        await localBackend.applyPrivacyGuardSignals(docSignals)
        patchLocalPrivacySignals(docSignals)
    }

    func patchLocalPrivacySignals(_ signalsByAssetId: [String: AssetSignal]) {
        guard !signalsByAssetId.isEmpty else { return }
        for (aid, sig) in signalsByAssetId {
            if let idx = assetIndexById[aid], idx < assets.count {
                var sigs = assets[idx].signals ?? []
                sigs.removeAll { $0.extractorName == "potags_privacy_guard" }
                sigs.append(sig)
                assets[idx].signals = sigs
            }
            if let cIdx = cachedAllAssetIndexById[aid], cIdx < cachedAllAssets.count {
                var sigs = cachedAllAssets[cIdx].signals ?? []
                sigs.removeAll { $0.extractorName == "potags_privacy_guard" }
                sigs.append(sig)
                cachedAllAssets[cIdx].signals = sigs
            }
        }
    }

    func patchLocalQRSignals(_ signalsByAssetId: [String: AssetSignal]) {
        guard !signalsByAssetId.isEmpty else { return }
        for (aid, sig) in signalsByAssetId {
            if let idx = assetIndexById[aid], idx < assets.count {
                var sigs = assets[idx].signals ?? []
                sigs.removeAll { $0.signalType == "qr_code" }
                sigs.append(sig)
                assets[idx].signals = sigs
            }
            if let cIdx = cachedAllAssetIndexById[aid], cIdx < cachedAllAssets.count {
                var sigs = cachedAllAssets[cIdx].signals ?? []
                sigs.removeAll { $0.signalType == "qr_code" }
                sigs.append(sig)
                cachedAllAssets[cIdx].signals = sigs
            }
        }
    }

    /// 将 Apple Vision 二维码识别结果持久化至 Rust `potagsd`（仅在 `.unixSocketRPC` 且已连接时写入）
    func persistQRCodeToDaemonIfConnected(assetId: String, payloads: [String]) async {
        guard rpcConnected, dataSourceMode == .unixSocketRPC, !payloads.isEmpty else { return }
        do {
            _ = try await rpcBackend.assetsUpsertSignal(
                AssetsUpsertSignalParams(
                    assetId: assetId,
                    signalType: "ocr_text",
                    extractorName: "apple_vision_qr",
                    extractorVersion: "1",
                    confidence: 0.99,
                    textSummary: payloads.joined(separator: "\n"),
                    payloadJson: .object([
                        "has_qr_code": .bool(true),
                        "count": .number(Double(payloads.count)),
                        "payloads": .array(payloads.map { .string($0) })
                    ])
                )
            )
        } catch {
            NSLog("[POTags] persistQRCodeToDaemonIfConnected failed (%@): %@", assetId, error.localizedDescription)
        }
    }

    /// 后台高速 Apple Vision 二维码扫描（优先命中外置盘缓存 0ms 恢复，结果自动归入侧边栏「二维码」分类）
    func runBackgroundQRCodeScan(
        batch: [AssetSummary],
        fileKeysByPath: [String: String]
    ) async {
        guard !batch.isEmpty, !Task.isCancelled else { return }
        let pairs: [(assetId: String, fileKey: String)] = batch.compactMap { asset in
            guard let path = allFilePathMap[asset.assetId] else { return nil }
            return (asset.assetId, fileKeysByPath[path] ?? path)
        }
        let cachedByAssetId = await analysisCache.batchQRPayloads(for: pairs)
        guard !Task.isCancelled else { return }

        var restoredQRSignals: [String: AssetSignal] = [:]
        var uncached: [(asset: AssetSummary, path: String, fileKey: String)] = []
        for asset in batch {
            guard let path = allFilePathMap[asset.assetId] else { continue }
            if let payloads = cachedByAssetId[asset.assetId] {
                if !payloads.isEmpty {
                    restoredQRSignals[asset.assetId] = DocumentAndQRClassifier.makeQRCodeSignal(
                        assetId: asset.assetId,
                        payloads: payloads
                    )
                }
            } else {
                uncached.append((asset, path, fileKeysByPath[path] ?? path))
            }
        }

        if !restoredQRSignals.isEmpty {
            if dataSourceMode == .unixSocketRPC {
                for (aid, sig) in restoredQRSignals {
                    let payloads = sig.payloadJson?.objectValue?["payloads"]?.arrayValue?.compactMap(\.stringValue) ?? []
                    await persistQRCodeToDaemonIfConnected(assetId: aid, payloads: payloads)
                }
            } else {
                await localBackend.applyQRCodeSignals(restoredQRSignals)
            }
            patchLocalQRSignals(restoredQRSignals)
            await refreshSmartAlbumsAndPeopleLight()
        }

        guard !uncached.isEmpty else { return }
        var pendingBatch: [String: AssetSignal] = [:]
        var scanned = 0
        for item in uncached {
            if Task.isCancelled { break }
            if jobsState.status.globalPolicy == .paused {
                await analysisCache.flush()
                return
            }
            while isLightboxOpen {
                if Task.isCancelled { await analysisCache.flush(); return }
                try? await Task.sleep(for: .milliseconds(450))
            }
            let payloads = await DocumentAndQRClassifier.detectQRCodes(atFilePath: item.path)
            await analysisCache.setQRPayloads(payloads, for: item.fileKey)
            if !payloads.isEmpty {
                pendingBatch[item.asset.assetId] = DocumentAndQRClassifier.makeQRCodeSignal(
                    assetId: item.asset.assetId,
                    payloads: payloads
                )
                await persistQRCodeToDaemonIfConnected(assetId: item.asset.assetId, payloads: payloads)
            }
            scanned += 1
            if scanned % 20 == 0 {
                await analysisCache.flush()
                if !pendingBatch.isEmpty {
                    if dataSourceMode != .unixSocketRPC {
                        await localBackend.applyQRCodeSignals(pendingBatch)
                    }
                    patchLocalQRSignals(pendingBatch)
                    pendingBatch.removeAll(keepingCapacity: true)
                    await refreshSmartAlbumsAndPeopleLight()
                }
            }
            try? await Task.sleep(for: .milliseconds(6))
        }

        await analysisCache.flush()
        if !pendingBatch.isEmpty, !Task.isCancelled {
            if dataSourceMode != .unixSocketRPC {
                await localBackend.applyQRCodeSignals(pendingBatch)
            }
            patchLocalQRSignals(pendingBatch)
            await refreshSmartAlbumsAndPeopleLight()
            if case .album(let id) = selection, id == "smart-qrcodes" {
                await refreshAssets()
            }
        }
    }
}
