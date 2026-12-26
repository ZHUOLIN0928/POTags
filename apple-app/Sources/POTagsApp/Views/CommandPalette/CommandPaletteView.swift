import SwiftUI
import POTagsCore

/// Apple Spotlight 极简质感 `⌘K` 全局命令面板与快速语义搜索浮层
struct CommandPaletteView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    @Bindable var state: CommandPaletteState
    let onOpenSettings: () -> Void
    let onOpenAsset: (String) -> Void

    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            searchInputBar

            Divider()
                .overlay(POTagsTheme.hairline(for: colorScheme))

            resultListSection

            Divider()
                .overlay(POTagsTheme.hairline(for: colorScheme))

            CommandPaletteKeyHintBar(resultCount: state.flatItems.count)
        }
        .frame(maxWidth: 620)
        .background(paletteBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.08),
                    lineWidth: 0.75
                )
        )
        .shadow(
            color: colorScheme == .dark ? Color.black.opacity(0.46) : Color.black.opacity(0.14),
            radius: colorScheme == .dark ? 36 : 30,
            x: 0,
            y: 14
        )
        .padding(.horizontal, 24)
        .task(id: state.openNonce) {
            await Task.yield()
            isSearchFocused = true
        }
    }

    private var paletteBackground: Color {
        colorScheme == .dark ? Color(hex: 0x1C1C1E) : Color(hex: 0xFFFFFF)
    }

    private var searchInputBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(POTagsTheme.iconLarge)
                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))

            ZStack(alignment: .leading) {
                if state.query.isEmpty {
                    Text("搜索命令、照片、备注、OCR 或地点…")
                        .font(POTagsTheme.fontTitle3.weight(.regular))
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme).opacity(0.78))
                        .lineLimit(1)
                        .allowsHitTesting(false)
                }

                TextField("", text: $state.query)
                    .textFieldStyle(.plain)
                    .font(POTagsTheme.fontTitle3.weight(.regular))
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .focused($isSearchFocused)
                    .onChange(of: state.query) { _, _ in
                        store.refreshCommandPaletteResults(resetSelection: true)
                    }
            }

            if !state.query.isEmpty {
                Button {
                    state.query = ""
                    isSearchFocused = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
                .buttonStyle(GhostIconButtonStyle(size: 28))
                .accessibilityLabel("清空输入")
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 15)
    }

    private var resultListSection: some View {
        let highlightedId = state.highlightedItem?.id
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(state.groups) { group in
                        Text(group.section.rawValue)
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .padding(.horizontal, 12)
                            .padding(.top, group.id == state.groups.first?.id ? 8 : 12)
                            .padding(.bottom, 4)

                        ForEach(group.items) { item in
                            CommandPaletteResultRow(
                                item: item,
                                isHighlighted: item.id == highlightedId,
                                onHover: { state.selectItem(id: item.id) },
                                onSelect: {
                                    store.executeCommandPaletteItem(
                                        item,
                                        onOpenSettings: onOpenSettings,
                                        onOpenAsset: onOpenAsset
                                    )
                                }
                            )
                            .id(item.id)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 10)
            }
            .frame(maxHeight: 400)
            .scrollIndicators(.automatic)
            .onChange(of: state.highlightedIndex) { _, _ in
                if let targetId = state.highlightedItem?.id {
                    proxy.scrollTo(targetId, anchor: nil)
                }
            }
        }
    }
}
