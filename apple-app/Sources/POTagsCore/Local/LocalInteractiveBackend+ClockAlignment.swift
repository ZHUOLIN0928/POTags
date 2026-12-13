import Foundation

/// RFC3339 instants shared by the calendar projection and the local mirror.
/// Unzoned legacy catalog text is treated as floating UTC for range queries,
/// just like SQLite. Clock edits themselves are computed by the daemon only.
package enum CatalogTime {
    package static func instant(_ iso: String) -> Date? {
        let fractional = iso.contains(".")
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: fractional)
        if let date = try? style.parse(iso) { return date }
        guard iso.count >= 19 else { return nil }
        let date = iso.prefix(10).replacingOccurrences(of: ":", with: "-")
        let time = iso.dropFirst(11)
        return try? style.parse("\(date)T\(time)Z")
    }

    static func exifDate(_ text: String, offset: String) -> Date? {
        guard text.utf8.count == 19, offset.utf8.count == 6,
              offset.first == "+" || offset.first == "-" else { return nil }
        let day = text.prefix(10).replacingOccurrences(of: ":", with: "-")
        return try? Date.ISO8601FormatStyle().parse("\(day)T\(text.suffix(8))\(offset)")
    }

    static func isFloating(_ iso: String) -> Bool {
        iso.utf8.count >= 19 && iso.utf8.dropFirst(19).allSatisfy { $0 == 46 || (48...57).contains($0) }
    }

    /// Match LocalMediaScanner's local wall-time convention for an EXIF
    /// reference that didn't carry a zone, without shifting the reference itself.
    static func localProjection(_ iso: String, calendar: Calendar) -> String {
        guard isFloating(iso), let instant = instant(iso) else { return iso }
        var utc = calendar
        utc.timeZone = TimeZone(secondsFromGMT: 0) ?? calendar.timeZone
        let wall = utc.dateComponents([.year, .month, .day, .hour, .minute, .second, .nanosecond], from: instant)
        guard let local = calendar.date(from: wall) else { return iso }
        return Date.ISO8601FormatStyle(includingFractionalSeconds: true).format(local)
    }

    package static func monthKey(_ iso: String, calendar: Calendar) -> String {
        guard iso.utf8.count >= 7 else { return "unknown" }
        let prefix = String(iso.prefix(7))
        guard prefix.utf8.count == 7, prefix.utf8.dropFirst(4).first == 45 else { return "unknown" }
        // At most 26 hours between a source and display zone; dates in
        // the middle of a month need no parsing or calendar work.
        let day = Int(iso.dropFirst(8).prefix(2)) ?? 0
        guard day <= 2 || day >= 27, !isFloating(iso), let date = instant(iso) else { return prefix }
        let components = calendar.dateComponents([.year, .month], from: date)
        guard let year = components.year, let month = components.month else { return prefix }
        return String(format: "%04d-%02d", year, month)
    }
}

struct CaptureRange {
    private let lower: Date?
    private let upper: Date?
    private let upperExclusive: Bool
    private let valid: Bool

    init?(_ filters: SearchFilters?) {
        let start = filters?.dateFrom?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let end = filters?.dateTo?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !start.isEmpty || !end.isEmpty else { return nil }
        func parse(_ value: String) -> Date? {
            CatalogTime.instant(value.count == 10 ? value + "T00:00:00Z" : value)
        }
        let from = parse(start)
        let to = parse(end)
        lower = from
        upperExclusive = end.count == 10
        upper = end.count == 10 ? to?.addingTimeInterval(86_400) : to
        valid = (start.isEmpty || from != nil) && (end.isEmpty || to != nil)
    }

    func contains(_ iso: String) -> Bool {
        guard valid, let date = CatalogTime.instant(iso) else { return false }
        if let lower, date < lower { return false }
        if let upper { return upperExclusive ? date < upper : date <= upper }
        return true
    }
}

package extension LocalInteractiveBackend {
    /// Restore/remove corrections from an authoritative history snapshot, not
    /// incremental additions. Replaying this after a rescan never stacks deltas.
    @discardableResult
    func mirrorClockChanges(_ changes: [ClockHistory.Change], localID: String, dbDir: String) -> Bool {
        let meta = currentLibraryMetadata()
        guard meta.id == localID, meta.dbDir == dbDir else { return false }
        var byPath: [String: ClockHistory.Change] = [:]
        var ambiguous: Set<String> = []
        for change in changes {
            if byPath.updateValue(change, forKey: change.path) != nil {
                ambiguous.insert(change.path)
            }
        }

        let calendar = Calendar(identifier: .gregorian)
        var didChange = false
        for id in assetOrder {
            guard !vaultedAssetIds.contains(id), var asset = assetsById[id],
                  asset.originLibraryId == localID else { continue }
            if let path = assetFileURLById[id], let row = byPath[path], !ambiguous.contains(path),
               row.model == asset.cameraModel,
               row.byteSize == asset.files?.first(where: { $0.role == .primary })?.byteSize {
                let projected = CatalogTime.localProjection(row.capturedAt, calendar: calendar)
                guard asset.capturedAt != projected, let prior = asset.capturedAt else { continue }
                if asset.clockBaseline == nil { asset.clockBaseline = prior }
                asset.capturedAt = projected
            } else if let original = asset.clockBaseline {
                asset.capturedAt = original
                asset.clockBaseline = nil
            } else {
                continue
            }
            assetsById[id] = asset
            didChange = true
        }
        if didChange {
            // Decode once per row, not once per comparison. Stable order
            // preserves local tie-breaking when cameras capture the same instant.
            var dates: [String: Date] = [:]
            dates.reserveCapacity(assetOrder.count)
            for id in assetOrder {
                guard let item = assetsById[id] else { continue }
                dates[id] = CatalogTime.instant(item.capturedAt ?? item.importedAt)
            }
            assetOrder.sort { dates[$0, default: .distantPast] > dates[$1, default: .distantPast] }
        }
        return didChange
    }
}
