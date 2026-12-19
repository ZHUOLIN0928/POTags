# Changelog

All notable changes to **POTags v2** are documented in this file.

## [2026-12-19] — 架构统一、120Hz 交互升级与多模态管线加固

### 1. 架构与存储引擎（Rust `potagsd` + SQLite）
- **前后端单一事实来源统一**：将默认图库启动、新建、切换及索引主路径统一收口至 Rust `potagsd`（Unix Domain Socket JSON-RPC），补齐 `primary_abs_path` 零冗余预览路径与真实进度对账，消除双轨状态分裂与虚高任务总数。
- **外置盘挂载、卸载与清空索引加固**：
  - 修复移盘/拆根并发写回触发的 SQLite `FK 787` 竞态与残留僵尸任务；
  - 强化 ExFAT 外置卷 `statfs` 卷标识别与 Layer-2 增量缓存复用，减少重复全盘重算；
  - 新增 `library.clear_index` 一键清空索引能力；移除最后一个监控目录或清空索引时立即中断在途扫描与后台任务，并在设置页提供非阻塞乐观挂载/移除体验。
- **多模态推理管线修复**：
  - **SigLIP2 CoreML → CPU 自动回退**：新增按需加载且受空闲 TTL 管理的 `VISION_CPU_SLOT`；当 CoreML FP16 推理在高对比度图片上溢出产生 `NaN/Inf` 时，自动仅对失败样本回退 CPU INT8 补算，显著降低批量失败率。
  - 修复 `jobs.reanalyze("face_cluster")` SQLite `CHECK` 约束冲突、视频时间轴与语音 ASR/OCR 稳定性、人物连续编号命名（`人物 1`、`人物 2`…）以及 `albums.list` / `people.list` 的联机计数一致性。

### 2. 图库浏览、QuickLook 与视频交互（SwiftUI + Metal）
- **空格键圆角卡片 QuickLook**：支持短按锁定 / 长按松手自动关闭，优先响应鼠标当前悬停照片（未悬停时回退选中项）；背景暗色遮罩与卡片弹出动画彻底解耦；新增内联视频自动播放预览（`QuickLookInlineVideoPlayer`）。
- **原生 Metal 无界沉浸缩放与 Hero 过渡**：单击就地放大展开至应用视口，支持 1x–8x 精细缩放胶囊与 Display P3 原生 Metal 无界浏览渲染。
- **按月吸顶标题与网格平滑缩放**：新增滚动驱动的顶栏月份标题平滑接管（`GridStickyHeaderState`），并对非连续日期归并去重；密度滑块采用离散列数节流与整体 GPU 缩放过渡，消除 `LazyVGrid` 拖拽掉帧。
- **脱机素材隔离与外置卷标展示**：主图库网格与全局统计严格只计入联机素材；脱机条目折叠收纳入紧凑列表抽屉，并清晰标注所属外置硬盘卷名。
- **视频时间轴与 Liquid Glass 快捷跳转栏**：播放器进度条下方新增可折叠液态玻璃快捷跳转栏（`VideoQuickJumpDockView`），并同步驱动右侧检视器视频时间轴。
- **界面与细节打磨**：新增多图库独立窗口注册表（`LibraryWindowRegistry`）、纯液态玻璃质感与细滚动条、检视器 6 点拖拽排序与卡片自定义、人脸“确认更多”弹窗交互修复，以及任务进度条去恐慌化展示（少量失败保留 `已完成 / 总数` 进度与次级提示）。

### 3. 120Hz 前端性能优化
- 将万级素材 RPC 分页投影、月份分桶与相似组计算移出 `@MainActor`，消除主线程卡顿；
- 隔离侧边栏计数、QuickLook 与 Hero 状态订阅域，去除侧边栏切换阻塞动画；
- 放大态 Lightbox 自动切换至纯 GPU 渲染管线，保障高刷屏下缩放与滚动流畅度。

### 验证记录
- 静态门禁：`scripts/check-file-size.py` 与 `scripts/check-ui-hygiene.py`（142 个 SwiftUI 文件）全部通过；
- 后端测试：`cargo test --lib` 54/54 通过；
- 前端与集成测试：`swift test` 101/101 通过（26 个测试套件，含实时 `potagsd` Unix Socket 多库隔离测试）。
