import SwiftUI
import POTagsCore

/// 照片墙各入口的语义化空状态视图：
/// - 仅在「全部照片」本身为空时引导用户添加照片文件夹；
/// - 个人收藏、智能分类、自定义相簿、人物详情与搜索筛选均按各自场景呈现准确引导。
struct PhotoGridEmptyStateView: View {
    @Bindable var store: AppStore
    let onBackFromPerson: (() -> Void)?

    var body: some View {
        if store.isInitialScanning {
            POTagsEmptyStateView(
                symbol: "sparkle.magnifyingglass",
                title: "正在扫描媒体目录…",
                subtitle: store.scanFoundPhotos + store.scanFoundVideos > 0
                    ? "已发现 \(store.scanFoundPhotos) 张照片 · \(store.scanFoundVideos) 个视频，发现后立即呈现，无需等待。"
                    : "正在按最新拍摄优先读取目录，首批照片将很快出现。"
            )
        } else if !store.searchText.isEmpty || store.gridFilter.isActive {
            let scopeBanner = store.activeSearchScopeBannerLabel
            POTagsEmptyStateView(
                symbol: "magnifyingglass",
                title: !store.searchText.isEmpty ? "未找到匹配照片" : "当前筛选下暂无照片",
                subtitle: scopeBanner != nil
                    ? "当前已限定在\(scopeBanner!)内搜索，可一键切换至全部图库查找。"
                    : "清除搜索或重置筛选条件以查看全部内容。",
                primaryActionTitle: scopeBanner != nil ? "搜索全部图库" : "重置筛选",
                primaryAction: {
                    if scopeBanner != nil {
                        store.switchToFullLibrarySearch()
                    } else {
                        withAnimation(POTagsTheme.springSelect) {
                            store.searchText = ""
                            store.searchHighlightState.clearMatches()
                            store.gridFilter.reset()
                        }
                        store.triggerAssetsRefresh()
                    }
                },
                secondaryActionTitle: scopeBanner != nil ? "清空搜索" : nil,
                secondaryAction: scopeBanner != nil ? {
                    withAnimation(POTagsTheme.springSelect) {
                        store.searchText = ""
                        store.searchHighlightState.clearMatches()
                        store.gridFilter.reset()
                    }
                    store.triggerAssetsRefresh()
                } : nil
            )
        } else if store.selection == .album("smart-favorites") {
            POTagsEmptyStateView(
                symbol: "heart",
                title: "暂无个人收藏",
                subtitle: "点击照片或人物上的爱心图标，即可将喜欢的内容收藏到这里。",
                primaryActionTitle: "前往全部照片",
                primaryAction: { store.selectDestination(.allPhotos) },
                secondaryActionTitle: store.people.isEmpty ? nil : "前往人物",
                secondaryAction: store.people.isEmpty ? nil : { store.selectDestination(.people) }
            )
        } else if store.isViewingUserAlbum {
            POTagsEmptyStateView(
                symbol: "photo.stack",
                title: "相簿暂无照片",
                subtitle: "可将照片拖拽到左侧相簿，或右键添加到相簿。",
                primaryActionTitle: "前往全部照片",
                primaryAction: { store.selectDestination(.allPhotos) }
            )
        } else if case .person = store.selection {
            POTagsEmptyStateView(
                symbol: "person.crop.circle",
                title: "暂无该人物照片",
                primaryActionTitle: "返回人物",
                primaryAction: { onBackFromPerson?() }
            )
        } else if case .album(let smartId) = store.selection {
            smartAlbumEmptyState(for: smartId)
        } else {
            POTagsEmptyStateView(
                symbol: "photo.on.rectangle",
                title: "暂无照片",
                subtitle: "添加一个本地照片文件夹，POTags 将以严格只读方式为你建立索引。",
                primaryActionTitle: "添加照片文件夹",
                primaryAction: {
                    if let picked = POTagsFormatters.pickDirectory(title: "添加文件夹") {
                        Task { await store.mountNewReadOnlyDirectory(path: picked) }
                    }
                }
            )
        }
    }

    @ViewBuilder
    private func smartAlbumEmptyState(for smartId: String) -> some View {
        let info: (symbol: String, title: String, subtitle: String) = {
            switch smartId {
            case "smart-photos":
                return ("photo", "暂无照片", "当前图库中没有静态照片。")
            case "smart-videos":
                return ("video", "暂无视频", "当前图库中没有视频文件。")
            case "smart-recent":
                return ("clock", "暂无最近导入项目", "新导入的照片和视频会显示在这里。")
            case "smart-camera":
                return ("camera", "暂无相机拍摄照片", "包含相机拍摄信息或 C2PA 凭证的照片会归类于此。")
            case "smart-ai-generated":
                return ("sparkles", "暂无 AI 生成或辅助内容", "识别到明确 AI 生成或 AI 辅助后期标识的图片会归类于此。")
            case "smart-has-ocr":
                return ("text.viewfinder", "暂无含文字照片", "后台文字识别完成后，含可检索文字的照片会自动出现在这里。")
            case "smart-duplicates":
                return ("square.on.square", "暂无重复照片", "本地感知哈希分析完成后，重复或高度相似的连拍照片会自动归组于此。")
            case "smart-blurry":
                return ("aqi.medium", "暂无模糊照片", "画质检测未发现明显失焦或手抖拖影的照片。")
            case "smart-qrcodes":
                return ("qrcode", "暂无二维码照片", "本地 Apple Vision 自动识别到包含二维码的照片会归类于此。")
            case "smart-documents-receipts":
                return ("doc.text.viewfinder", "暂无票据与证件", "基于精准文字结构识别到的发票、小票、车票机票、证件与合同会自动聚合于此。")
            case "smart-privacy-review":
                return ("lock.shield", "暂无待检私密建议", "当前图库未检测到待复核的敏感证件或疑似私密画面。")
            case "smart-offline":
                return ("externaldrive.badge.minus", "暂无离线项目", "当前所有关联的照片文件夹均已在线连接。")
            default:
                return ("photo.on.rectangle", "当前分类暂无项目", "返回全部照片查看图库中的全部内容。")
            }
        }()

        POTagsEmptyStateView(
            symbol: info.symbol,
            title: info.title,
            subtitle: info.subtitle,
            primaryActionTitle: "前往全部照片",
            primaryAction: { store.selectDestination(.allPhotos) }
        )
    }
}
