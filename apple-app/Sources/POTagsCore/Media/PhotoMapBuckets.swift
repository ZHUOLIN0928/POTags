/// Spatial binning shared by the photo map and its synthetic workload. Keep this
/// independent of MapKit, views, and file access so the hot path is testable.
package enum PhotoMapBuckets {
    package struct Cell: Hashable {
        package let row: Int
        package let column: Int
    }

    package struct Bucket<Item> {
        package private(set) var items: [Item] = []
        package private(set) var sumLat = 0.0
        package private(set) var sumLon = 0.0
        package private(set) var minLat = 90.0
        package private(set) var maxLat = -90.0
        package private(set) var minLon = 180.0
        package private(set) var maxLon = -180.0

        fileprivate mutating func append(_ item: Item, latitude: Double, longitude: Double) {
            items.append(item)
            sumLat += latitude
            sumLon += longitude
            minLat = min(minLat, latitude)
            maxLat = max(maxLat, latitude)
            minLon = min(minLon, longitude)
            maxLon = max(maxLon, longitude)
        }
    }

    package static func group<Item>(
        _ items: [Item],
        span: (latitude: Double, longitude: Double),
        center: (latitude: Double, longitude: Double)? = nil,
        coordinate: (Item) -> (Double, Double)
    ) -> [Cell: Bucket<Item>] {
        let cellLat = max(0.002, min(18.0, span.latitude / 7.5))
        let cellLon = max(0.002, min(24.0, span.longitude / 7.5))
        let cull = span.latitude < 60 && span.longitude < 90
        var buckets: [Cell: Bucket<Item>] = [:]
        buckets.reserveCapacity(48)
        for item in items {
            let (lat, lon) = coordinate(item)
            guard abs(lat) <= 90, abs(lon) <= 180 else { continue }
            if cull, let center {
                let distance = abs(lon - center.longitude)
                if abs(lat - center.latitude) > span.latitude * 0.75
                    || min(distance, 360 - distance) > span.longitude * 0.75 {
                    continue
                }
            }
            let cell = Cell(
                row: Int((lat / cellLat).rounded(.down)),
                column: Int((lon / cellLon).rounded(.down))
            )
            // Mutate through Dictionary's _modify accessor. Copying a bucket out
            // first would make Array copy its full buffer on every dense append.
            buckets[cell, default: Bucket()].append(item, latitude: lat, longitude: lon)
        }
        return buckets
    }
}
