import SwiftUI
import POTagsCore

/// 多图库无损合并与可逆拆库弹窗（内联反馈条 + 拆库二次确认 + 防重复提交 + 选中安全回退）
public struct LibraryMergeSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @ViewState private var sourceDbPath: String = ""
    @ViewState private var isWorking: Bool = false
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false
    @ViewState private var pendingUnmerge: AttachedLibraryInfo?

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("合并与拆分图库")
                    .font(POTagsTheme.fontTitle3)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(24)

            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let feedbackMessage {
                        InlineFeedbackBanner(message: feedbackMessage, isError: feedbackIsError) {
                            self.feedbackMessage = nil
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            if let picked = POTagsFormatters.pickFile(title: "选择图库文件") {
                                sourceDbPath = picked
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "doc")
                                    .font(POTagsTheme.iconRegular)
                                    .foregroundStyle(.secondary)
                                Text(sourceDbPath.isEmpty ? "选择要合并的图库文件" : URL(fileURLWithPath: sourceDbPath).lastPathComponent)
                                    .font(POTagsTheme.fontBody)
                                    .lineLimit(1)
                                Spacer()
                            }
                            .padding(.horizontal, 14)
                            .frame(height: 36)
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 18))

                        Button {
                            Task { await performMerge() }
                        } label: {
                            HStack(spacing: 6) {
                                if isWorking { ProgressView().controlSize(.small) }
                                Text("合并")
                            }
                        }
                        .buttonStyle(PrimaryActionButtonStyle())
                        .disabled(isWorking || sourceDbPath.isEmpty)
                    }

                    VStack(alignment: .leading, spacing: 10) {
                        Text("已合并的图库")
                            .font(POTagsTheme.fontCaptionSemibold)
                            .foregroundStyle(.secondary)

                        if store.attachedLibraries.isEmpty {
                            Text("暂无已合并的外部图库")
                                .font(POTagsTheme.fontBody)
                                .foregroundStyle(.secondary)
                                .padding(16)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .quietSurfaceCard(cornerRadius: 12)
                        } else {
                            ForEach(store.attachedLibraries) { attached in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(attached.name)
                                            .font(POTagsTheme.fontBodyStrong)
                                        Text("\(attached.assetCount) 项 · \(attached.albumCount) 个相簿")
                                            .font(POTagsTheme.fontCaption)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Button("解除合并") {
                                        pendingUnmerge = attached
                                    }
                                    .buttonStyle(DestructiveSecondaryButtonStyle())
                                    .disabled(isWorking)
                                }
                                .padding(14)
                                .quietSurfaceCard(cornerRadius: 12)
                            }
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .frame(width: 520, height: 430)
        .background(POTagsTheme.canvas(for: colorScheme))
        .confirmationDialog(
            "解除合并「\(pendingUnmerge?.name ?? "")」？",
            isPresented: Binding(
                get: { pendingUnmerge != nil },
                set: { if !$0 { pendingUnmerge = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("确认解除合并", role: .destructive) {
                if let target = pendingUnmerge {
                    Task { await performUnmerge(target) }
                }
                pendingUnmerge = nil
            }
            Button("取消", role: .cancel) { pendingUnmerge = nil }
        } message: {
            Text("将按溯源标记无损剥离该库资产与相簿，双方磁盘原图零改动。")
        }
    }

    private func performMerge() async {
        guard !sourceDbPath.isEmpty else { return }
        isWorking = true
        feedbackMessage = nil
        defer { isWorking = false }
        do {
            let res = try await store.activeClient.libraryMerge(
                LibraryMergeParams(targetLibraryId: store.activeLibraryId, sourceLibraryDbPath: sourceDbPath)
            )
            await store.refreshAll()
            sourceDbPath = ""
            feedbackIsError = false
            feedbackMessage = res.dedupedAssets > 0
                ? "已无损合入 \(res.importedAssets) 项资产 · BLAKE3 自动去重 \(res.dedupedAssets) 项"
                : "已无损合入 \(res.importedAssets) 项资产"
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }

    private func performUnmerge(_ attached: AttachedLibraryInfo) async {
        isWorking = true
        feedbackMessage = nil
        defer { isWorking = false }
        do {
            let res = try await store.activeClient.libraryUnmerge(
                LibraryUnmergeParams(targetLibraryId: store.activeLibraryId, attachedLibraryId: attached.libraryId)
            )
            await store.refreshAll()
            if case .album(let currentAlbumId) = store.selection,
               !store.userAlbums.contains(where: { $0.albumId == currentAlbumId })
                && !store.smartAlbums.contains(where: { $0.albumId == currentAlbumId }) {
                store.selectDestination(.allPhotos)
            }
            feedbackIsError = false
            feedbackMessage = "已拆出 \(res.detachedAssets) 项资产与 \(res.detachedAlbums) 个相簿并还原独立库"
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }
}
