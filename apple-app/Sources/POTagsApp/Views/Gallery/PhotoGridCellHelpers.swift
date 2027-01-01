import SwiftUI
import AppKit
import POTagsCore

/// 隔离的框选矩形浮层：120Hz 拉框仅重绘自身，绝不重算底层照片网格
struct MarqueeSelectionBoxOverlay: View {
    let state: MarqueeOverlayState

    var body: some View {
        if let rect = state.rect {
            Rectangle()
                .fill(Color.accentColor.opacity(0.16))
                .overlay(Rectangle().strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1))
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
                .allowsHitTesting(false)
        }
    }
}

/// 隔离右键菜单视图：避免 `PhotoGridCell.body` 订阅 `selectionState.selectedAssetIds`
struct PhotoGridCellContextMenu: View {
    let item: AssetGridItem
    let selectionState: SelectionState
    let isViewingUserAlbum: Bool
    let isViewingPerson: Bool
    let isViewingPrivacyReview: Bool
    let onOpenLightbox: () -> Void
    let onToggleFavorite: () -> Void
    let onToggleSelect: () -> Void
    let onRemoveFromAlbum: () -> Void
    let onRemoveFromPerson: (() -> Void)?
    let onMoveToVault: () -> Void
    let onMarkPrivacySafe: (() -> Void)?
    let onRevealInFinder: () -> Void
    let onExport: () -> Void
    let addToAlbumMenu: () -> AnyView

    var body: some View {
        let isItemSelected = selectionState.isSelected(item.assetId)
        let multiCount = isItemSelected ? max(1, selectionState.selectionCount) : 1
        Button(action: onOpenLightbox) {
            Label("打开大图", systemImage: "arrow.up.left.and.arrow.down.right")
        }
        Button(action: onToggleFavorite) {
            Label(item.isFavorite ? "取消收藏" : "收藏", systemImage: item.isFavorite ? "heart.slash" : "heart")
        }
        Button(action: onToggleSelect) {
            Label(isItemSelected ? "取消选择" : "多选此项", systemImage: isItemSelected ? "checkmark.circle.fill" : "checkmark.circle")
        }
        Divider()
        Menu {
            addToAlbumMenu()
        } label: {
            Label(multiCount > 1 ? "将 \(multiCount) 项添加到相簿" : "添加到相簿", systemImage: "rectangle.stack.badge.plus")
        }
        if isViewingUserAlbum {
            Button(role: .destructive, action: onRemoveFromAlbum) {
                Label(multiCount > 1 ? "从相簿移出 \(multiCount) 项" : "从相簿移出", systemImage: "minus.circle")
            }
        }
        if isViewingPerson, let onRemoveFromPerson {
            Button(role: .destructive, action: onRemoveFromPerson) {
                Label("不是此人（移出人物）", systemImage: "person.crop.circle.badge.minus")
            }
        }
        Button(action: onMoveToVault) {
            Label(multiCount > 1 ? "将 \(multiCount) 项移入私密保险箱" : "移入私密保险箱", systemImage: "lock.shield")
        }
        if isViewingPrivacyReview, let onMarkPrivacySafe {
            Button(action: onMarkPrivacySafe) {
                Label(multiCount > 1 ? "标记 \(multiCount) 项为安全" : "标记为安全", systemImage: "checkmark.shield")
            }
        }
        Divider()
        if let path = item.filePath, item.isOnline {
            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([URL(fileURLWithPath: path) as NSURL])
            } label: {
                Label("拷贝原文件", systemImage: "doc.on.doc")
            }
        }
        Button(action: onRevealInFinder) {
            Label("在访达中显示", systemImage: "folder")
        }
        Button(action: onExport) {
            Label(multiCount > 1 ? "导出所选 \(multiCount) 项..." : "导出...", systemImage: "square.and.arrow.up")
        }
    }
}

/// 懒加载右键“添加到相簿”菜单（支持单选与多选批量加入）
struct LazyAddToAlbumMenu: View {
    let store: AppStore
    let fallbackAssetId: String

    private var targetIds: [String] {
        if store.selectionState.isSelected(fallbackAssetId), store.selectionState.selectionCount > 1 {
            return Array(store.selectionState.selectedAssetIds)
        }
        return [fallbackAssetId]
    }

    var body: some View {
        ForEach(store.userAlbums) { album in
            Button(album.title) {
                Task { await store.addAssets(targetIds, toAlbum: album.albumId) }
            }
        }
        if !store.userAlbums.isEmpty { Divider() }
        Button("新建相簿...") {
            store.addToAlbumTargetAssetIds = targetIds
            store.showNewAlbumSheet = true
        }
    }
}

/// 照片墙底部防撞车自适应浮层容器（协调居中多选批量条与右下角搜索球，窄窗或搜索展开自动避让）
struct PhotoGridBottomDock: View {
    @Bindable var store: AppStore
    let containerWidth: CGFloat
    @Binding var isSearchOrbExpanded: Bool

    var body: some View {
        VStack {
            Spacer()
            let dockBatchLeading = isSearchOrbExpanded && containerWidth < 1180
            ZStack(alignment: dockBatchLeading ? .bottomLeading : .bottom) {
                PhotoGridBatchActionBar(store: store, selectionState: store.selectionState)
                    .padding(.leading, dockBatchLeading ? 20 : 0)
                    .padding(.bottom, 18)
                HStack {
                    Spacer()
                    FloatingBottomSearchOrb(store: store, onExpandedChanged: { isSearchOrbExpanded = $0 })
                        .padding(.trailing, 20)
                        .padding(.bottom, 18)
                }
            }
            .animation(POTagsTheme.springSelect, value: dockBatchLeading)
        }
    }
}

/// 原文件多选/单图拖拽 URL 解析辅助（独立拆分以保持 `PhotoGridView` 精简）
@MainActor
func resolvePhotoGridDragURLs(for item: AssetGridItem, store: AppStore) -> [URL] {
    let selected = store.selectionState.selectedAssetIds
    if selected.contains(item.assetId), selected.count > 1 {
        var orderedIds: [String] = [item.assetId]
        var seen: Set<String> = [item.assetId]
        for gridItem in store.gridItems where selected.contains(gridItem.assetId) && !seen.contains(gridItem.assetId) {
            orderedIds.append(gridItem.assetId)
            seen.insert(gridItem.assetId)
        }
        for id in selected where !seen.contains(id) {
            orderedIds.append(id)
            seen.insert(id)
        }
        return orderedIds.compactMap { id in
            let path = (id == item.assetId ? item.filePath : nil)
                ?? store.localFilePathMap[id]
                ?? store.allFilePathMap[id]
            return path.map { URL(fileURLWithPath: $0) }
        }
    }
    guard let path = item.filePath ?? store.localFilePathMap[item.assetId] ?? store.allFilePathMap[item.assetId] else {
        return []
    }
    return [URL(fileURLWithPath: path)]
}

/// 隔离的 Hero 坐标采集器：写入非观测字典，零 SwiftUI 重绘开销；对悬停/选中/预览源格挂载实时 AppKit 锚点消除滚动与安全区偏移
struct HeroCellFrameObserver: View {
    let assetId: String
    let heroState: HeroTransitionState
    let needsLiveAnchor: Bool

    var body: some View {
        ZStack {
            Color.clear.allowsHitTesting(false)
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("potagsWindowRoot")) } action: {
                    heroState.recordCellFrame($0, for: assetId)
                }
            if needsLiveAnchor {
                HeroCellLiveAnchorView(assetId: assetId, heroState: heroState)
                    .allowsHitTesting(false)
            }
        }
    }
}

private final class HeroPassthroughAnchorNSView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HeroCellLiveAnchorView: NSViewRepresentable {
    let assetId: String
    let heroState: HeroTransitionState

    func makeNSView(context: Context) -> HeroPassthroughAnchorNSView {
        let view = HeroPassthroughAnchorNSView(frame: .zero)
        heroState.registerCellAnchor(view, for: assetId)
        return view
    }

    func updateNSView(_ nsView: HeroPassthroughAnchorNSView, context: Context) {
        heroState.registerCellAnchor(nsView, for: assetId)
    }

    static func dismantleNSView(_ nsView: HeroPassthroughAnchorNSView, coordinator: ()) {}
}

/// 隔离的源单元格隐藏修饰器：仅当该资产正由 QuickLook 或 Hero 浮层接管时隐藏原位（避免重影）
struct HeroCellHiddenSourceModifier: ViewModifier {
    let assetId: String
    let heroState: HeroTransitionState?

    func body(content: Content) -> some View {
        content.opacity(heroState?.hiddenSourceAssetId == assetId ? 0 : 1)
    }
}
