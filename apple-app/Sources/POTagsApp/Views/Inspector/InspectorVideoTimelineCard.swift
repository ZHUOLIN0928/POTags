import SwiftUI
import AppKit
import POTagsCore

/// TASK-006 视频时间轴与 Apple Speech 离线语音字幕检视卡（点击任意关键段或台词秒跳对应画面）
struct InspectorVideoTimelineCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let timeline: VideoTimelinePresentation?
    let searchJumps: [VideoSearchMatchedSegment]
    let activeSearchQuery: String
    let onSeekMilliseconds: (Int) -> Void
    let onCopyTranscript: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !activeSearchQuery.isEmpty && !searchJumps.isEmpty {
                searchJumpSection
            }
            if let timeline, !timeline.segments.isEmpty {
                timelineSection(timeline)
            }
            if let transcript = timeline?.transcript, transcript.hasTranscript || transcript.statusHint != nil {
                transcriptSection(transcript)
            }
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

                VStack(spacing: 6) {
                    ForEach(timeline.segments) { segment in
                        Button {
                            onSeekMilliseconds(segment.keyframeMs)
                        } label: {
                            segmentRow(segment)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, fillWhenIdle: false))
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
                    ForEach(transcript.segments) { seg in
                        let isQueryHit = !lowerQuery.isEmpty && seg.text.lowercased().contains(lowerQuery)
                        Button {
                            onSeekMilliseconds(seg.startMs)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(seg.timestampLabel)
                                    .font(POTagsTheme.fontMicro)
                                    .monospacedDigit()
                                    .foregroundStyle(isQueryHit ? POTagsTheme.searchHighlightInk : .secondary)
                                    .padding(.horizontal, isQueryHit ? 5 : 0)
                                    .padding(.vertical, isQueryHit ? 1 : 0)
                                    .background(
                                        isQueryHit
                                            ? Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow)
                                            : nil
                                    )
                                Text(seg.text)
                                    .font(POTagsTheme.fontCaption)
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: isQueryHit, fillWhenIdle: false))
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

    private func segmentRow(_ segment: VideoTimelineSegmentPresentation) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: "play.circle.fill")
                    .font(POTagsTheme.iconSmall)
                    .foregroundStyle(.secondary)
                Text(segment.rangeLabel)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .monospacedDigit()
                Spacer()
                if segment.hasAudioActivity {
                    Image(systemName: "waveform")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(.secondary)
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
}
