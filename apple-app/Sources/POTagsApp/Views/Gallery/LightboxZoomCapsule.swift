import SwiftUI
import POTagsCore

/// 大图底部交互式缩放液态玻璃胶囊：
/// - Apple Watch 计时器刻度波浪尺（中心最高、两侧渐矮渐隐，1:1 拖拽对数缩放 + 1×/2×/4×/8× 磁吸触感）
/// - 左右 `-` / `+` 按钮触发可打断弹簧缩放动画，实时倍率读数与一键还原。
struct LightboxZoomCapsule: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let zoomScale: CGFloat
    let minScale: CGFloat = 1.0
    let maxScale: CGFloat = 8.0
    let onSetScale: (CGFloat) -> Void
    let onZoomOut: () -> Void
    let onZoomIn: () -> Void
    let onReset: () -> Void

    /// 对数映射让 1×–4× 常用区间拥有更细腻的手感，且 1×/2×/4×/8× 均匀落于 0、1/3、2/3、1
    private var normalizedValue: Double {
        let clamped = max(Double(minScale), min(Double(maxScale), Double(zoomScale)))
        return log2(clamped) / log2(Double(maxScale))
    }

    private func scale(fromNormalized t: Double) -> CGFloat {
        let clamped = max(0.0, min(1.0, t))
        return CGFloat(pow(Double(maxScale), clamped))
    }

    private func formattedZoomLabel(_ scale: CGFloat) -> String {
        let rounded = (Double(scale) * 10.0).rounded() / 10.0
        return String(format: "%.1f×", max(1.0, rounded))
    }

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onZoomOut) {
                Image(systemName: "minus.magnifyingglass")
                    .font(POTagsTheme.iconSmall)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .disabled(zoomScale <= minScale + 0.02)
            .help("缩小 (⌘-)")

            LightboxWaveZoomRuler(
                value: normalizedValue,
                onChange: { next in
                    let s = scale(fromNormalized: next)
                    onSetScale(s < 1.04 ? 1.0 : s)
                }
            )
            .frame(width: 148)

            Button(action: onReset) {
                HStack(spacing: 4) {
                    Text(formattedZoomLabel(zoomScale))
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .numericRollTransition()
                        .animation(
                            POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion),
                            value: Int((zoomScale * 10).rounded())
                        )
                    if zoomScale > 1.05 {
                        Text("还原")
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(.secondary)
                            .transition(.opacity)
                    }
                }
                .padding(.horizontal, 7)
                .frame(minWidth: zoomScale > 1.05 ? 74 : 46)
                .frame(height: 26)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12, fillWhenIdle: false))
            .disabled(zoomScale <= 1.02)
            .help("点击还原 1.0× (⌘0)")

            Button(action: onZoomIn) {
                Image(systemName: "plus.magnifyingglass")
                    .font(POTagsTheme.iconSmall)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .disabled(zoomScale >= maxScale - 0.05)
            .help("放大 (⌘+)")
        }
        .padding(.horizontal, 10)
        .frame(height: 42)
        .nativeLiquidGlassCapsule(interactive: true, clear: false)
        .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: zoomScale > 1.05)
    }
}

/// 大图右下角实况文本高亮切换液态玻璃圆形按钮
struct LightboxLiveTextFloatingButton: View {
    let isHighlighted: Bool
    let isOCRSearchHit: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                Button(action: onToggle) {
                    Image(systemName: "text.viewfinder")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(
                            isOCRSearchHit
                                ? POTagsTheme.searchHighlightInk
                                : (isHighlighted ? Color.accentColor : Color.primary)
                        )
                        .frame(width: 38, height: 38)
                        .background {
                            if isOCRSearchHit {
                                Circle().fill(POTagsTheme.searchHighlightYellow)
                            }
                        }
                }
                .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 38))
                .help(isHighlighted ? "取消高亮图中文字" : "实况文本 · 高亮并选取图中文字")
                .padding(.trailing, 20)
                .padding(.bottom, 18)
            }
        }
    }
}
