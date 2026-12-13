import Foundation

/// Optional v1 companion to the original 16-method contract. The server
/// computes all timestamps. Neither a replacement date nor a delta is writable.
package struct ClockRequest: Encodable, Sendable, Equatable {
    package enum Anchor: Encodable, Sendable, Equatable {
        case catalog(String)
        case local(path: String, byteSize: Int64)

        enum CodingKeys: String, CodingKey {
            case assetID = "asset_id", path, byteSize = "byte_size"
        }

        package func encode(to encoder: Encoder) throws {
            var box = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .catalog(let id): try box.encode(id, forKey: .assetID)
            case .local(let path, let size):
                try box.encode(path, forKey: .path)
                try box.encode(size, forKey: .byteSize)
            }
        }
    }

    package let libraryID: String
    package let reference: Anchor
    package let target: Anchor
    package let beforeMinutes: Int
    package let afterMinutes: Int
    package let utcOffsetMinutes: Int

    package init(libraryID: String, reference: Anchor, target: Anchor,
                 beforeMinutes: Int, afterMinutes: Int, utcOffsetMinutes: Int) {
        self.libraryID = libraryID
        self.reference = reference
        self.target = target
        self.beforeMinutes = beforeMinutes
        self.afterMinutes = afterMinutes
        self.utcOffsetMinutes = utcOffsetMinutes
    }

    enum CodingKeys: String, CodingKey {
        case libraryID = "library_id", reference, target
        case beforeMinutes = "before_minutes", afterMinutes = "after_minutes"
        case utcOffsetMinutes = "utc_offset_minutes"
    }
}

package struct ClockPreview: Decodable, Sendable {
    package struct Item: Decodable, Sendable, Identifiable {
        package let id: String
        package let name: String
        package let originalAt: String
        package let correctedAt: String
        enum CodingKeys: String, CodingKey {
            case id = "asset_id", name, originalAt = "original_at", correctedAt = "corrected_at"
        }
    }

    package let token: String
    package let offsetMS: Int
    package let targetID: String
    package let confirmDevice: Bool
    package let confirmZone: Bool
    package let referenceAt: String
    package let targetAt: String
    package let startAt: String
    package let endAt: String
    package let items: [Item]

    enum CodingKeys: String, CodingKey {
        case token, items, offsetMS = "offset_ms", targetID = "target_id"
        case confirmDevice = "needs_device_confirmation", confirmZone = "needs_zone_confirmation"
        case referenceAt = "reference_at", targetAt = "target_at", startAt = "start_at", endAt = "end_at"
    }
}

package struct ClockHistory: Decodable, Sendable {
    package struct Batch: Decodable, Identifiable, Sendable {
        package let id: String
        package let createdAt: String
        package let model: String
        package let offsetMS: Int
        package let count: Int

        enum CodingKeys: String, CodingKey {
            case id = "batch_id", createdAt = "created_at", model, offsetMS = "offset_ms", count
        }
    }

    package struct Change: Decodable, Sendable {
        let path: String
        let byteSize: Int64
        let capturedAt: String
        let model: String

        enum CodingKeys: String, CodingKey {
            case path, byteSize = "byte_size", capturedAt = "captured_at", model
        }
    }

    package let batches: [Batch]
    package let changes: [Change]
}

package struct ClockReceipt: Decodable, Sendable {
    package let batchID: String
    package let count: Int

    enum CodingKeys: String, CodingKey { case batchID = "batch_id", count }
}

package extension UnixSocketRPCBackend {
    func clockPreview(_ request: ClockRequest) async throws -> ClockPreview {
        try await callRaw(methodName: "clock.preview", params: request)
    }

    func clockApply(_ request: ClockRequest, token: String, selectedIDs: Set<String>,
                    confirmDevice: Bool, confirmZone: Bool) async throws -> ClockReceipt {
        struct Params: Encodable, Sendable {
            let request: ClockRequest
            let preview_token: String
            let asset_ids: [String]
            let confirm_device: Bool
            let confirm_timezone: Bool
        }
        let params = Params(request: request, preview_token: token, asset_ids: selectedIDs.sorted(),
                            confirm_device: confirmDevice, confirm_timezone: confirmZone)
        return try await callRaw(methodName: "clock.apply", params: params)
    }

    func clockHistory(libraryID: String, includeProjection: Bool = false) async throws -> ClockHistory {
        struct Params: Encodable, Sendable {
            let library_id: String
            let include_projection: Bool
        }
        let params = Params(library_id: libraryID, include_projection: includeProjection)
        return try await callRaw(methodName: "clock.history", params: params)
    }

    func clockUndo(libraryID: String, batchID: String) async throws -> ClockReceipt {
        try await callRaw(methodName: "clock.undo", params: ["library_id": libraryID, "batch_id": batchID])
    }
}
