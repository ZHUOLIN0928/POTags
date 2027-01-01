import SwiftUI
import AVFoundation
import ImageIO
import VisionKit
import POTagsCore

/// 复用单一 VisionKit `ImageAnalyzer` 实例，避免每次翻图重新冷启动系统 OCR/数据检测推理管线
@MainActor
private enum SharedLiveTextAnalyzer {
    static let shared = ImageAnalyzer()
}

/// 大图媒体加载、实况文本扫描与视频/实况播放生命周期控制
extension LightboxDetailView {
    /// 连续胶片带可打断弹簧平移（任意高频连点均从当前插值无缝衔接，永不卡死）
    func performSlideNavigation(delta: Int) {
        let nextIdx = currentIndex + delta
        guard nextIdx >= 0 && nextIdx < store.assets.count else { return }
        stopAllPlayers()
        store.navigateLightbox(delta: delta)
        withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) {
            animatedPageIndex = CGFloat(nextIdx)
        }
    }

    func loadMediaForCurrentAsset() async {
        let targetId = asset.assetId
        let detailPixels = targetDetailPixels
        stopAllPlayers()
        hasLiveVideo = false; isPlayingLivePhoto = false; isLiveTextHighlighted = false
        activeLUT = nil; detectedColorProfile = nil; lutRestoredImage = nil
        activeVideoLUTComposition = nil; isLUTEnabled = false; hasManualLUTOverride = false
        if asset.mediaKind == .video {
            liveTextAnalysis = nil
        } else if let cachedAnalysis = liveTextCache[targetId] {
            liveTextAnalysis = cachedAnalysis; touchLiveTextCacheOrder(for: targetId)
        } else {
            liveTextAnalysis = nil
        }
        currentZoomScale = 1.0; isActivelyZooming = false

        let fastPath = store.fastPreviewPath(for: targetId)
        if let fastPath {
            let primarySize = asset.mediaKind == .video ? 512 : detailPixels
            let cachedHi = ThumbnailCache.shared.cachedMemoryImage(for: fastPath, maxPixelSize: primarySize)
            let cachedLo = cachedHi == nil ? (ThumbnailCache.shared.cachedMemoryImage(for: fastPath, maxPixelSize: 512) ?? ThumbnailCache.shared.cachedMemoryImage(for: fastPath, maxPixelSize: 360)) : nil
            highResImage = cachedHi; previewImage = cachedLo; loadedAssetId = targetId
        } else {
            highResImage = nil; previewImage = nil; loadedAssetId = targetId
        }

        if (asset.mediaKind == .video || !store.searchHighlightState.activeQuery.isEmpty),
           store.selectionState.validDetail(for: targetId) == nil {
            store.triggerSelectedAssetDetailRefresh()
        }

        if asset.mediaKind == .video {
            guard let path = await store.resolveLocalFilePath(for: targetId), !Task.isCancelled else { return }
            if previewImage == nil && highResImage == nil {
                previewImage = ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 512, fallbackPixelSize: 360)
            }
            videoPlayer = AVPlayer(url: URL(fileURLWithPath: path))
            await applyAutoLUTIfNeeded(assetId: targetId, filePath: path)
            return
        }

        // 先对已驻留内存的预览图/高清图立即跑本地 LUT（命中缓存 0ms，未命中先渲染 512px 预览消除灰片闪烁）
        var probedPath: String?
        if let fastPath, (highResImage != nil || previewImage != nil) {
            probedPath = fastPath
            await applyAutoLUTIfNeeded(assetId: targetId, filePath: fastPath)
            guard !Task.isCancelled else { return }
        }

        let resolvedPath = await store.resolveLocalFilePath(for: targetId)
        guard !Task.isCancelled else { return }

        if let path = resolvedPath, highResImage == nil {
            let loaded = await ThumbnailCache.shared.thumbnail(
                for: path, mediaKind: asset.mediaKind, maxPixelSize: detailPixels, priority: .visible
            )
            guard !Task.isCancelled else { return }
            highResImage = loaded
        }

        if asset.mediaKind == .livePhoto, let livePath = await store.resolveLiveVideoPath(for: targetId), !Task.isCancelled {
            livePlayer = AVPlayer(playerItem: AVPlayerItem(url: URL(fileURLWithPath: livePath)))
            hasLiveVideo = true
            if store.preferences.autoPlayLivePhoto { toggleLivePhotoPlayback() }
        }

        if let path = resolvedPath {
            if probedPath != path || detectedColorProfile == nil {
                await applyAutoLUTIfNeeded(assetId: targetId, filePath: path)
            } else {
                await upgradeHighResLUTIfNeeded(assetId: targetId, filePath: path)
            }
            guard !Task.isCancelled else { return }
            if ImageAnalyzer.isSupported { await analyzeNativeLiveTextIfNeeded(assetId: targetId, filePath: path) }
            if !Task.isCancelled, asset.assetId == targetId { await store.ensureSearchHighlightBlocks(for: asset) }
        }
    }

    // MARK: - Global Auto-LUT Restoration Mode (Real-Time GPU Photo & Video)

    func applyAutoLUTIfNeeded(assetId targetId: String, filePath path: String) async {
        store.lutState.busyAssetIds.insert(targetId)
        defer { store.lutState.busyAssetIds.remove(targetId) }

        let (profile, matched, shouldAutoApply) = await store.resolveAutoLUT(
            for: asset,
            filePath: path,
            sampleImage: highResImage ?? previewImage
        )
        guard !Task.isCancelled, asset.assetId == targetId, !hasManualLUTOverride else { return }
        detectedColorProfile = profile

        guard let matched else {
            activeLUT = nil
            isLUTEnabled = false
            if profile.isLogFootage && store.preferences.enableAutoLUTRestore && store.preferences.autoFetchUnknownDeviceLUT {
                Task { @MainActor in
                    guard let fetched = await store.fetchBackgroundLUTIfNeeded(for: profile),
                          asset.assetId == targetId, !hasManualLUTOverride,
                          store.preferences.enableAutoLUTRestore else { return }
                    activeLUT = fetched
                    isLUTEnabled = true
                    await renderActiveLUT(lut: fetched, assetId: targetId, filePath: path)
                }
            }
            store.prewarmNeighborLUTs(aroundIndex: currentIndex, detailPixels: targetDetailPixels)
            return
        }

        activeLUT = matched
        isLUTEnabled = shouldAutoApply
        if shouldAutoApply {
            await renderActiveLUT(lut: matched, assetId: targetId, filePath: path)
        }
        if !Task.isCancelled, asset.assetId == targetId {
            store.prewarmNeighborLUTs(aroundIndex: currentIndex, detailPixels: targetDetailPixels)
        }
    }

    private func upgradeHighResLUTIfNeeded(assetId targetId: String, filePath path: String) async {
        guard isLUTEnabled, let lut = activeLUT, let hi = highResImage, !Task.isCancelled, asset.assetId == targetId else { return }
        if let current = lutRestoredImage, max(current.width, current.height) >= max(hi.width, hi.height) { return }
        await renderActiveLUT(lut: lut, assetId: targetId, filePath: path)
    }

    private func scheduleLUTTask(for targetId: String, work: @escaping @MainActor (String) async -> Void) {
        lutTask?.cancel()
        lutTask = Task {
            guard let path = await store.resolveLUTMediaPath(for: targetId),
                  !Task.isCancelled, asset.assetId == targetId else { return }
            await work(path)
        }
    }

    /// 切换全局「自动 LUT 还原模式」（开启 <-> 关闭），即时响应永不空点
    func toggleGlobalLUTRestoreMode() {
        if isLUTEnabled && activeLUT != nil {
            if hasManualLUTOverride && store.preferences.enableAutoLUTRestore && detectedColorProfile?.isLogFootage != true {
                selectManualLUT(nil)
            } else {
                hasManualLUTOverride = false
                store.preferences.enableAutoLUTRestore = false
            }
            return
        }
        guard let profile = detectedColorProfile else {
            if !store.preferences.enableAutoLUTRestore {
                store.preferences.enableAutoLUTRestore = true
            } else {
                syncGlobalLUTRestoreMode(true)
            }
            return
        }
        if profile.isLogFootage {
            if !store.preferences.enableAutoLUTRestore {
                store.preferences.enableAutoLUTRestore = true
            } else if let lut = activeLUT {
                hasManualLUTOverride = false
                isLUTEnabled = true
                let targetId = asset.assetId
                scheduleLUTTask(for: targetId) { await renderActiveLUT(lut: lut, assetId: targetId, filePath: $0) }
            } else {
                store.lutState.requestOpenPopover(for: asset.assetId)
            }
            return
        }
        store.lutState.requestOpenPopover(for: asset.assetId)
    }

    func syncGlobalLUTRestoreMode(_ enabled: Bool) {
        hasManualLUTOverride = false
        lutTask?.cancel()
        lutTask = nil
        let targetId = asset.assetId
        guard enabled else {
            isLUTEnabled = false
            if asset.mediaKind == .video { videoPlayer?.currentItem?.videoComposition = nil }
            return
        }
        // 探测尚未完成时立即拉起检测与还原，绝不静默丢弃用户点击
        guard let profile = detectedColorProfile else {
            scheduleLUTTask(for: targetId) { await applyAutoLUTIfNeeded(assetId: targetId, filePath: $0) }
            return
        }
        guard profile.isLogFootage else {
            isLUTEnabled = false
            if asset.mediaKind == .video { videoPlayer?.currentItem?.videoComposition = nil }
            return
        }
        if let lut = activeLUT {
            isLUTEnabled = true
            if asset.mediaKind == .video, let existingComp = activeVideoLUTComposition {
                videoPlayer?.currentItem?.videoComposition = existingComp
                return
            }
            if asset.mediaKind != .video, let restored = lutRestoredImage,
               highResImage == nil || max(restored.width, restored.height) >= max(highResImage!.width, highResImage!.height) {
                return
            }
            scheduleLUTTask(for: targetId) { await renderActiveLUT(lut: lut, assetId: targetId, filePath: $0) }
        } else {
            scheduleLUTTask(for: targetId) { path in
                await applyAutoLUTIfNeeded(assetId: targetId, filePath: path)
                if !Task.isCancelled, asset.assetId == targetId, activeLUT == nil {
                    store.lutState.requestOpenPopover(for: targetId)
                }
            }
        }
    }

    func selectManualLUT(_ lut: DiscoveredLUTItem?) {
        lutTask?.cancel()
        lutTask = nil
        let targetId = asset.assetId
        hasManualLUTOverride = true
        activeVideoLUTComposition = nil
        guard let lut else {
            isLUTEnabled = false
            lutRestoredImage = nil
            videoPlayer?.currentItem?.videoComposition = nil
            return
        }
        store.lutState.lastUsedManualLUT = lut
        activeLUT = lut
        isLUTEnabled = true
        if let deviceKey = detectedColorProfile?.detectedDeviceKey {
            store.setPreferredLUT(lut, forDeviceKey: deviceKey)
        }
        scheduleLUTTask(for: targetId) { await renderActiveLUT(lut: lut, assetId: targetId, filePath: $0) }
    }

    private func renderActiveLUT(lut: DiscoveredLUTItem, assetId targetId: String, filePath path: String) async {
        store.lutState.busyAssetIds.insert(targetId)
        defer { store.lutState.busyAssetIds.remove(targetId) }
        let detailPixels = targetDetailPixels

        if asset.mediaKind == .video {
            let comp = await CubeLUTEngine.shared.makeVideoComposition(for: AVURLAsset(url: URL(fileURLWithPath: path)), lutPath: lut.filePath)
            guard !Task.isCancelled, asset.assetId == targetId, isLUTEnabled, activeLUT?.id == lut.id else { return }
            activeVideoLUTComposition = comp
            videoPlayer?.currentItem?.videoComposition = comp
            if let poster = highResImage ?? previewImage {
                let restoredPoster = await store.renderCachedOrDetachedLUT(
                    sourceImage: poster, filePath: path, lutPath: lut.filePath, targetMaxPixels: 512
                )
                if !Task.isCancelled, asset.assetId == targetId, isLUTEnabled, activeLUT?.id == lut.id {
                    lutRestoredImage = restoredPoster
                }
            }
            return
        }

        if let cached = CubeLUTEngine.shared.cachedRenderedImage(
            filePath: path, lutPath: lut.filePath, targetMaxPixels: detailPixels
        ) {
            if !Task.isCancelled, asset.assetId == targetId, isLUTEnabled, activeLUT?.id == lut.id {
                lutRestoredImage = cached
            }
            return
        }
        guard let sourceImg = highResImage ?? previewImage else { return }
        let tierPixels = highResImage != nil ? detailPixels : 512
        let restored = await store.renderCachedOrDetachedLUT(
            sourceImage: sourceImg, filePath: path, lutPath: lut.filePath, targetMaxPixels: tierPixels
        )
        guard !Task.isCancelled, asset.assetId == targetId, isLUTEnabled, activeLUT?.id == lut.id else { return }
        lutRestoredImage = restored
    }

    private func analyzeNativeLiveTextIfNeeded(assetId targetId: String, filePath path: String) async {
        guard !Task.isCancelled else { return }
        if let cached = liveTextCache[targetId] {
            if asset.assetId == targetId { liveTextAnalysis = cached }
            return
        }
        let config = ImageAnalyzer.Configuration([.text])
        let analysis: ImageAnalysis?
        if let orientedImg = highResImage {
            analysis = try? await SharedLiveTextAnalyzer.shared.analyze(orientedImg, orientation: .up, configuration: config)
        } else {
            let url = URL(fileURLWithPath: path)
            analysis = try? await SharedLiveTextAnalyzer.shared.analyze(imageAt: url, orientation: Self.exifOrientation(for: url), configuration: config)
        }
        guard let analysis, !Task.isCancelled, !analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        storeLiveTextCache(analysis, for: targetId)
        if asset.assetId == targetId { liveTextAnalysis = analysis }
    }

    private static func exifOrientation(for url: URL) -> CGImagePropertyOrientation {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let raw = props[kCGImagePropertyOrientation] as? UInt32,
              let orientation = CGImagePropertyOrientation(rawValue: raw) else { return .up }
        return orientation
    }

    private func storeLiveTextCache(_ analysis: ImageAnalysis, for assetId: String) {
        liveTextCache[assetId] = analysis
        touchLiveTextCacheOrder(for: assetId)
        while liveTextCacheOrder.count > 30 {
            liveTextCache.removeValue(forKey: liveTextCacheOrder.removeFirst())
        }
    }

    private func touchLiveTextCacheOrder(for assetId: String) {
        if let existingIdx = liveTextCacheOrder.firstIndex(of: assetId) { liveTextCacheOrder.remove(at: existingIdx) }
        liveTextCacheOrder.append(assetId)
    }

    func handleEscapeAction() {
        if isSystemFullScreen { store.toggleSystemFullscreenPreview() }
        else if isImmersiveOverlay { store.toggleImmersivePreview() }
        else { stopAllPlayers(); store.closeLightbox() }
    }

    func handleSpaceAction() {
        if hasLiveVideo {
            toggleLivePhotoPlayback()
        } else if let videoPlayer {
            if videoPlayer.timeControlStatus == .playing {
                videoPlayer.pause()
            } else {
                if let item = videoPlayer.currentItem {
                    let dur = CMTimeGetSeconds(item.duration), cur = CMTimeGetSeconds(videoPlayer.currentTime())
                    if dur.isFinite && dur > 0 && cur >= dur - 0.15 { videoPlayer.seek(to: .zero) }
                }
                videoPlayer.play()
            }
        } else if isImmersiveOverlay {
            store.toggleImmersivePreview()
        } else {
            stopAllPlayers()
            store.closeLightbox()
        }
    }

    func toggleLivePhotoPlayback() {
        guard let livePlayer else { return }
        if isPlayingLivePhoto {
            livePlayer.pause(); removeEndObserver(); isPlayingLivePhoto = false
        } else {
            removeEndObserver(); livePlayer.seek(to: .zero)
            if let item = livePlayer.currentItem {
                endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
                    Task { @MainActor in isPlayingLivePhoto = false }
                }
            }
            isPlayingLivePhoto = true
            livePlayer.play()
        }
    }

    func removeEndObserver() {
        if let obs = endObserver { NotificationCenter.default.removeObserver(obs); endObserver = nil }
    }

    func stopAllPlayers() {
        lutTask?.cancel()
        lutTask = nil
        store.cancelNeighborLUTPrewarm()
        store.lutState.busyAssetIds.remove(asset.assetId)
        removeEndObserver()
        livePlayer?.pause(); livePlayer?.replaceCurrentItem(with: nil)
        videoPlayer?.pause(); videoPlayer?.replaceCurrentItem(with: nil)
        livePlayer = nil; videoPlayer = nil; isPlayingLivePhoto = false
    }
}
