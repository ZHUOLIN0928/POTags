import SwiftUI
import POTagsCore

/// 跨设备索引导出与重映射弹窗：
/// - 零 `try?` 吞错、零硬编码 `.dev` 路径；
/// - 完整 `do/catch` + `InlineFeedbackBanner` + 真实文件/目录选择器 + 展示发现的新增未纳管文件数。
public struct LibraryRemapSheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var store: AppStore

    @ViewState private var includeThumbnails: Bool = true
    @ViewState private var exportPackageDir: String = POTagsFormatters.defaultExportDirectory()
    @ViewState private var importPackagePath: String = ""
    @ViewState private var targetRootPath: String = ""
    @ViewState private var autoLinkUntracked: Bool = true
    @ViewState private var remapResult: LibraryImportRemapResult?
    @ViewState private var isWorking: Bool = false
    @ViewState private var feedbackMessage: String?
    @ViewState private var feedbackIsError: Bool = false

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("迁移与重映射")
                    .font(POTagsTheme.fontTitle3)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(QuietSecondaryButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
            }
            .padding(24)

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let feedbackMessage {
                        InlineFeedbackBanner(message: feedbackMessage, isError: feedbackIsError) {
                            self.feedbackMessage = nil
                        }
                    }

                    exportIndexCard
                    importRemapCard
                }
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
        }
        .frame(width: 540, height: 480)
        .background(POTagsTheme.canvas(for: colorScheme))
    }

    private var exportIndexCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导出轻量图库数据包")
                .font(POTagsTheme.fontBodyStrong)

            Button {
                if let dir = POTagsFormatters.pickDirectory(title: "选择数据包保存目录", initialPath: exportPackageDir) {
                    exportPackageDir = dir
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(.secondary)
                    Text(POTagsFormatters.shortPathDisplay(exportPackageDir))
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10))
            .help(exportPackageDir)

            HStack {
                Text("包含离线缩略图")
                    .font(POTagsTheme.fontBody)
                Spacer()
                Toggle("", isOn: $includeThumbnails)
                    .labelsHidden()
                    .toggleStyle(.switch)
                Button("导出数据包") {
                    Task { await performExportIndex() }
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .disabled(isWorking)
                .padding(.leading, 8)
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 14)
    }

    private var importRemapCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导入数据包并重映射原图目录")
                .font(POTagsTheme.fontBodyStrong)

            Button {
                if let file = POTagsFormatters.pickFile(title: "选择图库数据包 (.pack)") {
                    importPackagePath = file
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "shippingbox")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(.secondary)
                    Text(importPackagePath.isEmpty ? "选择索引数据包" : URL(fileURLWithPath: importPackagePath).lastPathComponent)
                        .font(POTagsTheme.fontBody)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10))

            Button {
                if let dir = POTagsFormatters.pickDirectory(title: "选择新设备上的原图文件夹") {
                    targetRootPath = dir
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "folder")
                        .font(POTagsTheme.iconRegular)
                        .foregroundStyle(.secondary)
                    Text(targetRootPath.isEmpty ? "选择原图文件夹" : POTagsFormatters.shortPathDisplay(targetRootPath))
                        .font(POTagsTheme.fontBody)
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(POTagsTheme.iconSmall)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
            }
            .buttonStyle(SubtleCardButtonStyle(cornerRadius: 10))

            HStack {
                Text("自动纳入目录新增文件")
                    .font(POTagsTheme.fontBody)
                Spacer()
                Toggle("", isOn: $autoLinkUntracked)
                    .labelsHidden()
                    .toggleStyle(.switch)
                Button("开始重映射") {
                    Task { await performImportRemap() }
                }
                .buttonStyle(PrimaryActionButtonStyle())
                .disabled(isWorking || importPackagePath.isEmpty || targetRootPath.isEmpty)
                .padding(.leading, 8)
            }

            if let res = remapResult {
                VStack(alignment: .leading, spacing: 6) {
                    Text("已关联 \(res.remappedFiles) 项 · 缺失 \(res.missingFiles) 项 · 发现新增 \(res.untrackedDiscoveredPaths.count) 项")
                        .font(POTagsTheme.fontSubheadlineMedium)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    if !res.untrackedDiscoveredPaths.isEmpty {
                        let previewNames = res.untrackedDiscoveredPaths
                            .prefix(6)
                            .map { URL(fileURLWithPath: $0).lastPathComponent }
                        let suffix = res.untrackedDiscoveredPaths.count > 6 ? " 等 \(res.untrackedDiscoveredPaths.count) 项" : ""
                        Text("新发现文件：\(previewNames.joined(separator: "、"))\(suffix)")
                            .font(POTagsTheme.fontCaption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            }
        }
        .padding(16)
        .quietSurfaceCard(cornerRadius: 14)
    }

    private func performExportIndex() async {
        isWorking = true
        feedbackMessage = nil
        defer { isWorking = false }
        let outPath = URL(fileURLWithPath: exportPackageDir)
            .appendingPathComponent("\(store.activeLibraryName)-index.pack").path
        do {
            let res = try await store.activeClient.libraryExportIndex(
                LibraryExportIndexParams(
                    libraryId: store.activeLibraryId,
                    outputPath: outPath,
                    includeThumbnails: includeThumbnails
                )
            )
            importPackagePath = res.outputPath
            feedbackIsError = false
            feedbackMessage = "已导出数据包（校验前缀 \(res.manifestBlake3.prefix(10))）"
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }

    private func performImportRemap() async {
        isWorking = true
        feedbackMessage = nil
        defer { isWorking = false }
        do {
            let res = try await store.activeClient.libraryImportRemap(
                LibraryImportRemapParams(
                    packagePath: importPackagePath,
                    targetRootPaths: [targetRootPath],
                    autoLinkUntracked: autoLinkUntracked
                )
            )
            remapResult = res
            await store.refreshAll()
            feedbackIsError = false
            feedbackMessage = "重映射完成：成功关联 \(res.remappedFiles) 项"
        } catch {
            feedbackIsError = true
            feedbackMessage = error.localizedDescription
        }
    }
}
