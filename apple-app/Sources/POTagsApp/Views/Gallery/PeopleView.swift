import SwiftUI
import POTagsCore

/// 仿 Apple Photos + SpringBoard 主屏手势的真实人物页：
/// - 实体直接拖走（原位清零无残影），划过边缘实时弹簧避让排序，停驻/自下而上进入头像中心触发液态磁吸合并；
/// - 点击人物改为 Apple Photos 原生「放大展开」动效（底层列表保持挂载零重建卡顿）。
public struct PeopleView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let leadingSafeInset: CGFloat

    @ViewState private var filterText: String = ""
    @ViewState private var isSearchExpanded: Bool = false
    @ViewState private var sortOrder: PeopleSortOrder = .byCount
    @ViewState private var customOrderIds: [String] = []
    @ViewState private var renamingPerson: PersonCluster?
    @ViewState private var renameText: String = ""
    @ViewState private var renameSubmitted: Bool = false
    @FocusState private var isFilterFocused: Bool
    @ViewState private var draggingPersonId: String?
    @ViewState private var mergeTargetId: String?
    @ViewState private var frameBox = PeopleCardFrameBox()
    @ViewState private var dragOverlay = PeopleDragOverlayState()

    public init(store: AppStore, leadingSafeInset: CGFloat = 0) {
        self.store = store
        self.leadingSafeInset = leadingSafeInset
    }

    private let columns = [GridItem(.adaptive(minimum: 164, maximum: 204), spacing: 26)]
    private var activePersonId: String? {
        if case .person(let pid) = store.selection { return pid }
        return nil
    }

    private var filteredPeople: [PersonCluster] {
        sortOrder.sorted(store.people, filterText: filterText, customOrderIds: customOrderIds)
    }

    public var body: some View {
        ZStack {
            // 始终保留人物列表挂载，进入人物详情时柔和放大退隐，返回零重建卡顿
            peopleOverview
                .scaleEffect((activePersonId != nil && !reduceMotion) ? 1.04 : 1.0)
                .opacity(activePersonId == nil ? 1.0 : 0.0)
                .allowsHitTesting(activePersonId == nil)
                .accessibilityHidden(activePersonId != nil)

            if let pid = activePersonId {
                PersonDetailView(
                    store: store,
                    personId: pid,
                    leadingSafeInset: leadingSafeInset,
                    onBack: { store.selectDestination(.people) }
                )
                .transition(reduceMotion ? .opacity : .scale(scale: 0.90).combined(with: .opacity))
                .zIndex(10)
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion), value: activePersonId)
        .sheet(item: $renamingPerson) { person in
            PersonRenameSheetView(
                person: person,
                renameText: $renameText,
                onCancel: { renamingPerson = nil },
                onCommit: { commitRename(person: person) }
            )
        }
    }

    private var peopleOverview: some View {
        let displayedPeople = filteredPeople
        return ZStack(alignment: .top) {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            if store.people.isEmpty {
                POTagsEmptyStateView(
                    symbol: store.isFaceDetectionRunning ? "faceid" : "person.2",
                    title: store.isFaceDetectionRunning ? "正在本地检测真实人脸" : "暂未检测到重复出现的人物",
                    subtitle: store.isFaceDetectionRunning
                        ? "Apple Vision 正在本机逐张扫描照片中的清晰人脸并进行特征聚类，请稍候片刻。"
                        : "系统仅对照片中真实检测到的清晰人脸建立人物相簿，不会误将风景或物品归类为人物。",
                    primaryActionTitle: "查看后台活动",
                    primaryAction: { store.selectDestination(.backgroundTasks) },
                    secondaryActionTitle: "返回全部照片",
                    secondaryAction: { store.selectDestination(.allPhotos) }
                )
            } else if displayedPeople.isEmpty {
                POTagsEmptyStateView(
                    symbol: "magnifyingglass",
                    title: "未找到匹配人物",
                    subtitle: "没有与「\(filterText)」相符的人物名称。",
                    primaryActionTitle: "清除搜索",
                    primaryAction: { filterText = "" }
                )
            } else {
                ZStack {
                    ScrollView {
                        LazyVGrid(columns: columns, spacing: 28) {
                            ForEach(displayedPeople) { person in
                                let coverPath = store.allFilePathMap[person.coverAssetId]
                                PersonCardView(
                                    person: person,
                                    coverFilePath: coverPath,
                                    isCoverOnline: coverPath != nil,
                                    isBeingDragged: draggingPersonId == person.personId,
                                    isMergeTarget: mergeTargetId == person.personId,
                                    onOpen: { store.selectDestination(.person(person.personId)) },
                                    onToggleFavorite: { Task { await store.togglePersonFavorite(personId: person.personId) } },
                                    onRename: {
                                        renameSubmitted = false
                                        renameText = person.name
                                        renamingPerson = person
                                    },
                                    onHide: { Task { await store.hidePerson(personId: person.personId) } },
                                    allPeople: store.people,
                                    onMergeInto: { targetId in
                                        Task { await store.mergePerson(sourceId: person.personId, into: targetId) }
                                    }
                                )
                                .equatable()
                                .onGeometryChange(for: CGRect.self) { geo in
                                    geo.frame(in: .named("peopleGridSpace"))
                                } action: { rect in
                                    if rect.width > 40 { frameBox.frames[person.personId] = rect }
                                }
                                .highPriorityGesture(personDragGesture(for: person))
                            }
                        }
                        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: displayedPeople.map(\.personId))
                        .padding(.horizontal, 24)
                        .padding(.top, 84)
                        .padding(.bottom, 76)
                    }
                    .nativeSoftTopEdgeBlur()
                    .forceOverlayScrollbars()

                    // 120Hz 隔离浮空跟随实体人物（零原位残影，不触发网格树重算）
                    if let dragId = draggingPersonId,
                       let dragged = store.people.first(where: { $0.personId == dragId }) {
                        PeopleFloatingDragLayer(
                            person: dragged,
                            coverFilePath: store.allFilePathMap[dragged.coverAssetId],
                            overlayState: dragOverlay
                        )
                        .zIndex(80)
                    }

                    // 拖拽期间挂载 AppKit 跨窗口松手/失焦安全网，防止鼠标出界后卡死在半空
                    if draggingPersonId != nil {
                        PeopleDragReleaseGuard(isDragging: true) { cancelMerge in
                            handleForceRelease(cancelMerge: cancelMerge)
                        }
                        .frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                    }
                }
                .coordinateSpace(name: "peopleGridSpace")
            }

            PeopleHeaderBarView(store: store, sortOrder: $sortOrder, leadingSafeInset: leadingSafeInset)

            if !store.people.isEmpty {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        PeopleSearchOrbView(filterText: $filterText, isExpanded: $isSearchExpanded, isFocused: $isFilterFocused)
                            .padding(.trailing, 20)
                            .padding(.bottom, 18)
                    }
                }
            }
        }
        .onChange(of: store.searchFocusTrigger) { _, _ in
            guard activePersonId == nil else { return }
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                isSearchExpanded = true
                isFilterFocused = true
            }
        }
        .onChange(of: activePersonId) { _, newValue in
            if newValue != nil { forceResetDragState() }
        }
        .onDisappear {
            forceResetDragState()
        }
    }

    // MARK: - Apple SpringBoard Dual-Intent Drag Gesture (Reorder vs. Center Liquid Merge)

    private func personDragGesture(for person: PersonCluster) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named("peopleGridSpace"))
            .onChanged { value in
                if dragOverlay.isAbsorbing { return }
                if draggingPersonId != nil && dragOverlay.isSettlingBack {
                    forceResetDragState()
                }
                if draggingPersonId == nil {
                    frameBox.invalidateSession()
                    if sortOrder != .custom {
                        customOrderIds = filteredPeople.map(\.personId)
                        sortOrder = .custom
                    }
                    if let rect = frameBox.frames[person.personId] {
                        dragOverlay.diameter = max(120, rect.width - 16)
                    }
                    dragOverlay.reset()
                    dragOverlay.position = value.location
                    draggingPersonId = person.personId
                    mergeTargetId = nil
                    frameBox.resetTracking()
                    frameBox.previousDragPoint = value.location
                }
                guard draggingPersonId == person.personId else { return }
                handleDragMoved(sourceId: person.personId, at: value.location)
            }
            .onEnded { _ in
                guard draggingPersonId == person.personId else { return }
                finishDrag(sourceId: person.personId)
            }
    }

    private func handleDragMoved(sourceId: String, at point: CGPoint) {
        let prev = frameBox.previousDragPoint ?? point
        let moveDX = point.x - prev.x
        let moveDY = point.y - prev.y
        frameBox.previousDragPoint = point

        let validIds = Set(filteredPeople.map(\.personId))
        guard let target = frameBox.nearestHitTarget(excluding: sourceId, validIds: validIds, at: point) else {
            frameBox.pendingReorderTargetId = nil
            clearMergeTargetIfNeeded()
            dragOverlay.position = point
            return
        }

        // 1. 合并绝对优先区 + 滞回锁定：进入头像本体 (96% 半径) 立即锁定合并，目标纹丝不动
        let mergeRadius = target.radius * (mergeTargetId == target.id ? 1.08 : 0.96)
        if target.dist <= mergeRadius {
            frameBox.pendingReorderTargetId = nil
            dragOverlay.position = CGPoint(
                x: point.x * 0.62 + target.center.x * 0.38,
                y: point.y * 0.62 + target.center.y * 0.38
            )
            if mergeTargetId != target.id {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    mergeTargetId = target.id
                    dragOverlay.isMergeArmed = true
                }
            }
            return
        }

        clearMergeTargetIfNeeded()
        dragOverlay.position = point

        // 2. 靠近防逃逸保护：指针朝目标头像中心推进时不提前换位
        let approachingCenter = (moveDX * (target.center.x - point.x) + moveDY * (target.center.y - point.y)) > 1.5
        if (approachingCenter && target.dist <= target.radius * 1.28) || target.dist <= target.radius * 1.04 {
            frameBox.pendingReorderTargetId = nil
            return
        }

        // 3. 间隙停驻排序：在外缘/间隙带稳定停留 180ms 后触发弹簧让位排序
        if frameBox.shouldTriggerReorderSwap(for: target.id),
           let srcIdx = customOrderIds.firstIndex(of: sourceId),
           let dstIdx = customOrderIds.firstIndex(of: target.id),
           srcIdx != dstIdx {
            withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                let moved = customOrderIds.remove(at: srcIdx)
                customOrderIds.insert(moved, at: dstIdx)
            }
        }
    }

    private func clearMergeTargetIfNeeded() {
        guard mergeTargetId != nil else { return }
        withAnimation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion)) {
            mergeTargetId = nil
            dragOverlay.isMergeArmed = false
        }
    }

    private func handleForceRelease(cancelMerge: Bool) {
        guard let sourceId = draggingPersonId else {
            if mergeTargetId != nil || dragOverlay.isAbsorbing || dragOverlay.isSettlingBack {
                forceResetDragState()
            }
            return
        }
        guard !dragOverlay.isAbsorbing, !dragOverlay.isSettlingBack else { return }

        frameBox.resetTracking()
        if cancelMerge {
            mergeTargetId = nil
            dragOverlay.isMergeArmed = false
        }
        guard filteredPeople.contains(where: { $0.personId == sourceId }) else {
            forceResetDragState()
            return
        }
        finishDrag(sourceId: sourceId)
    }

    private func forceResetDragState() {
        frameBox.invalidateSession()
        frameBox.resetTracking()
        draggingPersonId = nil
        mergeTargetId = nil
        dragOverlay.reset()
    }

    private func finishDrag(sourceId: String) {
        guard draggingPersonId == sourceId, !dragOverlay.isAbsorbing, !dragOverlay.isSettlingBack else { return }
        frameBox.resetTracking()
        let sessionId = frameBox.activeSessionId
        let validIds = Set(filteredPeople.map(\.personId))

        if let targetId = mergeTargetId,
           validIds.contains(targetId),
           let targetGeo = frameBox.avatarGeometry(for: targetId),
           hypot(dragOverlay.position.x - targetGeo.center.x, dragOverlay.position.y - targetGeo.center.y) <= targetGeo.radius * 1.12 {
            withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                dragOverlay.position = targetGeo.center
                dragOverlay.isAbsorbing = true
            }
            frameBox.settleTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(190))
                await store.mergePerson(sourceId: sourceId, into: targetId)
                frameBox.frames.removeValue(forKey: sourceId)
                customOrderIds.removeAll { $0 == sourceId }
                guard frameBox.activeSessionId == sessionId else { return }
                draggingPersonId = nil
                mergeTargetId = nil
                dragOverlay.reset()
                frameBox.settleTask = nil
            }
            return
        }

        // 排序归位：同步平滑回到槽位中心与 1.0 原尺寸，落地瞬间无缝交棒、零二次缩小！
        mergeTargetId = nil
        dragOverlay.isMergeArmed = false
        guard let slotGeo = frameBox.avatarGeometry(for: sourceId) else {
            forceResetDragState()
            return
        }
        withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
            dragOverlay.position = slotGeo.center
            dragOverlay.isSettlingBack = true
        }
        frameBox.settleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(200))
            guard frameBox.activeSessionId == sessionId else { return }
            draggingPersonId = nil
            dragOverlay.reset()
            frameBox.settleTask = nil
        }
    }

    private func commitRename(person: PersonCluster) {
        guard !renameSubmitted else { return }
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != person.name else { return }
        renameSubmitted = true
        renamingPerson = nil
        Task { await store.renamePerson(personId: person.personId, newName: trimmed) }
    }
}
