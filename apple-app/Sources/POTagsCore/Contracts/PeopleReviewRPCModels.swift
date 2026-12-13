import Foundation

public struct PeopleReviewCandidatesParams: Codable, Sendable, Hashable {
    public let libraryId: String
    public let personId: String
    public let limit: Int
    public let minSimilarity: Double?
    public let maxSimilarity: Double?

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case personId = "person_id"
        case limit
        case minSimilarity = "min_similarity"
        case maxSimilarity = "max_similarity"
    }

    public init(
        libraryId: String,
        personId: String,
        limit: Int = 24,
        minSimilarity: Double? = nil,
        maxSimilarity: Double? = nil
    ) {
        self.libraryId = libraryId
        self.personId = personId
        self.limit = limit
        self.minSimilarity = minSimilarity
        self.maxSimilarity = maxSimilarity
    }
}

public struct FaceReviewCandidateBBox: Codable, Sendable, Hashable {
    public let x: Double?
    public let y: Double?
    public let width: Double?
    public let height: Double?
}

public struct FaceReviewCandidate: Codable, Sendable, Identifiable, Hashable {
    public let assetId: String
    public let faceOrdinal: Int
    public let currentIdentityId: String
    public let similarity: Double
    public let bbox: FaceReviewCandidateBBox?
    public let primaryFilename: String
    public let absPath: String?

    public var id: String { "\(assetId)#\(faceOrdinal)" }

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case faceOrdinal = "face_ordinal"
        case currentIdentityId = "current_identity_id"
        case similarity
        case bbox
        case primaryFilename = "primary_filename"
        case absPath = "abs_path"
    }
}

public struct PeopleReviewCandidatesResult: Codable, Sendable, Hashable {
    public let personId: String
    public let totalCandidates: Int
    public let candidates: [FaceReviewCandidate]

    enum CodingKeys: String, CodingKey {
        case personId = "person_id"
        case totalCandidates = "total_candidates"
        case candidates
    }
}

public struct PeopleReviewDecisionParams: Codable, Sendable, Hashable {
    public let libraryId: String
    public let personId: String
    public let assetId: String
    public let faceOrdinal: Int
    public let decision: String

    enum CodingKeys: String, CodingKey {
        case libraryId = "library_id"
        case personId = "person_id"
        case assetId = "asset_id"
        case faceOrdinal = "face_ordinal"
        case decision
    }

    public init(libraryId: String, personId: String, assetId: String, faceOrdinal: Int, decision: String) {
        self.libraryId = libraryId
        self.personId = personId
        self.assetId = assetId
        self.faceOrdinal = faceOrdinal
        self.decision = decision
    }
}

public struct PeopleReviewDecisionResult: Codable, Sendable, Hashable {
    public let personId: String
    public let assetId: String
    public let decision: String
    public let updatedSampleCount: Int
    public let negativeCount: Int?
    public let prototypeUpdated: Bool

    enum CodingKeys: String, CodingKey {
        case personId = "person_id"
        case assetId = "asset_id"
        case decision
        case updatedSampleCount = "updated_sample_count"
        case negativeCount = "negative_count"
        case prototypeUpdated = "prototype_updated"
    }
}

public struct PeopleBatchUnassignItem: Codable, Sendable, Equatable {
    public let assetId: String
    public let faceOrdinal: Int?

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id"
        case faceOrdinal = "face_ordinal"
    }

    public init(assetId: String, faceOrdinal: Int? = nil) {
        self.assetId = assetId
        self.faceOrdinal = faceOrdinal
    }
}
