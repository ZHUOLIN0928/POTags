import SwiftUI
import POTagsCore

/// 自适应液态玻璃顶栏：
/// - 顶栏空白区域承接窗口拖拽并阻断点击穿透；支持滚动方向感知的标题/日期交互层级切换。
struct PhotoGridHeaderBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let onBackFromPerson: (() -> Void)?
    let leadingSafeInset: CGFloat
    var stickyHeaderState: GridStickyHeaderState? = nil
    var isStickyMonthEnabled: Bool = false
    var containerWidth: CGFloat = 1040

    @ViewState private var showFilterPopover: Bool = false
    @ViewState private var showDensityPopover: Bool = false
    @ViewState private var headerTitleAppeared: Bool = false

    var body: some View {
        ZStack {
            TopBarWindowDragGuard()
                .frame(height: 68)
                .padding(.trailing, 18)

            HStack(alignment: .center, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    if let onBackFromPerson {
                        Button(action: onBackFromPerson) {
                            Image(systemName: "chevron.left")
                                .font(POTagsTheme.iconRegular)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 36))
                        .help("返回人物 (⌘[)")
                        .keyboardShortcut("[", modifiers: .command)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HeaderDynamicTitleView(
                            defaultTitle: store.currentHeaderTitle,
                            stickyHeaderState: stickyHeaderState,
                            isStickyMonthEnabled: isStickyMonthEnabled
                        )
                        .offset(y: (onBackFromPerson != nil && !headerTitleAppeared && !reduceMotion) ? 12 : 0)
                        .opacity((onBackFromPerson != nil && !headerTitleAppeared) ? 0 : 1)

                        HStack(spacing: 8) {
                            HeaderActiveDatePillView(
                                stickyHeaderState: stickyHeaderState,
                                isStickyMonthEnabled: isStickyMonthEnabled
                            )
                            subtitleSummaryView
                            SelectionCountBadge(selectionState: store.selectionState)
                        }
                        .frame(height: 18)
                    }
                    .allowsHitTesting(false)
                }

                Spacer(minLength: 10)
                toolbarCluster
            }
            .padding(.leading, 20 + leadingSafeInset)
            .padding(.trailing, 20)
            .padding(.top, 14)
            .padding(.bottom, 10)
        }
        .onAppear {
            if onBackFromPerson != nil {
                headerTitleAppeared = false
                withAnimation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion)) {
                    headerTitleAppeared = true
                }
            } else {
                headerTitleAppeared = true
            }
        }
    }

    private var subtitleSummaryView: some View {
        let isSearching = !store.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let favPeopleCount = (store.selection == .album("smart-favorites") && !isSearching) ? store.favoritePeople.count : 0
        return HStack(spacing: 0) {
            if isSearching {
                Text("已搜索到 ")
                Text("\(store.totalAssetCount)").numericRollTransition().animation(POTagsTheme.springSelect, value: store.totalAssetCount)
                Text(" 个结果")
                if store.totalAssetCount > 0 { Text(" · \(store.mediaCountSubtitle)") }
                if store.searchHighlightState.isDeepSearching { Text(" · 语义补全中…").foregroundStyle(.tertiary) }
            } else if favPeopleCount > 0 || store.photoCount > 0 || store.videoCount > 0 {
                if favPeopleCount > 0 {
                    Text("\(favPeopleCount)").numericRollTransition().animation(POTagsTheme.springSelect, value: favPeopleCount)
                    Text(" 位人物")
                    if store.photoCount > 0 || store.videoCount > 0 { Text(" · ") }
                }
                if store.photoCount > 0 {
                    Text("\(store.photoCount)").numericRollTransition().animation(POTagsTheme.springSelect, value: store.photoCount)
                    Text(" 张照片")
                }
                if store.photoCount > 0 && store.videoCount > 0 { Text(" · ") }
                if store.videoCount > 0 {
                    Text("\(store.videoCount)").numericRollTransition().animation(POTagsTheme.springSelect, value: store.videoCount)
                    Text(" 个视频")
                }
            } else {
                Text("暂无项目")
            }
            if store.isInitialScanning { Text(" · 后台扫描中…").foregroundStyle(Color.accentColor) }
        }
        .font(POTagsTheme.fontFootnoteMedium)
        .monospacedDigit()
        .foregroundStyle(.primary.opacity(colorScheme == .dark ? 0.80 : 0.72))
        .shadow(color: colorScheme == .dark ? .black.opacity(0.45) : .white.opacity(0.85), radius: 2, y: 0.5)
        .lineLimit(1)
    }

    private var activePersonCluster: PersonCluster? {
        guard case .person(let pid) = store.selection else { return nil }
        return store.people.first(where: { $0.personId == pid })
    }

    private var toolbarCluster: some View {
        GlassEffectContainer(spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                if let person = activePersonCluster {
                    Button {
                        store.openPersonConfirmMoreSheet(personId: person.personId)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "person.crop.circle.badge.questionmark").font(POTagsTheme.iconSmall)
                            Text("确认更多照片").font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(.horizontal, 14)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .help("复核相似度处于边界的候选照片并更新人物模型")

                    Button {
                        Task { await store.togglePersonFavorite(personId: person.personId) }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: person.isFavorite ? "heart.fill" : "heart")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(person.isFavorite ? Color.red : Color.primary)
                                .symbolEffect(.bounce, value: person.isFavorite)
                            Text(person.isFavorite ? "已收藏" : "收藏人物").font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(.horizontal, 14)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                    .help(person.isFavorite ? "取消收藏「\(person.name)」" : "收藏「\(person.name)」")
                }

                SelectAllToolbarButton(store: store, selectionState: store.selectionState)
                MultiSelectModeButton(store: store, selectionState: store.selectionState)

                HStack(alignment: .center, spacing: 2) {
                    Button { showFilterPopover.toggle() } label: {
                        Image(systemName: store.gridFilter.isActive ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle")
                            .font(POTagsTheme.iconRegular)
                            .foregroundStyle(store.gridFilter.isActive ? Color.accentColor : Color.primary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: showFilterPopover || store.gridFilter.isActive))
                    .help("筛选")
                    .overlay(alignment: .bottom) {
                        Color.clear.frame(width: 1, height: 1).offset(y: 8)
                            .popover(isPresented: $showFilterPopover, arrowEdge: .bottom) { GridFilterPopoverView(store: store) }
                    }

                    Button {
                        store.exportInitialTab = 0
                        store.showExportSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up").font(POTagsTheme.iconRegular).frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .disabled(store.totalAssetCount == 0)
                    .help("导出 (⌘E)")

                    Button { showDensityPopover.toggle() } label: {
                        Image(systemName: "square.grid.2x2").font(POTagsTheme.iconRegular).aspectRatio(contentMode: .fit).frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: showDensityPopover))
                    .help("网格密度")
                    .overlay(alignment: .bottom) {
                        Color.clear.frame(width: 1, height: 1).offset(y: 8)
                            .popover(isPresented: $showDensityPopover, arrowEdge: .bottom) {
                                GridDensityPopoverView(store: store, isPresented: $showDensityPopover, containerWidth: containerWidth)
                            }
                    }

                    Button {
                        if !store.showInspector && store.selectionState.primarySelectedAssetId == nil,
                           let firstId = store.assets.first?.assetId {
                            store.selectionState.focusSingle(firstId)
                        }
                        withAnimation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion)) {
                            store.showInspector.toggle()
                        }
                    } label: {
                        Image(systemName: "sidebar.right").font(POTagsTheme.iconRegular).frame(width: 20, height: 20)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: store.showInspector))
                    .disabled(store.totalAssetCount == 0)
                    .help("信息检视器 (⌘I)")
                }
                .padding(.horizontal, 4)
                .frame(height: 40)
                .fixedSize(horizontal: true, vertical: false)
                .nativeLiquidGlassCapsule(interactive: false, clear: false)
            }
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

/// Isolated header title observer supporting:
/// - State A (at top): primary category/library title at full crispness
/// - State B (scrolling down): active date smoothly promoted into headline
/// - State C (scrolling up mid-list): primary title smoothly emerges back on top while date
///   glides downward & scales into `HeaderActiveDatePillView` directly underneath.
private struct HeaderDynamicTitleView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let defaultTitle: String
    let stickyHeaderState: GridStickyHeaderState?
    let isStickyMonthEnabled: Bool

    var body: some View {
        let activeMonth = isStickyMonthEnabled ? stickyHeaderState?.activeMonthTitle : nil
        let isRevealing = isStickyMonthEnabled && (stickyHeaderState?.isRevealingPrimaryTitle ?? false) && activeMonth != nil
        let showDateHeadline = activeMonth != nil && !isRevealing
        let displayedText = showDateHeadline ? (activeMonth ?? defaultTitle) : defaultTitle
        let shadowColor = colorScheme == .dark ? Color.black.opacity(0.45) : Color.white.opacity(0.85)

        ZStack(alignment: .leading) {
            Text(displayedText)
                .id(showDateHeadline ? "date-\(displayedText)" : "primary-\(displayedText)")
                .font(POTagsTheme.fontTitle2)
                .tracking(-0.4)
                .foregroundStyle(.primary)
                .shadow(color: shadowColor, radius: 2, y: 0.5)
                .lineLimit(1)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .asymmetric(
                            insertion: .offset(y: showDateHeadline ? 14 : -14)
                                .combined(with: .scale(scale: 0.96, anchor: .leading))
                                .combined(with: .opacity),
                            removal: .offset(y: showDateHeadline ? -14 : 14)
                                .combined(with: .scale(scale: showDateHeadline ? 0.96 : 0.88, anchor: .leading))
                                .combined(with: .opacity)
                        )
                )
        }
        .frame(height: 32, alignment: .leading)
        .clipped()
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: showDateHeadline)
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: displayedText)
    }
}

private struct HeaderActiveDatePillView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let stickyHeaderState: GridStickyHeaderState?
    let isStickyMonthEnabled: Bool

    var body: some View {
        let activeMonth = isStickyMonthEnabled ? stickyHeaderState?.activeMonthTitle : nil
        let isRevealing = isStickyMonthEnabled && (stickyHeaderState?.isRevealingPrimaryTitle ?? false) && activeMonth != nil
        Group {
            if isRevealing, let activeMonth {
                Text(activeMonth)
                    .font(POTagsTheme.fontMicro)
                    .monospacedDigit()
                    .foregroundStyle(.primary.opacity(colorScheme == .dark ? 0.92 : 0.86))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(Color.primary.opacity(colorScheme == .dark ? 0.16 : 0.09)))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .asymmetric(
                                insertion: .offset(y: -8).combined(with: .scale(scale: 1.15, anchor: .leading)).combined(with: .opacity),
                                removal: .offset(y: -8).combined(with: .scale(scale: 1.15, anchor: .leading)).combined(with: .opacity)
                            )
                    )
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: isRevealing)
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: activeMonth)
    }
}

private struct MultiSelectModeButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: AppStore
    let selectionState: SelectionState

    var body: some View {
        let active = selectionState.isMultiSelectMode
        Button {
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                if active { selectionState.exitMultiSelect() } else { selectionState.enterMultiSelect() }
            }
        } label: {
            Text(active ? "完成" : "选择").font(POTagsTheme.fontBodyMedium).padding(.horizontal, 14)
        }
        .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
        .disabled(store.totalAssetCount == 0 && !active)
        .help(active ? "退出多选 (Esc)" : "多选照片")
    }
}

private struct SelectAllToolbarButton: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: AppStore
    let selectionState: SelectionState

    var body: some View {
        if selectionState.isMultiSelectMode {
            let allSelected = store.totalAssetCount > 0 && selectionState.selectionCount >= store.totalAssetCount
            Button {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    if allSelected { selectionState.selectedAssetIds.removeAll() } else { store.selectAllGridAssets() }
                }
            } label: {
                Text(allSelected ? "取消全选" : "全选").font(POTagsTheme.fontBodyMedium).padding(.horizontal, 14)
            }
            .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
            .disabled(store.totalAssetCount == 0)
            .help(allSelected ? "取消全部选择" : "全选当前照片 (⌘A)")
            .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
        }
    }
}

private struct SelectionCountBadge: View {
    let selectionState: SelectionState

    var body: some View {
        if selectionState.isMultiSelectMode {
            HStack(spacing: 0) {
                Text("· ")
                if selectionState.selectionCount > 0 {
                    Text("已选 ")
                    Text("\(selectionState.selectionCount)").numericRollTransition().animation(POTagsTheme.springSelect, value: selectionState.selectionCount)
                    Text(" 项")
                } else {
                    Text("拖动可框选")
                }
            }
            .font(POTagsTheme.fontFootnoteMedium)
            .monospacedDigit()
            .foregroundStyle(.secondary)
            .transition(.opacity)
        }
    }
}
