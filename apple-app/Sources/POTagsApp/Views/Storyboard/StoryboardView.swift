import SwiftUI
import POTagsCore

/// 杂志策展故事板主视图：基于时间、地点、人物、OCR 与高分信号在前端聚合成故事章节。
public struct StoryboardView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let leadingSafeInset: CGFloat

    private let columns = [
        GridItem(.adaptive(minimum: 320, maximum: 520), spacing: 18)
    ]

    public init(store: AppStore, leadingSafeInset: CGFloat = 0) {
        self.store = store
        self.leadingSafeInset = leadingSafeInset
    }

    public var body: some View {
        let state = store.storyboardState
        ZStack {
            POTagsTheme.canvas(for: colorScheme)
                .ignoresSafeArea()

            if let selectedStory = state.selectedStory {
                StoryboardDetailView(
                    store: store,
                    story: selectedStory,
                    leadingSafeInset: leadingSafeInset,
                    onBack: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion)) {
                            state.selectedStoryId = nil
                        }
                    }
                )
                .transition(.opacity)
            } else {
                overview(state: state)
                    .transition(.opacity)
            }
        }
        .onAppear {
            store.rebuildStoryboard(force: false)
        }
        .onChange(of: store.assets.count) { _, _ in
            store.rebuildStoryboard(force: false)
        }
    }

    private func overview(state: StoryboardState) -> some View {
        ZStack(alignment: .top) {
            if state.stories.isEmpty {
                POTagsEmptyStateView(
                    symbol: "rectangle.3.group",
                    title: "暂无可策展的故事",
                    primaryActionTitle: "返回全部照片",
                    primaryAction: {
                        store.closeStoryboard()
                        store.selectDestination(.allPhotos)
                    }
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 26) {
                        if let featured = state.featuredStory {
                            StoryboardFeaturedCard(
                                store: store,
                                story: featured,
                                onOpen: {
                                    withAnimation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion)) {
                                        state.selectedStoryId = featured.id
                                    }
                                }
                            )
                        }

                        if !state.secondaryStories.isEmpty {
                            LazyVGrid(columns: columns, spacing: 18) {
                                ForEach(state.secondaryStories) { story in
                                    StoryboardStoryCard(
                                        store: store,
                                        story: story,
                                        onOpen: {
                                            withAnimation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion)) {
                                                state.selectedStoryId = story.id
                                            }
                                        }
                                    )
                                }
                            }
                        }
                    }
                    .padding(.top, 84)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 36)
                }
                .nativeSoftVerticalEdgeBlur()
                .forceOverlayScrollbars(topInset: 68)
            }

            ProgressiveTopEdgeBlur(height: 82)

            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("故事板")
                        .font(POTagsTheme.fontTitle2)
                        .tracking(-0.4)
                        .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    if !state.stories.isEmpty {
                        Text("\(state.stories.count) 个章节")
                            .font(POTagsTheme.fontFootnoteMedium)
                            .monospacedDigit()
                            .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                    }
                }

                Spacer()

                Button {
                    withAnimation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion)) {
                        store.rebuildStoryboard(force: true)
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(POTagsTheme.iconRegular)
                }
                .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 36))
                .help("重新聚类故事板")
                .accessibilityLabel("重新聚类故事板")
            }
            .padding(.leading, 24 + leadingSafeInset)
            .padding(.trailing, 24)
            .padding(.top, 14)
        }
    }
}
