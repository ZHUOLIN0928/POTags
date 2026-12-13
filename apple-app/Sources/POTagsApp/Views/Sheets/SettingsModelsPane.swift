import SwiftUI
import POTagsCore

/// Installed files, current engine connection and resource preferences are distinct.
struct SettingsModelsPane: View {
    @Bindable var store: AppStore
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false

    private var unloadTTLText: String {
        let secs = store.performancePrefs.modelUnloadTTLSeconds
        if secs <= 0 { return "常驻内存" }
        if secs < 60 { return "\(secs) 秒后释放" }
        return "\(secs / 60) 分钟后释放"
    }

    var body: some View {
        let downloads = store.modelDownloads
        let inventory = downloads.inventory
        VStack(alignment: .leading, spacing: 18) {
            if let message = feedbackMessage ?? downloads.lastFeedbackMessage {
                let isErr = feedbackMessage != nil ? feedbackIsError : downloads.lastFeedbackIsError
                InlineFeedbackBanner(message: message, isError: isErr) {
                    feedbackMessage = nil
                    downloads.lastFeedbackMessage = nil
                }
            }

            SettingsGroupCard("本机处理") {
                SettingsModelStatusRow(
                    title: "文字、人物与画质识别",
                    infoHint: "本机可识别照片中的文字与人脸，并筛选重复、模糊或曝光异常的照片。",
                    status: "无需下载",
                    showReadyIndicator: false
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "视频时间轴",
                    infoHint: "抽取关键帧，定位匹配的片段。语义检索还需要 SigLIP2 模型。",
                    status: store.rpcConnected ? "引擎已连接" : "待连接引擎",
                    isReady: store.rpcConnected
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "模型闲置回收",
                    infoHint: "可在「智能整理 → 性能与闲时」调整模型的闲置时长。",
                    status: unloadTTLText,
                    showReadyIndicator: false
                )
            }

            SettingsGroupCard("扩展模型（已下载 \(inventory.readyCount)/\(inventory.totalCount)）") {
                ForEach(Array(LocalModelPackID.allCases.enumerated()), id: \.element.id) { idx, pack in
                    if idx > 0 { SettingsRowDivider() }
                    ModelPackRow(store: store, pack: pack)
                }
                SettingsRowDivider()
                HStack(spacing: 10) {
                    Button("重新检测") { Task { await refreshInventory(showFeedback: true) } }
                        .buttonStyle(QuietSecondaryButtonStyle())
                    if inventory.readyCount < inventory.totalCount {
                        Button("下载缺失模型") {
                            feedbackMessage = nil
                            Task { await downloads.downloadAllMissing(to: store.preferences.externalModelDir) }
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(downloads.isAnyDownloading())
                    }
                    Button("在访达中显示") { openModelDirectory() }
                        .buttonStyle(QuietSecondaryButtonStyle())
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            SettingsGroupCard("模型存储") {
                Button {
                    if let picked = POTagsFormatters.pickDirectory(
                        title: "选择模型存放位置",
                        initialPath: store.preferences.externalModelDir
                    ) {
                        store.preferences.externalModelDir = picked
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("模型存放位置").font(POTagsTheme.fontBody)
                        Spacer()
                        Text(POTagsFormatters.shortPathDisplay(
                            downloads.inventory.resolvedModelRoot.isEmpty
                                ? store.preferences.externalModelDir
                                : downloads.inventory.resolvedModelRoot
                        ))
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Image(systemName: "chevron.right")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 0, fillWhenIdle: false))
                .disabled(downloads.isAnyDownloading())
                .help(downloads.isAnyDownloading() ? "下载完成后可更改位置" : store.preferences.externalModelDir)
            }
        }
        .task(id: store.preferences.externalModelDir) {
            feedbackMessage = nil
            await refreshInventory(showFeedback: false)
        }
    }

    private func refreshInventory(showFeedback: Bool) async {
        await store.handleModelConfigurationChanged()
        let probed = store.modelDownloads.inventory
        guard showFeedback else { return }
        feedbackIsError = false
        if !probed.directoryExists {
            feedbackMessage = "尚未建立模型目录"
        } else {
            feedbackMessage = "已检测到本地模型 \(probed.readyCount)/\(probed.totalCount)（\(probed.resolvedModelRoot)）。"
        }
    }

    private func openModelDirectory() {
        if let error = LocalModelInventory.openModelDirectoryInFinder(store.preferences.externalModelDir) {
            feedbackIsError = true
            feedbackMessage = error
        } else {
            feedbackMessage = nil
        }
    }
}
