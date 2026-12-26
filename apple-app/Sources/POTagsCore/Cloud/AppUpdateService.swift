import Foundation

public enum AppUpdateError: LocalizedError, Sendable {
    case invalidEndpointURL
    case insecureDownloadURL
    case unsignedRelease
    case invalidServerResponse(Int)
    case notRunningFromAppBundle
    case archiveExtractionFailed(String)
    case missingAppExecutable
    case quarantineStripFailed(String)
    case helperLaunchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidEndpointURL: return "更新服务地址无效。"
        case .insecureDownloadURL: return "更新包下载地址必须使用 HTTPS。"
        case .unsignedRelease: return "该版本缺少 Ed25519 数字签名，暂不支持自动安装。"
        case .invalidServerResponse(let code): return "更新服务返回异常状态（HTTP \(code)）。"
        case .notRunningFromAppBundle: return "当前不是从 .app 应用包运行，请下载正式安装包手动替换。"
        case .archiveExtractionFailed(let detail): return "解压更新包失败：\(detail)"
        case .missingAppExecutable: return "更新包内未找到可执行文件 POTags.app/Contents/MacOS/POTagsApp。"
        case .quarantineStripFailed(let detail): return "清理更新包隔离属性失败：\(detail)"
        case .helperLaunchFailed(let detail): return "启动自更新辅助进程失败：\(detail)"
        }
    }
}

public enum AppUpdateService {
    public static func fetchManifest(
        endpointURL: String = CloudServiceConfig.defaultEndpointURL,
        channel: UpdateChannel = .stable,
        session: URLSession = .shared
    ) async throws -> CloudManifestResponse {
        let trimmedBase = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = trimmedBase.hasSuffix("/") ? String(trimmedBase.dropLast()) : trimmedBase
        if let manifestURL = URL(string: "\(base)/v1/manifest.json?channel=\(channel.rawValue)") {
            do {
                var request = URLRequest(url: manifestURL)
                request.timeoutInterval = 12
                request.cachePolicy = .reloadIgnoringLocalCacheData
                let (data, response) = try await session.data(for: request)
                if let http = response as? HTTPURLResponse {
                    if (200...299).contains(http.statusCode) {
                        return try JSONDecoder().decode(CloudManifestResponse.self, from: data)
                    }
                    NSLog("[AppUpdateService] Primary manifest returned HTTP %d; falling back to GitHub Releases", http.statusCode)
                } else {
                    NSLog("[AppUpdateService] Primary manifest returned non-HTTP response; falling back to GitHub Releases")
                }
            } catch {
                NSLog("[AppUpdateService] Primary manifest failed (%@); falling back to GitHub Releases", error.localizedDescription)
            }
        } else {
            NSLog("[AppUpdateService] Invalid primary manifest URL for base %@; falling back to GitHub Releases", base)
        }
        return try await fetchGitHubFallbackManifest(session: session)
    }

    private struct GitHubReleaseDTO: Decodable {
        let tagName: String
        let body: String?
        let publishedAt: String?
        let assets: [GitHubAssetDTO]

        enum CodingKeys: String, CodingKey {
            case tagName = "tag_name"
            case body
            case publishedAt = "published_at"
            case assets
        }
    }

    private struct GitHubAssetDTO: Decodable {
        let name: String
        let size: Int64
        let browserDownloadUrl: String

        enum CodingKeys: String, CodingKey {
            case name, size
            case browserDownloadUrl = "browser_download_url"
        }
    }

    private static func fetchGitHubFallbackManifest(session: URLSession) async throws -> CloudManifestResponse {
        guard let url = URL(string: "https://api.github.com/repos/\(CloudServiceConfig.githubRepo)/releases/latest") else {
            throw AppUpdateError.invalidEndpointURL
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw AppUpdateError.invalidServerResponse(-1)
        }
        guard (200...299).contains(http.statusCode) else {
            throw AppUpdateError.invalidServerResponse(http.statusCode)
        }
        let dto = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        if let metaAsset = dto.assets.first(where: { $0.name == "POTags-release-meta.json" }),
           let metaURL = URL(string: metaAsset.browserDownloadUrl),
           metaURL.scheme?.lowercased() == "https" {
            var metaReq = URLRequest(url: metaURL)
            metaReq.timeoutInterval = 10
            if let (metaData, metaResp) = try? await session.data(for: metaReq),
               let metaHttp = metaResp as? HTTPURLResponse,
               (200...299).contains(metaHttp.statusCode),
               let parsed = try? JSONDecoder().decode(ReleaseUpdateInfo.self, from: metaData),
               isValidSignedRelease(parsed) {
                return CloudManifestResponse(schemaVersion: 1, latestRelease: parsed, announcements: [])
            }
        }
        NSLog("[AppUpdateService] GitHub release %@ lacks valid signed POTags-release-meta.json; ignoring unsigned release", dto.tagName)
        return CloudManifestResponse(schemaVersion: 1, latestRelease: nil, announcements: [])
    }

    static func isValidSignedRelease(_ release: ReleaseUpdateInfo) -> Bool {
        let sig = release.ed25519Sig.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sig.isEmpty else { return false }
        let hex = release.sha256.trimmingCharacters(in: .whitespacesAndNewlines)
        guard hex.count == 64,
              hex.unicodeScalars.allSatisfy({
                  ("0"..."9").contains($0) || ("a"..."f").contains($0) || ("A"..."F").contains($0)
              }) else {
            return false
        }
        return true
    }

    public static func filterAnnouncements(
        _ announcements: [RemoteAnnouncement],
        currentVersion: String = CloudServiceConfig.currentAppVersion,
        dismissedIds: Set<String> = [],
        now: Date = Date()
    ) -> [RemoteAnnouncement] {
        let current = SemVer(string: currentVersion)
        let filtered = announcements.filter { notice in
            if dismissedIds.contains(notice.id) { return false }

            if let expiresRaw = notice.expiresAt, !expiresRaw.isEmpty,
               let expiresDate = parseISO8601Date(expiresRaw), expiresDate <= now {
                return false
            }

            if let minRaw = notice.minVersion, !minRaw.isEmpty,
               let minVer = SemVer(string: minRaw), let cur = current, cur < minVer {
                return false
            }

            if let maxRaw = notice.maxVersion, !maxRaw.isEmpty,
               let maxVer = SemVer(string: maxRaw), let cur = current, cur > maxVer {
                return false
            }
            return true
        }

        return filtered.sorted { lhs, rhs in
            let lRank = severityRank(lhs.severity)
            let rRank = severityRank(rhs.severity)
            if lRank != rRank { return lRank > rRank }
            return (lhs.createdAt ?? "") > (rhs.createdAt ?? "")
        }
    }

    public static func isUpdateAvailable(
        _ release: ReleaseUpdateInfo,
        currentVersion: String = CloudServiceConfig.currentAppVersion,
        skippedVersion: String = "",
        channel: UpdateChannel = .stable,
        osVersion: String = currentOSVersionString()
    ) -> Bool {
        guard let releaseVer = SemVer(string: release.version),
              let currentVer = SemVer(string: currentVersion),
              releaseVer > currentVer else {
            return false
        }
        if channel == .stable {
            let isBetaRelease = !releaseVer.prerelease.isEmpty || release.channel?.lowercased() == UpdateChannel.beta.rawValue
            if isBetaRelease { return false }
        }
        if !skippedVersion.isEmpty,
           let skippedVer = SemVer(string: skippedVersion),
           skippedVer == releaseVer {
            return false
        }
        if let minMac = release.minMacos, !minMac.isEmpty,
           let minMacVer = SemVer(string: minMac),
           let currentMacVer = SemVer(string: osVersion),
           currentMacVer < minMacVer {
            return false
        }
        return true
    }

    public static func downloadAndVerifyUpdate(
        _ release: ReleaseUpdateInfo,
        publicKeyBase64: String = CloudServiceConfig.releasePublicKeyBase64,
        onProgress: @escaping @Sendable (Double) -> Void
    ) async throws -> URL {
        guard !release.ed25519Sig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw AppUpdateError.unsignedRelease
        }
        guard let downloadURL = URL(string: release.downloadUrl),
              downloadURL.scheme?.lowercased() == "https" else {
            throw AppUpdateError.insecureDownloadURL
        }

        let destinationURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("potags-update-\(UUID().uuidString).zip")

        let downloader = ArchiveDownloadRunner(onProgress: onProgress)
        let tempFileURL = try await downloader.download(from: downloadURL)
        defer { try? FileManager.default.removeItem(at: tempFileURL) }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            try FileManager.default.removeItem(at: destinationURL)
        }
        try FileManager.default.moveItem(at: tempFileURL, to: destinationURL)

        do {
            try ReleaseSignatureVerifier.verifyFile(
                at: destinationURL,
                against: release,
                publicKeyBase64: publicKeyBase64
            )
            return destinationURL
        } catch {
            try? FileManager.default.removeItem(at: destinationURL)
            throw error
        }
    }

    public static func installVerifiedArchiveAndRelaunch(
        archiveURL: URL,
        currentBundleURL: URL = Bundle.main.bundleURL,
        managedDaemonPID: Int32? = nil,
        onWillTerminate: () -> Void
    ) throws {
        let targetAppURL = currentBundleURL.standardizedFileURL
        guard targetAppURL.pathExtension.lowercased() == "app" else {
            throw AppUpdateError.notRunningFromAppBundle
        }

        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("potags-stage-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        var scriptDir: URL?

        do {
            let ditto = try runProcess(
                executable: "/usr/bin/ditto",
                arguments: ["-xk", archiveURL.path, stagingDir.path]
            )
            if ditto.status != 0 {
                throw AppUpdateError.archiveExtractionFailed(ditto.stderr.isEmpty ? "exit \(ditto.status)" : ditto.stderr)
            }

            let stagedApp = stagingDir.appendingPathComponent("POTags.app", isDirectory: true)
            let stagedExecutable = stagedApp.appendingPathComponent("Contents/MacOS/POTagsApp")
            guard fm.isExecutableFile(atPath: stagedExecutable.path) else {
                throw AppUpdateError.missingAppExecutable
            }

            let xattr = try runProcess(
                executable: "/usr/bin/xattr",
                arguments: ["-dr", "com.apple.quarantine", stagedApp.path]
            )
            if xattr.status != 0 {
                throw AppUpdateError.quarantineStripFailed(xattr.stderr.isEmpty ? "exit \(xattr.status)" : xattr.stderr)
            }

            let privateScriptDir = fm.temporaryDirectory.appendingPathComponent("potags-update-\(UUID().uuidString)", isDirectory: true)
            try fm.createDirectory(at: privateScriptDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            scriptDir = privateScriptDir
            let scriptURL = privateScriptDir.appendingPathComponent("self-update.sh")
            let currentPID = ProcessInfo.processInfo.processIdentifier
            let backupAppURL = URL(fileURLWithPath: targetAppURL.path + ".bak")
            let script = buildSelfUpdateScript(
                pid: currentPID,
                managedDaemonPID: managedDaemonPID,
                stagedAppPath: stagedApp.path,
                targetAppPath: targetAppURL.path,
                backupAppPath: backupAppURL.path,
                archivePath: archiveURL.path,
                stagingDirPath: stagingDir.path,
                scriptDirPath: privateScriptDir.path
            )
            try script.write(to: scriptURL, atomically: true, encoding: .utf8)
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)

            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sh")
            helper.arguments = [scriptURL.path]
            helper.standardInput = FileHandle.nullDevice
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
        } catch {
            try? fm.removeItem(at: stagingDir)
            if let scriptDir { try? fm.removeItem(at: scriptDir) }
            if error is AppUpdateError { throw error }
            throw AppUpdateError.helperLaunchFailed(error.localizedDescription)
        }

        onWillTerminate()
    }

    static func buildSelfUpdateScript(
        pid: Int32,
        managedDaemonPID: Int32? = nil,
        stagedAppPath: String,
        targetAppPath: String,
        backupAppPath: String,
        archivePath: String,
        stagingDirPath: String,
        scriptDirPath: String = ""
    ) -> String {
        let daemonStopCommand: String
        if let daemonPID = managedDaemonPID, daemonPID > 1 {
            daemonStopCommand = """
            MANAGED_DAEMON_PID=\(daemonPID)
            kill -TERM "$MANAGED_DAEMON_PID" >/dev/null 2>&1 || true
            """
        } else {
            daemonStopCommand = "/usr/bin/pkill -TERM -f \"$TARGET_APP/Contents/Resources/potagsd\" >/dev/null 2>&1 || true"
        }
        let resolvedScriptDir = scriptDirPath.isEmpty
            ? URL(fileURLWithPath: stagingDirPath).deletingLastPathComponent().path
            : scriptDirPath
        return """
        #!/bin/sh
        PID=\(pid)
        STAGED_APP=\(shellQuote(stagedAppPath))
        TARGET_APP=\(shellQuote(targetAppPath))
        BACKUP_APP=\(shellQuote(backupAppPath))
        ARCHIVE_FILE=\(shellQuote(archivePath))
        STAGING_DIR=\(shellQuote(stagingDirPath))
        SCRIPT_DIR=\(shellQuote(resolvedScriptDir))

        i=0
        while kill -0 "$PID" 2>/dev/null && [ "$i" -lt 150 ]; do
            sleep 0.1
            i=$((i + 1))
        done
        if kill -0 "$PID" 2>/dev/null; then
            kill -TERM "$PID" >/dev/null 2>&1 || true
            sleep 0.5
        fi
        \(daemonStopCommand)

        rm -rf "$BACKUP_APP"
        if ! mv "$TARGET_APP" "$BACKUP_APP"; then
            rm -rf "$ARCHIVE_FILE" "$STAGING_DIR" "$SCRIPT_DIR"
            exit 1
        fi
        if ! mv "$STAGED_APP" "$TARGET_APP"; then
            mv "$BACKUP_APP" "$TARGET_APP"
            rm -rf "$ARCHIVE_FILE" "$STAGING_DIR" "$SCRIPT_DIR"
            exit 1
        fi

        rm -rf "$BACKUP_APP" "$ARCHIVE_FILE" "$STAGING_DIR"
        /usr/bin/open -n "$TARGET_APP"
        rm -rf "$SCRIPT_DIR"
        """
    }

    private static func shellQuote(_ raw: String) -> String {
        "'" + raw.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }

    private static func runProcess(executable: String, arguments: [String]) throws -> (status: Int32, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        try process.run()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let stderr = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return (process.terminationStatus, stderr)
    }

    private static func parseISO8601Date(_ raw: String) -> Date? {
        let withFrac = ISO8601DateFormatter()
        withFrac.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = withFrac.date(from: raw) { return d }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }

    private static func severityRank(_ raw: String) -> Int {
        switch raw.lowercased() {
        case "critical": return 3
        case "warning": return 2
        default: return 1
        }
    }

    public static func currentOSVersionString() -> String {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"
    }
}

private final class ArchiveDownloadRunner: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var lastReportedProgress: Double = -1
    private var sourceURL: URL?
    private var activeSession: URLSession?
    private var attempt: Int = 0
    private let maxRetries: Int = 4

    init(onProgress: @escaping @Sendable (Double) -> Void) {
        self.onProgress = onProgress
    }

    func download(from url: URL) async throws -> URL {
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = true
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 600
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer {
            lock.withLock { activeSession = nil }
            session.finishTasksAndInvalidate()
        }

        return try await withCheckedThrowingContinuation { cont in
            lock.withLock {
                continuation = cont
                sourceURL = url
                activeSession = session
                attempt = 0
            }
            var request = URLRequest(url: url)
            request.assumesHTTP3Capable = false
            request.cachePolicy = .reloadIgnoringLocalCacheData
            session.downloadTask(with: request).resume()
        }
    }

    private func finish(with result: Result<URL, Error>) {
        let cont: CheckedContinuation<URL, Error>? = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        cont?.resume(with: result)
    }

    private static func isRetryableNetworkError(_ error: NSError) -> Bool {
        guard error.domain == NSURLErrorDomain else { return false }
        switch error.code {
        case NSURLErrorNetworkConnectionLost,
             NSURLErrorTimedOut,
             NSURLErrorCannotConnectToHost,
             NSURLErrorCannotFindHost,
             NSURLErrorDNSLookupFailed,
             NSURLErrorNotConnectedToInternet,
             NSURLErrorResourceUnavailable:
            return true
        default:
            return false
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let ratio = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
        let shouldEmit: Bool = lock.withLock {
            if ratio - lastReportedProgress >= 0.01 || ratio >= 1.0 {
                lastReportedProgress = ratio
                return true
            }
            return false
        }
        if shouldEmit { onProgress(ratio) }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            finish(with: .failure(AppUpdateError.invalidServerResponse(http.statusCode)))
            return
        }
        let copyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("potags-dl-\(UUID().uuidString).tmp")
        do {
            try FileManager.default.copyItem(at: location, to: copyURL)
            finish(with: .success(copyURL))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        let nsErr = error as NSError
        if Self.isRetryableNetworkError(nsErr) {
            let retryPlan: (URLSession, URL, Int)? = lock.withLock {
                guard continuation != nil,
                      attempt < maxRetries,
                      let activeSession,
                      let sourceURL else {
                    return nil
                }
                attempt += 1
                return (activeSession, sourceURL, attempt)
            }
            if let (retrySession, targetURL, currentAttempt) = retryPlan {
                let resumeData = nsErr.userInfo[NSURLSessionDownloadTaskResumeData] as? Data
                let delaySeconds = Double(currentAttempt) * 0.6
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + delaySeconds) {
                    if let resumeData, !resumeData.isEmpty {
                        retrySession.downloadTask(withResumeData: resumeData).resume()
                    } else {
                        var request = URLRequest(url: targetURL)
                        request.assumesHTTP3Capable = false
                        request.cachePolicy = .reloadIgnoringLocalCacheData
                        retrySession.downloadTask(with: request).resume()
                    }
                }
                return
            }
        }
        finish(with: .failure(error))
    }
}
