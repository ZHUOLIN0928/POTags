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
                    let runtime = store.daemonPackStatus(for: pack)
                    let stateText: String = {
                        guard let runtime else { return "已就绪" }
                        if !runtime.enabled { return "已停用" }
                        if runtime.loaded { return "运行中" }
                        return runtime.available ? "已就绪" : "待同步"
                    }()
                    Label(stateText, systemImage: runtime?.enabled == false ? "pause.circle" : "checkmark")
                        .font(POTagsTheme.fontFootnoteMedium)
                        .foregroundStyle(runtime?.loaded == true ? Color.accentColor : Color.secondary)
                        .help(downloads.inventory.resolvedModelRoot)
                    let prefs = store.performancePrefs
                    Toggle("启用推理", isOn: Binding(
                        get: { prefs.isPackEnabled(pack) },
                        set: { enabled in
                            prefs.setPackEnabled(pack, enabled: enabled)
                            Task { await store.handleModelConfigurationChanged() }
                        }
                    ))
                    .font(POTagsTheme.fontFootnoteMedium)
                    .toggleStyle(.switch)
                    .fixedSize()
                    .accessibilityLabel("启用 \(pack.shortTitle) 本地推理")
                    .help("开启或停用此模型并立即热更新本地推理引擎状态。")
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
