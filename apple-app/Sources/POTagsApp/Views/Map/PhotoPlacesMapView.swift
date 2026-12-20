import SwiftUI
import MapKit
import POTagsCore

public enum PhotoMapStyleOption: String, CaseIterable, Identifiable {
    case standard = "标准"
    case hybrid = "混合"
    case imagery = "卫星"

    public var id: String { rawValue }

    var mapStyle: MapStyle {
        switch self {
        case .standard: return .standard(elevation: .realistic)
        case .hybrid: return .hybrid(elevation: .realistic)
        case .imagery: return .imagery(elevation: .realistic)
        }
    }
}

/// 基于 Apple 官方 `MapKit` SDK 的照片分布地图视图（第一方 Apple Photos 极简风格）：
/// - 全画幅原生 `Map`，按缩放层级实时 O(N) 聚合数万张 GPS 照片为实图缩略图钉；
/// - 顶部渐进模糊浮栏提供地图底图切换、高频城市胶囊快跳与一键适配全部；
/// - 点击任意图钉或城市平滑飞跃并展开底部液态玻璃照片托盘，点击缩略图直入大图检视。
public struct PhotoPlacesMapView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore
    let leadingSafeInset: CGFloat

    @ViewState private var mapStyleOption: PhotoMapStyleOption = .standard
    @ViewState private var cameraPosition: MapCameraPosition = .automatic
    @ViewState private var currentRegion: MKCoordinateRegion?
    @ViewState private var clusters: [PhotoMapCluster] = []
    @ViewState private var selectedCluster: PhotoMapCluster?
    @ViewState private var hasInitializedCamera: Bool = false
    @ViewState private var clusterGeneration: UInt64 = 0
    @ViewState private var clusterTask: Task<Void, Never>?

    public init(store: AppStore, leadingSafeInset: CGFloat = 0) {
        self.store = store
        self.leadingSafeInset = leadingSafeInset
    }

    public var body: some View {
        let entries = store.placesState.geotaggedItems
        let topPlaces = store.placesState.topPlaces

        ZStack(alignment: .top) {
            if entries.isEmpty {
                POTagsTheme.canvas(for: colorScheme)
                    .ignoresSafeArea()
                POTagsEmptyStateView(
                    symbol: "map",
                    title: "暂无含定位信息的照片"
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Map(position: $cameraPosition) {
                    ForEach(clusters) { cluster in
                        Annotation(cluster.placeTitle, coordinate: cluster.coordinate, anchor: .bottom) {
                            MapPhotoClusterPin(
                                cluster: cluster,
                                isSelected: selectedCluster?.id == cluster.id
                            ) {
                                handleClusterTap(cluster)
                            }
                        }
                        .annotationTitles(.hidden)
                    }
                }
                .mapStyle(mapStyleOption.mapStyle)
                .mapControls {
                    MapCompass()
                    MapScaleView()
                    MapZoomStepper()
                }
                .onMapCameraChange(frequency: .onEnd) { context in
                    currentRegion = context.region
                    rebuildClusters(entries: entries, region: context.region)
                }
                .ignoresSafeArea()
                .onAppear {
                    initializeMapIfNeeded(entries: entries)
                }
            }

            // 顶部单行横向浮栏：地点计数胶囊 + 横向快跳城市标签 + 地图切换控件
            HStack(spacing: 10) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("地点")
                        .font(POTagsTheme.fontTitle3)
                        .tracking(-0.3)
                    if !entries.isEmpty {
                        Text("\(entries.count) 项 · \(topPlaces.count) 个地区")
                            .font(POTagsTheme.fontFootnote)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 14)
                .frame(height: 36)
                .nativeLiquidGlassCapsule(interactive: false, clear: false)

                if !topPlaces.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(topPlaces.prefix(12), id: \.placeName) { place in
                                Button {
                                    flyToPlace(place, entries: entries)
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: "mappin.and.ellipse")
                                            .font(POTagsTheme.iconMicro)
                                        Text(place.placeName)
                                            .font(POTagsTheme.fontCaptionSemibold)
                                        Text("\(place.count)")
                                            .font(POTagsTheme.fontMicro)
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.horizontal, 11)
                                    .padding(.vertical, 6)
                                }
                                .buttonStyle(FloatingGlassControlButtonStyle(size: 32))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    Spacer()
                }

                if !entries.isEmpty {
                    LiquidGlassSegmentedControl(
                        options: Array(PhotoMapStyleOption.allCases),
                        selected: mapStyleOption,
                        height: 32,
                        horizontalPadding: 12,
                        label: { $0.rawValue },
                        onSelect: { mapStyleOption = $0 }
                    )

                    Button {
                        fitAllEntries(entries)
                    } label: {
                        Image(systemName: "scope")
                            .font(POTagsTheme.iconRegular)
                    }
                    .buttonStyle(FloatingGlassControlButtonStyle(size: 34))
                    .accessibilityLabel("显示全部地点")
                    .help("显示全部地点")
                }
            }
            .padding(.leading, 24 + leadingSafeInset)
            .padding(.trailing, 24)
            .padding(.top, 14)
            .padding(.bottom, 8)
            .background(
                ZStack(alignment: .top) {
                    ProgressiveTopEdgeBlur(height: 76)
                    TopBarWindowDragGuard().frame(height: 60)
                }
                .allowsHitTesting(false)
            )

            // 底部悬浮液态玻璃照片托盘（点击地图图钉或城市时展开）
            if let cluster = selectedCluster {
                VStack {
                    Spacer()
                    clusterPreviewTray(cluster)
                        .padding(.horizontal, 20)
                        .padding(.bottom, 18)
                }
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
        }
        .onChange(of: store.activeLibraryDbDir) { _, _ in
            clusterTask?.cancel(); clusterTask = nil; clusterGeneration &+= 1
            selectedCluster = nil; hasInitializedCamera = false; currentRegion = nil; clusters = []
        }
        .onDisappear { clusterTask?.cancel(); clusterTask = nil }
        .onChange(of: store.placesState.revision) { _, _ in
            if entries.isEmpty {
                selectedCluster = nil; hasInitializedCamera = false; currentRegion = nil; clusters = []
            } else if let region = currentRegion {
                rebuildClusters(entries: entries, region: region)
                if let sel = selectedCluster { selectedCluster = clusters.first { $0.id == sel.id } ?? sel.refreshed(from: entries) }
            } else { initializeMapIfNeeded(entries: entries) }
        }
        .animation(POTagsTheme.motion(POTagsTheme.springEmerge, reduceMotion: reduceMotion), value: selectedCluster?.id)
    }

    private func initializeMapIfNeeded(entries: [PhotoMapCluster.Entry]) {
        guard !entries.isEmpty, !hasInitializedCamera else { return }
        hasInitializedCamera = true
        let region = PhotoMapClusterEngine.boundingRegion(for: entries)
        currentRegion = region; cameraPosition = .region(region)
        rebuildClusters(entries: entries, region: region)
    }

    private func fitAllEntries(_ entries: [PhotoMapCluster.Entry]) {
        let region = PhotoMapClusterEngine.boundingRegion(for: entries)
        selectedCluster = nil
        withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) { cameraPosition = .region(region) }
        currentRegion = region; rebuildClusters(entries: entries, region: region)
    }

    private func flyToPlace(_ place: PlacesIndexState.PlaceSummary, entries: [PhotoMapCluster.Entry]) {
        let matched = entries.filter { entry in
            let raw = entry.asset.locationLabel ?? LocationGeoService.offlinePlaceName(latitude: entry.coord.latitude, longitude: entry.coord.longitude)
            return raw.map { LocationGeoService.shortPlaceName(from: $0) } == place.placeName
        }
        let targetRegion = matched.isEmpty
            ? MKCoordinateRegion(center: CLLocationCoordinate2D(latitude: place.center.latitude, longitude: place.center.longitude), span: MKCoordinateSpan(latitudeDelta: 0.25, longitudeDelta: 0.25))
            : PhotoMapClusterEngine.boundingRegion(for: matched)
        withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) { cameraPosition = .region(targetRegion) }
        currentRegion = targetRegion; rebuildClusters(entries: entries, region: targetRegion)
        if !matched.isEmpty {
            selectedCluster = PhotoMapCluster(id: "city-\(place.placeName)", coordinate: targetRegion.center, entries: matched, placeTitle: place.placeName, latSpan: targetRegion.span.latitudeDelta, lonSpan: targetRegion.span.longitudeDelta)
        }
    }

    private func handleClusterTap(_ cluster: PhotoMapCluster) {
        selectedCluster = cluster
        let curSpan = currentRegion?.span ?? MKCoordinateSpan(latitudeDelta: 10, longitudeDelta: 10)
        if cluster.count > 1 && max(cluster.latSpan, cluster.lonSpan) > curSpan.latitudeDelta * 0.14 {
            let nextRegion = MKCoordinateRegion(center: cluster.coordinate, span: MKCoordinateSpan(latitudeDelta: max(0.015, cluster.latSpan * 1.6), longitudeDelta: max(0.015, cluster.lonSpan * 1.6)))
            withAnimation(POTagsTheme.motion(POTagsTheme.springPage, reduceMotion: reduceMotion)) { cameraPosition = .region(nextRegion) }
        }
    }

    private func rebuildClusters(entries: [PhotoMapCluster.Entry], region: MKCoordinateRegion) {
        clusterGeneration &+= 1
        let gen = clusterGeneration
        clusterTask?.cancel(); clusterTask = nil
        if entries.count <= 1000 {
            clusters = PhotoMapClusterEngine.cluster(entries: entries, span: region.span, visibleRegion: region)
            return
        }
        let (cLat, cLon, dLat, dLon) = (region.center.latitude, region.center.longitude, region.span.latitudeDelta, region.span.longitudeDelta)
        clusterTask = Task {
            let box = await Task.detached(priority: .userInitiated) { () -> ClusterBatchBox in
                let r = MKCoordinateRegion(center: .init(latitude: cLat, longitude: cLon), span: .init(latitudeDelta: dLat, longitudeDelta: dLon))
                return ClusterBatchBox(clusters: PhotoMapClusterEngine.cluster(entries: entries, span: r.span, visibleRegion: r))
            }.value
            guard !Task.isCancelled, gen == clusterGeneration else { return }
            clusters = box.clusters
            if let sel = selectedCluster {
                selectedCluster = box.clusters.first { $0.id == sel.id } ?? sel.refreshed(from: entries)
            }
        }
    }

    private func clusterPreviewTray(_ cluster: PhotoMapCluster) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: "mappin.circle.fill")
                    .font(POTagsTheme.iconRegular)
                    .foregroundStyle(Color.accentColor)
                Text(cluster.placeTitle)
                    .font(POTagsTheme.fontBodyStrong)
                Text("共 \(cluster.count) 项")
                    .font(POTagsTheme.fontCaption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    store.openLocationInPhotoGrid(cluster.placeTitle)
                } label: {
                    Label("在照片墙查看", systemImage: "photo.on.rectangle")
                        .font(POTagsTheme.fontCaptionSemibold)
                }
                .buttonStyle(QuietSecondaryButtonStyle())

                Button {
                    selectedCluster = nil
                } label: {
                    Image(systemName: "xmark")
                        .font(POTagsTheme.iconSmall)
                }
                .buttonStyle(GhostIconButtonStyle(size: 28, filledBackground: true))
                .help("关闭地点预览")
            }

            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(cluster.entries.prefix(200)) { entry in
                        Button {
                            openClusterEntryInLightbox(entry)
                        } label: {
                            AsyncThumbnailView(
                                filePath: entry.filePath,
                                mediaKind: entry.asset.mediaKind,
                                isOnline: entry.asset.isOnline,
                                maxPixelSize: 220
                            )
                            .frame(width: 78, height: 78)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 8, fillWhenIdle: false))
                        .help(entry.asset.primaryFilename)
                    }
                    if cluster.entries.count > 200 {
                        Text("+ 还有 \(cluster.entries.count - 200) 张")
                            .font(POTagsTheme.fontCaptionSemibold).monospacedDigit().foregroundStyle(.secondary)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme).opacity(0.9)))
                    }
                }
            }
            .frame(height: 82)
        }
        .padding(14)
        .nativeLiquidGlassPanel(cornerRadius: 20)
    }

    private func openClusterEntryInLightbox(_ entry: PhotoMapCluster.Entry) {
        if store.assetIndexById[entry.asset.assetId] == nil {
            store.pendingLightboxAssetId = entry.asset.assetId
            store.selectDestination(.allPhotos)
        } else {
            store.openLightbox(assetId: entry.asset.assetId)
        }
    }
}

private struct ClusterBatchBox: @unchecked Sendable { let clusters: [PhotoMapCluster] }

/// Apple Photos 风格地图缩略图钉（实图缩略图 + 右上数量胶囊 + 悬停微弹）
private struct MapPhotoClusterPin: View {
    @Environment(\.colorScheme) private var colorScheme
    let cluster: PhotoMapCluster
    let isSelected: Bool
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 4) {
                ZStack(alignment: .topTrailing) {
                    AsyncThumbnailView(
                        filePath: cluster.cover.filePath,
                        mediaKind: cluster.cover.asset.mediaKind,
                        isOnline: cluster.cover.asset.isOnline,
                        maxPixelSize: 160
                    )
                    .frame(width: isSelected ? 60 : 52, height: isSelected ? 60 : 52)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isSelected ? Color.accentColor : Color.white.opacity(colorScheme == .dark ? 0.72 : 0.94),
                                lineWidth: isSelected ? 2.5 : 2.0
                            )
                    )

                    if cluster.count > 1 {
                        Text(cluster.count >= 1000 ? String(format: "%.1fk", Double(cluster.count) / 1000.0) : "\(cluster.count)")
                            .font(POTagsTheme.fontMicro)
                            .monospacedDigit()
                            .foregroundStyle(Color.white)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Capsule(style: .continuous).fill(Color.accentColor))
                            .offset(x: 7, y: -7)
                    }
                }

                Text(cluster.placeTitle)
                    .font(POTagsTheme.fontMicro)
                    .lineLimit(1)
                    .foregroundStyle(POTagsTheme.primaryText(for: colorScheme))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule(style: .continuous).fill(POTagsTheme.elevatedSurface(for: colorScheme).opacity(0.92)))
            }
        }
        .buttonStyle(SubtleCardButtonStyle(cornerRadius: 12, fillWhenIdle: false))
    }
}
