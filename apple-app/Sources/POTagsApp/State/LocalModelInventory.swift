import Foundation
import AppKit

/// 本地 ONNX 推理模型真实探测快照（对应后端 siglip2.rs / onnx_yolox.rs / onnx_faces.rs / onnx_nsfw.rs）
public struct LocalModelInventory: Equatable, Sendable {
    static let siglip2Subdir = "siglip2"
    static let siglip2VisionFile = "vision_model_int8.onnx"
    static let siglip2TextFile = "text_model_int8.onnx"
    static let siglip2TokenizerFile = "tokenizer.json"
    static let yoloxFile = "object_detection_yolox_2022nov.onnx"
    static let yunetFile = "face_detection_yunet_2023mar.onnx"
    static let sfaceFile = "face_recognition_sface_2021dec.onnx"
    static let nsfwSubdir = "nsfw"
    static let nsfwFile = "nsfw_vit_int8.onnx"
    static let sharedExternalModelDir: String = {
        if let env = ProcessInfo.processInfo.environment["POTAGS_MODEL_DIR"], !env.isEmpty {
            return env
        }
        if let ext = ProcessInfo.processInfo.environment["POTAGS_EXTENSIONS_DIR"], !ext.isEmpty {
            return URL(fileURLWithPath: ext, isDirectory: true).appendingPathComponent("models").path
        }
        let fm = FileManager.default
        let populatedCandidates = [
            "/Volumes/ZHUOLIN/AppData/POTags/Extensions/models",
            "/Volumes/ZHUOLIN/AppData/POTags/Extensions",
            "/Volumes/ZHUOLIN/AppData/POTags/models",
            "/Volumes/ZHUOLIN/Project/POTags/POTags-v2/code/.dev/models",
        ]
        for path in populatedCandidates {
            if fm.fileExists(atPath: "\(path)/siglip2/vision_model_int8.onnx")
                || fm.fileExists(atPath: "\(path)/object_detection_yolox_2022nov.onnx") {
                return path
            }
        }
        if fm.fileExists(atPath: "/Volumes/ZHUOLIN") {
            return "/Volumes/ZHUOLIN/AppData/POTags/Extensions/models"
        }
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return appSupport?.appendingPathComponent("POTags/Extensions/models").path
            ?? "\(NSHomeDirectory())/Library/Application Support/POTags/Extensions/models"
    }()

    public let rootPath: String
    public let resolvedModelRoot: String
    public let directoryExists: Bool
    public let siglip2VisionReady: Bool
    public let siglip2TextReady: Bool
    public let yoloxReady: Bool
    public let yunetReady: Bool
    public let sfaceReady: Bool
    public let nsfwReady: Bool

    public var siglip2Ready: Bool { siglip2VisionReady && siglip2TextReady }
    public var facesReady: Bool { yunetReady && sfaceReady }

    public var readyCount: Int {
        (siglip2Ready ? 1 : 0) + (yoloxReady ? 1 : 0) + (facesReady ? 1 : 0) + (nsfwReady ? 1 : 0)
    }

    public var totalCount: Int { 4 }

    public func isReady(_ pack: LocalModelPackID) -> Bool {
        switch pack {
        case .siglip2: return siglip2Ready
        case .yolox: return yoloxReady
        case .faces: return facesReady
        case .nsfw: return nsfwReady
        }
    }

    public func statusLabel(for pack: LocalModelPackID) -> String {
        switch pack {
        case .siglip2: return siglip2StatusLabel
        case .yolox: return yoloxStatusLabel
        case .faces: return facesStatusLabel
        case .nsfw: return nsfwReady ? "已就绪" : "未下载"
        }
    }

    public var siglip2StatusLabel: String {
        if siglip2Ready { return "已就绪" }
        if siglip2VisionReady || siglip2TextReady { return "文件不完整" }
        return "未下载"
    }

    public var yoloxStatusLabel: String {
        yoloxReady ? "已就绪" : "未下载"
    }

    public var facesStatusLabel: String {
        if facesReady { return "已就绪" }
        if yunetReady || sfaceReady { return "文件不完整" }
        return "未下载"
    }

    public func semanticSearchReady(rpcConnected: Bool) -> Bool {
        rpcConnected && siglip2Ready
    }

    public func semanticSearchStatus(rpcConnected: Bool) -> String {
        if semanticSearchReady(rpcConnected: rpcConnected) { return "已就绪" }
        if rpcConnected { return siglip2StatusLabel }
        return siglip2Ready ? "待连接服务" : "未就绪"
    }

    public func semanticSearchHint(rpcConnected: Bool) -> String {
        if semanticSearchReady(rpcConnected: rpcConnected) {
            return "本地引擎与 SigLIP2 视觉/文本权重已就绪，支持自然语言语义召回与文本模糊容错检索。"
        }
        if rpcConnected {
            return "本地引擎已连接，但尚未检测到完整的 SigLIP2 模型文件，可在「模型」设置页一键下载。"
        }
        if siglip2Ready {
            return "已检测到本地 SigLIP2 权重，点击下方“检测本地服务”连接引擎后即可启用混合语义搜索。"
        }
        return "需连接本地引擎并下载 SigLIP2 模型文件，方可启用混合语义搜索与模糊容错。"
    }

    private var matchedComponentScore: Int {
        (siglip2VisionReady ? 1 : 0)
            + (siglip2TextReady ? 1 : 0)
            + (yoloxReady ? 1 : 0)
            + (yunetReady ? 1 : 0)
            + (sfaceReady ? 1 : 0)
            + (nsfwReady ? 1 : 0)
    }

    public static func empty(rootPath: String) -> LocalModelInventory {
        LocalModelInventory(
            rootPath: rootPath,
            resolvedModelRoot: rootPath,
            directoryExists: false,
            siglip2VisionReady: false,
            siglip2TextReady: false,
            yoloxReady: false,
            yunetReady: false,
            sfaceReady: false,
            nsfwReady: false
        )
    }

    /// 真实扫描 `modelDir`、兼容相对子目录（`models`、`resources/models`）及共享模型目录中的权重文件
    public static func probe(in modelDir: String) -> LocalModelInventory {
        let trimmed = modelDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let fm = FileManager.default
        let fallbackURL = URL(fileURLWithPath: sharedExternalModelDir, isDirectory: true)

        var candidates: [URL] = []
        let expanded: String
        let baseExists: Bool
        if trimmed.isEmpty {
            expanded = sharedExternalModelDir
            baseExists = directoryExists(at: fallbackURL, fm: fm)
            if baseExists {
                candidates.append(fallbackURL)
            } else {
                return .empty(rootPath: "")
            }
        } else {
            expanded = (trimmed as NSString).expandingTildeInPath
            let baseURL = URL(fileURLWithPath: expanded, isDirectory: true)
            baseExists = directoryExists(at: baseURL, fm: fm)
            candidates = [
                baseURL,
                baseURL.appendingPathComponent("models", isDirectory: true),
                baseURL.appendingPathComponent("resources/models", isDirectory: true)
            ]
            if !candidates.contains(where: { $0.standardizedFileURL.path == fallbackURL.standardizedFileURL.path }) {
                candidates.append(fallbackURL)
            }
        }

        let firstURL = candidates[0]
        var best = probeSingleRoot(
            rootPath: expanded,
            candidateURL: firstURL,
            baseExists: baseExists,
            fm: fm
        )
        for candidate in candidates.dropFirst() {
            guard directoryExists(at: candidate, fm: fm) else { continue }
            let probeResult = probeSingleRoot(
                rootPath: expanded,
                candidateURL: candidate,
                baseExists: baseExists || directoryExists(at: candidate, fm: fm),
                fm: fm
            )
            if probeResult.matchedComponentScore > best.matchedComponentScore {
                best = probeResult
            }
        }
        return best
    }

    private static func probeSingleRoot(
        rootPath: String,
        candidateURL: URL,
        baseExists: Bool,
        fm: FileManager
    ) -> LocalModelInventory {
        let siglip2Dir = candidateURL.appendingPathComponent(siglip2Subdir, isDirectory: true)
        let siglip2VisionReady = fileExists(
            at: siglip2Dir.appendingPathComponent(siglip2VisionFile),
            fm: fm
        )
        let siglip2TextReady = fileExists(
            at: siglip2Dir.appendingPathComponent(siglip2TextFile),
            fm: fm
        ) && fileExists(
            at: siglip2Dir.appendingPathComponent(siglip2TokenizerFile),
            fm: fm
        )
        let yoloxReady = hasMatchingFile(
            in: candidateURL,
            exactName: yoloxFile,
            prefix: "object_detection_yolox",
            suffix: ".onnx",
            fm: fm
        )
        let yunetReady = hasMatchingFile(
            in: candidateURL,
            exactName: yunetFile,
            prefix: "face_detection_yunet",
            suffix: ".onnx",
            fm: fm
        )
        let sfaceReady = hasMatchingFile(
            in: candidateURL,
            exactName: sfaceFile,
            prefix: "face_recognition_sface",
            suffix: ".onnx",
            fm: fm
        )
        let nsfwDir = candidateURL.appendingPathComponent(nsfwSubdir, isDirectory: true)
        let nsfwReady = fileExists(at: nsfwDir.appendingPathComponent(nsfwFile), fm: fm)
            || fileExists(at: candidateURL.appendingPathComponent(nsfwFile), fm: fm)
        return LocalModelInventory(
            rootPath: rootPath,
            resolvedModelRoot: candidateURL.path,
            directoryExists: baseExists,
            siglip2VisionReady: siglip2VisionReady,
            siglip2TextReady: siglip2TextReady,
            yoloxReady: yoloxReady,
            yunetReady: yunetReady,
            sfaceReady: sfaceReady,
            nsfwReady: nsfwReady
        )
    }

    private static func fileExists(at url: URL, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    private static func directoryExists(at url: URL, fm: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fm.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func hasMatchingFile(
        in dirURL: URL,
        exactName: String,
        prefix: String,
        suffix: String,
        fm: FileManager
    ) -> Bool {
        if fileExists(at: dirURL.appendingPathComponent(exactName), fm: fm) {
            return true
        }
        guard directoryExists(at: dirURL, fm: fm) else { return false }
        do {
            let entries = try fm.contentsOfDirectory(atPath: dirURL.path)
            return entries.contains { name in
                name.hasPrefix(prefix)
                    && name.hasSuffix(suffix)
                    && fileExists(at: dirURL.appendingPathComponent(name), fm: fm)
            }
        } catch {
            return false
        }
    }

    /// 在访达中打开模型目录；若尚未创建则尝试安全建立目录，失败时返回可读错误说明
    @MainActor
    public static func openModelDirectoryInFinder(_ modelDir: String) -> String? {
        let trimmed = modelDir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "尚未设置模型存放位置" }

        let expanded = (trimmed as NSString).expandingTildeInPath
        let url = URL(fileURLWithPath: expanded, isDirectory: true)
        let fm = FileManager.default
        var isDir: ObjCBool = false
        if !fm.fileExists(atPath: url.path, isDirectory: &isDir) {
            do {
                try fm.createDirectory(at: url, withIntermediateDirectories: true)
            } catch {
                return "无法创建或打开模型目录：\(error.localizedDescription)"
            }
        } else if !isDir.boolValue {
            return "当前模型路径不是有效文件夹"
        }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: url.path)
        return nil
    }
}
