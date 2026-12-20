import POTagsCore
import SwiftUI

struct SettingsUpdateCardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    @ViewState private var showBetaConfirm: Bool = false

    private var channelBinding: Binding<UpdateChannel> {
        Binding(
            get: { store.preferences.updateChannel },
            set: { newChannel in
                if newChannel == .beta && store.preferences.updateChannel == .stable {
                    showBetaConfirm = true
                } else {
                    showBetaConfirm = false
                    store.setUpdateChannel(newChannel)
                }
            }
        )
    }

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
            SettingsPickerRow(
                title: "更新频道",
                infoHint: "正式版稳定可靠且可自由关闭全部诊断项；测试版可抢先体验最新功能。",
                selection: channelBinding,
                options: UpdateChannel.allCases.map { LiquidGlassMenuOption(title: $0.displayName, value: $0) }
            )

            if showBetaConfirm && store.preferences.updateChannel == .stable {
                VStack(alignment: .leading, spacing: 10) {
                    Text("加入测试版频道可抢先体验最新功能。测试版期间将自动开启匿名的「错误与崩溃报告」与「AI 识别与性能统计」（不含任何照片、文件名与路径）；随时切回正式版即可自由关闭。")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)

                    HStack(spacing: 8) {
                        Button("确认加入测试版") {
                            showBetaConfirm = false
                            store.setUpdateChannel(.beta)
                        }
                        .buttonStyle(PrimaryActionButtonStyle())
                        Button("取消") {
                            showBetaConfirm = false
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        Spacer()
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(POTagsTheme.elevatedSurface(for: colorScheme).opacity(0.65))
            }

            SettingsRowDivider()
            SettingsToggleRow(
                title: "自动检查更新",
                infoHint: "启动时静默检查签名版本与重要公告，下载安装前会校验 SHA-256 与 Ed25519 数字签名。",
                isOn: $prefs.enableAutoUpdateCheck
            )

            if let available = store.cloudState.availableUpdate {
                SettingsRowDivider()
                let isBetaVer = available.channel?.lowercased() == UpdateChannel.beta.rawValue
                    || !(SemVer(string: available.version)?.prerelease.isEmpty ?? true)
                SettingsActionRow(
                    title: isBetaVer ? "发现新测试版 v\(available.version)" : "发现新版本 v\(available.version)",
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
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    private static let sentFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private var isBeta: Bool {
        store.preferences.updateChannel == .beta
    }

    private var lastSentLabel: String {
        if let date = store.cloudState.lastTelemetrySentAt {
            return Self.sentFormatter.string(from: date)
        }
        return "尚未上报"
    }

    private var crashBinding: Binding<Bool> {
        isBeta
            ? .constant(true)
            : Binding(
                get: { store.preferences.telemetryCrashAndErrors },
                set: {
                    store.preferences.telemetryCrashAndErrors = $0
                    store.refreshTelemetryPreviewJSON()
                }
            )
    }

    private var performanceBinding: Binding<Bool> {
        isBeta
            ? .constant(true)
            : Binding(
                get: { store.preferences.telemetryPerformanceAndAI },
                set: {
                    store.preferences.telemetryPerformanceAndAI = $0
                    store.refreshTelemetryPreviewJSON()
                }
            )
    }

    private var featureBinding: Binding<Bool> {
        Binding(
            get: { store.preferences.telemetryFeatureUsage },
            set: {
                store.preferences.telemetryFeatureUsage = $0
                store.refreshTelemetryPreviewJSON()
            }
        )
    }

    var body: some View {
        SettingsGroupCard("匿名诊断与使用数据") {
            TelemetryConsentToggleRow(
                title: "错误与崩溃自动报告",
                subtitle: "匿名错误类型计数与引擎异常回退，不含路径与文件内容",
                isOn: crashBinding,
                isRequiredInBeta: isBeta
            )
            SettingsRowDivider()
            TelemetryConsentToggleRow(
                title: "AI 识别与性能统计",
                subtitle: "图库规模档位与各识别引擎完成/失败统计",
                isOn: performanceBinding,
                isRequiredInBeta: isBeta
            )
            SettingsRowDivider()
            TelemetryConsentToggleRow(
                title: "功能使用情况统计",
                subtitle: "常用功能入口的匿名调用次数，不含搜索词与照片信息",
                isOn: featureBinding,
                isRequiredInBeta: false
            )

            if isBeta {
                SettingsRowDivider()
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(.secondary)
                    Text("测试版需保留崩溃与性能诊断以定位问题，切回正式版即可自由关闭")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }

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
                Button("查看共享内容详情") {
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

struct TelemetryConsentToggleRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    let subtitle: String
    @Binding var isOn: Bool
    let isRequiredInBeta: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(POTagsTheme.fontBody)
                    if isRequiredInBeta {
                        Text("测试版必需")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Capsule(style: .continuous)
                                    .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                            )
                    }
                }
                Text(subtitle)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 10)
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .disabled(isRequiredInBeta)
                .opacity(isRequiredInBeta ? 0.55 : 1.0)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}
