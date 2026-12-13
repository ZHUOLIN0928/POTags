import Foundation
import CoreLocation

/// 经纬度坐标系封装（可编码/跨 Actor 安全传递）
public struct GeoCoordinate: Codable, Sendable, Hashable {
    public let latitude: Double
    public let longitude: Double

    public init(latitude: Double, longitude: Double) {
        self.latitude = latitude
        self.longitude = longitude
    }

    public var isValid: Bool {
        latitude.isFinite && longitude.isFinite
            && abs(latitude) <= 90.0 && abs(longitude) <= 180.0
            && !(abs(latitude) < 0.0001 && abs(longitude) < 0.0001)
    }

    /// 约 1 km 网格缓存键（同一区域上千张照片仅需 1 次 Apple CLGeocoder 请求）
    public var gridKey: String {
        let latBin = Int((latitude * 100.0).rounded())
        let lonBin = Int((longitude * 100.0).rounded())
        return "\(latBin),\(lonBin)"
    }
}

/// 纯本地离线城市反查 + ISO 6709 视频 GPS 解析 + 自然语言多关键词分词器
public enum LocationGeoService {
    private struct CityAnchor {
        let label: String
        let aliases: String
        let lat: Double
        let lon: Double
        let radiusKm: Double
    }

    /// 即时离线反查城市/地区名称（零网络、亚微秒级，首扫即让自然语言地点搜索生效）
    public static func offlinePlaceName(latitude: Double, longitude: Double) -> String? {
        guard GeoCoordinate(latitude: latitude, longitude: longitude).isValid else { return nil }
        var bestLabel: String?
        var bestDist = Double.greatestFiniteMagnitude
        for anchor in cityAnchors {
            let d = haversineKm(lat1: latitude, lon1: longitude, lat2: anchor.lat, lon2: anchor.lon)
            if d <= anchor.radiusKm && d < bestDist {
                bestDist = d
                bestLabel = anchor.label
            }
        }
        return bestLabel
    }

    /// 根据已知地名补充中英双语搜索别名（如“澳门”同时可搜 `macau` / `macao`）
    public static func searchableAliases(forLocationLabel label: String) -> String {
        let lower = label.lowercased()
        for anchor in cityAnchors where lower.contains(anchor.label.lowercased()) || anchor.label.split(separator: " ").last.map({ lower.contains($0.lowercased()) }) == true {
            return anchor.aliases
        }
        return ""
    }

    /// 解析 QuickTime / MP4 ISO 6709 位置字符串（如 `+22.1987+113.5439+012.3/`）
    public static func parseISO6709(_ raw: String) -> GeoCoordinate? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "")
        guard s.count >= 6 else { return nil }
        var parts: [String] = []
        var current = ""
        for ch in s {
            if (ch == "+" || ch == "-") && !current.isEmpty {
                parts.append(current)
                current = String(ch)
            } else {
                current.append(ch)
            }
        }
        if !current.isEmpty { parts.append(current) }
        guard parts.count >= 2, let lat = Double(parts[0]), let lon = Double(parts[1]) else { return nil }
        let coord = GeoCoordinate(latitude: lat, longitude: lon)
        return coord.isValid ? coord : nil
    }

    /// 兼容解析旧版 `"22.199°N, 113.544°E"` 坐标文本
    public static func parseLegacyCoordinateLabel(_ raw: String?) -> GeoCoordinate? {
        guard let raw, raw.contains("°") else { return nil }
        let pieces = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        guard pieces.count == 2 else { return nil }
        func parsePart(_ p: String, negSuffix: String) -> Double? {
            let isNeg = p.uppercased().hasSuffix(negSuffix)
            let cleaned = p.filter { $0.isNumber || $0 == "." || $0 == "-" }
            guard let val = Double(cleaned) else { return nil }
            return isNeg ? -abs(val) : val
        }
        guard let lat = parsePart(pieces[0], negSuffix: "S"),
              let lon = parsePart(pieces[1], negSuffix: "W") else { return nil }
        let coord = GeoCoordinate(latitude: lat, longitude: lon)
        return coord.isValid ? coord : nil
    }

    /// 提取精简展示城市名（例如 `"中国 澳门特别行政区 路氹城"` -> `"澳门"`）
    public static func shortPlaceName(from label: String) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "未知地点" }
        let parts = trimmed.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let candidate = parts.count >= 2 ? parts.last ?? trimmed : trimmed
        let cleaned = candidate
            .replacingOccurrences(of: "特别行政区", with: "")
            .replacingOccurrences(of: "自治州", with: "")
            .replacingOccurrences(of: "自治区", with: "")
            .replacingOccurrences(of: "地区", with: "")
        if cleaned.count > 2 && cleaned.hasSuffix("市") {
            return String(cleaned.dropLast())
        }
        return cleaned.isEmpty ? trimmed : cleaned
    }

    /// 供照片墙/地图快速读取统一坐标（优先结构化经纬度，回退旧坐标字符串）
    public static func coordinate(for asset: AssetSummary) -> GeoCoordinate? {
        if let lat = asset.gpsLatitude, let lon = asset.gpsLongitude {
            let c = GeoCoordinate(latitude: lat, longitude: lon)
            if c.isValid { return c }
        }
        return parseLegacyCoordinateLabel(asset.locationLabel)
    }

    /// 自然语言 & 多关键词搜索拆分（支持 `"条纹 蓝色"`、`"在澳门拍的蓝色照片"`、`"珠海,海边"` 等）
    public static func extractSearchTerms(from rawQuery: String) -> [String] {
        let normalized = rawQuery
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty else { return [] }

        let sepSet = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ",，、+;/；|"))
        var rawPieces = normalized.components(separatedBy: sepSet).filter { !$0.isEmpty }
        if rawPieces.isEmpty { return [] }

        // 对中文自然语言短句做轻量地点与修饰词剥离（如 `"在澳门拍的蓝色照片"` -> `["澳门", "蓝色"]`）
        var expanded: [String] = []
        let fillerPhrases = [
            "拍摄的照片", "拍的照片", "拍的图片", "拍的视频", "拍摄的", "拍的",
            "的照片", "的图片", "的视频", "照片", "图片", "视频", "旅游", "旅行", "游玩",
            "地点", "位置", "附近", "里面", "那里"
        ]
        for piece in rawPieces {
            var cleaned = piece
            for filler in fillerPhrases where cleaned.count > filler.count {
                cleaned = cleaned.replacingOccurrences(of: filler, with: " ")
            }
            if cleaned.hasPrefix("在") || cleaned.hasPrefix("去") || cleaned.hasPrefix("到") {
                if cleaned.count >= 3 { cleaned.removeFirst() }
            }
            if cleaned.hasSuffix("的") || cleaned.hasSuffix("里") || cleaned.hasSuffix("拍") {
                if cleaned.count >= 3 { cleaned.removeLast() }
            }
            let sub = cleaned
                .components(separatedBy: CharacterSet.whitespacesAndNewlines)
                .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "的在去到里拍")) }
                .filter { !$0.isEmpty }
            if sub.isEmpty {
                expanded.append(piece)
            } else {
                expanded.append(contentsOf: sub)
            }
        }

        // 若整体短句包含已知地名且还有剩余修饰词，自动拆出地名与其余词（如 `"澳门夜景"` -> `["澳门", "夜景"]`）
        var finalTerms: [String] = []
        for term in expanded {
            if let split = splitLeadingCityKeyword(term) {
                finalTerms.append(split.0)
                if !split.1.isEmpty { finalTerms.append(split.1) }
            } else {
                finalTerms.append(term)
            }
        }
        var seen: Set<String> = []
        rawPieces = finalTerms.filter { !$0.isEmpty && seen.insert($0).inserted }
        return rawPieces.isEmpty ? [normalized] : rawPieces
    }

    private static func splitLeadingCityKeyword(_ term: String) -> (String, String)? {
        guard term.count >= 3 else { return nil }
        for kw in knownShortPlaceKeywords where term.hasPrefix(kw) && term.count > kw.count {
            let rest = String(term.dropFirst(kw.count)).trimmingCharacters(in: CharacterSet(charactersIn: "的里拍"))
            if !rest.isEmpty { return (kw, rest) }
        }
        return nil
    }

    private static let knownShortPlaceKeywords: [String] = [
        "澳门", "香港", "珠海", "深圳", "广州", "北京", "上海", "杭州", "成都", "重庆",
        "南京", "苏州", "厦门", "三亚", "西安", "武汉", "长沙", "青岛", "大连", "昆明",
        "大理", "丽江", "拉萨", "东京", "大阪", "京都", "首尔", "新加坡", "曼谷", "悉尼",
        "伦敦", "巴黎", "纽约", "旧金山", "洛杉矶", "台北", "佛山", "东莞", "中山", "惠州"
    ]

    private static func haversineKm(lat1: Double, lon1: Double, lat2: Double, lon2: Double) -> Double {
        let r = 6371.0
        let dLat = (lat2 - lat1) * .pi / 180.0
        let dLon = (lon2 - lon1) * .pi / 180.0
        let a = sin(dLat / 2) * sin(dLat / 2)
            + cos(lat1 * .pi / 180.0) * cos(lat2 * .pi / 180.0) * sin(dLon / 2) * sin(dLon / 2)
        return 2.0 * r * asin(sqrt(min(1.0, a)))
    }

    private static let cityAnchors: [CityAnchor] = [
        CityAnchor(label: "中国 北京市", aliases: "beijing peking 北京", lat: 39.9042, lon: 116.4074, radiusKm: 65),
        CityAnchor(label: "中国 上海市", aliases: "shanghai 上海", lat: 31.2304, lon: 121.4737, radiusKm: 55),
        CityAnchor(label: "中国 天津市", aliases: "tianjin 天津", lat: 39.3434, lon: 117.3616, radiusKm: 55),
        CityAnchor(label: "中国 重庆市", aliases: "chongqing 重庆", lat: 29.5630, lon: 106.5516, radiusKm: 70),
        CityAnchor(label: "中国 香港特别行政区", aliases: "hong kong hongkong hk 香港", lat: 22.3193, lon: 114.1694, radiusKm: 28),
        CityAnchor(label: "中国 澳门特别行政区", aliases: "macau macao mo 澳门 澳門", lat: 22.1987, lon: 113.5439, radiusKm: 12),
        CityAnchor(label: "中国 台湾 台北市", aliases: "taipei taiwan 台北 台湾", lat: 25.0330, lon: 121.5654, radiusKm: 45),
        CityAnchor(label: "中国 广东省 广州市", aliases: "guangzhou canton 广州 广东", lat: 23.1291, lon: 113.2644, radiusKm: 50),
        CityAnchor(label: "中国 广东省 深圳市", aliases: "shenzhen 深圳 广东", lat: 22.5431, lon: 114.0579, radiusKm: 42),
        CityAnchor(label: "中国 广东省 珠海市", aliases: "zhuhai 珠海 广东", lat: 22.2710, lon: 113.5767, radiusKm: 35),
        CityAnchor(label: "中国 广东省 中山市", aliases: "zhongshan 中山 广东", lat: 22.5176, lon: 113.3928, radiusKm: 32),
        CityAnchor(label: "中国 广东省 佛山市", aliases: "foshan 佛山 广东", lat: 23.0215, lon: 113.1214, radiusKm: 35),
        CityAnchor(label: "中国 广东省 东莞市", aliases: "dongguan 东莞 广东", lat: 23.0207, lon: 113.7518, radiusKm: 35),
        CityAnchor(label: "中国 广东省 江门市", aliases: "jiangmen 江门 广东", lat: 22.5787, lon: 113.0819, radiusKm: 45),
        CityAnchor(label: "中国 广东省 惠州市", aliases: "huizhou 惠州 广东", lat: 23.1118, lon: 114.4162, radiusKm: 55),
        CityAnchor(label: "中国 广东省 汕头市", aliases: "shantou 汕头 潮汕 广东", lat: 23.3541, lon: 116.6819, radiusKm: 45),
        CityAnchor(label: "中国 广东省 湛江市", aliases: "zhanjiang 湛江 广东", lat: 21.2707, lon: 110.3594, radiusKm: 55),
        CityAnchor(label: "中国 广东省 韶关市", aliases: "shaoguan 韶关 广东", lat: 24.8104, lon: 113.5975, radiusKm: 55),
        CityAnchor(label: "中国 广西 南宁市", aliases: "nanning guangxi 南宁 广西", lat: 22.8170, lon: 108.3665, radiusKm: 60),
        CityAnchor(label: "中国 广西 桂林市", aliases: "guilin 桂林 阳朔 广西", lat: 25.2736, lon: 110.2900, radiusKm: 65),
        CityAnchor(label: "中国 海南省 海口市", aliases: "haikou hainan 海口 海南", lat: 20.0440, lon: 110.1999, radiusKm: 50),
        CityAnchor(label: "中国 海南省 三亚市", aliases: "sanya hainan 三亚 海南", lat: 18.2528, lon: 109.5119, radiusKm: 55),
        CityAnchor(label: "中国 浙江省 杭州市", aliases: "hangzhou zhejiang 杭州 浙江", lat: 30.2741, lon: 120.1551, radiusKm: 55),
        CityAnchor(label: "中国 浙江省 宁波市", aliases: "ningbo 宁波 浙江", lat: 29.8683, lon: 121.5440, radiusKm: 50),
        CityAnchor(label: "中国 浙江省 温州市", aliases: "wenzhou 温州 浙江", lat: 28.0006, lon: 120.6721, radiusKm: 50),
        CityAnchor(label: "中国 江苏省 南京市", aliases: "nanjing jiangsu 南京 江苏", lat: 32.0603, lon: 118.7969, radiusKm: 55),
        CityAnchor(label: "中国 江苏省 苏州市", aliases: "suzhou 苏州 江苏", lat: 31.2989, lon: 120.5853, radiusKm: 45),
        CityAnchor(label: "中国 福建省 福州市", aliases: "fuzhou fujian 福州 福建", lat: 26.0745, lon: 119.2965, radiusKm: 55),
        CityAnchor(label: "中国 福建省 厦门市", aliases: "xiamen amoy 厦门 福建", lat: 24.4798, lon: 118.0894, radiusKm: 40),
        CityAnchor(label: "中国 福建省 泉州市", aliases: "quanzhou 泉州 福建", lat: 24.8741, lon: 118.6757, radiusKm: 45),
        CityAnchor(label: "中国 山东省 青岛市", aliases: "qingdao 青岛 山东", lat: 36.0671, lon: 120.3826, radiusKm: 55),
        CityAnchor(label: "中国 湖北省 武汉市", aliases: "wuhan hubei 武汉 湖北", lat: 30.5928, lon: 114.3055, radiusKm: 60),
        CityAnchor(label: "中国 湖南省 长沙市", aliases: "changsha hunan 长沙 湖南", lat: 28.2282, lon: 112.9388, radiusKm: 55),
        CityAnchor(label: "中国 河南省 郑州市", aliases: "zhengzhou henan 郑州 河南", lat: 34.7466, lon: 113.6254, radiusKm: 55),
        CityAnchor(label: "中国 辽宁省 大连市", aliases: "dalian 大连 辽宁", lat: 38.9140, lon: 121.6147, radiusKm: 55),
        CityAnchor(label: "中国 黑龙江省 哈尔滨市", aliases: "harbin 哈尔滨 黑龙江", lat: 45.8038, lon: 126.5349, radiusKm: 65),
        CityAnchor(label: "中国 四川省 成都市", aliases: "chengdu sichuan 成都 四川", lat: 30.5728, lon: 104.0668, radiusKm: 60),
        CityAnchor(label: "中国 云南省 昆明市", aliases: "kunming yunnan 昆明 云南", lat: 24.8801, lon: 102.8329, radiusKm: 60),
        CityAnchor(label: "中国 云南省 大理", aliases: "dali 大理 云南", lat: 25.6065, lon: 100.2676, radiusKm: 55),
        CityAnchor(label: "中国 云南省 丽江市", aliases: "lijiang 丽江 云南", lat: 26.8550, lon: 100.2278, radiusKm: 55),
        CityAnchor(label: "中国 西藏 拉萨市", aliases: "lhasa tibet 拉萨 西藏", lat: 29.6500, lon: 91.1000, radiusKm: 65),
        CityAnchor(label: "中国 陕西省 西安市", aliases: "xian shaanxi 西安 陕西", lat: 34.3416, lon: 108.9398, radiusKm: 60),
        CityAnchor(label: "中国 新疆 乌鲁木齐市", aliases: "urumqi xinjiang 乌鲁木齐 新疆", lat: 43.8256, lon: 87.6168, radiusKm: 65),
        CityAnchor(label: "日本 东京都", aliases: "tokyo japan 东京 日本", lat: 35.6762, lon: 139.6503, radiusKm: 55),
        CityAnchor(label: "日本 大阪府", aliases: "osaka japan 大阪 日本", lat: 34.6937, lon: 135.5023, radiusKm: 45),
        CityAnchor(label: "日本 京都府", aliases: "kyoto japan 京都 日本", lat: 35.0116, lon: 135.7681, radiusKm: 35),
        CityAnchor(label: "韩国 首尔市", aliases: "seoul korea 首尔 韩国", lat: 37.5665, lon: 126.9780, radiusKm: 50),
        CityAnchor(label: "新加坡", aliases: "singapore sg 新加坡", lat: 1.3521, lon: 103.8198, radiusKm: 30),
        CityAnchor(label: "泰国 曼谷", aliases: "bangkok thailand 曼谷 泰国", lat: 13.7563, lon: 100.5018, radiusKm: 55),
        CityAnchor(label: "马来西亚 吉隆坡", aliases: "kuala lumpur malaysia 吉隆坡 马来西亚", lat: 3.1390, lon: 101.6869, radiusKm: 45),
        CityAnchor(label: "澳大利亚 悉尼", aliases: "sydney australia 悉尼 澳大利亚", lat: -33.8688, lon: 151.2093, radiusKm: 60),
        CityAnchor(label: "英国 伦敦", aliases: "london uk 伦敦 英国", lat: 51.5074, lon: -0.1278, radiusKm: 55),
        CityAnchor(label: "法国 巴黎", aliases: "paris france 巴黎 法国", lat: 48.8566, lon: 2.3522, radiusKm: 55),
        CityAnchor(label: "美国 旧金山湾区", aliases: "san francisco sf bay area 旧金山 美国", lat: 37.7749, lon: -122.4194, radiusKm: 65),
        CityAnchor(label: "美国 洛杉矶", aliases: "los angeles la 洛杉矶 美国", lat: 34.0522, lon: -118.2437, radiusKm: 65),
        CityAnchor(label: "美国 纽约", aliases: "new york nyc 纽约 美国", lat: 40.7128, lon: -74.0060, radiusKm: 60),
    ]
}

/// 基于 Apple 官方 `CoreLocation` (`CLGeocoder`) 的网格级高精度逆地理编码与外置盘持久化缓存：
/// 将 ~1 km 内的照片聚合为单次 Apple 地图地名查询，精确解析到市/区/地标并写入 `<dbDir>/geo-place-cache-v1.json`。
public actor AppleGeoPlacemarkCache {
    private var cache: [String: String] = [:]
    private var fileURL: URL?
    private var isDirty: Bool = false

    public init() {}

    public func configure(directoryPath: String) {
        let std = POTagsDaemonPaths.standardizeDirectory(directoryPath)
        guard !std.isEmpty else { return }
        let url = URL(fileURLWithPath: std, isDirectory: true).appendingPathComponent("geo-place-cache-v1.json")
        if fileURL == url { return }
        fileURL = url
        isDirty = false
        if let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([String: String].self, from: data) {
            cache = decoded
        } else {
            cache = [:]
        }
    }

    public func cachedPlace(for coord: GeoCoordinate) -> String? {
        cache[coord.gridKey]
    }

    public func reverseGeocode(_ coord: GeoCoordinate) async -> String? {
        guard coord.isValid else { return nil }
        let key = coord.gridKey
        if let hit = cache[key] { return hit }

        let location = CLLocation(latitude: coord.latitude, longitude: coord.longitude)
        let geocoder = CLGeocoder()
        let locale = Locale(identifier: "zh_CN")
        do {
            let placemarks = try await geocoder.reverseGeocodeLocation(location, preferredLocale: locale)
            guard let pm = placemarks.first else { return nil }
            let formatted = Self.formatPlacemark(pm)
            guard !formatted.isEmpty else { return nil }
            cache[key] = formatted
            isDirty = true
            return formatted
        } catch {
            return nil
        }
    }

    public func flush() {
        guard isDirty, let url = fileURL else { return }
        isDirty = false
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: [.atomic])
    }

    private static func formatPlacemark(_ pm: CLPlacemark) -> String {
        var parts: [String] = []
        func appendUnique(_ raw: String?) {
            guard let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return }
            if !parts.contains(where: { $0.contains(s) || s.contains($0) }) {
                parts.append(s)
            }
        }
        appendUnique(pm.country)
        appendUnique(pm.administrativeArea)
        appendUnique(pm.locality)
        appendUnique(pm.subLocality)
        if parts.count < 4, let landmark = pm.areasOfInterest?.first ?? pm.name {
            // 跳过纯门牌号，仅保留有语义的地标/区域名
            if landmark.rangeOfCharacter(from: .letters) != nil || landmark.unicodeScalars.contains(where: { $0.value >= 0x4E00 }) {
                appendUnique(landmark)
            }
        }
        return parts.joined(separator: " ")
    }
}
