import SwiftUI
import AppKit
import POTagsCore

/// 沉浸式人物复核面板：全幅模糊专辑封面光晕背景 + 人脸位置圆圈高亮标注 + 顶栏固定可关闭 + 底部双按钮确认
public struct PersonConfirmMoreSheetView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let personId: String

    @ViewState private var isLoading: Bool = true
    @ViewState private var loadError: String?
    @ViewState private var candidates: [FaceReviewCandidate] = []
    @ViewState private var currentIndex: Int = 0
    @ViewState private var confirmedCount: Int = 0
    @ViewState private var rejectedCount: Int = 0
    @ViewState private var isSubmitting: Bool = false
    @ViewState private var previewImage: CGImage?
    @ViewState private var backdropImage: CGImage?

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
        VStack(spacing: 0) {
            topBar
                .padding(.horizontal, 20)
                .padding(.top, 16)
                .padding(.bottom, 10)

            if isLoading {
                ProgressView()
                    .controlSize(.regular)
                    .tint(.white)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let candidate = currentCandidate {
                immersiveStage(candidate)
            } else {
                doneStateView
            }
        }
        .frame(width: 560, height: 620)
        .background {
            ambientBackdrop
        }
        .clipped()
        .preferredColorScheme(.dark)
        .task(id: personId) {
            isLoading = true
            loadError = nil
            previewImage = nil
            backdropImage = nil
            let result = await store.fetchPersonReviewCandidates(personId: personId)
            guard !Task.isCancelled else { return }
            candidates = result.candidates
            loadError = result.errorMessage
            currentIndex = 0
            isLoading = false
        }
        .task(id: currentCandidate?.assetId ?? "") {
            guard !isLoading else { return }
            await loadPreviewForCurrent()
        }
    }

    /// 严格置于 `.background` 中并被裁切，绝不反向撑爆弹窗尺寸把顶栏关窗按钮挤出视野
    private var ambientBackdrop: some View {
        ZStack {
            Color(hex: 0x121216)
            if let backdropImage {
                Image(decorative: backdropImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 640, height: 700)
                    .blur(radius: 28)
                    .saturation(1.45)
                    .brightness(-0.08)
                    .opacity(0.78)
                    .drawingGroup()
                    .clipped()
            }
            LinearGradient(
                colors: [
                    Color.black.opacity(0.32),
                    Color.black.opacity(0.12),
                    Color.black.opacity(0.56)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
        }
        .ignoresSafeArea()
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(personName)
                    .font(POTagsTheme.fontTitle3)
                    .foregroundStyle(.white)
                    .lineLimit(1)
                if !isLoading && currentCandidate != nil {
                    Text("\(currentIndex + 1) / \(candidates.count)")
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .foregroundStyle(.white.opacity(0.72))
                }
            }
            Spacer()
            if !isLoading && currentCandidate != nil {
                Button("跳过") {
                    advance()
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(isSubmitting)
            }
            Button("完成") {
                dismiss()
            }
            .buttonStyle(QuietSecondaryButtonStyle())
            .keyboardShortcut(.cancelAction)
        }
    }

    private func immersiveStage(_ candidate: FaceReviewCandidate) -> some View {
        VStack(spacing: 16) {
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
                                    .strokeBorder(.white.opacity(0.18), lineWidth: 1)
                            )
                            .shadow(color: .black.opacity(0.38), radius: 22, y: 10)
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
            .padding(.horizontal, 22)

            VStack(spacing: 12) {
                Text("圈出的是「\(personName)」吗？")
                    .font(POTagsTheme.fontBodyStrong)
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 3, y: 1)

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
            .padding(.horizontal, 22)
            .padding(.bottom, 20)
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
            if let loadError { return loadError }
            if !store.rpcConnected { return "本地引擎未连接" }
            if confirmedCount > 0 || rejectedCount > 0 {
                return "已确认 \(confirmedCount) 张 · 排除 \(rejectedCount) 张"
            }
            return ""
        }()
        let title: String = {
            if loadError != nil { return "加载待确认照片失败" }
            return confirmedCount > 0 || rejectedCount > 0 ? "复核完成" : "暂无待确认照片"
        }()
        return POTagsEmptyStateView(
            symbol: loadError != nil ? "exclamationmark.triangle" : "person.crop.circle.badge.checkmark",
            title: title,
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
            backdropImage = nil
            return
        }
        let targetId = candidate.assetId
        async let mainImg = ThumbnailCache.shared.thumbnail(
            for: path,
            mediaKind: .photo,
            maxPixelSize: 960,
            priority: .visible
        )
        async let tinyImg = ThumbnailCache.shared.thumbnail(
            for: path,
            mediaKind: .photo,
            maxPixelSize: 96,
            priority: .visible
        )
        let (stage, bg) = await (mainImg, tinyImg)
        guard !Task.isCancelled, currentCandidate?.assetId == targetId else { return }
        previewImage = stage
        backdropImage = bg ?? stage
    }
}
