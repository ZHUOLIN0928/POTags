import SwiftUI
import AppKit
import POTagsCore

struct LibraryManagerSidebarRow: View {
    let record: KnownLibraryRecord
    let isSelected: Bool
    let isActive: Bool
    let status: LibraryHealthStatus?
    let onSelect: () -> Void
    let onClearIndex: () -> Void
    let onRemove: () -> Void

    private var dotColor: Color {
        switch status {
        case nil: return .secondary
        case .healthy: return .green
        case .volumeOffline: return .orange
        case .directoryMissing, .databaseMissing: return .red
        }
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(record.name)
                            .font(POTagsTheme.fontSubheadlineMedium)
                            .lineLimit(1)
                        if isActive {
                            Text("当前")
                                .font(POTagsTheme.fontMicro)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(status?.isHealthy == false ? (status?.badgeTitle ?? "") : POTagsFormatters.shortPathDisplay(record.dbDir))
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 2)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10, isSelected: isSelected, fillWhenIdle: false))
        .contextMenu {
            Button("一键清空资源库索引", role: .destructive, action: onClearIndex)
            Button("在访达中显示") {
                NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: record.dbDir)
            }
            Divider()
            Button("从列表移除", role: .destructive, action: onRemove)
        }
        .help(record.dbDir)
        .accessibilityValue(status?.badgeTitle ?? "正在检查")
    }
}

struct LibraryManagerDraftSidebarRow: View {
    let draftName: String

    var body: some View {
        let displayName = draftName.trimmingCharacters(in: .whitespacesAndNewlines)
        HStack(spacing: 9) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(displayName.isEmpty ? "新建资源库" : displayName)
                        .font(POTagsTheme.fontSubheadlineMedium)
                        .lineLimit(1)
                    Text("新建")
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(Color.accentColor)
                }
                Text("正在配置")
                    .font(POTagsTheme.fontFootnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 2)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.12))
        )
    }
}
