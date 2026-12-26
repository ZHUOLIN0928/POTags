import SwiftUI
import AppKit
import POTagsCore

/// 已解锁保险箱恢复密钥管理 Sheet（状态查看、生成/轮换确认、一次性明文展示与复制并在关闭后清空内存）
struct VaultRecoveryKeySheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    let onDismiss: () -> Void

    @ViewState private var issuedKey: VaultRecoveryKeyIssued?
    @ViewState private var errorMessage: String?
    @ViewState private var didCopy: Bool = false
    @ViewState private var showRotateConfirm: Bool = false

    var body: some View {
        let status = store.vaultState.status
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: issuedKey != nil ? "checkmark.shield.fill" : "key.fill")
                        .font(POTagsTheme.iconActionLarge)
                        .foregroundStyle(issuedKey != nil ? Color.accentColor : POTagsTheme.primaryText(for: colorScheme))
                    VStack(alignment: .leading, spacing: 2) {
                        Text("恢复密钥")
                            .font(POTagsTheme.fontTitle3)
                        Text("遗忘主口令时，可凭恢复密钥重设口令并恢复访问。")
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }
                    Spacer()
                }

                if let errorMessage {
                    InlineFeedbackBanner(message: errorMessage, isError: true) {
                        self.errorMessage = nil
                    }
                }

                if let issued = issuedKey {
                    issuedKeyCard(issued)
                } else {
                    statusSummaryCard(status)
                }
            }
            .padding(24)

            POTagsTheme.hairline(for: colorScheme).frame(height: 1)

            footerActions(status: status)
                .padding(.horizontal, 24)
                .padding(.vertical, 16)
        }
        .frame(width: 480)
        .confirmationDialog("轮换恢复密钥？", isPresented: $showRotateConfirm, titleVisibility: .visible) {
            Button("确认轮换", role: .destructive) {
                issueKey(rotate: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("轮换后，旧恢复密钥将立即失效。")
        }
        .onChange(of: store.vaultState.isLocked) { _, locked in
            if locked {
                clearAndClose()
            }
        }
        .onDisappear {
            issuedKey = nil
            didCopy = false
            errorMessage = nil
        }
    }

    private func statusSummaryCard(_ status: VaultStatusResult) -> some View {
        let configured = status.hasRecoveryKey == true
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("当前状态")
                    .font(POTagsTheme.fontBody)
                Spacer()
                Text(configured ? "已配置" : "未生成")
                    .font(POTagsTheme.fontFootnoteMedium)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
            }

            if configured {
                if let fp = status.recoveryKeyFingerprint, !fp.isEmpty {
                    POTagsTheme.hairline(for: colorScheme).frame(height: 1)
                    HStack {
                        Text("密钥指纹")
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(fp)
                            .font(POTagsTheme.fontMono)
                            .textSelection(.enabled)
                    }
                }
                if let version = status.recoveryKeyVersion {
                    HStack {
                        Text("当前版本")
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("v\(version)")
                            .font(POTagsTheme.fontFootnoteMedium)
                            .monospacedDigit()
                    }
                }
                if let updatedAt = status.recoveryKeyUpdatedAt, !updatedAt.isEmpty {
                    HStack {
                        Text("更新时间")
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(formatUpdatedAt(updatedAt))
                            .font(POTagsTheme.fontFootnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 14)
    }

    private func issuedKeyCard(_ issued: VaultRecoveryKeyIssued) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(issued.rotated ? "已生成新恢复密钥（v\(issued.keyVersion)）" : "新恢复密钥已生成（v\(issued.keyVersion)）")
                .font(POTagsTheme.fontCaptionSemibold)
                .foregroundStyle(.secondary)

            Text(issued.recoveryKey)
                .font(POTagsTheme.fontMono)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 1))

            HStack(spacing: 10) {
                Button {
                    copyRecoveryKey(issued.recoveryKey)
                } label: {
                    Label(didCopy ? "已复制" : "复制恢复密钥", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Spacer()

                Text("指纹 \(issued.fingerprint)")
                    .font(POTagsTheme.fontFootnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }

            Text("此明文仅显示一次，关闭后不再展示，请妥善保存。")
                .font(POTagsTheme.fontFootnote)
                .foregroundStyle(.secondary)
        }
    }

    private func footerActions(status: VaultStatusResult) -> some View {
        HStack(spacing: 10) {
            if issuedKey != nil {
                Spacer()
                Button("我已保存并关闭") {
                    clearAndClose()
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .keyboardShortcut(.defaultAction)
            } else {
                Button("关闭") {
                    clearAndClose()
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Spacer()

                if status.hasRecoveryKey == true {
                    Button {
                        showRotateConfirm = true
                    } label: {
                        actionLabel("轮换恢复密钥")
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(store.vaultState.isBusy)
                } else {
                    Button {
                        issueKey(rotate: false)
                    } label: {
                        actionLabel("生成恢复密钥")
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .disabled(store.vaultState.isBusy)
                }
            }
        }
    }

    private func actionLabel(_ title: String) -> some View {
        HStack(spacing: 6) {
            if store.vaultState.isBusy {
                ProgressView().controlSize(.small)
            }
            Text(title)
        }
    }

    private func issueKey(rotate: Bool) {
        errorMessage = nil
        didCopy = false
        Task {
            let result = rotate ? await store.rotateVaultRecoveryKey() : await store.generateVaultRecoveryKey()
            switch result {
            case .success(let issued):
                issuedKey = issued
            case .failure(let err):
                errorMessage = err.message
            }
        }
    }

    private func copyRecoveryKey(_ key: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(key, forType: .string)
        didCopy = true
    }

    private func clearAndClose() {
        issuedKey = nil
        didCopy = false
        errorMessage = nil
        onDismiss()
    }

    private func formatUpdatedAt(_ raw: String) -> String {
        raw.replacingOccurrences(of: "T", with: " ").prefix(16).description
    }
}

/// 锁定态「使用恢复密钥重置口令」输入卡片
struct VaultRecoveryResetPanel: View {
    @Bindable var store: AppStore
    let vaultState: VaultState
    let onBackToPassphrase: () -> Void

    @ViewState private var recoveryKeyInput: String = ""
    @ViewState private var newPassphrase: String = ""
    @ViewState private var confirmPassphrase: String = ""
    @ViewState private var localValidationError: String?
    @FocusState private var focusedField: Field?

    private enum Field { case key, pass, confirm }

    var body: some View {
        let missingKey = vaultState.status.hasRecoveryKey == false
        VStack(alignment: .leading, spacing: 12) {
            if missingKey {
                InlineFeedbackBanner(
                    message: "当前保险箱尚未生成恢复密钥，无法通过恢复密钥重置",
                    isError: false,
                    onDismiss: nil
                )
            } else if let err = localValidationError ?? vaultState.errorMessage {
                InlineFeedbackBanner(message: err, isError: true) {
                    localValidationError = nil
                    vaultState.errorMessage = nil
                }
            }

            TextField("恢复密钥（POTAGS-VLT-...）", text: $recoveryKeyInput)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontMono)
                .focused($focusedField, equals: .key)
                .padding(12)
                .potagsFieldChrome(isFocused: focusedField == .key, cornerRadius: 12)
                .disabled(missingKey)
                .onSubmit { focusedField = .pass }

            SecureField("设置新主口令（至少 4 位）", text: $newPassphrase)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused($focusedField, equals: .pass)
                .padding(12)
                .potagsFieldChrome(isFocused: focusedField == .pass, cornerRadius: 12)
                .disabled(missingKey)
                .onSubmit { focusedField = .confirm }

            SecureField("确认新主口令", text: $confirmPassphrase)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused($focusedField, equals: .confirm)
                .padding(12)
                .potagsFieldChrome(isFocused: focusedField == .confirm, cornerRadius: 12)
                .disabled(missingKey)
                .onSubmit(submitRecovery)

            Button {
                submitRecovery()
            } label: {
                HStack(spacing: 6) {
                    if vaultState.isBusy {
                        ProgressView().controlSize(.small)
                    }
                    Text("重置口令并解锁")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryActionButtonStyle())
            .disabled(missingKey || vaultState.isBusy || recoveryKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || newPassphrase.count < 4)

            HStack {
                Spacer()
                Button("返回口令解锁") {
                    clearInputs()
                    onBackToPassphrase()
                }
                .buttonStyle(InlineTextButtonStyle())
                Spacer()
            }
        }
        .padding(20)
        .frame(maxWidth: 380)
        .quietSurfaceCard(cornerRadius: 18)
        .task {
            await Task.yield()
            if !missingKey { focusedField = .key }
        }
    }

    private func submitRecovery() {
        localValidationError = nil
        vaultState.errorMessage = nil
        guard !recoveryKeyInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            localValidationError = "请输入恢复密钥"
            vaultState.authShakeNonce &+= 1
            return
        }
        guard newPassphrase.count >= 4 else {
            localValidationError = "新口令至少需要 4 个字符"
            vaultState.authShakeNonce &+= 1
            return
        }
        guard newPassphrase == confirmPassphrase else {
            localValidationError = "两次输入的新口令不一致"
            vaultState.authShakeNonce &+= 1
            return
        }
        let key = recoveryKeyInput
        let pass = newPassphrase
        Task {
            let (ok, _) = await store.recoverVaultPassphrase(recoveryKey: key, newPassphrase: pass)
            if ok {
                clearInputs()
                onBackToPassphrase()
            }
        }
    }

    private func clearInputs() {
        recoveryKeyInput = ""
        newPassphrase = ""
        confirmPassphrase = ""
        localValidationError = nil
    }
}
