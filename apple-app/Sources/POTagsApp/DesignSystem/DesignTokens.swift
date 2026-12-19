import SwiftUI
import AppKit

/// 直接绑定 SwiftUI 原生 `@propertyWrapper struct State<Value>`，
/// 兼容纯 CommandLineTools（MacOSX27.2.sdk）无需 Xcode 专属 SwiftUIMacros 插件。
public typealias ViewState<Value> = SwiftUI.State<Value>

/// Apple 第一方柔和深炭灰 / 纯白极简 + macOS 26/27 原生 Liquid Glass 设计令牌
public enum POTagsTheme {
    // MARK: - Monochrome Surface & Text Tokens (柔和深炭灰，告别刺眼死黑)

    public static func canvas(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x18181A) : Color(hex: 0xFFFFFF)
    }

    public static func surface(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x232326) : Color(hex: 0xF5F5F7)
    }

    public static func elevatedSurface(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x2F2F33) : Color(hex: 0xEAEAEF)
    }

    public static func primaryText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0xF5F5F7) : Color(hex: 0x1D1D1F)
    }

    public static func secondaryText(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(hex: 0x9E9EA4) : Color(hex: 0x6E6E73)
    }

    public static func hairline(for scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.08)
    }

    // MARK: - Semantic Typography Ramp (Views 严禁硬编码 .system(size:))

    public static let fontMicro = Font.system(size: 11, weight: .medium)
    public static let fontMono = Font.system(size: 12, weight: .regular, design: .monospaced)
    public static let fontCaption = Font.system(size: 12.5, weight: .regular)
    public static let fontCaptionSemibold = Font.system(size: 12.5, weight: .semibold)
    public static let fontFootnote = Font.system(size: 13, weight: .regular)
    public static let fontFootnoteMedium = Font.system(size: 13, weight: .medium)
    public static let fontSubheadline = Font.system(size: 13.5, weight: .regular)
    public static let fontSubheadlineMedium = Font.system(size: 13.5, weight: .medium)
    public static let fontSubheadlineSemibold = Font.system(size: 13.5, weight: .semibold)
    public static let fontBody = Font.system(size: 14, weight: .regular)
    public static let fontBodyMedium = Font.system(size: 14, weight: .medium)
    public static let fontSidebarItem = Font.system(size: 14.5, weight: .medium)
    public static let fontSidebarCount = Font.system(size: 13, weight: .medium)
    public static let fontSidebarHeader = Font.system(size: 15, weight: .semibold)
    public static let fontBodyStrong = Font.system(size: 15, weight: .semibold)
    public static let fontTitle3 = Font.system(size: 19, weight: .semibold)
    public static let fontTitle2 = Font.system(size: 24, weight: .semibold)
    public static let fontTitle1 = Font.system(size: 28, weight: .semibold)
    public static let fontDisplay = Font.system(size: 34, weight: .semibold)

    // MARK: - Semantic Icon Scales

    public static let iconMicro = Font.system(size: 11, weight: .semibold)
    public static let iconSmall = Font.system(size: 12.5, weight: .semibold)
    public static let iconRegular = Font.system(size: 14.5, weight: .medium)
    public static let iconMedium = Font.system(size: 15.5, weight: .medium)
    public static let iconLarge = Font.system(size: 17, weight: .medium)
    public static let iconActionLarge = Font.system(size: 21, weight: .medium)
    public static let iconEmpty = Font.system(size: 36, weight: .ultraLight)

    /// Apple Photos 风格搜索命中高亮黄与高对比深炭黑文字
    public static let searchHighlightYellow = Color(hex: 0xFFD60A)
    public static let searchHighlightInk = Color(hex: 0x1D1D1F)
    public static let iconHero = Font.system(size: 48, weight: .ultraLight)

    // MARK: - Semantic Motion Curves (WWDC23 Springs + Reduce Motion Support)

    public static let springSelect = Animation.spring(duration: 0.30, bounce: 0.08)
    public static let springEmerge = Animation.spring(duration: 0.34, bounce: 0.0)
    public static let springRecede = Animation.spring(duration: 0.22, bounce: 0.0)
    public static let springPage = Animation.spring(duration: 0.36, bounce: 0.0)
    public static let springHover = Animation.spring(duration: 0.18, bounce: 0.0)
    public static let springQuickFade = Animation.easeOut(duration: 0.16)
    public static let gridZoomCurve = Animation.timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.28)

    public static func motion(_ animation: Animation, reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeInOut(duration: 0.14) : animation
    }
}

public extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Progressive Top Edge Blur Backdrop

public struct ProgressiveTopEdgeBlur: View {
    @Environment(\.colorScheme) private var colorScheme
    let height: CGFloat

    public init(height: CGFloat = 92) {
        self.height = height
    }

    public var body: some View {
        // 配合 ScrollView 原生 .scrollEdgeEffectStyle(.soft, for: .top) 提供柔和顶缘渐变，
        // 不再叠加 .ultraThinMaterial.mask 防止 SwiftUI 转场时 AppKit NSVisualEffectView 丢失遮罩闪出黑色矩形
        LinearGradient(
            stops: [
                .init(color: POTagsTheme.canvas(for: colorScheme).opacity(0.94), location: 0.0),
                .init(color: POTagsTheme.canvas(for: colorScheme).opacity(0.76), location: 0.45),
                .init(color: POTagsTheme.canvas(for: colorScheme).opacity(0.32), location: 0.78),
                .init(color: POTagsTheme.canvas(for: colorScheme).opacity(0.0), location: 1.0)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
        .frame(height: height)
        .allowsHitTesting(false)
    }
}

// MARK: - Native macOS 26/27 Liquid Glass & Concentric Surface Modifiers

private struct NativeLiquidGlassCapsuleModifier: ViewModifier {
    let interactive: Bool
    let clear: Bool

    func body(content: Content) -> some View {
        let baseGlass: Glass = clear ? .clear : .regular
        content.glassEffect(interactive ? baseGlass.interactive() : baseGlass, in: .capsule)
    }
}

private struct NativeLiquidGlassPanelModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(
                        colorScheme == .dark
                            ? Color(hex: 0x161618).opacity(0.76)
                            : Color.white.opacity(0.80)
                    )
            )
            .glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
    }
}

private struct QuietSurfaceCardModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(POTagsTheme.surface(for: colorScheme))
            )
    }
}

private struct PotagsFieldChromeModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    let isFocused: Bool
    let cornerRadius: CGFloat

    func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(POTagsTheme.canvas(for: colorScheme))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        isFocused
                            ? Color.accentColor.opacity(0.82)
                            : Color.primary.opacity(colorScheme == .dark ? 0.18 : 0.14),
                        lineWidth: isFocused ? 1.5 : 1.0
                    )
            )
            .animation(POTagsTheme.springHover, value: isFocused)
    }
}

public extension View {
    /// 悬浮液态玻璃胶囊（默认 `.regular` 动态适应底层明暗确保文字高对比度可读）
    func nativeLiquidGlassCapsule(interactive: Bool = true, clear: Bool = false) -> some View {
        modifier(NativeLiquidGlassCapsuleModifier(interactive: interactive, clear: clear))
    }

    /// 悬浮液态玻璃圆角面板（用于右侧悬浮信息检视器与视频控制条）
    func nativeLiquidGlassPanel(cornerRadius: CGFloat = 22) -> some View {
        modifier(NativeLiquidGlassPanelModifier(cornerRadius: cornerRadius))
    }

    func nativeSoftTopEdgeBlur() -> some View {
        self.scrollEdgeEffectStyle(.soft, for: .top)
    }

    func nativeSoftVerticalEdgeBlur() -> some View {
        self.scrollEdgeEffectStyle(.soft, for: .vertical)
    }

    /// 原生悬浮细滚动条（`.overlay` 风格）：滚动即浮现可拖拽，绝不挤占右侧常驻灰槽
    func forceOverlayScrollbars(topInset: CGFloat = 0) -> some View {
        self
            .scrollIndicators(.automatic)
            .background(OverlayScrollerStyleEnforcer(topInset: topInset).allowsHitTesting(false))
    }

    /// Apple 原生数字变更模糊+上下滚动过渡（用于照片计数、人物合并计数、侧栏角标等）
    func numericRollTransition() -> some View {
        self.contentTransition(.numericText())
    }

    func quietSurfaceCard(cornerRadius: CGFloat = 16) -> some View {
        modifier(QuietSurfaceCardModifier(cornerRadius: cornerRadius))
    }

    /// 聚焦描边修饰器，用于自定义 `.plain` 文本输入框（未聚焦时保持清晰灰框轮廓与底层卡片区隔）
    func potagsFieldChrome(isFocused: Bool, cornerRadius: CGFloat = 12) -> some View {
        modifier(PotagsFieldChromeModifier(isFocused: isFocused, cornerRadius: cornerRadius))
    }
}
