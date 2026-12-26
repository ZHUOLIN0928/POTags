import SwiftUI
import POTagsCore

/// 全工作区极速选片舞台（纯黑白灰中性画布 + 顶部进度统计 + 底部极简控制条）。
public struct FastTriageView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let state: TriageSessionState

    public init(store: AppStore, state: TriageSessionState) {
        self.store = store
        self.state = state
    }

    public var body: some View {
        ZStack {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.top, 12)
                    .padding(.leading, store.isSystemFullScreen ? 20 : 84)
                    .padding(.trailing, 20)
                    .padding(.bottom, 10)

                segmentedProgressBar
                    .padding(.horizontal, 20)

                ZStack {
                    if state.hasCompletedReview {
                        TriageCompletionView(
                            keptCount: state.keptCount,
                            rejectedCount: state.rejectedCount,
                            totalCount: state.totalCount,
                            usesRPCTrash: state.usesRPCTrash,
                            canUndo: !state.undoStack.isEmpty,
                            onUndo: { store.triageUndoLast() },
                            onReviewAgain: { store.triageReviewFromStart() },
                            onDone: { store.closeTriage() }
                        )
                    } else if let asset = state.currentAsset {
                        stageContent(for: asset)
                    } else {
                        POTagsEmptyStateView(
                            symbol: "photo.on.rectangle.angled",
                            title: "无可筛选照片",
                            primaryActionTitle: "返回图库",
                            primaryAction: { store.closeTriage() }
                        )
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)

                if !state.hasCompletedReview, let asset = state.currentAsset {
                    bottomControls(for: asset)
                        .padding(.bottom, 20)
                }
            }
        }
        .background(
            TriageKeyMonitor(
                isActive: state.isPresented,
                onPrev: { store.triageStep(-1) },
                onNext: { store.triageStep(1) },
                onKeep: { store.triageKeepAndAdvance() },
                onReject: { store.triageRejectAndAdvance() },
                onRating: { store.triageSetRatingAndAdvance($0) },
                onUndo: { store.triageUndoLast() },
                onClose: { store.closeTriage() }
            )
            .allowsHitTesting(false)
        )
    }

    private var topBar: some View {
        HStack(spacing: 14) {
            Button {
                store.closeTriage()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconSmall)
                    Text("完成")
                        .font(POTagsTheme.fontSubheadlineMedium)
                }
                .padding(.horizontal, 12)
            }
            .buttonStyle(QuietSecondaryButtonStyle())
            .help("退出极速选片 (Esc)")

            Text(state.sourceTitle)
                .font(POTagsTheme.fontSubheadlineSemibold)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                .lineLimit(1)

            Spacer()

            Text("\(min(state.currentIndex + 1, max(1, state.totalCount))) / \(state.totalCount)")
                .font(POTagsTheme.fontBodyMedium)
                .monospacedDigit()
                .numericRollTransition()
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

            Spacer()

            HStack(spacing: 14) {
                statPill(symbol: "checkmark.circle", label: "保留", count: state.keptCount)
                statPill(
                    symbol: state.usesRPCTrash ? "trash" : "xmark.circle",
                    label: "淘汰",
                    count: state.rejectedCount
                )
                statPill(symbol: "circle.dashed", label: "待定", count: state.undecidedCount)
            }
        }
        .frame(height: 38)
    }

    private func statPill(symbol: String, label: String, count: Int) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .font(POTagsTheme.iconMicro)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            Text(label)
                .font(POTagsTheme.fontCaption)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            Text("\(count)")
                .font(POTagsTheme.fontCaptionSemibold)
                .monospacedDigit()
                .numericRollTransition()
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
        }
    }

    private var segmentedProgressBar: some View {
        GeometryReader { geo in
            let total = max(1, state.totalCount)
            let width = geo.size.width
            let keptW = width * CGFloat(state.keptCount) / CGFloat(total)
            let rejW = width * CGFloat(state.rejectedCount) / CGFloat(total)
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                HStack(spacing: 0) {
                    if keptW > 0 {
                        Rectangle()
                            .fill(POTagsTheme.primaryText(for: colorScheme))
                            .frame(width: keptW)
                    }
                    if rejW > 0 {
                        Rectangle()
                            .fill(POTagsTheme.secondaryText(for: colorScheme).opacity(0.45))
                            .frame(width: rejW)
                    }
                }
                .clipShape(Capsule(style: .continuous))
            }
        }
        .frame(height: 3)
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: state.decidedCount)
    }

    private func stageContent(for asset: AssetSummary) -> some View {
        let verdict = state.verdict(for: asset.assetId)
        return ZStack {
            TriageImageStage(
                asset: asset,
                filePath: store.fastPreviewPath(for: asset.assetId),
                maxPixelSize: store.preferences.lightboxQuality.maxPixelSize
            )
            .opacity(verdict == .rejected ? 0.38 : 1.0)
            .animation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion), value: verdict)

            HStack {
                Button {
                    store.triageStep(-1)
                } label: {
                    Image(systemName: "chevron.left")
                        .font(POTagsTheme.iconLarge)
                }
                .buttonStyle(GhostIconButtonStyle(size: 40, filledBackground: true))
                .disabled(state.currentIndex <= 0)
                .help("上一张 (← / K)")

                Spacer()

                Button {
                    store.triageStep(1)
                } label: {
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconLarge)
                }
                .buttonStyle(GhostIconButtonStyle(size: 40, filledBackground: true))
                .disabled(state.currentIndex >= state.totalCount - 1)
                .help("下一张 (→ / J)")
            }
            .padding(.horizontal, 6)

            if verdict != .undecided || asset.rating > 0 {
                VStack {
                    verdictStatusPill(verdict: verdict, rating: asset.rating)
                        .padding(.top, 8)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
        }
    }

    private func verdictStatusPill(verdict: TriageVerdict, rating: Int) -> some View {
        HStack(spacing: 8) {
            if verdict == .kept {
                Label("保留", systemImage: "checkmark.circle.fill")
                    .font(POTagsTheme.fontCaptionSemibold)
            } else if verdict == .rejected {
                Label(state.usesRPCTrash ? "已移入废片" : "已标记淘汰", systemImage: state.usesRPCTrash ? "trash.fill" : "xmark.circle.fill")
                    .font(POTagsTheme.fontCaptionSemibold)
            }
            if rating > 0 {
                Text(String(repeating: "★", count: rating))
                    .font(POTagsTheme.fontCaptionSemibold)
                    .monospacedDigit()
            }
        }
        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .nativeLiquidGlassCapsule(interactive: false, clear: false)
    }

    private func bottomControls(for asset: AssetSummary) -> some View {
        VStack(spacing: 10) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    Button {
                        store.triageUndoLast()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(POTagsTheme.iconRegular)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 40))
                    .disabled(state.undoStack.isEmpty)
                    .help("撤销上一步 (Z)")

                    Button {
                        store.triageRejectAndAdvance()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: state.usesRPCTrash ? "trash" : "xmark")
                                .font(POTagsTheme.iconSmall)
                            Text("淘汰")
                                .font(POTagsTheme.fontSubheadlineMedium)
                        }
                        .padding(.horizontal, 16)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .help("标记淘汰 (X / Backspace)")

                    HStack(spacing: 2) {
                        ForEach(1...5, id: \.self) { star in
                            Button {
                                store.triageSetRatingAndAdvance(star)
                            } label: {
                                Image(systemName: star <= asset.rating ? "star.fill" : "star")
                                    .font(POTagsTheme.iconRegular)
                                    .foregroundStyle(
                                        star <= asset.rating
                                            ? POTagsTheme.primaryText(for: colorScheme)
                                            : POTagsTheme.secondaryText(for: colorScheme).opacity(0.65)
                                    )
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 32))
                            .help("评为 \(star) 星 (\(star))")
                        }
                    }
                    .padding(.horizontal, 8)
                    .frame(height: 40)
                    .nativeLiquidGlassCapsule(interactive: true, clear: false)

                    Button {
                        store.triageKeepAndAdvance()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: asset.isFavorite ? "heart.fill" : "heart")
                                .font(POTagsTheme.iconSmall)
                            Text("保留")
                                .font(POTagsTheme.fontSubheadlineMedium)
                        }
                        .padding(.horizontal, 16)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .help("星标保留 (F / Space)")
                }
            }

            HStack(spacing: 12) {
                keyHint("← / →", "切图")
                keyHint("F / Space", "保留")
                keyHint("1–5", "评分")
                keyHint("X", "淘汰")
                keyHint("Z", "撤销")
                keyHint("Esc", "退出")
            }
        }
    }

    private func keyHint(_ key: String, _ action: String) -> some View {
        HStack(spacing: 4) {
            Text(key)
                .font(POTagsTheme.fontMicro)
                .monospacedDigit()
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme).opacity(0.75))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(POTagsTheme.surface(for: colorScheme))
                )
            Text(action)
                .font(POTagsTheme.fontMicro)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
        }
    }
}
