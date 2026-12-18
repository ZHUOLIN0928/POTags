import SwiftUI
import POTagsCore

/// 视频播放器上方悬浮的实时语音字幕条与搜索命中快速跳转胶囊：
/// - 仅在有激活字幕或存在搜索命中片段时呈现，零常驻视觉负担；
/// - 严格遵循 Apple Liquid Glass 材质与 POTagsTheme 语义字号梯度。
struct VideoTimelineOverlayStrip: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let assetId: String
    let timeline: VideoTimelinePresentation?
    let searchJumps: [VideoSearchMatchedSegment]
    let playbackSync: VideoPlaybackSyncState
    let showLiveCaptions: Bool
    let onSeekMilliseconds: (Int) -> Void

    private var activeCaption: VideoTranscriptSegmentPresentation? {
        guard showLiveCaptions else { return nil }
        return playbackSync.activeTranscriptSegment(in: timeline, for: assetId)
    }

    private var currentJumpIndex: Int {
        guard !searchJumps.isEmpty else { return 0 }
        let cur = playbackSync.assetId == assetId ? playbackSync.currentMs : 0
        if let idx = searchJumps.lastIndex(where: { $0.jumpMs <= cur + 400 }) {
            return idx
        }
        return 0
    }

    var body: some View {
        VStack(spacing: 8) {
            if let caption = activeCaption {
                Text(caption.text)
                    .font(POTagsTheme.fontSubheadlineMedium)
                    .foregroundStyle(Color.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 7)
                    .background(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color.black.opacity(0.66))
                    )
                    .frame(maxWidth: 540)
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }

            if !searchJumps.isEmpty {
                searchJumpStrip
                    .transition(.opacity)
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: activeCaption?.id)
    }

    private var searchJumpStrip: some View {
        let idx = currentJumpIndex
        let currentHit = searchJumps[idx]
        let timeLabel = VideoTimelineSegmentPresentation.formatTimestamp(ms: currentHit.jumpMs)
        let sourceLabel = currentHit.source == "asr_transcript"
            ? "字幕"
            : (currentHit.source == "video_ocr_object" ? "画面" : "语义")

        return HStack(spacing: 6) {
            Image(systemName: "sparkle.magnifyingglass")
                .font(POTagsTheme.iconMicro)
                .foregroundStyle(POTagsTheme.searchHighlightInk)
                .padding(4)
                .background(Circle().fill(POTagsTheme.searchHighlightYellow))

            Text("命中 \(idx + 1)/\(searchJumps.count)")
                .font(POTagsTheme.fontCaptionSemibold)
                .monospacedDigit()

            Text("· \(timeLabel) \(sourceLabel)")
                .font(POTagsTheme.fontCaption)
                .monospacedDigit()
                .foregroundStyle(.secondary)

            if searchJumps.count > 1 {
                Divider()
                    .frame(height: 12)
                    .opacity(0.35)

                Button {
                    let prev = (idx - 1 + searchJumps.count) % searchJumps.count
                    onSeekMilliseconds(searchJumps[prev].jumpMs)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(POTagsTheme.iconMicro)
                }
                .buttonStyle(GhostIconButtonStyle(size: 22))
                .help("上一处命中")

                Button {
                    let next = (idx + 1) % searchJumps.count
                    onSeekMilliseconds(searchJumps[next].jumpMs)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconMicro)
                }
                .buttonStyle(GhostIconButtonStyle(size: 22))
                .help("下一处命中")
            }
        }
        .padding(.leading, 8)
        .padding(.trailing, 10)
        .frame(height: 30)
        .nativeLiquidGlassCapsule(interactive: true, clear: false)
    }
}

/// 视频进度条悬停预览气泡（展示指针对应时间戳 + 场景关键对象/字幕摘要）
struct VideoScrubberHoverBadge: View {
    let hoverSeconds: Double
    let duration: Double
    let timeline: VideoTimelinePresentation?

    private var hoverMs: Int {
        max(0, Int((hoverSeconds * 1000).rounded()))
    }

    private var subtitlePreview: String? {
        if let caption = timeline?.transcript?.segments.first(where: { hoverMs >= $0.startMs && hoverMs <= max($0.endMs, $0.startMs + 900) }) {
            return caption.text
        }
        if let seg = timeline?.segments.first(where: { hoverMs >= $0.startMs && hoverMs <= max($0.endMs, $0.startMs + 500) }) {
            if let ocr = seg.ocrText, !ocr.isEmpty { return ocr }
            if !seg.objects.isEmpty { return seg.objects.prefix(3).joined(separator: " · ") }
        }
        return nil
    }

    var body: some View {
        VStack(spacing: 2) {
            Text(VideoPlaybackTimelineBar.formatSeconds(hoverSeconds))
                .font(POTagsTheme.fontCaptionSemibold)
                .monospacedDigit()
            if let preview = subtitlePreview {
                Text(preview)
                    .font(POTagsTheme.fontMicro)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 180)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .nativeLiquidGlassCapsule(interactive: false, clear: false)
        .allowsHitTesting(false)
    }
}

/// 视频倍速选择气泡按钮（从 `LightboxVideoPlayerView` 抽离以保持视图精简）
struct VideoSpeedPopoverButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let playbackRate: Double
    @Binding var isPresented: Bool
    let availableRates: [Double]
    let onSelectRate: (Double) -> Void

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Text(formatRate(playbackRate))
                .font(POTagsTheme.fontCaptionSemibold)
                .monospacedDigit()
                .numericRollTransition()
                .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: playbackRate)
                .frame(minWidth: 32)
        }
        .buttonStyle(ToolbarIconButtonStyle(isActive: isPresented || playbackRate != 1.0))
        .help("播放倍速")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            VStack(spacing: 4) {
                ForEach(availableRates, id: \.self) { rate in
                    Button {
                        onSelectRate(rate)
                        isPresented = false
                    } label: {
                        HStack {
                            Text(formatRate(rate))
                                .font(POTagsTheme.fontFootnoteMedium)
                                .monospacedDigit()
                            Spacer()
                            if abs(playbackRate - rate) < 0.01 {
                                Image(systemName: "checkmark")
                                    .font(POTagsTheme.iconMicro)
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                    }
                    .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: abs(playbackRate - rate) < 0.01, fillWhenIdle: false))
                }
            }
            .padding(10)
            .frame(width: 112)
        }
    }

    private func formatRate(_ rate: Double) -> String {
        abs(rate - rate.rounded()) < 0.01 ? "\(Int(rate))×" : String(format: "%.2g×", rate)
    }
}

/// 视频音量调节气泡按钮（像素锁位可变音量波纹图标）
struct VideoVolumePopoverButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var isMuted: Bool
    @Binding var volume: Double
    @Binding var isPresented: Bool
    let onToggleMute: () -> Void
    let onScrubVolume: (Double) -> Void

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            volumeIcon(font: POTagsTheme.iconRegular)
                .frame(width: 22, height: 22, alignment: .center)
        }
        .buttonStyle(ToolbarIconButtonStyle(isActive: isPresented))
        .help("音量")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            HStack(spacing: 12) {
                Button {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion)) {
                        onToggleMute()
                    }
                } label: {
                    volumeIcon(font: POTagsTheme.iconSmall)
                        .frame(width: 20, height: 20, alignment: .center)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28))

                ThickCapsuleScrubber(
                    value: isMuted ? 0 : volume,
                    total: 1.0,
                    onScrub: { val, _ in onScrubVolume(val) }
                )
                .frame(width: 116)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder
    private func volumeIcon(font: Font) -> some View {
        if isMuted || volume <= 0.01 {
            Image(systemName: "speaker.slash.fill")
                .font(font)
                .contentTransition(.symbolEffect(.replace))
        } else {
            Image(systemName: "speaker.wave.3.fill", variableValue: max(0.08, volume))
                .font(font)
                .contentTransition(.symbolEffect(.replace))
        }
    }
}
