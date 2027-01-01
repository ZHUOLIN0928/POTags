import SwiftUI
import AppKit

/// Apple Watch timer-dial / audio-waveform vertical tick ruler for 1.0×–8.0× logarithmic zoom scrubbing.
/// Ticks peak in height & opacity at center and taper smoothly toward both edges under a crisp center indicator.
struct LightboxWaveZoomRuler: View {
    @Environment(\.colorScheme) private var colorScheme
    let value: Double
    let onChange: (Double) -> Void

    @ViewState private var isDragging: Bool = false
    @ViewState private var dragStartValue: Double = 0
    @ViewState private var lastDetentIndex: Int? = nil

    private let totalTicks: Int = 36
    private let tickSpacing: CGFloat = 6.5
    private let detents: [Double] = [0.0, 1.0 / 3.0, 2.0 / 3.0, 1.0] // 1×, 2×, 4×, 8×

    private var totalTrackWidth: CGFloat {
        CGFloat(totalTicks) * tickSpacing
    }

    var body: some View {
        let clampedValue = max(0.0, min(1.0, value))
        let isNearDetent = detents.contains { abs($0 - clampedValue) < 0.012 }

        Canvas { context, size in
            let centerX = size.width * 0.5
            let midY = size.height * 0.5
            let halfSpan = max(1, size.width * 0.5)
            let baseTint: Color = colorScheme == .dark ? .white : .black

            for i in 0...totalTicks {
                let tickNorm = Double(i) / Double(totalTicks)
                let x = centerX + CGFloat(tickNorm - clampedValue) * totalTrackWidth
                if x < -4 || x > size.width + 4 { continue }

                let dist = min(1.0, abs(x - centerX) / halfSpan)
                // Raised cosine bell-curve envelope: tallest in center, tapering smoothly to both edges
                let envelope = 0.5 * (1.0 + cos(dist * .pi))
                let heightCurve = pow(envelope, 0.72)

                let isMajor = (i % 12 == 0)
                let isMid = (i % 6 == 0)
                let maxH: CGFloat = isMajor ? 20.0 : (isMid ? 15.5 : 12.0)
                let minH: CGFloat = isMajor ? 4.5 : (isMid ? 3.5 : 2.8)
                let tickW: CGFloat = isMajor ? 2.0 : (isMid ? 1.55 : 1.3)
                let tickH = minH + (maxH - minH) * heightCurve

                let centerFocusBoost = dist < 0.14 ? 0.18 * (1.0 - dist / 0.14) : 0.0
                let baseAlpha = (isMajor ? 0.86 : (isMid ? 0.66 : 0.48)) + centerFocusBoost
                let alpha = min(1.0, baseAlpha * (0.10 + 0.90 * envelope))

                let rect = CGRect(x: x - tickW * 0.5, y: midY - tickH * 0.5, width: tickW, height: tickH)
                let pill = Path(roundedRect: rect, cornerRadius: tickW * 0.5)
                context.fill(pill, with: .color(baseTint.opacity(alpha)))
            }

            // Crisp fixed center indicator needle
            let needleW: CGFloat = isDragging ? 2.5 : 2.1
            let needleH: CGFloat = isDragging ? 24.0 : 22.0
            let needleRect = CGRect(x: centerX - needleW * 0.5, y: midY - needleH * 0.5, width: needleW, height: needleH)
            let needleColor: Color = (isDragging || isNearDetent) ? Color.accentColor : baseTint.opacity(0.95)
            context.fill(Path(roundedRect: needleRect, cornerRadius: needleW * 0.5), with: .color(needleColor))
        }
        .frame(height: 28)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 1)
                .onChanged { drag in
                    if !isDragging {
                        isDragging = true
                        dragStartValue = clampedValue
                        lastDetentIndex = matchingDetentIndex(for: clampedValue)
                    }
                    // Direct 1:1 physical ruler manipulation: pulling right ticks left brings higher zoom under the center needle
                    let delta = -Double(drag.translation.width / totalTrackWidth)
                    let raw = max(0.0, min(1.0, dragStartValue + delta))
                    let snapped = applyDetentSnap(raw)
                    onChange(snapped)
                }
                .onEnded { _ in
                    isDragging = false
                    lastDetentIndex = nil
                }
        )
        .accessibilityLabel("缩放波形刻度尺")
    }

    private func matchingDetentIndex(for normalized: Double) -> Int? {
        for (idx, detent) in detents.enumerated() where abs(normalized - detent) < 0.014 {
            return idx
        }
        return nil
    }

    private func applyDetentSnap(_ raw: Double) -> Double {
        let snapRadius = 0.016
        for (idx, detent) in detents.enumerated() where abs(raw - detent) <= snapRadius {
            if lastDetentIndex != idx {
                lastDetentIndex = idx
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            }
            return detent
        }
        lastDetentIndex = nil
        return raw
    }
}
