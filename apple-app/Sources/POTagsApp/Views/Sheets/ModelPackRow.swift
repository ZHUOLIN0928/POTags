import SwiftUI

/// The directory probe can attest to files, not to the daemon's active models.
struct ModelPackRow: View {
    @Bindable var store: AppStore
    let pack: LocalModelPackID

    var body: some View {
        let downloads = store.modelDownloads
        HStack(spacing: 10) {
            Text(pack.shortTitle)
                .font(POTagsTheme.fontBody)
                .lineLimit(2)
                .help(pack.summary)
            InfoHintButton(pack.infoHint)
            Spacer(minLength: 4)
            switch downloads.state(for: pack) {
            case .downloading(let progress, let detail):
                if progress > 0 {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 72)
                        .accessibilityLabel("正在下载 \(pack.shortTitle)")
                    Text(progress, format: .percent.precision(.fractionLength(0)))
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .help(detail)
                } else {
                    ProgressView()
                        .progressViewStyle(.linear)
                        .frame(width: 104)
                        .accessibilityLabel("正在下载 \(pack.shortTitle)")
                        .help(detail)
                }
                Button {
                    downloads.cancelDownload(pack)
                } label: {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 24))
                .help("取消下载")
                .accessibilityLabel("取消下载 \(pack.shortTitle)")
            case .failed(let error):
                Image(systemName: "exclamationmark.circle")
                    .foregroundStyle(Color.red)
                    .help(error)
                    .accessibilityLabel(error)
                downloadButton("重试")
            case .idle:
                if downloads.isReady(pack) {
                    Label("已下载", systemImage: "checkmark")
                        .font(POTagsTheme.fontFootnoteMedium)
                        .foregroundStyle(.secondary)
                        .help(downloads.inventory.resolvedModelRoot)
                    // This is a persisted UI preference, not an inference switch.
                    let prefs = store.performancePrefs
                    Toggle("仅存偏好，暂不生效", isOn: Binding(
                        get: { prefs.isPackEnabled(pack) },
                        set: { prefs.setPackEnabled(pack, enabled: $0) }
                    ))
                    .font(POTagsTheme.fontFootnoteMedium)
                    .toggleStyle(.switch)
                    .fixedSize()
                    .accessibilityLabel("\(pack.shortTitle) 使用偏好，暂不生效")
                    .help("只记录是否希望使用该模型，不改变当前服务的运行状态。")
                } else {
                    let status = downloads.inventory.statusLabel(for: pack)
                    Text(status == "未下载" ? pack.sizeLabel : status)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    downloadButton("下载")
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func downloadButton(_ title: String) -> some View {
        Button(title) {
            store.modelDownloads.downloadPack(pack, to: store.preferences.externalModelDir)
        }
        .buttonStyle(QuietSecondaryButtonStyle())
        .accessibilityLabel("\(title) \(pack.shortTitle)")
        .help("\(title) \(pack.shortTitle) · \(pack.sizeLabel)")
    }
}
