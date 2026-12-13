import Foundation

/// An edit addresses daemon IDs or unambiguous absolute primary paths, never filenames.
public enum ManualBatchTargets: Sendable {
    case assetIds([String])
    case paths([String])
}

public enum ManualBatchAction: Sendable {
    case addTag(String)
    case rate(Int)
}

public struct ManualBatchChange: Decodable, Sendable {
    public let assetId: String
    public let paths: [String]
    public let beforeValue: Int
    public let afterValue: Int

    enum CodingKeys: String, CodingKey {
        case assetId = "asset_id", paths
        case beforeValue = "before_value", afterValue = "after_value"
    }
}

public struct ManualBatchResult: Decodable, Sendable {
    public let batchId: String?
    public let tag: String?
    public let changes: [ManualBatchChange]
    public let skipped: Int
    public let prototype: JSONValue?

    enum CodingKeys: String, CodingKey {
        case batchId = "batch_id", tag, changes, skipped, prototype
    }
}

public struct ManualBatchPreview: Decodable, Sendable, Identifiable {
    public let id: String
    public let createdAt: String
    public let tag: String?
    public let afterValue: Int
    public let total: Int
    public let eligible: Int
    public let sample: String?
    public let restoreCounts: [String: Int]

    enum CodingKeys: String, CodingKey {
        case id = "batch_id", createdAt = "created_at", afterValue = "after_value"
        case tag, total, eligible, sample, restoreCounts = "restore_counts"
    }
}

private struct BatchHistory: Decodable, Sendable {
    let items: [ManualBatchPreview]
}

public extension UnixSocketRPCBackend {
    func editBatch(
        libraryId: String, targets: ManualBatchTargets, action: ManualBatchAction
    ) async throws -> ManualBatchResult {
        var params: [String: JSONValue] = ["library_id": .string(libraryId)]
        switch targets {
        case .assetIds(let ids): params["asset_ids"] = .array(ids.map(JSONValue.string))
        case .paths(let paths): params["paths"] = .array(paths.map(JSONValue.string))
        }
        switch action {
        case .rate(let stars): params["rating"] = .number(Double(stars))
        case .addTag(let tag): params["tag"] = .string(tag)
        }
        return try await callRaw(methodName: "assets.batch_edit", params: params)
    }

    func previewBatchUndo(libraryId: String) async throws -> [ManualBatchPreview] {
        let result: BatchHistory = try await callRaw(
            methodName: "assets.batch_undo_preview", params: ["library_id": libraryId]
        )
        return result.items
    }

    func undoBatch(libraryId: String, batchId: String) async throws -> ManualBatchResult {
        try await callRaw(
            methodName: "assets.batch_undo", params: ["library_id": libraryId, "batch_id": batchId]
        )
    }
}
