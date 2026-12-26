import SwiftUI

/// 极速选片全工作区独立浮层容器，隔离转场动画避免影响底层分栏导航。
struct TriageOverlayHost: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: AppStore

    var body: some View {
        ZStack {
            if store.launchPhase == .workspace && store.triageState.isPresented {
                FastTriageView(store: store, state: store.triageState)
                    .transition(.opacity)
            }
        }
        .animation(
            POTagsTheme.motion(
                store.triageState.isPresented ? POTagsTheme.springEmerge : POTagsTheme.springRecede,
                reduceMotion: reduceMotion
            ),
            value: store.triageState.isPresented
        )
    }
}
