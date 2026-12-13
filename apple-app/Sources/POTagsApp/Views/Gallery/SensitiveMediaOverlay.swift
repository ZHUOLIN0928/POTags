import SwiftUI
import POTagsCore

/// 照片墙网格单元格内的敏感媒体「小眼睛 + 高斯模糊」保护覆盖层：
/// - 贴合社交媒体与 Apple 通信安全风格：柔雾模糊 + 居中斜杠眼睛图标（零多余文字遮挡、零逐格阴影）；
/// - 尊重 `accessibilityReduceMotion`，揭开/恢复保护平滑淡入淡出。
struct SensitiveGridCellOverlay: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isCompact: Bool

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
            Color.black.opacity(0.24)

            Image(systemName: "eye.slash.fill")
                .font(isCompact ? POTagsTheme.iconSmall : POTagsTheme.iconLarge)
                .foregroundStyle(Color.white.opacity(0.92))
                .frame(width: isCompact ? 28 : 40, height: isCompact ? 28 : 40)
                .background(
                    Circle()
                        .fill(Color.black.opacity(0.38))
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75)
                        )
                )
        }
        .allowsHitTesting(false)
        .transition(.opacity)
        .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: isCompact)
    }
}

/// 大图预览态的敏感媒体全画布保护遮罩：
/// - 强高斯模糊 + 居中极简斜杠眼睛徽标 + 说明文案 + 液态玻璃「查看原图」按钮；
/// - 同步提供「移入私密保险箱」与「标记为安全」闭环快捷入口。
struct SensitiveLightboxOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let headline: String
    let canMoveToVault: Bool
    let canMarkSafe: Bool
    let onReveal: () -> Void
    let onMoveToVault: () -> Void
    let onMarkSafe: () -> Void

    var body: some View {
        ZStack {
            Rectangle()
                .fill(.ultraThinMaterial)
                .ignoresSafeArea()

            Color.black.opacity(colorScheme == .dark ? 0.34 : 0.16)
                .ignoresSafeArea()

            VStack(spacing: 16) {
                Image(systemName: "eye.slash")
                    .font(POTagsTheme.iconActionLarge)
                    .foregroundStyle(.primary)
                    .frame(width: 60, height: 60)
                    .background(
                        Circle()
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.14 : 0.08))
                    )

                VStack(spacing: 6) {
                    Text("敏感内容已保护")
                        .font(POTagsTheme.fontTitle3)
                        .foregroundStyle(.primary)

                    Text(headline)
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 320)
                }

                Button(action: onReveal) {
                    HStack(spacing: 6) {
                        Image(systemName: "eye")
                            .font(POTagsTheme.iconSmall)
                        Text("查看原图")
                            .font(POTagsTheme.fontBodyMedium)
                    }
                    .padding(.horizontal, 18)
                }
                .buttonStyle(FloatingGlassControlButtonStyle(size: 40))

                if canMoveToVault || canMarkSafe {
                    HStack(spacing: 12) {
                        if canMoveToVault {
                            Button {
                                onMoveToVault()
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "lock.fill")
                                        .font(POTagsTheme.iconMicro)
                                    Text("移入私密保险箱")
                                }
                            }
                            .buttonStyle(QuietSecondaryButtonStyle())
                        }
                        if canMarkSafe {
                            Button("标记为安全", action: onMarkSafe)
                                .buttonStyle(QuietSecondaryButtonStyle())
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .padding(28)
        }
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
    }
}

/// 「待检私密建议」顶部极简操作行（零厚重卡片框，支持一键切换全页小眼睛保护与快捷全选）
struct PrivacyReviewHeaderStrip: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let itemCount: Int
    let vaultState: VaultState
    let onSelectAll: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text("仅列出本地识别到的敏感证件或疑似私密画面，确认后可移入加密保险箱或标记安全")
                .font(POTagsTheme.fontFootnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)

            Spacer(minLength: 10)

            Button {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    vaultState.revealAllInPrivacyReview.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: vaultState.revealAllInPrivacyReview ? "eye.slash" : "eye")
                        .font(POTagsTheme.iconMicro)
                    Text(vaultState.revealAllInPrivacyReview ? "恢复模糊保护" : "临时显示预览")
                        .font(POTagsTheme.fontFootnoteMedium)
                }
            }
            .buttonStyle(InlineTextButtonStyle())

            if itemCount > 0 {
                Button("全选复核", action: onSelectAll)
                    .buttonStyle(InlineTextButtonStyle(prominent: true))
            }
        }
        .padding(.horizontal, 14)
        .padding(.top, 74)
        .padding(.bottom, 10)
    }
}
