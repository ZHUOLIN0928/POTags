import Foundation
import CoreGraphics
import ImageIO
import Vision
import CoreML

public struct DocumentClassificationResult: Equatable, Sendable {
    public let isDocumentOrReceipt: Bool
    public let documentTypes: [String]
    public let hasSensitiveID: Bool
    public let reasons: [String]

    public static let none = DocumentClassificationResult(
        isDocumentOrReceipt: false,
        documentTypes: [],
        hasSensitiveID: false,
        reasons: []
    )
}

/// 严格基于结构化 OCR 证据的票据/证件分类器 + Apple Vision 原生二维码检测器：
/// - 彻底杜绝仅凭零样本视觉相似度把印章、海报、红章或普通卡片误判为「票据与证件」；
/// - 使用 Apple Vision `VNDetectBarcodesRequest`（`.qr`）精准识别图中二维码并归入独立「二维码」分类。
public enum DocumentAndQRClassifier {
    // 只有命中明确 OCR 证据的票据/证件类别才进入「票据与证件」
    private static let visualOnlyNoisyTypes: Set<String> = [
        "发票票据", "合同证书", "车票机票", "银行卡", "证件卡证"
    ]

    /// 严格依据 OCR 文本结构化判定票据与证件（绝不因“印章/专用章/公章”单字误判）
    public static func classifyDocumentAndReceipt(ocrText: String) -> DocumentClassificationResult {
        let trimmed = ocrText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 4 else { return .none }
        let upper = trimmed.uppercased()

        var docTypes: [String] = []
        var reasons: [String] = []
        var hasSensitiveID = false

        func addType(_ t: String) {
            if !docTypes.contains(t) { docTypes.append(t) }
        }

        // 1. 敏感证件：身份证 / 护照 / 驾驶证 / 银行卡 / 社保卡 / 学生证
        if trimmed.contains("居民身份证")
            || trimmed.contains("公民身份号码")
            || hasValidPRCIDNumber(trimmed) {
            addType("身份证")
            hasSensitiveID = true
            reasons.append("检测到身份证文字信息")
        }
        if trimmed.contains("中华人民共和国护照")
            || (upper.contains("PASSPORT") && (upper.contains("P<") || trimmed.contains("护照"))) {
            addType("护照")
            hasSensitiveID = true
            reasons.append("检测到护照信息")
        }
        if trimmed.contains("机动车驾驶证") || trimmed.contains("准驾车型") {
            addType("驾驶证")
            hasSensitiveID = true
            reasons.append("检测到驾驶证信息")
        }
        if hasVerifiedBankCard(trimmed, upper: upper) {
            addType("银行卡")
            hasSensitiveID = true
            reasons.append("检测到银行卡号")
        }
        if trimmed.contains("社会保障卡") || (trimmed.contains("学生证") && trimmed.contains("学号")) {
            addType("证件卡证")
        }

        // 2. 税务发票 / 电子发票（强特征词，绝不因印章误判）
        let hasInvoiceKeyword = trimmed.contains("增值税")
            || trimmed.contains("电子普通发票")
            || trimmed.contains("电子专用发票")
            || trimmed.contains("数电票")
            || trimmed.contains("发票代码")
            || trimmed.contains("发票号码")
            || trimmed.contains("价税合计")
            || trimmed.contains("国家税务总局")
            || (trimmed.contains("销售方") && trimmed.contains("购买方"))
            || (trimmed.contains("税额") && trimmed.contains("校验码"))
        if hasInvoiceKeyword {
            addType("发票")
            reasons.append("检测到发票结构字段")
        }

        // 3. 车票 / 机票 / 登机牌
        let hasTicketKeyword = trimmed.contains("登机牌")
            || upper.contains("BOARDING PASS")
            || trimmed.contains("检票口")
            || trimmed.contains("铁路电子客票")
            || trimmed.contains("二等座")
            || trimmed.contains("一等座")
            || trimmed.contains("商务座")
            || trimmed.contains("硬卧")
            || trimmed.contains("软卧")
            || (trimmed.contains("航班") && (trimmed.contains("登机口") || trimmed.contains("座位")))
        if hasTicketKeyword {
            addType("车票机票")
            reasons.append("检测到车票或登机牌信息")
        }

        // 4. 购物小票 / 餐饮账单 / 移动支付凭证（必须包含金额 + 交易结构字段）
        let hasAmountPattern = trimmed.range(of: #"(?:¥|￥|RMB\s*|CNY\s*)\s*\d+(?:\.\d{1,2})?|\d+\.\d{2}\s*元?"#, options: .regularExpression) != nil
        let strongReceiptPhrases = ["消费小票", "收银小票", "实付金额", "应付金额", "账单详情", "交易单号", "商户单号"]
        let secondaryReceiptTokens = ["合计", "小计", "总计", "找零", "优惠", "收银员", "单价", "数量", "门店", "桌号", "取餐号", "流水号", "微信支付", "支付宝", "订单编号", "付款方式", "收款方", "支付成功", "付款成功"]
        let secondaryHits = secondaryReceiptTokens.reduce(0) { $0 + (trimmed.contains($1) ? 1 : 0) }
        if strongReceiptPhrases.contains(where: { trimmed.contains($0) })
            || (hasAmountPattern && secondaryHits >= 2) {
            addType("购物小票")
            reasons.append("检测到消费小票或支付账单字段")
        }

        // 5. 正式合同与证书（必须含明确证书全称或甲乙双方+合同）
        if ((trimmed.contains("甲方") && trimmed.contains("乙方")) && (trimmed.contains("合同") || trimmed.contains("协议")))
            || trimmed.contains("毕业证书")
            || trimmed.contains("学位证书")
            || trimmed.contains("荣誉证书")
            || trimmed.contains("资格证书") {
            addType("合同证书")
            reasons.append("检测到合同或证书文本")
        }

        return DocumentClassificationResult(
            isDocumentOrReceipt: !docTypes.isEmpty,
            documentTypes: docTypes,
            hasSensitiveID: hasSensitiveID,
            reasons: reasons
        )
    }

    /// 过滤来自后端 `potags_privacy_guard` 的纯视觉误报（无 OCR 依据时不再把印章/海报等放进「票据与证件」）
    public static func sanitizeDaemonPrivacySignal(_ signal: AssetSignal, ocrText: String?) -> AssetSignal {
        guard var obj = signal.payloadJson?.objectValue else { return signal }
        let ocrResult = classifyDocumentAndReceipt(ocrText: ocrText ?? "")
        let existingReasons = obj["reasons"]?.arrayValue?.compactMap(\.stringValue) ?? []
        let hasDaemonOCREvidence = existingReasons.contains { $0.contains("检测到敏感证件") || $0.contains("检测到敏感卡片") }

        let finalTypes: [String]
        let finalIsDoc: Bool
        if ocrResult.isDocumentOrReceipt {
            finalTypes = ocrResult.documentTypes
            finalIsDoc = true
        } else if hasDaemonOCREvidence {
            let existing = obj["document_types"]?.arrayValue?.compactMap(\.stringValue) ?? []
            let specific = existing.filter { !visualOnlyNoisyTypes.contains($0) }
            finalTypes = specific
            finalIsDoc = !specific.isEmpty
        } else {
            finalTypes = []
            finalIsDoc = false
        }

        obj["document_types"] = .array(finalTypes.map { .string($0) })
        obj["is_document_or_receipt"] = .bool(finalIsDoc)
        let nsfwLevel = obj["nsfw_level"]?.stringValue ?? "safe"
        let hasSensitive = ocrResult.hasSensitiveID || (hasDaemonOCREvidence && (obj["has_sensitive_id"]?.boolValue == true))
        obj["has_sensitive_id"] = .bool(hasSensitive)
        let reviewedSafe = obj["user_reviewed_safe"]?.boolValue == true
        obj["suggest_vault"] = .bool(!reviewedSafe && (hasSensitive || nsfwLevel != "safe"))

        return AssetSignal(
            signalId: signal.signalId,
            signalType: signal.signalType,
            extractorName: signal.extractorName,
            extractorVersion: signal.extractorVersion,
            confidence: signal.confidence,
            textSummary: finalTypes.joined(separator: " "),
            payloadJson: .object(obj)
        )
    }

    public static func makeLocalDocumentSignal(assetId: String, classification: DocumentClassificationResult) -> AssetSignal {
        let obj: [String: JSONValue] = [
            "nsfw_level": .string("safe"),
            "document_types": .array(classification.documentTypes.map { .string($0) }),
            "is_document_or_receipt": .bool(classification.isDocumentOrReceipt),
            "has_sensitive_id": .bool(classification.hasSensitiveID),
            "suggest_vault": .bool(classification.hasSensitiveID),
            "reasons": .array(classification.reasons.map { .string($0) }),
            "ocr_verified": .bool(true)
        ]
        return AssetSignal(
            signalId: "signal-\(assetId)-privacy-guard",
            signalType: "exif_extended",
            extractorName: "potags_privacy_guard",
            extractorVersion: "2",
            confidence: classification.isDocumentOrReceipt ? 0.96 : 0.0,
            textSummary: classification.documentTypes.joined(separator: " "),
            payloadJson: .object(obj)
        )
    }

    // MARK: - Native Apple Vision QR Code Detector

    public static func detectQRCodes(atFilePath filePath: String) async -> [String] {
        guard !Task.isCancelled else { return [] }
        let worker = Task.detached(priority: .background) { () -> [String] in
            guard !Task.isCancelled else { return [] }
            let url = URL(fileURLWithPath: filePath)
            guard FileManager.default.fileExists(atPath: url.path) else { return [] }
            let srcOpts: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard let source = CGImageSourceCreateWithURL(url as CFURL, srcOpts as CFDictionary) else { return [] }
            let thumbOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1600
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbOpts as CFDictionary) else { return [] }
            return detectQRCodes(in: cgImage)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    public static func detectQRCodes(in cgImage: CGImage) -> [String] {
        let req = VNDetectBarcodesRequest()
        req.symbologies = [.qr]
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([req])
        } catch {
            // 无头环境或 ANE 满载触发 Vision Code=9 时自动回退 CPU 推理，避免静默漏检
            if let cpu = (try? req.supportedComputeStageDevices)?[.main]?.first(where: {
                if case .cpu = $0 { return true }
                return false
            }) {
                req.setComputeDevice(cpu, for: .main)
            }
            do {
                try handler.perform([req])
            } catch {
                return []
            }
        }
        var seen: Set<String> = []
        var payloads: [String] = []
        for obs in req.results ?? [] {
            let val = (obs.payloadStringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty, seen.insert(val).inserted {
                payloads.append(val)
            }
        }
        return payloads
    }

    public static func makeQRCodeSignal(assetId: String, payloads: [String]) -> AssetSignal {
        let summary = payloads.joined(separator: "\n")
        return AssetSignal(
            signalId: "signal-\(assetId)-qr",
            signalType: "qr_code",
            extractorName: "apple_vision_qr",
            extractorVersion: "1",
            confidence: payloads.isEmpty ? 0.0 : 0.99,
            textSummary: summary,
            payloadJson: .object([
                "has_qr_code": .bool(!payloads.isEmpty),
                "count": .number(Double(payloads.count)),
                "payloads": .array(payloads.map { .string($0) })
            ])
        )
    }

    // MARK: - Strict Checksum Validators (PRC ID & Bank Card Luhn)

    private static func hasValidPRCIDNumber(_ text: String) -> Bool {
        guard let regex = try? NSRegularExpression(pattern: #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#) else {
            return false
        }
        let ns = text as NSString
        let matches = regex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        let weights = [7, 9, 10, 5, 8, 4, 2, 1, 6, 3, 7, 9, 10, 5, 8, 4, 2]
        let checkChars: [Character] = ["1", "0", "X", "9", "8", "7", "6", "5", "4", "3", "2"]
        for m in matches {
            let candidate = ns.substring(with: m.range).uppercased()
            let chars = Array(candidate)
            guard chars.count == 18 else { continue }
            var sum = 0
            var ok = true
            for i in 0..<17 {
                guard let d = chars[i].wholeNumberValue else { ok = false; break }
                sum += d * weights[i]
            }
            if ok && chars[17] == checkChars[sum % 11] {
                return true
            }
        }
        return false
    }

    private static func hasVerifiedBankCard(_ text: String, upper: String) -> Bool {
        let bankHint = text.contains("银行") || text.contains("银联") || text.contains("储蓄卡") || text.contains("信用卡")
            || upper.contains("UNIONPAY") || upper.contains("VISA") || upper.contains("MASTERCARD")
        guard bankHint else { return false }
        guard let regex = try? NSRegularExpression(pattern: #"(?:\d[\s-]?){16,19}"#) else { return false }
        let ns = text as NSString
        for m in regex.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let digits = ns.substring(with: m.range).compactMap(\.wholeNumberValue)
            guard digits.count >= 16 && digits.count <= 19 else { continue }
            var sum = 0
            for (idx, d) in digits.reversed().enumerated() {
                if idx % 2 == 1 {
                    let doubled = d * 2
                    sum += doubled > 9 ? (doubled - 9) : doubled
                } else {
                    sum += d
                }
            }
            if sum % 10 == 0 { return true }
        }
        return false
    }
}
