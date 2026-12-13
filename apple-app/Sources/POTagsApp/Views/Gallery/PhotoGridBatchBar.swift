import SwiftUI
import POTagsCore

/// 多选态底部居中悬浮液态玻璃批量操作条：
/// - 独立观察 `SelectionState`，选中计数变更零牵连 `PhotoGridView`；
/// - 支持一键批量贴个人标签（多样本训练 SigLIP2 个人概念原型）、批量收藏、加入相簿与导出。
struct PhotoGridBatchActionBar: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let selectionState: SelectionState

    @ViewState private var showBatchTagPopover: Bool = false
    @ViewState private var showAlbumPopover: Bool = false
    @ViewState private var draftTag: String = ""
    @FocusState private var isTagFocused: Bool

    var body: some View {
        let count = selectionState.selectionCount
        let isVisible = selectionState.isMultiSelectMode && count > 0

        Group {
            if isVisible {
                HStack(spacing: 6) {
                    HStack(spacing: 0) {
                        Text("已选 ")
                        Text("\(count)")
                            .numericRollTransition()
                            .animation(POTagsTheme.springSelect, value: count)
                        Text(" 项")
                    }
                    .font(POTagsTheme.fontFootnoteMedium)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .padding(.leading, 12)
                    .padding(.trailing, 4)

                    Divider().frame(height: 16).opacity(0.35)

                    Button {
                        showBatchTagPopover.toggle()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "tag")
                                .font(POTagsTheme.iconSmall)
                            Text("贴标签")
                                .font(POTagsTheme.fontFootnoteMedium)
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 32)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: showBatchTagPopover))
                    .help("为所选照片批量添加标签")
                    .popover(isPresented: $showBatchTagPopover, arrowEdge: .top) {
                        batchTagPopover(count: count)
                    }

                    Menu {
                        ForEach((1...5).reversed(), id: \.self) { stars in
                            Button("\(stars) 星") { rateSelection(stars) }
                        }
                        Divider()
                        Button("清除评分") { rateSelection(0) }
                    } label: {
                        Image(systemName: "star")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 22, height: 22)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("批量评分")
                    .help(store.libraryToolsID == nil ? "连接本地引擎后可批量评分" : "批量评分")
                    .disabled(store.libraryToolsID == nil || store.selection == .vault)

                    Button {
                        let targets = Array(selectionState.selectedAssetIds)
                        Task { await store.batchFavoriteAssets(targets) }
                    } label: {
                        Image(systemName: "heart")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .help("批量收藏")

                    Button {
                        showAlbumPopover.toggle()
                    } label: {
                        Image(systemName: "rectangle.stack.badge.plus")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(ToolbarIconButtonStyle(isActive: showAlbumPopover))
                    .help("添加到相簿")
                    .popover(isPresented: $showAlbumPopover, arrowEdge: .top) {
                        batchAlbumPopover
                    }

                    if count == 2 && store.libraryToolsID != nil {
                        Button {
                            store.presentedLibraryTool = .alignment
                        } label: {
                            Image(systemName: "clock.arrow.2.circlepath")
                                .font(POTagsTheme.iconRegular)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(ToolbarIconButtonStyle())
                        .accessibilityLabel("多机对时")
                        .help("用同一瞬间的两张照片校准拍摄时间")
                    }

                    Button {
                        let targets = Array(selectionState.selectedAssetIds)
                        Task { await store.requestMoveAssetsToVault(targets) }
                    } label: {
                        Image(systemName: "lock.fill")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .help("移入私密保险箱")

                    if case .person(let personId) = store.selection {
                        Button {
                            let targets = Array(selectionState.selectedAssetIds)
                            Task { await store.batchRemoveAssetsFromPerson(targets, personId: personId) }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "person.crop.circle.badge.minus")
                                    .font(POTagsTheme.iconSmall)
                                Text("移出此人物")
                                    .font(POTagsTheme.fontFootnoteMedium)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 32)
                        }
                        .buttonStyle(ToolbarIconButtonStyle())
                        .help("将误合并的照片移出此人物并同步更新模型特征")
                    }

                    if store.selection == .album("smart-privacy-review") {
                        Button {
                            let targets = Array(selectionState.selectedAssetIds)
                            Task { await store.markAssetsPrivacySafe(targets) }
                        } label: {
                            Image(systemName: "checkmark.shield")
                                .font(POTagsTheme.iconRegular)
                                .frame(width: 22, height: 22)
                        }
                        .buttonStyle(ToolbarIconButtonStyle())
                        .help("标记为安全并移出待检建议")
                    }

                    Button {
                        store.exportInitialTab = 0
                        store.showExportSheet = true
                    } label: {
                        Image(systemName: "square.and.arrow.up")
                            .font(POTagsTheme.iconRegular)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .help("导出所选 (⌘E)")

                    Divider().frame(height: 16).opacity(0.35)

                    Button {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                            selectionState.exitMultiSelect()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .font(POTagsTheme.iconSmall)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(ToolbarIconButtonStyle())
                    .help("退出多选 (Esc)")
                }
                .padding(.horizontal, 6)
                .frame(height: 44)
                .nativeLiquidGlassCapsule(interactive: true, clear: false)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(POTagsTheme.motion(isVisible ? POTagsTheme.springEmerge : POTagsTheme.springRecede, reduceMotion: reduceMotion), value: isVisible)
    }

    private var batchAlbumPopover: some View {
        let targets = Array(selectionState.selectedAssetIds)
        return VStack(alignment: .leading, spacing: 4) {
            Text("添加到相簿")
                .font(POTagsTheme.fontCaptionSemibold)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 4)

            ForEach(store.userAlbums) { album in
                Button {
                    showAlbumPopover = false
                    Task { await store.addAssets(targets, toAlbum: album.albumId) }
                } label: {
                    HStack {
                        Image(systemName: album.systemSymbol)
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                        Text(album.title)
                            .font(POTagsTheme.fontBody)
                        Spacer()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, fillWhenIdle: false))
            }

            if !store.userAlbums.isEmpty {
                Divider().opacity(0.4).padding(.vertical, 4)
            }

            Button {
                showAlbumPopover = false
                store.addToAlbumTargetAssetIds = targets
                store.showNewAlbumSheet = true
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus")
                        .font(POTagsTheme.iconSmall)
                    Text("新建相簿...")
                        .font(POTagsTheme.fontBodyMedium)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, fillWhenIdle: false))
        }
        .padding(10)
        .frame(width: 210)
    }

    private func batchTagPopover(count: Int) -> some View {
        let trimmed = draftTag.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 10) {
            Text("为所选 \(count) 项贴标签")
                .font(POTagsTheme.fontSubheadlineSemibold)
                .monospacedDigit()

            if store.libraryToolsID == nil {
                Label("未连接本地引擎，本次不保留撤销记录", systemImage: "exclamationmark.circle")
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
            }

            TextField("例如：我的公路车、毕业旅行", text: $draftTag)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused($isTagFocused)
                .onSubmit(commitBatchTag)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .potagsFieldChrome(isFocused: isTagFocused, cornerRadius: 10)

            HStack {
                Spacer()
                Button("取消") {
                    draftTag = ""
                    showBatchTagPopover = false
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Button("应用") {
                    commitBatchTag()
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(trimmed.isEmpty)
            }
        }
        .padding(14)
        .frame(width: 264)
        .task {
            await Task.yield()
            isTagFocused = true
        }
    }

    private func rateSelection(_ stars: Int) {
        let targets = Array(selectionState.selectedAssetIds)
        Task { await store.editManualBatch(targets, action: .rate(stars)) }
    }

    private func commitBatchTag() {
        let trimmed = draftTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let targets = Array(selectionState.selectedAssetIds)
        draftTag = ""
        showBatchTagPopover = false
        Task { await store.batchAddUserTag(trimmed, to: targets) }
    }
}
