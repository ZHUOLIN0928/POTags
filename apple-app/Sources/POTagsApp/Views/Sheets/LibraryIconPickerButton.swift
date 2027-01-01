import SwiftUI
import POTagsCore

/// 紧凑的资源库自定义图标选择按钮（点击弹出 5 列 SF Symbol 网格）
struct LibraryIconPickerButton: View {
    @Environment(\.colorScheme) private var colorScheme
    let selectedSymbol: String
    var size: CGFloat = 34
    let onSelect: (String) -> Void

    @ViewState private var showPicker: Bool = false

    private let gridColumns = Array(repeating: GridItem(.fixed(42), spacing: 6), count: 5)

    var body: some View {
        Button {
            showPicker.toggle()
        } label: {
            Image(systemName: selectedSymbol)
                .font(POTagsTheme.iconRegular)
                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                .frame(width: size, height: size)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 9, isSelected: showPicker, fillWhenIdle: true))
        .help("更换资源库图标")
        .accessibilityLabel("选择资源库图标")
        .popover(isPresented: $showPicker, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text("选择资源库图标")
                    .font(POTagsTheme.fontBodyStrong)

                LazyVGrid(columns: gridColumns, spacing: 6) {
                    ForEach(KnownLibraryRecord.iconChoices, id: \.symbol) { choice in
                        let isSelected = choice.symbol == selectedSymbol
                        Button {
                            onSelect(choice.symbol)
                            showPicker = false
                        } label: {
                            Image(systemName: choice.symbol)
                                .font(POTagsTheme.iconRegular)
                                .foregroundStyle(isSelected ? Color.accentColor : POTagsTheme.primaryText(for: colorScheme))
                                .frame(width: 40, height: 36)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: isSelected, fillWhenIdle: false))
                        .help(choice.label)
                        .accessibilityLabel(choice.label)
                    }
                }
            }
            .padding(14)
        }
    }
}
