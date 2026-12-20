import Foundation
import SwiftUI
import POTagsCore

public enum UpdatePhase: Equatable, Sendable {
    case idle
    case checking
    case upToDate
    case available
    case downloading(Double)
    case verifying
    case readyToInstall
    case installing
    case error(String)

    public var isBusy: Bool {
        switch self {
        case .checking, .downloading, .verifying, .installing:
            return true
        case .idle, .upToDate, .available, .readyToInstall, .error:
            return false
        }
    }
}

@MainActor
@Observable
public final class CloudUpdateState {
    public var availableUpdate: ReleaseUpdateInfo?
    public var manifestPublicKey: String = CloudServiceConfig.releasePublicKeyBase64
    public var activeAnnouncements: [RemoteAnnouncement] = []
    public var updatePhase: UpdatePhase = .idle
    public var showUpdateSheet: Bool = false
    public var showTelemetryPreviewSheet: Bool = false
    public var telemetryPreviewPayload: TelemetryReportPayload?
    public var telemetryPreviewJSON: String = ""
    public var lastCheckedAt: Date?
    public var lastTelemetrySentAt: Date?
    public var anonymousInstallId: String
    public var verifiedArchiveURL: URL?

    @ObservationIgnored public var didBootstrapCloudServices: Bool = false

    public init() {
        self.anonymousInstallId = TelemetryService.installId()
        self.lastTelemetrySentAt = TelemetryService.lastSentAt()
    }

    public var currentAnnouncement: RemoteAnnouncement? {
        activeAnnouncements.first
    }

    public var isUpdateSigned: Bool {
        guard let sig = availableUpdate?.ed25519Sig else { return false }
        return !sig.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var statusSummary: String {
        switch updatePhase {
        case .idle:
            if let lastCheckedAt {
                return "上次检查：\(Self.shortTimeFormatter.string(from: lastCheckedAt))"
            }
            return "尚未检查更新"
        case .checking:
            return "正在检查更新..."
        case .upToDate:
            return "已是最新版本"
        case .available:
            if let ver = availableUpdate?.version {
                return "发现新版本 v\(ver)"
            }
            return "发现新版本"
        case .downloading(let progress):
            return "正在下载 \(Int((progress * 100).rounded()))%"
        case .verifying:
            return "正在校验 Ed25519 签名..."
        case .readyToInstall:
            return "校验通过，准备重启安装"
        case .installing:
            return "正在应用更新并重启..."
        case .error(let message):
            return message
        }
    }

    private static let shortTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()
}
