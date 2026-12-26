import Foundation
import SwiftUI
import POTagsCore

public enum AppAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case system = "system"
    case light = "light"
    case dark = "dark"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return "跟随系统"
        case .light: return "浅色"
        case .dark: return "深色"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

public enum WindowCloseBehavior: String, CaseIterable, Identifiable, Sendable {
    case ask = "ask"
    case background = "background"
    case quit = "quit"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .ask: return "每次关闭时询问"
        case .background: return "转入后台继续运行"
        case .quit: return "完全退出（保存断点）"
        }
    }
}

public enum PhotoSortOrder: String, CaseIterable, Identifiable, Sendable {
    case newestFirst = "newest"
    case oldestFirst = "oldest"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .newestFirst: return "最新优先"
        case .oldestFirst: return "最早优先"
        }
    }
}

public enum GridDensityPreset: String, CaseIterable, Identifiable, Sendable {
    case dense = "dense"
    case compact = "compact"
    case standard = "standard"
    case spacious = "spacious"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .dense: return "密集"
        case .compact: return "紧凑"
        case .standard: return "标准"
        case .spacious: return "宽松"
        }
    }

    public var itemSize: Double {
        switch self {
        case .dense: return 92
        case .compact: return 128
        case .standard: return 176
        case .spacious: return 244
        }
    }

    public static func nearest(for size: Double) -> GridDensityPreset {
        if size <= 108 { return .dense }
        if size <= 152 { return .compact }
        if size < 216 { return .standard }
        return .spacious
    }

    public static func step(from size: Double, zoomIn: Bool) -> GridDensityPreset {
        let all = Self.allCases
        let current = nearest(for: size)
        guard let idx = all.firstIndex(of: current) else { return .standard }
        let targetIdx = zoomIn ? min(all.count - 1, idx + 1) : max(0, idx - 1)
        return all[targetIdx]
    }
}

public enum GridTapBehavior: String, CaseIterable, Identifiable, Sendable {
    case openLightbox = "open"
    case selectOnly = "select"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .openLightbox: return "打开大图"
        case .selectOnly: return "选中照片"
        }
    }
}

public enum ImmersiveBehavior: String, CaseIterable, Identifiable, Sendable {
    case windowImmersive = "window"
    case systemFullscreen = "fullscreen"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .windowImmersive: return "窗口沉浸"
        case .systemFullscreen: return "系统全屏"
        }
    }
}

public enum LightboxQuality: String, CaseIterable, Identifiable, Sendable {
    case balanced = "balanced"
    case high = "high"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .balanced: return "标准"
        case .high: return "高清"
        }
    }

    public var maxPixelSize: Int {
        switch self {
        case .balanced: return 1600
        case .high: return 2560
        }
    }
}

/// 持久化应用偏好子存储（隔离观察，修改设置不触发无关网格重绘）
@MainActor
@Observable
public final class AppPreferences {
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var gridSizePersistTask: Task<Void, Never>?
    @ObservationIgnored private var faceThresholdPersistTask: Task<Void, Never>?
    public let inspectorLayout: InspectorLayoutPreferences

    public var appearanceMode: AppAppearanceMode {
        didSet { defaults.set(appearanceMode.rawValue, forKey: Key.appearanceMode) }
    }
    public var photoSortOrder: PhotoSortOrder {
        didSet { defaults.set(photoSortOrder.rawValue, forKey: Key.photoSortOrder) }
    }
    public var gridItemSize: Double {
        didSet {
            let value = gridItemSize
            gridSizePersistTask?.cancel()
            gridSizePersistTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                self.defaults.set(value, forKey: Key.gridItemSize)
            }
        }
    }
    public var showFavoriteBadge: Bool {
        didSet { defaults.set(showFavoriteBadge, forKey: Key.showFavoriteBadge) }
    }
    public var showMediaTypeBadge: Bool {
        didSet { defaults.set(showMediaTypeBadge, forKey: Key.showMediaTypeBadge) }
    }
    public var showRawBadge: Bool {
        didSet { defaults.set(showRawBadge, forKey: Key.showRawBadge) }
    }
    public var showSourceBadge: Bool {
        didSet { defaults.set(showSourceBadge, forKey: Key.showSourceBadge) }
    }
    public var groupByMonth: Bool {
        didSet { defaults.set(groupByMonth, forKey: Key.groupByMonth) }
    }

    public var gridTapBehavior: GridTapBehavior {
        didSet { defaults.set(gridTapBehavior.rawValue, forKey: Key.gridTapBehavior) }
    }
    public var immersiveBehavior: ImmersiveBehavior {
        didSet { defaults.set(immersiveBehavior.rawValue, forKey: Key.immersiveBehavior) }
    }
    public var lightboxQuality: LightboxQuality {
        didSet { defaults.set(lightboxQuality.rawValue, forKey: Key.lightboxQuality) }
    }
    public var autoPlayLivePhoto: Bool {
        didSet { defaults.set(autoPlayLivePhoto, forKey: Key.autoPlayLivePhoto) }
    }
    public var hideChromeOnZoom: Bool {
        didSet { defaults.set(hideChromeOnZoom, forKey: Key.hideChromeOnZoom) }
    }

    public var enableIdleAnalysis: Bool {
        didSet { defaults.set(enableIdleAnalysis, forKey: Key.enableIdleAnalysis) }
    }
    public var enableAutoOCR: Bool {
        didSet { defaults.set(enableAutoOCR, forKey: Key.enableAutoOCR) }
    }
    public var enableFaceRecognition: Bool {
        didSet { defaults.set(enableFaceRecognition, forKey: Key.enableFaceRecognition) }
    }
    public var faceClusterThreshold: Double {
        didSet {
            let value = faceClusterThreshold
            faceThresholdPersistTask?.cancel()
            faceThresholdPersistTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, !Task.isCancelled else { return }
                self.defaults.set(value, forKey: Key.faceClusterThreshold)
            }
        }
    }
    public var enableAIProvenance: Bool {
        didSet { defaults.set(enableAIProvenance, forKey: Key.enableAIProvenance) }
    }
    public var enableQualityAndDedup: Bool {
        didSet { defaults.set(enableQualityAndDedup, forKey: Key.enableQualityAndDedup) }
    }

    public var cacheBudgetMB: Int {
        didSet {
            defaults.set(cacheBudgetMB, forKey: Key.cacheBudgetMB)
            ThumbnailCache.shared.setDiskBudget(megabytes: cacheBudgetMB)
        }
    }

    public var defaultExportDir: String {
        didSet { defaults.set(defaultExportDir, forKey: Key.defaultExportDir) }
    }
    public var defaultExportMode: ExportMode {
        didSet { defaults.set(defaultExportMode.rawValue, forKey: Key.defaultExportMode) }
    }
    public var enableXMPSidecar: Bool {
        didSet { defaults.set(enableXMPSidecar, forKey: Key.enableXMPSidecar) }
    }
    public var embedNotesToPhotos: Bool {
        didSet { defaults.set(embedNotesToPhotos, forKey: Key.embedNotesToPhotos) }
    }
    public var stripLocationOnExport: Bool {
        didSet { defaults.set(stripLocationOnExport, forKey: Key.stripLocationOnExport) }
    }

    public var externalModelDir: String {
        didSet { defaults.set(externalModelDir, forKey: Key.externalModelDir) }
    }
    public var enableSensitiveContentBlur: Bool {
        didSet { defaults.set(enableSensitiveContentBlur, forKey: Key.enableSensitiveContentBlur) }
    }
    public var enablePrivacySuggestions: Bool {
        didSet { defaults.set(enablePrivacySuggestions, forKey: Key.enablePrivacySuggestions) }
    }
    public var enableAutoLUTRestore: Bool {
        didSet { defaults.set(enableAutoLUTRestore, forKey: Key.enableAutoLUTRestore) }
    }
    public var autoFetchUnknownDeviceLUT: Bool {
        didSet { defaults.set(autoFetchUnknownDeviceLUT, forKey: Key.autoFetchUnknownDeviceLUT) }
    }
    public var preferredLUTByDevice: [String: String] {
        didSet { defaults.set(preferredLUTByDevice, forKey: Key.preferredLUTByDevice) }
    }
    public var customLUTSearchDirs: [String] {
        didSet { defaults.set(customLUTSearchDirs, forKey: Key.customLUTSearchDirs) }
    }
    public var windowCloseBehavior: WindowCloseBehavior {
        didSet { defaults.set(windowCloseBehavior.rawValue, forKey: Key.windowCloseBehavior) }
    }
    public var showMenuBarStatusItem: Bool {
        didSet {
            defaults.set(showMenuBarStatusItem, forKey: Key.showMenuBarStatusItem)
            Task { @MainActor in
                BackgroundResidencyController.shared.refreshMenuBarVisibility()
            }
        }
    }
    public var updateChannel: UpdateChannel {
        didSet { defaults.set(updateChannel.rawValue, forKey: Key.updateChannel) }
    }
    public var telemetryCrashAndErrors: Bool {
        didSet { defaults.set(telemetryCrashAndErrors, forKey: Key.telemetryCrashAndErrors) }
    }
    public var telemetryPerformanceAndAI: Bool {
        didSet { defaults.set(telemetryPerformanceAndAI, forKey: Key.telemetryPerformanceAndAI) }
    }
    public var telemetryFeatureUsage: Bool {
        didSet { defaults.set(telemetryFeatureUsage, forKey: Key.telemetryFeatureUsage) }
    }
    public var savedTelemetryConsent: TelemetryConsentOptions {
        TelemetryConsentOptions(
            crashAndErrors: telemetryCrashAndErrors,
            performanceAndAI: telemetryPerformanceAndAI,
            featureUsage: telemetryFeatureUsage
        )
    }
    public var effectiveTelemetryConsent: TelemetryConsentOptions {
        savedTelemetryConsent.effective(for: updateChannel)
    }
    public var enableAnonymousTelemetry: Bool {
        get { effectiveTelemetryConsent.isAnyEnabled }
        set {
            telemetryCrashAndErrors = newValue
            telemetryPerformanceAndAI = newValue
            telemetryFeatureUsage = newValue
            defaults.set(newValue, forKey: Key.enableAnonymousTelemetry)
        }
    }
    public var didAcknowledgeTelemetryNotice: Bool {
        didSet { defaults.set(didAcknowledgeTelemetryNotice, forKey: Key.didAcknowledgeTelemetryNotice) }
    }
    public var enableAutoUpdateCheck: Bool {
        didSet { defaults.set(enableAutoUpdateCheck, forKey: Key.enableAutoUpdateCheck) }
    }
    public var skippedUpdateVersion: String {
        didSet { defaults.set(skippedUpdateVersion, forKey: Key.skippedUpdateVersion) }
    }
    public var dismissedAnnouncementIds: [String] {
        didSet { defaults.set(dismissedAnnouncementIds, forKey: Key.dismissedAnnouncementIds) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.inspectorLayout = InspectorLayoutPreferences(defaults: defaults)
        self.appearanceMode = defaults.string(forKey: Key.appearanceMode).flatMap(AppAppearanceMode.init(rawValue:)) ?? .system
        self.photoSortOrder = defaults.string(forKey: Key.photoSortOrder).flatMap(PhotoSortOrder.init(rawValue:)) ?? .newestFirst
        let savedSize = defaults.double(forKey: Key.gridItemSize)
        self.gridItemSize = savedSize >= 72 && savedSize <= 280 ? savedSize : 176
        self.showFavoriteBadge = defaults.object(forKey: Key.showFavoriteBadge) as? Bool ?? true
        self.showMediaTypeBadge = defaults.object(forKey: Key.showMediaTypeBadge) as? Bool ?? true
        self.showRawBadge = defaults.object(forKey: Key.showRawBadge) as? Bool ?? true
        self.showSourceBadge = defaults.object(forKey: Key.showSourceBadge) as? Bool ?? true
        self.groupByMonth = defaults.object(forKey: Key.groupByMonth) as? Bool ?? false

        self.gridTapBehavior = defaults.string(forKey: Key.gridTapBehavior).flatMap(GridTapBehavior.init(rawValue:)) ?? .openLightbox
        self.immersiveBehavior = defaults.string(forKey: Key.immersiveBehavior).flatMap(ImmersiveBehavior.init(rawValue:)) ?? .systemFullscreen
        self.lightboxQuality = defaults.string(forKey: Key.lightboxQuality).flatMap(LightboxQuality.init(rawValue:)) ?? .balanced
        self.autoPlayLivePhoto = defaults.object(forKey: Key.autoPlayLivePhoto) as? Bool ?? false
        self.hideChromeOnZoom = defaults.object(forKey: Key.hideChromeOnZoom) as? Bool ?? true

        self.enableIdleAnalysis = defaults.object(forKey: Key.enableIdleAnalysis) as? Bool ?? true
        self.enableAutoOCR = defaults.object(forKey: Key.enableAutoOCR) as? Bool ?? true
        self.enableFaceRecognition = defaults.object(forKey: Key.enableFaceRecognition) as? Bool ?? true
        let savedThreshold = defaults.double(forKey: Key.faceClusterThreshold)
        self.faceClusterThreshold = savedThreshold >= 0.48 && savedThreshold <= 0.78 ? savedThreshold : 0.60
        self.enableAIProvenance = defaults.object(forKey: Key.enableAIProvenance) as? Bool ?? true
        self.enableQualityAndDedup = defaults.object(forKey: Key.enableQualityAndDedup) as? Bool ?? true

        let savedBudget = defaults.integer(forKey: Key.cacheBudgetMB)
        let budget = savedBudget >= 512 ? savedBudget : 2048
        self.cacheBudgetMB = budget
        ThumbnailCache.shared.setDiskBudget(megabytes: budget)

        self.defaultExportDir = defaults.string(forKey: Key.defaultExportDir) ?? POTagsFormatters.defaultExportDirectory()
        self.defaultExportMode = defaults.string(forKey: Key.defaultExportMode).flatMap(ExportMode.init(rawValue:)) ?? .filesOnly
        self.enableXMPSidecar = defaults.object(forKey: Key.enableXMPSidecar) as? Bool ?? true
        self.embedNotesToPhotos = defaults.object(forKey: Key.embedNotesToPhotos) as? Bool ?? false
        self.stripLocationOnExport = defaults.object(forKey: Key.stripLocationOnExport) as? Bool ?? false

        self.externalModelDir = defaults.string(forKey: Key.externalModelDir) ?? POTagsFormatters.defaultExtensionsDirectory()
        self.enableSensitiveContentBlur = defaults.object(forKey: Key.enableSensitiveContentBlur) as? Bool ?? true
        self.enablePrivacySuggestions = defaults.object(forKey: Key.enablePrivacySuggestions) as? Bool ?? true
        self.enableAutoLUTRestore = defaults.object(forKey: Key.enableAutoLUTRestore) as? Bool ?? true
        self.autoFetchUnknownDeviceLUT = defaults.object(forKey: Key.autoFetchUnknownDeviceLUT) as? Bool ?? true
        self.preferredLUTByDevice = defaults.dictionary(forKey: Key.preferredLUTByDevice) as? [String: String] ?? [:]
        self.customLUTSearchDirs = defaults.stringArray(forKey: Key.customLUTSearchDirs) ?? []
        self.windowCloseBehavior = defaults.string(forKey: Key.windowCloseBehavior).flatMap(WindowCloseBehavior.init(rawValue:)) ?? .ask
        self.showMenuBarStatusItem = defaults.object(forKey: Key.showMenuBarStatusItem) as? Bool ?? true
        let legacyTelemetry = defaults.object(forKey: Key.enableAnonymousTelemetry) as? Bool ?? true
        self.updateChannel = defaults.string(forKey: Key.updateChannel).flatMap(UpdateChannel.init(rawValue:)) ?? .stable
        self.telemetryCrashAndErrors = defaults.object(forKey: Key.telemetryCrashAndErrors) as? Bool ?? legacyTelemetry
        self.telemetryPerformanceAndAI = defaults.object(forKey: Key.telemetryPerformanceAndAI) as? Bool ?? legacyTelemetry
        self.telemetryFeatureUsage = defaults.object(forKey: Key.telemetryFeatureUsage) as? Bool ?? legacyTelemetry
        self.didAcknowledgeTelemetryNotice = defaults.object(forKey: Key.didAcknowledgeTelemetryNotice) as? Bool ?? false
        self.enableAutoUpdateCheck = defaults.object(forKey: Key.enableAutoUpdateCheck) as? Bool ?? true
        self.skippedUpdateVersion = defaults.string(forKey: Key.skippedUpdateVersion) ?? ""
        self.dismissedAnnouncementIds = defaults.stringArray(forKey: Key.dismissedAnnouncementIds) ?? []
    }

    private enum Key {
        static let appearanceMode = "potags.pref.appearanceMode"
        static let photoSortOrder = "potags.pref.photoSortOrder"
        static let gridItemSize = "potags.pref.gridItemSize"
        static let showFavoriteBadge = "potags.pref.showFavoriteBadge"
        static let showMediaTypeBadge = "potags.pref.showMediaTypeBadge"
        static let showRawBadge = "potags.pref.showRawBadge"
        static let showSourceBadge = "potags.pref.showSourceBadge"
        static let groupByMonth = "potags.pref.groupByMonth"
        static let gridTapBehavior = "potags.pref.gridTapBehavior"
        static let immersiveBehavior = "potags.pref.immersiveBehavior"
        static let lightboxQuality = "potags.pref.lightboxQuality"
        static let autoPlayLivePhoto = "potags.pref.autoPlayLivePhoto"
        static let hideChromeOnZoom = "potags.pref.hideChromeOnZoom"
        static let enableIdleAnalysis = "potags.pref.enableIdleAnalysis"
        static let enableAutoOCR = "potags.pref.enableAutoOCR"
        static let enableFaceRecognition = "potags.pref.enableFaceRecognition"
        static let faceClusterThreshold = "potags.pref.faceClusterThreshold"
        static let enableAIProvenance = "potags.pref.enableAIProvenance"
        static let enableQualityAndDedup = "potags.pref.enableQualityAndDedup"
        static let cacheBudgetMB = "potags.pref.cacheBudgetMB"
        static let defaultExportDir = "potags.pref.defaultExportDir"
        static let defaultExportMode = "potags.pref.defaultExportMode"
        static let enableXMPSidecar = "potags.pref.enableXMPSidecar"
        static let embedNotesToPhotos = "potags.pref.embedNotesToPhotos"
        static let stripLocationOnExport = "potags.pref.stripLocationOnExport"
        static let externalModelDir = "potags.pref.externalModelDir"
        static let enableSensitiveContentBlur = "potags.pref.enableSensitiveContentBlur"
        static let enablePrivacySuggestions = "potags.pref.enablePrivacySuggestions"
        static let enableAutoLUTRestore = "potags.pref.enableAutoLUTRestore"
        static let autoFetchUnknownDeviceLUT = "potags.pref.autoFetchUnknownDeviceLUT"
        static let preferredLUTByDevice = "potags.pref.preferredLUTByDevice"
        static let customLUTSearchDirs = "potags.pref.customLUTSearchDirs"
        static let windowCloseBehavior = "potags.pref.windowCloseBehavior"
        static let showMenuBarStatusItem = "potags.pref.showMenuBarStatusItem"
        static let updateChannel = "potags.pref.updateChannel"
        static let telemetryCrashAndErrors = "potags.pref.telemetryCrashAndErrors"
        static let telemetryPerformanceAndAI = "potags.pref.telemetryPerformanceAndAI"
        static let telemetryFeatureUsage = "potags.pref.telemetryFeatureUsage"
        static let enableAnonymousTelemetry = "potags.pref.enableAnonymousTelemetry"
        static let didAcknowledgeTelemetryNotice = "potags.pref.didAcknowledgeTelemetryNotice"
        static let enableAutoUpdateCheck = "potags.pref.enableAutoUpdateCheck"
        static let skippedUpdateVersion = "potags.pref.skippedUpdateVersion"
        static let dismissedAnnouncementIds = "potags.pref.dismissedAnnouncementIds"
    }
}
