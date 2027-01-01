import Foundation
import AppKit
import Metal
import MetalKit
import CoreGraphics

struct SendableDeviceBox: @unchecked Sendable {
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
}

private struct SendableTextureBox: @unchecked Sendable {
    let texture: MTLTexture
}

@MainActor
enum ImmersivePortalMetalPipeline {
    struct SharedResources {
        let device: MTLDevice
        let commandQueue: MTLCommandQueue
        let pipelineState: MTLRenderPipelineState
        let samplerState: MTLSamplerState
        var deviceBox: SendableDeviceBox {
            SendableDeviceBox(device: device, commandQueue: commandQueue)
        }
    }

    private static var didAttemptInit = false
    private static var cached: SharedResources?
    private static let displayP3Space: CGColorSpace? = CGColorSpace(name: CGColorSpace.displayP3)

    static var isAvailable: Bool {
        resources() != nil
    }

    static var targetColorSpace: CGColorSpace? {
        displayP3Space ?? CGColorSpace(name: CGColorSpace.sRGB)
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
        desc.colorAttachments[0].pixelFormat = .bgra8Unorm_srgb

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

    /// Background-safe Display P3 -> BGRA8 sRGB texture & mipmap builder (never blocks @MainActor).
    nonisolated static func buildTexture(from image: CGImage, deviceBox: SendableDeviceBox) -> MTLTexture? {
        let width = image.width
        let height = image.height
        guard width > 0, height > 0 else { return nil }

        let bytesPerRow = width * 4
        var pixels = Data(count: bytesPerRow * height)
        guard let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpace(name: CGColorSpace.sRGB) else {
            return nil
        }
        let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

        let didDraw = pixels.withUnsafeMutableBytes { rawBuf -> Bool in
            guard let basePtr = rawBuf.baseAddress,
                  let ctx = CGContext(
                    data: basePtr,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
            ctx.interpolationQuality = .high
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard didDraw else { return nil }

        let maxDim = max(width, height)
        let mipCount = max(1, Int(floor(log2(Double(maxDim)))) + 1)
        let texDesc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm_srgb,
            width: width,
            height: height,
            mipmapped: mipCount > 1
        )
        texDesc.mipmapLevelCount = mipCount
        texDesc.usage = [.shaderRead]
        texDesc.storageMode = deviceBox.device.hasUnifiedMemory ? .shared : .managed

        guard let texture = deviceBox.device.makeTexture(descriptor: texDesc) else {
            return nil
        }

        pixels.withUnsafeBytes { rawBuf in
            guard let basePtr = rawBuf.baseAddress else { return }
            texture.replace(
                region: MTLRegionMake2D(0, 0, width, height),
                mipmapLevel: 0,
                withBytes: basePtr,
                bytesPerRow: bytesPerRow
            )
        }

        if mipCount > 1,
           let cmdBuf = deviceBox.commandQueue.makeCommandBuffer(),
           let blit = cmdBuf.makeBlitCommandEncoder() {
            blit.generateMipmaps(for: texture)
            blit.endEncoding()
            // Submitted on the same serial queue as draw(in:) so GPU ordering guarantees mipmaps finish before sampling.
            cmdBuf.commit()
        }

        return texture
    }
}

@MainActor
final class ImmersivePortalMetalCoordinator: NSObject, MTKViewDelegate {
    struct Uniforms {
        var boxMin: SIMD2<Float>
        var boxSize: SIMD2<Float>
        var immersion: Float
        var padding: Float = 0
    }

    private weak var mtkView: MTKView?
    private var currentAssetId: String?
    private var currentImageRef: CGImage?
    private var imageToken: Int = 0
    private var textureLoadTask: Task<Void, Never>?
    private var currentTexture: MTLTexture?
    private var hasRenderedFirstFrame: Bool = false
    private var hasCompletedInitialEntrance: Bool = false
    private var animStartTime: CFTimeInterval = 0
    private var isRamping: Bool = false
    private let rampDuration: CFTimeInterval = 0.42
    var insetScale: Float = 0.88
    var animateInitialEntrance: Bool = true

    func attach(view: MTKView) {
        self.mtkView = view
    }

    func detach() {
        textureLoadTask?.cancel()
        textureLoadTask = nil
        imageToken &+= 1
        mtkView?.isPaused = true
        mtkView = nil
        currentTexture = nil
        currentImageRef = nil
        currentAssetId = nil
        hasRenderedFirstFrame = false
        hasCompletedInitialEntrance = false
    }

    func setImage(_ image: CGImage, assetId: String) {
        let normalizedId = assetId.isEmpty ? nil : assetId
        if currentImageRef === image && currentAssetId == normalizedId {
            if !isRamping {
                mtkView?.setNeedsDisplay(mtkView?.bounds ?? .zero)
            }
            return
        }
        guard let resources = ImmersivePortalMetalPipeline.resources() else {
            return
        }

        let isSameAssetUpgrade = (currentAssetId != nil && currentAssetId == normalizedId)
        let isAssetChange = (currentAssetId != nil && currentAssetId != normalizedId)
        if isAssetChange {
            hasCompletedInitialEntrance = true
        }
        let shouldAnimateRamp = animateInitialEntrance && !hasCompletedInitialEntrance && !hasRenderedFirstFrame

        currentImageRef = image
        currentAssetId = normalizedId
        imageToken &+= 1
        let token = imageToken
        let deviceBox = resources.deviceBox

        textureLoadTask?.cancel()
        textureLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            guard !Task.isCancelled,
                  let tex = ImmersivePortalMetalPipeline.buildTexture(from: image, deviceBox: deviceBox),
                  !Task.isCancelled else {
                return
            }
            let boxed = SendableTextureBox(texture: tex)
            await MainActor.run { [weak self] in
                guard let self, self.imageToken == token, let view = self.mtkView else { return }
                self.currentTexture = boxed.texture
                self.hasRenderedFirstFrame = true
                if shouldAnimateRamp && !self.hasCompletedInitialEntrance {
                    self.hasCompletedInitialEntrance = true
                    self.animStartTime = CACurrentMediaTime()
                    self.isRamping = true
                    view.enableSetNeedsDisplay = false
                    view.isPaused = false
                } else if self.isRamping && isSameAssetUpgrade {
                    view.isPaused = false
                } else {
                    self.hasCompletedInitialEntrance = true
                    self.isRamping = false
                    view.isPaused = true
                    view.enableSetNeedsDisplay = true
                    view.setNeedsDisplay(view.bounds)
                }
            }
        }
    }

    func mtkView(_ view: MTKView, drawableSizeWillChange size: CGSize) {
        if !isRamping {
            view.setNeedsDisplay(view.bounds)
        }
    }

    func draw(in view: MTKView) {
        guard let resources = ImmersivePortalMetalPipeline.resources(),
              let texture = currentTexture,
              let drawable = view.currentDrawable,
              let rpd = view.currentRenderPassDescriptor,
              let cmdBuf = resources.commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: rpd) else {
            return
        }

        let immersion: Float
        if isRamping {
            let elapsed = max(0, CACurrentMediaTime() - animStartTime)
            let rawT = min(1.0, elapsed / rampDuration)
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
