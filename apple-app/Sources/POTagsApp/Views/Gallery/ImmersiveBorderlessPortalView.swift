import SwiftUI
import AppKit
import MetalKit
import CoreGraphics

/// Native macOS Metal implementation of the continuous C-infinity immersive optical portal
/// (`spatial-engine.mjs` lines 58-174). Still photos ONLY — never wrap video/LivePhoto players.
/// Falls back cleanly to a SwiftUI blurred backdrop when Metal compilation is unavailable.
struct ImmersiveBorderlessPortalView: View {
    let assetId: String
    let cgImage: CGImage
    let insetScale: CGFloat
    let animateEntrance: Bool

    init(
        assetId: String = "",
        cgImage: CGImage,
        insetScale: CGFloat = 0.88,
        animateEntrance: Bool = true
    ) {
        self.assetId = assetId
        self.cgImage = cgImage
        self.insetScale = insetScale
        self.animateEntrance = animateEntrance
    }

    var body: some View {
        if ImmersivePortalMetalPipeline.isAvailable {
            ZStack {
                if !animateEntrance {
                    Image(decorative: cgImage, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .scaleEffect(insetScale)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                ImmersivePortalMetalView(
                    assetId: assetId,
                    cgImage: cgImage,
                    insetScale: insetScale,
                    animateEntrance: animateEntrance
                )
            }
            .allowsHitTesting(false)
        } else {
            ImmersivePortalFallbackView(cgImage: cgImage, insetScale: insetScale)
                .allowsHitTesting(false)
        }
    }
}

private struct ImmersivePortalFallbackView: View {
    let cgImage: CGImage
    let insetScale: CGFloat

    var body: some View {
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)
            ZStack {
                Color(hex: 0x0C0C0E)
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .frame(width: w * 1.15, height: h * 1.15)
                    .blur(radius: 52)
                    .saturation(1.12)
                    .brightness(-0.18)
                    .clipped()
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .scaledToFit()
                    .frame(width: w * insetScale, height: h * insetScale)
                    .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            }
            .frame(width: w, height: h)
            .clipped()
        }
    }
}

private struct ImmersivePortalMetalView: NSViewRepresentable {
    let assetId: String
    let cgImage: CGImage
    let insetScale: CGFloat
    let animateEntrance: Bool

    func makeCoordinator() -> ImmersivePortalMetalCoordinator {
        ImmersivePortalMetalCoordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: ImmersivePortalMetalPipeline.resources()?.device)
        view.colorPixelFormat = .bgra8Unorm_srgb
        view.colorspace = ImmersivePortalMetalPipeline.targetColorSpace
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0.0036, green: 0.0036, blue: 0.0044, alpha: 0.0)
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
        view.layer?.isOpaque = false
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.delegate = context.coordinator

        context.coordinator.attach(view: view)
        context.coordinator.insetScale = Float(insetScale)
        context.coordinator.animateInitialEntrance = animateEntrance
        context.coordinator.setImage(cgImage, assetId: assetId)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.insetScale = Float(insetScale)
        context.coordinator.animateInitialEntrance = animateEntrance
        context.coordinator.setImage(cgImage, assetId: assetId)
    }

    static func dismantleNSView(_ nsView: MTKView, coordinator: ImmersivePortalMetalCoordinator) {
        nsView.delegate = nil
        coordinator.detach()
    }
}
