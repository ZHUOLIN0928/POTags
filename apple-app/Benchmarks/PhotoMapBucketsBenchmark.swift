// Run from apple-app:
// swiftc -O -package-name POTagsAppleApp Sources/POTagsCore/Media/PhotoMapBuckets.swift Benchmarks/PhotoMapBucketsBenchmark.swift -o /tmp/potags-map && /tmp/potags-map
// Synthetic binning only. No files, databases, MapKit rendering or UI frame claims.
import Foundation

@main
enum PhotoMapBucketsBenchmark {
    struct Point: Equatable {
        let id: Int
        let lat: Double
        let lon: Double
    }

    // Reproduce the previous value-copy writeback loop with the same cell sizes.
    // Including the bounds/centroids in the digest keeps both workloads comparable.
    struct OldBucket {
        var items = [Point]()
        var sumLat = 0.0, sumLon = 0.0
        var minLat = 90.0, maxLat = -90.0, minLon = 180.0, maxLon = -180.0
    }

    struct Result: Equatable {
        let count: Int
        let centerSum: Double
        let spanSum: Double
        let last: Int
    }

    static func original(_ points: [Point]) -> [Result] {
        var buckets = [String: OldBucket]()
        buckets.reserveCapacity(48)
        for p in points {
            let key = "\(Int(floor(p.lat / 0.2))):\(Int(floor(p.lon / 0.2)))"
            var b = buckets[key] ?? OldBucket()
            b.items.append(p)
            b.sumLat += p.lat
            b.sumLon += p.lon
            b.minLat = min(b.minLat, p.lat)
            b.maxLat = max(b.maxLat, p.lat)
            b.minLon = min(b.minLon, p.lon)
            b.maxLon = max(b.maxLon, p.lon)
            buckets[key] = b
        }
        return buckets.values.map { b in
            Result(count: b.items.count, centerSum: b.sumLat + b.sumLon,
                   spanSum: (b.maxLat - b.minLat) + (b.maxLon - b.minLon), last: b.items.last!.id)
        }.sorted { $0.last < $1.last }
    }

    static func optimized(_ points: [Point]) -> [Result] {
        let buckets = PhotoMapBuckets.group(points, span: (1.5, 1.5)) { ($0.lat, $0.lon) }
        return buckets.values.map { b in
            Result(count: b.items.count, centerSum: b.sumLat + b.sumLon,
                   spanSum: (b.maxLat - b.minLat) + (b.maxLon - b.minLon), last: b.items.last!.id)
        }.sorted { $0.last < $1.last }
    }

    static func measure(_ work: () -> [Result]) -> (ms: Double, results: [Result]) {
        let start = DispatchTime.now().uptimeNanoseconds
        let results = work()
        return (Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000, results)
    }

    static func main() {
        for count in [5_000, 50_000] {
            for dense in [false, true] {
                var points = [Point]()
                for i in 0..<count {
                    let lat = 31.01 + Double(i % 7) * (dense ? 0.001 : 0.2)
                    let lon = 121.01 + Double((i / 7) % 7) * (dense ? 0.001 : 0.2)
                    points.append(Point(id: i, lat: lat, lon: lon))
                }
                var before = [Double](), after = [Double]()
                for _ in 0..<3 {
                    let old = measure { original(points) }
                    let new = measure { optimized(points) }
                    precondition(old.results == new.results && new.results.reduce(0) { $0 + $1.count } == count)
                    before.append(old.ms)
                    after.append(new.ms)
                }
                let label = dense ? "one cell" : "49 cells"
                print("\(count) \(label) median of 3, ms: \(before.sorted()[1]) -> \(after.sorted()[1])")
            }
        }
    }
}
