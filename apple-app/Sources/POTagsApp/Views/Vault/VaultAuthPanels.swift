import SwiftUI
import POTagsCore

/// 错密轻幅水平阻尼抖动动效（尊重 `accessibilityReduceMotion`）
struct HorizontalShakeEffect: GeometryEffect {
    var animatableData: CGFloat

    func effectValue(size: CGSize) -> ProjectionTransform {
        let translation = sin(animatableData * .pi * 4) * 7.5 * (1.0 - min(1.0, animatableData.truncatingRemainder(dividingBy: 1.0)))
        return ProjectionTransform(CGAffineTransform(translationX: translation, y: 0))
    }
}

/// 首次初始化私密保险箱卡片（主口令 + Touch ID 绑定 + 自动锁定间隔）
struct VaultSetupPanel: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let vaultState: VaultState
    let onCancel: (() -> Void)?

    @ViewState private var passphrase: String = ""
    @ViewState private var confirmPassphrase: String = ""
    @ViewState private var enableTouchId: Bool = true
    @ViewState private var autoLockSecs: Int = 600
    @ViewState private var localValidationError: String?
    @FocusState private var focusedField: Field?

    private enum Field { case pass, confirm }

    var body: some View {
        let bioSupported = vaultState.status.touchIdSupported || VaultBiometricKeychain.probeBiometry().supported
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(POTagsTheme.iconHero)
                    .foregroundStyle(.primary)

                Text("启用私密保险箱")
                    .font(POTagsTheme.fontTitle2)
                    .tracking(-0.4)
            }

            VStack(alignment: .leading, spacing: 12) {
                if let err = localValidationError ?? vaultState.errorMessage {
                    InlineFeedbackBanner(message: err, isError: true) {
                        localValidationError = nil
                        vaultState.errorMessage = nil
                    }
                }

                SecureField("设置主口令（至少 4 位）", text: $passphrase)
                    .textFieldStyle(.plain)
                    .font(POTagsTheme.fontBody)
                    .focused($focusedField, equals: .pass)
                    .padding(12)
                    .potagsFieldChrome(isFocused: focusedField == .pass, cornerRadius: 12)
                    .onSubmit { focusedField = .confirm }

                SecureField("再次输入主口令", text: $confirmPassphrase)
                    .textFieldStyle(.plain)
                    .font(POTagsTheme.fontBody)
                    .focused($focusedField, equals: .confirm)
                    .padding(12)
                    .potagsFieldChrome(isFocused: focusedField == .confirm, cornerRadius: 12)
                    .onSubmit(submitSetup)

                if bioSupported {
                    Toggle("启用触控 ID 快速解锁", isOn: $enableTouchId)
                        .toggleStyle(.switch)
                        .font(POTagsTheme.fontSubheadline)
                        .padding(.top, 2)
                }

                HStack {
                    Text("无操作自动锁定")
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    LiquidGlassMenuPicker(
                        selection: $autoLockSecs,
                        options: [
                            LiquidGlassMenuOption(title: "1 分钟", value: 60),
                            LiquidGlassMenuOption(title: "5 分钟", value: 300),
                            LiquidGlassMenuOption(title: "10 分钟", value: 600),
                            LiquidGlassMenuOption(title: "30 分钟", value: 1800)
                        ]
                    )
                }
            }
            .padding(20)
            .frame(maxWidth: 400)
            .quietSurfaceCard(cornerRadius: 18)

            HStack(spacing: 12) {
                if let onCancel {
                    Button("取消", action: onCancel)
                        .buttonStyle(QuietSecondaryButtonStyle())
                }
                Button {
                    submitSetup()
                } label: {
                    HStack(spacing: 6) {
                        if vaultState.isBusy {
                            ProgressView().controlSize(.small)
                        }
                        Text("启用并进入保险箱")
                    }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(vaultState.isBusy || passphrase.count < 4)
            }
        }
        .modifier(HorizontalShakeEffect(animatableData: reduceMotion ? 0 : CGFloat(vaultState.authShakeNonce)))
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: vaultState.authShakeNonce)
        .task {
            try? await Task.sleep(for: .milliseconds(60))
            focusedField = .pass
        }
    }

    private func submitSetup() {
        localValidationError = nil
        vaultState.errorMessage = nil
        guard passphrase.count >= 4 else {
            localValidationError = "主口令至少需要 4 个字符"
            vaultState.authShakeNonce &+= 1
            return
        }
        guard passphrase == confirmPassphrase else {
            localValidationError = "两次输入的口令不一致"
            vaultState.authShakeNonce &+= 1
            return
        }
        let bioSupported = vaultState.status.touchIdSupported || VaultBiometricKeychain.probeBiometry().supported
        let finalPass = passphrase
        Task {
            let ok = await store.setupVault(
                passphrase: finalPass,
                enableTouchId: bioSupported && enableTouchId,
                autoLockSecs: autoLockSecs
            )
            if ok {
                passphrase = ""
                confirmPassphrase = ""
            }
        }
    }
}

/// 锁定态认证面板（支持触控 ID 一键解锁 + 口令解锁 + 错密水平抖动）
struct VaultUnlockPanel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let vaultState: VaultState
    let subtitle: String?
    let onCancel: (() -> Void)?

    @ViewState private var passphrase: String = ""
    @ViewState private var isUsingRecoveryMode: Bool = false
    @FocusState private var isPassFocused: Bool

    var body: some View {
        let count = vaultState.vaultedCount
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(systemName: "lock.fill")
                    .font(POTagsTheme.iconHero)
                    .foregroundStyle(.primary)

                Text(isUsingRecoveryMode ? "重置保险箱口令" : "私密保险箱已锁定")
                    .font(POTagsTheme.fontTitle2)
                    .tracking(-0.4)

                Text(
                    isUsingRecoveryMode
                        ? "输入恢复密钥以设置新主口令并解锁"
                        : (subtitle ?? (count > 0 ? "已加密保护 \(count) 项私密媒体 · 解锁后方可浏览" : "输入主口令或使用触控 ID 解锁"))
                )
                    .font(POTagsTheme.fontSubheadline)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }

            if isUsingRecoveryMode && store.isUsingRealEncryptedVault {
                VaultRecoveryResetPanel(store: store, vaultState: vaultState) {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        isUsingRecoveryMode = false
                        vaultState.errorMessage = nil
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    if let err = vaultState.errorMessage {
                        InlineFeedbackBanner(message: err, isError: true) {
                            vaultState.errorMessage = nil
                        }
                    }

                    HStack(spacing: 8) {
                        SecureField("输入主口令", text: $passphrase)
                            .textFieldStyle(.plain)
                            .font(POTagsTheme.fontBody)
                            .focused($isPassFocused)
                            .padding(12)
                            .potagsFieldChrome(isFocused: isPassFocused, cornerRadius: 12)
                            .onSubmit(submitUnlock)

                        Button {
                            submitUnlock()
                        } label: {
                            Image(systemName: "arrow.right")
                                .font(POTagsTheme.iconRegular)
                        }
                        .buttonStyle(PrimaryActionButtonStyle())
                        .disabled(vaultState.isBusy || passphrase.isEmpty)
                        .help("解锁")
                    }

                    if vaultState.status.touchIdEnabled && vaultState.status.touchIdSupported {
                        Button {
                            Task { await store.unlockVaultWithTouchID() }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "touchid")
                                    .font(POTagsTheme.iconMedium)
                                Text("使用触控 ID 解锁")
                                    .font(POTagsTheme.fontBodyMedium)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(vaultState.isBusy)
                    }

                    if store.isUsingRealEncryptedVault {
                        HStack {
                            Spacer()
                            Button("使用恢复密钥重置口令") {
                                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                    vaultState.errorMessage = nil
                                    isUsingRecoveryMode = true
                                }
                            }
                            .buttonStyle(InlineTextButtonStyle())
                            Spacer()
                        }
                        .padding(.top, 2)
                    }
                }
                .padding(20)
                .frame(maxWidth: 380)
                .quietSurfaceCard(cornerRadius: 18)
            }

            if let onCancel {
                Button("取消", action: onCancel)
                    .buttonStyle(QuietSecondaryButtonStyle())
            }
        }
        .modifier(HorizontalShakeEffect(animatableData: reduceMotion ? 0 : CGFloat(vaultState.authShakeNonce)))
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: vaultState.authShakeNonce)
        .task {
            await Task.yield()
            isPassFocused = true
        }
    }

    private func submitUnlock() {
        let pass = passphrase
        guard !pass.isEmpty else { return }
        Task {
            let ok = await store.unlockVault(passphrase: pass)
            if ok { passphrase = "" }
        }
    }
}

/// 跨视图移入保险箱时的即时认证 Sheet（解锁/启用后自动完成原待移入队列）
struct VaultAuthForMoveSheet: View {
    @Bindable var store: AppStore

    var body: some View {
        let pendingCount = store.vaultState.pendingMoveAssetIds.count
        let dismissAction = {
            store.vaultState.showAuthSheetForMove = false
            store.vaultState.pendingMoveAssetIds = []
            store.vaultState.errorMessage = nil
        }

        Group {
            if !store.vaultState.isConfigured {
                VaultSetupPanel(store: store, vaultState: store.vaultState, onCancel: dismissAction)
            } else {
                VaultUnlockPanel(
                    store: store,
                    vaultState: store.vaultState,
                    subtitle: pendingCount > 0 ? "解锁后将自动加密移入所选 \(pendingCount) 项" : nil,
                    onCancel: dismissAction
                )
            }
        }
        .padding(28)
        .frame(width: 480)
    }
}
