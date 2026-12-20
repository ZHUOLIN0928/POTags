import SwiftUI
import POTagsCore

/// 加密云盘归档解密恢复子表单
struct ExportRestorePane: View {
    @Binding var archivePath: String
    @Binding var restoreDir: String
    @Binding var restorePassphrase: String
    var focusedField: FocusState<String?>.Binding

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button {
                if let file = POTagsFormatters.pickFile(title: "选择加密归档") {
                    archivePath = file
                }
            } label: {
                HStack {
                    Text("归档文件").font(POTagsTheme.fontBodyMedium)
                    Spacer()
                    Text(archivePath.isEmpty ? "选择文件" : URL(fileURLWithPath: archivePath).lastPathComponent)
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12))

            Button {
                if let dir = POTagsFormatters.pickDirectory(title: "选择恢复位置", initialPath: restoreDir) {
                    restoreDir = dir
                }
            } label: {
                HStack {
                    Text("恢复位置").font(POTagsTheme.fontBodyMedium)
                    Spacer()
                    Text(POTagsFormatters.shortPathDisplay(restoreDir))
                        .font(POTagsTheme.fontSubheadline)
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 13)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12))
            .help(restoreDir)

            SecureField("输入解密口令或恢复密钥（POTAGS-REC-…）", text: $restorePassphrase)
                .textFieldStyle(.plain)
                .font(POTagsTheme.fontBody)
                .focused(focusedField, equals: "r1")
                .padding(13)
                .potagsFieldChrome(isFocused: focusedField.wrappedValue == "r1", cornerRadius: 12)
        }
    }
}
