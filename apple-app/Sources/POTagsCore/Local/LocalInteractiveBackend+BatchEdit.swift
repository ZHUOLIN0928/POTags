import Foundation

public extension LocalInteractiveBackend {
    /// Apply only the changed field to the local mirror; never send the edit to potagsd twice.
    /// Offline changes made since a recorded batch must also survive a reverse.
    func mirrorManualBatch(
        _ changes: [String: ManualBatchChange], libraryId: String, tag: String?, reversing: Bool
    ) -> [String: AssetSummary] {
        guard currentLibraryMetadata().id == libraryId else { return [:] }
        var updated: [String: AssetSummary] = [:]
        for (id, change) in changes {
            guard var asset = assetsById[id] else { continue }
            if let tag {
                let payload = asset.signals?.first { $0.extractorName == "user_tags" }?.payloadJson?.objectValue
                let present = payload?["tags"]?.arrayValue?.contains(.string(tag)) == true
                if reversing && !present { continue }
                let action = change.afterValue == 1 ? "add" : (change.afterValue == -1 ? "reject" : "remove")
                _ = applyLocalUserTagAction(asset: &asset, payload: .object([
                    "action": .string(action), "tags": .array([.string(tag)])
                ]))
            } else {
                if reversing && asset.rating != change.beforeValue { continue }
                asset.rating = change.afterValue
                assetsById[id] = asset
            }
            updated[id] = asset
        }
        return updated
    }

    func restoreCachedRatings(_ ratings: [String: Int], libraryId: String) {
        guard currentLibraryMetadata().id == libraryId else { return }
        for (id, rating) in ratings where (0...5).contains(rating) {
            assetsById[id]?.rating = rating
        }
    }
}
