import SwiftUI
import AppKit
import POTagsCore

/// 守护进程 `<dbDir>/potagsd.log` 日志查看器（失败排错直达，支持刷新、复制与访达定位）
struct LibraryManagerLogView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let dbDir: String
    @ViewState private var logContent: String = ""
    @ViewState private var copiedHint: Bool = false

    var body: some View {
        let logPath = POTagsDaemonPaths.logFilePath(forDbDir: dbDir)
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "doc.text.magnifyingglass")
                    .font(POTagsTheme.iconMedium)
                VStack(alignment: .leading, spacing: 2) {
                    Text("potagsd 运行日志")
                        .font(POTagsTheme.fontTitle3)
                    Text(logPath)
                        .font(POTagsTheme.fontMicro)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
            }

            ScrollView {
                Text(logContent.isEmpty ? "暂无日志输出（potagsd 尚未写入错误或尚未启动）。" : logContent)
                    .font(POTagsTheme.fontMono)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .quietSurfaceCard(cornerRadius: 12)

            HStack(spacing: 10) {
                Button {
                    reloadLog()
                } label: {
                    Label("刷新", systemImage: "arrow.clockwise")
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(logContent, forType: .string)
                    copiedHint = true
                } label: {
                    Label(copiedHint ? "已复制" : "复制日志", systemImage: copiedHint ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(logContent.isEmpty)

                Spacer()

                Button {
                    if FileManager.default.fileExists(atPath: logPath) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: logPath)])
                    } else {
                        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: dbDir)
                    }
                } label: {
                    Label("在访达中显示", systemImage: "folder")
                }
                .buttonStyle(QuietSecondaryButtonStyle())
            }
        }
        .padding(22)
        .frame(width: 660, height: 440)
        .onAppear { reloadLog() }
    }

    private func reloadLog() {
        copiedHint = false
        logContent = LibraryDirectoryInspector.readLogTail(forDbDir: dbDir, maxBytes: 48_000)
    }
}
