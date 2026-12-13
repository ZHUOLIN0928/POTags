import SwiftUI
import POTagsCore

/// 后台调度策略液态玻璃分段切换器（Popover 与后台任务详情页唯一复用实现，强制带弹簧动画）
public struct PolicySegmentedControl: View {
    let selected: JobPolicy
    let onSelect: (JobPolicy) -> Void

    public init(selected: JobPolicy, onSelect: @escaping (JobPolicy) -> Void) {
        self.selected = selected
        self.onSelect = onSelect
    }

    public var body: some View {
        LiquidGlassSegmentedControl(
            options: Array(JobPolicy.allCases),
            selected: selected,
            height: 28,
            horizontalPadding: 8,
            fullWidth: true,
            label: { $0.shortLabel },
            onSelect: onSelect
        )
    }
}

/// 统一语义空状态组件（照片墙、人物页、检视器、任务队列共享）
public struct POTagsEmptyStateView: View {
    @Environment(\.colorScheme) private var colorScheme
    let symbol: String
    let title: String
    let subtitle: String?
    let primaryActionTitle: String?
    let primaryAction: (() -> Void)?
    let secondaryActionTitle: String?
    let secondaryAction: (() -> Void)?

    public init(
        symbol: String,
        title: String,
        subtitle: String? = nil,
        primaryActionTitle: String? = nil,
        primaryAction: (() -> Void)? = nil,
        secondaryActionTitle: String? = nil,
        secondaryAction: (() -> Void)? = nil
    ) {
        self.symbol = symbol
        self.title = title
        self.subtitle = subtitle
        self.primaryActionTitle = primaryActionTitle
        self.primaryAction = primaryAction
        self.secondaryActionTitle = secondaryActionTitle
        self.secondaryAction = secondaryAction
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: symbol)
                .font(POTagsTheme.iconEmpty)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

            Text(title)
                .font(POTagsTheme.fontTitle3)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
            }

            if primaryActionTitle != nil || secondaryActionTitle != nil {
                HStack(spacing: 10) {
                    if let secondaryActionTitle, let secondaryAction {
                        Button(secondaryActionTitle, action: secondaryAction)
                            .buttonStyle(QuietSecondaryButtonStyle())
                    }
                    if let primaryActionTitle, let primaryAction {
                        Button(primaryActionTitle, action: primaryAction)
                            .buttonStyle(PrimaryActionButtonStyle())
                    }
                }
                .padding(.top, 4)
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// 弹窗内联反馈条（绝不依赖会被 Sheet 遮挡的父窗口 Toast）
public struct InlineFeedbackBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    let message: String
    let isError: Bool
    let onDismiss: (() -> Void)?

    public init(message: String, isError: Bool = false, onDismiss: (() -> Void)? = nil) {
        self.message = message
        self.isError = isError
        self.onDismiss = onDismiss
    }

    public var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isError ? "exclamationmark.circle.fill" : "checkmark.circle.fill")
                .font(POTagsTheme.iconRegular)
                .foregroundStyle(isError ? Color.red : POTagsTheme.primaryText(for: colorScheme))
            Text(message)
                .font(POTagsTheme.fontFootnoteMedium)
                .foregroundStyle(isError ? Color.red : POTagsTheme.primaryText(for: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
                .buttonStyle(GhostIconButtonStyle(size: 22))
                .help("关闭提示")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isError ? Color.red.opacity(colorScheme == .dark ? 0.16 : 0.10) : POTagsTheme.elevatedSurface(for: colorScheme))
        )
    }
}

/// 独立叶节点星级评分控件（整排连续悬停无间隙，向右滑动时前面已亮星星绝不闪动）
public struct StarRatingControl: View {
    @Environment(\.colorScheme) private var colorScheme
    let rating: Int
    let onChange: (Int) -> Void

    @ViewState private var hoveredStar: Int?
    private let starSlotWidth: CGFloat = 26

    public init(rating: Int, onChange: @escaping (Int) -> Void) {
        self.rating = rating
        self.onChange = onChange
    }

    public var body: some View {
        let activeLevel = hoveredStar ?? rating
        HStack(spacing: 0) {
            Text("评分")
                .font(POTagsTheme.fontSubheadline)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            Spacer()
            HStack(spacing: 0) {
                ForEach(1...5, id: \.self) { star in
                    Button {
                        onChange(rating == star ? 0 : star)
                    } label: {
                        Image(systemName: star <= activeLevel ? "star.fill" : "star")
                            .font(POTagsTheme.iconRegular)
                            .foregroundStyle(
                                star <= activeLevel
                                    ? POTagsTheme.primaryText(for: colorScheme)
                                    : POTagsTheme.secondaryText(for: colorScheme).opacity(0.45)
                            )
                            .frame(width: starSlotWidth, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(GhostIconButtonStyle(size: starSlotWidth))
                    .help(rating == star ? "清除评分" : "评为 \(star) 星")
                    .accessibilityLabel("评为 \(star) 星")
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let location):
                    let idx = max(1, min(5, Int(floor(location.x / starSlotWidth)) + 1))
                    if hoveredStar != idx {
                        hoveredStar = idx
                    }
                case .ended:
                    hoveredStar = nil
                }
            }
        }
    }
}

/// 极简 `(i)` 信息提示圆标（悬停或点击弹出简短注释 Popover，平时页面零灰字干扰）
public struct InfoHintButton: View {
    let text: String
    @ViewState private var isPresented: Bool = false

    public init(_ text: String) {
        self.text = text
    }

    public var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            Image(systemName: "info.circle")
                .font(POTagsTheme.iconSmall)
                .foregroundStyle(.secondary)
        }
        .buttonStyle(GhostIconButtonStyle(size: 22))
        .onHover { hovering in
            if hovering {
                isPresented = true
            }
        }
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            Text(text)
                .font(POTagsTheme.fontFootnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 240, alignment: .leading)
                .padding(12)
        }
    }
}

/// 灵动支付成功风格绿色对勾动画图标（弹性绿圆弹出 + 光环外扩消散 + 矢量路径顺滑绘制）
public struct AnimatedSuccessCheckmarkView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let triggerId: Int

    @ViewState private var circleScale: CGFloat = 0.35
    @ViewState private var circleOpacity: Double = 0
    @ViewState private var checkProgress: CGFloat = 0
    @ViewState private var haloScale: CGFloat = 0.72
    @ViewState private var haloOpacity: Double = 0

    public init(triggerId: Int) {
        self.triggerId = triggerId
    }

    public var body: some View {
        ZStack {
            Circle()
                .stroke(Color(hex: 0x30D158), lineWidth: 2)
                .scaleEffect(haloScale)
                .opacity(haloOpacity)

            Circle()
                .fill(Color(hex: 0x30D158))
                .scaleEffect(circleScale)
                .opacity(circleOpacity)

            CheckmarkStrokeShape()
                .trim(from: 0, to: checkProgress)
                .stroke(
                    Color.white,
                    style: StrokeStyle(lineWidth: 2.3, lineCap: .round, lineJoin: .round)
                )
                .padding(5)
                .scaleEffect(circleScale)
        }
        .frame(width: 22, height: 22)
        .task(id: triggerId) {
            if reduceMotion {
                circleScale = 1.0
                circleOpacity = 1.0
                checkProgress = 1.0
                haloOpacity = 0
                return
            }
            circleScale = 0.35
            circleOpacity = 0
            checkProgress = 0
            haloScale = 0.72
            haloOpacity = 0.55

            withAnimation(.spring(duration: 0.44, bounce: 0.46)) {
                circleScale = 1.0
                circleOpacity = 1.0
            }
            withAnimation(.easeOut(duration: 0.58)) {
                haloScale = 1.55
                haloOpacity = 0
            }
            try? await Task.sleep(for: .milliseconds(110))
            guard !Task.isCancelled else { return }
            withAnimation(.spring(duration: 0.36, bounce: 0.20)) {
                checkProgress = 1.0
            }
        }
    }
}

private struct CheckmarkStrokeShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + rect.width * 0.14, y: rect.minY + rect.height * 0.52))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.42, y: rect.minY + rect.height * 0.78))
        path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.88, y: rect.minY + rect.height * 0.24))
        return path
    }
}
