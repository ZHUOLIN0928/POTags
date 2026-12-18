import SwiftUI

/// 右侧检视器自定义面板：支持勾选各信息卡片显隐、调整上下顺序与恢复默认
struct InspectorCustomizePopover: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let layout: InspectorLayoutPreferences

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("自定义信息栏", systemImage: "slider.horizontal.3")
                    .font(POTagsTheme.fontBodyStrong)
                Spacer()
                Button("恢复默认") {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        layout.resetToDefault()
                    }
                }
                .buttonStyle(InlineTextButtonStyle())
            }

            Text("勾选要显示的模块，并调整排列顺序。")
                .font(POTagsTheme.fontCaption)
                .foregroundStyle(.secondary)

            Divider().opacity(0.4)

            VStack(spacing: 4) {
                ForEach(Array(layout.orderedSections.enumerated()), id: \.element.id) { index, section in
                    let isShown = layout.isVisible(section)
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion)) {
                                layout.toggleVisibility(section)
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isShown ? "checkmark.circle.fill" : "circle")
                                    .font(POTagsTheme.iconRegular)
                                    .foregroundStyle(isShown ? Color.accentColor : Color.secondary)
                                Image(systemName: section.systemSymbol)
                                    .font(POTagsTheme.iconSmall)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 18)
                                Text(section.title)
                                    .font(POTagsTheme.fontSubheadlineMedium)
                                    .foregroundStyle(isShown ? .primary : .secondary)
                                Spacer()
                            }
                            .padding(.vertical, 5)
                            .padding(.horizontal, 6)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, isSelected: false, fillWhenIdle: false))

                        HStack(spacing: 2) {
                            Button {
                                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                    layout.moveSection(section, direction: -1)
                                }
                            } label: {
                                Image(systemName: "chevron.up")
                                    .font(POTagsTheme.iconMicro)
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 22))
                            .disabled(index == 0)
                            .help("上移")

                            Button {
                                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                                    layout.moveSection(section, direction: 1)
                                }
                            } label: {
                                Image(systemName: "chevron.down")
                                    .font(POTagsTheme.iconMicro)
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 22))
                            .disabled(index == layout.orderedSections.count - 1)
                            .help("下移")
                        }
                    }
                }
            }
        }
        .padding(14)
        .frame(width: 280)
    }
}
