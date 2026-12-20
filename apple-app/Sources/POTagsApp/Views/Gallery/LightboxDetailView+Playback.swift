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
        hasLiveVideo = false
        isPlayingLivePhoto = false
        isLiveTextHighlighted = false
        activeLUT = nil
        detectedColorProfile = nil
        lutRestoredImage = nil
        activeVideoLUTComposition = nil
        isLUTEnabled = false
        hasManualLUTOverride = false
        if asset.mediaKind == .video {
            liveTextAnalysis = nil
        } else if let cachedAnalysis = liveTextCache[targetId] {
            liveTextAnalysis = cachedAnalysis
            touchLiveTextCacheOrder(for: targetId)
        } else {
            liveTextAnalysis = nil
        }
        currentZoomScale = 1.0
        isActivelyZooming = false

        let fastPath = store.fastPreviewPath(for: targetId)
        if let fastPath {
            let primarySize = asset.mediaKind == .video ? 512 : detailPixels
            let cachedHi = ThumbnailCache.shared.cachedMemoryImage(for: fastPath, maxPixelSize: primarySize)
            let cachedLo = cachedHi == nil ? (ThumbnailCache.shared.cachedMemoryImage(for: fastPath, maxPixelSize: 512) ?? ThumbnailCache.shared.cachedMemoryImage(for: fastPath, maxPixelSize: 360)) : nil
            highResImage = cachedHi
            previewImage = cachedLo
            loadedAssetId = targetId
        } else {
            highResImage = nil
            previewImage = nil
            loadedAssetId = targetId
        }

        if (asset.mediaKind == .video || !store.searchHighlightState.activeQuery.isEmpty),
           store.selectionState.validDetail(for: targetId) == nil {
            store.triggerSelectedAssetDetailRefresh()
        }

        if asset.mediaKind == .video {
            let resolvedPath = await store.resolveLocalFilePath(for: targetId)
            guard !Task.isCancelled else { return }
            if let path = resolvedPath {
                if previewImage == nil && highResImage == nil {
                    previewImage = ThumbnailCache.shared.cachedMemoryImage(for: path, maxPixelSize: 512, fallbackPixelSize: 360)
                }
                videoPlayer = AVPlayer(url: URL(fileURLWithPath: path))
                await applyAutoLUTIfNeeded(assetId: targetId, filePath: path)
            }
            return
        }

        let resolvedPath = await store.resolveLocalFilePath(for: targetId)
        guard !Task.isCancelled else { return }

        if let path = resolvedPath, highResImage == nil {
            let loaded = await ThumbnailCache.shared.thumbnail(
                for: path,
                mediaKind: asset.mediaKind,
                maxPixelSize: detailPixels,
                priority: .visible
            )
            guard !Task.isCancelled else { return }
            highResImage = loaded
        }

        if asset.mediaKind == .livePhoto {
            let livePath = await store.resolveLiveVideoPath(for: targetId)
            guard !Task.isCancelled else { return }
            if let livePath {
                let item = AVPlayerItem(url: URL(fileURLWithPath: livePath))
                livePlayer = AVPlayer(playerItem: item)
                hasLiveVideo = true
                if store.preferences.autoPlayLivePhoto {
                    toggleLivePhotoPlayback()
                }
            }
        }

        // 异步调用设备 Log 还原 LUT + VisionKit ImageAnalyzer + 搜索高亮 OCR 精确坐标框补齐
        if let path = resolvedPath {
            await applyAutoLUTIfNeeded(assetId: targetId, filePath: path)
            guard !Task.isCancelled else { return }
            if ImageAnalyzer.isSupported {
                await analyzeNativeLiveTextIfNeeded(assetId: targetId, filePath: path)
            }
            if !Task.isCancelled, asset.assetId == targetId {
                await store.ensureSearchHighlightBlocks(for: asset)
            }
        }
    }

    // MARK: - Global Auto-LUT Restoration Mode (Real-Time GPU Photo & Video)

    func applyAutoLUTIfNeeded(assetId targetId: String, filePath path: String) async {
        let (profile, matched, shouldAutoApply) = await store.resolveAutoLUT(
            for: asset,
            filePath: path,
            sampleImage: highResImage ?? previewImage
        )
        guard !Task.isCancelled, asset.assetId == targetId else { return }
        detectedColorProfile = profile
        guard let matched else {
            activeLUT = nil
            isLUTEnabled = false
            return
        }
        activeLUT = matched
        isLUTEnabled = shouldAutoApply
        if shouldAutoApply {
            await renderActiveLUT(lut: matched, assetId: targetId, filePath: path)
        }
    }

    /// 切换全局「自动 LUT 还原模式」（开启 <-> 关闭），即时对当前与后续所有 Log 照片/视频生效，标准 Rec.709 自动跳过
    func toggleGlobalLUTRestoreMode() {
        hasManualLUTOverride = false
        store.preferences.enableAutoLUTRestore.toggle()
    }

    func syncGlobalLUTRestoreMode(_ enabled: Bool) {
        hasManualLUTOverride = false
        lutTask?.cancel()
        lutTask = nil
        let targetId = asset.assetId
        guard let profile = detectedColorProfile else { return }

        guard enabled else {
            isLUTEnabled = false
            if asset.mediaKind == .video {
                videoPlayer?.currentItem?.videoComposition = nil
            }
            return
        }

        // 标准 Rec.709 原片自动跳过，不误套 LUT
        guard profile.isLogFootage else {
            isLUTEnabled = false
            if asset.mediaKind == .video {
                videoPlayer?.currentItem?.videoComposition = nil
            }
            return
        }

        if let lut = activeLUT {
            isLUTEnabled = true
            if asset.mediaKind == .video, let existingComp = activeVideoLUTComposition {
                videoPlayer?.currentItem?.videoComposition = existingComp
                return
            }
            if asset.mediaKind != .video, lutRestoredImage != nil {
                return
            }
            lutTask = Task {
                guard let path = await store.resolveLocalFilePath(for: targetId),
                      !Task.isCancelled, asset.assetId == targetId else { return }
                await renderActiveLUT(lut: lut, assetId: targetId, filePath: path)
            }
        } else {
            // 此前模式关闭时未触发未知设备 GitHub 自动拉取或匹配：开启后立即重新解析
            lutTask = Task {
                guard let path = await store.resolveLocalFilePath(for: targetId),
                      !Task.isCancelled, asset.assetId == targetId else { return }
                await applyAutoLUTIfNeeded(assetId: targetId, filePath: path)
            }
        }
    }

    func selectManualLUT(_ lut: DiscoveredLUTItem?) {
        lutTask?.cancel()
        lutTask = nil
        let targetId = asset.assetId
        hasManualLUTOverride = true
        lutRestoredImage = nil
        activeVideoLUTComposition = nil

        guard let lut else {
            isLUTEnabled = false
            videoPlayer?.currentItem?.videoComposition = nil
            return
        }
        activeLUT = lut
        isLUTEnabled = true
        if let deviceKey = detectedColorProfile?.detectedDeviceKey {
            store.setPreferredLUT(lut, forDeviceKey: deviceKey)
        }
        lutTask = Task {
            guard let path = await store.resolveLocalFilePath(for: targetId),
                  !Task.isCancelled, asset.assetId == targetId else { return }
            await renderActiveLUT(lut: lut, assetId: targetId, filePath: path)
        }
    }

    private func renderActiveLUT(lut: DiscoveredLUTItem, assetId targetId: String, filePath path: String) async {
        if asset.mediaKind == .video {
            let avAsset = AVURLAsset(url: URL(fileURLWithPath: path))
            let comp = await CubeLUTEngine.shared.makeVideoComposition(for: avAsset, lutPath: lut.filePath)
            guard !Task.isCancelled, asset.assetId == targetId else { return }
            activeVideoLUTComposition = comp
            if isLUTEnabled {
                videoPlayer?.currentItem?.videoComposition = comp
            }
            if let poster = highResImage ?? previewImage {
                let lutPath = lut.filePath
                let restoredPoster = await Task.detached(priority: .userInitiated) {
                    CubeLUTEngine.shared.applyLUT(to: poster, lutPath: lutPath)
                }.value
                if !Task.isCancelled, asset.assetId == targetId {
                    lutRestoredImage = restoredPoster
                }
            }
            return
        }

        guard let sourceImg = highResImage ?? previewImage else { return }
        let lutPath = lut.filePath
        let restored = await Task.detached(priority: .userInitiated) {
            CubeLUTEngine.shared.applyLUT(to: sourceImg, lutPath: lutPath)
        }.value
        guard !Task.isCancelled, asset.assetId == targetId else { return }
        lutRestoredImage = restored
    }

    private func analyzeNativeLiveTextIfNeeded(assetId targetId: String, filePath path: String) async {
        guard !Task.isCancelled else { return }
        if let cached = liveTextCache[targetId] {
            if asset.assetId == targetId {
                liveTextAnalysis = cached
            }
            return
        }
        let config = ImageAnalyzer.Configuration([.text])
        let analysis: ImageAnalysis?
        if let orientedImg = highResImage {
            analysis = try? await SharedLiveTextAnalyzer.shared.analyze(
                orientedImg,
                orientation: .up,
                configuration: config
            )
        } else {
            let url = URL(fileURLWithPath: path)
            analysis = try? await SharedLiveTextAnalyzer.shared.analyze(
                imageAt: url,
                orientation: Self.exifOrientation(for: url),
                configuration: config
            )
        }
        guard let analysis else { return }
        guard !Task.isCancelled else { return }
        if !analysis.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            storeLiveTextCache(analysis, for: targetId)
            if asset.assetId == targetId {
                liveTextAnalysis = analysis
            }
        }
    }

    private static func exifOrientation(for url: URL) -> CGImagePropertyOrientation {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let raw = props[kCGImagePropertyOrientation] as? UInt32,
              let orientation = CGImagePropertyOrientation(rawValue: raw) else {
            return .up
        }
        return orientation
    }

    private func storeLiveTextCache(_ analysis: ImageAnalysis, for assetId: String) {
        liveTextCache[assetId] = analysis
        touchLiveTextCacheOrder(for: assetId)
        while liveTextCacheOrder.count > 30 {
            let evicted = liveTextCacheOrder.removeFirst()
            liveTextCache.removeValue(forKey: evicted)
        }
    }

    private func touchLiveTextCacheOrder(for assetId: String) {
        if let existingIdx = liveTextCacheOrder.firstIndex(of: assetId) {
            liveTextCacheOrder.remove(at: existingIdx)
        }
        liveTextCacheOrder.append(assetId)
    }

    func handleEscapeAction() {
        if isSystemFullScreen {
            store.toggleSystemFullscreenPreview()
        } else if isImmersiveOverlay {
            store.toggleImmersivePreview()
        } else {
            stopAllPlayers()
            store.closeLightbox()
        }
    }

    func handleSpaceAction() {
        if hasLiveVideo {
            toggleLivePhotoPlayback()
        } else if let videoPlayer {
            if videoPlayer.timeControlStatus == .playing {
                videoPlayer.pause()
            } else {
                if let item = videoPlayer.currentItem {
                    let dur = CMTimeGetSeconds(item.duration)
                    let cur = CMTimeGetSeconds(videoPlayer.currentTime())
                    if dur.isFinite && dur > 0 && cur >= dur - 0.15 {
                        videoPlayer.seek(to: .zero)
                    }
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
            livePlayer.pause()
            removeEndObserver()
            isPlayingLivePhoto = false
        } else {
            removeEndObserver()
            livePlayer.seek(to: .zero)
            if let item = livePlayer.currentItem {
                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime,
                    object: item,
                    queue: .main
                ) { _ in
                    Task { @MainActor in
                        isPlayingLivePhoto = false
                    }
                }
            }
            isPlayingLivePhoto = true
            livePlayer.play()
        }
    }

    func removeEndObserver() {
        if let obs = endObserver {
            NotificationCenter.default.removeObserver(obs)
            endObserver = nil
        }
    }

    func stopAllPlayers() {
        lutTask?.cancel()
        lutTask = nil
        removeEndObserver()
        livePlayer?.pause()
        livePlayer?.replaceCurrentItem(with: nil)
        videoPlayer?.pause()
        videoPlayer?.replaceCurrentItem(with: nil)
        livePlayer = nil
        videoPlayer = nil
        isPlayingLivePhoto = false
    }
}
