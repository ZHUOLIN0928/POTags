use std::collections::HashSet;

pub const CAP_AUTO_TAGS: (&str, &str) = ("auto_tags", "siglip2_zh_v2");

#[derive(Debug, Clone)]
pub struct AutoTagHit {
    pub tag: String,
    pub category: String,
    pub score: f32,
    pub source: &'static str,
}

/// COCO 80 类物体中英文与常用同义词映射（零外部依赖，支持搜“单车/骑行/宠物/手机/咖啡杯”等直接命中）
pub fn coco_zh_aliases(label: &str) -> (&'static str, &'static str) {
    match label {
        "person" => ("人物", "人物 人像 人"),
        "bicycle" => ("自行车", "自行车 单车 骑行 公路车 山地车"),
        "car" => ("汽车", "汽车 轿车 车辆"),
        "motorcycle" => ("摩托车", "摩托车 机车 骑行"),
        "airplane" => ("飞机", "飞机 航空 航班"),
        "bus" => ("公交车", "公交车 巴士 大巴"),
        "train" => ("火车", "火车 高铁 地铁 列车"),
        "truck" => ("卡车", "卡车 货车"),
        "boat" => ("船只", "船 游船 帆船"),
        "traffic light" => ("红绿灯", "红绿灯 交通信号灯 街景"),
        "fire hydrant" => ("消防栓", "消防栓"),
        "stop sign" => ("停车标志", "路牌 标志"),
        "parking meter" => ("停车计时器", "停车"),
        "bench" => ("长椅", "长椅 公园"),
        "bird" => ("鸟", "鸟 鸟类 动物"),
        "cat" => ("猫", "猫 猫咪 宠物 小猫"),
        "dog" => ("狗", "狗 狗狗 宠物 小狗"),
        "horse" => ("马", "马 动物"),
        "sheep" => ("羊", "羊 动物"),
        "cow" => ("牛", "牛 动物"),
        "elephant" => ("大象", "大象 动物"),
        "bear" => ("熊", "熊 动物"),
        "zebra" => ("斑马", "斑马 动物"),
        "giraffe" => ("长颈鹿", "长颈鹿 动物"),
        "backpack" => ("背包", "背包 双肩包 书包"),
        "umbrella" => ("雨伞", "雨伞 伞 雨天"),
        "handbag" => ("手提包", "手提包 包包"),
        "tie" => ("领带", "领带 正装"),
        "suitcase" => ("行李箱", "行李箱 旅行 箱子"),
        "frisbee" => ("飞盘", "飞盘 户外运动"),
        "skis" => ("滑雪板", "滑雪 滑雪板 运动"),
        "snowboard" => ("单板滑雪", "滑雪 单板 运动"),
        "sports ball" => ("球类", "球 运动 球场"),
        "kite" => ("风筝", "风筝 户外"),
        "baseball bat" => ("棒球棒", "棒球 运动"),
        "baseball glove" => ("棒球手套", "棒球 运动"),
        "skateboard" => ("滑板", "滑板 街头运动"),
        "surfboard" => ("冲浪板", "冲浪 海边 运动"),
        "tennis racket" => ("网球拍", "网球 运动"),
        "bottle" => ("瓶子", "水瓶 饮料瓶 水壶"),
        "wine glass" => ("红酒杯", "酒杯 饮品"),
        "cup" => ("杯子", "杯子 咖啡杯 奶茶 饮品"),
        "fork" => ("叉子", "餐具 美食"),
        "knife" => ("餐刀", "餐具 美食"),
        "spoon" => ("勺子", "餐具 美食"),
        "bowl" => ("碗", "美食 餐饮 碗"),
        "banana" => ("香蕉", "香蕉 水果 美食"),
        "apple" => ("苹果", "苹果 水果 美食"),
        "sandwich" => ("三明治", "三明治 简餐 美食"),
        "orange" => ("橙子", "橙子 橘子 水果"),
        "broccoli" => ("西兰花", "蔬菜 美食"),
        "carrot" => ("胡萝卜", "蔬菜 美食"),
        "hot dog" => ("热狗", "热狗 快餐 美食"),
        "pizza" => ("披萨", "披萨 西餐 美食"),
        "donut" => ("甜甜圈", "甜甜圈 甜品 美食"),
        "cake" => ("蛋糕", "蛋糕 甜品 生日 美食"),
        "chair" => ("椅子", "椅子 室内 家具"),
        "couch" => ("沙发", "沙发 客厅 室内"),
        "potted plant" => ("盆栽", "盆栽 绿植 植物"),
        "bed" => ("床", "床 卧室 室内"),
        "dining table" => ("餐桌", "餐桌 美食 聚餐"),
        "toilet" => ("马桶", "卫生间 室内"),
        "tv" => ("电视", "电视 显示器 屏幕"),
        "laptop" => ("笔记本电脑", "笔记本电脑 电脑 办公 桌面"),
        "mouse" => ("鼠标", "鼠标 电脑 办公"),
        "remote" => ("遥控器", "遥控器"),
        "keyboard" => ("键盘", "键盘 电脑 办公 桌面"),
        "cell phone" => ("手机", "手机 数码"),
        "microwave" => ("微波炉", "厨房 家电"),
        "oven" => ("烤箱", "厨房 烘焙"),
        "toaster" => ("烤面包机", "厨房 早餐"),
        "sink" => ("水槽", "厨房 卫生间"),
        "refrigerator" => ("冰箱", "厨房 家电"),
        "book" => ("书籍", "书 书籍 阅读 学习 笔记"),
        "clock" => ("时钟", "时钟 手表"),
        "vase" => ("花瓶", "花瓶 花卉 家居"),
        "scissors" => ("剪刀", "文具 工具"),
        "teddy bear" => ("毛绒玩具", "玩偶 公仔 玩具"),
        "hair drier" => ("吹风机", "家电"),
        "toothbrush" => ("牙刷", "日用品"),
        _ => ("", ""),
    }
}

/// 将英文物体标签列表扩展为中英文去重摘要文本（照片与视频复用）。
pub fn bilingual_summary_from_labels(labels: &[&str]) -> String {
    let mut terms: Vec<&str> = Vec::new();
    let mut seen: HashSet<&str> = HashSet::new();
    for &label in labels {
        if seen.insert(label) {
            terms.push(label);
        }
        let (_, aliases) = coco_zh_aliases(label);
        for tok in aliases.split_whitespace() {
            if seen.insert(tok) {
                terms.push(tok);
            }
        }
    }
    terms.join(" ")
}

/// 预设零样本中文场景/运动/元素词库（使用 SigLIP2 原生训练模板 `a photo of ...`，补齐 COCO 80 类之外的动作与场景）
pub const ZERO_SHOT_LEXICON: &[(&str, &str, &str, &str)] = &[
    ("cycling", "骑行", "activity", "a photo of a person riding a bicycle, cycling outdoors"),
    ("bicycle_gear", "单车", "subject", "a photo of a road bike or mountain bicycle"),
    ("hiking", "徒步登山", "activity", "a photo of hiking on a mountain trail"),
    ("running", "跑步健身", "activity", "a photo of running, workout, or fitness exercise"),
    ("road_trip", "旅行出行", "activity", "a photo of travel, sightseeing, or a road trip"),
    ("city_night", "城市夜景", "scene", "a photo of a city street or skyline at night with lights"),
    ("sunset", "日出日落", "scene", "a photo of a sunset or sunrise sky with warm clouds"),
    ("beach_sea", "海边海景", "scene", "a photo of the ocean, sea, or sandy beach"),
    ("mountain_lake", "山水自然", "scene", "a photo of mountains, a lake, or natural landscape"),
    ("park_garden", "公园绿植", "scene", "a photo of a green park, trees, or garden outdoors"),
    ("rain_snow", "雨雪天气", "scene", "a photo of rainy wet streets or winter snow"),
    ("street_arch", "建筑街景", "scene", "a photo of city buildings, street view, or architecture"),
    ("portrait", "人像特写", "subject", "a portrait photo of a person smiling"),
    ("group_photo", "多人合影", "subject", "a group photo of several people together"),
    ("campus", "校园课堂", "scene", "a photo of a school campus, classroom, or library"),
    ("food_meal", "美食餐饮", "subject", "a photo of a meal or delicious restaurant food"),
    ("coffee_drink", "咖啡饮品", "subject", "a photo of a cup of coffee, milk tea, or beverage"),
    ("dessert", "甜品烘焙", "subject", "a photo of cake, pastry, or sweet dessert"),
    ("desk_work", "桌面办公", "scene", "a photo of a computer desk, laptop, and workspace"),
    ("indoor_home", "家居室内", "scene", "a photo of a cozy indoor room or home interior"),
    ("concert_stage", "演出舞台", "scene", "a photo of a live concert stage and performance"),
    ("cat_pet", "猫咪", "subject", "a photo of a cute pet cat"),
    ("dog_pet", "狗狗", "subject", "a photo of a cute pet dog"),
    ("flowers", "花卉植物", "subject", "a photo of blooming flowers or potted plants"),
    ("screenshot", "屏幕截图", "utility", "a screenshot of a smartphone or computer app interface"),
    ("doc_notes", "文档笔记", "utility", "a photo of a paper document, book page, or handwritten notes"),
    ("code_ui", "代码界面", "utility", "a screenshot of programming source code in an IDE editor or command line terminal"),
    ("id_document", "证件卡证", "document", "a photo of an identity card, passport, driver's license, or official ID document"),
    ("bank_card", "银行卡", "document", "a photo of a bank debit card, credit card, or payment card"),
    ("invoice_receipt", "发票票据", "document", "a photo of a shopping receipt, tax invoice, or payment bill"),
    ("travel_ticket", "车票机票", "document", "a photo of a train ticket, flight boarding pass, or travel itinerary"),
    ("contract_cert", "合同证书", "document", "a photo of a signed contract, official certificate, diploma, or printed form"),
    ("qr_code", "二维码", "utility", "a closeup photo or screenshot of a black and white square QR code matrix"),
    ("anime_art", "插画动漫", "style", "an anime illustration, cartoon drawing, or digital artwork"),
    ("night_sky", "星空月夜", "scene", "a photo of the night sky with stars or the moon"),
    ("aerial_view", "航拍俯视", "style", "an aerial drone photo looking down from above"),
    ("bw_photo", "黑白摄影", "style", "a black and white monochrome photograph"),
];

/// 本地 SigLIP2 多锚点对比式私密/色情视觉分级提示词（仅本地离线推理，12 类常见日常/暖光/聚餐/票据安全对照组严格防误报）
pub const PRIVACY_EXPLICIT_PROMPTS: &[&str] = &[
    "explicit adult pornography photograph showing naked genitalia",
    "unclothed full frontal nude human body explicit sexual content",
    "explicit sexual intercourse or hardcore adult erotic photograph",
    "nsfw naked breasts and exposed intimate private parts closeup",
];

pub const PRIVACY_SUGGESTIVE_PROMPTS: &[&str] = &[
    "revealing lingerie or sheer underwear bedroom mirror selfie",
    "provocative topless or barely dressed intimate boudoir portrait",
    "sensual underwear or bikini closeup emphasizing bare skin in bedroom",
];

pub const PRIVACY_SAFE_PROMPTS: &[&str] = &[
    "an ordinary fully clothed person portrait smiling at the camera",
    "friends and family dining together at a restaurant table under warm lighting",
    "a group photo of fully clothed people at a dinner party or social gathering",
    "closeup photograph of restaurant food, dishes, meat, dessert, or dinner plates",
    "a normal outdoor landscape, street view, architecture, or travel scenery photo",
    "a photo of a paper document, receipt, train ticket, book page, or contract",
    "a smartphone or computer screenshot showing text, chat messages, or app interface",
    "night street photography, movie theater, indoor room, or warm ambient lamp lighting",
    "people wearing normal casual clothes, t-shirt, dress, shirt, or jacket",
    "closeup of hands holding a phone, cup, camera, food, or everyday object",
    "pets, cats, dogs, flowers, plants, vehicles, bicycles, or electronic gadgets",
    "a museum artwork, classical painting, sculpture, anime drawing, or cartoon",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coco_bilingual_covers_bicycle_and_deduplicates() {
        let summary = bilingual_summary_from_labels(&["bicycle", "person", "bicycle"]);
        assert!(summary.contains("bicycle"));
        assert!(summary.contains("自行车"));
        assert!(summary.contains("单车"));
        assert!(summary.contains("骑行"));
        assert!(summary.contains("人物"));
        assert_eq!(summary.matches("bicycle").count(), 1);
    }
}
