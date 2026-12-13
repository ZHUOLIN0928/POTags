import Foundation

/// Same daemon API for the native catalog and a local mirror. Never infer
/// identity from a basename or send prototype IDs to the daemon.
public enum ExportSelection: Sendable {
    case assets([String])
    case originalPaths([String])
}

public struct ResumableExport: Identifiable, Decodable, Equatable, Sendable {
    public let id: String
    public let targetPath: String
    public let running: Bool
    public let total: Int
    public let done: Int
    public let offline: Int
    public let changed: Int
    public let conflict: Int
    public let failed: Int

    public var isComplete: Bool { !running && total > 0 && done == total }

    enum CodingKeys: String, CodingKey {
        case id = "export_id"
        case targetPath = "target_path"
        case running, total, done, offline, changed, conflict, failed
    }
}

public protocol ResumableExportClient: POTagsBackendClient {
    func startResumableExport(libraryId: String, selection: ExportSelection, targetPath: String) async throws -> String
    func listResumableExports(libraryId: String) async throws -> [ResumableExport]
    func resumeExport(libraryId: String, exportId: String) async throws
    func dismissExport(libraryId: String, exportId: String) async throws
}

extension UnixSocketRPCBackend: ResumableExportClient {
    private struct Start: Encodable, Sendable {
        let libraryId: String
        let targetPath: String
        let assetIds: [String]?
        let sourcePaths: [String]?

        enum CodingKeys: String, CodingKey {
            case libraryId = "library_id"
            case targetPath = "target_path"
            case assetIds = "asset_ids"
            case sourcePaths = "source_paths"
        }
    }

    private struct Receipt: Decodable, Sendable {
        let exportId: String
        enum CodingKeys: String, CodingKey { case exportId = "export_id" }
    }

    private struct Queue: Decodable, Sendable {
        let items: [ResumableExport]
    }

    public func startResumableExport(
        libraryId: String, selection: ExportSelection, targetPath: String
    ) async throws -> String {
        let params: Start
        switch selection {
        case let .assets(ids):
            params = Start(libraryId: libraryId, targetPath: targetPath, assetIds: ids, sourcePaths: nil)
        case let .originalPaths(paths):
            params = Start(libraryId: libraryId, targetPath: targetPath, assetIds: nil, sourcePaths: paths)
        }
        let receipt: Receipt = try await callRaw(methodName: "export.start_resumable", params: params)
        return receipt.exportId
    }

    public func listResumableExports(libraryId: String) async throws -> [ResumableExport] {
        let result: Queue = try await callRaw(methodName: "export.list_resumable", params: ["library_id": libraryId])
        return result.items
    }

    public func resumeExport(libraryId: String, exportId: String) async throws {
        let _: Receipt = try await callRaw(
            methodName: "export.resume", params: ["library_id": libraryId, "export_id": exportId]
        )
    }

    public func dismissExport(libraryId: String, exportId: String) async throws {
        let _: Receipt = try await callRaw(
            methodName: "export.dismiss", params: ["library_id": libraryId, "export_id": exportId]
        )
    }
}
