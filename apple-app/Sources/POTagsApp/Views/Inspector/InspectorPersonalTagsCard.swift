import SwiftUI
import POTagsCore

/// 检视器「标签与个人记忆」交互卡：
/// - 展示 SigLIP2 零样本中文自动标签与个人概念原型标签，支持一键 `×` 否决纠错（即时更新个人原型）；
/// - 支持手贴自定义标签（回车添加）、点击标签全库秒搜、展示个人原型召回的视觉相似推荐照与可检索备注。
struct InspectorPersonalTagsCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let asset: AssetSummary
    let autoTags: [AutoTagItem]
    let userTags: UserTagsPresentation

    @ViewState private var draftTag: String = ""
    @ViewState private var draftNote: String = ""
    @ViewState private var syncedAssetId: String = ""
    @FocusState private var isTagFieldFocused: Bool
    @FocusState private var isNoteFieldFocused: Bool

    private var suggestedMatches: [SuggestedConceptMatch] {
        store.daemonBridge.suggestedMatchesByAssetId[asset.assetId] ?? []
    }

    private var noteIsDirty: Bool {
        draftNote.trimmingCharacters(in: .whitespacesAndNewlines) != userTags.note
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "tag")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
                Text("标签与备注")
                    .font(POTagsTheme.fontCaptionSemibold)
                    .foregroundStyle(.secondary)
                Spacer()
                if !autoTags.isEmpty || !userTags.tags.isEmpty {
                    Text("\(userTags.tags.count + autoTags.count)")
                        .font(POTagsTheme.fontMicro)
                        .monospacedDigit()
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.leading, 2)

            VStack(alignment: .leading, spacing: 12) {
                if !autoTags.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("智能标签 · 点 × 可纠错")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(.secondary)

                        FlowLayout(spacing: 6) {
                            ForEach(autoTags) { item in
                                autoTagPill(item)
                            }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    if !userTags.tags.isEmpty {
                        FlowLayout(spacing: 6) {
                            ForEach(userTags.tags, id: \.self) { tag in
                                userTagPill(tag)
                            }
                        }
                    }

                    HStack(spacing: 6) {
                        TextField("添加自定义标签（如 我的公路车）", text: $draftTag)
                            .textFieldStyle(.plain)
                            .font(POTagsTheme.fontFootnote)
                            .focused($isTagFieldFocused)
                            .onSubmit(commitDraftTag)

                        if !draftTag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Button(action: commitDraftTag) {
                                Image(systemName: "plus")
                                    .font(POTagsTheme.iconMicro)
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 22))
                            .help("添加标签")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isTagFieldFocused ? Color.accentColor.opacity(0.65) : Color.clear,
                                        lineWidth: 1
                                    )
                            )
                    )
                }

                if !suggestedMatches.isEmpty {
                    suggestedMatchesSection
                }

                Divider().opacity(0.32)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("照片备注")
                            .font(POTagsTheme.fontMicro)
                            .foregroundStyle(.secondary)
                        Spacer()
                        if noteIsDirty {
                            Button("保存") {
                                commitDraftNote()
                            }
                            .buttonStyle(InlineTextButtonStyle(prominent: true))
                        }
                    }

                    TextField("写一句备注，之后可直接搜索...", text: $draftNote, axis: .vertical)
                        .textFieldStyle(.plain)
                        .font(POTagsTheme.fontFootnote)
                        .lineLimit(1...4)
                        .focused($isNoteFieldFocused)
                        .onSubmit(commitDraftNote)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.05))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(
                                            isNoteFieldFocused ? Color.accentColor.opacity(0.65) : Color.clear,
                                            lineWidth: 1
                                        )
                                )
                        )
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.06))
            )
            .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: userTags.tags)
            .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: autoTags)
            .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: suggestedMatches)
        }
        .onAppear { syncDraftsIfNeeded(force: true) }
        .onChange(of: asset.assetId) { _, _ in syncDraftsIfNeeded(force: true) }
        .onChange(of: userTags.note) { _, newNote in
            if !isNoteFieldFocused && draftNote != newNote {
                draftNote = newNote
            }
        }
    }

    private func autoTagPill(_ item: AutoTagItem) -> some View {
        HStack(spacing: 4) {
            Button {
                store.searchByTag(item.tag)
            } label: {
                HStack(spacing: 4) {
                    if item.isPersonalPrototype {
                        Image(systemName: "sparkle")
                            .font(POTagsTheme.iconMicro)
                            .foregroundStyle(Color.accentColor)
                    }
                    Text(item.tag)
                        .font(POTagsTheme.fontFootnoteMedium)
                }
                .foregroundStyle(.primary)
            }
            .buttonStyle(InlineTextButtonStyle())
            .help("搜索「\(item.tag)」")

            Button {
                Task { await store.rejectTag(item.tag, for: asset) }
            } label: {
                Image(systemName: "xmark")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(GhostIconButtonStyle(size: 18))
            .help("不是「\(item.tag)」（纠错并更新个人模型）")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07))
        )
    }

    private func userTagPill(_ tag: String) -> some View {
        HStack(spacing: 4) {
            Button {
                store.searchByTag(tag)
            } label: {
                Text(tag)
                    .font(POTagsTheme.fontFootnoteMedium)
                    .foregroundStyle(.primary)
            }
            .buttonStyle(InlineTextButtonStyle())
            .help("搜索「\(tag)」")

            Button {
                Task { await store.removeUserTag(tag, for: asset) }
            } label: {
                Image(systemName: "xmark")
                    .font(POTagsTheme.iconMicro)
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(GhostIconButtonStyle(size: 18))
            .help("移除标签「\(tag)」")
        }
        .padding(.leading, 10)
        .padding(.trailing, 5)
        .padding(.vertical, 4)
        .background(
            Capsule(style: .continuous)
                .fill(Color.accentColor.opacity(colorScheme == .dark ? 0.24 : 0.14))
        )
    }

    private var suggestedMatchesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("发现 \(suggestedMatches.count) 张视觉相似照片")
                .font(POTagsTheme.fontMicro)
                .foregroundStyle(.secondary)

            VStack(spacing: 6) {
                ForEach(suggestedMatches.prefix(4)) { match in
                    HStack(spacing: 8) {
                        if let localId = match.localAssetId,
                           let path = store.allFilePathMap[localId] ?? store.localFilePathMap[localId] {
                            AsyncThumbnailView(
                                filePath: path,
                                mediaKind: .photo,
                                isOnline: true,
                                maxPixelSize: 96
                            )
                            .frame(width: 30, height: 30)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text(match.primaryFilename)
                                .font(POTagsTheme.fontCaption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Text("「\(match.tag)」· 相似度 \(match.similarityPercent)%")
                                .font(POTagsTheme.fontMicro)
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }

                        Spacer(minLength: 4)

                        if let localId = match.localAssetId {
                            Button {
                                store.openLightbox(assetId: localId)
                            } label: {
                                Image(systemName: "arrow.up.right")
                                    .font(POTagsTheme.iconMicro)
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 22))
                            .help("查看该照片")
                        }

                        Button {
                            Task { await store.acceptSuggestedMatch(match, sourceAssetId: asset.assetId) }
                        } label: {
                            Image(systemName: "checkmark")
                                .font(POTagsTheme.iconMicro)
                                .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 22))
                        .help("确认贴上「\(match.tag)」")

                        Button {
                            Task { await store.rejectSuggestedMatch(match, sourceAssetId: asset.assetId) }
                        } label: {
                            Image(systemName: "xmark")
                                .font(POTagsTheme.iconMicro)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(GhostIconButtonStyle(size: 22))
                        .help("不是同类（纠错）")
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.04))
                    )
                }
            }
        }
    }

    private func syncDraftsIfNeeded(force: Bool) {
        if force || syncedAssetId != asset.assetId {
            syncedAssetId = asset.assetId
            draftTag = ""
            draftNote = userTags.note
        }
    }

    private func commitDraftTag() {
        let trimmed = draftTag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draftTag = ""
        Task { await store.addUserTag(trimmed, for: asset) }
    }

    private func commitDraftNote() {
        guard noteIsDirty else { return }
        let noteToSave = draftNote
        isNoteFieldFocused = false
        Task { await store.saveUserNote(noteToSave, for: asset) }
    }
}
