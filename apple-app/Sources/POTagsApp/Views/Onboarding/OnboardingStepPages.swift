import SwiftUI
import POTagsCore

struct OnboardingFoldersPage: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selectedRoots: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(POTagsTheme.iconHero)
                    .padding(.bottom, 10)
                Text("欢迎使用 POTags")
                    .font(POTagsTheme.fontTitle1)
                    .tracking(-0.5)
                Text("选择照片所在的文件夹。建立索引时，原图留在原处，不会被改写。")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            VStack(spacing: 8) {
                if !selectedRoots.isEmpty {
                    ForEach(selectedRoots, id: \.self) { path in
                        HStack(spacing: 12) {
                            Image(systemName: "folder")
                                .font(POTagsTheme.iconLarge)
                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .font(POTagsTheme.fontBodyStrong)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text(POTagsFormatters.shortPathDisplay(path))
                                    .font(POTagsTheme.fontFootnote)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            }
                            Spacer()
                            Button {
                                selectedRoots.removeAll { $0 == path }
                            } label: {
                                Image(systemName: "xmark")
                                    .font(POTagsTheme.iconSmall)
                                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            }
                            .buttonStyle(GhostIconButtonStyle(size: 26))
                            .accessibilityLabel("移除文件夹 \(URL(fileURLWithPath: path).lastPathComponent)")
                            .help("从列表移除，不删除文件")
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                        .quietSurfaceCard(cornerRadius: 12)
                    }
                }

                Button {
                    if let picked = POTagsFormatters.pickDirectory(title: "添加照片文件夹"),
                       !selectedRoots.contains(picked) {
                        selectedRoots.append(picked)
                    }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "plus.circle")
                            .font(POTagsTheme.iconLarge)
                        Text("添加照片文件夹")
                            .font(POTagsTheme.fontBodyMedium)
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12))
            }
        }
    }
}

struct OnboardingLibraryLocationPage: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var libraryName: String
    @Binding var libraryDbDir: String
    @FocusState private var isNameFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("图库名称与索引位置")
                    .font(POTagsTheme.fontTitle1)
                    .tracking(-0.5)
                Text("索引与原图分开存放。")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            VStack(alignment: .leading, spacing: 12) {
                TextField("图库名称", text: $libraryName)
                    .textFieldStyle(.plain)
                    .font(POTagsTheme.fontBodyStrong)
                    .focused($isNameFocused)
                    .padding(14)
                    .potagsFieldChrome(isFocused: isNameFocused, cornerRadius: 12)

                Button {
                    if let picked = POTagsFormatters.pickDirectory(title: "选择索引存放位置", initialPath: libraryDbDir) {
                        libraryDbDir = picked
                    }
                } label: {
                    HStack {
                        Text("索引存放位置")
                            .font(POTagsTheme.fontBodyStrong)
                        Spacer()
                        Text(POTagsFormatters.shortPathDisplay(libraryDbDir))
                            .font(POTagsTheme.fontSubheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                        Image(systemName: "chevron.right")
                            .font(POTagsTheme.iconSmall)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12))
                .help(libraryDbDir)
            }
        }
    }
}

struct OnboardingPreferencesPage: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    var body: some View {
        @Bindable var prefs = store.preferences
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("选择本地识别任务")
                    .font(POTagsTheme.fontTitle1)
                    .tracking(-0.5)
            }

            VStack(spacing: 0) {
                taskRow("文字识别", subtitle: "提取照片中的中英文与数字文本，支持检索与一键拷贝", isOn: $prefs.enableAutoOCR)
                Divider().padding(.leading, 16).opacity(0.45)
                taskRow("人物识别", subtitle: "本地检测画面人脸并自动按人物聚类分组", isOn: $prefs.enableFaceRecognition)
                Divider().padding(.leading, 16).opacity(0.45)
                taskRow("重复与模糊照片检测", subtitle: "通过感知哈希与焦平面锐度归类重复及模糊照片", isOn: $prefs.enableQualityAndDedup)
                Divider().padding(.leading, 16).opacity(0.45)
                taskRow("来源识别", subtitle: "自动区分相机实拍原片与 AI 生成图像", isOn: $prefs.enableAIProvenance)
            }
            .quietSurfaceCard(cornerRadius: 14)

            VStack(spacing: 0) {
                prefRow("闲时自动整理", isOn: $prefs.enableIdleAnalysis)
                Divider().padding(.leading, 16).opacity(0.45)
                prefRow("导出时附带元数据文件", isOn: $prefs.enableXMPSidecar)
            }
            .quietSurfaceCard(cornerRadius: 14)

            DisclosureGroup("扩展模型（可选）") {
                OnboardingExtensionsPage(store: store)
            }
            .font(POTagsTheme.fontBodyStrong)
        }
    }

    private func taskRow(_ title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        prefRow(title, isOn: isOn).help(subtitle)
    }

    private func prefRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(POTagsTheme.fontBodyMedium)
                .frame(maxWidth: .infinity, alignment: .leading)
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .fixedSize()
                .accessibilityLabel(title)
        }
        .frame(minHeight: 40)
        .padding(.horizontal, 16)
    }
}

private struct OnboardingExtensionsPage: View {
    @Bindable var store: AppStore

    var body: some View {
        let downloads = store.modelDownloads
        VStack(spacing: 8) {
            if let msg = downloads.lastFeedbackMessage {
                InlineFeedbackBanner(message: msg, isError: downloads.lastFeedbackIsError) {
                    downloads.lastFeedbackMessage = nil
                }
            }

            ForEach(LocalModelPackID.allCases) { pack in
                ModelPackRow(store: store, pack: pack)
                    .quietSurfaceCard(cornerRadius: 12)
            }
        }
        .task(id: store.preferences.externalModelDir) {
            await downloads.refreshInventory(modelDir: store.preferences.externalModelDir)
        }
    }
}
