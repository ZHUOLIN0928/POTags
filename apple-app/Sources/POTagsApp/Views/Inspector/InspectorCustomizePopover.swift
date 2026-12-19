import SwiftUI
import UniformTypeIdentifiers

/// 右侧检视器自定义面板：支持 6 点拖拽把柄直接排序、勾选显隐与即时恢复默认
struct InspectorCustomizePopover: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let layout: InspectorLayoutPreferences

    @ViewState private var draggingSection: InspectorSectionKind?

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

            Divider().opacity(0.4)

            VStack(spacing: 4) {
                ForEach(layout.orderedSections) { section in
                    let isShown = layout.isVisible(section)
                    let isDragging = draggingSection == section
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

                        SixDotDragHandle()
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                            .help("拖动调整顺序")
                    }
                    .opacity(isDragging ? 0.45 : 1.0)
                    .onDrag {
                        draggingSection = section
                        return NSItemProvider(object: section.rawValue as NSString)
                    }
                    .onDrop(
                        of: [UTType.text],
                        delegate: InspectorSectionDropDelegate(
                            target: section,
                            layout: layout,
                            draggingSection: $draggingSection,
                            reduceMotion: reduceMotion
                        )
                    )
                }
            }
        }
        .padding(14)
        .frame(width: 264)
    }
}

/// 原生 6 点（2×3）拖拽把柄图标
private struct SixDotDragHandle: View {
    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.5, height: 2.5)
                    Circle().frame(width: 2.5, height: 2.5)
                }
            }
        }
        .frame(width: 14, height: 18)
        .accessibilityHidden(true)
    }
}

private struct InspectorSectionDropDelegate: DropDelegate {
    let target: InspectorSectionKind
    let layout: InspectorLayoutPreferences
    @Binding var draggingSection: InspectorSectionKind?
    let reduceMotion: Bool

    func dropEntered(info: DropInfo) {
        guard let source = draggingSection, source != target else { return }
        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
            layout.moveSection(source, to: target)
        }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        DropProposal(operation: .move)
    }

    func performDrop(info: DropInfo) -> Bool {
        draggingSection = nil
        return true
    }
}
