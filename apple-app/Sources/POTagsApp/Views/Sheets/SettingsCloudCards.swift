import POTagsCore
import SwiftUI

struct SettingsUpdateCardView: View {
    @Bindable var store: AppStore

    var body: some View {
        @Bindable var prefs = store.preferences
        SettingsGroupCard("软件更新") {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前版本")
                        .font(POTagsTheme.fontBody)
                    Text(store.cloudState.statusSummary)
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Text("v\(CloudServiceConfig.currentAppVersion)")
                    .font(POTagsTheme.fontSubheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button(store.cloudState.updatePhase == .checking ? "检查中..." : "检查更新") {
                    Task {
                        await store.checkForUpdatesNow(userInitiated: true)
                        if store.cloudState.showUpdateSheet {
                            SettingsWindowView.bringMainWindowToFront()
                        }
                    }
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(store.cloudState.updatePhase.isBusy)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            SettingsRowDivider()
            SettingsToggleRow(
                title: "自动检查更新",
                infoHint: "启动时静默检查签名版本与重要公告，下载安装前会校验 SHA-256 与 Ed25519 数字签名。",
                isOn: $prefs.enableAutoUpdateCheck
            )

            if let available = store.cloudState.availableUpdate {
                SettingsRowDivider()
                SettingsActionRow(
                    title: "发现新版本 v\(available.version)",
                    buttonTitle: "查看更新"
                ) {
                    store.cloudState.showUpdateSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
            }
        }
    }
}

struct SettingsTelemetryCardView: View {
    @Bindable var store: AppStore

    private static let sentFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private var lastSentLabel: String {
        if let date = store.cloudState.lastTelemetrySentAt {
            return Self.sentFormatter.string(from: date)
        }
        return "尚未上报"
    }

    var body: some View {
        @Bindable var prefs = store.preferences
        SettingsGroupCard("匿名诊断与遥测") {
            SettingsToggleRow(
                title: "匿名诊断与遥测",
                infoHint: "仅上报设备型号层级、版本号、图库数量分桶及管线成功/失败计数，绝不含任何文件路径、照片名或个人身份信息。",
                isOn: $prefs.enableAnonymousTelemetry
            )

            SettingsRowDivider()
            HStack(spacing: 12) {
                Text("最近上报")
                    .font(POTagsTheme.fontBody)
                Spacer()
                Text(lastSentLabel)
                    .font(POTagsTheme.fontFootnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)

            SettingsRowDivider()
            HStack(spacing: 10) {
                Button("预览将上报的数据") {
                    store.refreshTelemetryPreviewJSON()
                    store.cloudState.showTelemetryPreviewSheet = true
                    SettingsWindowView.bringMainWindowToFront()
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Button("重置匿名标识") {
                    store.resetAnonymousTelemetryId()
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                Spacer()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
    }
}
