import SwiftUI
import AppKit

/// 隔离的全局 `⌘K` 命令面板浮层宿主：防止查询输入与高亮变动引发 `MainWorkspaceView` 重绘
struct CommandPaletteOverlayHost: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openSettings) private var openSettings
    let store: AppStore
    let heroState: HeroTransitionState

    var body: some View {
        let state = store.commandPaletteState
        let isWorkspaceActive = store.launchPhase == .workspace
        let isPresented = isWorkspaceActive && state.isPresented

        let openSettingsAction = {
            openSettings()
            NSApp.activate(ignoringOtherApps: true)
        }
        let openAssetAction: (String) -> Void = { assetId in
            if store.isLightboxOpen {
                store.openLightbox(assetId: assetId)
            } else {
                heroState.openLightboxWithHero(assetId: assetId, store: store, reduceMotion: reduceMotion)
            }
        }

        ZStack(alignment: .top) {
            if isPresented {
                Color.black.opacity(colorScheme == .dark ? 0.42 : 0.18)
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        store.closeCommandPalette()
                    }
                    .transition(.opacity)

                CommandPaletteView(
                    store: store,
                    state: state,
                    onOpenSettings: openSettingsAction,
                    onOpenAsset: openAssetAction
                )
                .padding(.top, 96)
                .transition(
                    reduceMotion
                        ? .opacity
                        : .scale(scale: 0.97, anchor: .top)
                            .combined(with: .offset(y: -10))
                            .combined(with: .opacity)
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .allowsHitTesting(isPresented)
        .animation(
            POTagsTheme.motion(
                isPresented ? POTagsTheme.springEmerge : POTagsTheme.springRecede,
                reduceMotion: reduceMotion
            ),
            value: isPresented
        )
        .background(
            CommandPaletteKeyMonitor(
                isWorkspaceActive: isWorkspaceActive,
                isTriagePresented: store.triageState.isPresented,
                isOpen: isPresented,
                onToggle: { window in
                    heroState.closeQuickLook()
                    store.toggleCommandPalette(window: window)
                },
                onMove: { delta in
                    state.moveHighlight(delta)
                },
                onConfirm: {
                    guard let item = state.highlightedItem else { return }
                    store.executeCommandPaletteItem(
                        item,
                        onOpenSettings: openSettingsAction,
                        onOpenAsset: openAssetAction
                    )
                },
                onClose: {
                    store.closeCommandPalette()
                }
            )
            .allowsHitTesting(false)
        )
        .onChange(of: store.triageState.isPresented) { _, presented in
            if presented { store.closeCommandPalette() }
        }
    }
}
