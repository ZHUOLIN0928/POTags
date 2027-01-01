/// Review suggestions only. Never alter the library, selection or original files.
public enum DuplicateReview {
    public static func kind(of payload: [String: JSONValue]?) -> String {
        // Prior releases also called close perceptual hashes "exact".
        guard payload?["duplicate_kind"]?.stringValue == "exact",
              payload?["match_basis"]?.stringValue == "verified_primary_blake3"
        else { return "near" }
        return "exact"
    }

    /// Require at least two online members from the same library/group and one keeper.
    /// Offline members or backend `group_size` > loaded online count do not block reviewing online items.
    public static func candidates(in members: [AssetSummary]) -> [String] {
        let onlineMembers = members.filter(\.isOnline)
        guard onlineMembers.count > 1, let first = onlineMembers.first else { return [] }
        var seen = Set<String>()
        var group: String?
        var declaredGroupSize: Int?
        var keeperCount = 0
        var review: [String] = []
        for asset in onlineMembers {
            guard asset.originLibraryId == first.originLibraryId,
                  seen.insert(asset.assetId).inserted,
                  let payload = asset.signals?.first(where: { $0.signalType == "phash" })?.payloadJson?.objectValue,
                  payload["is_duplicate"]?.boolValue == true,
                  let groupId = payload["group_id"]?.stringValue, !groupId.isEmpty,
                  group == nil || group == groupId,
                  let keep = payload["recommended_keep"]?.boolValue
            else { return [] }
            if case .number(let rawSize)? = payload["group_size"] {
                let size = Int(rawSize.rounded())
                guard size >= 2 else { return [] }
                if let declaredGroupSize {
                    guard declaredGroupSize == size else { return [] }
                } else {
                    declaredGroupSize = size
                }
            }
            group = groupId
            if keep {
                keeperCount += 1
            } else if !asset.isFavorite && asset.rating == 0 {
                review.append(asset.assetId)
            }
        }
        return keeperCount == 1 ? review : []
    }
}
