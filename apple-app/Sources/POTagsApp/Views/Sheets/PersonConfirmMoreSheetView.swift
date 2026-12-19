import SwiftUI
import AppKit
import POTagsCore

/// 沉浸式人物复核面板：全幅专辑封面质感背景 + 人脸位置圆圈高亮标注 + 底部极简确认操作
public struct PersonConfirmMoreSheetView: View {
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
        ZStack {
            ambientBackdrop

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 22)
                    .padding(.top, 18)
                    .padding(.bottom, 12)

                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView()
                            .controlSize(.regular)
                            .tint(.white)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let candidate = currentCandidate {
                    immersiveStage(candidate)
                } else {
                    doneStateView
                }
            }
        }
        .frame(width: 560, height: 640)
        .preferredColorScheme(.dark)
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

    private var ambientBackdrop: some View {
        ZStack {
            Color(hex: 0x0B0B0D)
            if let previewImage {
                Image(decorative: previewImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 52)
                    .saturation(1.25)
                    .opacity(0.42)
                    .clipped()
            }
            LinearGradient(
                colors: [
                    Color.black.opacity(0.32),
                    Color.black.opacity(0.18),
                    Color.black.opacity(0.76)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(personName)
                    .font(POTagsTheme.fontTitle3)
                    .foregroundStyle(.white)
                if !isLoading && currentCandidate != nil {
                    Text("\(currentIndex + 1) / \(candidates.count)")
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.68))
                }
            }
            Spacer()
            Button("完成") {
                dismiss()
            }
            .buttonStyle(QuietSecondaryButtonStyle())
        }
    }

    private func immersiveStage(_ candidate: FaceReviewCandidate) -> some View {
        VStack(spacing: 18) {
            GeometryReader { geo in
                ZStack {
                    if let previewImage {
                        let imageSize = CGSize(width: previewImage.width, height: previewImage.height)
                        let fittedRect = Self.aspectFitRect(imageSize: imageSize, in: geo.size)
                        Image(decorative: previewImage, scale: 1.0)
                            .resizable()
                            .scaledToFit()
                            .frame(width: fittedRect.width, height: fittedRect.height)
                            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 18, style: .continuous)
                                    .strokeBorder(.white.opacity(0.14), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.42), radius: 24, y: 12)
                            .position(x: fittedRect.midX, y: fittedRect.midY)

                        if let bbox = candidate.bbox {
                            faceCircleOverlay(bbox: bbox, in: fittedRect)
                        }
                    } else {
                        Image(systemName: "person.crop.rectangle")
                            .font(POTagsTheme.iconEmpty)
                            .foregroundStyle(.white.opacity(0.45))
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(.horizontal, 24)

            VStack(spacing: 14) {
                Text("圈出的是「\(personName)」吗？")
                    .font(POTagsTheme.fontTitle3)
                    .foregroundStyle(.white)

                HStack(spacing: 12) {
                    Button {
                        Task { await handleDecision(confirm: false, candidate: candidate) }
                    } label: {
                        Label("不是", systemImage: "xmark")
                            .font(POTagsTheme.fontBodyMedium)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(SubtleCardButtonStyle(cornerRadius: 14, fillWhenIdle: true))
                    .disabled(isSubmitting)
                    .keyboardShortcut("n", modifiers: [])

                    Button {
                        advance()
                    } label: {
                        Text("跳过")
                            .font(POTagsTheme.fontBodyMedium)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(InlineTextButtonStyle())
                    .disabled(isSubmitting)

                    Button {
                        Task { await handleDecision(confirm: true, candidate: candidate) }
                    } label: {
                        Label("是", systemImage: "checkmark")
                            .font(POTagsTheme.fontBodyStrong)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(isSubmitting)
                    .keyboardShortcut("y", modifiers: [])
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 24)
        }
    }

    @ViewBuilder
    private func faceCircleOverlay(bbox: FaceReviewCandidateBBox, in imageRect: CGRect) -> some View {
        if let bx = bbox.x, let by = bbox.y, let bw = bbox.width, let bh = bbox.height, bw > 0, bh > 0 {
            let clampedW: CGFloat = CGFloat(max(0.02, min(1.0, bw)))
            let clampedH: CGFloat = CGFloat(max(0.02, min(1.0, bh)))
            let faceW: CGFloat = clampedW * imageRect.width
            let faceH: CGFloat = clampedH * imageRect.height
            let minSide: CGFloat = min(imageRect.width, imageRect.height)
            let diameter: CGFloat = min(max(faceW, faceH) * 1.32, minSide * 0.92)
            let normCenterX: CGFloat = CGFloat(bx) + CGFloat(bw) * 0.5
            let normCenterY: CGFloat = CGFloat(by) + CGFloat(bh) * 0.5
            let centerX: CGFloat = imageRect.minX + normCenterX * imageRect.width
            let centerY: CGFloat = imageRect.minY + normCenterY * imageRect.height

            Circle()
                .strokeBorder(Color.white, lineWidth: 2.5)
                .background(Circle().fill(Color.white.opacity(0.06)))
                .shadow(color: .black.opacity(0.75), radius: 6)
                .frame(width: diameter, height: diameter)
                .position(x: centerX, y: centerY)
                .allowsHitTesting(false)
        }
    }

    private static func aspectFitRect(imageSize: CGSize, in bounds: CGSize) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0, bounds.width > 0, bounds.height > 0 else {
            return CGRect(origin: .zero, size: bounds)
        }
        let scale = min(bounds.width / imageSize.width, bounds.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: (bounds.width - w) * 0.5, y: (bounds.height - h) * 0.5, width: w, height: h)
    }

    private var doneStateView: some View {
        let subtitle: String = {
            if !store.rpcConnected { return "本地引擎未连接" }
            if confirmedCount > 0 || rejectedCount > 0 {
                return "已确认 \(confirmedCount) 张 · 排除 \(rejectedCount) 张"
            }
            return ""
        }()
        return POTagsEmptyStateView(
            symbol: "person.crop.circle.badge.checkmark",
            title: confirmedCount > 0 || rejectedCount > 0 ? "复核完成" : "暂无待确认照片",
            subtitle: subtitle
        )
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleDecision(confirm: Bool, candidate: FaceReviewCandidate) async {
        isSubmitting = true
        let ok = await store.submitPersonReviewDecision(personId: personId, candidate: candidate, confirm: confirm)
        isSubmitting = false
        guard ok else { return }
        if confirm { confirmedCount += 1 } else { rejectedCount += 1 }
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
            maxPixelSize: 960,
            priority: .visible
        )
    }
}
