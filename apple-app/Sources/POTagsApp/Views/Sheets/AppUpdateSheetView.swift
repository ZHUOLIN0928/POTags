import AppKit
import POTagsCore
import SwiftUI

public struct AppUpdateSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    private var release: ReleaseUpdateInfo? {
        store.cloudState.availableUpdate
    }

    private var phase: UpdatePhase {
        store.cloudState.updatePhase
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 14) {
                Image(systemName: "sparkles")
                    .font(POTagsTheme.iconActionLarge)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .frame(width: 48, height: 48)
                    .background(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                    )

                VStack(alignment: .leading, spacing: 4) {
                    Text("发现 POTags 新版本")
                        .font(POTagsTheme.fontTitle3)
                    if let release {
                        HStack(spacing: 6) {
                            Text("v\(CloudServiceConfig.currentAppVersion)")
                                .foregroundStyle(.secondary)
                            Image(systemName: "arrow.right")
                                .font(POTagsTheme.iconMicro)
                                .foregroundStyle(.secondary)
                            Text("v\(release.version)")
                                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        }
                        .font(POTagsTheme.fontSubheadlineMedium)
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 3)
                        .background(
                            Capsule(style: .continuous)
                                .fill(POTagsTheme.surface(for: colorScheme))
                        )
                    }
                }
                Spacer()
                if store.cloudState.isUpdateSigned {
                    Label("Ed25519 签名校验保护", systemImage: "checkmark.shield.fill")
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            Capsule(style: .continuous)
                                .fill(POTagsTheme.surface(for: colorScheme))
                        )
                }
            }

            if case .error(let message) = phase {
                InlineFeedbackBanner(message: message, isError: true) {
                    store.cloudState.updatePhase = .available
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text("更新内容")
                        .font(POTagsTheme.fontCaptionSemibold)
                        .foregroundStyle(.secondary)

                    Text(release?.notes?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                         ? (release?.notes ?? "")
                         : "包含稳定性改进与性能优化。")
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(14)
            }
            .frame(maxWidth: .infinity, minHeight: 150, maxHeight: 240)
            .quietSurfaceCard(cornerRadius: 14)

            if case .downloading(let progress) = phase {
                VStack(alignment: .leading, spacing: 6) {
                    ProgressView(value: progress)
                    Text("正在下载更新包… \(Int((progress * 100).rounded()))%")
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            } else if case .verifying = phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在校验 SHA-256 与 Ed25519 数字签名…")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(.secondary)
                }
            } else if case .installing = phase {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("正在应用更新并准备重启…")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(.secondary)
                }
            }

            HStack(spacing: 10) {
                if let release, !phase.isBusy {
                    Button("跳过此版本") {
                        store.skipAvailableUpdate()
                    }
                    .buttonStyle(InlineTextButtonStyle())
                    .accessibilityLabel("跳过版本 \(release.version)")
                }
                Spacer()
                Button("稍后") {
                    store.cloudState.showUpdateSheet = false
                    dismiss()
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(phase.isBusy)

                Button(primaryActionTitle) {
                    Task { await store.downloadAndInstallAvailableUpdate() }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(phase.isBusy || !store.cloudState.isUpdateSigned)
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(POTagsTheme.canvas(for: colorScheme))
    }

    private var primaryActionTitle: String {
        switch phase {
        case .readyToInstall: return "重启并应用更新"
        case .downloading, .verifying: return "正在准备..."
        case .installing: return "正在重启..."
        default: return "下载并安装更新"
        }
    }
}

public struct TelemetryPreviewSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore
    @ViewState private var copiedFeedback: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(POTagsTheme.iconLarge)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                VStack(alignment: .leading, spacing: 2) {
                    Text("匿名诊断数据预览")
                        .font(POTagsTheme.fontTitle3)
                    Text("仅包含下方白名单统计字段，不含任何照片路径、文件名或个人身份信息。")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if copiedFeedback {
                InlineFeedbackBanner(message: "已复制预览 JSON") {
                    copiedFeedback = false
                }
            }

            ScrollView {
                Text(store.cloudState.telemetryPreviewJSON.isEmpty ? "{}" : store.cloudState.telemetryPreviewJSON)
                    .font(POTagsTheme.fontMono)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(maxWidth: .infinity, minHeight: 240, maxHeight: 360)
            .quietSurfaceCard(cornerRadius: 14)

            HStack(spacing: 10) {
                Button("复制") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(store.cloudState.telemetryPreviewJSON, forType: .string)
                    copiedFeedback = true
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                if store.preferences.enableAnonymousTelemetry {
                    Button("立即关闭遥测") {
                        store.acknowledgeTelemetryNotice(keepEnabled: false)
                        store.cloudState.showTelemetryPreviewSheet = false
                        dismiss()
                    }
                    .buttonStyle(DestructiveSecondaryButtonStyle())
                }

                Spacer()

                Button("关闭") {
                    store.cloudState.showTelemetryPreviewSheet = false
                    dismiss()
                }
                .buttonStyle(PrimaryActionButtonStyle())
            }
        }
        .padding(24)
        .frame(width: 560)
        .background(POTagsTheme.canvas(for: colorScheme))
        .onAppear {
            store.refreshTelemetryPreviewJSON()
        }
    }
}
