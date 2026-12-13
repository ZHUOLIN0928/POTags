import SwiftUI
import POTagsCore

/// 新建自定义相簿弹窗（防回车双提交 + 显示待加入照片数量 + 关闭自动清理目标状态）
public struct NewAlbumSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @ViewState private var albumTitle: String = ""
    @ViewState private var hasSubmitted: Bool = false
    @FocusState private var isTitleFocused: Bool

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        let trimmed = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let pendingCount = store.addToAlbumTargetAssetIds.count

        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("新建相簿")
                    .font(POTagsTheme.fontTitle3)
                if pendingCount > 0 {
                    Text("创建后将自动加入已选的 \(pendingCount) 项照片")
                        .font(POTagsTheme.fontFootnote)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
            }

            TextField("相簿名称", text: $albumTitle)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused($isTitleFocused)
                .padding(12)
                .potagsFieldChrome(isFocused: isTitleFocused, cornerRadius: 12)

            HStack(spacing: 10) {
                Spacer()
                Button("取消") {
                    store.addToAlbumTargetAssetIds = []
                    dismiss()
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .keyboardShortcut(.escape, modifiers: [])

                Button("创建") {
                    commitCreate()
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .keyboardShortcut(.return, modifiers: [])
                .disabled(trimmed.isEmpty || hasSubmitted)
            }
        }
        .padding(24)
        .frame(width: 380)
        .background(POTagsTheme.canvas(for: colorScheme))
        .task {
            await Task.yield()
            isTitleFocused = true
        }
        .onDisappear {
            store.addToAlbumTargetAssetIds = []
        }
    }

    private func commitCreate() {
        guard !hasSubmitted else { return }
        let trimmed = albumTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        hasSubmitted = true
        let initialIds = store.addToAlbumTargetAssetIds
        store.addToAlbumTargetAssetIds = []
        dismiss()
        Task {
            await store.createUserAlbum(title: trimmed, initialAssetIds: initialIds)
        }
    }
}
