import SwiftUI
import AppKit
import POTagsCore

/// 设置 -> 通用、浏览、智能整理、模型管理分栏
struct SettingsGeneralPane: View {
    @Bindable var store: AppStore

    private var densityBinding: Binding<GridDensityPreset> {
        Binding(
            get: { GridDensityPreset.nearest(for: store.preferences.gridItemSize) },
            set: { store.preferences.gridItemSize = $0.itemSize }
        )
    }

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroupCard("显示") {
                SettingsPickerRow(
                    title: "外观",
                    selection: $prefs.appearanceMode,
                    options: AppAppearanceMode.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "照片排序",
                    selection: $prefs.photoSortOrder,
                    options: PhotoSortOrder.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "网格大小",
                    selection: densityBinding,
                    options: GridDensityPreset.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
            }

            SettingsGroupCard("照片角标") {
                SettingsToggleRow(title: "显示收藏标记", isOn: $prefs.showFavoriteBadge)
                SettingsRowDivider()
                SettingsToggleRow(title: "显示实况与视频时长", isOn: $prefs.showMediaTypeBadge)
                SettingsRowDivider()
                SettingsToggleRow(title: "显示 RAW 标记", isOn: $prefs.showRawBadge)
                SettingsRowDivider()
                SettingsToggleRow(title: "显示来源标记", isOn: $prefs.showSourceBadge)
            }

            SettingsGroupCard("窗口与后台运行") {
                SettingsPickerRow(
                    title: "关闭主窗口时",
                    infoHint: "选择转入后台后，扫描与 AI 计算任务将在菜单栏常驻继续推进；选择完全退出时会自动保存计算断点。",
                    selection: $prefs.windowCloseBehavior,
                    options: WindowCloseBehavior.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "在顶部菜单栏显示状态图标",
                    infoHint: "方便随时查看后台计算进度、一键暂停/继续或快速唤回主窗口。",
                    isOn: $prefs.showMenuBarStatusItem
                )
            }

            SettingsGroupCard("欢迎引导") {
                SettingsActionRow(
                    title: "首次使用引导",
                    infoHint: "仅在首次配置或手动点击时打开，日常启动应用会直接进入当前图库。",
                    buttonTitle: "重新打开"
                ) {
                    store.showRestartOnboardingConfirm = true
                    SettingsWindowView.bringMainWindowToFront()
                }
            }
            SettingsUpdateCardView(store: store)

            SettingsGroupCard("关于 POTags") {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("应用版本")
                            .font(POTagsTheme.fontBody)
                        Text(engineVersionSummary)
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(SettingsWindowView.fullAppVersionDisplay)
                        .font(POTagsTheme.fontSubheadline)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("复制") {
                        copyVersionDiagnostic()
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
        .onChange(of: store.preferences.photoSortOrder) { _, _ in
            store.applySortOrderChange()
        }
    }

    private var engineVersionSummary: String {
        if let ping = store.rpcPingStatusMessage, !ping.isEmpty, store.rpcConnected {
            return "本地引擎：\(ping)"
        }
        return "本地引擎：未连接"
    }

    private func copyVersionDiagnostic() {
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let summary = "POTags \(SettingsWindowView.fullAppVersionDisplay) | \(engineVersionSummary) | macOS \(os)"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        store.showToast("已复制版本信息")
    }
}

struct SettingsBrowsingPane: View {
    @Bindable var store: AppStore

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroupCard("照片浏览") {
                SettingsPickerRow(
                    title: "单击照片",
                    selection: $prefs.gridTapBehavior,
                    options: GridTapBehavior.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "全屏方式",
                    selection: $prefs.immersiveBehavior,
                    options: ImmersiveBehavior.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "预览画质",
                    infoHint: "控制大图查看时的解码清晰度。标准更快更省内存，高清保留更多放大细节。",
                    selection: $prefs.lightboxQuality,
                    options: LightboxQuality.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
            }

            SettingsGroupCard("播放与控制") {
                SettingsToggleRow(title: "自动播放实况照片", isOn: $prefs.autoPlayLivePhoto)
                SettingsRowDivider()
                SettingsToggleRow(title: "缩放时隐藏控制条", isOn: $prefs.hideChromeOnZoom)
                SettingsRowDivider()
                SettingsPlaceholderToggleRow(
                    title: "极速筛选模式",
                    infoHint: "通过上下滑动手势快速浏览并标记保留、收藏或跳过连拍照片。"
                )
            }
        }
    }
}

struct SettingsIntelligencePane: View {
    @Bindable var store: AppStore
    @ViewState private var inventory: LocalModelInventory = .empty(rootPath: "")
    @ViewState private var isProbingService: Bool = false
    @ViewState private var serviceFeedback: String?
    @ViewState private var serviceFeedbackIsError: Bool = false
    @ViewState private var thresholdDebounceTask: Task<Void, Never>?

    var body: some View {
        @Bindable var prefs = store.preferences
        let semanticReady = inventory.semanticSearchReady(rpcConnected: store.rpcConnected)
        let libraryIsEmpty = store.totalLibraryAssetCount == 0 && store.cachedAllAssets.isEmpty
        VStack(alignment: .leading, spacing: 18) {
            if let serviceFeedback {
                InlineFeedbackBanner(message: serviceFeedback, isError: serviceFeedbackIsError) {
                    self.serviceFeedback = nil
                }
            }

            SettingsGroupCard("本地整理") {
                SettingsToggleRow(
                    title: "闲时自动整理",
                    infoHint: "仅在电脑空闲时自动在后台运行文字识别、人物聚类与文件校验，不打扰日常操作。",
                    isOn: $prefs.enableIdleAnalysis
                )
                SettingsRowDivider()
                HStack(spacing: 12) {
                    Text("自动识别图中文字").font(POTagsTheme.fontBody)
                    Spacer()
                    Button("重新识别") { store.rerunAllAutoOCR() }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(!prefs.enableAutoOCR || libraryIsEmpty)
                    Toggle("", isOn: $prefs.enableAutoOCR)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                SettingsRowDivider()
                HStack(spacing: 12) {
                    Text("人物识别").font(POTagsTheme.fontBody)
                    Spacer()
                    Button("重新扫描") { store.rerunFaceRecognition() }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(!prefs.enableFaceRecognition || store.isFaceDetectionRunning || libraryIsEmpty)
                    Toggle("", isOn: $prefs.enableFaceRecognition)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                SettingsRowDivider()
                HStack(spacing: 12) {
                    Text("人物聚类宽松度").font(POTagsTheme.fontBody)
                    InfoHintButton("数值越宽松，同一人物在不同光线与角度下越容易自动归为一类；调整后即时生效。")
                    Spacer()
                    Text("严格").font(POTagsTheme.fontMicro).foregroundStyle(.secondary)
                    Slider(value: $prefs.faceClusterThreshold, in: 0.48...0.78, step: 0.02)
                        .frame(width: 124)
                    Text("宽松").font(POTagsTheme.fontMicro).foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .disabled(!prefs.enableFaceRecognition)
                .opacity(prefs.enableFaceRecognition ? 1.0 : 0.45)

                SettingsRowDivider()
                HStack(spacing: 12) {
                    Text("重复与模糊照片检测").font(POTagsTheme.fontBody)
                    InfoHintButton("自动通过感知哈希与锐度评估归类重复与模糊照片。")
                    Spacer()
                    Button("重新检测") { store.rerunQualityAndDedup() }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(!prefs.enableQualityAndDedup || libraryIsEmpty)
                    Toggle("", isOn: $prefs.enableQualityAndDedup)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)

                SettingsRowDivider()
                SettingsToggleRow(
                    title: "来源识别",
                    infoHint: "自动区分相机实拍与 AI 生成作品，便于在图库中分类筛选。",
                    isOn: $prefs.enableAIProvenance
                )
            }

            SettingsPerformanceSection(store: store)

            SettingsGroupCard("后端增强能力") {
                SettingsModelStatusRow(
                    title: "混合语义搜索（SigLIP2 + 模糊容错）",
                    infoHint: inventory.semanticSearchHint(rpcConnected: store.rpcConnected),
                    status: inventory.semanticSearchStatus(rpcConnected: store.rpcConnected),
                    isReady: semanticReady,
                    showReadyIndicator: true
                )
                SettingsRowDivider()
                SettingsModelStatusRow(
                    title: "重复与模糊照片检测",
                    infoHint: "自动通过感知哈希与锐度评估归类重复与模糊照片。",
                    status: prefs.enableQualityAndDedup ? "内置就绪" : "已关闭",
                    isReady: prefs.enableQualityAndDedup,
                    showReadyIndicator: true
                )
                SettingsRowDivider()
                SettingsLocalServiceStatusRow(store: store, isProbing: isProbingService) {
                    probeLocalService()
                }
            }
        }
        .onAppear {
            inventory = LocalModelInventory.probe(in: store.preferences.externalModelDir)
        }
        .onChange(of: store.preferences.externalModelDir) { _, newDir in
            inventory = LocalModelInventory.probe(in: newDir)
        }
        .onChange(of: store.preferences.enableIdleAnalysis) { _, _ in
            Task { await store.syncIdleAnalysisPreference() }
        }
        .onChange(of: store.preferences.enableAutoOCR) { _, _ in
            store.syncAutoOCRPreference()
        }
        .onChange(of: store.preferences.enableFaceRecognition) { _, _ in
            store.syncFaceRecognitionPreference()
        }
        .onChange(of: store.preferences.faceClusterThreshold) { _, _ in
            thresholdDebounceTask?.cancel()
            thresholdDebounceTask = Task {
                do {
                    try await Task.sleep(for: .milliseconds(250))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                await store.reclusterFacesWithCurrentThreshold()
            }
        }
        .onDisappear {
            thresholdDebounceTask?.cancel()
            thresholdDebounceTask = nil
        }
        .onChange(of: store.preferences.enableQualityAndDedup) { _, _ in
            store.syncQualityAndDedupPreference()
        }
    }

    private func probeLocalService() {
        isProbingService = true
        Task {
            let (ok, message) = await store.testAndSwitchToUnixSocketRPC(switchImmediately: false)
            inventory = LocalModelInventory.probe(in: store.preferences.externalModelDir)
            serviceFeedbackIsError = !ok
            serviceFeedback = message
            isProbingService = false
        }
    }
}
