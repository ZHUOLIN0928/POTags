import SwiftUI
import AppKit
import Metal
import MetalKit
import CoreGraphics

/// Native macOS Metal implementation of the continuous C-infinity immersive optical portal
/// (`spatial-engine.mjs` lines 58-174). Still photos ONLY — never wrap video/LivePhoto players.
/// Falls back cleanly to a CoreImage/SwiftUI blurred backdrop when Metal compilation is unavailable.
struct ImmersiveBorderlessPortalView: View {
    let cgImage: CGImage
    let insetScale: CGFloat

    init(cgImage: CGImage, insetScale: CGFloat = 0.88) {
        self.cgImage = cgImage
        self.insetScale = insetScale
    }

    var body: some View {
        if ImmersivePortalMetalPipeline.isAvailable {
            ImmersivePortalMetalView(cgImage: cgImage, insetScale: insetScale)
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

@MainActor
private enum ImmersivePortalMetalPipeline {
    struct SharedResources {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue
        let pipelineState: MTLRenderPipelineState
        let samplerState: MTLSamplerState
    }

    private static var didAttemptInit = false
    private static var cached: SharedResources?

    static var isAvailable: Bool {
        resources() != nil
    }

    static func resources() -> SharedResources? {
        if didAttemptInit { return cached }
        didAttemptInit = true

        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: portalMetalShaderSource, options: nil),
              let vertFn = library.makeFunction(name: "portalVertex"),
              let fragFn = library.makeFunction(name: "portalFragment") else {
            return nil
        }

        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = vertFn
        desc.fragmentFunction = fragFn
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm

        guard let pipeline = try? device.makeRenderPipelineState(descriptor: desc) else {
            return nil
        }

        let sampDesc = MTLSamplerDescriptor()
        sampDesc.minFilter = .linear
        sampDesc.magFilter = .linear
        sampDesc.mipFilter = .linear
        sampDesc.sAddressMode = .clampToEdge
        sampDesc.tAddressMode = .clampToEdge

        guard let sampler = device.makeSamplerState(descriptor: sampDesc) else { return nil }
        let created = SharedResources(device: device, commandQueue: queue, pipelineState: pipeline, samplerState: sampler)
        cached = created
        return created
    }
}

private struct ImmersivePortalMetalView: NSViewRepresentable {
    let cgImage: CGImage
    let insetScale: CGFloat

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero, device: ImmersivePortalMetalPipeline.resources()?.device)
        view.colorPixelFormat = .bgra8Unorm
        view.framebufferOnly = true
        view.clearColor = MTLClearColor(red: 0.047, green: 0.047, blue: 0.055, alpha: 1.0)
        view.layer?.isOpaque = true
        view.preferredFramesPerSecond = 120
        view.enableSetNeedsDisplay = true
        view.isPaused = true
        view.delegate = context.coordinator

        context.coordinator.attach(view: view)
        context.coordinator.insetScale = Float(insetScale)
        context.coordinator.setImage(cgImage)
        return view
    }

    func updateNSView(_ nsView: MTKView, context: Context) {
        context.coordinator.insetScale = Float(insetScale)
        context.coordinator.setImage(cgImage)
    }

    static func dismantleNSView(_ nsView: MTKView, coordinator: Coordinator) {
        nsView.delegate = nil
        coordinator.detach()
    }

    @MainActor
    final class Coordinator: NSObject, MTKViewDelegate {
        struct Uniforms {
            var boxMin: SIMD2<Float>
            var boxSize: SIMD2<Float>
            var immersion: Float
            var padding: Float = 0
        }

        private weak var mtkView: MTKView?
        private var currentImageIdentity: ObjectIdentifier?
        private var currentTexture: MTLTexture?
        private var textureLoader: MTKTextureLoader?
        private var animStartTime: CFTimeInterval = 0
        private var isRamping: Bool = false
        private let rampDuration: CFTimeInterval = 0.42
        var insetScale: Float = 0.88

        func attach(view: MTKView) {
            self.mtkView = view
            if let device = ImmersivePortalMetalPipeline.resources()?.device {
                self.textureLoader = MTKTextureLoader(device: device)
            }
        }

        func detach() {
            mtkView?.isPaused = true
            mtkView = nil
            currentTexture = nil
            textureLoader = nil
        }

        func setImage(_ image: CGImage) {
            let ident = ObjectIdentifier(image)
            guard ident != currentImageIdentity else {
                mtkView?.setNeedsDisplay(mtkView?.bounds ?? .zero)
                return
            }
            guard let resources = ImmersivePortalMetalPipeline.resources(),
                  let loader = textureLoader ?? Optional(MTKTextureLoader(device: resources.device)) else {
                return
            }
            textureLoader = loader
            let options: [MTKTextureLoader.Option: Any] = [
                .generateMipmaps: true,
                .SRGB: false,
                .origin: MTKTextureLoader.Origin.topLeft
            ]
            guard let tex = try? loader.newTexture(cgImage: image, options: options) else {
                return
            }
            currentImageIdentity = ident
            currentTexture = tex
            animStartTime = CACurrentMediaTime()
            isRamping = true
            mtkView?.enableSetNeedsDisplay = false
            mtkView?.isPaused = false
        }

        func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
            if !isRamping {
                view.setNeedsDisplay(view.bounds)
            }
        }

        func draw(in view: MTKView) {
        guard let resources = ImmersivePortalMetalPipeline.resources(),
              let texture = currentTexture, let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = resources.commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else { return }

            let immersion: Float
            if isRamping {
                let elapsed = max(0, CACurrentMediaTime() - animStartTime)
                let rawT = min(1.0, elapsed / rampDuration)
                // Smooth cubic ease-out
                let eased = 1.0 - pow(1.0 - rawT, 3.0)
                immersion = Float(eased)
                if rawT >= 1.0 {
                    isRamping = false
                    view.isPaused = true
                    view.enableSetNeedsDisplay = true
                }
            } else {
                immersion = 1.0
            }

            let vw = max(Float(1), Float(view.drawableSize.width))
            let vh = max(Float(1), Float(view.drawableSize.height))
            let tw = max(Float(1), Float(texture.width))
            let th = max(Float(1), Float(texture.height))

            let viewAspect = vw / vh
            let imgAspect = tw / th
            let boxW: Float
            let boxH: Float
            if imgAspect > viewAspect {
                boxW = insetScale
                boxH = insetScale * (viewAspect / imgAspect)
            } else {
                boxH = insetScale
                boxW = insetScale * (imgAspect / viewAspect)
            }
            var uniforms = Uniforms(
                boxMin: SIMD2<Float>((1.0 - boxW) * 0.5, (1.0 - boxH) * 0.5),
                boxSize: SIMD2<Float>(boxW, boxH),
                immersion: immersion
            )

            encoder.setRenderPipelineState(resources.pipelineState)
            encoder.setFragmentTexture(texture, index: 0)
            encoder.setFragmentSamplerState(resources.samplerState, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 0)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            encoder.endEncoding()

            cmdBuf.present(drawable)
            cmdBuf.commit()
        }
    }
}

/// Exact MSL port of `spatial-engine.mjs` lines 58-174 (C-infinity optical radial portal).
private let portalMetalShaderSource = """
#include <metal_stdlib>
using namespace metal;

struct VertexOut {
    float4 position [[position]];
    float2 uv;
};

struct PortalUniforms {
    float2 boxMin;
    float2 boxSize;
    float immersion;
    float padding;
};

vertex VertexOut portalVertex(uint vid [[vertex_id]]) {
    float2 positions[3] = {
        float2(-1.0, -1.0),
        float2( 3.0, -1.0),
        float2(-1.0,  3.0)
    };
    VertexOut out;
    float2 p = positions[vid];
    out.position = float4(p, 0.0, 1.0);
    out.uv = float2((p.x + 1.0) * 0.5, 1.0 - (p.y + 1.0) * 0.5);
    return out;
}

static inline float sdRoundBox(float2 p, float2 b, float r) {
    float2 q = abs(p) - b + r;
    return length(max(q, 0.0)) + min(max(q.x, q.y), 0.0) - r;
}

static inline float ign(float2 px) {
    return fract(52.9829189 * fract(dot(px, float2(0.06711056, 0.00583715))));
}

static inline float3 sampleSceneLod(texture2d<float> tex, sampler samp, float2 uv, float lod) {
    float2 c = clamp(uv, float2(0.012), float2(0.988));
    return tex.sample(samp, c, level(lod)).rgb;
}

fragment float4 portalFragment(
    VertexOut in [[stage_in]],
    texture2d<float> uScene [[texture(0)]],
    sampler uSamp [[sampler(0)]],
    constant PortalUniforms &u [[buffer(0)]]
) {
    float2 photoUv = (in.uv - u.boxMin) / u.boxSize;
    float2 q = photoUv - 0.5;

    if (u.immersion <= 0.002) {
        float dWin = sdRoundBox(q, float2(0.495, 0.495), 0.055);
        float a = 1.0 - smoothstep(-0.004, 0.006, dWin);
        float3 c = sampleSceneLod(uScene, uSamp, photoUv, 0.0);
        return float4(c * a, a);
    }

    // Soft organic superellipse radius (p = 3.4)
    float2 absQ = max(abs(q), float2(1e-4));
    float rSoft = pow(pow(absQ.x, 3.4) + pow(absQ.y, 3.4), 1.0 / 3.4);

    // Pure sharp core inside rSoft <= 0.29
    float tRaw = clamp((rSoft - 0.29) / 0.34, 0.0, 1.0);
    // Quintic C2 continuous ramp
    float blurT = tRaw * tRaw * tRaw * (tRaw * (tRaw * 6.0 - 15.0) + 10.0) * u.immersion;

    if (blurT <= 0.0005) {
        return float4(sampleSceneLod(uScene, uSamp, photoUv, 0.0), 1.0);
    }

    // Continuous C-infinity radial domain compression (knee = 0.29, rimCap = 0.458)
    float knee = 0.29;
    float rimCap = 0.458;
    float spanCap = rimCap - knee;
    float mappedR = rSoft <= knee ? rSoft : knee + spanCap * tanh((rSoft - knee) / spanCap);
    float effR = mix(rSoft, mappedR, u.immersion);
    float2 anchorQ = q * (effR / max(rSoft, 1e-4));

    float rLen = max(length(q), 1e-4);
    float2 radDir = q / rLen;
    float2 tanDir = float2(-radDir.y, radDir.x);

    float beyond = max(0.0, rSoft - 0.44);
    float b2 = blurT * blurT;

    float radialSpan = b2 * 0.20 + beyond * 0.14 * u.immersion;
    float pullDepth = b2 * 0.065 + (1.0 - exp(-beyond * 2.0)) * 0.06 * u.immersion;
    float tanSpan = b2 * 0.115 + beyond * 0.055 * u.immersion;
    float baseLod = b2 * 3.6 + clamp(beyond * 1.8, 0.0, 1.4) * u.immersion;

    float jitter = ign(in.position.xy) - 0.5;
    constexpr int TAPS = 18;
    float3 accum = float3(0.0);
    float wSum = 0.0;

    for (int i = 0; i < TAPS; i++) {
        float f = (float(i) + 0.5 + jitter * 0.4) / float(TAPS);
        float rStep = (f - 0.12 * (1.0 - blurT)) * radialSpan + pullDepth * f;
        float phase = sin(float(i) * 2.39996 + jitter * 3.14159);
        float tOff = phase * tanSpan * (0.25 + 0.75 * f);

        float2 sampleQ = anchorQ - radDir * rStep + tanDir * tOff;
        float2 sUv = sampleQ + 0.5;
        float tapLod = baseLod + f * (1.4 * blurT);

        float w = exp(-1.6 * f * f) * (0.75 + 0.25 * (1.0 - f));
        accum += sampleSceneLod(uScene, uSamp, sUv, tapLod) * w;
        wSum += w;
    }

    float3 col = accum / max(wSum, 1e-4);

    float farGlow = clamp(beyond * 1.4 + b2 * 0.35, 0.0, 1.0);
    float lum = dot(col, float3(0.299, 0.587, 0.114));
    col = mix(float3(lum), col, 1.0 + 0.12 * farGlow);
    col *= mix(1.0, 0.64, farGlow * 0.85);

    float dWin = sdRoundBox(q, float2(0.495, 0.495), 0.055);
    float outerAlpha = mix(1.0 - smoothstep(-0.004, 0.006, dWin), 1.0, u.immersion);
    return float4(col * outerAlpha, outerAlpha);
}
"""
