import SwiftUI
import POTagsCore

/// 人物圆形头像卡片：
/// - 实体直拖（拖起时原位清零无残影，浮层 1:1 跟手）；
/// - 靠近目标核心合并区触发液态磁吸扩散环与「松手合并」提示；
/// - 照片计数接入 Apple 原生 `.contentTransition(.numericText())` 模糊上下滚动动效。
struct PersonCardView: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let person: PersonCluster
    let coverFilePath: String?
    let isCoverOnline: Bool
    let isBeingDragged: Bool
    let isMergeTarget: Bool
    let onOpen: () -> Void
    let onToggleFavorite: () -> Void
    let onRename: () -> Void
    let onHide: () -> Void
    let allPeople: [PersonCluster]
    let onMergeInto: (String) -> Void

    @ViewState private var isHovered: Bool = false

    nonisolated static func == (lhs: PersonCardView, rhs: PersonCardView) -> Bool {
        lhs.person == rhs.person
            && lhs.coverFilePath == rhs.coverFilePath
            && lhs.isCoverOnline == rhs.isCoverOnline
            && lhs.isBeingDragged == rhs.isBeingDragged
            && lhs.isMergeTarget == rhs.isMergeTarget
            && lhs.allPeople.count == rhs.allPeople.count
    }

    var body: some View {
        VStack(spacing: 10) {
            ZStack {
                if isMergeTarget {
                    Circle()
                        .fill(Color.accentColor.opacity(0.22))
                        .scaleEffect(1.16)
                        .blur(radius: 12)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }

                PersonAvatarCircle(
                    coverFilePath: coverFilePath,
                    isCoverOnline: isCoverOnline,
                    faceRect: person.coverFaceRect,
                    isHighlighted: isHovered || isMergeTarget,
                    isMergeTarget: isMergeTarget
                )
                .overlay(alignment: .bottom) {
                    if isMergeTarget {
                        Text("松手合并")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .nativeLiquidGlassCapsule(interactive: false, clear: false)
                            .padding(.bottom, 10)
                            .transition(.opacity.combined(with: .scale(scale: 0.90)))
                    }
                }
                .overlay(alignment: .bottomTrailing) {
                    if !isMergeTarget && !isBeingDragged && (person.isFavorite || isHovered) {
                        Button(action: onToggleFavorite) {
                            Image(systemName: person.isFavorite ? "heart.fill" : "heart")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(person.isFavorite ? Color.red : Color.white)
                                .symbolEffect(.bounce, value: person.isFavorite)
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                        .padding(6)
                        .help(person.isFavorite ? "取消收藏人物" : "收藏人物")
                        .transition(.opacity.combined(with: .scale(scale: 0.85)))
                    }
                }
                .scaleEffect(isMergeTarget ? 1.09 : 1.0)
                .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: isMergeTarget)
            }
            .contentShape(Circle())
            .onTapGesture(perform: onOpen)

            VStack(spacing: 3) {
                HStack(spacing: 4) {
                    Button(action: onOpen) {
                        Text(person.name)
                            .font(POTagsTheme.fontBodyStrong)
                            .lineLimit(1)
                    }
                    .buttonStyle(InlineTextButtonStyle(prominent: true))

                    if isHovered && !isBeingDragged {
                        Button(action: onRename) {
                            Image(systemName: "pencil")
                                .font(POTagsTheme.iconMicro)
                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 22))
                        .help("重命名人物")
                    }
                }

                HStack(spacing: 0) {
                    Text("\(person.photoCount)")
                        .numericRollTransition()
                        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: person.photoCount)
                    Text(" 张照片")
                }
                .font(POTagsTheme.fontFootnote)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .opacity(isBeingDragged ? 0.0 : 1.0)
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("查看照片", action: onOpen)
            Button(person.isFavorite ? "取消收藏人物" : "收藏人物", action: onToggleFavorite)
            Button("重命名...", action: onRename)
            if allPeople.count > 1 {
                Divider()
                Menu("合并到人物") {
                    ForEach(allPeople) { candidate in
                        if candidate.personId != person.personId {
                            Button("\(candidate.name)（\(candidate.photoCount)）") {
                                onMergeInto(candidate.personId)
                            }
                        }
                    }
                }
            }
            Divider()
            Button("隐藏该人物", role: .destructive, action: onHide)
        }
    }
}

/// 人物圆形头像独立渲染单元（供网格卡片与 120Hz 浮空拖拽实体共用）
struct PersonAvatarCircle: View {
    @Environment(\.colorScheme) private var colorScheme
    let coverFilePath: String?
    let isCoverOnline: Bool
    let faceRect: FaceNormalizedRect?
    let isHighlighted: Bool
    let isMergeTarget: Bool

    private static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "webm", "mts", "m2ts", "3gp"]

    private var resolvedMediaKind: MediaKind {
        guard let coverFilePath else { return .photo }
        let ext = URL(fileURLWithPath: coverFilePath).pathExtension.lowercased()
        return Self.videoExtensions.contains(ext) ? .video : .photo
    }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let coverFilePath {
                    AsyncThumbnailView(
                        filePath: coverFilePath,
                        mediaKind: resolvedMediaKind,
                        isOnline: isCoverOnline,
                        maxPixelSize: 360,
                        faceRect: faceRect
                    )
                } else {
                    ZStack {
                        POTagsTheme.surface(for: colorScheme)
                        Image(systemName: "person.fill")
                            .font(POTagsTheme.iconEmpty)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }
                }
            }
            .clipShape(Circle())
            .overlay {
                Circle()
                    .strokeBorder(
                        isMergeTarget
                            ? Color.accentColor
                            : (isHighlighted ? POTagsTheme.primaryText(for: colorScheme).opacity(0.24) : Color.clear),
                        lineWidth: isMergeTarget ? 3 : 2
                    )
            }
    }
}

/// 拖拽过程中 1:1 跟随鼠标的实体人物浮层（远离目标时微放大悬浮，吸附合并时向目标缩小吸入）
struct FloatingDraggedPersonOverlay: View {
    let person: PersonCluster
    let coverFilePath: String?
    let isCoverOnline: Bool
    let diameter: CGFloat
    let position: CGPoint
    let isMergeArmed: Bool
    let isAbsorbing: Bool
    let isSettlingBack: Bool

    var body: some View {
        let scale: CGFloat = isAbsorbing ? 0.18 : (isSettlingBack ? 1.0 : (isMergeArmed ? 0.84 : 1.06))
        PersonAvatarCircle(
            coverFilePath: coverFilePath,
            isCoverOnline: isCoverOnline,
            faceRect: person.coverFaceRect,
            isHighlighted: !isSettlingBack,
            isMergeTarget: isMergeArmed
        )
        .frame(width: diameter, height: diameter)
        .shadow(
            color: Color.black.opacity(isSettlingBack ? 0.0 : 0.30),
            radius: isSettlingBack ? 0 : (isMergeArmed ? 10 : 18),
            y: isSettlingBack ? 0 : (isMergeArmed ? 4 : 10)
        )
        .scaleEffect(scale)
        .opacity(isAbsorbing ? 0.0 : 1.0)
        .position(position)
        .allowsHitTesting(false)
    }
}

/// 人物页顶栏（标题、滚翻计数、恢复隐藏、排序菜单）
struct PeopleHeaderBarView: View {
    @Bindable var store: AppStore
    @Binding var sortOrder: PeopleSortOrder
    let leadingSafeInset: CGFloat

    var body: some View {
        ZStack(alignment: .top) {
            ProgressiveTopEdgeBlur(height: 90)
            TopBarWindowDragGuard().frame(height: 68)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("人物")
                        .font(POTagsTheme.fontTitle2)
                        .tracking(-0.4)
                    HStack(spacing: 0) {
                        if store.isFaceDetectionRunning {
                            Text("正在检测人脸 · 已发现 ")
                        }
                        Text("\(store.people.count)")
                            .numericRollTransition()
                            .animation(POTagsTheme.springSelect, value: store.people.count)
                        Text(" 位人物")
                    }
                    .font(POTagsTheme.fontFootnote)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
                Spacer()

                if store.hiddenPeopleCount > 0 {
                    Button("恢复隐藏 (\(store.hiddenPeopleCount))") {
                        Task { await store.unhideAllPeople() }
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                }

                if !store.people.isEmpty {
                    Menu {
                        ForEach(PeopleSortOrder.allCases) { order in
                            Button { sortOrder = order } label: {
                                if sortOrder == order {
                                    Label(order.rawValue, systemImage: "checkmark")
                                } else {
                                    Text(order.rawValue)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "arrow.up.arrow.down").font(POTagsTheme.iconSmall)
                            Text(sortOrder.rawValue).font(POTagsTheme.fontBodyMedium)
                        }
                        .padding(.horizontal, 14)
                        .frame(height: 40)
                        .nativeLiquidGlassCapsule(interactive: true, clear: false)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }
            .padding(.leading, 22 + leadingSafeInset)
            .padding(.trailing, 22)
            .padding(.top, 14)
        }
    }
}

/// 人物页右下角悬浮搜索球（单 × 按钮 + 动态扩宽）
struct PeopleSearchOrbView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var filterText: String
    @Binding var isExpanded: Bool
    var isFocused: FocusState<Bool>.Binding

    var body: some View {
        let expanded = isExpanded || !filterText.isEmpty
        HStack(spacing: 4) {
            if expanded {
                ZStack(alignment: .leading) {
                    Text(filterText.isEmpty ? "查找人物" : filterText + "  ")
                        .font(POTagsTheme.fontBody)
                        .lineLimit(1)
                        .opacity(0)
                        .allowsHitTesting(false)
                    TextField("查找人物", text: $filterText)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontBody)
                        .foregroundStyle(.primary)
                        .focused(isFocused)
                        .onExitCommand {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                                isExpanded = false
                                filterText = ""
                            }
                        }
                }
                .frame(minWidth: 140, maxWidth: 260, alignment: .leading)
                .padding(.leading, 16)
            }
            Button {
                withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                    if expanded {
                        isExpanded = false
                        filterText = ""
                    } else {
                        isExpanded = true
                        isFocused.wrappedValue = true
                    }
                }
            } label: {
                Image(systemName: expanded ? "xmark" : "magnifyingglass")
                    .font(POTagsTheme.iconMedium)
            }
            .buttonStyle(ToolbarIconButtonStyle())
            .frame(width: 44, height: 44)
            .help("查找人物 (⌘F)")
        }
        .frame(height: 44)
        .fixedSize(horizontal: true, vertical: false)
        .nativeLiquidGlassCapsule(interactive: true, clear: false)
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: filterText)
    }
}

/// 人物重命名 Sheet
struct PersonRenameSheetView: View {
    let person: PersonCluster
    @Binding var renameText: String
    let onCancel: () -> Void
    let onCommit: () -> Void
    @FocusState private var isFocused: Bool

    var body: some View {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        let canSave = !trimmed.isEmpty && trimmed != person.name
        VStack(alignment: .leading, spacing: 18) {
            Text("重命名人物").font(POTagsTheme.fontTitle3)
            TextField("人物姓名", text: $renameText)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused($isFocused)
                .padding(12)
                .potagsFieldChrome(isFocused: isFocused, cornerRadius: 12)
            HStack(spacing: 10) {
                Spacer()
                Button("取消", action: onCancel)
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
                Button("保存", action: onCommit)
                    .buttonStyle(PrimaryActionButtonStyle())
                    .keyboardShortcut(.return, modifiers: [])
                    .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(width: 380)
        .task {
            await Task.yield()
            isFocused = true
        }
    }
}
