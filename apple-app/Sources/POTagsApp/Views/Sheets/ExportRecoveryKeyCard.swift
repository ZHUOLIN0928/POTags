import SwiftUI
import AppKit
import UniformTypeIdentifiers
import POTagsCore

/// 加密归档导出成功后的恢复密钥展示与备份卡片
struct ExportRecoveryKeyCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let recoveryKey: String
    let archivePath: String?
    let onDismiss: () -> Void

    @ViewState private var didCopy: Bool = false
    @ViewState private var saveError: String?

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 16) {
                Image(systemName: "checkmark.shield.fill")
                    .font(POTagsTheme.iconEmpty)
                    .foregroundStyle(Color.accentColor)
                    .padding(.top, 26)

                VStack(spacing: 6) {
                    Text("加密归档已生成")
                        .font(POTagsTheme.fontTitle3)
                    Text("请保存下方恢复密钥，遗忘口令时可用它在本应用或离线解密网页中完整恢复照片。")
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("恢复密钥")
                        .font(POTagsTheme.fontCaptionSemibold)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    Text(recoveryKey)
                        .font(POTagsTheme.fontMono)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(14)
                        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme)))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(POTagsTheme.hairline(for: colorScheme), lineWidth: 1))
                }
                .padding(.top, 4)

                if let archivePath, !archivePath.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.zipper")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        Text(POTagsFormatters.shortPathDisplay(archivePath))
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                    }
                    .help(archivePath)
                }

                HStack(spacing: 10) {
                    Button { copyKey() } label: {
                        Label(didCopy ? "已复制" : "复制恢复密钥", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    Button { saveKeyToFile() } label: {
                        Label("保存为文件…", systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    Spacer()
                }

                if let saveError {
                    InlineFeedbackBanner(message: saveError, isError: true) { self.saveError = nil }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 24)

            POTagsTheme.hairline(for: colorScheme).frame(height: 1)

            HStack {
                Spacer()
                Button("我已妥善保存") { onDismiss() }
                    .buttonStyle(PrimaryActionButtonStyle())
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
    }

    private func copyKey() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(recoveryKey, forType: .string)
        didCopy = true
        saveError = nil
    }

    private func saveKeyToFile() {
        let panel = NSSavePanel()
        panel.title = "保存恢复密钥"
        panel.nameFieldStringValue = "POTags-Recovery-Key.txt"
        panel.allowedContentTypes = [.plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let archiveName = archivePath.map { URL(fileURLWithPath: $0).lastPathComponent } ?? "未提供"
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let content = """
        POTags 加密归档恢复密钥
        ================================
        归档文件：\(archiveName)
        导出时间：\(formatter.string(from: Date()))
        恢复密钥：\(recoveryKey)

        请将此文件存放在安全位置。遗忘归档口令时，可使用上述恢复密钥在本应用或离线解密网页中恢复全部照片。
        """
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            saveError = nil
        } catch {
            saveError = "保存恢复密钥失败：\(error.localizedDescription)"
        }
    }
}
