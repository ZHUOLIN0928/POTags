import SwiftUI
import AppKit
import POTagsCore

/// Apple Photos 风格「确认更多照片」逐张复核弹窗：
/// - 展示不确定灰区候选人脸（人脸区域与整图对照 + 相似度）；
/// - 点「是」归入该人物并即时重算归一化原型权重；点「不是」写入负样本排斥表，防止后续再误吸。
public struct PersonConfirmMoreSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let personId: String

    @ViewState private var isLoading: Bool = true
    @ViewState private var candidates: [FaceReviewCandidate] = []
    @ViewState private var currentIndex: Int = 0
    @ViewState private var confirmedCount: Int = 0
    @ViewState private var rejectedCount: Int = 0
    @ViewState private var isSubmitting: Bool = false
    @ViewState private var previewImage: CGImage?

    private var personName: String {
        store.people.first(where: { $0.personId == personId })?.name ?? "该人物"
    }

    private var currentCandidate: FaceReviewCandidate? {
        guard currentIndex >= 0 && currentIndex < candidates.count else { return nil }
        return candidates[currentIndex]
    }

    public init(store: AppStore, personId: String) {
        self.store = store
        self.personId = personId
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("确认更多照片 · \(personName)")
                        .font(POTagsTheme.fontTitle3)
                    Text("帮你复核相似度处于边界的照片；每次确认或否决都会同步更新人脸特征权重")
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
                Spacer()
                Button("完成") {
                    dismiss()
                }
                .buttonStyle(InlineTextButtonStyle(prominent: true))
            }

            if isLoading {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("正在检索待确认的人脸候选...")
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 300)
            } else if let candidate = currentCandidate {
                candidateCard(candidate)
            } else {
                doneStateView
            }
        }
        .padding(24)
        .frame(width: 540)
        .background(POTagsTheme.canvas(for: colorScheme))
        .task(id: personId) {
            isLoading = true
            candidates = await store.fetchPersonReviewCandidates(personId: personId)
            currentIndex = 0
            isLoading = false
            await loadPreviewForCurrent()
        }
        .onChange(of: currentIndex) { _, _ in
            Task { await loadPreviewForCurrent() }
        }
    }

    private func candidateCard(_ candidate: FaceReviewCandidate) -> some View {
        let pct = Int((candidate.similarity * 100).rounded())
        return VStack(spacing: 16) {
            HStack {
                Text("第 \(currentIndex + 1) / \(candidates.count) 张")
                    .font(POTagsTheme.fontFootnoteMedium)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Text("特征相似度 \(pct)%")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .monospacedDigit()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
            }

            ZStack {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                if let previewImage {
                    Image(decorative: previewImage, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .padding(8)
                } else {
                    Image(systemName: "person.crop.rectangle")
                        .font(POTagsTheme.iconEmpty)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 290)

            HStack {
                Text(candidate.primaryFilename)
                    .font(POTagsTheme.fontFootnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text("这张照片里是「\(personName)」吗？")
                    .font(POTagsTheme.fontBodyStrong)
            }

            HStack(spacing: 12) {
                Button {
                    Task { await handleDecision(confirm: false, candidate: candidate) }
                } label: {
                    Label("不是 (N)", systemImage: "xmark")
                        .font(POTagsTheme.fontBodyMedium)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, fillWhenIdle: true))
                .disabled(isSubmitting)
                .keyboardShortcut("n", modifiers: [])

                Button {
                    advance()
                } label: {
                    Text("跳过")
                        .padding(.horizontal, 12)
                }
                .buttonStyle(InlineTextButtonStyle())
                .disabled(isSubmitting)

                Button {
                    Task { await handleDecision(confirm: true, candidate: candidate) }
                } label: {
                    Label("是「\(personName)」(Y)", systemImage: "checkmark")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(isSubmitting)
                .keyboardShortcut("y", modifiers: [])
            }
        }
    }

    private var doneStateView: some View {
        let subtitle: String = {
            if !store.rpcConnected {
                return "当前未连接本地推理引擎，连接后可检索跨图库待确认人脸。"
            }
            if confirmedCount > 0 || rejectedCount > 0 {
                return "本次已确认 \(confirmedCount) 张、排除 \(rejectedCount) 张，人物特征模型已同步更新。"
            }
            return "当前没有处于边界不确定区间的待复核照片，识别已充分收敛。"
        }()
        return POTagsEmptyStateView(
            symbol: "person.crop.circle.badge.checkmark",
            title: confirmedCount > 0 || rejectedCount > 0 ? "复核完成" : "暂无待确认照片",
            subtitle: subtitle
        )
        .frame(maxWidth: .infinity, minHeight: 260)
    }

    private func handleDecision(confirm: Bool, candidate: FaceReviewCandidate) async {
        isSubmitting = true
        let ok = await store.submitPersonReviewDecision(personId: personId, candidate: candidate, confirm: confirm)
        isSubmitting = false
        guard ok else { return }
        if confirm {
            confirmedCount += 1
        } else {
            rejectedCount += 1
        }
        advance()
    }

    private func advance() {
        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
            currentIndex += 1
        }
    }

    private func loadPreviewForCurrent() async {
        guard let candidate = currentCandidate, let path = candidate.absPath else {
            previewImage = nil
            return
        }
        previewImage = await ThumbnailCache.shared.thumbnail(
            for: path,
            mediaKind: .photo,
            maxPixelSize: 640,
            priority: .visible
        )
    }
}
