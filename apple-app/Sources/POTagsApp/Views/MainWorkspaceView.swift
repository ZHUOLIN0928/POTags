import SwiftUI
import POTagsCore

public struct MainWorkspaceView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .all
    @ViewState private var dynamicLeadingSafeInset: CGFloat = 0
    @ViewState private var detailColumnLeadingOffset: CGFloat = 248
    @ViewState private var windowWidth: CGFloat = 1280
    @ViewState private var workspaceFadeOpacity: Double = 1.0
    @ViewState private var heroState = HeroTransitionState()
    @ViewState private var scrollActivity = GridScrollActivityState()

    private var isGalleryDestination: Bool {
        switch store.selection ?? .allPhotos {
        case .allPhotos, .album, .person: return true
        case .people, .places, .vault, .backgroundTasks: return false
        }
    }

    private var quickLookAsset: AssetSummary? {
        guard let id = heroState.quickLookAssetId else { return nil }
        return store.assetIndexById[id].map { store.assets[$0] }
    }

    public init(store: AppStore) {
        self.store = store
    }

    public var body: some View {
        ZStack {
            ZStack {
                switch store.launchPhase {
                case .onboarding:
                    OnboardingWizardView(store: store)
                        .ignoresSafeArea(.container, edges: .top)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .opacity,
                                    removal: .move(edge: .leading).combined(with: .opacity)
                                )
                        )

                case .libraryManager:
                    LibraryManagerSheetView(store: store, isStartupRecovery: true)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .transition(.opacity)

                case .scanning:
                    ScanningProgressView(store: store)
                        .ignoresSafeArea(.container, edges: .top)
                        .transition(
                            reduceMotion
                                ? .opacity
                                : .asymmetric(
                                    insertion: .move(edge: .trailing).combined(with: .opacity),
                                    removal: .opacity
                                )
                        )

                case .workspace:
                    workspaceSplitView
                        .opacity(workspaceFadeOpacity)
                        .onAppear {
                            var instant = Transaction()
                            instant.disablesAnimations = true
                            withTransaction(instant) {
                                workspaceFadeOpacity = 0.0
                            }
                            withAnimation(POTagsTheme.motion(POTagsTheme.springHover, reduceMotion: reduceMotion)) {
                                workspaceFadeOpacity = 1.0
                            }
                        }
                }
            }

            // 单一常驻大图与沉浸舞台：动画严格限定在独立浮层容器，绝不污染底层 NavigationSplitView 切页动画
            ZStack {
                if store.launchPhase == .workspace,
                   let activeLightboxAsset = store.lightboxAsset {
                    let isSidebarHidden = columnVisibility == .detailOnly
                    let isEdgeToEdge = store.isImmersivePreview || store.isSystemFullScreen
                    let effectiveLeading = isEdgeToEdge
                        ? 0
                        : (isSidebarHidden ? 0 : detailColumnLeadingOffset)
                    let topBarSafeInset = isEdgeToEdge
                        ? 0
                        : (isSidebarHidden ? dynamicLeadingSafeInset : 0)

                    ZStack(alignment: .trailing) {
                        LightboxDetailView(
                            store: store,
                            asset: activeLightboxAsset,
                            leadingSafeInset: topBarSafeInset,
                            fixedSlideWidth: max(640, windowWidth - effectiveLeading),
                            isImmersiveOverlay: store.isImmersivePreview,
                            isSystemFullScreen: store.isSystemFullScreen,
                            onRequestClose: { heroState.closeLightboxWithHero(store: store, reduceMotion: reduceMotion) }
                        )
                    }
                    .ignoresSafeArea()
                    .padding(.leading, effectiveLeading)
                    .opacity(heroState.phase == .expanding ? 0 : 1)
                    .transition(.opacity)
                }
            }
            .zIndex(50)
            .animation(
                POTagsTheme.motion(store.isLightboxOpen ? POTagsTheme.springEmerge : POTagsTheme.springRecede, reduceMotion: reduceMotion),
                value: store.isLightboxOpen
            )
            .animation(
                POTagsTheme.motion(store.isImmersivePreview ? POTagsTheme.springEmerge : POTagsTheme.springRecede, reduceMotion: reduceMotion),
                value: store.isImmersivePreview
            )

            HeroTransitionOverlayView(heroState: heroState)
                .zIndex(55)

            ZStack {
                if store.launchPhase == .workspace, !store.isLightboxOpen, let qlAsset = quickLookAsset {
                    QuickLookCardOverlay(
                        store: store,
                        asset: qlAsset,
                        onDismiss: {
                            withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                                heroState.closeQuickLook()
                            }
                        },
                        onOpenDetail: { assetId in
                            heroState.openLightboxWithHero(assetId: assetId, store: store, reduceMotion: reduceMotion)
                        }
                    )
                    .transition(reduceMotion ? .opacity : .scale(scale: 0.94).combined(with: .opacity))
                }
            }
            .zIndex(65)

            // 全场景悬浮液态玻璃检视器（网格态与大图态统一可用，⌘I 随时呼出）
            ZStack(alignment: .trailing) {
                if store.launchPhase == .workspace
                    && store.showInspector
                    && !store.isImmersivePreview
                    && store.selection != .backgroundTasks
                    && store.selection != .vault {
                    HStack {
                        Spacer()
                        AssetInspectorView(store: store)
                            .frame(width: 332)
                            .frame(maxHeight: .infinity)
                            .nativeLiquidGlassPanel(cornerRadius: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
                            .padding(.top, 64)
                            .padding(.trailing, 18)
                            .padding(.bottom, 18)
                    }
                    .ignoresSafeArea()
                    .transition(
                        reduceMotion
                            ? .opacity
                            : .move(edge: .trailing).combined(with: .opacity)
                    )
                }
            }
            .zIndex(75)
            .animation(
                POTagsTheme.motion(store.showInspector ? POTagsTheme.springEmerge : POTagsTheme.springRecede, reduceMotion: reduceMotion),
                value: store.showInspector
            )

            VStack {
                Spacer()
                ToastOverlayView(
                    toastState: store.toastState,
                    selectionState: store.selectionState,
                    isLightboxOpen: store.isLightboxOpen
                )
            }
            .allowsHitTesting(store.toastState.message != nil)
            .zIndex(100)
        }
        .coordinateSpace(name: "potagsWindowRoot")
        .environment(heroState)
        .environment(scrollActivity)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("potagsWindowRoot")) } action: { rect in
            heroState.windowBounds = rect
            if rect.width > 300 && abs(windowWidth - rect.width) > 2 { windowWidth = rect.width }
        }
        .background(
            ZStack {
                WindowToolbarVisibilityController(
                    isHidden: store.launchPhase == .workspace && (store.isImmersivePreview || store.isSystemFullScreen),
                    onFullScreenChange: { store.handleWindowFullScreenChange(isFullScreen: $0) }
                )
                SpacebarQuickLookMonitor(
                    isActive: store.launchPhase == .workspace && !store.isLightboxOpen && isGalleryDestination,
                    activeQuickLookAssetId: quickLookAsset?.assetId,
                    targetAssetIdProvider: {
                        store.selectionState.primarySelectedAssetId ?? heroState.hoveredAssetId
                    },
                    onOpen: { assetId in
                        store.selectionState.focusSingle(assetId)
                        withAnimation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion)) {
                            heroState.openQuickLook(assetId: assetId, store: store)
                        }
                    },
                    onClose: {
                        withAnimation(POTagsTheme.motion(POTagsTheme.springRecede, reduceMotion: reduceMotion)) {
                            heroState.closeQuickLook()
                        }
                    },
                    onStepSelection: { delta in
                        store.moveSelection(delta: delta)
                        if let nextId = store.selectionState.primarySelectedAssetId { heroState.openQuickLook(assetId: nextId, store: store) }
                    }
                )
            }
            .allowsHitTesting(false)
        )
        .onChange(of: store.isLightboxOpen) { _, open in if open { heroState.closeQuickLook() } }
        .onChange(of: store.selection) { _, _ in heroState.closeQuickLook() }
        .preferredColorScheme(store.preferences.appearanceMode.preferredColorScheme)
        .modifier(LibraryToolPresentation(store: store))
        .sheet(isPresented: $store.showExportSheet) { ExportSheetView(store: store) }
        .sheet(isPresented: $store.showMergeSheet) { LibraryMergeSheetView(store: store) }
        .sheet(isPresented: $store.showRemapSheet) { LibraryRemapSheetView(store: store) }
        .sheet(isPresented: $store.showNewAlbumSheet) { NewAlbumSheetView(store: store) }
        .sheet(isPresented: $store.showLibraryManagerSheet) { LibraryManagerSheetView(store: store, isStartupRecovery: false) }
        .sheet(isPresented: $store.showPersonReviewSheet) {
            if let pid = store.personReviewTargetId {
                PersonConfirmMoreSheetView(store: store, personId: pid)
            }
        }
        .sheet(isPresented: Binding(
            get: { store.vaultState.showAuthSheetForMove },
            set: { store.vaultState.showAuthSheetForMove = $0 }
        )) {
            VaultAuthForMoveSheet(store: store)
        }
        .confirmationDialog(
            "重新开始引导？",
            isPresented: $store.showRestartOnboardingConfirm,
            titleVisibility: .visible
        ) {
            Button("进入引导流") {
                store.closeLightbox()
                withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) {
                    store.launchPhase = .onboarding
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("当前图库配置将保持不变，你可以随时返回工作区。")
        }
    }

    private var workspaceSplitView: some View {
        let isSidebarHidden = columnVisibility == .detailOnly
        return NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(store: store)
                .navigationSplitViewColumnWidth(min: 224, ideal: 248, max: 292)
        } detail: {
            WorkspaceDetailContentView(store: store, leadingSafeInset: isSidebarHidden ? dynamicLeadingSafeInset : 0)
                .ignoresSafeArea(.container, edges: .top)
                .onGeometryChange(for: CGRect.self) { geo in
                    geo.frame(in: .named("potagsWindowRoot"))
                } action: { rect in
                    heroState.detailContentRect = rect
                    if !isSidebarHidden && rect.minX > 120 && abs(detailColumnLeadingOffset - rect.minX) > 1 {
                        detailColumnLeadingOffset = rect.minX
                    }
                }
                .background(
                    WindowLeadingControlsSafeInsetReader(isSidebarHidden: isSidebarHidden) { measured in
                        if abs(dynamicLeadingSafeInset - measured) > 1 {
                            dynamicLeadingSafeInset = measured
                        }
                    }
                    .allowsHitTesting(false)
                )
                .onChange(of: store.showInspector) { _, opened in
                    if opened {
                        store.triggerSelectedAssetDetailRefresh()
                    }
                }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        .allowsHitTesting(!store.isImmersivePreview)
    }
}

private struct WorkspaceDetailContentView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let leadingSafeInset: CGFloat

    private var isPeopleFlow: Bool {
        switch store.selection {
        case .people, .person:
            return true
        default:
            return false
        }
    }

    private var moduleTransitionKey: String {
        switch store.selection ?? .allPhotos {
        case .allPhotos, .album: return "grid"
        case .people, .person: return "people"
        case .places: return "places"
        case .vault: return "vault"
        case .backgroundTasks: return "tasks"
        }
    }

    var body: some View {
        ZStack(alignment: .trailing) {
            ZStack {
                if store.selection == .backgroundTasks {
                    BackgroundTasksDetailView(store: store, leadingSafeInset: leadingSafeInset)
                } else if store.selection == .vault {
                    PrivateVaultView(store: store, leadingSafeInset: leadingSafeInset)
                } else if store.selection == .places {
                    PhotoPlacesMapView(store: store, leadingSafeInset: leadingSafeInset)
                } else if isPeopleFlow {
                    PeopleView(store: store, leadingSafeInset: leadingSafeInset)
                } else {
                    PhotoGridView(store: store, leadingSafeInset: leadingSafeInset)
                        .allowsHitTesting(!store.isLightboxOpen)
                        .accessibilityHidden(store.isLightboxOpen)
                }
            }
            .id(moduleTransitionKey)
            .transition(.opacity)
        }
        .clipped()
        .animation(POTagsTheme.motion(POTagsTheme.springQuickFade, reduceMotion: reduceMotion), value: moduleTransitionKey)
    }
}

private struct ToastOverlayView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let toastState: ToastState
    let selectionState: SelectionState
    let isLightboxOpen: Bool

    var body: some View {
        let liftForBatchBar = !isLightboxOpen && selectionState.isMultiSelectMode && selectionState.selectionCount > 0
        Group {
            if let message = toastState.message {
                Button {
                    toastState.dismiss()
                } label: {
                    HStack(spacing: 8) {
                        switch toastState.style {
                        case .successCheckmark:
                            AnimatedSuccessCheckmarkView(triggerId: toastState.nonce)
                        case .error:
                            Image(systemName: "exclamationmark.circle.fill")
                                .font(POTagsTheme.iconRegular)
                                .foregroundStyle(.red)
                        case .standard:
                            Image(systemName: "checkmark")
                                .font(POTagsTheme.iconRegular)
                                .foregroundStyle(.primary)
                        }
                        Text(message)
                            .font(POTagsTheme.fontBodyMedium)
                            .foregroundStyle(.primary)
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                }
                .buttonStyle(FloatingGlassControlButtonStyle(size: 40))
                .padding(.bottom, liftForBatchBar ? 74 : 22)
                .zIndex(100)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion), value: toastState.message)
        .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: liftForBatchBar)
    }
}
