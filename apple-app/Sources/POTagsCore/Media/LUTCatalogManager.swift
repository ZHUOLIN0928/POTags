import Foundation

// MARK: - Device LUT Pack Catalog & Local Discovered LUT Entries

public struct LUTDevicePack: Identifiable, Hashable, Sendable {
    public let id: String
    public let brand: String
    public let title: String
    public let logProfile: String
    public let matchKeywords: [String]
    public let githubSearchQuery: String
    public let curatedRawURLs: [String]

    public init(
        id: String,
        brand: String,
        title: String,
        logProfile: String,
        matchKeywords: [String],
        githubSearchQuery: String,
        curatedRawURLs: [String] = []
    ) {
        self.id = id
        self.brand = brand
        self.title = title
        self.logProfile = logProfile
        self.matchKeywords = matchKeywords
        self.githubSearchQuery = githubSearchQuery
        self.curatedRawURLs = curatedRawURLs
    }
}

public struct DiscoveredLUTItem: Identifiable, Hashable, Sendable, Codable {
    public let id: String
    public let name: String
    public let filePath: String
    public let devicePackId: String?
    public let sourceLabel: String

    public init(name: String, filePath: String, devicePackId: String?, sourceLabel: String) {
        let std = URL(fileURLWithPath: filePath).standardizedFileURL.path
        self.id = std
        self.name = name
        self.filePath = std
        self.devicePackId = devicePackId
        self.sourceLabel = sourceLabel
    }
}

/// 设备 LUT 资产目录、本机 `.cube` 自动发现与 GitHub 按需拉取管理器：
/// - 优先自动扫描本机与外置盘已存在的官方还原 LUT（如用户下载目录、剪映 LUT 目录等），零重复下载；
/// - 全部下载的 LUT 严格落盘于外置盘 `<externalModelDir>/luts/`，绝不占用内置 256GB SSD；
/// - 支持设置页勾选任意设备下载，亦支持检测到未知拍摄设备时主动查询 GitHub 并校验 `.cube` 合法性后自动入库。
public actor LUTCatalogManager {
    public static let builtInDevicePacks: [LUTDevicePack] = [
        LUTDevicePack(
            id: "apple-log",
            brand: "Apple",
            title: "iPhone Pro · Apple Log",
            logProfile: "Apple Log / Log 2 → Rec.709",
            matchKeywords: ["apple log 2", "applelog2", "apple log", "applelog", "iphone", "phantom neutral"],
            githubSearchQuery: "Apple Log Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "dji-pocket4",
            brand: "DJI",
            title: "DJI Osmo Pocket 4",
            logProfile: "D-Log → Rec.709",
            matchKeywords: ["pocket 4", "pocket4"],
            githubSearchQuery: "DJI Pocket 4 D-Log Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "dji-pocket3",
            brand: "DJI",
            title: "DJI Osmo Pocket 3",
            logProfile: "D-Log M → Rec.709",
            matchKeywords: ["pocket 3", "pocket3", "osmo pocket 3"],
            githubSearchQuery: "DJI Pocket 3 D-Log M Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "dji-action5",
            brand: "DJI",
            title: "DJI Osmo Action 5 Pro",
            logProfile: "D-Log M → Rec.709",
            matchKeywords: ["action 5", "action5"],
            githubSearchQuery: "DJI Action 5 Pro D-Log M Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "dji-action4",
            brand: "DJI",
            title: "DJI Osmo Action 4",
            logProfile: "D-Log M → Rec.709",
            matchKeywords: ["action 4", "action4"],
            githubSearchQuery: "DJI Action 4 D-Log M Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "sony-slog3",
            brand: "Sony",
            title: "Sony Alpha / FX · S-Log3",
            logProfile: "S-Log3 / S-Log2 → Rec.709",
            matchKeywords: ["sony", "slog3", "s-log3", "slog2", "s-log2", "s-log", "sgamut"],
            githubSearchQuery: "Sony S-Log3 Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "fujifilm-flog2",
            brand: "Fujifilm",
            title: "Fujifilm X / GFX · F-Log2",
            logProfile: "F-Log2 / F-Log → Rec.709",
            matchKeywords: ["fuji", "fujifilm", "f-log", "flog"],
            githubSearchQuery: "Fujifilm F-Log2 Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "canon-clog3",
            brand: "Canon",
            title: "Canon EOS R · C-Log3",
            logProfile: "C-Log3 / C-Log2 / C-Log → Rec.709",
            matchKeywords: ["canon", "c-log", "clog"],
            githubSearchQuery: "Canon C-Log3 Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "nikon-nlog",
            brand: "Nikon",
            title: "Nikon Z · N-Log",
            logProfile: "N-Log → Rec.709",
            matchKeywords: ["nikon", "n-log", "nlog"],
            githubSearchQuery: "Nikon N-Log Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "panasonic-vlog",
            brand: "Panasonic",
            title: "Panasonic Lumix · V-Log",
            logProfile: "V-Log → Rec.709",
            matchKeywords: ["panasonic", "lumix", "v-log", "vlog"],
            githubSearchQuery: "Panasonic V-Log Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "arri-logc",
            brand: "ARRI",
            title: "ARRI Alexa · LogC3 / LogC4",
            logProfile: "LogC3 / LogC4 → Rec.709",
            matchKeywords: ["arri", "logc4", "logc3", "logc", "log-c", "alexa"],
            githubSearchQuery: "ARRI LogC Rec709 cube LUT"
        ),
        LUTDevicePack(
            id: "red-log3g10",
            brand: "RED",
            title: "RED IPP2 · Log3G10",
            logProfile: "Log3G10 / RWG → Rec.709",
            matchKeywords: ["log3g10", "redwidegamut", "ipp2", "komodo", "v-raptor"],
            githubSearchQuery: "RED Log3G10 IPP2 Rec709 cube LUT"
        )
    ]

    private var discoveredLUTs: [DiscoveredLUTItem] = []
    private var attemptedGitHubQueries: Set<String> = []

    public init() {}

    public static func defaultExternalLUTDir(baseExtensionsDir: String) -> String {
        let base = baseExtensionsDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("POTags/Extensions").path ?? NSHomeDirectory()
        let root = base.isEmpty ? fallback : base
        return URL(fileURLWithPath: root, isDirectory: true).appendingPathComponent("luts", isDirectory: true).path
    }

    public static func defaultLocalDiscoveryRoots(externalLUTDir: String, extraDirs: [String]) -> [(path: String, label: String)] {
        let home = NSHomeDirectory()
        var candidates: [(String, String)] = [
            (externalLUTDir, "已下载 LUT 库"),
            ("\(home)/Downloads/LUTs", "下载目录 LUT"),
            ("\(home)/Movies/LUTs", "影片目录 LUT"),
            ("\(home)/Movies/JianyingPro/User Data/Resources/Lut", "剪映本地 LUT")
        ]
        for extra in extraDirs where !extra.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            candidates.append((extra, "自定义目录"))
        }
        var seen: Set<String> = []
        return candidates.filter { path, _ in
            let std = URL(fileURLWithPath: path).standardizedFileURL.path
            return FileManager.default.fileExists(atPath: std) && seen.insert(std).inserted
        }
    }

    /// 扫描本机及外置盘全部 `.cube` 文件并按设备归类（自动去重，不重复占用存储）
    public func scanLocalLUTs(externalLUTDir: String, extraDirs: [String] = []) -> [DiscoveredLUTItem] {
        let roots = Self.defaultLocalDiscoveryRoots(externalLUTDir: externalLUTDir, extraDirs: extraDirs)
        let fm = FileManager.default
        var items: [DiscoveredLUTItem] = []
        var seenFileNames: Set<String> = []

        for (rootPath, sourceLabel) in roots {
            let rootURL = URL(fileURLWithPath: rootPath, isDirectory: true)
            guard let enumerator = fm.enumerator(
                at: rootURL,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ) else { continue }

            for case let fileURL as URL in enumerator {
                guard fileURL.pathExtension.lowercased() == "cube" else { continue }
                let fileName = fileURL.deletingPathExtension().lastPathComponent
                let dedupKey = fileName.lowercased()
                if !seenFileNames.insert(dedupKey).inserted { continue }

                let combinedLower = "\(fileURL.deletingLastPathComponent().lastPathComponent) \(fileName)".lowercased()
                let packId = Self.inferDevicePackId(fromLowerPath: combinedLower)
                items.append(
                    DiscoveredLUTItem(
                        name: fileName,
                        filePath: fileURL.path,
                        devicePackId: packId,
                        sourceLabel: sourceLabel
                    )
                )
            }
        }

        items.sort { lhs, rhs in
            let lOfficial = lhs.name.lowercased().contains("rec709") || lhs.name.lowercased().contains("rec.709")
            let rOfficial = rhs.name.lowercased().contains("rec709") || rhs.name.lowercased().contains("rec.709")
            if lOfficial != rOfficial { return lOfficial }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
        discoveredLUTs = items
        return items
    }

    public func currentDiscoveredLUTs() -> [DiscoveredLUTItem] {
        discoveredLUTs
    }

    /// 查找媒体同目录的 Sidecar `.cube`（优先同名 `<stem>.cube`，其次同前缀或同目录 `.cube`）
    public func findSidecarLUT(forMediaPath filePath: String) -> (item: DiscoveredLUTItem, isExactStemMatch: Bool)? {
        let mediaURL = URL(fileURLWithPath: filePath).standardizedFileURL
        let dirURL = mediaURL.deletingLastPathComponent()
        let stem = mediaURL.deletingPathExtension().lastPathComponent.lowercased()
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        let cubes = entries
            .filter { $0.pathExtension.lowercased() == "cube" && fm.isReadableFile(atPath: $0.path) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        guard !cubes.isEmpty else { return nil }

        let toItem: (URL, String) -> DiscoveredLUTItem = { url, label in
            let name = url.deletingPathExtension().lastPathComponent
            let packId = Self.inferDevicePackId(fromLowerPath: name.lowercased())
            return DiscoveredLUTItem(name: name, filePath: url.path, devicePackId: packId, sourceLabel: label)
        }

        if let exact = cubes.first(where: { $0.deletingPathExtension().lastPathComponent.lowercased() == stem }) {
            return (toItem(exact, "同目录同名 Sidecar LUT"), true)
        }
        if !stem.isEmpty,
           let prefixed = cubes.first(where: {
               let cStem = $0.deletingPathExtension().lastPathComponent.lowercased()
               return cStem.hasPrefix(stem + "_") || cStem.hasPrefix(stem + "-") || cStem.hasPrefix(stem + " ")
           }) {
            return (toItem(prefixed, "同目录同名 Sidecar LUT"), true)
        }
        let preferredFolder = cubes.first(where: {
            let lower = $0.lastPathComponent.lowercased()
            return lower.contains("rec709") || lower.contains("rec.709") || lower.contains("neutral")
        }) ?? cubes[0]
        return (toItem(preferredFolder, "同目录 Sidecar LUT"), false)
    }

    /// 按拍摄设备与用户偏好自动匹配最佳还原 LUT
    public func matchBestLUT(
        for profile: DetectedMediaColorProfile,
        preferredByDevice: [String: String]
    ) -> DiscoveredLUTItem? {
        guard let deviceKey = profile.detectedDeviceKey else { return nil }
        if let preferredPath = preferredByDevice[deviceKey],
           let exact = discoveredLUTs.first(where: { $0.filePath == preferredPath }) {
            return exact
        }
        let candidates = discoveredLUTs.filter { $0.devicePackId == deviceKey }
        if let preferredRec709 = candidates.first(where: {
            let lower = $0.name.lowercased()
            return (lower.contains("rec709") || lower.contains("rec.709") || lower.contains("官方") || lower.contains("neutral"))
                && !lower.contains("vivid")
        }) {
            return preferredRec709
        }
        return candidates.first
    }

    /// 导入用户选中的本地 `.cube` 文件或目录到外置盘 LUT 库
    public func importLocalLUT(from sourcePath: String, into externalLUTDir: String) throws -> [DiscoveredLUTItem] {
        let fm = FileManager.default
        let targetDir = URL(fileURLWithPath: externalLUTDir, isDirectory: true).appendingPathComponent("imported", isDirectory: true)
        try fm.createDirectory(at: targetDir, withIntermediateDirectories: true)

        var sourceURLs: [URL] = []
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: sourcePath, isDirectory: &isDir) else {
            throw CubeLUTError.unreadableFile(sourcePath)
        }
        if isDir.boolValue {
            if let enumerator = fm.enumerator(at: URL(fileURLWithPath: sourcePath), includingPropertiesForKeys: nil) {
                for case let url as URL in enumerator where url.pathExtension.lowercased() == "cube" {
                    sourceURLs.append(url)
                }
            }
        } else if URL(fileURLWithPath: sourcePath).pathExtension.lowercased() == "cube" {
            sourceURLs.append(URL(fileURLWithPath: sourcePath))
        }

        var imported: [DiscoveredLUTItem] = []
        for url in sourceURLs {
            // 校验 .cube 格式合法后再拷入外置盘 LUT 库
            _ = try CubeLUTEngine.parseCubeFile(atPath: url.path)
            let dest = targetDir.appendingPathComponent(url.lastPathComponent)
            if fm.fileExists(atPath: dest.path) { try fm.removeItem(at: dest) }
            try fm.copyItem(at: url, to: dest)
            let name = dest.deletingPathExtension().lastPathComponent
            let packId = Self.inferDevicePackId(fromLowerPath: name.lowercased())
            imported.append(DiscoveredLUTItem(name: name, filePath: dest.path, devicePackId: packId, sourceLabel: "已导入 LUT"))
        }
        return imported
    }

    /// 主动从 GitHub 检索并下载指定设备/未知设备的 `.cube` 还原 LUT 至外置盘（强校验 3D `.cube` 合法性）
    public func fetchLUTFromGitHub(
        query rawQuery: String,
        packId: String,
        externalLUTDir: String,
        skipDedupe: Bool = false
    ) async throws -> DiscoveredLUTItem {
        let query = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else {
            throw CubeLUTError.invalidHeader("设备检索关键词为空")
        }
        if !skipDedupe {
            let dedupKey = "\(packId)::\(query.lowercased())"
            if attemptedGitHubQueries.contains(dedupKey) {
                throw CubeLUTError.invalidHeader("本会话已尝试过从 GitHub 拉取该设备 LUT")
            }
            attemptedGitHubQueries.insert(dedupKey)
        }

        let fm = FileManager.default
        let destDir = URL(fileURLWithPath: externalLUTDir, isDirectory: true).appendingPathComponent(packId, isDirectory: true)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        // 1. 检索 GitHub 公开 LUT 仓库
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let searchURL = URL(string: "https://api.github.com/search/repositories?q=\(encoded)&sort=stars&per_page=5") else {
            throw CubeLUTError.invalidHeader("GitHub 检索地址无效")
        }
        var req = URLRequest(url: searchURL)
        req.timeoutInterval = 12
        req.setValue("POTags-macOS/2.0", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")

        let (repoData, repoResp) = try await URLSession.shared.data(for: req)
        if let http = repoResp as? HTTPURLResponse, http.statusCode >= 400 {
            throw CubeLUTError.invalidHeader("GitHub API 返回 HTTP \(http.statusCode)")
        }

        guard let json = try? JSONSerialization.jsonObject(with: repoData) as? [String: Any],
              let repos = json["items"] as? [[String: Any]], !repos.isEmpty else {
            throw CubeLUTError.invalidHeader("未在 GitHub 找到与「\(query)」匹配的公开 LUT 仓库")
        }

        // 2. 遍历候选仓库目录树寻找匹配 `.cube` 文件并下载校验
        for repo in repos.prefix(4) {
            guard let fullName = repo["full_name"] as? String,
                  let branch = repo["default_branch"] as? String,
                  let treeURL = URL(string: "https://api.github.com/repos/\(fullName)/git/trees/\(branch)?recursive=1") else {
                continue
            }
            var treeReq = URLRequest(url: treeURL)
            treeReq.timeoutInterval = 10
            treeReq.setValue("POTags-macOS/2.0", forHTTPHeaderField: "User-Agent")
            guard let (treeData, treeResp) = try? await URLSession.shared.data(for: treeReq),
                  (treeResp as? HTTPURLResponse)?.statusCode == 200,
                  let treeJSON = try? JSONSerialization.jsonObject(with: treeData) as? [String: Any],
                  let entries = treeJSON["tree"] as? [[String: Any]] else {
                continue
            }

            let cubePaths = entries
                .compactMap { $0["path"] as? String }
                .filter { $0.lowercased().hasSuffix(".cube") }
                .sorted { lhs, rhs in
                    let lScore = Self.lutRelevanceScore(path: lhs, query: query)
                    let rScore = Self.lutRelevanceScore(path: rhs, query: query)
                    return lScore > rScore
                }

            for relPath in cubePaths.prefix(3) {
                guard let encodedRel = relPath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
                      let rawURL = URL(string: "https://raw.githubusercontent.com/\(fullName)/\(branch)/\(encodedRel)") else {
                    continue
                }
                var dlReq = URLRequest(url: rawURL)
                dlReq.timeoutInterval = 15
                dlReq.setValue("POTags-macOS/2.0", forHTTPHeaderField: "User-Agent")
                guard let (cubeBytes, dlResp) = try? await URLSession.shared.data(for: dlReq),
                      (dlResp as? HTTPURLResponse)?.statusCode == 200,
                      let cubeText = String(data: cubeBytes, encoding: .utf8),
                      (try? CubeLUTEngine.parseCubeString(cubeText)) != nil else {
                    continue
                }

                let fileName = URL(fileURLWithPath: relPath).lastPathComponent
                let destURL = destDir.appendingPathComponent(fileName)
                try cubeBytes.write(to: destURL, options: .atomic)
                let item = DiscoveredLUTItem(
                    name: destURL.deletingPathExtension().lastPathComponent,
                    filePath: destURL.path,
                    devicePackId: packId,
                    sourceLabel: "GitHub (\(fullName))"
                )
                discoveredLUTs.removeAll { $0.id == item.id }
                discoveredLUTs.insert(item, at: 0)
                return item
            }
        }

        throw CubeLUTError.invalidHeader("候选 GitHub 仓库中未找到合法的 3D .cube 文件")
    }

    public static func inferDevicePackId(fromLowerPath lower: String) -> String? {
        for pack in builtInDevicePacks {
            if pack.matchKeywords.contains(where: { lower.contains($0) }) {
                return pack.id
            }
        }
        return nil
    }

    private static func lutRelevanceScore(path: String, query: String) -> Int {
        let lower = path.lowercased()
        var score = 0
        if lower.contains("709") { score += 5 }
        if lower.contains("log") { score += 3 }
        for token in query.lowercased().split(whereSeparator: \.isWhitespace) where token.count >= 2 {
            if lower.contains(token) { score += 4 }
        }
        return score
    }
}
