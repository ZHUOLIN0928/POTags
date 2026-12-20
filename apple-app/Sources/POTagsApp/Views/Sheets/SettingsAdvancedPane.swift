import SwiftUI
import POTagsCore

/// 设置 -> 导出、隐私与安全、高级分栏（零冗余备注）
struct SettingsExportPane: View {
    @Bindable var store: AppStore

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroupCard("默认导出") {
                Button {
                    if let picked = POTagsFormatters.pickDirectory(
                        title: "选择默认导出位置",
                        initialPath: prefs.defaultExportDir
                    ) {
                        prefs.defaultExportDir = picked
                    }
                } label: {
                    HStack(spacing: 10) {
                        Text("默认导出位置")
                            .font(POTagsTheme.fontBody)
                        Spacer()
                        Text(POTagsFormatters.shortPathDisplay(prefs.defaultExportDir))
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
                .help(prefs.defaultExportDir)

                SettingsRowDivider()
                SettingsPickerRow(
                    title: "默认导出方式",
                    selection: $prefs.defaultExportMode,
                    options: ExportMode.allCases.map { LiquidGlassMenuOption(title: $0.title, value: $0) }
                )
                SettingsRowDivider()
                SettingsToggleRow(title: "附带元数据文件", isOn: $prefs.enableXMPSidecar)
                SettingsRowDivider()
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("备注同步写入照片原片")
                            .font(POTagsTheme.fontBody)
                        Text("保存手写备注时自动写入 JPEG / PNG / HEIC 的标准 EXIF 与 XMP（Windows 与访达可读，不改动视频与 RAW，不影响去重指纹）")
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Toggle("", isOn: $prefs.embedNotesToPhotos)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                SettingsRowDivider()
                SettingsToggleRow(title: "导出时移除位置信息", isOn: $prefs.stripLocationOnExport)
            }
        }
    }
}

struct SettingsPrivacyPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var showChangePassphrase: Bool = false
    @ViewState private var oldPassphrase: String = ""
    @ViewState private var newPassphrase: String = ""
    @ViewState private var confirmPassphrase: String = ""
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false

    var body: some View {
        @Bindable var prefs = store.preferences
        let status = store.vaultState.status
        VStack(alignment: .leading, spacing: 18) {
            if let feedbackMessage {
                InlineFeedbackBanner(message: feedbackMessage, isError: feedbackIsError) {
                    self.feedbackMessage = nil
                }
            }

            SettingsGroupCard("私密保险箱") {
                HStack {
                    Text("当前状态")
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Text(vaultStatusLabel(status))
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                SettingsRowDivider()
                HStack(spacing: 10) {
                    Button(status.configured ? "打开私密保险箱" : "前往启用保险箱") {
                        store.selectDestination(.vault)
                        SettingsWindowView.bringMainWindowToFront()
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())

                    if status.configured && !status.locked {
                        Button("立即锁定") {
                            Task {
                                await store.lockVault()
                                feedbackIsError = false
                                feedbackMessage = "私密保险箱已锁定并清零临时预览"
                            }
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                    }

                    if status.configured {
                        Button(showChangePassphrase ? "收起改密" : "修改主口令") {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                showChangePassphrase.toggle()
                            }
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                if showChangePassphrase && status.configured {
                    SettingsRowDivider()
                    VStack(alignment: .leading, spacing: 10) {
                        SecureField("当前主口令", text: $oldPassphrase)
                            .textFieldStyle(.plain)
                            .font(POTagsTheme.fontSubheadline)
                            .padding(10)
                            .potagsFieldChrome(isFocused: false, cornerRadius: 10)
                        SecureField("新主口令（至少 4 位）", text: $newPassphrase)
                            .textFieldStyle(.plain)
                            .font(POTagsTheme.fontSubheadline)
                            .padding(10)
                            .potagsFieldChrome(isFocused: false, cornerRadius: 10)
                        SecureField("确认新主口令", text: $confirmPassphrase)
                            .textFieldStyle(.plain)
                            .font(POTagsTheme.fontSubheadline)
                            .padding(10)
                            .potagsFieldChrome(isFocused: false, cornerRadius: 10)
                        HStack {
                            Spacer()
                            Button("保存新口令") {
                                submitPassphraseChange()
                            }
                            .buttonStyle(PrimaryActionButtonStyle())
                            .disabled(oldPassphrase.isEmpty || newPassphrase.count < 4)
                        }
                    }
                    .padding(16)
                    .transition(.opacity)
                }

                SettingsRowDivider()
                HStack {
                    Text("触控 ID 解锁")
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Text(status.touchIdEnabled ? "已启用" : (status.touchIdSupported ? "可在启用保险箱时开启" : "此设备不支持"))
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }

            SettingsGroupCard("内容保护") {
                SettingsToggleRow(
                    title: "敏感内容模糊保护",
                    infoHint: "在网格和大图预览中默认以小眼睛与高斯模糊遮挡疑似私密、裸露或敏感画面，点击后可临时查看。",
                    isOn: $prefs.enableSensitiveContentBlur
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "待检私密建议",
                    infoHint: "自动聚合敏感证件与疑似私密照片，方便一键移入加密保险箱或标记安全。",
                    isOn: $prefs.enablePrivacySuggestions
                )
                SettingsRowDivider()
                HStack {
                    Text("保险箱资产不参与外部检索与 MCP")
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Text("始终强制隔离")
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
            }
            SettingsTelemetryCardView(store: store)
        }
        .task {
            await store.refreshVaultStatus()
        }
    }

    private func vaultStatusLabel(_ status: VaultStatusResult) -> String {
        if !status.configured { return "未启用" }
        let lockLabel = status.locked ? "已锁定" : "已解锁"
        return "\(lockLabel) · \(status.vaultedAssetCount) 项"
    }

    private func submitPassphraseChange() {
        guard newPassphrase == confirmPassphrase else {
            feedbackIsError = true
            feedbackMessage = "两次输入的新口令不一致"
            return
        }
        let oldP = oldPassphrase
        let newP = newPassphrase
        Task {
            let (ok, msg) = await store.changeVaultPassphrase(oldPassphrase: oldP, newPassphrase: newP)
            feedbackIsError = !ok
            feedbackMessage = msg
            if ok {
                oldPassphrase = ""
                newPassphrase = ""
                confirmPassphrase = ""
                showChangePassphrase = false
            }
        }
    }
}

struct SettingsAdvancedPane: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    @FocusState private var isSocketFieldFocused: Bool
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false

    private var activeModeLabel: String {
        switch store.dataSourceMode {
        case .localFolder: return "本地目录"
        case .goldenFixtures: return "示例数据"
        case .unixSocketRPC: return "本地服务"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let feedbackMessage {
                InlineFeedbackBanner(message: feedbackMessage, isError: feedbackIsError) {
                    self.feedbackMessage = nil
                }
            }

            SettingsGroupCard("数据源") {
                HStack {
                    Text("当前模式")
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Text(activeModeLabel)
                        .font(POTagsTheme.fontFootnoteMedium)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)

                SettingsRowDivider()
                HStack(spacing: 10) {
                    Button("选择本地目录...") {
                        if let picked = POTagsFormatters.pickDirectory(title: "选择照片文件夹") {
                            Task {
                                await store.switchToLocalFolder(paths: [picked])
                                feedbackIsError = false
                                feedbackMessage = "已切换至目录：\(URL(fileURLWithPath: picked).lastPathComponent)"
                            }
                        }
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())

                    Button("载入示例数据") {
                        Task {
                            await store.switchToSampleFixtures()
                            feedbackIsError = false
                            feedbackMessage = "已切换至示例图库"
                        }
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }

            SettingsGroupCard("本地服务") {
                VStack(alignment: .leading, spacing: 10) {
                    TextField("服务地址", text: $store.rpcSocketPath)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontSubheadline)
                        .focused($isSocketFieldFocused)
                        .padding(10)
                        .potagsFieldChrome(isFocused: isSocketFieldFocused, cornerRadius: 10)

                    HStack(spacing: 10) {
                        Button("测试连接") {
                            Task {
                                let (ok, msg) = await store.testAndSwitchToUnixSocketRPC(switchImmediately: false)
                                feedbackIsError = !ok
                                feedbackMessage = msg
                            }
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())

                        Button("连接") {
                            Task {
                                let (ok, msg) = await store.testAndSwitchToUnixSocketRPC(switchImmediately: true)
                                feedbackIsError = !ok
                                feedbackMessage = msg
                            }
                        }
                        .buttonStyle(PrimaryActionButtonStyle())
                        Spacer()
                    }
                }
                .padding(16)
            }
        }
    }
}
