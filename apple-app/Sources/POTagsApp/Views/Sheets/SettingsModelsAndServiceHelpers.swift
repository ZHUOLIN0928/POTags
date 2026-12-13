import SwiftUI

/// Apple 极简风格模型与能力状态行（统一绿/灰状态点 + 可选下载进度与按钮）
struct SettingsModelStatusRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let title: String
    var infoHint: String? = nil
    let status: String
    var isReady: Bool = true
    var showReadyIndicator: Bool = true
    var downloadState: ModelPackDownloadState = .idle
    var onDownload: (() -> Void)? = nil
    var onCancelDownload: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
                .font(POTagsTheme.fontBody)
            if let infoHint {
                InfoHintButton(infoHint)
            }
            Spacer()
            switch downloadState {
            case .downloading(let progress, let detail):
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 76)
                    Text(detail)
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if let onCancelDownload {
                        Button {
                            onCancelDownload()
                        } label: {
                            Image(systemName: "xmark")
                                .font(POTagsTheme.iconMicro)
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 22))
                        .help("取消下载")
                    }
                }
            default:
                if !isReady, let onDownload {
                    Button("下载", action: onDownload)
                        .buttonStyle(QuietSecondaryButtonStyle())
                }
                HStack(spacing: 6) {
                    if showReadyIndicator {
                        Circle()
                            .fill(isReady ? Color.green.opacity(0.9) : Color.secondary.opacity(0.45))
                            .frame(width: 6, height: 6)
                    }
                    Text(status)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .foregroundStyle(isReady ? POTagsTheme.primaryText(for: colorScheme).opacity(0.84) : .secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(POTagsTheme.elevatedSurface(for: colorScheme).opacity(isReady ? 1.0 : 0.65))
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }
}

/// 本地 Rust 引擎连接状态快捷行（未连接提供一键探测，已连接展示绿点 + 引擎版本号）
struct SettingsLocalServiceStatusRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    let isProbing: Bool
    let onProbe: () -> Void

    private var connectedStatusLabel: String {
        if let msg = store.rpcPingStatusMessage, !msg.isEmpty, msg.contains("已连接") {
            return msg
        }
        return "已连接"
    }

    var body: some View {
        HStack(spacing: 8) {
            Text("本地整理引擎")
                .font(POTagsTheme.fontBody)
            InfoHintButton("驱动 SigLIP2 混合语义搜索、YOLOX 物体检测、YuNet/SFace 人脸特征与画质去重，并支持自定义内存上限与闲时自动卸载。")
            Spacer()
            if store.rpcConnected {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.green)
                        .frame(width: 7, height: 7)
                    Text(connectedStatusLabel)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme).opacity(0.88))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule(style: .continuous)
                        .fill(POTagsTheme.elevatedSurface(for: colorScheme))
                )
            } else {
                Button(isProbing ? "正在检测…" : "检测本地服务", action: onProbe)
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(isProbing)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }
}
