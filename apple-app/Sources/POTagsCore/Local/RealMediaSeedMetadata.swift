import Foundation

public struct PersonCluster: Identifiable, Codable, Sendable, Hashable {
    public let personId: String
    public var name: String
    public let coverAssetId: String
    public var coverFaceRect: FaceNormalizedRect?
    public var assetIds: [String]
    public var faceRectsByAssetId: [String: FaceNormalizedRect]
    public var isFavorite: Bool
    public var reportedAssetCount: Int?

    public var id: String { personId }
    public var photoCount: Int { reportedAssetCount ?? assetIds.count }

    public init(
        personId: String,
        name: String,
        coverAssetId: String,
        coverFaceRect: FaceNormalizedRect? = nil,
        assetIds: [String],
        faceRectsByAssetId: [String: FaceNormalizedRect] = [:],
        isFavorite: Bool = false,
        reportedAssetCount: Int? = nil
    ) {
        self.personId = personId
        self.name = name
        self.coverAssetId = coverAssetId
        self.coverFaceRect = coverFaceRect
        self.assetIds = assetIds
        self.faceRectsByAssetId = faceRectsByAssetId
        self.isFavorite = isFavorite
        self.reportedAssetCount = reportedAssetCount
    }

    enum CodingKeys: String, CodingKey {
        case personId, name, coverAssetId, coverFaceRect, assetIds, faceRectsByAssetId, isFavorite
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        personId = try c.decode(String.self, forKey: .personId)
        name = try c.decode(String.self, forKey: .name)
        coverAssetId = try c.decode(String.self, forKey: .coverAssetId)
        coverFaceRect = try c.decodeIfPresent(FaceNormalizedRect.self, forKey: .coverFaceRect)
        assetIds = try c.decode([String].self, forKey: .assetIds)
        faceRectsByAssetId = try c.decodeIfPresent([String: FaceNormalizedRect].self, forKey: .faceRectsByAssetId) ?? [:]
        isFavorite = try c.decodeIfPresent(Bool.self, forKey: .isFavorite) ?? false
    }
}

/// 仅保留经过核验的地点/场景元数据提示，严禁使用虚假硬编码文件名猜测人物！
/// 人物识别完全交由 `VisionFaceService`（Apple Vision 原生真实人脸检测与聚类）实时生成。
public enum RealMediaSeedMetadata {
    public struct PhotoSeed: Sendable {
        public let people: [String]
        public let sceneTags: [String]
        public let locationLabel: String?
        public let ocrText: String?
    }

    public static let preferredCoverFilenameByPerson: [String: String] = [:]

    public static let byFilename: [String: PhotoSeed] = [
        "fxn 2026-11-29 1316267E77363163C9.JPG": PhotoSeed(
            people: [],
            sceneTags: ["人像", "户外", "出行"],
            locationLabel: "珠海",
            ocrText: "珠海"
        ),
        "20260818_170721_iPhone17.jpg": PhotoSeed(
            people: [],
            sceneTags: ["室内", "民宿"],
            locationLabel: "栖山河舍",
            ocrText: "栖山河舍"
        ),
        "20260818_211256_DJI.jpg": PhotoSeed(
            people: [],
            sceneTags: ["漂流", "户外", "夏日"],
            locationLabel: "山谷漂流",
            ocrText: nil
        )
    ]
}
