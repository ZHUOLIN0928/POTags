import SwiftUI
import POTagsCore

/// 设置 -> 模型管理分栏（统一内置能力与本地 ONNX 模型绿/灰状态指示点 + 缺失一键在线下载）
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

            SettingsGroupCard("内置能力") {
                SettingsModelStatusRow(
                    title: "文字识别",
                    infoHint: "通过 Apple Vision 本地提取照片中的中英文与数字文本。",
                    status: "已就绪",
                    isReady: true,
                    showReadyIndicator: true
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "人物识别",
                    infoHint: "本地检测画面中的人脸区域并支持按阈值聚类人物。",
                    status: "已就绪",
                    isReady: true,
                    showReadyIndicator: true
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "画质与重复检测",
                    infoHint: "内置感知哈希（pHash/dHash）、焦平面锐度与曝光分析，无需下载额外模型。",
                    status: "已就绪",
                    isReady: true,
                    showReadyIndicator: true
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "视频时间轴与语义解析",
                    infoHint: "基于 macOS AVFoundation 硬件抽帧与去冗余，复用 OCR / YOLOX / SigLIP2 管线并生成可跳转关键段。",
                    status: store.rpcConnected ? "已就绪" : "待连接服务",
                    isReady: store.rpcConnected,
                    showReadyIndicator: true
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "模型闲置内存回收",
                    infoHint: "本地 ONNX 推理会话空闲超时后自动释放，可在「智能整理 → 性能与闲时」自定义时长。",
                    status: unloadTTLText,
                    isReady: true,
                    showReadyIndicator: true
                )
            }

            SettingsGroupCard("本地推理模型（已就绪 \(inventory.readyCount)/\(inventory.totalCount)）") {
                ForEach(Array(LocalModelPackID.allCases.enumerated()), id: \.element.id) { idx, pack in
                    if idx > 0 { SettingsRowDivider() }
                    let ready = inventory.isReady(pack)
                    SettingsModelStatusRow(
                        title: pack.title,
                        infoHint: pack.infoHint,
                        status: inventory.statusLabel(for: pack),
                        isReady: ready,
                        showReadyIndicator: true,
                        downloadState: downloads.state(for: pack),
                        onDownload: ready ? nil : {
                            downloads.downloadPack(pack, to: store.preferences.externalModelDir) {
                                store.performancePrefs.setPackEnabled(pack, enabled: true)
                            }
                        },
                        onCancelDownload: {
                            downloads.cancelDownload(pack)
                        }
                    )
                }
                SettingsRowDivider()
                HStack(spacing: 10) {
                    Button("刷新检测") { refreshInventory(showFeedback: true) }
                        .buttonStyle(QuietSecondaryButtonStyle())
                    if inventory.readyCount < inventory.totalCount {
                        Button("下载全部缺失模型") {
                            downloads.downloadAllMissing(to: store.preferences.externalModelDir) { pack in
                                store.performancePrefs.setPackEnabled(pack, enabled: true)
                            }
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(downloads.isAnyDownloading())
                    }
                    Button("在访达中打开模型目录") { openModelDirectory() }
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
                        Text(POTagsFormatters.shortPathDisplay(store.preferences.externalModelDir))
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
                .help(store.preferences.externalModelDir)
            }
        }
        .onAppear { refreshInventory(showFeedback: false) }
        .onChange(of: store.preferences.externalModelDir) { _, _ in
            refreshInventory(showFeedback: false)
        }
    }

    private func refreshInventory(showFeedback: Bool) {
        store.modelDownloads.refresh(modelDir: store.preferences.externalModelDir)
        let probed = store.modelDownloads.inventory
        guard showFeedback else { return }
        feedbackIsError = false
        if !probed.directoryExists {
            feedbackMessage = "未找到模型目录，可直接点击「下载」自动创建并获取模型。"
        } else {
            feedbackMessage = "已完成检测：本地模型已就绪 \(probed.readyCount)/\(probed.totalCount)。"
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
