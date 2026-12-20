import SwiftUI
import POTagsCore

/// 导出与加密归档恢复弹窗（拆分 `ExportRestorePane`，支持多选、内联反馈条、加载指示与 0 项禁用）
public struct ExportSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    private enum ExportTabOption: Int, CaseIterable, Identifiable {
        case export = 0
        case restore = 1
        var id: Int { rawValue }
        var title: String { self == .export ? "导出照片" : "恢复加密归档" }
    }

    private enum ExportScopeOption: Int, CaseIterable, Identifiable {
        case selected = 0
        case allVisible = 1
        var id: Int { rawValue }
    }

    @ViewState private var showResumableExport = false
    @ViewState private var activeTab: Int = 0
    @ViewState private var selectedMode: ExportMode = .filesOnly
    @ViewState private var exportTargetPath: String = POTagsFormatters.defaultExportDirectory()
    @ViewState private var passphrase: String = ""
    @ViewState private var passphraseConfirm: String = ""
    @ViewState private var exportAllVisible: Bool = false

    @ViewState private var archivePath: String = ""
    @ViewState private var restoreDir: String = POTagsFormatters.defaultExportDirectory() + "/Restored"
    @ViewState private var restorePassphrase: String = ""
    @ViewState private var inlineError: String?
    @ViewState private var isSubmitting: Bool = false
    @ViewState private var pendingRecovery: (key: String, archivePath: String?)?
    @FocusState private var focusedField: String?

    public init(store: AppStore) {
        self.store = store
    }

    private var selectedIdsInCurrentView: [String] {
        let validSelected = store.selectionState.selectedAssetIds.filter { store.assetIndexById[$0] != nil }
        return Array(validSelected)
    }

    private var targetAssetIds: [String] {
        if exportAllVisible { return store.assets.map(\.assetId) }
        return selectedIdsInCurrentView
    }

    private var canSubmit: Bool {
        guard !isSubmitting else { return false }
        if activeTab == 0 {
            return !targetAssetIds.isEmpty
        }
        return !archivePath.isEmpty && !restorePassphrase.isEmpty
    }

    public var body: some View {
        Group {
            if let recovery = pendingRecovery {
                ExportRecoveryKeyCard(
                    recoveryKey: recovery.key,
                    archivePath: recovery.archivePath,
                    onDismiss: { dismiss() }
                )
            } else {
                mainSheetContent
            }
        }
        .sheet(isPresented: $showResumableExport) { ResumableExportSheet(store: store) }
        .frame(width: 520, height: 550)
        .background(POTagsTheme.canvas(for: colorScheme))
        .onAppear {
            activeTab = store.exportInitialTab
            selectedMode = store.preferences.defaultExportMode
            exportTargetPath = store.preferences.defaultExportDir
            if selectedIdsInCurrentView.isEmpty && !store.assets.isEmpty {
                exportAllVisible = true
            }
        }
        .interactiveDismissDisabled(isSubmitting || pendingRecovery != nil)
        .onDisappear {
            passphrase = ""
            passphraseConfirm = ""
            restorePassphrase = ""
            pendingRecovery = nil
        }
    }

    private var mainSheetContent: some View {
        VStack(spacing: 0) {
            HStack {
                Text("导出")
                    .font(POTagsTheme.fontTitle3)
                Spacer()
                if store.libraryToolsID != nil {
                    Button("跨盘续导…") { showResumableExport = true }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(isSubmitting)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 22)
            .padding(.bottom, 14)

            LiquidGlassSegmentedControl(
                options: Array(ExportTabOption.allCases),
                selected: activeTab == 0 ? .export : .restore,
                height: 32,
                fullWidth: true,
                label: { $0.title },
                onSelect: { tab in
                    activeTab = tab.rawValue
                    inlineError = nil
                }
            )
            .padding(.horizontal, 24)
            .padding(.bottom, 16)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if activeTab == 0 {
                        exportContent
                    } else {
                        ExportRestorePane(
                            archivePath: $archivePath,
                            restoreDir: $restoreDir,
                            restorePassphrase: $restorePassphrase,
                            focusedField: $focusedField
                        )
                    }

                    if let inlineError {
                        InlineFeedbackBanner(message: inlineError, isError: true) {
                            self.inlineError = nil
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 20)
            }
            .nativeSoftTopEdgeBlur()

            POTagsTheme.hairline(for: colorScheme).frame(height: 1)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") { dismiss() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
                    .disabled(isSubmitting)

                Button {
                    Task { await submitAction() }
                } label: {
                    HStack(spacing: 6) {
                        if isSubmitting { ProgressView().controlSize(.small) }
                        Text(activeTab == 0 ? "开始导出（\(targetAssetIds.count)）" : "开始恢复")
                            .monospacedDigit()
                    }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(!canSubmit)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
    }

    private var exportContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("导出范围").font(POTagsTheme.fontBodyStrong)
                Spacer()
                LiquidGlassSegmentedControl(
                    options: Array(ExportScopeOption.allCases),
                    selected: exportAllVisible ? .allVisible : .selected,
                    height: 26,
                    horizontalPadding: 10,
                    label: { opt in
                        opt == .selected
                            ? "所选（\(selectedIdsInCurrentView.count)）"
                            : "当前全部（\(store.assets.count)）"
                    },
                    onSelect: { exportAllVisible = ($0 == .allVisible) }
                )
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 11)
            .quietSurfaceCard(cornerRadius: 12)

            VStack(spacing: 8) {
                ForEach(ExportMode.allCases, id: \.self) { mode in
                    let isSelected = selectedMode == mode
                    Button {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                            selectedMode = mode
                            inlineError = nil
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: mode.systemSymbol)
                                .font(POTagsTheme.iconLarge)
                                .frame(width: 24)
                            Text(mode.title)
                                .font(POTagsTheme.fontBodyMedium)
                            Spacer()
                            Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                .font(POTagsTheme.iconLarge)
                                .foregroundStyle(isSelected ? Color.accentColor : POTagsTheme.secondaryText(for: colorScheme))
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 13)
                    }
                    .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12, isSelected: isSelected))
                }
            }

            if selectedMode == .encryptedArchive {
                VStack(spacing: 10) {
                    SecureField("设置归档口令（至少 4 位）", text: $passphrase)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontBody)
                        .focused($focusedField, equals: "p1")
                        .padding(12)
                        .potagsFieldChrome(isFocused: focusedField == "p1", cornerRadius: 12)
                    SecureField("确认归档口令", text: $passphraseConfirm)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontBody)
                        .focused($focusedField, equals: "p2")
                        .padding(12)
                        .potagsFieldChrome(isFocused: focusedField == "p2", cornerRadius: 12)
                    Text("抗量子流式加密（不压缩）· 导出后自动生成恢复密钥")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                }
                .transition(.opacity)
            }

            Button {
                if let dir = POTagsFormatters.pickDirectory(title: "选择导出位置", initialPath: exportTargetPath) {
                    exportTargetPath = dir
                }
            } label: {
                HStack {
                    Text("导出位置").font(POTagsTheme.fontBodyMedium)
                    Spacer()
                    Text(POTagsFormatters.shortPathDisplay(exportTargetPath))
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12))
            .help(exportTargetPath)
        }
    }

    private func submitAction() async {
        inlineError = nil
        isSubmitting = true
        defer { isSubmitting = false }

        if activeTab == 0 {
            guard !targetAssetIds.isEmpty else {
                inlineError = "当前未选择可导出的照片"
                return
            }
            if selectedMode == .encryptedArchive {
                if passphrase.count < 4 {
                    inlineError = "请输入至少 4 位口令"
                    return
                }
                if passphrase != passphraseConfirm {
                    inlineError = "两次输入的口令不一致"
                    return
                }
            }
            do {
                let result = try await store.activeClient.exportCreate(
                    ExportCreateParams(
                        libraryId: store.activeLibraryId,
                        assetIds: targetAssetIds,
                        mode: selectedMode,
                        targetPath: exportTargetPath,
                        passphraseRef: selectedMode == .encryptedArchive ? passphrase : nil
                    )
                )
                await store.refreshJobs()
                store.ensureJobTickerRunning()
                store.recordFeatureUsage(.exportRun)
                if selectedMode == .encryptedArchive, let key = result.recoveryKey, !key.isEmpty {
                    passphrase = ""
                    passphraseConfirm = ""
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        pendingRecovery = (key: key, archivePath: result.archivePath)
                    }
                    return
                }
                store.showToast("已开始导出 \(targetAssetIds.count) 项")
                dismiss()
            } catch {
                inlineError = error.localizedDescription
            }
        } else {
            do {
                _ = try await store.activeClient.exportRestoreEncrypted(
                    ExportRestoreEncryptedParams(
                        archivePath: archivePath,
                        restoreDir: restoreDir,
                        passphraseRef: restorePassphrase
                    )
                )
                await store.refreshJobs()
                store.ensureJobTickerRunning()
                store.showToast("已开始恢复加密归档")
                dismiss()
            } catch {
                inlineError = error.localizedDescription
            }
        }
    }
}
