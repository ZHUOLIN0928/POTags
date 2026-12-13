import Foundation
import Observation
import POTagsCore

/// Sheet-scoped status for both sidebar and details. A slow or disconnected
/// volume must not block SwiftUI layout or the first results for other volumes.
@MainActor
@Observable
final class LibraryHealthSnapshot {
    struct Request: Equatable {
        let paths: [String]
        let refreshID: Int
    }

    private(set) var statuses: [String: LibraryHealthStatus] = [:]

    func refresh(_ request: Request) async {
        guard !Task.isCancelled else { return }
        statuses.removeAll(keepingCapacity: true)
        var paths = request.paths.makeIterator()
        await withTaskGroup(of: (String, LibraryHealthStatus).self) { group in
            // Cap outstanding filesystem operations, including for larger registries.
            for _ in 0..<3 {
                guard let path = paths.next() else { break }
                group.addTask { await Self.check(path) }
            }
            for await (path, status) in group {
                guard !Task.isCancelled else {
                    group.cancelAll()
                    return
                }
                statuses[path] = status
                if let next = paths.next() {
                    group.addTask { await Self.check(next) }
                }
            }
        }
    }

    private nonisolated static func check(_ path: String) async -> (String, LibraryHealthStatus) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: (path, LibraryDirectoryInspector.evaluateHealth(forDbDir: path)))
            }
        }
    }

    /// SQLite inspection and mount tests may block on disconnected volumes.
    /// The caller deals only in immutable values and checks the source again.
    nonisolated static func inspectRoots(
        directory: String, live: [WatchRootInfo], cached: [String]
    ) async -> [WatchRootInfo] {
        guard !Task.isCancelled else { return [] }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                if let inspected = LibraryDirectoryInspector.inspectReadOnly(dbDir: directory), !inspected.roots.isEmpty {
                    continuation.resume(returning: inspected.roots)
                } else if !live.isEmpty {
                    continuation.resume(returning: live)
                } else {
                    let roots = cached.map { path in
                        var isDir: ObjCBool = false
                        let online = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
                        return WatchRootInfo(
                            rootId: "cached-\(path.hashValue)",
                            originLibraryId: "",
                            displayName: URL(fileURLWithPath: path, isDirectory: true).lastPathComponent,
                            absPath: path,
                            isOnline: online,
                            assetCount: 0,
                            autoIngestNew: true
                        )
                    }
                    continuation.resume(returning: roots)
                }
            }
        }
    }
}
