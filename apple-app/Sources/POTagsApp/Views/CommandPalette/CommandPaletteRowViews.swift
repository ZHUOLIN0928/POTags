import SwiftUI
import POTagsCore

/// 命令面板列表行交互样式（无边框哑光高亮 + 按压微缩）
struct CommandPaletteRowButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let isHighlighted: Bool
    @ViewState private var isHovered: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let fillColor: Color = {
            if isHighlighted {
                return colorScheme == .dark ? Color.white.opacity(0.11) : Color.black.opacity(0.065)
            }
            if isHovered {
                return colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.035)
            }
            return Color.clear
        }()

        configuration.label
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(fillColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.992 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.42)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// Spotlight 风格单条结果行（支持命令图标、零阴影小缩略图与快捷键标识）
struct CommandPaletteResultRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let item: CommandPaletteItem
    let isHighlighted: Bool
    let onHover: () -> Void
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 12) {
                leadingVisual

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.title)
                        .font(POTagsTheme.fontBodyMedium)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .lineLimit(1)

                    if let subtitle = item.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 10)

                if let hint = item.shortcutHint, !hint.isEmpty {
                    Text(hint)
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(POTagsTheme.surface(for: colorScheme))
                        )
                } else if isHighlighted {
                    Image(systemName: "return")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, isAssetRow ? 7 : 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(CommandPaletteRowButtonStyle(isHighlighted: isHighlighted))
        .disabled(!item.isEnabled)
        .onHover { hovering in
            if hovering { onHover() }
        }
    }

    private var isAssetRow: Bool {
        if case .asset = item.kind { return true }
        return false
    }

    @ViewBuilder
    private var leadingVisual: some View {
        switch item.kind {
        case .asset(_, let filePath, let mediaKind, let isOnline):
            AsyncThumbnailView(
                filePath: filePath,
                mediaKind: mediaKind,
                isOnline: isOnline,
                maxPixelSize: 96,
                fallbackPixelSize: 360
            )
            .frame(width: 34, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.5)
            )
        case .command, .fullLibrarySearch:
            Image(systemName: item.symbol)
                .font(POTagsTheme.iconRegular)
                .foregroundStyle(
                    isHighlighted
                        ? POTagsTheme.primaryText(for: colorScheme)
                        : POTagsTheme.secondaryText(for: colorScheme)
                )
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(POTagsTheme.surface(for: colorScheme))
                )
        }
    }
}

/// 底部极简键位提示条
struct CommandPaletteKeyHintBar: View {
    @Environment(\.colorScheme) private var colorScheme
    let resultCount: Int

    var body: some View {
        HStack(spacing: 14) {
            keyHint(keys: "↑↓", label: "移动")
            keyHint(keys: "↵", label: "执行")
            keyHint(keys: "Esc", label: "关闭")
            Spacer()
            if resultCount > 0 {
                Text("\(resultCount) 项")
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            keyHint(keys: "⌘K", label: "切换")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(POTagsTheme.surface(for: colorScheme).opacity(colorScheme == .dark ? 0.55 : 0.65))
    }

    private func keyHint(keys: String, label: String) -> some View {
        HStack(spacing: 5) {
            Text(keys)
                .font(POTagsTheme.fontMicro)
                .monospacedDigit()
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme).opacity(0.78))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(POTagsTheme.canvas(for: colorScheme))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 0.5)
                )
            Text(label)
                .font(POTagsTheme.fontMicro)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
        }
    }
}
