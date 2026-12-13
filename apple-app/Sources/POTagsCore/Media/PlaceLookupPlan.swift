/// Split cache hits and missing ~1 km cells on the cache actor, not on
/// MainActor. Only the most populated 80 missing cells need a live request.
package struct PlaceLookupPlan: Sendable {
    package struct Cell: Sendable {
        package let coordinate: GeoCoordinate
        package fileprivate(set) var ids: [String] = []
    }

    package let cached: [String: String]
    package let pending: [Cell]
}

extension AppleGeoPlacemarkCache {
    package func prepareLookup<Item: Sendable>(
        for items: [Item],
        extract: @Sendable (Item) -> (String, GeoCoordinate)
    ) -> PlaceLookupPlan? {
        var cells: [String: PlaceLookupPlan.Cell] = [:]
        for item in items {
            guard !Task.isCancelled else { return nil }
            let (id, coordinate) = extract(item)
            guard coordinate.isValid else { continue }
            // In-place mutation avoids copying every previous ID when many
            // photos share a location (holidays, home, or a long burst).
            cells[coordinate.gridKey, default: .init(coordinate: coordinate)].ids.append(id)
        }
        var pending: [PlaceLookupPlan.Cell] = []
        var cached: [String: String] = [:]
        for cell in cells.values {
            guard !Task.isCancelled else { return nil }
            if let name = cachedPlace(for: cell.coordinate) {
                for id in cell.ids { cached[id] = name }
            } else {
                pending.append(cell)
            }
        }
        pending.sort {
            if $0.ids.count != $1.ids.count { return $0.ids.count > $1.ids.count }
            return $0.ids[0] < $1.ids[0]
        }
        return PlaceLookupPlan(cached: cached, pending: Array(pending.prefix(80)))
    }
}

extension AssetSummary {
    /// Some older libraries only carry GPS in a display string. Keep that
    /// position before replacing the string, or the next rebuild drops the pin.
    package mutating func setResolvedPlace(_ name: String) {
        if locationLabel?.contains("°") == true, let coord = LocationGeoService.coordinate(for: self) {
            gpsLatitude = coord.latitude
            gpsLongitude = coord.longitude
        }
        locationLabel = name
    }
}
