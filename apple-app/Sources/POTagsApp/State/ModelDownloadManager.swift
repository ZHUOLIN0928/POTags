import Foundation
import CryptoKit
import Observation

public enum LocalModelPackID: String, CaseIterable, Identifiable, Sendable {
    case siglip2 = "pack-siglip2"
    case yolox = "pack-yolox"
    case faces = "pack-faces"
    case nsfw = "pack-nsfw"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .siglip2: return "SigLIP2 语义检索模型"
        case .yolox: return "YOLOX 物体检测模型"
        case .faces: return "YuNet / SFace 人脸识别模型"
        case .nsfw: return "Falconsai 敏感内容检测模型"
        }
    }

    public var shortTitle: String {
        switch self {
        case .siglip2: return "语义搜索（SigLIP2）"
        case .yolox: return "物体识别（YOLOX）"
        case .faces: return "高精度人脸（YuNet / SFace）"
        case .nsfw: return "敏感内容保护（Falconsai）"
        }
    }

    public var summary: String {
        switch self {
        case .siglip2: return "自然语言语义搜图与自动场景标签"
        case .yolox: return "本地识别常见物体与画面元素"
        case .faces: return "高精度多人脸检测与特征聚类"
        case .nsfw: return "本地离线识别疑似私密与敏感画面"
        }
    }

    public var infoHint: String {
        switch self {
        case .siglip2:
            return "文件：siglip2/vision_model_int8.onnx、text_model_int8.onnx、tokenizer.json 与 preprocessor_config.json。"
        case .yolox:
            return "文件：object_detection_yolox_2022nov.onnx，用于本地识别常见物体标签。"
        case .faces:
            return "文件：face_detection_yunet_2023mar.onnx 与 face_recognition_sface_2021dec.onnx。"
        case .nsfw:
            return "文件：nsfw/nsfw_vit_int8.onnx，离线判定敏感画面并联动模糊遮挡保护。"
        }
    }

    public var sizeLabel: String {
        switch self {
        case .siglip2: return "约 380 MB"
        case .yolox: return "约 35 MB"
        case .faces: return "约 38 MB"
        case .nsfw: return "约 83 MB"
        }
    }

    struct RemoteFileSpec: Sendable {
        let relativePath: String
        let urlString: String
        let expectedSHA256: String?
    }

    var remoteFiles: [RemoteFileSpec] {
        switch self {
        case .siglip2:
            let base = "https://huggingface.co/onnx-community/siglip2-base-patch16-224-ONNX/resolve/main"
            return [
                RemoteFileSpec(relativePath: "siglip2/vision_model_int8.onnx", urlString: "\(base)/onnx/vision_model_int8.onnx", expectedSHA256: nil),
                RemoteFileSpec(relativePath: "siglip2/text_model_int8.onnx", urlString: "\(base)/onnx/text_model_int8.onnx", expectedSHA256: nil),
                RemoteFileSpec(relativePath: "siglip2/tokenizer.json", urlString: "\(base)/tokenizer.json", expectedSHA256: nil),
                RemoteFileSpec(relativePath: "siglip2/preprocessor_config.json", urlString: "\(base)/preprocessor_config.json", expectedSHA256: nil)
            ]
        case .yolox:
            return [
                RemoteFileSpec(
                    relativePath: "object_detection_yolox_2022nov.onnx",
                    urlString: "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/object_detection_yolox/object_detection_yolox_2022nov.onnx",
                    expectedSHA256: "c5c2d13e59ae883e6af3b45daea64af4833a4951c92d116ec270d9ddbe998063"
                )
            ]
        case .faces:
            return [
                RemoteFileSpec(
                    relativePath: "face_detection_yunet_2023mar.onnx",
                    urlString: "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx",
                    expectedSHA256: "8f2383e4dd3cfbb4553ea8718107fc0423210dc964f9f4280604804ed2552fa4"
                ),
                RemoteFileSpec(
                    relativePath: "face_recognition_sface_2021dec.onnx",
                    urlString: "https://media.githubusercontent.com/media/opencv/opencv_zoo/main/models/face_recognition_sface/face_recognition_sface_2021dec.onnx",
                    expectedSHA256: "0ba9fbfa01b5270c96627c4ef784da859931e02f04419c829e83484087c34e79"
                )
            ]
        case .nsfw:
            return [
                RemoteFileSpec(
                    relativePath: "nsfw/nsfw_vit_int8.onnx",
                    urlString: "https://huggingface.co/onnx-community/nsfw_image_detection-ONNX/resolve/main/onnx/model_int8.onnx",
                    expectedSHA256: nil
                )
            ]
        }
    }
}

public enum ModelPackDownloadState: Equatable, Sendable {
    case idle
    case downloading(progress: Double, detail: String)
    case failed(String)

    public var isDownloading: Bool {
        if case .downloading = self { return true }
        return false
    }
}

/// 本地 ONNX 扩展模型包的统一探测与在线下载管理器（引导页与设置页共享单一事实源）
@MainActor
@Observable
public final class ModelDownloadManager {
    public var inventory: LocalModelInventory = .empty(rootPath: "")
    public var states: [LocalModelPackID: ModelPackDownloadState] = [:]
    public var lastFeedbackMessage: String?
    public var lastFeedbackIsError: Bool = false

    @ObservationIgnored private var activeTasks: [LocalModelPackID: Task<Void, Never>] = [:]

    typealias ProgressReport = @Sendable (Double, String) -> Void
    typealias Transfer = @Sendable (LocalModelPackID, URL, @escaping ProgressReport) async throws -> Void
    @ObservationIgnored private let transfer: Transfer
    @ObservationIgnored private var requests: [LocalModelPackID: UUID] = [:]
    @ObservationIgnored private var probeRevision: UInt64 = 0

    public init() { transfer = Self.performDownload }
    init(transfer: @escaping Transfer) { self.transfer = transfer }

    public func refresh(modelDir: String) {
        probeRevision &+= 1
        inventory = LocalModelInventory.probe(in: modelDir)
    }

    @discardableResult
    func refreshInventory(modelDir: String) async -> LocalModelInventory? {
        guard !Task.isCancelled else { return nil }
        probeRevision &+= 1
        let revision = probeRevision
        let result: LocalModelInventory = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: LocalModelInventory.probe(in: modelDir))
            }
        }
        guard revision == probeRevision, !Task.isCancelled else { return nil }
        for pack in LocalModelPackID.allCases where inventory.rootPath != result.rootPath || result.isReady(pack) {
            if case .failed = state(for: pack) { states[pack] = .idle }
        }
        inventory = result
        return result
    }

    public func state(for pack: LocalModelPackID) -> ModelPackDownloadState {
        states[pack] ?? .idle
    }

    public func isReady(_ pack: LocalModelPackID) -> Bool {
        inventory.isReady(pack)
    }

    public func isAnyDownloading() -> Bool {
        states.values.contains { $0.isDownloading }
    }

    public func cancelDownload(_ pack: LocalModelPackID) {
        requests[pack] = nil
        activeTasks[pack]?.cancel()
        activeTasks[pack] = nil
        states[pack] = .idle
    }

    public func downloadPack(
        _ pack: LocalModelPackID,
        to rawModelDir: String,
        onCompleted: (() -> Void)? = nil
    ) {
        guard !state(for: pack).isDownloading else { return }
        let targetRoot = resolveWritableModelRoot(from: rawModelDir)
        let request = UUID()
        requests[pack] = request
        states[pack] = .downloading(progress: 0, detail: "准备下载…")
        lastFeedbackMessage = nil

        // Cancellation may overlap a retry. The old request must not clear
        // its successor's state, report progress, or fire a completion.
        let report: ProgressReport = { [weak self] progress, detail in
            Task { @MainActor [weak self] in
                guard let self, self.requests[pack] == request else { return }
                self.states[pack] = .downloading(progress: progress, detail: detail)
            }
        }
        activeTasks[pack] = Task { [weak self, transfer] in
            do {
                try await transfer(pack, targetRoot, report)
                guard let self, self.requests[pack] == request, !Task.isCancelled else { return }
                await self.refreshInventory(modelDir: rawModelDir)
                guard self.requests[pack] == request, !Task.isCancelled else { return }
                self.requests[pack] = nil
                self.activeTasks[pack] = nil
                self.states[pack] = .idle
                self.lastFeedbackIsError = false
                self.lastFeedbackMessage = "\(pack.shortTitle)已下载"
                onCompleted?()
            } catch {
                guard let self, self.requests[pack] == request else { return }
                self.requests[pack] = nil
                self.activeTasks[pack] = nil
                if Task.isCancelled || error is CancellationError {
                    self.states[pack] = .idle
                    return
                }
                self.states[pack] = .failed(error.localizedDescription)
                self.lastFeedbackIsError = true
                self.lastFeedbackMessage = "\(pack.shortTitle)下载失败：\(error.localizedDescription)"
            }
        }
    }

    public func downloadAllMissing(to rawModelDir: String, onPackCompleted: ((LocalModelPackID) -> Void)? = nil) async {
        guard await refreshInventory(modelDir: rawModelDir) != nil else { return }
        for pack in LocalModelPackID.allCases where !isReady(pack) && !state(for: pack).isDownloading {
            downloadPack(pack, to: rawModelDir) {
                onPackCompleted?(pack)
            }
        }
    }

    private func resolveWritableModelRoot(from rawModelDir: String) -> URL {
        let trimmed = rawModelDir.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let expanded = (trimmed as NSString).expandingTildeInPath
            return URL(fileURLWithPath: expanded, isDirectory: true)
        }
        if !inventory.resolvedModelRoot.isEmpty {
            return URL(fileURLWithPath: inventory.resolvedModelRoot, isDirectory: true)
        }
        return URL(fileURLWithPath: POTagsFormatters.defaultExtensionsDirectory(), isDirectory: true)
    }

    private nonisolated static func performDownload(
        pack: LocalModelPackID,
        rootDir: URL,
        onProgress: @escaping @Sendable (Double, String) -> Void
    ) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: rootDir, withIntermediateDirectories: true)

        let files = pack.remoteFiles
        let totalFiles = max(1, files.count)
        for (idx, spec) in files.enumerated() {
            try Task.checkCancellation()
            let destURL = rootDir.appendingPathComponent(spec.relativePath)
            let parentDir = destURL.deletingLastPathComponent()
            try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

            if fm.fileExists(atPath: destURL.path),
               let attrs = try? fm.attributesOfItem(atPath: destURL.path),
               let size = attrs[.size] as? Int64, size > 0 {
                if let expected = spec.expectedSHA256 {
                    if sha256Hex(of: destURL) == expected {
                        continue
                    }
                } else {
                    continue
                }
            }

            guard let url = URL(string: spec.urlString) else {
                throw NSError(domain: "POTagsModelDownload", code: 1, userInfo: [NSLocalizedDescriptionKey: "无效下载地址"])
            }

            let fileLabel = destURL.lastPathComponent
            let baseProgress = Double(idx) / Double(totalFiles)
            onProgress(baseProgress, "下载 \(fileLabel) (\(idx + 1)/\(totalFiles))")

            let (asyncBytes, response) = try await URLSession.shared.bytes(from: url)
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                throw NSError(
                    domain: "POTagsModelDownload",
                    code: http.statusCode,
                    userInfo: [NSLocalizedDescriptionKey: "服务器返回 HTTP \(http.statusCode)"]
                )
            }

            let expectedLen = response.expectedContentLength
            let tempURL = destURL.appendingPathExtension("download-\(UUID().uuidString)")
            guard fm.createFile(atPath: tempURL.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
            defer { try? fm.removeItem(at: tempURL) }
            let handle = try FileHandle(forWritingTo: tempURL)
            defer {
                try? handle.close()
            }

            var hasher = SHA256()
            var buffer = Data()
            buffer.reserveCapacity(256 * 1024)
            var downloaded: Int64 = 0
            var lastReportedBytes: Int64 = 0

            for try await byte in asyncBytes {
                try Task.checkCancellation()
                buffer.append(byte)
                downloaded += 1
                if buffer.count >= 256 * 1024 {
                    hasher.update(data: buffer)
                    try handle.write(contentsOf: buffer)
                    buffer.removeAll(keepingCapacity: true)
                    if downloaded - lastReportedBytes >= 512 * 1024 {
                        lastReportedBytes = downloaded
                        let fileRatio = expectedLen > 0 ? min(0.99, Double(downloaded) / Double(expectedLen)) : 0
                        let overall = (Double(idx) + fileRatio) / Double(totalFiles)
                        let mb = Double(downloaded) / (1024.0 * 1024.0)
                        onProgress(overall, String(format: "%.1f MB", mb))
                    }
                }
            }
            if !buffer.isEmpty {
                hasher.update(data: buffer)
                try handle.write(contentsOf: buffer)
            }
            try handle.close()

            try Task.checkCancellation()
            guard downloaded > 0 else { throw CocoaError(.fileReadCorruptFile) }
            if let expected = spec.expectedSHA256 {
                let actual = hasher.finalize().map { String(format: "%02x", $0) }.joined()
                guard actual == expected else {
                    throw NSError(
                        domain: "POTagsModelDownload",
                        code: 2,
                        userInfo: [NSLocalizedDescriptionKey: "\(fileLabel) 校验和不匹配"]
                    )
                }
            }

            if fm.fileExists(atPath: destURL.path) {
                _ = try fm.replaceItemAt(destURL, withItemAt: tempURL)
            } else {
                try fm.moveItem(at: tempURL, to: destURL)
            }
            onProgress(Double(idx + 1) / Double(totalFiles), "完成 \(fileLabel)")
        }
    }

    private nonisolated static func sha256Hex(of url: URL) -> String? {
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
}
