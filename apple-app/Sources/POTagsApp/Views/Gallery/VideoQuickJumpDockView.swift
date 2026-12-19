import SwiftUI
import POTagsCore

/// 视频快速跳转坞分栏（按信息优先级排序：搜索命中 → 关键镜头 → 语音字幕）
enum VideoQuickJumpTab: String, Identifiable, Hashable {
    case hits = "命中"
    case segments = "关键镜头"
    case transcript = "语音字幕"

    var id: String { rawValue }
    var symbolName: String {
        switch self {
        case .hits: return "sparkle.magnifyingglass"
        case .segments: return "film.stack"
        case .transcript: return "captions.bubble"
        }
    }
}

/// 单个快速跳转胶囊数据项（已预格式化时间戳与悬浮提示）
struct VideoQuickJumpItem: Identifiable, Equatable {
    let id: String
    let tab: VideoQuickJumpTab
    let startMs: Int
    let endMs: Int
    let jumpMs: Int
    let timestampLabel: String
    let primaryText: String
    let badgeText: String?
    let tooltip: String
    let isSearchHit: Bool
    let hasAudio: Bool
}

/// 主播放控制条正下方的独立 Liquid Glass 视频快速跳转坞：
/// - 左侧提供分段标签切换（仅展示当前视频存在数据的分栏）；
/// - 右侧横向滚动展示跳转胶囊，并随播放进度自动居中滚动高亮当前项；
/// - 内层控件零叠加玻璃材质，避免 Glass-on-Glass 与暗色霓虹亮边。
struct VideoQuickJumpDockView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let assetId: String
    let timeline: VideoTimelinePresentation?
    let searchJumps: [VideoSearchMatchedSegment]
    let playbackSync: VideoPlaybackSyncState
    let onSeekMilliseconds: (Int) -> Void

    @ViewState private var selectedTab: VideoQuickJumpTab = .segments
    @ViewState private var isHoveringDock: Bool = false
    @Namespace private var tabThumbNamespace

    private var availableTabs: [VideoQuickJumpTab] {
        var tabs: [VideoQuickJumpTab] = []
        if !searchJumps.isEmpty { tabs.append(.hits) }
        if !(timeline?.segments.isEmpty ?? true) { tabs.append(.segments) }
        if !(timeline?.transcript?.segments.isEmpty ?? true) { tabs.append(.transcript) }
        return tabs
    }

    private var effectiveTab: VideoQuickJumpTab? {
        availableTabs.contains(selectedTab) ? selectedTab : availableTabs.first
    }

    private var currentItems: [VideoQuickJumpItem] {
        guard let tab = effectiveTab else { return [] }
        return Self.buildItems(for: tab, timeline: timeline, searchJumps: searchJumps)
    }

    private var activeItemId: String? {
        guard let tab = effectiveTab else { return nil }
        let curMs = playbackSync.assetId == assetId ? playbackSync.currentMs : 0
        return Self.activeItemId(in: currentItems, for: tab, currentMs: curMs)
    }

    var body: some View {
        if let tab = effectiveTab, !currentItems.isEmpty {
            HStack(spacing: 10) {
                tabRail(activeTab: tab)
                Divider().frame(height: 18).opacity(0.24)
                chipScrollStrip(items: currentItems, activeId: activeItemId)
            }
            .padding(7)
            .frame(height: 44)
            .frame(maxWidth: 740)
            .nativeLiquidGlassPanel(cornerRadius: 18)
            .overlay(topSpecularHighlight)
            .onHover { isHoveringDock = $0 }
            .onAppear { syncDefaultTab() }
            .onChange(of: assetId) { _, _ in syncDefaultTab() }
            .onChange(of: searchJumps.count) { oldCount, newCount in
                if oldCount == 0 && newCount > 0 {
                    selectedTab = .hits
                } else if !availableTabs.contains(selectedTab), let fallback = availableTabs.first {
                    selectedTab = fallback
                }
            }
        }
    }

    private var topSpecularHighlight: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(
                LinearGradient(
                    stops: [
                        .init(color: Color.white.opacity(colorScheme == .dark ? 0.14 : 0.42), location: 0.0),
                        .init(color: Color.clear, location: 0.36)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.5
            )
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func tabRail(activeTab: VideoQuickJumpTab) -> some View {
        let railFill = Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06)
        if availableTabs.count == 1 {
            let count = countFor(activeTab)
            HStack(spacing: 5) {
                Image(systemName: activeTab.symbolName)
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(activeTab == .hits ? POTagsTheme.searchHighlightInk : .secondary)
                    .padding(activeTab == .hits ? 3 : 0)
                    .background(activeTab == .hits ? Circle().fill(POTagsTheme.searchHighlightYellow) : nil)
                Text("\(activeTab.rawValue) \(count)")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .monospacedDigit()
                    .lineLimit(1)
            }
            .padding(.horizontal, 8)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(railFill))
            .fixedSize()
        } else {
            HStack(spacing: 2) {
                ForEach(availableTabs) { tab in
                    tabButton(tab, isSelected: tab == activeTab)
                }
            }
            .padding(2)
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(railFill))
            .fixedSize()
        }
    }

    private func tabButton(_ tab: VideoQuickJumpTab, isSelected: Bool) -> some View {
        let count = countFor(tab)
        let iconColor: Color = (tab == .hits && !isSelected)
            ? POTagsTheme.searchHighlightYellow
            : (isSelected ? .primary : .secondary)
        return Button {
            guard !isSelected else { return }
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                selectedTab = tab
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: tab.symbolName)
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(iconColor)
                Text(tab.rawValue)
                    .font(isSelected ? POTagsTheme.fontCaptionSemibold : POTagsTheme.fontCaption)
                    .lineLimit(1)
                Text("\(count)")
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(isSelected ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.85))
            }
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.90))
                        .matchedGeometryEffect(id: "quickJumpTabThumb", in: tabThumbNamespace)
                }
            }
        }
        .buttonStyle(QuietSegmentButtonStyle(isSelected: isSelected))
        .accessibilityLabel("\(tab.rawValue)，共 \(count) 项")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func chipScrollStrip(items: [VideoQuickJumpItem], activeId: String?) -> some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 6) {
                    ForEach(items) { item in
                        let isActive = item.id == activeId
                        Button { onSeekMilliseconds(item.jumpMs) } label: {
                            chipContent(item, isActive: isActive)
                        }
                        .buttonStyle(QuickJumpChipButtonStyle(isActive: isActive, isSearchHit: item.isSearchHit))
                        .id(item.id)
                        .help(item.tooltip)
                        .accessibilityLabel(item.tooltip)
                        .accessibilityAddTraits(isActive ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 2)
            }
            .scrollIndicators(.never)
            .scrollEdgeEffectStyle(.soft, for: .horizontal)
            .onChange(of: activeId) { _, nextId in
                guard let nextId, !isHoveringDock else { return }
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(nextId, anchor: .center)
                }
            }
            .onChange(of: effectiveTab) { _, _ in
                guard let targetId = activeId ?? items.first?.id else { return }
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    proxy.scrollTo(targetId, anchor: .center)
                }
            }
            .onChange(of: assetId) { _, _ in
                if let targetId = activeId ?? items.first?.id { proxy.scrollTo(targetId, anchor: .center) }
            }
            .onAppear {
                if let targetId = activeId ?? items.first?.id { proxy.scrollTo(targetId, anchor: .center) }
            }
        }
    }

    private func chipContent(_ item: VideoQuickJumpItem, isActive: Bool) -> some View {
        let hitActive = item.isSearchHit && isActive
        return HStack(spacing: 6) {
            if item.isSearchHit {
                Circle().fill(POTagsTheme.searchHighlightYellow).frame(width: 6, height: 6)
            } else if item.hasAudio {
                Image(systemName: "waveform")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(isActive ? Color.accentColor : .secondary)
            }

            Text(item.timestampLabel)
                .font(POTagsTheme.fontMicro.weight(.semibold))
                .monospacedDigit()
                .foregroundStyle(hitActive ? POTagsTheme.searchHighlightInk : (isActive ? .primary : .secondary))
                .padding(.horizontal, hitActive ? 5 : 0)
                .padding(.vertical, hitActive ? 1 : 0)
                .background(hitActive ? Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow) : nil)

            if let badge = item.badgeText {
                Text(badge).font(POTagsTheme.fontMicro).foregroundStyle(.secondary)
            }

            Text(item.primaryText)
                .font(isActive ? POTagsTheme.fontCaptionSemibold : POTagsTheme.fontCaption)
                .foregroundStyle(isActive ? Color.primary : Color.primary.opacity(0.84))
                .lineLimit(1)
                .frame(maxWidth: item.tab == .transcript ? 200 : 168, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .frame(height: 30)
    }

    private func countFor(_ tab: VideoQuickJumpTab) -> Int {
        switch tab {
        case .hits: return searchJumps.count
        case .segments: return timeline?.segments.count ?? 0
        case .transcript: return timeline?.transcript?.segments.count ?? 0
        }
    }

    private func syncDefaultTab() {
        if let first = availableTabs.first { selectedTab = first }
    }

    static func sourceLabel(for source: String) -> String {
        source == "asr_transcript" ? "字幕" : (source == "video_ocr_object" ? "画面" : "语义")
    }

    static func buildItems(
        for tab: VideoQuickJumpTab,
        timeline: VideoTimelinePresentation?,
        searchJumps: [VideoSearchMatchedSegment]
    ) -> [VideoQuickJumpItem] {
        switch tab {
        case .hits:
            return searchJumps.enumerated().map { idx, hit in
                let ts = VideoTimelineSegmentPresentation.formatTimestamp(ms: hit.jumpMs)
                let src = sourceLabel(for: hit.source)
                let trimmed = hit.snippet?.trimmingCharacters(in: .whitespacesAndNewlines)
                let snippet = (trimmed?.isEmpty == false) ? trimmed : nil
                return VideoQuickJumpItem(
                    id: "hit-\(idx)-\(hit.jumpMs)", tab: .hits,
                    startMs: hit.startMs, endMs: hit.endMs, jumpMs: hit.jumpMs, timestampLabel: ts,
                    primaryText: snippet ?? "\(src)命中", badgeText: snippet == nil ? nil : src,
                    tooltip: snippet.map { "\(ts) · \(src)命中：\($0)" } ?? "\(ts) · \(src)命中",
                    isSearchHit: true, hasAudio: false
                )
            }
        case .segments:
            return (timeline?.segments ?? []).map { seg in
                let label = (seg.ocrText?.isEmpty == false ? seg.ocrText : nil)
                    ?? (seg.objects.isEmpty ? "镜头 \(seg.segmentIndex + 1)" : seg.objects.prefix(3).joined(separator: " · "))
                return VideoQuickJumpItem(
                    id: "seg-\(seg.segmentIndex)", tab: .segments,
                    startMs: seg.startMs, endMs: seg.endMs, jumpMs: seg.keyframeMs, timestampLabel: seg.keyframeLabel,
                    primaryText: label, badgeText: nil, tooltip: "\(seg.rangeLabel) · \(label)",
                    isSearchHit: false, hasAudio: seg.hasAudioActivity
                )
            }
        case .transcript:
            return (timeline?.transcript?.segments ?? []).map { seg in
                VideoQuickJumpItem(
                    id: "asr-\(seg.id)", tab: .transcript,
                    startMs: seg.startMs, endMs: seg.endMs, jumpMs: seg.startMs, timestampLabel: seg.timestampLabel,
                    primaryText: seg.text, badgeText: nil, tooltip: "\(seg.timestampLabel) · \(seg.text)",
                    isSearchHit: false, hasAudio: false
                )
            }
        }
    }

    static func activeItemId(in items: [VideoQuickJumpItem], for tab: VideoQuickJumpTab, currentMs: Int) -> String? {
        guard !items.isEmpty else { return nil }
        switch tab {
        case .transcript:
            return items.first { currentMs >= $0.startMs && currentMs <= max($0.endMs, $0.startMs + 800) }?.id
        case .segments:
            return items.first { currentMs >= $0.startMs && currentMs <= max($0.endMs, $0.startMs + 500) }?.id
                ?? items.last { $0.startMs <= currentMs }?.id
        case .hits:
            return items.first { currentMs >= $0.startMs && currentMs <= max($0.endMs, $0.jumpMs + 1000) }?.id
                ?? items.last { $0.jumpMs <= currentMs + 400 }?.id ?? items.first?.id
        }
    }
}

/// 同心圆角跳转胶囊按钮样式（覆盖 Default / Hover / Pressed / Active / Disabled）
private struct QuickJumpChipButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let isActive: Bool
    let isSearchHit: Bool
    @ViewState private var isHovered: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let fillColor: Color = {
            if isActive {
                return isSearchHit
                    ? POTagsTheme.searchHighlightYellow.opacity(colorScheme == .dark ? 0.22 : 0.26)
                    : (colorScheme == .dark ? Color.white.opacity(0.20) : Color.black.opacity(0.11))
            }
            if isHovered {
                return colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.07)
            }
            return colorScheme == .dark ? Color.white.opacity(0.05) : Color.black.opacity(0.035)
        }()

        configuration.label
            .background(RoundedRectangle(cornerRadius: 11, style: .continuous).fill(fillColor))
            .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.4)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}
