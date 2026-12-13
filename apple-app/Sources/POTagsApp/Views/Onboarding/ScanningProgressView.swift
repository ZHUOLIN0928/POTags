import SwiftUI
import POTagsCore

/// 独立媒体扫描进度页（支持中途取消返回引导）
public struct ScanningProgressView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            VStack(spacing: 20) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(POTagsTheme.iconEmpty)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))

                VStack(spacing: 6) {
                    Text(store.scanStageTitle)
                        .font(POTagsTheme.fontTitle3)

                    if store.scanFoundPhotos > 0 || store.scanFoundVideos > 0 {
                        HStack(spacing: 4) {
                            Text("\(store.scanFoundPhotos)")
                                .monospacedDigit()
                                .numericRollTransition()
                                .animation(
                                    POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion),
                                    value: store.scanFoundPhotos
                                )
                            Text("张照片 ·")
                            Text("\(store.scanFoundVideos)")
                                .monospacedDigit()
                                .numericRollTransition()
                                .animation(
                                    POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion),
                                    value: store.scanFoundVideos
                                )
                            Text("个视频")
                        }
                        .font(POTagsTheme.fontFootnote)
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    } else {
                        Text("正在建立只读索引，不会改动原图文件")
                            .font(POTagsTheme.fontFootnote)
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }
                }

                ProgressView(value: store.scanProgress)
                    .progressViewStyle(.linear)
                    .tint(POTagsTheme.primaryText(for: colorScheme))
                    .frame(width: 280)
                    .animation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion), value: store.scanProgress)

                Button("取消") {
                    store.scanTask?.cancel()
                    store.scanTask = nil
                    withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                        store.launchPhase = store.hasCompletedInitialSetup ? .workspace : .onboarding
                    }
                }
                .buttonStyle(QuietSecondaryButtonStyle())
                .padding(.top, 4)
            }
            .padding(32)
        }
    }
}
