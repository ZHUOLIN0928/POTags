import Testing
@testable import POTagsCore

struct PhotoMapBucketsTests {
    @Test("Dense map cells preserve all entries in cover order", arguments: [5_000, 50_000])
    func denseCell(count: Int) throws {
        let ids = Array(0..<count)
        let clusters = PhotoMapBuckets.group(ids, span: (1.5, 1.5)) { _ in (31.125, 121.125) }
        #expect(clusters.count == 1)
        let cell = try #require(clusters.values.first)
        #expect(cell.items == ids)
        #expect(cell.sumLat / Double(count) == 31.125)
        #expect(cell.maxLon == cell.minLon)
    }

    @Test("Negative coordinates use floor; invalid points do not become pins")
    func negativeAndInvalid() {
        let coords = [(-0.1, -0.1), (0.1, 0.1), (0.01, 0.11), (91, 0), (0, Double.nan)]
        let clusters = PhotoMapBuckets.group(Array(coords.indices), span: (1.5, 1.5)) { coords[$0] }
        #expect(clusters.count == 2)
        #expect(clusters.values.contains { $0.items == [0] })
        #expect(clusters.values.contains { $0.items == [1, 2] && $0.minLat == 0.01 && $0.maxLon == 0.11 })
    }

    @Test("Viewport culling wraps at the international date line")
    func viewport() {
        let lon = [179.9, -179.9, 175.0, 0]
        let clusters = PhotoMapBuckets.group(lon, span: (1, 1), center: (35, 179.95)) { (35, $0) }
        #expect(clusters.values.flatMap(\.items).sorted() == [-179.9, 179.9])
    }
}
