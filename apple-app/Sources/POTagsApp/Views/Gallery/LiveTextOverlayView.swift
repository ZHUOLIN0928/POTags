import SwiftUI
import AppKit
import VisionKit
import POTagsCore

/// macOS 原生 `VisionKit.ImageAnalysisOverlayView` 实况文本交互层（100% 复用苹果官方划选/翻译/数据检测引擎）：
/// - 隐藏系统极小的默认角标，由外层左下角 44×44pt 液态玻璃大图标双向控制 `selectableItemsHighlighted`；
/// - 彻底关闭 `mouseDownCanMoveWindow` 与图片拖拽，拖选文字期间锁定照片平移与单击沉浸。
struct NativeVisionKitLiveTextView: NSViewRepresentable {
    let cgImage: CGImage
    let analysis: ImageAnalysis
    @Binding var isTextHighlighted: Bool
    let onLockPhotoChanged: (Bool) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isTextHighlighted: $isTextHighlighted, onLockPhotoChanged: onLockPhotoChanged)
    }

    func makeNSView(context: Context) -> LiveTextHostNSView {
        let host = LiveTextHostNSView()
        host.overlayView.delegate = context.coordinator
        host.configure(cgImage: cgImage, analysis: analysis, isHighlighted: isTextHighlighted)
        return host
    }

    func updateNSView(_ nsView: LiveTextHostNSView, context: Context) {
        context.coordinator.isTextHighlighted = $isTextHighlighted
        context.coordinator.onLockPhotoChanged = onLockPhotoChanged
        nsView.overlayView.delegate = context.coordinator
        nsView.configure(cgImage: cgImage, analysis: analysis, isHighlighted: isTextHighlighted)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: LiveTextHostNSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 300))
    }

    final class Coordinator: NSObject, ImageAnalysisOverlayViewDelegate {
        var isTextHighlighted: Binding<Bool>
        var onLockPhotoChanged: (Bool) -> Void
        private var lastLocked: Bool = false

        init(isTextHighlighted: Binding<Bool>, onLockPhotoChanged: @escaping (Bool) -> Void) {
            self.isTextHighlighted = isTextHighlighted
            self.onLockPhotoChanged = onLockPhotoChanged
        }

        func textSelectionDidChange(_ overlayView: ImageAnalysisOverlayView) {
            if isTextHighlighted.wrappedValue != overlayView.selectableItemsHighlighted {
                isTextHighlighted.wrappedValue = overlayView.selectableItemsHighlighted
            }
            updateLock(for: overlayView)
        }

        func overlayView(_ overlayView: ImageAnalysisOverlayView, updatedMenuFor menu: NSMenu, for event: NSEvent, at point: CGPoint) -> NSMenu {
            menu
        }

        private func updateLock(for overlayView: ImageAnalysisOverlayView) {
            let locked = overlayView.hasActiveTextSelection || overlayView.selectableItemsHighlighted
            guard locked != lastLocked else { return }
            lastLocked = locked
            onLockPhotoChanged(locked)
        }
    }

    final class NonDraggableImageView: NSImageView {
        override var mouseDownCanMoveWindow: Bool { false }
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }
    }

    final class LiveTextHostNSView: NSView {
        private let imageView = NonDraggableImageView()
        let overlayView = ImageAnalysisOverlayView()
        private var currentImageID: ObjectIdentifier?

        override var mouseDownCanMoveWindow: Bool { false }
        override var intrinsicContentSize: NSSize {
            NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.clear.cgColor
            setContentCompressionResistancePriority(.init(1), for: .horizontal)
            setContentCompressionResistancePriority(.init(1), for: .vertical)
            setContentHuggingPriority(.init(1), for: .horizontal)
            setContentHuggingPriority(.init(1), for: .vertical)

            imageView.isEditable = false
            imageView.imageScaling = .scaleProportionallyUpOrDown
            imageView.imageAlignment = .alignCenter
            imageView.animates = false
            imageView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            imageView.setContentCompressionResistancePriority(.init(1), for: .vertical)
            imageView.setContentHuggingPriority(.init(1), for: .horizontal)
            imageView.setContentHuggingPriority(.init(1), for: .vertical)
            imageView.autoresizingMask = [.width, .height]
            imageView.frame = bounds
            addSubview(imageView)

            overlayView.trackingImageView = imageView
            overlayView.preferredInteractionTypes = [.textSelection, .dataDetectors]
            overlayView.isSupplementaryInterfaceHidden = true
            overlayView.setContentCompressionResistancePriority(.init(1), for: .horizontal)
            overlayView.setContentCompressionResistancePriority(.init(1), for: .vertical)
            overlayView.autoresizingMask = [.width, .height]
            overlayView.frame = bounds
            addSubview(overlayView)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func configure(cgImage: CGImage, analysis: ImageAnalysis, isHighlighted: Bool) {
            let imgID = ObjectIdentifier(cgImage)
            if currentImageID != imgID {
                currentImageID = imgID
                imageView.image = NSImage(
                    cgImage: cgImage,
                    size: NSSize(width: cgImage.width, height: cgImage.height)
                )
            }
            if overlayView.analysis !== analysis {
                overlayView.analysis = analysis
            }
            overlayView.preferredInteractionTypes = [.textSelection, .dataDetectors]
            overlayView.isSupplementaryInterfaceHidden = true
            if overlayView.selectableItemsHighlighted != isHighlighted {
                overlayView.selectableItemsHighlighted = isHighlighted
            }
        }

        override func layout() {
            super.layout()
            imageView.frame = bounds
            overlayView.frame = bounds
        }
    }
}
