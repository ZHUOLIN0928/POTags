import SwiftUI
import POTagsCore

/// Isolated QuickLook + Spacebar monitor host so MainWorkspaceView.body never reads heroState.quickLookAssetId.
struct QuickLookOverlayHost: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let store: AppStore
    let heroState: HeroTransitionState
    let isGalleryActive: Bool

    @ViewState private var presentedAssetId: String?
    @ViewState private var isExpanded: Bool = false
    @ViewState private var collapseTask: Task<Void, Never>?

    var body: some View {
        let isWorkspaceActive = store.launchPhase == .workspace && !store.isLightboxOpen
        let activeId = heroState.quickLookAssetId ?? presentedAssetId
        let qlAsset = activeId.flatMap { store.assetIndexById[$0].map { store.assets[$0] } }
        let dismiss = {
            heroState.closeQuickLook()
        }
        ZStack {
            if isWorkspaceActive, let qlAsset {
                Color.black.opacity(isExpanded ? (colorScheme == .dark ? 0.48 : 0.34) : 0.0)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture(perform: dismiss)
                    .animation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion), value: isExpanded)
                    .zIndex(0)

                QuickLookCardOverlay(
                    store: store,
                    asset: qlAsset,
                    originFrame: heroState.originFrame(for: qlAsset.assetId),
                    isExpanded: isExpanded,
                    onDismiss: dismiss,
                    onOpenDetail: { heroState.openLightboxWithHero(assetId: $0, store: store, reduceMotion: reduceMotion) }
                )
                .zIndex(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(isWorkspaceActive && heroState.quickLookAssetId != nil)
        .onChange(of: heroState.quickLookAssetId) { _, newId in
            collapseTask?.cancel()
            collapseTask = nil
            if let newId {
                let wasOpen = presentedAssetId != nil && isExpanded
                presentedAssetId = newId
                if wasOpen {
                    isExpanded = true
                } else {
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) { isExpanded = false }
                    withAnimation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion)) {
                        isExpanded = true
                    }
                }
            } else {
                withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                    isExpanded = false
                }
                let delayMs = reduceMotion ? 60 : 240
                collapseTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(delayMs))
                    guard !Task.isCancelled, heroState.quickLookAssetId == nil else { return }
                    presentedAssetId = nil
                }
            }
        }
        .background(
            SpacebarQuickLookMonitor(
                isActive: isWorkspaceActive && isGalleryActive,
                activeQuickLookAssetId: heroState.quickLookAssetId,
                targetAssetIdProvider: { heroState.hoveredAssetId ?? store.selectionState.primarySelectedAssetId },
                onOpen: { assetId in
                    heroState.openQuickLook(assetId: assetId, store: store)
                    store.selectionState.focusSingle(assetId)
                },
                onClose: dismiss,
                onStepSelection: { delta in
                    store.moveSelection(delta: delta)
                    if let nextId = store.selectionState.primarySelectedAssetId { heroState.openQuickLook(assetId: nextId, store: store) }
                }
            )
            .allowsHitTesting(false)
        )
    }
}
