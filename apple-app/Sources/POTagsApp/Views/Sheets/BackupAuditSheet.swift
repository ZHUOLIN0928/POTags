import SwiftUI
import POTagsCore

struct BackupAuditSheet: View {
    @Bindable var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme
    @ViewState private var albumID = ""
    @ViewState private var revision = 0
    @ViewState private var progress = 0
    @ViewState private var report: BackupAuditReport?
    @ViewState private var failure: String?
    @ViewState private var filter: Filter = .all

    private static let scope = "只读核查已收录的原片、实况视频和 RAW。比对已校验的完整 BLAKE3 指纹和当前文件属性，不重新读取全部内容。同一物理盘上的分区和硬链接只算一份。离线或无法识别的盘不计入已核实副本。"

    private enum Filter: String, CaseIterable {
        case all = "全部待处理"
        case single = "仅一块盘"
        case missing = "组件缺失"
        case unknown = "无法核验"

        func includes(_ issue: BackupIssue) -> Bool {
            switch self {
            case .all: true
            case .single: issue == .singleDisk
            case .missing: [.missingPrimary, .missingLiveVideo, .missingRaw, .splitSet].contains(issue)
            case .unknown: [.offline, .unknownDevice, .unverified, .hashConflict].contains(issue)
            }
        }
    }

    private struct Request: Equatable {
        let library: String?
        let album: String
        let revision: Int
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("核查备份").font(POTagsTheme.fontTitle3)
                Spacer()
                Picker("相簿", selection: $albumID) {
                    Text("选择相簿").tag("")
                    ForEach(store.userAlbums) { Text($0.title).tag($0.albumId) }
                    Divider()
                    ForEach(store.smartAlbums) { Text($0.title).tag($0.albumId) }
                }
                .labelsHidden()
                .frame(maxWidth: 250)
            }

            if store.libraryToolsID == nil {
                InlineFeedbackBanner(message: "请先连接资源库，再核查备份", isError: true)
                Spacer()
            } else if albumID.isEmpty {
                ContentUnavailableView("选择要核查的相簿", systemImage: "photo.stack")
            } else if let failure {
                InlineFeedbackBanner(message: failure, isError: true)
                Spacer()
            } else if let report {
                results(report)
            } else {
                ProgressView("已核查 \(progress) 项")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()
            HStack {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("备份核查范围和方法")
                    .accessibilityHint(Self.scope)
                    .help(Self.scope)
                Spacer()
                Button("重新核查") { revision += 1 }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .disabled(albumID.isEmpty || (failure == nil && report == nil))
                Button("关闭") { dismiss() }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 660, height: 510)
        .background(POTagsTheme.canvas(for: scheme))
        .onAppear {
            if case .album(let id) = store.selection { albumID = id }
        }
        .task(id: Request(library: store.libraryToolsID, album: albumID, revision: revision)) {
            report = nil
            failure = nil
            progress = 0
            filter = .all
            guard !albumID.isEmpty, store.libraryToolsID != nil else { return }
            do {
                let result = try await store.auditAlbum(albumID) { progress = $0 }
                try Task.checkCancellation()
                report = result
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func results(_ report: BackupAuditReport) -> some View {
        if report.checked == 0 {
            ContentUnavailableView("这个相簿中暂无可核查的原片", systemImage: "photo")
        } else if report.rows.isEmpty {
            ContentUnavailableView(
                "已核查 \(report.checked) 项，未发现单盘或缺失项",
                systemImage: "externaldrive.badge.checkmark",
                description: Text("结果基于现有文件指纹，不代表备份可恢复。")
            )
        } else {
            Text("已核查 \(report.checked) 项，\(report.rows.count) 项需要留意")
                .font(POTagsTheme.fontFootnoteMedium)
                .foregroundStyle(.secondary)
            Picker("筛选", selection: $filter) {
                ForEach(Filter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            let rows = report.rows.filter { $0.finding.issues.contains(where: filter.includes) }
            if rows.isEmpty {
                ContentUnavailableView("没有符合筛选条件的项目", systemImage: "line.3.horizontal.decrease")
            } else {
                List(rows) { row in
                    if row.finding.copies.isEmpty {
                        summary(row)
                    } else {
                        DisclosureGroup {
                            ForEach(row.finding.copies.indices, id: \.self) { i in
                                let copy = row.finding.copies[i]
                                HStack {
                                    Text("\(copy.location) / \(copy.filename)").lineLimit(1).truncationMode(.middle)
                                    Spacer()
                                    Text("\(copy.role.displayName) · \(copy.state.label)")
                                }
                                .font(POTagsTheme.fontCaption)
                                .foregroundStyle(.secondary)
                            }
                        } label: { summary(row) }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func summary(_ row: BackupAuditReport.Row) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(row.filename).font(POTagsTheme.fontBodyMedium).lineLimit(1).truncationMode(.middle)
            Text(row.finding.issues.map(\.label).joined(separator: " · "))
                .font(POTagsTheme.fontCaption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 3)
    }
}

private extension BackupIssue {
    var label: String {
        switch self {
        case .singleDisk: "仅核实一块物理盘"
        case .missingPrimary: "缺少主文件"
        case .missingLiveVideo: "缺少实况视频"
        case .missingRaw: "缺少 RAW"
        case .offline: "有副本离线"
        case .unverified: "文件待核验"
        case .unknownDevice: "无法确认物理盘"
        case .hashConflict: "文件指纹不一致"
        case .splitSet: "有磁盘未配齐所有组件"
        }
    }
}

private extension BackupFinding.Copy.State {
    var label: String {
        switch self {
        case .indexed: "与索引一致"
        case .missing: "未找到"
        case .offline: "目录离线"
        case .unverified: "待核验"
        case .unknownDevice: "物理盘未知"
        }
    }
}
