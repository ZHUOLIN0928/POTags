import SwiftUI
import POTagsCore

struct BatchUndoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    @ViewState private var library: String?
    @ViewState private var items: [ManualBatchPreview] = []
    @ViewState private var pending: ManualBatchPreview?
    @ViewState private var loading = true
    @ViewState private var submitting = false
    @ViewState private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("撤销批量整理")
                    .font(POTagsTheme.fontTitle3)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.cancelAction)
                    .disabled(submitting)
            }
            Group {
                if loading {
                    ProgressView("读取整理记录…")
                } else if let failure {
                    VStack(spacing: 12) {
                        Label(failure, systemImage: "exclamationmark.triangle")
                        Button("重新载入") { Task { await load() } }
                            .buttonStyle(QuietSecondaryButtonStyle())
                    }
                } else if items.isEmpty {
                    ContentUnavailableView(
                        "还没有批量整理记录", systemImage: "arrow.uturn.backward",
                        description: Text("在照片网格多选后，贴标签或评分。")
                    )
                } else {
                    List(items) { item in
                        historyRow(item)
                            .padding(.vertical, 6)
                    }
                    .listStyle(.inset)
                    .scrollContentBackground(.hidden)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Text("保留最近 50 次批量标签和评分。之后改过的同一项会跳过。")
                .font(POTagsTheme.fontCaption)
                .foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(width: 540, height: 410)
        .background(POTagsTheme.canvas(for: colorScheme))
        .interactiveDismissDisabled(submitting)
        .task { await load() }
        .confirmationDialog(
            "撤销这次整理？",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible,
            presenting: pending
        ) { item in
            Button("撤销「\(title(for: item))」") {
                guard !submitting, let library else { return }
                submitting = true
                Task {
                    defer { submitting = false }
                    do {
                        try await store.undoManualBatch(item, library: library)
                        dismiss()
                    } catch {
                        failure = error.localizedDescription
                    }
                }
            }
            Button("取消", role: .cancel) {}
        } message: { item in
            Text("\(restoration(for: item))\n将恢复 \(item.eligible) 项，跳过 \(item.total - item.eligible) 项。只改图库记录，不改原片。")
        }
    }

    private func historyRow(_ item: ManualBatchPreview) -> some View {
        HStack(spacing: 12) {
            Image(systemName: item.tag == nil ? "star" : "tag")
                .foregroundStyle(.secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(title(for: item))
                    .font(POTagsTheme.fontBodyMedium)
                    .lineLimit(1)
                Text(dateLabel(item.createdAt) + (item.sample.map { " · \($0)" } ?? ""))
                    .lineLimit(1)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(.secondary)
                Text("可恢复 \(item.eligible) 项 · 跳过 \(item.total - item.eligible) 项")
                    .font(POTagsTheme.fontFootnote)
                    .monospacedDigit()
            }
            Spacer()
            Button("撤销…") { pending = item }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(submitting || item.eligible == 0)
        }
    }

    private func title(for item: ManualBatchPreview) -> String {
        if let tag = item.tag { return "添加标签「\(tag)」" }
        return item.afterValue == 0 ? "清除评分" : "评为 \(item.afterValue) 星"
    }

    private func restoration(for item: ManualBatchPreview) -> String {
        (-1...5).compactMap { value -> String? in
            guard let count = item.restoreCounts[String(value)] else { return nil }
            let label: String
            if item.tag != nil {
                label = value == -1 ? "恢复否决" : "移除标签"
            } else {
                label = value == 0 ? "取消评分" : "恢复为 \(value) 星"
            }
            return "\(label) \(count) 项"
        }.joined(separator: " · ")
    }

    private func dateLabel(_ timestamp: String) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        guard let date = formatter.date(from: timestamp) ?? ISO8601DateFormatter().date(from: timestamp) else {
            return timestamp
        }
        return date.formatted(date: .abbreviated, time: .shortened)
    }

    private func load() async {
        loading = true
        failure = nil
        defer { loading = false }
        guard let id = store.libraryToolsID else {
            failure = "请先连接本地引擎"
            return
        }
        do {
            items = try await store.loadBatchHistory(library: id)
            library = id
        } catch {
            failure = error.localizedDescription
        }
    }
}
