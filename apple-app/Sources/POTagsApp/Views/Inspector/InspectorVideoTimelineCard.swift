import SwiftUI
import AppKit
import POTagsCore

/// TASK-006 视频时间轴与 Apple Speech 离线语音字幕检视卡（支持关键段/字幕分栏切换、实时高亮当前播放段与台词）
struct InspectorVideoTimelineCard: View {
    private enum TimelineTab: String, CaseIterable, Identifiable {
        case segments = "关键段"
        case transcript = "字幕"
        var id: String { rawValue }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let assetId: String
    let timeline: VideoTimelinePresentation?
    let searchJumps: [VideoSearchMatchedSegment]
    let activeSearchQuery: String
    let playbackSync: VideoPlaybackSyncState
    let onSeekMilliseconds: (Int) -> Void
    let onCopyTranscript: (String) -> Void

    @ViewState private var selectedTab: TimelineTab = .segments
    @ViewState private var scrubbingMs: Int?

    private var hasSegments: Bool { !(timeline?.segments.isEmpty ?? true) }
    private var hasTranscript: Bool {
        guard let tr = timeline?.transcript else { return false }
        return tr.hasTranscript || tr.statusHint != nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !activeSearchQuery.isEmpty && !searchJumps.isEmpty {
                searchJumpSection
            }
            if hasSegments && hasTranscript {
                HStack(spacing: 4) {
                    ForEach(TimelineTab.allCases) { tab in
                        let isSelected = selectedTab == tab
                        let count = tab == .segments
                            ? (timeline?.segments.count ?? 0)
                            : (timeline?.transcript?.segments.count ?? 0)
                        Button {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                selectedTab = tab
                            }
                        } label: {
                            Text(count > 0 ? "\(tab.rawValue) (\(count))" : tab.rawValue)
                                .font(isSelected ? POTagsTheme.fontCaptionSemibold : POTagsTheme.fontCaption)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 5)
                        }
                        .buttonStyle(QuietSegmentButtonStyle(isSelected: isSelected))
                    }
                }
                .padding(3)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
                )
            }
            if let timeline, hasSegments, (!hasTranscript || selectedTab == .segments) {
                timelineSection(timeline)
            }
            if let transcript = timeline?.transcript, hasTranscript, (!hasSegments || selectedTab == .transcript) {
                transcriptSection(transcript)
            }
        }
        .onChange(of: assetId) { _, _ in
            selectedTab = hasSegments ? .segments : .transcript
        }
    }

    private var searchJumpSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("搜索命中")
                .font(POTagsTheme.fontCaptionSemibold)
                .foregroundStyle(.secondary)
            ForEach(searchJumps, id: \.jumpMs) { hit in
                let time = VideoTimelineSegmentPresentation.formatTimestamp(ms: hit.jumpMs)
                let source = hit.source == "asr_transcript" ? "字幕" : (hit.source == "video_ocr_object" ? "画面" : "语义")
                Button {
                    onSeekMilliseconds(hit.jumpMs)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "play.circle")
                        Text(time).monospacedDigit()
                        Spacer()
                        Text(source).foregroundStyle(.secondary)
                    }
                    .font(POTagsTheme.fontCaption)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, fillWhenIdle: false))
                .accessibilityLabel("跳转至 \(time)，\(source)命中")
                .help("跳转至 \(time)")
            }
        }
    }

    private func timelineSection(_ timeline: VideoTimelinePresentation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "film.stack")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
                Text("视频时间轴")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                if let fps = timeline.fpsDisplay {
                    Text(fps)
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.leading, 2)

            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text(timeline.compressionSummary)
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Spacer()
                    Image(systemName: timeline.hasAudio ? "waveform" : "speaker.slash")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(.secondary)
                        .help(timeline.hasAudio ? "包含音频轨" : "无音频轨")
                }

                let activeSegIdx = playbackSync.activeSegmentIndex(in: timeline, for: assetId)
                if timeline.durationMs > 0 {
                    keyframeScrubberTrack(timeline)
                }
                VStack(spacing: 6) {
                    ForEach(timeline.segments) { segment in
                        let isPlayingHere = activeSegIdx == segment.segmentIndex
                        Button {
                            onSeekMilliseconds(segment.keyframeMs)
                        } label: {
                            segmentRow(segment, isPlayingHere: isPlayingHere)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, isSelected: isPlayingHere, fillWhenIdle: false))
                        .help("点击跳转至 \(segment.keyframeLabel)")
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
            )
        }
    }

    private func transcriptSection(_ transcript: VideoTranscriptPresentation) -> some View {
        let lowerQuery = activeSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "captions.bubble")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
                Text("语音字幕")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                if !transcript.fullText.isEmpty {
                    Button("拷贝") {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(transcript.fullText, forType: .string)
                        onCopyTranscript(transcript.fullText)
                    }
                    .buttonStyle(InlineTextButtonStyle())
                }
            }
            .padding(.leading, 2)

            VStack(alignment: .leading, spacing: 6) {
                if !transcript.segments.isEmpty {
                    let activeCaptionId = playbackSync.activeTranscriptSegment(in: timeline, for: assetId)?.id
                    ForEach(transcript.segments) { seg in
                        let isQueryHit = !lowerQuery.isEmpty && seg.text.lowercased().contains(lowerQuery)
                        let isSpeakingNow = activeCaptionId == seg.id
                        Button {
                            onSeekMilliseconds(seg.startMs)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(seg.timestampLabel)
                                    .font(POTagsTheme.fontMicro)
                                    .monospacedDigit()
                                    .foregroundStyle(isQueryHit ? POTagsTheme.searchHighlightInk : (isSpeakingNow ? Color.accentColor : .secondary))
                                    .padding(.horizontal, isQueryHit ? 5 : 0)
                                    .padding(.vertical, isQueryHit ? 1 : 0)
                                    .background(
                                        isQueryHit
                                            ? Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow)
                                            : nil
                                    )
                                Text(seg.text)
                                    .font(isSpeakingNow ? POTagsTheme.fontCaptionSemibold : POTagsTheme.fontCaption)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: isQueryHit || isSpeakingNow, fillWhenIdle: false))
                        .help("点击跳转至 \(seg.timestampLabel)")
                    }
                } else if !transcript.fullText.isEmpty {
                    Text(transcript.fullText)
                        .font(POTagsTheme.fontCaption)
                        .textSelection(.enabled)
                        .lineSpacing(3)
                } else if let hint = transcript.statusHint {
                    Text(hint)
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
            )
        }
    }

    private func segmentRow(_ segment: VideoTimelineSegmentPresentation, isPlayingHere: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: isPlayingHere ? "waveform.circle.fill" : "play.circle.fill")
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(isPlayingHere ? Color.accentColor : .secondary)
                Text(segment.rangeLabel)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .foregroundStyle(isPlayingHere ? Color.accentColor : .primary)
                    .monospacedDigit()
                Spacer()
                if segment.hasAudioActivity {
                    Image(systemName: "waveform")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(isPlayingHere ? Color.accentColor : .secondary)
                }
            }

            if !segment.objects.isEmpty {
                Text(segment.objects.prefix(5).joined(separator: " · "))
                    .font(POTagsTheme.fontMicro)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if let ocr = segment.ocrText, !ocr.isEmpty {
                Text(ocr)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.primary.opacity(0.85))
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.06 : 0.04))
        )
    }

    private func keyframeScrubberTrack(_ timeline: VideoTimelinePresentation) -> some View {
        let duration = max(1, timeline.durationMs)
        let syncedMs = playbackSync.assetId == assetId ? playbackSync.currentMs : 0
        let displayMs = scrubbingMs ?? min(duration, max(0, syncedMs))
        let fraction = min(1.0, max(0.0, Double(displayMs) / Double(duration)))

        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(VideoTimelineSegmentPresentation.formatTimestamp(ms: displayMs))
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(scrubbingMs != nil ? Color.accentColor : .secondary)
                Spacer()
                Text(VideoTimelineSegmentPresentation.formatTimestamp(ms: duration))
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            GeometryReader { geo in
                let trackWidth = max(1, geo.size.width)
                ZStack(alignment: .leading) {
                    Capsule(style: .continuous)
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.12))
                        .frame(height: 6)

                    Capsule(style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: max(6, trackWidth * fraction), height: 6)

                    ForEach(timeline.segments) { seg in
                        let markerX = trackWidth * min(1.0, max(0.0, Double(seg.keyframeMs) / Double(duration)))
                        Circle()
                            .fill(Color.primary.opacity(0.65))
                            .frame(width: 5, height: 5)
                            .position(x: markerX, y: 10)
                    }

                    Circle()
                        .fill(Color.white)
                        .overlay(Circle().strokeBorder(Color.accentColor, lineWidth: 2))
                        .frame(width: 13, height: 13)
                        .position(x: min(trackWidth - 6.5, max(6.5, trackWidth * fraction)), y: 10)
                }
                .frame(height: 20)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = min(1.0, max(0.0, value.location.x / trackWidth))
                            let targetMs = Int((ratio * Double(duration)).rounded())
                            scrubbingMs = targetMs
                            onSeekMilliseconds(targetMs)
                        }
                        .onEnded { value in
                            let ratio = min(1.0, max(0.0, value.location.x / trackWidth))
                            let targetMs = Int((ratio * Double(duration)).rounded())
                            onSeekMilliseconds(targetMs)
                            scrubbingMs = nil
                        }
                )
            }
            .frame(height: 20)
        }
    }
}
