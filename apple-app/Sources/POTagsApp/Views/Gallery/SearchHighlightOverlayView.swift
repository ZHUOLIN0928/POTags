import SwiftUI
import POTagsCore

/// Apple Photos 风格大图搜索命中黄色高亮标记层：
/// - 严格基于 `scaledToFit` 真实图像显示区域，将归一化 OCR 文本、人脸与 YOLOX 物体坐标精确映射到画面像素；
/// - 随大图缩放/平移同步变换，完全 `.allowsHitTesting(false)` 不阻断原生实况文本拖选与单击沉浸。
struct SearchHighlightOverlayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let imagePixelSize: CGSize
    let match: AssetSearchMatch

    @ViewState private var appeared: Bool = false

    private func fittedImageRect(in containerSize: CGSize) -> CGRect {
        guard imagePixelSize.width > 0, imagePixelSize.height > 0,
              containerSize.width > 0, containerSize.height > 0 else {
            return .zero
        }
        let scale = min(containerSize.width / imagePixelSize.width, containerSize.height / imagePixelSize.height)
        let w = imagePixelSize.width * scale
        let h = imagePixelSize.height * scale
        return CGRect(
            x: (containerSize.width - w) * 0.5,
            y: (containerSize.height - h) * 0.5,
            width: w,
            height: h
        )
    }

    var body: some View {
        GeometryReader { geo in
            let imgRect = fittedImageRect(in: geo.size)
            ZStack(alignment: .topLeading) {
                if imgRect.width > 10 && imgRect.height > 10 {
                    // 1. 命中的 YOLOX 物体检测荧光黄虚线框 + 顶部物体名胶囊（置于底层，避免遮挡内部人脸与文字）
                    ForEach(match.matchedObjects) { object in
                        let r = mappedRect(object.normalizedRect, in: imgRect, padX: 6, padY: 6)
                        let placePillInside = (r.minY - imgRect.minY) < 22
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(POTagsTheme.searchHighlightYellow.opacity(0.10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        POTagsTheme.searchHighlightYellow,
                                        style: StrokeStyle(lineWidth: 2.2, lineCap: .round, dash: [7, 5])
                                    )
                            )
                            .frame(width: r.width, height: r.height)
                            .overlay(alignment: .topLeading) {
                                HStack(spacing: 4) {
                                    Image(systemName: "viewfinder")
                                        .font(POTagsTheme.iconMicro)
                                    Text(object.label)
                                        .font(POTagsTheme.fontMicro)
                                        .lineLimit(1)
                                }
                                .foregroundStyle(POTagsTheme.searchHighlightInk)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow))
                                .fixedSize()
                                .offset(x: 6, y: placePillInside ? 6 : -12)
                            }
                            .scaleEffect(appeared ? 1.0 : 1.04)
                            .opacity(appeared ? 1.0 : 0.0)
                            .position(x: r.midX, y: r.midY)
                    }

                    // 2. 命中的图内文字荧光黄标记框
                    ForEach(match.matchedTextBlocks) { block in
                        let r = mappedRect(block.normalizedRect, in: imgRect, padX: 6, padY: 4)
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(POTagsTheme.searchHighlightYellow.opacity(0.32))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(POTagsTheme.searchHighlightYellow, lineWidth: 2.2)
                            )
                            .frame(width: r.width, height: r.height)
                            .scaleEffect(appeared ? 1.0 : 1.06)
                            .opacity(appeared ? 1.0 : 0.0)
                            .position(x: r.midX, y: r.midY)
                    }

                    // 3. 命中的人脸识别荧光黄框 + 人物名胶囊
                    ForEach(match.matchedFaces) { face in
                        let r = mappedRect(face.normalizedRect, in: imgRect, padX: 10, padY: 12)
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(POTagsTheme.searchHighlightYellow.opacity(0.14))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .strokeBorder(POTagsTheme.searchHighlightYellow, lineWidth: 2.6)
                                )
                                .frame(width: r.width, height: r.height)

                            HStack(spacing: 4) {
                                Image(systemName: "person.fill")
                                    .font(POTagsTheme.iconMicro)
                                Text(face.name)
                                    .font(POTagsTheme.fontMicro)
                                    .lineLimit(1)
                            }
                            .foregroundStyle(POTagsTheme.searchHighlightInk)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3)
                            .background(Capsule(style: .continuous).fill(POTagsTheme.searchHighlightYellow))
                            .offset(y: 14)
                        }
                        .scaleEffect(appeared ? 1.0 : 1.05)
                        .opacity(appeared ? 1.0 : 0.0)
                        .position(x: r.midX, y: r.midY)
                    }
                }
            }
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        }
        .clipped()
        .allowsHitTesting(false)
        .onAppear {
            if reduceMotion {
                appeared = true
            } else {
                appeared = false
                withAnimation(POTagsTheme.springEmerge) {
                    appeared = true
                }
            }
        }
    }

    private func mappedRect(_ norm: FaceNormalizedRect, in imgRect: CGRect, padX: CGFloat, padY: CGFloat) -> CGRect {
        let rawX = imgRect.minX + CGFloat(norm.x) * imgRect.width - padX
        let rawY = imgRect.minY + CGFloat(norm.y) * imgRect.height - padY
        let rawW = CGFloat(norm.width) * imgRect.width + padX * 2
        let rawH = CGFloat(norm.height) * imgRect.height + padY * 2
        let clampedX = max(imgRect.minX, rawX)
        let clampedY = max(imgRect.minY, rawY)
        let clampedW = max(24, min(imgRect.maxX - clampedX, rawW))
        let clampedH = max(20, min(imgRect.maxY - clampedY, rawH))
        return CGRect(x: clampedX, y: clampedY, width: clampedW, height: clampedH)
    }
}

/// 大图底部搜索命中高亮提示与一键显隐胶囊
struct SearchHighlightStatusPill: View {
    let match: AssetSearchMatch
    let isVisible: Bool
    let onToggle: () -> Void

    private var summaryText: String {
        var parts: [String] = []
        if !match.matchedTextBlocks.isEmpty {
            parts.append("文字 ×\(match.matchedTextBlocks.count)")
        } else if match.matchedBadges.contains(.ocrText) {
            parts.append("文字")
        }
        if !match.matchedFaces.isEmpty {
            let names = match.matchedFaces.map(\.name).joined(separator: "、")
            parts.append("人物「\(names)」")
        } else if match.matchedBadges.contains(.person) {
            parts.append("人物")
        }
        if !match.matchedObjects.isEmpty {
            var seen: Set<String> = []
            let labels = match.matchedObjects.compactMap { obj -> String? in
                let key = obj.label.lowercased()
                guard seen.insert(key).inserted else { return nil }
                return obj.label
            }
            parts.append("物体「\(labels.prefix(3).joined(separator: "、"))」")
        } else if match.matchedBadges.contains(.object) {
            parts.append("物体")
        }
        if match.matchedBadges.contains(.semantic) { parts.append("语义「\(match.query)」") }
        if match.matchedBadges.contains(.livePhoto) { parts.append("实况") }
        if match.matchedBadges.contains(.video) { parts.append("视频") }
        if match.matchedBadges.contains(.raw) { parts.append("RAW") }
        if match.matchedBadges.contains(.ai) { parts.append("AI 标识") }
        if match.matchedBadges.contains(.favorite) { parts.append("收藏") }
        if parts.isEmpty { parts.append("匹配「\(match.query)」") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        Button(action: onToggle) {
            HStack(spacing: 6) {
                Image(systemName: isVisible ? "sparkle.magnifyingglass" : "eye.slash")
                    .font(POTagsTheme.iconSmall)
                Text(summaryText)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .lineLimit(1)
            }
            .foregroundStyle(isVisible ? POTagsTheme.searchHighlightInk : Color.primary)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .background {
                if isVisible {
                    Capsule(style: .continuous)
                        .fill(POTagsTheme.searchHighlightYellow)
                }
            }
            .nativeLiquidGlassCapsule(interactive: true, clear: isVisible)
        }
        .buttonStyle(QuietSegmentButtonStyle(isSelected: isVisible))
        .help(isVisible ? "点击隐藏搜索高亮标记" : "点击恢复搜索高亮标记")
    }
}
