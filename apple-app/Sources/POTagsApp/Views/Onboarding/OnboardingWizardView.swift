import SwiftUI
import POTagsCore

/// 极简 5 步首次启动引导流：
/// - 柔和深炭灰画布 + 高对比三态进度点（当前 1.0 / 已完成 0.58 / 未到达 0.28）；
/// - 已完成索引且目录未变更时，结束直接保存并返回工作区，不重复播放扫描动画；
/// - 绝不写死或预填任何测试目录路径，首次启动默认目录列表为空。
public struct OnboardingWizardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var step: Int = 0
    @ViewState private var libraryName: String = ""
    @ViewState private var libraryDbDir: String = ""
    @ViewState private var selectedRoots: [String] = []

    private let totalSteps = 5

    public init(store: AppStore) {
        self.store = store
    }

    private var isAlreadyIndexedWithSameConfig: Bool {
        guard store.hasCompletedInitialSetup else { return false }
        let stdTargetDir = POTagsDaemonPaths.standardizeDirectory(libraryDbDir)
        let stdActiveDir = POTagsDaemonPaths.standardizeDirectory(store.activeLibraryDbDir)
        guard stdTargetDir == stdActiveDir else { return false }
        let selectedSet = Set(selectedRoots.map { POTagsDaemonPaths.standardizeDirectory($0) }.filter { !$0.isEmpty })
        let existingSet = Set(store.watchRoots.map { POTagsDaemonPaths.standardizeDirectory($0.absPath) }.filter { !$0.isEmpty })
        return selectedSet == existingSet
    }

    private var finalButtonTitle: String {
        if isAlreadyIndexedWithSameConfig { return "保存并进入" }
        return selectedRoots.isEmpty ? "进入图库" : "开始索引并进入"
    }

    public var body: some View {
        ZStack {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 12)

                GeometryReader { geo in
                    let slotW = max(480, geo.size.width)
                    let contentW = min(560, max(360, slotW - 96))
                    HStack(spacing: 0) {
                        OnboardingWelcomePage(onStart: { advanceStep(to: 1) })
                            .frame(width: contentW)
                            .frame(width: slotW)
                        OnboardingFoldersPage(selectedRoots: $selectedRoots)
                            .frame(width: contentW)
                            .frame(width: slotW)
                        OnboardingLibraryLocationPage(libraryName: $libraryName, libraryDbDir: $libraryDbDir)
                            .frame(width: contentW)
                            .frame(width: slotW)
                        OnboardingPreferencesPage(store: store)
                            .frame(width: contentW)
                            .frame(width: slotW)
                        OnboardingExtensionsPage(store: store)
                            .frame(width: contentW)
                            .frame(width: slotW)
                    }
                    .frame(maxHeight: .infinity, alignment: .center)
                    .offset(x: -CGFloat(step) * slotW)
                    .animation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion), value: step)
                }
                .frame(maxWidth: 680, maxHeight: 500)
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: .black, location: 0.07),
                            .init(color: .black, location: 0.93),
                            .init(color: .clear, location: 1.0)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                )

                Spacer(minLength: 12)
                bottomBar
            }
            .padding(.horizontal, 40)
            .padding(.top, 20)
            .padding(.bottom, 28)
        }
        .onAppear {
            if libraryName.isEmpty { libraryName = store.activeLibraryName }
            if libraryDbDir.isEmpty { libraryDbDir = store.activeLibraryDbDir }
            if selectedRoots.isEmpty {
                let existing = store.watchRoots.map(\.absPath)
                if !existing.isEmpty {
                    selectedRoots = existing
                }
            }
            store.modelDownloads.refresh(modelDir: store.preferences.externalModelDir)
        }
    }

    private var topBar: some View {
        HStack {
            if store.hasCompletedInitialSetup {
                Button("返回工作区") {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                        store.launchPhase = .workspace
                    }
                }
                .buttonStyle(InlineTextButtonStyle())
                .keyboardShortcut(.escape, modifiers: [])
            } else {
                Button("打开已有库") {
                    store.showLibraryManagerSheet = true
                }
                .buttonStyle(InlineTextButtonStyle())
                .help("直接打开包含 potags.sqlite 的已有资源库目录")
            }

            Spacer()

            HStack(spacing: 8) {
                ForEach(0..<totalSteps, id: \.self) { idx in
                    let dotOpacity: Double = {
                        if idx == step { return 1.0 }
                        if idx < step { return 0.58 }
                        return 0.28
                    }()
                    Button {
                        guard idx < step else { return }
                        advanceStep(to: idx)
                    } label: {
                        Capsule(style: .continuous)
                            .fill(POTagsTheme.primaryText(for: colorScheme).opacity(dotOpacity))
                            .frame(width: idx == step ? 24 : 8, height: 8)
                    }
                    .buttonStyle(GhostIconButtonStyle(size: idx == step ? 26 : 16))
                    .disabled(idx >= step)
                    .accessibilityLabel("第 \(idx + 1) 步")
                }
            }
            .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: step)

            Spacer()

            HStack {
                Spacer()
                Button("跳过") {
                    Task { await store.skipOnboarding() }
                }
                .buttonStyle(InlineTextButtonStyle())
                .help("直接进入工作区")
            }
            .frame(width: 72)
        }
        .frame(height: 36)
    }

    private var bottomBar: some View {
        HStack {
            if step > 0 {
                Button("上一步") {
                    advanceStep(to: step - 1)
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Spacer()

                if step < totalSteps - 1 {
                    Button("继续") {
                        advanceStep(to: step + 1)
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                } else {
                    Button(finalButtonTitle) {
                        let name = libraryName.trimmingCharacters(in: .whitespacesAndNewlines)
                        let finalName = name.isEmpty ? "我的图库" : name
                        if isAlreadyIndexedWithSameConfig {
                            Task {
                                await store.finishOnboardingWithoutRescan(libraryName: finalName)
                            }
                            return
                        }
                        let roots = selectedRoots
                        let dir = libraryDbDir
                        store.scanTask?.cancel()
                        store.scanTask = Task {
                            await store.startLibraryScanAndEnter(
                                libraryName: finalName,
                                dbDir: dir,
                                rootPaths: roots
                            )
                        }
                    }
                    .buttonStyle(PrimaryActionButtonStyle())
                }
            }
        }
        .frame(maxWidth: 560)
        .frame(height: 44)
    }

    private func advanceStep(to target: Int) {
        guard target != step, target >= 0, target < totalSteps else { return }
        withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) {
            step = target
        }
    }
}
