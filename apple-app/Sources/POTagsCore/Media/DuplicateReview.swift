/// Review suggestions only. Never alter the library, selection or original files.
public enum DuplicateReview {
    public static func kind(of payload: [String: JSONValue]?) -> String {
        // Prior releases also called close perceptual hashes "exact".
        guard payload?["duplicate_kind"]?.stringValue == "exact",
              payload?["match_basis"]?.stringValue == "verified_primary_blake3"
        else { return "near" }
        return "exact"
    }

    /// Never guess a keeper based on sort order (e.g. a partial page or a stale cache).
    public static func candidates(in members: [AssetSummary]) -> [String] {
        guard members.count > 1, let first = members.first else { return [] }
        var seen = Set<String>()
        var group: String?
        var keeperCount = 0
        var review: [String] = []
        for asset in members {
            guard asset.originLibraryId == first.originLibraryId, asset.isOnline,
                  seen.insert(asset.assetId).inserted,
                  let payload = asset.signals?.first(where: { $0.signalType == "phash" })?.payloadJson?.objectValue,
                  payload["is_duplicate"]?.boolValue == true,
                  let groupId = payload["group_id"]?.stringValue, !groupId.isEmpty,
                  group == nil || group == groupId,
                  payload["group_size"] == .number(Double(members.count)),
                  let keep = payload["recommended_keep"]?.boolValue
            else { return [] }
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
