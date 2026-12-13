import SwiftUI
import POTagsCore

/// 「个人收藏」视图顶部的已收藏人物横向栏：
/// - 展示已收藏的人物圆形头像、姓名与照片数量；
/// - 点击头像直达该人物照片墙，点击角标红心或右键菜单即可随时取消收藏。
struct FavoritePeopleStripView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var store: AppStore

    var body: some View {
        let favPeople = store.favoritePeople
        if !favPeople.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text("收藏的人物")
                        .font(POTagsTheme.fontTitle3)
                        .foregroundStyle(.primary)
                    Text("\(favPeople.count)")
                        .font(POTagsTheme.fontFootnoteMedium)
                        .monospacedDigit()
                        .foregroundStyle(POTagsTheme.secondaryText(for: colorScheme))
                }
                .padding(.horizontal, 12)

                ScrollView(.horizontal) {
                    HStack(spacing: 18) {
                        ForEach(favPeople) { person in
                            FavoritePersonTile(
                                person: person,
                                coverFilePath: store.allFilePathMap[person.coverAssetId],
                                onOpen: { store.selectDestination(.person(person.personId)) },
                                onUnfavorite: { Task { await store.togglePersonFavorite(personId: person.personId) } }
                            )
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 4)
                }
                .scrollIndicators(.never)
                .animation(POTagsTheme.motion(POTagsTheme.springSelect, reduceMotion: reduceMotion), value: favPeople.map(\.personId))
            }
            .padding(.bottom, store.gridItems.isEmpty ? 0 : 18)
        }
    }
}

private struct FavoritePersonTile: View {
    let person: PersonCluster
    let coverFilePath: String?
    let onOpen: () -> Void
    let onUnfavorite: () -> Void
    @ViewState private var isHovered: Bool = false

    var body: some View {
        VStack(spacing: 7) {
            ZStack(alignment: .bottomTrailing) {
                PersonAvatarCircle(
                    coverFilePath: coverFilePath,
                    isCoverOnline: coverFilePath != nil,
                    faceRect: person.coverFaceRect,
                    isHighlighted: isHovered,
                    isMergeTarget: false
                )
                .frame(width: 92, height: 92)
                .contentShape(Circle())
                .onTapGesture(perform: onOpen)

                Button(action: onUnfavorite) {
                    Image(systemName: "heart.fill")
                        .font(POTagsTheme.iconMicro)
                        .foregroundStyle(Color.red)
                }
                .buttonStyle(GhostIconButtonStyle(size: 24, filledBackground: true))
                .help("取消收藏「\(person.name)」")
            }

            VStack(spacing: 1) {
                Text(person.name)
                    .font(POTagsTheme.fontSubheadlineMedium)
                    .lineLimit(1)
                Text("\(person.photoCount) 张")
                    .font(POTagsTheme.fontCaption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(width: 96)
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            Button("查看照片", action: onOpen)
            Button("取消收藏人物", action: onUnfavorite)
        }
    }
}
