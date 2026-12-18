import SwiftUI
import AppKit
import POTagsCore

/// macOS 26 悬浮液态玻璃信息检视器：
/// - 浮于主画布右侧（零网格重排卡顿、通透玻璃材质）；
/// - 实时读取完整 EXIF 摄影参数（相机、镜头、光圈、快门、ISO、焦距、色彩空间、格式），统一规整对齐；
/// - 支持人物跳转、场景、自动文字识别与拷贝、文件清单与访达定位。
public struct AssetInspectorView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var exifDetail: PhotoEXIFDetail?
    @ViewState private var showAnalysisDetails: Bool = false
    @ViewState private var showCustomizePopover: Bool = false
    @ViewState private var highlightedSectionId: String? = nil

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Text("信息")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                Button {
                    showCustomizePopover.toggle()
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(showCustomizePopover ? Color.accentColor : .secondary)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .help("自定义检视器模块与排序")
                .popover(isPresented: $showCustomizePopover, arrowEdge: .bottom) {
                    InspectorCustomizePopover(layout: store.preferences.inspectorLayout)
                }

                Button {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                        store.showInspector = false
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(GhostIconButtonStyle(size: 26))
                .help("关闭检视器 (⌘I)")
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            Divider().opacity(0.35)

            Group {
                if store.selection == .backgroundTasks {
                    POTagsEmptyStateView(
                        symbol: "gauge.with.dots.needle.33percent",
                        title: "后台活动"
                    )
                } else if let asset = store.selectedAsset {
                    let validDetail = store.selectionState.validDetail(for: asset.assetId)
                    let presentation = AssetDetailPresentation(asset: asset, detail: validDetail)
                    let backend = BackendAnalysisPresentation(asset: asset, detail: validDetail)
                    let privacyGuard = PrivacyGuardPresentation.parse(asset: asset, detail: validDetail)
                    let videoTimeline = asset.mediaKind == .video
                        ? VideoTimelinePresentation.parse(from: validDetail?.signals ?? asset.signals ?? [])
                        : nil
                    let hasTechnicalDetails = (backend.duplicate?.isDuplicate == true)
                        || (backend.quality?.shouldDisplayCard == true)
                        || backend.shouldDisplayObjectsCard
                    let layout = store.preferences.inspectorLayout
                    let visibleSections = layout.orderedSections.filter { layout.isVisible($0) }
                    ScrollViewReader { scrollProxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 16) {
                                headerSection(asset)
                                if let privacyGuard, privacyGuard.shouldDisplayInspectorCard {
                                    InspectorPrivacyGuardCard(
                                        info: privacyGuard,
                                        onMoveToVault: { Task { await store.requestMoveAssetsToVault([asset.assetId]) } },
                                        onMarkSafe: { Task { await store.markAssetsPrivacySafe([asset.assetId]) } },
                                        onTapDocumentTag: { store.searchByTag($0) }
                                    )
                                }
                                ForEach(visibleSections) { section in
                                    inspectorSectionView(
                                        section,
                                        asset: asset,
                                        presentation: presentation,
                                        backend: backend,
                                        videoTimeline: videoTimeline,
                                        hasTechnicalDetails: hasTechnicalDetails
                                    )
                                    .id(section.rawValue)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                            .strokeBorder(
                                                highlightedSectionId == section.rawValue ? POTagsTheme.searchHighlightYellow : Color.clear,
                                                lineWidth: 2
                                            )
                                            .allowsHitTesting(false)
                                    )
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 14)
                        }
                        .nativeSoftTopEdgeBlur()
                        .forceOverlayScrollbars()
                        .onChange(of: store.searchHighlightState.inspectorFocusNonce, initial: true) { _, _ in
                            guard let target = store.searchHighlightState.inspectorFocusSectionId else { return }
                            Task { @MainActor in
                                await Task.yield()
                                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                    scrollProxy.scrollTo(target, anchor: .center)
                                    highlightedSectionId = target
                                }
                                try? await Task.sleep(for: .seconds(2.2))
                                if highlightedSectionId == target {
                                    withAnimation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion)) {
                                        highlightedSectionId = nil
                                    }
                                }
                            }
                        }
                    }
                    .task(id: asset.assetId) {
                        exifDetail = nil
                        let autoExpand = store.selection == .album("smart-duplicates") || store.selection == .album("smart-blurry")
                        if showAnalysisDetails != autoExpand { showAnalysisDetails = autoExpand }
                        if let path = store.localFilePathMap[asset.assetId] ?? store.allFilePathMap[asset.assetId] {
                            exifDetail = await PhotoEXIFReader.read(filePath: path)
                        }
                        await store.ensureAutoOCR(for: asset)
                    }
                } else {
                    POTagsEmptyStateView(
                        symbol: "info.circle",
                        title: "未选择照片"
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .foregroundStyle(.primary)
    }

    @ViewBuilder
    private func inspectorSectionView(
        _ section: InspectorSectionKind,
        asset: AssetSummary,
        presentation: AssetDetailPresentation,
        backend: BackendAnalysisPresentation,
        videoTimeline: VideoTimelinePresentation?,
        hasTechnicalDetails: Bool
    ) -> some View {
        switch section {
        case .cameraSpecs:
            if let exif = exifDetail, exif.hasCameraSpecs { InspectorCameraSpecsCard(exif: exif) }
        case .videoTimeline:
            let jumps = store.searchHighlightState.activeQuery.isEmpty ? [] : asset.videoSearchJumps
            if videoTimeline != nil || !jumps.isEmpty {
                InspectorVideoTimelineCard(
                    assetId: asset.assetId, timeline: videoTimeline, searchJumps: jumps,
                    activeSearchQuery: store.searchHighlightState.activeQuery,
                    playbackSync: store.daemonBridge.videoPlaybackSync,
                    onSeekMilliseconds: { ms in
                        if store.lightboxAssetId != asset.assetId { store.openLightbox(assetId: asset.assetId) }
                        guard store.lightboxAssetId == asset.assetId else { return }
                        store.dispatchVideoSeek(assetId: asset.assetId, milliseconds: ms)
                    },
                    onCopyTranscript: { _ in store.showToast("已拷贝语音字幕") }
                )
            }
        case .personalTags:
            InspectorPersonalTagsCard(store: store, asset: asset, autoTags: backend.autoTags, userTags: backend.userTags)
        case .aiProvenance:
            if presentation.aiProvenance.shouldDisplayCard { InspectorAIProvenanceCard(info: presentation.aiProvenance) }
        case .basicInfo:
            infoSection(asset, aiProvenance: presentation.aiProvenance, hideDuplicateCamera: exifDetail?.hasCameraSpecs == true && exifDetail?.camera != nil)
        case .peopleAndScene:
            InspectorPeopleAndSceneCard(store: store, asset: asset, personNames: backend.mergedPersonNames, sceneTags: presentation.sceneTags)
        case .ocrText:
            if asset.mediaKind != .video || presentation.ocrText != nil { ocrSection(asset: asset, ocrText: presentation.ocrText) }
        case .technicalDetails:
            if hasTechnicalDetails {
                InspectorTechnicalDisclosureSection(backend: backend, isExpanded: $showAnalysisDetails, onTapTag: { store.searchByTag($0) })
            }
        case .files:
            filesSection(asset: asset, files: presentation.files)
        }
    }

    private func headerSection(_ asset: AssetSummary) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !store.isLightboxOpen {
                Color.clear
                    .frame(height: 168)
                    .overlay {
                        AsyncThumbnailView(
                            filePath: store.localFilePathMap[asset.assetId] ?? store.allFilePathMap[asset.assetId],
                            mediaKind: asset.mediaKind,
                            isOnline: asset.isOnline,
                            maxPixelSize: 520,
                            fallbackPixelSize: 360
                        )
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .onTapGesture {
                        if store.selection == .people || store.selection == .backgroundTasks {
                            store.selectDestination(.allPhotos)
                        }
                        store.openLightbox(assetId: asset.assetId)
                    }
                    .help("打开大图")
            }

            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(asset.primaryFilename)
                        .font(POTagsTheme.fontBodyStrong)
                        .lineLimit(2)
                    Text(POTagsFormatters.displayDate(asset.capturedAt))
                        .font(POTagsTheme.fontFootnote)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    Task { await store.toggleFavorite(assetId: asset.assetId) }
                } label: {
                    Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                        .font(POTagsTheme.iconLarge)
                        .foregroundStyle(asset.isFavorite ? Color.red : Color.primary)
                        .symbolEffect(.bounce, value: asset.isFavorite)
                }
                .buttonStyle(GhostIconButtonStyle(size: 32))
                .help(asset.isFavorite ? "取消收藏" : "收藏")
            }

            StarRatingControl(rating: asset.rating) { next in
                Task { await store.setRating(assetId: asset.assetId, rating: next) }
            }
        }
    }

    private func infoSection(_ asset: AssetSummary, aiProvenance: AIProvenancePresentation, hideDuplicateCamera: Bool) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            sectionTitle("基本属性")

            VStack(spacing: 9) {
                kvRow("类型", asset.mediaKind.displayName)
                if let fmt = exifDetail?.formatLabel {
                    kvRow("格式", fmt)
                }
                kvRow("尺寸", asset.displayDimensions ?? "—")
                if let duration = POTagsFormatters.videoDuration(asset.durationMs), asset.mediaKind == .video {
                    kvRow("时长", duration)
                }
                kvRow("大小", POTagsFormatters.fileSize(asset.totalByteSize))
                if !hideDuplicateCamera, let camera = exifDetail?.camera ?? asset.displayCamera {
                    kvRow("设备", camera)
                }
                if let color = exifDetail?.colorProfile {
                    kvRow("色彩空间", color)
                }
                if let loc = asset.locationLabel {
                    kvRow("位置", loc)
                }
                kvRow("来源", resolvedProvenanceLabel(asset: asset, exif: exifDetail, aiProvenance: aiProvenance))
                kvRow("完整性", asset.hashState == .verified ? "已校验" : "待校验")
                kvRow("状态", asset.isOnline ? "在线" : "离线")
            }
            .padding(14)
            .background(cardBackdrop)
        }
    }

    private func resolvedProvenanceLabel(asset: AssetSummary, exif: PhotoEXIFDetail?, aiProvenance: AIProvenancePresentation) -> String {
        switch asset.aiProvenanceKind {
        case .aiGenerated, .aiAssisted:
            if let gen = aiProvenance.generator?.trimmingCharacters(in: .whitespacesAndNewlines), !gen.isEmpty {
                return "AI 生成（\(gen)）"
            }
            return asset.aiProvenanceKind.displayName
        case .c2paVerified:
            return "C2PA 可信原片"
        case .cameraOriginal, .unknown:
            let cam = (exif?.camera ?? asset.displayCamera)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard asset.aiProvenanceKind == .cameraOriginal || !cam.isEmpty else { return "普通图片" }
            if cam.localizedCaseInsensitiveContains("iPhone") { return "iPhone 原片" }
            if cam.localizedCaseInsensitiveContains("iPad") { return "iPad 原片" }
            if cam.localizedCaseInsensitiveContains("DJI") { return "DJI 原片" }
            if let brand = ["Sony", "Canon", "Nikon", "FUJIFILM", "Leica"].first(where: { cam.localizedCaseInsensitiveContains($0) }) {
                return "\(brand) 相机原片"
            }
            return "相机原片"
        }
    }

    private func ocrSection(asset: AssetSummary, ocrText: String?) -> some View {
        let isRunning = store.jobsState.isOCRRunning(for: asset.assetId)
        let checkedEmpty = store.jobsState.ocrCheckedEmptyAssetIds.contains(asset.assetId)

        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                sectionTitle("图中文字")
                Spacer()
                if let ocrText, !ocrText.isEmpty {
                    Button("拷贝") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(ocrText, forType: .string)
                        store.showToast("已拷贝图中文字")
                    }
                    .buttonStyle(InlineTextButtonStyle())
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                if let ocrText, !ocrText.isEmpty {
                    Text(ocrText).font(POTagsTheme.fontSubheadline).textSelection(.enabled).lineSpacing(4)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if isRunning || (!checkedEmpty && store.preferences.enableAutoOCR) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在识别...").font(POTagsTheme.fontFootnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text("未识别到文字").font(POTagsTheme.fontFootnote).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(14)
            .background(cardBackdrop)
        }
    }

    @ViewBuilder
    private func filesSection(asset: AssetSummary, files: [FileInstance]) -> some View {
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    sectionTitle("文件")
                    Spacer()
                    Button("在访达中显示") {
                        Task { await store.revealInFinder(assetId: asset.assetId) }
                    }
                    .buttonStyle(InlineTextButtonStyle())
                }

                VStack(spacing: 0) {
                    ForEach(Array(files.enumerated()), id: \.element.id) { idx, file in
                        if idx > 0 {
                            Divider().opacity(0.35).padding(.vertical, 8)
                        }
                        HStack {
                            Text(file.role.displayName)
                                .font(POTagsTheme.fontSubheadlineMedium)
                            Spacer()
                            Text(POTagsFormatters.fileSize(file.byteSize))
                                .font(POTagsTheme.fontFootnote)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .help(file.relPath)
                    }
                }
                .padding(14)
                .background(cardBackdrop)
            }
        }
    }

    private var cardBackdrop: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous)
            .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title).font(POTagsTheme.fontCaptionSemibold).foregroundStyle(.secondary).padding(.leading, 2)
    }
    private func kvRow(_ key: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(key).font(POTagsTheme.fontSubheadline).foregroundStyle(.secondary).frame(width: 64, alignment: .leading)
            Text(value).font(POTagsTheme.fontSubheadlineMedium).monospacedDigit()
                .lineLimit(1).truncationMode(.middle).frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
