import SwiftUI
import POTagsCore

/// 检视器「人物与场景」卡片：
/// - 合照全量展示本图识别到的每一位人物（优先使用本图精确人脸裁剪框，点击直达人物详情）；
/// - 人物超过 1 位时在标题旁显示总人数，胶囊流式换行排版保持 Apple 极简清爽。
struct InspectorPeopleAndSceneCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var store: AppStore
    let asset: AssetSummary
    let personNames: [String]
    let sceneTags: [String]

    var body: some View {
        let peopleInAsset = resolvePeopleEntries()
        if !peopleInAsset.isEmpty || !sceneTags.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text(peopleInAsset.count > 1 ? "人物与场景 · \(peopleInAsset.count) 人" : "人物与场景")
                        .font(POTagsTheme.fontCaptionSemibold)
                        .foregroundStyle(.secondary)
                    Spacer()
                }

                VStack(alignment: .leading, spacing: 10) {
                    if !peopleInAsset.isEmpty {
                        let currentAssetPath = store.localFilePathMap[asset.assetId] ?? store.allFilePathMap[asset.assetId]
                        FlowLayout(spacing: 8) {
                            ForEach(peopleInAsset) { entry in
                                let avatarPath: String? = {
                                    if entry.faceRectInCurrentAsset != nil, let currentAssetPath {
                                        return currentAssetPath
                                    }
                                    return entry.person.flatMap { store.allFilePathMap[$0.coverAssetId] }
                                }()
                                let avatarRect = entry.faceRectInCurrentAsset ?? entry.person?.coverFaceRect

                                Button {
                                    if let person = entry.person {
                                        store.selectDestination(.person(person.personId))
                                    }
                                } label: {
                                    HStack(spacing: 6) {
                                        if let avatarPath {
                                            AsyncThumbnailView(
                                                filePath: avatarPath,
                                                mediaKind: .photo,
                                                isOnline: true,
                                                maxPixelSize: 96,
                                                faceRect: avatarRect
                                            )
                                            .frame(width: 24, height: 24)
                                            .clipShape(Circle())
                                        } else {
                                            Image(systemName: "person.fill")
                                                .font(POTagsTheme.iconMicro)
                                                .frame(width: 24, height: 24)
                                        }
                                        Text(entry.name)
                                            .font(POTagsTheme.fontFootnoteMedium)
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(.primary)
                                    .padding(.leading, 4)
                                    .padding(.trailing, 11)
                                    .padding(.vertical, 4)
                                }
                                .buttonStyle(SubtleCardButtonStyle(cornerRadius: 999))
                                .disabled(entry.person == nil)
                            }
                        }
                    }

                    if !sceneTags.isEmpty {
                        Text(sceneTags.joined(separator: " · "))
                            .font(POTagsTheme.fontSubheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(inspectorCardBackdrop(colorScheme: colorScheme))
            }
        }
    }

    private struct PersonChipEntry: Identifiable {
        let id: String
        let name: String
        let person: PersonCluster?
        let faceRectInCurrentAsset: FaceNormalizedRect?
    }

    /// 合并本图匹配到的全部 `store.people` 簇与信号人名，按合照从左到右位置排序
    private func resolvePeopleEntries() -> [PersonChipEntry] {
        var entries: [PersonChipEntry] = []
        var seenPersonIds: Set<String> = []
        var seenNames: Set<String> = []

        // 1. 优先收集所有包含本张照片的真实人物簇（带精确人脸框，按画面从左到右排列）
        let matchedClusters = store.people
            .filter { $0.assetIds.contains(asset.assetId) || $0.faceRectsByAssetId[asset.assetId] != nil }
            .sorted { lhs, rhs in
                let lx = lhs.faceRectsByAssetId[asset.assetId]?.x ?? 1.0
                let rx = rhs.faceRectsByAssetId[asset.assetId]?.x ?? 1.0
                if abs(lx - rx) > 0.01 { return lx < rx }
                return lhs.photoCount > rhs.photoCount
            }

        for cluster in matchedClusters {
            seenPersonIds.insert(cluster.personId)
            seenNames.insert(cluster.name)
            entries.append(
                PersonChipEntry(
                    id: cluster.personId,
                    name: cluster.name,
                    person: cluster,
                    faceRectInCurrentAsset: cluster.faceRectsByAssetId[asset.assetId]
                )
            )
        }

        // 2. 补充来自后端 `face_summary` / `person_tag` 但尚未在本地簇中出现的人物名
        let peopleByName = Dictionary(store.people.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        for name in personNames where !seenNames.contains(name) {
            let person = peopleByName[name]
            if let pid = person?.personId, !seenPersonIds.insert(pid).inserted { continue }
            seenNames.insert(name)
            entries.append(
                PersonChipEntry(
                    id: person?.personId ?? "name-\(name)",
                    name: name,
                    person: person,
                    faceRectInCurrentAsset: person?.faceRectsByAssetId[asset.assetId]
                )
            )
        }

        return entries
    }
}
