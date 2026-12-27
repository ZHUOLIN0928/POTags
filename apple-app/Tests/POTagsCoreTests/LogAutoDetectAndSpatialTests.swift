import Foundation
import CoreGraphics
import CoreImage
import Testing
@testable import POTagsCore

@Suite("Log Auto-Detection, 1024px Focus Blur, Strict Receipt Classifier & Vision QR Tests")
struct LogAutoDetectAndSmartClassifierTests {
    @Test("Real DJI Osmo Pocket 4 D-Log MP4 detects Log + matches Pocket 4 LUT, while normal JPG & standardSDR MOV are skipped")
    func realFootageLogVsStandardDetection() async {
        let djiLogVideo = "/Volumes/ExternalDrive/Media/DJI_Sample_DLog.MP4"
        if FileManager.default.fileExists(atPath: djiLogVideo) {
            let profile = await CubeLUTEngine.probeColorProfile(
                filePath: djiLogVideo,
                mediaKind: .video,
                cameraMake: nil,
                cameraModel: nil
            )
            #expect(profile.isLogFootage == true)
            #expect(profile.detectedDeviceKey == "dji-pocket4")
            #expect(profile.logConfidenceReason != nil)
        }

        let djiNormalPhoto = "/Volumes/ExternalDrive/Media/DJI_Sample_Normal.JPG"
        if FileManager.default.fileExists(atPath: djiNormalPhoto) {
            let profile = await CubeLUTEngine.probeColorProfile(
                filePath: djiNormalPhoto,
                mediaKind: .photo,
                cameraMake: nil,
                cameraModel: nil
            )
            #expect(profile.isLogFootage == false)
        }

        let iphoneStandardSDR = "/Volumes/ExternalDrive/Media/Sample_SDR.MOV"
        if FileManager.default.fileExists(atPath: iphoneStandardSDR) {
            let profile = await CubeLUTEngine.probeColorProfile(
                filePath: iphoneStandardSDR,
                mediaKind: .video,
                cameraMake: nil,
                cameraModel: nil
            )
            #expect(profile.isLogFootage == false)
        }
    }

    @Test("1024px subject-focus blur detector catches real Gaussian defocus while preserving sharp night & shallow-DOF photos")
    func focusBlurAccuracy() throws {
        // 1. 清晰浅景深构图：四周柔和虚化背景，但中央 1/4 主体有锐利边缘 -> 绝不误判为模糊
        let sharpBokeh = try makeSyntheticImage(width: 512, height: 512) { x, y in
            if x >= 180 && x <= 330 && y >= 180 && y <= 330 {
                let stripe = ((x / 3) + (y / 3)) % 2 == 0
                return stripe ? (230, 230, 230, 255) : (35, 35, 35, 255)
            }
            return (110, 118, 125, 255)
        }
        let bokehRes = try #require(FocusSharpnessAnalyzer.analyze(sharpBokeh))
        #expect(bokehRes.isFocusBlurry == false)

        // 2. 清晰暗光夜景：大面积黑夜 + 局部清晰高反差霓虹灯光 -> 绝不误判为模糊
        let sharpNight = try makeSyntheticImage(width: 512, height: 512) { x, y in
            if x >= 210 && x <= 290 && y >= 210 && y <= 290 && ((x % 4 == 0) || (y % 4 == 0)) {
                return (220, 210, 180, 255)
            }
            return (6, 8, 10, 255)
        }
        let nightRes = try #require(FocusSharpnessAnalyzer.analyze(sharpNight))
        #expect(nightRes.isFocusBlurry == false)

        // 3. 真实大失焦模糊图：将清晰图案经 CIGaussianBlur(radius: 10) 失焦 -> 精准检出 isFocusBlurry == true
        let ciCtx = CIContext(options: [.useSoftwareRenderer: true])
        let blurredCI = CIImage(cgImage: sharpBokeh)
            .clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 10.0])
            .cropped(to: CGRect(x: 0, y: 0, width: 512, height: 512))
        let blurredCG = try #require(ciCtx.createCGImage(blurredCI, from: blurredCI.extent))
        let blurRes = try #require(FocusSharpnessAnalyzer.analyze(blurredCG))
        #expect(blurRes.isFocusBlurry == true)
    }

    @Test("Strict OCR receipt classifier rejects stamps/seals & visual-only guesses, while accurately detecting real invoices, receipts, and IDs")
    func strictReceiptAndStampRejection() {
        // 印章 / 公章 / 纪念章绝不能被误判为票据与证件
        let stampRes = DocumentAndQRClassifier.classifyDocumentAndReceipt(ocrText: "某某文化传媒有限公司\n财务专用章\n纪念印章 2026")
        #expect(stampRes.isDocumentOrReceipt == false)

        // 真实电子增值税发票
        let invoiceRes = DocumentAndQRClassifier.classifyDocumentAndReceipt(
            ocrText: "电子普通发票\n发票号码：24442000001234567890\n销售方：某某科技\n价税合计 ¥128.00"
        )
        #expect(invoiceRes.isDocumentOrReceipt == true)
        #expect(invoiceRes.documentTypes.contains("发票"))

        // 真实购物小票
        let receiptRes = DocumentAndQRClassifier.classifyDocumentAndReceipt(
            ocrText: "XX 便利店 门店 012\n拿铁咖啡 数量 2 单价 18.00\n合计 ¥36.00\n微信支付 实付金额 36.00"
        )
        #expect(receiptRes.isDocumentOrReceipt == true)
        #expect(receiptRes.documentTypes.contains("购物小票"))

        // 过滤后端纯 SigLIP2 视觉误报信号（无 OCR 依据时 is_document_or_receipt 置为 false）
        let noisyDaemonSignal = AssetSignal(
            signalId: "sig-noisy",
            signalType: "exif_extended",
            extractorName: "potags_privacy_guard",
            extractorVersion: "1",
            confidence: 0.78,
            textSummary: "发票票据",
            payloadJson: .object([
                "nsfw_level": .string("safe"),
                "document_types": .array([.string("发票票据")]),
                "is_document_or_receipt": .bool(true),
                "has_sensitive_id": .bool(false),
                "reasons": .array([])
            ])
        )
        let sanitized = DocumentAndQRClassifier.sanitizeDaemonPrivacySignal(noisyDaemonSignal, ocrText: "纪念印章")
        #expect(sanitized.payloadJson?.objectValue?["is_document_or_receipt"]?.boolValue == false)
    }

    @Test("Apple Vision QR detector extracts QR code payload and populates smart-qrcodes smart album")
    func visionQRDetectionAndSmartAlbum() async throws {
        let filter = try #require(CIFilter(name: "CIQRCodeGenerator"))
        filter.setValue(Data("https://potags.app/demo-qr-2026".utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        let scaled = try #require(filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 10, y: 10)))
        // 添加白色安静区以符合标准 QR 扫码规范
        let paddedRect = scaled.extent.insetBy(dx: -40, dy: -40)
        let whiteBg = CIImage(color: .white).cropped(to: paddedRect)
        let composed = scaled.composited(over: whiteBg)
        let qrCG = try #require(CIContext(options: [.useSoftwareRenderer: true]).createCGImage(composed, from: paddedRect))

        let payloads = DocumentAndQRClassifier.detectQRCodes(in: qrCG)
        #expect(payloads.contains("https://potags.app/demo-qr-2026"))

        let backend = LocalInteractiveBackend()
        let fixtureDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("contracts/fixtures")
        try await backend.loadGoldenFixtures(from: fixtureDir.path)
        let all = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", limit: 10))
        let firstId = try #require(all.items.first?.assetId)
        await backend.applyQRCodeSignals([firstId: DocumentAndQRClassifier.makeQRCodeSignal(assetId: firstId, payloads: payloads)])

        let albums = try await backend.albumsList(AlbumsListParams(libraryId: "lib-0001-main"))
        let qrAlbum = try #require(albums.smartAlbums.first(where: { $0.albumId == "smart-qrcodes" }))
        #expect(qrAlbum.assetCount == 1)

        let qrAssets = try await backend.assetsList(AssetsListParams(libraryId: "lib-0001-main", albumId: "smart-qrcodes", limit: 20))
        #expect(qrAssets.items.map(\.assetId) == [firstId])
    }

    private func makeSyntheticImage(
        width: Int,
        height: Int,
        pixel: (Int, Int) -> (UInt8, UInt8, UInt8, UInt8)
    ) throws -> CGImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b, a) = pixel(x, y)
                let i = (y * width + x) * 4
                bytes[i] = r; bytes[i + 1] = g; bytes[i + 2] = b; bytes[i + 3] = a
            }
        }
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(
            data: &bytes,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        return ctx.makeImage()!
    }
}
