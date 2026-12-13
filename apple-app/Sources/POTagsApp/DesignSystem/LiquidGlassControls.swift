import SwiftUI

/// macOS 26/27 原生液态玻璃分段选择器（统一用于任务筛选、策略切换、导出标签与筛选弹窗）
public struct LiquidGlassSegmentedControl<Option: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let options: [Option]
    let selected: Option
    let label: (Option) -> String
    var height: CGFloat = 30
    var horizontalPadding: CGFloat = 12
    var fullWidth: Bool = false
    let onSelect: (Option) -> Void

    @Namespace private var thumbNamespace

    public init(
        options: [Option],
        selected: Option,
        height: CGFloat = 30,
        horizontalPadding: CGFloat = 12,
        fullWidth: Bool = false,
        label: @escaping (Option) -> String,
        onSelect: @escaping (Option) -> Void
    ) {
        self.options = options
        self.selected = selected
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.fullWidth = fullWidth
        self.label = label
        self.onSelect = onSelect
    }

    public var body: some View {
        GlassEffectContainer(spacing: 2) {
            HStack(spacing: 2) {
                ForEach(options, id: \.self) { option in
                    let isSelected = (option == selected)
                    Button {
                        guard !isSelected else { return }
                        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                            onSelect(option)
                        }
                    } label: {
                        Text(label(option))
                            .font(isSelected ? POTagsTheme.fontFootnoteMedium.weight(.semibold) : POTagsTheme.fontFootnoteMedium)
                            .lineLimit(1)
                            .padding(.horizontal, fullWidth ? 6 : horizontalPadding)
                            .frame(maxWidth: fullWidth ? .infinity : nil)
                            .frame(height: height)
                            .background {
                                if isSelected {
                                    Capsule(style: .continuous)
                                        .fill(
                                            colorScheme == .dark
                                                ? Color.white.opacity(0.18)
                                                : Color.white.opacity(0.92)
                                        )
                                        .overlay(
                                            Capsule(style: .continuous)
                                                .strokeBorder(
                                                    colorScheme == .dark
                                                        ? Color.white.opacity(0.12)
                                                        : Color.black.opacity(0.06),
                                                    lineWidth: 0.5
                                                )
                                        )
                                        .matchedGeometryEffect(id: "liquidGlassSegmentThumb", in: thumbNamespace)
                                }
                            }
                    }
                    .buttonStyle(QuietSegmentButtonStyle(isSelected: isSelected))
                }
            }
            .padding(3)
            .nativeLiquidGlassCapsule(interactive: true, clear: false)
        }
    }
}

/// macOS 26/27 原生液态玻璃下拉选择器（取代传统平底 `.pickerStyle(.menu)`）
public struct LiquidGlassMenuOption<Value: Hashable>: Identifiable {
    public let id: Value
    public let title: String
    public let value: Value

    public init(title: String, value: Value) {
        self.id = value
        self.title = title
        self.value = value
    }
}

public struct LiquidGlassMenuPicker<Value: Hashable>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selection: Value
    let options: [LiquidGlassMenuOption<Value>]
    var isDisabled: Bool = false

    public init(
        selection: Binding<Value>,
        options: [LiquidGlassMenuOption<Value>],
        isDisabled: Bool = false
    ) {
        self._selection = selection
        self.options = options
        self.isDisabled = isDisabled
    }

    private var currentTitle: String {
        options.first(where: { $0.value == selection })?.title ?? ""
    }

    public var body: some View {
        Menu {
            ForEach(options) { option in
                Button {
                    selection = option.value
                } label: {
                    HStack {
                        Text(option.title)
                        if option.value == selection {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(currentTitle)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 30)
            .nativeLiquidGlassCapsule(interactive: !isDisabled, clear: false)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
    }
}
