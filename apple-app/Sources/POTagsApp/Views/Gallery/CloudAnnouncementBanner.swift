import AppKit
import POTagsCore
import SwiftUI

public struct CloudNotificationOverlayHost: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    @ViewState private var dismissedUpdatePillVersion: String = ""

    private var shouldShowDisclosure: Bool {
        store.launchPhase == .workspace
            && store.cloudState.currentAnnouncement == nil
            && !store.preferences.didAcknowledgeTelemetryNotice
            && !store.isImmersivePreview
            && !store.isLightboxOpen
    }

    private var shouldShowUpdatePill: Bool {
        guard let version = store.cloudState.availableUpdate?.version else { return false }
        return store.launchPhase == .workspace
            && dismissedUpdatePillVersion != version
            && store.cloudState.currentAnnouncement == nil
            && store.preferences.didAcknowledgeTelemetryNotice
            && !store.isImmersivePreview
            && !store.isLightboxOpen
    }

    private var bottomClearance: CGFloat {
        let liftForBatchBar = store.selectionState.isMultiSelectMode && store.selectionState.selectionCount > 0
        return liftForBatchBar ? 88 : 76
    }

    public var body: some View {
        @Bindable var cloud = store.cloudState
        ZStack(alignment: .bottomTrailing) {
            Color.clear
                .allowsHitTesting(false)

            if let notice = store.cloudState.currentAnnouncement, !store.isImmersivePreview {
                AnnouncementFloatingCard(
                    notice: notice,
                    colorScheme: colorScheme,
                    onAction: { openActionURL(notice.actionUrl) },
                    onDismiss: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                            store.dismissAnnouncement(notice.id)
                        }
                    }
                )
                .padding(.trailing, store.showInspector ? 366 : 20)
                .padding(.bottom, bottomClearance)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            } else if shouldShowDisclosure {
                TelemetryDisclosureCard(
                    isBeta: store.preferences.updateChannel == .beta,
                    onCustomize: {
                        store.refreshTelemetryPreviewJSON()
                        store.cloudState.showTelemetryPreviewSheet = true
                    },
                    onDisable: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                            store.acknowledgeTelemetryNotice(keepEnabled: false)
                        }
                    },
                    onAcknowledge: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                            store.acknowledgeTelemetryNotice(keepEnabled: true)
                        }
                    }
                )
                .padding(.trailing, store.showInspector ? 366 : 20)
                .padding(.bottom, bottomClearance)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            } else if shouldShowUpdatePill, let release = store.cloudState.availableUpdate {
                UpdateAvailablePill(
                    version: release.version,
                    onOpen: { store.cloudState.showUpdateSheet = true },
                    onDismiss: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                            dismissedUpdatePillVersion = release.version
                        }
                    }
                )
                .padding(.trailing, store.showInspector ? 366 : 20)
                .padding(.bottom, bottomClearance)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(
            POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion),
            value: store.cloudState.currentAnnouncement?.id
        )
        .animation(
            POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion),
            value: store.preferences.didAcknowledgeTelemetryNotice
        )
        .animation(
            POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion),
            value: store.cloudState.availableUpdate?.version
        )
        .sheet(isPresented: $cloud.showUpdateSheet) {
            AppUpdateSheetView(store: store)
        }
        .sheet(isPresented: $cloud.showTelemetryPreviewSheet) {
            TelemetryPrivacySheetView(store: store)
        }
    }

    private func openActionURL(_ raw: String?) {
        guard let raw, let url = URL(string: raw), url.scheme?.lowercased() == "https" else { return }
        NSWorkspace.shared.open(url)
    }
}

private struct AnnouncementFloatingCard: View {
    let notice: RemoteAnnouncement
    let colorScheme: ColorScheme
    let onAction: () -> Void
    let onDismiss: () -> Void

    private var symbolName: String {
        switch notice.severity.lowercased() {
        case "critical": return "exclamationmark.triangle.fill"
        case "warning": return "exclamationmark.circle.fill"
        default: return "megaphone.fill"
        }
    }

    private var accentColor: Color {
        switch notice.severity.lowercased() {
        case "critical": return Color.red
        case "warning": return Color.orange
        default: return POTagsTheme.primaryText(for: colorScheme)
        }
    }

    private var hasValidAction: Bool {
        guard let raw = notice.actionUrl, let url = URL(string: raw) else { return false }
        return url.scheme?.lowercased() == "https"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: symbolName)
                    .font(POTagsTheme.iconRegular)
                    .foregroundStyle(accentColor)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    Text(notice.title)
                        .font(POTagsTheme.fontSubheadlineSemibold)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    Text(notice.body)
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                if notice.dismissible {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(POTagsTheme.iconMicro)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 24))
                    .help("关闭通知")
                }
            }

            if hasValidAction || notice.dismissible {
                HStack(spacing: 8) {
                    Spacer()
                    if notice.dismissible && hasValidAction {
                        Button("稍后", action: onDismiss)
                            .buttonStyle(InlineTextButtonStyle())
                    }
                    if hasValidAction {
                        Button(notice.actionLabel ?? "查看详情", action: onAction)
                            .buttonStyle(QuietSecondaryButtonStyle())
                    }
                }
            }
        }
        .padding(14)
        .frame(maxWidth: 360, alignment: .leading)
        .nativeLiquidGlassPanel(cornerRadius: 18)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct TelemetryDisclosureCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let isBeta: Bool
    let onCustomize: () -> Void
    let onDisable: () -> Void
    let onAcknowledge: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "hand.raised.fill")
                    .font(POTagsTheme.iconRegular)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .padding(.top, 2)

                Text("为持续优化识别准度与稳定性，POTags 默认共享匿名的错误与性能统计，绝不涉及照片与隐私。")
                    .font(POTagsTheme.fontFootnoteMedium)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                Button("自定义选项", action: onCustomize)
                    .buttonStyle(InlineTextButtonStyle(prominent: true))
                Button(isBeta ? "仅保留必需" : "全部关闭", action: onDisable)
                    .buttonStyle(InlineTextButtonStyle())
                Spacer()
                Button("知道了", action: onAcknowledge)
                    .buttonStyle(QuietSecondaryButtonStyle())
            }
        }
        .padding(14)
        .frame(maxWidth: 386, alignment: .leading)
        .nativeLiquidGlassPanel(cornerRadius: 18)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct UpdateAvailablePill: View {
    let version: String
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(spacing: 4) {
            Button(action: onOpen) {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(POTagsTheme.iconRegular)
                    Text("发现新版本 v\(version)")
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                }
                .padding(.leading, 14)
                .padding(.trailing, 6)
                .padding(.vertical, 9)
            }
            .buttonStyle(InlineTextButtonStyle(prominent: true))

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
                    .frame(width: 22, height: 22)
            }
            .buttonStyle(GhostIconButtonStyle(size: 22))
            .padding(.trailing, 8)
            .help("暂时隐藏更新提示")
        }
        .nativeLiquidGlassCapsule()
    }
}
