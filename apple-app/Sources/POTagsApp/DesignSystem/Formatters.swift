import Foundation
import AppKit

/// 主线程零重复分配的格式化器与原生文件选择器
@MainActor
public enum POTagsFormatters {
    private static let byteFormatter: ByteCountFormatter = {
        let f = ByteCountFormatter()
        f.countStyle = .file
        return f
    }()

    private static let isoFractional: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let isoStandard: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let zhDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "yyyy年M月d日 HH:mm"
        return f
    }()

    private static let displayDateCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>()
        c.countLimit = 1000
        return c
    }()

    public static func fileSize(_ bytes: Int64) -> String {
        guard bytes > 0 else { return "—" }
        return byteFormatter.string(fromByteCount: bytes)
    }

    public static func displayDate(_ isoString: String?) -> String {
        guard let raw = isoString, !raw.isEmpty else { return "未知日期" }
        let key = raw as NSString
        if let cached = displayDateCache.object(forKey: key) {
            return cached as String
        }
        guard let parsed = isoFractional.date(from: raw) ?? isoStandard.date(from: raw) else {
            return raw
        }
        let formatted = zhDateFormatter.string(from: parsed)
        displayDateCache.setObject(formatted as NSString, forKey: key)
        return formatted
    }

    public static func videoDuration(_ durationMs: Int?) -> String? {
        guard let ms = durationMs, ms > 0 else { return nil }
        let totalSeconds = max(1, Int((Double(ms) / 1000.0).rounded()))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }

    public static func shortPathDisplay(_ path: String) -> String {
        let url = URL(fileURLWithPath: path)
        let last = url.lastPathComponent
        let parent = url.deletingLastPathComponent().lastPathComponent
        if parent.isEmpty || parent == "/" { return last }
        return "\(parent) / \(last)"
    }

    public static func defaultLibraryDirectory() -> String {
        if let custom = ProcessInfo.processInfo.environment["POTAGS_LIBRARY_DIR"], !custom.isEmpty {
            return custom
        }
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return appSupport?.appendingPathComponent("POTags/Library").path ?? NSHomeDirectory()
    }

    public static func defaultExtensionsDirectory() -> String {
        if let custom = ProcessInfo.processInfo.environment["POTAGS_EXTENSIONS_DIR"], !custom.isEmpty {
            return custom
        }
        let fm = FileManager.default
        let externalCandidates = [
            "/Volumes/ZHUOLIN/AppData/POTags/Extensions",
            "/Volumes/ZHUOLIN/Project/POTags/POTags-v2/code/.dev/models"
        ]
        for candidate in externalCandidates {
            let siglip = "\(candidate)/siglip2/vision_model_int8.onnx"
            let yolox = "\(candidate)/object_detection_yolox_2022nov.onnx"
            if fm.fileExists(atPath: siglip) || fm.fileExists(atPath: yolox) {
                return candidate
            }
        }
        if fm.fileExists(atPath: "/Volumes/ZHUOLIN") {
            return "/Volumes/ZHUOLIN/AppData/POTags/Extensions"
        }
        let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        return appSupport?.appendingPathComponent("POTags/Extensions").path ?? NSHomeDirectory()
    }

    public static func defaultExportDirectory() -> String {
        if let custom = ProcessInfo.processInfo.environment["POTAGS_EXPORT_DIR"], !custom.isEmpty {
            return custom
        }
        let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask).first
        return desktop?.appendingPathComponent("POTags-Exports").path ?? NSHomeDirectory()
    }

    public static func pickDirectory(title: String, initialPath: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        if let initialPath, FileManager.default.fileExists(atPath: initialPath) {
            panel.directoryURL = URL(fileURLWithPath: initialPath)
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }

    public static func pickFile(title: String, initialPath: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        if let initialPath, FileManager.default.fileExists(atPath: initialPath) {
            panel.directoryURL = URL(fileURLWithPath: initialPath)
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}
