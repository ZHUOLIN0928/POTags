import Foundation
import SwiftUI
import POTagsCore

public struct LUTDeviceGroup: Identifiable, Hashable, Sendable {
    public let id: String
    public let title: String
    public let subtitle: String
    public let items: [DiscoveredLUTItem]

    public init(id: String, title: String, subtitle: String, items: [DiscoveredLUTItem]) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.items = items
    }
}

/// 隔离的设备 LUT 管理与下载状态子存储（变更绝不牵连照片墙网格重绘；预计算设备分组供弹窗 0ms 秒开）
@MainActor
@Observable
public final class LUTState {
    public var discoveredLUTs: [DiscoveredLUTItem] = [] {
        didSet { rebuildGroups() }
    }
    public private(set) var groupedLUTs: [LUTDeviceGroup] = []
    public var downloadingPackIds: Set<String> = []
    public var busyAssetIds: Set<String> = []
    public var lastUsedManualLUT: DiscoveredLUTItem?
    public var openPopoverRequestNonce: Int = 0
    public var openPopoverTargetAssetId: String?
    public var neighborPrewarmTask: Task<Void, Never>?
    public var isScanningLocal: Bool = false
    public var lastStatusMessage: String?
    public var lastErrorMessage: String?

    public init() {}

    public func isBusy(for assetId: String) -> Bool {
        busyAssetIds.contains(assetId)
    }

    public func requestOpenPopover(for assetId: String) {
        openPopoverTargetAssetId = assetId
        openPopoverRequestNonce &+= 1
    }

    public func luts(forPackId packId: String) -> [DiscoveredLUTItem] {
        groupedLUTs.first(where: { $0.id == packId })?.items ?? []
    }

    public func hasLUT(forPackId packId: String) -> Bool {
        groupedLUTs.contains(where: { $0.id == packId && !$0.items.isEmpty })
    }

    private func rebuildGroups() {
        var byKey: [String: [DiscoveredLUTItem]] = [:]
        for item in discoveredLUTs {
            let key = item.devicePackId ?? "other-custom"
            byKey[key, default: []].append(item)
        }

        var groups: [LUTDeviceGroup] = []
        var consumedKeys: Set<String> = []

        for pack in LUTCatalogManager.builtInDevicePacks {
            if let list = byKey[pack.id], !list.isEmpty {
                let sorted = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                groups.append(LUTDeviceGroup(
                    id: pack.id,
                    title: pack.title,
                    subtitle: pack.logProfile,
                    items: sorted
                ))
                consumedKeys.insert(pack.id)
            }
        }

        let remainingKeys = byKey.keys.filter { !consumedKeys.contains($0) && $0 != "other-custom" }.sorted()
        for key in remainingKeys {
            guard let list = byKey[key], !list.isEmpty else { continue }
            let sorted = list.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let title = key.replacingOccurrences(of: "custom-", with: "").replacingOccurrences(of: "-", with: " ").uppercased()
            groups.append(LUTDeviceGroup(id: key, title: title, subtitle: "自定义设备", items: sorted))
        }

        if let others = byKey["other-custom"], !others.isEmpty {
            let sorted = others.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            groups.append(LUTDeviceGroup(id: "other-custom", title: "其他通用 / 风格 LUT", subtitle: "未绑定特定机型", items: sorted))
        }

        groupedLUTs = groups
    }
}

/// 设备拍摄 Log 画面自动 LUT 还原、本机 LUT 扫描、设置页按设备下载与未知设备 GitHub 自动拉取扩展
@MainActor
public extension AppStore {
    var externalLUTDirectoryPath: String {
        LUTCatalogManager.defaultExternalLUTDir(baseExtensionsDir: preferences.externalModelDir)
    }

    /// 扫描本机及外置盘全部 `.cube` 还原 LUT（不重复拷贝，直接索引已有官方包）
    func refreshLocalLUTInventory() async {
        lutState.isScanningLocal = true
        defer { lutState.isScanningLocal = false }
        let extDir = externalLUTDirectoryPath
        let extra = preferences.customLUTSearchDirs
        let found = await lutManager.scanLocalLUTs(externalLUTDir: extDir, extraDirs: extra)
        lutState.discoveredLUTs = found
    }

    /// 针对当前大图/视频探测设备与色彩空间并匹配对应还原 LUT（纯本地 0 网络阻塞）：
    /// - 优先识别同目录 Sidecar `.cube`（同名优先），其次匹配本机/外置盘设备 LUT 库；
    /// - 任何 GitHub 远程拉取均移出关键渲染路径，由后台异步任务执行，绝不阻塞本地还原。
    func resolveAutoLUT(
        for asset: AssetSummary,
        filePath: String,
        sampleImage: CGImage? = nil
    ) async -> (profile: DetectedMediaColorProfile, matchedLUT: DiscoveredLUTItem?, shouldAutoApply: Bool) {
        if lutState.discoveredLUTs.isEmpty {
            await refreshLocalLUTInventory()
        }
        let sidecar = await lutManager.findSidecarLUT(forMediaPath: filePath)
        var profile = await CubeLUTEngine.probeColorProfile(
            filePath: filePath,
            mediaKind: asset.mediaKind,
            cameraMake: asset.cameraMake,
            cameraModel: asset.cameraModel,
            sampleImage: sampleImage
        )
        let autoEnabled = preferences.enableAutoLUTRestore

        if let sidecar {
            if sidecar.isExactStemMatch {
                if !profile.isLogFootage {
                    profile = DetectedMediaColorProfile(
                        make: profile.make,
                        model: profile.model,
                        transferFunction: profile.transferFunction,
                        colorPrimaries: profile.colorPrimaries,
                        ycbcrMatrix: profile.ycbcrMatrix,
                        colorSpaceSummary: profile.colorSpaceSummary,
                        isLogFootage: true,
                        detectedDeviceKey: profile.detectedDeviceKey ?? sidecar.item.devicePackId,
                        displayDeviceLabel: profile.displayDeviceLabel,
                        logConfidenceReason: "同目录同名 Sidecar LUT"
                    )
                }
                return (profile, sidecar.item, autoEnabled)
            }
            if profile.isLogFootage {
                return (profile, sidecar.item, autoEnabled)
            }
            return (profile, sidecar.item, false)
        }

        guard profile.isLogFootage else {
            return (profile, nil, false)
        }

        if let matched = await lutManager.matchBestLUT(
            for: profile,
            preferredByDevice: preferences.preferredLUTByDevice
        ) {
            return (profile, matched, autoEnabled)
        }
        return (profile, nil, false)
    }

    /// 离线关键路径之外的后台 GitHub 未知设备 LUT 拉取（绝不阻塞当前视图渲染）
    func fetchBackgroundLUTIfNeeded(for profile: DetectedMediaColorProfile) async -> DiscoveredLUTItem? {
        guard profile.isLogFootage,
              preferences.enableAutoLUTRestore,
              preferences.autoFetchUnknownDeviceLUT else {
            return nil
        }
        let packId = profile.detectedDeviceKey ?? sanitizeDevicePackId(profile.displayDeviceLabel)
        guard !lutState.downloadingPackIds.contains(packId) else { return nil }
        let query: String = {
            if let pack = LUTCatalogManager.builtInDevicePacks.first(where: { $0.id == packId }) {
                return pack.githubSearchQuery
            }
            return "\(profile.displayDeviceLabel) Log Rec709 cube LUT"
        }()

        lutState.downloadingPackIds.insert(packId)
        defer { lutState.downloadingPackIds.remove(packId) }

        do {
            let fetched = try await lutManager.fetchLUTFromGitHub(
                query: query,
                packId: packId,
                externalLUTDir: externalLUTDirectoryPath,
                skipDedupe: false
            )
            lutState.discoveredLUTs = await lutManager.currentDiscoveredLUTs()
            showSuccessToast("已自动从 GitHub 获取 \(profile.displayDeviceLabel) 还原 LUT")
            return fetched
        } catch {
            return nil
        }
    }

    /// 低优先级后台预探测并预渲染相邻帧（+1 / -1）的 LUT 成品，使连续翻看 Log 片段瞬切
    func prewarmNeighborLUTs(aroundIndex index: Int, detailPixels: Int) {
        lutState.neighborPrewarmTask?.cancel()
        let neighbors = [index + 1, index - 1].filter { $0 >= 0 && $0 < assets.count }
        guard !neighbors.isEmpty else {
            lutState.neighborPrewarmTask = nil
            return
        }
        let targets = neighbors.map { assets[$0] }
        lutState.neighborPrewarmTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard let self, !Task.isCancelled else { return }
            for neighbor in targets {
                guard !Task.isCancelled else { return }
                guard let path = await self.resolveLocalFilePath(for: neighbor.assetId),
                      !Task.isCancelled else { continue }
                let (_, matched, shouldAutoApply) = await self.resolveAutoLUT(for: neighbor, filePath: path)
                guard !Task.isCancelled, shouldAutoApply, let lut = matched else { continue }
                if neighbor.mediaKind == .video {
                    _ = try? CubeLUTEngine.shared.loadLUT(atPath: lut.filePath)
                    continue
                }
                if CubeLUTEngine.shared.cachedRenderedImage(
                    filePath: path, lutPath: lut.filePath, targetMaxPixels: detailPixels
                ) != nil {
                    continue
                }
                var img = ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: detailPixels)
                if img == nil {
                    img = await ThumbnailCache.shared.thumbnail(
                        for: path,
                        mediaKind: neighbor.mediaKind,
                        maxPixelSize: detailPixels,
                        priority: .prefetch
                    )
                }
                guard !Task.isCancelled, let img else { continue }
                let lutPath = lut.filePath
                _ = await Task.detached(priority: .utility) {
                    CubeLUTEngine.shared.applyLUT(
                        to: img,
                        filePath: path,
                        lutPath: lutPath,
                        targetMaxPixels: detailPixels
                    )
                }.value
            }
        }
    }

    func cancelNeighborLUTPrewarm() {
        lutState.neighborPrewarmTask?.cancel()
        lutState.neighborPrewarmTask = nil
    }

    func resolveLUTMediaPath(for assetId: String) async -> String? {
        if let fast = fastPreviewPath(for: assetId) { return fast }
        return await resolveLocalFilePath(for: assetId)
    }

    func renderCachedOrDetachedLUT(
        sourceImage: CGImage,
        filePath: String,
        lutPath: String,
        targetMaxPixels: Int
    ) async -> CGImage? {
        if let cached = CubeLUTEngine.shared.cachedRenderedImage(
            filePath: filePath, lutPath: lutPath, targetMaxPixels: targetMaxPixels
        ) {
            return cached
        }
        return await Task.detached(priority: .userInitiated) {
            CubeLUTEngine.shared.applyLUT(
                to: sourceImage,
                filePath: filePath,
                lutPath: lutPath,
                targetMaxPixels: targetMaxPixels
            )
        }.value
    }

    /// 设置页按设备一键从 GitHub 下载对应还原 LUT 至外置盘
    func downloadLUTPackFromGitHub(_ pack: LUTDevicePack) async -> (Bool, String) {
        lutState.downloadingPackIds.insert(pack.id)
        defer { lutState.downloadingPackIds.remove(pack.id) }
        lutState.lastErrorMessage = nil

        do {
            let item = try await lutManager.fetchLUTFromGitHub(
                query: pack.githubSearchQuery,
                packId: pack.id,
                externalLUTDir: externalLUTDirectoryPath,
                skipDedupe: true
            )
            lutState.discoveredLUTs = await lutManager.currentDiscoveredLUTs()
            let msg = "已下载 \(pack.title)：\(item.name).cube"
            lutState.lastStatusMessage = msg
            return (true, msg)
        } catch {
            let msg = "下载 \(pack.title) 失败：\(error.localizedDescription)"
            lutState.lastErrorMessage = msg
            return (false, msg)
        }
    }

    /// 导入本地 `.cube` 文件或包含 `.cube` 的文件夹至外置盘 LUT 库
    func importLocalLUT(fromPath path: String) async -> (Bool, String) {
        do {
            let imported = try await lutManager.importLocalLUT(from: path, into: externalLUTDirectoryPath)
            await refreshLocalLUTInventory()
            if imported.isEmpty {
                return (false, "所选路径未发现合法的 3D .cube LUT 文件")
            }
            let msg = "已导入 \(imported.count) 个 .cube 还原 LUT"
            lutState.lastStatusMessage = msg
            return (true, msg)
        } catch {
            return (false, "导入 LUT 失败：\(error.localizedDescription)")
        }
    }

    /// 为指定设备保存用户偏好的默认还原 LUT
    func setPreferredLUT(_ lut: DiscoveredLUTItem, forDeviceKey deviceKey: String) {
        var map = preferences.preferredLUTByDevice
        map[deviceKey] = lut.filePath
        preferences.preferredLUTByDevice = map
    }

    private func sanitizeDevicePackId(_ raw: String) -> String {
        let cleaned = raw.lowercased()
            .map { ($0.isASCII && ($0.isLetter || $0.isNumber)) ? $0 : "-" }
        let collapsed = String(cleaned).split(separator: "-").joined(separator: "-")
        return collapsed.isEmpty ? "unknown-device" : "custom-\(collapsed.prefix(32))"
    }
}
