import SwiftUI
import POTagsCore

struct ResumableExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    @ViewState private var destination: String?
    @ViewState private var items: [ResumableExport] = []
    @ViewState private var feedback: String?
    @ViewState private var working = false
    @ViewState private var removing: ResumableExport?

    private var selectionCount: Int { store.selectionState.selectedAssetIds.count }
    private var isRunning: Bool { items.contains(where: \.running) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("跨盘续导").font(POTagsTheme.fontTitle3)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
            }
            if let library = store.libraryToolsID {
                if selectionCount > 0 {
                    newExport(in: library)
                }
                if let feedback {
                    InlineFeedbackBanner(message: feedback, isError: true) { self.feedback = nil }
                }
                HStack {
                    Text("导出任务").font(POTagsTheme.fontBodyStrong)
                    Spacer()
                    Button("刷新") { Task { await reload(library) } }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(working)
                }
                if items.isEmpty {
                    ContentUnavailableView(
                        "暂无任务", systemImage: "externaldrive",
                        description: Text("在图库中选择照片，即可分批导出原片")
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(items) { item in
                                row(item, in: library)
                            }
                        }
                    }
                }
            } else {
                ContentUnavailableView("图库尚未连接", systemImage: "externaldrive.badge.exclamationmark")
            }
        }
        .padding(24)
        .frame(width: 540, height: 460)
        .background(POTagsTheme.canvas(for: colorScheme))
        .task(id: store.libraryToolsID) {
            items = []
            destination = nil
            removing = nil
            feedback = nil
            if let library = store.libraryToolsID { await reload(library) }
        }
        .task(id: isRunning) {
            guard isRunning, let library = store.libraryToolsID else { return }
            while !Task.isCancelled && isRunning && library == store.libraryToolsID {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if !working { await reload(library) }
                if feedback != nil { return }
            }
        }
        .confirmationDialog(
            "移除导出任务？",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { item in
            Button("移除任务", role: .destructive) {
                guard let library = store.libraryToolsID else { return }
                Task { await perform(in: library) { try await store.dismissExport(item, in: library) } }
            }
        } message: { _ in Text("已导出的文件会保留，尚未完成的部分不会继续导出。") }
    }

    private func newExport(in library: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("所选 \(selectionCount) 项 · 仅原片").font(POTagsTheme.fontBodyStrong)
            Text("每组原片独立存放。缺少文件的整组会保留，接入原盘后点“继续”。")
                .font(POTagsTheme.fontBody)
            HStack {
                Button {
                    destination = POTagsFormatters.pickDirectory(title: "选择导出文件夹", initialPath: destination) ?? destination
                } label: {
                    Label(destination ?? "选择文件夹…", systemImage: "folder")
                        .lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .help(destination ?? "选择导出文件夹")
                Spacer()
                Button("导出可用原片") {
                    guard let destination else { return }
                    Task {
                        await perform(in: library) {
                            try await store.exportSelectedOriginals(to: destination, in: library)
                            self.destination = nil
                        }
                    }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(destination == nil || working || isRunning)
            }
        }
        .padding(14)
        .quietSurfaceCard(cornerRadius: 12)
    }

    private func row(_ item: ResumableExport, in library: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label(item.targetPath, systemImage: item.isComplete ? "checkmark.circle" : "folder")
                    .lineLimit(1).truncationMode(.middle)
                    .help(item.targetPath)
                Spacer()
                Text("\(item.done) / \(item.total)").monospacedDigit()
            }
            ProgressView(value: Double(item.done), total: Double(max(1, item.total)))
            HStack {
                Text(status(item)).font(POTagsTheme.fontSubheadline)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                if !item.running {
                    Button("移除") { removing = item }
                        .buttonStyle(QuietSecondaryButtonStyle())
                        .disabled(working)
                    if !item.isComplete {
                        Button("继续") {
                            Task { await perform(in: library) { try await store.resumeExport(item, in: library) } }
                        }
                        .buttonStyle(PrimaryActionButtonStyle())
                        .disabled(working || isRunning)
                    }
                }
            }
        }
        .padding(14)
        .quietSurfaceCard(cornerRadius: 12)
    }

    private func status(_ item: ResumableExport) -> String {
        if item.running { return "正在校验并导出…" }
        if item.isComplete { return "导出完成" }
        var labels: [String] = []
        if item.offline > 0 { labels.append("\(item.offline) 组等待原盘") }
        if item.changed > 0 { labels.append("\(item.changed) 组原片已变化或不可用") }
        if item.conflict > 0 { labels.append("\(item.conflict) 组目标冲突，未覆盖") }
        if item.failed > 0 { labels.append("\(item.failed) 组读写失败") }
        return labels.isEmpty ? "导出中断，可继续" : labels.joined(separator: " · ")
    }

    private func reload(_ library: String) async {
        do {
            let result = try await store.resumableExports(in: library)
            guard library == store.libraryToolsID, !Task.isCancelled else { return }
            items = result
            feedback = nil
        } catch {
            if library == store.libraryToolsID && !Task.isCancelled { feedback = error.localizedDescription }
        }
    }

    private func perform(in library: String, action: () async throws -> Void) async {
        guard !working else { return }
        working = true
        defer { working = false }
        do {
            try await action()
            await reload(library)
        } catch {
            if library == store.libraryToolsID { feedback = error.localizedDescription }
        }
    }
}
