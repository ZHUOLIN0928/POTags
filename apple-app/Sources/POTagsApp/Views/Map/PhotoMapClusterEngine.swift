import Foundation
import MapKit
import POTagsCore

/// 地图聚合簇模型：按当前可视缩放跨度将数万张带 GPS 照片快速聚合成 15–40 枚苹果照片风格缩略图钉
struct PhotoMapCluster: Identifiable {
    typealias Entry = PlacesIndexState.GeotaggedItem

    let id: String
    let coordinate: CLLocationCoordinate2D
    let entries: [Entry]
    let placeTitle: String
    let latSpan: Double
    let lonSpan: Double

    var count: Int { entries.count }
    var cover: Entry { entries[0] }

    // City selections and zoomed-in pins do not necessarily correspond to
    // one currently visible cell. Keep the tray open with fresh asset records.
    func refreshed(from source: [Entry]) -> PhotoMapCluster? {
        let selected = Set(entries.lazy.map(\.id))
        let fresh = source.filter { selected.contains($0.id) }
        guard !fresh.isEmpty else { return nil }
        return PhotoMapCluster(id: id, coordinate: coordinate, entries: fresh,
                               placeTitle: placeTitle, latSpan: latSpan, lonSpan: lonSpan)
    }
}

enum PhotoMapClusterEngine {
    /// 按当前视野分桶，按数量和坐标稳定排序。
    static func cluster(
        entries: [PhotoMapCluster.Entry],
        span: MKCoordinateSpan,
        visibleRegion: MKCoordinateRegion? = nil
    ) -> [PhotoMapCluster] {
        guard !entries.isEmpty else { return [] }
        let center = visibleRegion.map { ($0.center.latitude, $0.center.longitude) }
        let buckets = PhotoMapBuckets.group(
            entries,
            span: (span.latitudeDelta, span.longitudeDelta),
            center: center
        ) { ($0.coord.latitude, $0.coord.longitude) }

        return buckets.map { key, b in
            let n = Double(b.items.count)
            let center = CLLocationCoordinate2D(latitude: b.sumLat / n, longitude: b.sumLon / n)
            let rawLabel = b.items.first(where: { $0.asset.locationLabel != nil && !($0.asset.locationLabel?.contains("°") == true) })?.asset.locationLabel
                ?? LocationGeoService.offlinePlaceName(latitude: center.latitude, longitude: center.longitude)
            let title = rawLabel.map { LocationGeoService.shortPlaceName(from: $0) } ?? "拍摄地"
            return PhotoMapCluster(
                id: "\(key.row):\(key.column)-\(b.items[0].id)",
                coordinate: center,
                entries: b.items,
                placeTitle: title,
                latSpan: max(0, b.maxLat - b.minLat),
                lonSpan: max(0, b.maxLon - b.minLon)
            )
        }
        .sorted { $0.count == $1.count ? $0.id < $1.id : $0.count > $1.count }
    }

    /// 计算能够完整框住所有含定位照片的 Apple MapKit 初始相机区域
    static func boundingRegion(for entries: [PhotoMapCluster.Entry]) -> MKCoordinateRegion {
        guard !entries.isEmpty else {
            return MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: 23.13, longitude: 113.26),
                span: MKCoordinateSpan(latitudeDelta: 18, longitudeDelta: 18)
            )
        }
        var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0
        for e in entries {
            minLat = min(minLat, e.coord.latitude)
            maxLat = max(maxLat, e.coord.latitude)
            minLon = min(minLon, e.coord.longitude)
            maxLon = max(maxLon, e.coord.longitude)
        }
        let center = CLLocationCoordinate2D(latitude: (minLat + maxLat) / 2.0, longitude: (minLon + maxLon) / 2.0)
        let latDelta = max(0.08, min(140.0, (maxLat - minLat) * 1.35))
        let lonDelta = max(0.08, min(220.0, (maxLon - minLon) * 1.35))
        return MKCoordinateRegion(center: center, span: MKCoordinateSpan(latitudeDelta: latDelta, longitudeDelta: lonDelta))
    }
}
