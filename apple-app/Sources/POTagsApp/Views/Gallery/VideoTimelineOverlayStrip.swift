import SwiftUI
import POTagsCore

/// 视频播放器上方悬浮的实时语音字幕条（仅在字幕开启且当前句激活时呈现，零常驻视觉负担）。
/// 快速跳转（命中 / 关键镜头 / 语音字幕）已独立置于主进度条下方的 `VideoQuickJumpDockView`。
struct VideoTimelineOverlayStrip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let assetId: String
    let timeline: VideoTimelinePresentation?
    let playbackSync: VideoPlaybackSyncState
    let showLiveCaptions: Bool

    private var activeCaption: VideoTranscriptSegmentPresentation? {
        guard showLiveCaptions else { return nil }
        return playbackSync.activeTranscriptSegment(in: timeline, for: assetId)
    }

    var body: some View {
        Group {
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
        }
        .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: activeCaption?.id)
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
