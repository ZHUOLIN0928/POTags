import Foundation
import POTagsCore

/// 本地离线隐私/敏感分级枚举（对应后端 `potags_privacy_guard` 的 `nsfw_level`）
public enum NSFWLevel: String, Equatable, Sendable {
    case safe
    case suggestive
    case explicit

    public var displayName: String {
        switch self {
        case .safe: return "正常画面"
        case .suggestive: return "疑似私密/亲密画面"
        case .explicit: return "疑似裸露/成人敏感画面"
        }
    }
}

/// 票据/证件细分与敏感内容保护预解析模型（消费 `extractor_name == "potags_privacy_guard"`）
public struct PrivacyGuardPresentation: Equatable, Sendable {
    public let nsfwLevel: NSFWLevel
    public let nsfwScore: Double
    public let nsfwMargin: Double
    public let documentTypes: [String]
    public let isDocumentOrReceipt: Bool
    public let hasSensitiveId: Bool
    public let suggestVault: Bool
    public let userReviewedSafe: Bool
    public let reasons: [String]

    public var isSensitiveMedia: Bool {
        nsfwLevel != .safe && !userReviewedSafe
    }

    public var shouldDisplayInspectorCard: Bool {
        isDocumentOrReceipt || suggestVault || isSensitiveMedia || !reasons.isEmpty
    }

    public var protectionHeadline: String {
        if nsfwLevel == .explicit {
            return "可能包含裸露或敏感画面"
        }
        if nsfwLevel == .suggestive {
            return "可能包含私密或敏感内容"
        }
        if let first = reasons.first, !first.isEmpty {
            return first
        }
        return "敏感媒体已默认模糊保护"
    }

    public static func parse(from signals: [AssetSignal]?) -> PrivacyGuardPresentation? {
        guard let signals,
              let sig = signals.first(where: { $0.extractorName == "potags_privacy_guard" }),
              let obj = sig.payloadJson?.objectValue else {
            return nil
        }
        let rawLevel = obj["nsfw_level"]?.stringValue?.lowercased() ?? "safe"
        let level = NSFWLevel(rawValue: rawLevel) ?? .safe
        let nsfwScore: Double = {
            if case .number(let n) = obj["nsfw_score"] { return n }
            return 0
        }()
        let nsfwMargin: Double = {
            if case .number(let n) = obj["nsfw_margin"] { return n }
            return 0
        }()
        let docTypes = (obj["document_types"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let reasons = (obj["reasons"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        return PrivacyGuardPresentation(
            nsfwLevel: level,
            nsfwScore: nsfwScore,
            nsfwMargin: nsfwMargin,
            documentTypes: docTypes,
            isDocumentOrReceipt: obj["is_document_or_receipt"]?.boolValue ?? !docTypes.isEmpty,
            hasSensitiveId: obj["has_sensitive_id"]?.boolValue ?? false,
            suggestVault: obj["suggest_vault"]?.boolValue ?? false,
            userReviewedSafe: obj["user_reviewed_safe"]?.boolValue ?? false,
            reasons: reasons
        )
    }

    public static func parse(asset: AssetSummary, detail: AssetsDetailResult?) -> PrivacyGuardPresentation? {
        let validDetail = (detail?.asset.assetId == asset.assetId) ? detail : nil
        return parse(from: validDetail?.signals ?? asset.signals)
    }

    /// 判断资产在预览态是否需要默认触发社交媒体风格的「小眼睛 + 高斯模糊」敏感内容保护
    public static func requiresSensitiveBlur(for asset: AssetSummary, detail: AssetsDetailResult? = nil) -> Bool {
        if let parsed = parse(asset: asset, detail: detail) {
            return parsed.isSensitiveMedia
        }
        let validDetail = (detail?.asset.assetId == asset.assetId) ? detail : nil
        let signals = validDetail?.signals ?? asset.signals ?? []
        if let flags = signals.first(where: { $0.signalType == "safety_flags" })?.payloadJson?.objectValue {
            if flags["sensitive"]?.boolValue == true
                || flags["nsfw"]?.boolValue == true
                || flags["violence"]?.boolValue == true
                || flags["gore"]?.boolValue == true {
                return true
            }
        }
        return false
    }
}

/// O(N) 零 `DateFormatter` 开销的月份分组桶（缓存于 `AppStore` 投影层，滚动期间零重复分配）
public struct PhotoMonthBucket: Identifiable, Equatable, Sendable {
    public let key: String
    public let title: String
    public let items: [AssetGridItem]

    public var id: String { key }

    public init(key: String, title: String, items: [AssetGridItem]) {
        self.key = key
        self.title = title
        self.items = items
    }

    public static func build(assets: [AssetSummary], gridItems: [AssetGridItem]) -> [PhotoMonthBucket] {
        guard assets.count == gridItems.count, !gridItems.isEmpty else { return [] }
        var buckets: [PhotoMonthBucket] = []
        var currentKey: String?
        var currentItems: [AssetGridItem] = []

        for idx in gridItems.indices {
            let key = monthKey(from: assets[idx].capturedAt)
            if key == currentKey {
                currentItems.append(gridItems[idx])
            } else {
                if let prevKey = currentKey, !currentItems.isEmpty {
                    buckets.append(PhotoMonthBucket(key: prevKey, title: formatMonthTitle(prevKey), items: currentItems))
                }
                currentKey = key
                currentItems = [gridItems[idx]]
            }
        }
        if let lastKey = currentKey, !currentItems.isEmpty {
            buckets.append(PhotoMonthBucket(key: lastKey, title: formatMonthTitle(lastKey), items: currentItems))
        }
        return buckets
    }

    private static func monthKey(from iso: String?) -> String {
        guard let iso, iso.count >= 7 else { return "unknown" }
        let prefix = String(iso.prefix(7))
        let bytes = Array(prefix.utf8)
        guard bytes.count == 7, bytes[4] == 45 else { return "unknown" }
        return prefix
    }

    private static func formatMonthTitle(_ key: String) -> String {
        guard key.count == 7 else { return "未知日期" }
        let year = key.prefix(4)
        let monthInt = Int(key.suffix(2)) ?? 0
        guard monthInt >= 1 && monthInt <= 12 else { return "未知日期" }
        return "\(year)年\(monthInt)月"
    }
}
