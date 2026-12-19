import SwiftUI
import POTagsCore

/// 大图底部交互式缩放控制液态玻璃胶囊（支持 1×–8× 连续精调、对数手感滑轨、± 步进与一键还原）
struct LightboxZoomCapsule: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let zoomScale: CGFloat
    let minScale: CGFloat = 1.0
    let maxScale: CGFloat = 8.0
    let onSetScale: (CGFloat) -> Void
    let onZoomOut: () -> Void
    let onZoomIn: () -> Void
    let onReset: () -> Void

    @ViewState private var isExpanded: Bool = false
    @ViewState private var collapseTask: Task<Void, Never>?

    /// 对数映射让 1×–3× 常用区间拥有更细腻的手感，同时平滑延伸至 8×
    private var normalizedSliderValue: Double {
        let clamped = max(Double(minScale), min(Double(maxScale), Double(zoomScale)))
        return log2(clamped) / log2(Double(maxScale))
    }

    private func scale(fromNormalized t: Double) -> CGFloat {
        let clamped = max(0.0, min(1.0, t))
        return CGFloat(pow(Double(maxScale), clamped))
    }

    private func formattedZoomLabel(_ scale: CGFloat) -> String {
        let rounded = (Double(scale) * 100.0).rounded() / 100.0
        if abs(rounded - rounded.rounded()) < 0.005 {
            return String(format: "%.0f×", rounded)
        } else if abs(rounded * 10.0 - (rounded * 10.0).rounded()) < 0.05 {
            return String(format: "%.1f×", rounded)
        } else {
            return String(format: "%.2f×", rounded)
        }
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

            ZStack {
                if isExpanded {
                    ZoomCapsuleTrackSlider(
                        value: normalizedSliderValue,
                        onChange: { next in
                            let s = scale(fromNormalized: next)
                            onSetScale(s < 1.06 ? 1.0 : s)
                        }
                    )
                    .frame(width: 112)
                    .transition(.opacity.combined(with: .scale(scale: 0.94, anchor: .center)))
                }
            }
            .frame(width: isExpanded ? 112 : 0)
            .clipped()

            Button(action: onReset) {
                HStack(spacing: 4) {
                    Text(formattedZoomLabel(zoomScale))
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .numericRollTransition()
                        .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: Int((zoomScale * 100).rounded()))
                    if zoomScale > 1.05 {
                        Text("还原")
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 6)
                .frame(minWidth: 56)
                .frame(height: 26)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12, fillWhenIdle: false))
            .help("点击还原 1× (⌘0)")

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
        .frame(height: 40)
        .nativeLiquidGlassCapsule(interactive: true, clear: false)
        // Symmetrical hover hit pad prevents cursor overshoot from collapsing the slider mid-drag.
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .contentShape(Rectangle())
        .onHover { hovering in
            collapseTask?.cancel()
            if hovering {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    isExpanded = true
                }
            } else {
                collapseTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(160))
                    guard !Task.isCancelled else { return }
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        isExpanded = false
                    }
                }
            }
        }
        .onDisappear {
            collapseTask?.cancel()
            collapseTask = nil
        }
    }
}

private struct ZoomCapsuleTrackSlider: View {
    let value: Double
    let onChange: (Double) -> Void
    @ViewState private var isDragging: Bool = false

    var body: some View {
        let ratio = max(0.0, min(1.0, value))
        let h: CGFloat = isDragging ? 8 : 6

        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.18))
                    .frame(height: h)

                Capsule(style: .continuous)
                    .fill(Color.primary.opacity(0.86))
                    .frame(width: max(h, geo.size.width * ratio), height: h)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { drag in
                        isDragging = true
                        let pct = max(0.0, min(1.0, drag.location.x / max(1, geo.size.width)))
                        onChange(pct)
                    }
                    .onEnded { drag in
                        let pct = max(0.0, min(1.0, drag.location.x / max(1, geo.size.width)))
                        onChange(pct)
                        isDragging = false
                    }
            )
            .animation(POTagsTheme.springHover, value: isDragging)
        }
        .frame(height: 24)
    }
}
