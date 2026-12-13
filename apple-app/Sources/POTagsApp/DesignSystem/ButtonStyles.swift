import SwiftUI

/// 主操作胶囊按钮（大气 40pt 高度 + 真实悬停/按压/禁用态）
public struct PrimaryActionButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered: Bool = false

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(POTagsTheme.fontBodyMedium.weight(.semibold))
            .foregroundStyle(POTagsTheme.canvas(for: colorScheme))
            .padding(.horizontal, 22)
            .frame(height: 40)
            .background(
                Capsule(style: .continuous)
                    .fill(POTagsTheme.primaryText(for: colorScheme).opacity(isHovered ? 0.88 : 1.0))
            )
            .contentShape(Capsule(style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.36)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 次级安静胶囊按钮（大气 38pt 高度 + 哑光填充 + 悬停加深 + 按压微缩）
public struct QuietSecondaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered: Bool = false

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        let fg = POTagsTheme.primaryText(for: colorScheme)
        configuration.label
            .font(POTagsTheme.fontBodyMedium)
            .foregroundStyle(fg)
            .padding(.horizontal, 18)
            .frame(height: 38)
            .background(
                Capsule(style: .continuous)
                    .fill(
                        isHovered
                            ? fg.opacity(colorScheme == .dark ? 0.22 : 0.14)
                            : POTagsTheme.elevatedSurface(for: colorScheme)
                    )
            )
            .contentShape(Capsule(style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.97 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.38)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 危险/不可逆确认操作次级胶囊按钮（克制语义红）
public struct DestructiveSecondaryButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    @ViewState private var isHovered: Bool = false

    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(POTagsTheme.fontBodyMedium)
            .foregroundStyle(Color.red)
            .padding(.horizontal, 16)
            .frame(height: 34)
            .background(
                Capsule(style: .continuous)
                    .fill(Color.red.opacity(isHovered ? (colorScheme == .dark ? 0.22 : 0.15) : (colorScheme == .dark ? 0.14 : 0.09)))
            )
            .contentShape(Capsule(style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.38)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 工具栏内部图标按钮（大气 34×34 圆形悬停背板 + 轻按微缩 + 激活态）
public struct ToolbarIconButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let isActive: Bool
    @ViewState private var isHovered: Bool = false

    public init(isActive: Bool = false) {
        self.isActive = isActive
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .frame(width: 34, height: 34)
            .background(
                Circle()
                    .fill(
                        isActive
                            ? Color.primary.opacity(colorScheme == .dark ? 0.22 : 0.13)
                            : (isHovered ? Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.08) : Color.clear)
                    )
            )
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.93 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.35)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 轻量幽灵图标按钮（适用于 `+`、关闭、收藏心形、任务行暂停/重试等热区）
public struct GhostIconButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let size: CGFloat
    let filledBackground: Bool
    @ViewState private var isHovered: Bool = false

    public init(size: CGFloat = 30, filledBackground: Bool = false) {
        self.size = size
        self.filledBackground = filledBackground
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fg = POTagsTheme.primaryText(for: colorScheme)
        let bgOpacity: Double = {
            if isHovered { return colorScheme == .dark ? 0.20 : 0.12 }
            if filledBackground { return colorScheme == .dark ? 0.11 : 0.07 }
            return 0.0
        }()
        configuration.label
            .frame(width: size, height: size)
            .background(Circle().fill(fg.opacity(bgOpacity)))
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.92 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.35)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 行内文字操作按钮（拷贝、在访达中显示、跳过、清空等）
public struct InlineTextButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let prominent: Bool
    @ViewState private var isHovered: Bool = false

    public init(prominent: Bool = false) {
        self.prominent = prominent
    }

    public func makeBody(configuration: Configuration) -> some View {
        let base = prominent ? POTagsTheme.primaryText(for: colorScheme) : POTagsTheme.secondaryText(for: colorScheme)
        configuration.label
            .font(POTagsTheme.fontFootnoteMedium)
            .foregroundStyle(isHovered ? POTagsTheme.primaryText(for: colorScheme) : base)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Capsule(style: .continuous)
                    .fill(isHovered ? POTagsTheme.primaryText(for: colorScheme).opacity(colorScheme == .dark ? 0.10 : 0.06) : Color.clear)
            )
            .contentShape(Capsule(style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.35)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 卡片/列表项/路径选择器交互样式（同心连续圆角 + 悬停柔亮 + 按压 0.985）
public struct SubtleCardButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let cornerRadius: CGFloat
    let isSelected: Bool
    let fillWhenIdle: Bool
    @ViewState private var isHovered: Bool = false

    public init(cornerRadius: CGFloat = 14, isSelected: Bool = false, fillWhenIdle: Bool = true) {
        self.cornerRadius = cornerRadius
        self.isSelected = isSelected
        self.fillWhenIdle = fillWhenIdle
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fillColor: Color = {
            if isSelected { return POTagsTheme.elevatedSurface(for: colorScheme) }
            if isHovered { return POTagsTheme.elevatedSurface(for: colorScheme).opacity(0.85) }
            return fillWhenIdle ? POTagsTheme.surface(for: colorScheme) : Color.clear
        }()
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(fillColor)
            )
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.985 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.42)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 分段/胶囊切换项按钮（统一悬停/按压态，配合外层 matchedGeometryEffect）
public struct QuietSegmentButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let isSelected: Bool
    @ViewState private var isHovered: Bool = false

    public init(isSelected: Bool) {
        self.isSelected = isSelected
    }

    public func makeBody(configuration: Configuration) -> some View {
        let fg = POTagsTheme.primaryText(for: colorScheme)
        configuration.label
            .foregroundStyle(isSelected ? fg : fg.opacity(isHovered ? 0.92 : 0.72))
            .background(
                Capsule(style: .continuous)
                    .fill(!isSelected && isHovered ? fg.opacity(colorScheme == .dark ? 0.09 : 0.06) : Color.clear)
            )
            .contentShape(Capsule(style: .continuous))
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.4)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}

/// 通透液态玻璃悬浮控制按钮（大气 40–42pt 比例 + Clear Liquid Glass）
public struct FloatingGlassControlButtonStyle: ButtonStyle {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled
    let isCircle: Bool
    let size: CGFloat
    let clear: Bool
    @ViewState private var isHovered: Bool = false

    public init(isCircle: Bool = false, size: CGFloat = 40, clear: Bool = false) {
        self.isCircle = isCircle
        self.size = size
        self.clear = clear
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .frame(minWidth: isCircle ? size : nil, minHeight: size)
            .frame(width: isCircle ? size : nil, height: size)
            .background(
                Capsule(style: .continuous)
                    .fill(isHovered ? Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06) : Color.clear)
            )
            .contentShape(Capsule(style: .continuous))
            .nativeLiquidGlassCapsule(interactive: true, clear: clear)
            .scaleEffect(configuration.isPressed ? 0.95 : 1.0)
            .opacity(isEnabled ? 1.0 : 0.36)
            .animation(POTagsTheme.springHover, value: configuration.isPressed)
            .animation(POTagsTheme.springHover, value: isHovered)
            .onHover { isHovered = $0 }
    }
}
