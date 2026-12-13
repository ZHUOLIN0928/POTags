import SwiftUI
import POTagsCore

struct OnboardingWelcomePage: View {
    @Environment(\.colorScheme) private var colorScheme
    let onStart: () -> Void

    private let highlights: [(symbol: String, pain: String, solution: String)] = [
        (
            "folder.badge.questionmark",
            "照片散落在多个文件夹或移动硬盘，怕导入把原目录打乱？",
            "原地只读索引，绝不移动、重命名或修改你的任何原图。"
        ),
        (
            "text.magnifyingglass",
            "想找某张截图、票据或某个场景，翻半天都找不到？",
            "本地识别图中文字、人物与画面语义，输入关键词就能定位。"
        ),
        (
            "internaldrive",
            "硬盘拔掉就看不到旧照片，又担心上传云端泄露隐私？",
            "本地生成离线缩略图随时可查，私密内容支持本地加密隔离。"
        )
    ]

    var body: some View {
        VStack(spacing: 22) {
            VStack(spacing: 10) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(POTagsTheme.iconHero)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

                Text("欢迎使用 POTags")
                    .font(POTagsTheme.fontDisplay)
                    .tracking(-0.8)

                Text("你是否也经历过这些场景？")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            .multilineTextAlignment(.center)

            VStack(spacing: 0) {
                ForEach(Array(highlights.enumerated()), id: \.offset) { idx, item in
                    if idx > 0 {
                        Divider().padding(.leading, 48).opacity(0.45)
                    }
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: item.symbol)
                            .font(POTagsTheme.iconMedium)
                            .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                            .frame(width: 24, height: 24, alignment: .center)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.pain)
                                .font(POTagsTheme.fontSubheadlineSemibold)
                                .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                            Text(item.solution)
                                .font(POTagsTheme.fontFootnote)
                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                }
            }
            .quietSurfaceCard(cornerRadius: 16)
            .multilineTextAlignment(.leading)

            Button("开始使用", action: onStart)
                .buttonStyle(PrimaryActionButtonStyle())
                .padding(.top, 4)
        }
    }
}

struct OnboardingFoldersPage: View {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var selectedRoots: [String]

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("选择照片文件夹")
                    .font(POTagsTheme.fontTitle1)
                    .tracking(-0.5)
                Text("严格只读索引，绝不移动、重命名或改写你的原图。")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            VStack(spacing: 8) {
                if selectedRoots.isEmpty {
                    HStack(spacing: 10) {
                        Image(systemName: "folder")
                            .font(POTagsTheme.iconLarge)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        Text("尚未添加文件夹，可现在选择一个或多个目录，也可稍后在设置中添加。")
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                        Spacer()
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .quietSurfaceCard(cornerRadius: 12)
                } else {
                    ForEach(selectedRoots, id: \.self) { path in
                        HStack(spacing: 12) {
                            Image(systemName: "folder")
                                .font(POTagsTheme.iconLarge)
                                .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: path).lastPathComponent)
                                    .font(POTagsTheme.fontBodyStrong)
                                Text(POTagsFormatters.shortPathDisplay(path))
                                    .font(POTagsTheme.fontCaption)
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
                            .help("移除此目录")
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
                Text("索引数据库与离线缩略图将存放在这里，可按需选择本机或移动存储目录。")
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
                Text("所有识别均在本机离线运行，可随时在设置中开启、关闭或调整性能预算。")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            VStack(spacing: 0) {
                taskRow("自动识别图中文字", subtitle: "提取照片中的中英文与数字文本，支持检索与一键拷贝", isOn: $prefs.enableAutoOCR)
                Divider().padding(.leading, 16).opacity(0.45)
                taskRow("人物人脸识别", subtitle: "本地检测画面人脸并自动按人物聚类分组", isOn: $prefs.enableFaceRecognition)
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
        }
    }

    private func taskRow(_ title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(POTagsTheme.fontBodyStrong)
                Text(subtitle)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }

    private func prefRow(_ title: String, isOn: Binding<Bool>) -> some View {
        HStack(spacing: 12) {
            Text(title).font(POTagsTheme.fontBodyStrong)
            Spacer()
            Toggle("", isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
    }
}

struct OnboardingExtensionsPage: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore

    var body: some View {
        let downloads = store.modelDownloads
        let perf = store.performancePrefs
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("扩展识别模型")
                    .font(POTagsTheme.fontTitle1)
                    .tracking(-0.5)
                Text("已就绪的本地模型可直接勾选启用；未下载的可现在一键下载，或稍后在「设置 → 模型」中按需获取。")
                    .font(POTagsTheme.fontBody)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }

            if let msg = downloads.lastFeedbackMessage {
                InlineFeedbackBanner(message: msg, isError: downloads.lastFeedbackIsError) {
                    downloads.lastFeedbackMessage = nil
                }
            }

            VStack(spacing: 8) {
                ForEach(LocalModelPackID.allCases) { pack in
                    packRow(pack, downloads: downloads, perf: perf)
                }
            }
        }
        .onAppear {
            downloads.refresh(modelDir: store.preferences.externalModelDir)
        }
    }

    private func packRow(_ pack: LocalModelPackID, downloads: ModelDownloadManager, perf: PerformancePreferences) -> some View {
        let isReady = downloads.isReady(pack)
        let dlState = downloads.state(for: pack)
        let enabledBinding = Binding<Bool>(
            get: { perf.isPackEnabled(pack) },
            set: { perf.setPackEnabled(pack, enabled: $0) }
        )
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(isReady ? Color.green.opacity(0.9) : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    Text(pack.shortTitle)
                        .font(POTagsTheme.fontBodyStrong)
                }
                Text(pack.summary)
                    .font(POTagsTheme.fontCaption)
                    .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
            }
            Spacer()
            switch dlState {
            case .downloading(let progress, let detail):
                HStack(spacing: 8) {
                    ProgressView(value: progress)
                        .progressViewStyle(.linear)
                        .frame(width: 72)
                    Text(detail)
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button {
                        downloads.cancelDownload(pack)
                    } label: {
                        Image(systemName: "xmark")
                            .font(POTagsTheme.iconMicro)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: 22))
                    .help("取消下载")
                }
            default:
                if isReady {
                    Text("已就绪")
                        .font(POTagsTheme.fontCaption)
                        .foregroundStyle(.secondary)
                    Toggle("", isOn: enabledBinding)
                        .labelsHidden()
                        .toggleStyle(.switch)
                } else {
                    Text(pack.sizeLabel)
                        .font(POTagsTheme.fontCaption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                    Button("下载") {
                        downloads.downloadPack(pack, to: store.preferences.externalModelDir) {
                            perf.setPackEnabled(pack, enabled: true)
                        }
                    }
                    .buttonStyle(QuietSecondaryButtonStyle())
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .quietSurfaceCard(cornerRadius: 12)
    }
}
