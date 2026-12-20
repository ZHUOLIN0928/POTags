import Foundation
import POTagsCore

public enum SearchMatchedBadge: Hashable, Sendable {
    case livePhoto
    case video
    case raw
    case ai
    case favorite
    case ocrText
    case person
    case object
    case semantic
    case offline
    case metadata
}

public struct SearchMatchedFace: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let normalizedRect: FaceNormalizedRect

    public init(id: String, name: String, normalizedRect: FaceNormalizedRect) {
        self.id = id
        self.name = name
        self.normalizedRect = normalizedRect
    }
}

public struct SearchMatchedObject: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let confidence: Double
    public let normalizedRect: FaceNormalizedRect

    public init(id: String, label: String, confidence: Double, normalizedRect: FaceNormalizedRect) {
        self.id = id
        self.label = label
        self.confidence = confidence
        self.normalizedRect = normalizedRect
    }
}

public struct AssetSearchMatch: Equatable, Sendable {
    public let query: String
    public let matchedTextBlocks: [VisionTextBlock]
    public let matchedFaces: [SearchMatchedFace]
    public let matchedObjects: [SearchMatchedObject]
    public let matchedBadges: Set<SearchMatchedBadge>
    public let highlightPillText: String?

    public init(
        query: String,
        matchedTextBlocks: [VisionTextBlock],
        matchedFaces: [SearchMatchedFace],
        matchedObjects: [SearchMatchedObject] = [],
        matchedBadges: Set<SearchMatchedBadge>,
        highlightPillText: String?
    ) {
        self.query = query
        self.matchedTextBlocks = matchedTextBlocks
        self.matchedFaces = matchedFaces
        self.matchedObjects = matchedObjects
        self.matchedBadges = matchedBadges
        self.highlightPillText = highlightPillText
    }

    public var hasVisualHighlights: Bool {
        !matchedTextBlocks.isEmpty || !matchedFaces.isEmpty || !matchedObjects.isEmpty || !matchedBadges.isEmpty
    }
}

public enum SearchScope: String, CaseIterable, Identifiable, Sendable {
    case all = "全部"
    case semantic = "语义"
    case text = "文字"
    case filename = "文件名"
    case people = "人物"
    case object = "物体"

    public var id: String { rawValue }
}

/// 隔离的搜索高亮状态（网格角标黄色标记 + 大图文本/人脸精确坐标黄色高亮 + 范围筛选）
@MainActor
@Observable
public final class SearchHighlightState {
    public var activeQuery: String = ""
    public var scope: SearchScope = .all
    public var matchesByAssetId: [String: AssetSearchMatch] = [:]
    public var isOverlayVisible: Bool = true
    public var isDeepSearching: Bool = false
    public var revision: Int = 0
    public var inspectorFocusSectionId: String? = nil
    public var inspectorFocusNonce: Int = 0
    public static let maxOCRBlocksCacheCount = 512

    @ObservationIgnored public var ocrBlocksByAssetId: [String: [VisionTextBlock]] = [:]
    @ObservationIgnored private var ocrBlocksOrder: [String] = []
    @ObservationIgnored public var semanticMatchedAssetIds: Set<String> = []
    @ObservationIgnored public var matchMetaByAssetId: [String: SearchMatchMeta] = [:]

    public init() {}

    public func match(for assetId: String) -> AssetSearchMatch? {
        guard !activeQuery.isEmpty else { return nil }
        return matchesByAssetId[assetId]
    }

    public func cacheOCRBlocks(_ blocks: [VisionTextBlock], for assetId: String) {
        if ocrBlocksByAssetId.isEmpty && !ocrBlocksOrder.isEmpty {
            ocrBlocksOrder.removeAll(keepingCapacity: true)
        }
        if ocrBlocksByAssetId[assetId] != nil, let idx = ocrBlocksOrder.firstIndex(of: assetId) {
            ocrBlocksOrder.remove(at: idx)
        }
        ocrBlocksByAssetId[assetId] = blocks
        ocrBlocksOrder.append(assetId)
        while ocrBlocksOrder.count > Self.maxOCRBlocksCacheCount {
            let evicted = ocrBlocksOrder.removeFirst()
            ocrBlocksByAssetId.removeValue(forKey: evicted)
        }
    }

    public func requestInspectorFocus(sectionId: String) {
        inspectorFocusSectionId = sectionId
        inspectorFocusNonce &+= 1
    }

    public func clearMatches() {
        activeQuery = ""
        isDeepSearching = false
        inspectorFocusSectionId = nil
        semanticMatchedAssetIds.removeAll()
        matchMetaByAssetId.removeAll()
        if !matchesByAssetId.isEmpty {
            matchesByAssetId.removeAll()
            revision &+= 1
        }
    }
}

/// COCO 80 类中英文别名映射（从状态机主文件抽离以保持模块轻量）
enum SearchObjectAliases {
    static func primaryChineseName(for label: String) -> String? {
        table[label.lowercased()]?.first
    }

    static func matches(_ label: String, lowerQuery lower: String) -> Bool {
        let lowerLabel = label.lowercased()
        if lowerLabel.contains(lower) { return true }
        if let aliases = table[lowerLabel] {
            for alias in aliases where alias == lower || alias.contains(lower) || (alias.count >= 2 && lower.contains(alias)) {
                return true
            }
        }
        return false
    }

    private static let table: [String: [String]] = [
        "person": ["人物", "行人", "人像"],
        "bicycle": ["自行车", "单车", "脚踏车"],
        "car": ["汽车", "小汽车", "轿车", "车辆"],
        "motorcycle": ["摩托车", "机车"],
        "airplane": ["飞机", "客机", "航班"],
        "bus": ["公交车", "巴士", "大巴", "公共汽车"],
        "train": ["火车", "列车", "高铁", "动车"],
        "truck": ["卡车", "货车"],
        "boat": ["小船", "轮船", "游艇", "船只"],
        "traffic light": ["红绿灯", "交通灯", "信号灯"],
        "fire hydrant": ["消防栓", "消火栓"],
        "stop sign": ["停车标志", "路牌"],
        "parking meter": ["停车计时器"],
        "bench": ["长椅", "板凳"],
        "bird": ["小鸟", "飞鸟", "鸟类"],
        "cat": ["猫", "猫咪", "小猫", "喵星人"],
        "dog": ["狗", "狗狗", "小狗", "宠物犬"],
        "horse": ["骏马", "马匹"],
        "sheep": ["绵羊", "山羊"],
        "cow": ["奶牛", "黄牛"],
        "elephant": ["大象"],
        "bear": ["黑熊", "棕熊", "熊"],
        "zebra": ["斑马"],
        "giraffe": ["长颈鹿"],
        "backpack": ["背包", "双肩包", "书包"],
        "umbrella": ["雨伞", "阳伞"],
        "handbag": ["手提包", "手袋", "包包"],
        "tie": ["领带"],
        "suitcase": ["行李箱", "拉杆箱"],
        "frisbee": ["飞盘"],
        "skis": ["滑雪板", "双板"],
        "snowboard": ["单板滑雪", "滑雪板"],
        "sports ball": ["球", "足球", "篮球", "排球"],
        "kite": ["风筝"],
        "baseball bat": ["棒球棒"],
        "baseball glove": ["棒球手套"],
        "skateboard": ["滑板"],
        "surfboard": ["冲浪板"],
        "tennis racket": ["网球拍"],
        "bottle": ["瓶子", "水瓶", "酒瓶", "饮料瓶"],
        "wine glass": ["红酒杯", "高脚杯", "酒杯"],
        "cup": ["杯子", "水杯", "咖啡杯", "茶杯"],
        "fork": ["叉子", "餐叉"],
        "knife": ["餐刀", "水果刀"],
        "spoon": ["勺子", "汤匙"],
        "bowl": ["饭碗", "碗"],
        "banana": ["香蕉"],
        "apple": ["苹果"],
        "sandwich": ["三明治"],
        "orange": ["橙子", "橘子", "柑橘"],
        "broccoli": ["西兰花"],
        "carrot": ["胡萝卜"],
        "hot dog": ["热狗"],
        "pizza": ["披萨", "比萨"],
        "donut": ["甜甜圈"],
        "cake": ["蛋糕", "甜点"],
        "chair": ["椅子", "座椅"],
        "couch": ["沙发"],
        "potted plant": ["盆栽", "绿植", "植物", "花盆"],
        "bed": ["床铺", "床"],
        "dining table": ["餐桌", "桌子"],
        "toilet": ["马桶", "坐便器"],
        "tv": ["电视", "电视机", "显示器", "屏幕"],
        "laptop": ["笔记本", "笔记本电脑", "电脑", "macbook"],
        "mouse": ["鼠标"],
        "remote": ["遥控器"],
        "keyboard": ["键盘"],
        "cell phone": ["手机", "电话", "iphone"],
        "microwave": ["微波炉"],
        "oven": ["烤箱"],
        "toaster": ["烤面包机", "吐司机"],
        "sink": ["洗手池", "水槽", "水池"],
        "refrigerator": ["冰箱"],
        "book": ["书籍", "图书", "书本"],
        "clock": ["时钟", "钟表", "挂钟"],
        "vase": ["花瓶"],
        "scissors": ["剪刀"],
        "teddy bear": ["泰迪熊", "毛绒玩具", "玩偶"],
        "hair drier": ["吹风机"],
        "toothbrush": ["牙刷"]
    ]
}
