import Foundation
import POTagsCore

/// 模型目录探测、分包开关与后端热重载协调。
@MainActor
extension AppStore {
    func resolveDaemonModelDir() -> String {
        let preferred = preferences.externalModelDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let probed = LocalModelInventory.probe(in: preferred)
        if probed.readyCount > 0, !probed.resolvedModelRoot.isEmpty {
            return probed.resolvedModelRoot
        }
        if !preferred.isEmpty {
            let expanded = (preferred as NSString).expandingTildeInPath
            if FileManager.default.fileExists(atPath: expanded) {
                return expanded
            }
        }
        if FileManager.default.fileExists(atPath: LocalModelInventory.sharedExternalModelDir) {
            return LocalModelInventory.sharedExternalModelDir
        }
        return preferred.isEmpty ? POTagsFormatters.defaultExtensionsDirectory() : (preferred as NSString).expandingTildeInPath
    }

    func daemonPackKey(for pack: LocalModelPackID) -> String {
        switch pack {
        case .siglip2: return "siglip2"
        case .yolox: return "yolox"
        case .faces: return "faces"
        case .nsfw: return "nsfw"
        }
    }

    func daemonPackStatus(for pack: LocalModelPackID) -> DaemonModelPackStatus? {
        daemonBridge.daemonModelsStatus?.status(forKey: daemonPackKey(for: pack))
    }

    /// 每次下载完成、切换模型目录或切换模型开关后，立即热通知后端重算可用模型与后台任务状态。
    func handleModelConfigurationChanged() async {
        _ = await modelDownloads.refreshInventory(modelDir: preferences.externalModelDir)
        await syncPerformanceConfigToDaemon()
        await refreshJobs()
        ensureJobTickerRunning()
    }
}
