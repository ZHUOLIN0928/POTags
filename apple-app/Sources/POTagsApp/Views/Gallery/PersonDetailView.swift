import SwiftUI
import POTagsCore

/// 人物详情照片墙容器：
/// - 复用完整 `PhotoGridView` 与 `LightboxDetailView` 交互链路；
/// - 保持侧边栏“人物”选中高亮，支持左上角返回与 `⌘[` / `Esc` 快捷回到人物列表。
public struct PersonDetailView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let personId: String
    let leadingSafeInset: CGFloat
    let onBack: () -> Void

    public init(store: AppStore, personId: String, leadingSafeInset: CGFloat = 0, onBack: @escaping () -> Void) {
        self.store = store
        self.personId = personId
        self.leadingSafeInset = leadingSafeInset
        self.onBack = onBack
    }

    public var body: some View {
        PhotoGridView(store: store, onBackFromPerson: onBack, leadingSafeInset: leadingSafeInset)
            .allowsHitTesting(!store.isLightboxOpen)
            .accessibilityHidden(store.isLightboxOpen)
    }
}
