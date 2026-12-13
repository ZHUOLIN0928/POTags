import Foundation
import CryptoKit

/// 基于 `URLSessionDownloadDelegate` 的分块原生磁盘直写下载器：
/// - 杜绝按字节 `asyncBytes` 逐字节调度的百万级协程开销；
/// - 自动支持 Hugging Face 国内镜像（`hf-mirror.com`）与 GitHub 镜像回退及实时吞吐率反馈；
/// - 下载完成后先在 `.download-*` 临时文件做完整性与 SHA256 校验，再原子替换目标文件。
enum ModelDownloadTransfer {
    static func downloadFile(
        spec: LocalModelPackID.RemoteFileSpec,
        destURL: URL,
        fileIndex: Int,
        totalFiles: Int,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let fm = FileManager.default
        let fileLabel = destURL.lastPathComponent
        let candidates = candidateURLs(for: spec.urlString)
        var lastError: Error?

        for (attempt, url) in candidates.enumerated() {
            try Task.checkCancellation()
            if attempt > 0 {
                let baseProgress = Double(fileIndex) / Double(totalFiles)
                onProgress(baseProgress, "切换镜像源重试 \(fileLabel)…")
            }

            let tempURL = destURL.appendingPathExtension("download-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tempURL) }

            do {
                try await streamViaDownloadTask(
                    from: url,
                    to: tempURL,
                    fileIndex: fileIndex,
                    totalFiles: totalFiles,
                    fileLabel: fileLabel,
                    onProgress: onProgress
                )
                try Task.checkCancellation()
                try verifyDownloadedFile(at: tempURL, spec: spec, fileLabel: fileLabel)

                if fm.fileExists(atPath: destURL.path) {
                    _ = try fm.replaceItemAt(destURL, withItemAt: tempURL)
                } else {
                    try fm.moveItem(at: tempURL, to: destURL)
                }
                onProgress(Double(fileIndex + 1) / Double(totalFiles), "完成 \(fileLabel)")
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if Task.isCancelled {
                    throw CancellationError()
                }
                lastError = error
            }
        }

        throw lastError ?? NSError(
            domain: "POTagsModelDownload",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "\(fileLabel) 下载失败"]
        )
    }

    static func sha256Hex(of url: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = handle.readData(ofLength: 1024 * 1024)
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func candidateURLs(for raw: String) -> [URL] {
        var list: [URL] = []
        if let primary = URL(string: raw) {
            list.append(primary)
        }
        if raw.hasPrefix("https://huggingface.co/") {
            let mirror = raw.replacingOccurrences(of: "https://huggingface.co/", with: "https://hf-mirror.com/")
            if let mirrorURL = URL(string: mirror) {
                list.append(mirrorURL)
            }
        }
        return list
    }

    private static func verifyDownloadedFile(
        at tempURL: URL,
        spec: LocalModelPackID.RemoteFileSpec,
        fileLabel: String
    ) throws {
        let attrs = try FileManager.default.attributesOfItem(atPath: tempURL.path)
        let size = attrs[.size] as? Int64 ?? 0
        guard size > 0 else {
            throw NSError(
                domain: "POTagsModelDownload",
                code: 4,
                userInfo: [NSLocalizedDescriptionKey: "\(fileLabel) 下载为空文件"]
            )
        }
        if fileLabel.hasSuffix(".json") {
            let head = try Data(contentsOf: tempURL, options: .mappedIfSafe).prefix(64)
            let prefix = String(data: head, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard prefix.hasPrefix("{") || prefix.hasPrefix("[") else {
                throw NSError(
                    domain: "POTagsModelDownload",
                    code: 5,
                    userInfo: [NSLocalizedDescriptionKey: "\(fileLabel) JSON 内容损坏"]
                )
            }
        }
        if let expected = spec.expectedSHA256 {
            guard sha256Hex(of: tempURL) == expected else {
                throw NSError(
                    domain: "POTagsModelDownload",
                    code: 2,
                    userInfo: [NSLocalizedDescriptionKey: "\(fileLabel) 校验和不匹配"]
                )
            }
        }
    }

    private static func streamViaDownloadTask(
        from url: URL,
        to tempURL: URL,
        fileIndex: Int,
        totalFiles: Int,
        fileLabel: String,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let delegate = ChunkDownloadDelegate(
            destTempURL: tempURL,
            fileIndex: fileIndex,
            totalFiles: totalFiles,
            fileLabel: fileLabel,
            onProgress: onProgress
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 1200
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let task = session.downloadTask(with: url)
        delegate.task = task

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                delegate.installContinuation(continuation)
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }
}

private final class ChunkDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let destTempURL: URL
    private let fileIndex: Int
    private let totalFiles: Int
    private let fileLabel: String
    private let onProgress: @Sendable (Double, String) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var lastReportAt: Date = .distantPast
    private var speedWindowStart: Date = Date()
    private var speedWindowBytes: Int64 = 0
    weak var task: URLSessionDownloadTask?

    init(
        destTempURL: URL,
        fileIndex: Int,
        totalFiles: Int,
        fileLabel: String,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) {
        self.destTempURL = destTempURL
        self.fileIndex = fileIndex
        self.totalFiles = totalFiles
        self.fileLabel = fileLabel
        self.onProgress = onProgress
    }

    func installContinuation(_ cont: CheckedContinuation<Void, Error>) {
        lock.lock()
        continuation = cont
        lock.unlock()
    }

    private func resumeOnce(_ result: Result<Void, Error>) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(with: result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let now = Date()
        speedWindowBytes += bytesWritten
        guard now.timeIntervalSince(lastReportAt) >= 0.15 else { return }

        let elapsed = max(0.05, now.timeIntervalSince(speedWindowStart))
        let speedMBs = Double(speedWindowBytes) / (1024.0 * 1024.0) / elapsed
        if elapsed >= 1.5 {
            speedWindowStart = now
            speedWindowBytes = 0
        }
        lastReportAt = now

        let ratio = totalBytesExpectedToWrite > 0
            ? min(0.99, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
            : 0
        let overall = (Double(fileIndex) + ratio) / Double(totalFiles)
        let writtenMB = Double(totalBytesWritten) / (1024.0 * 1024.0)
        let detail = speedMBs >= 0.05
            ? String(format: "%@ · %.1f MB (%.1f MB/s)", fileLabel, writtenMB, speedMBs)
            : String(format: "%@ · %.1f MB", fileLabel, writtenMB)
        onProgress(overall, detail)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            resumeOnce(.failure(NSError(
                domain: "POTagsModelDownload",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(http.statusCode)"]
            )))
            return
        }
        do {
            let fm = FileManager.default
            if fm.fileExists(atPath: destTempURL.path) {
                try fm.removeItem(at: destTempURL)
            }
            try fm.moveItem(at: location, to: destTempURL)
            resumeOnce(.success(()))
        } catch {
            resumeOnce(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as? URLError)?.code == .cancelled {
            resumeOnce(.failure(CancellationError()))
        } else {
            resumeOnce(.failure(error))
        }
    }
}
