# Changelog

All notable changes to **POTags v2** are documented in this file.

## [2.3.0] — 2026-12-27

### 1. 全栈安全、密码学与数据不变式加固
- **原片不可变护栏与 Payload Hash**：备注写回原图默认关闭（`embed_exif = false`），避免破坏 `c2pa_verified` 签名及非 JPEG/PNG 原片 `b3:` 内容指纹；显式写回时强制拦截符号链接、只读文件与 C2PA 签名资产并保留原始权限；新增单遍流式 `hash_file_both` 消除非 JPEG/PNG 及大视频双倍全盘读取。
- **4-Tier 后量子归档与保险箱恢复密钥**：新增 `POTAGSENC4` 双槽流式加密归档与私密保险箱 256-bit 离线恢复密钥（生成、轮换、恢复重置口令）；全链路改用 `ZeroizingKey`/`ZeroizingVec` 自动清零敏感密钥与明文缓冲，补齐改口令暴力退避、KDF 参数同步及合库跳过 `encrypted_vault` 隔离；客户端全面移除未加密假保险箱回退，全链路 Fail-Closed。
- **MCP 隐私脱敏与安全过滤**：`mcp-server` 递归剥离 `primary_abs_path` 等全部宿主机绝对路径，落地 `safety_filter_mode`（`strict`/`moderate`/`off`），支持复用本机 `potagsd` UDS 共享模型内存并按闲置 TTL 回收。
- **Obj-C FFI 并发与自更新安全**：`speech_asr.m`、`video_io.m` 补齐 `os_unfair_lock` 消除超时回调竞态，`image_io.m` 共享 `CIContext` 并加空指针保护；自更新器改为按托管 PID/目标路径精准停进程与 `0700` 私有临时目录，拒绝未签名回退包。

### 2. 存储、多线程 SIMD 向量引擎与调度管线提速
- **SQLite 存储与查询提速**：新库启用 `page_size=8192` 与 `auto_vacuum=INCREMENTAL`，清理 5 个严格冗余前缀索引、压缩已迁 BLOB 的 `embedding_json`、新增重开快路径与二维码/隐私部分索引；`albums()`、`jobs_status()` 与 `TRUTH_CACHE`（3.5s + 缓存 `capability_counts`）大幅削减大库扫描；新增轻量 `places.points` RPC 替代前端全库拉取。
- **Epoch 向量缓存与混合检索**：修复增量追加条件恒假与隐私残留风险，引入 `Epoch` + `hidden_cnt` 指纹、Singleflight 锁与空闲 TTL 淘汰；SQ8 检索升级为固定容量堆 + 4 线程 SIMD 分片 + `json_each` 预编译重排；语义查询跳过全表 `LIKE '%...%'`，补齐混合中英数字词 bigram 召回。
- **快慢双车道与零 TIFF 视频管线**：拆分 `fast_worker`（哈希/缩略图）与 `heavy_worker`（图像/视频 AI）独立车道并接入 `Notify` 唤醒与 `SIGTERM` 优雅停机；`vision_ocr` 改用 `CGImageRef` 直通消除 TIFF 往返拷贝；视频补跑 SigLIP2 跳过冗余 ASR/OCR/YOLOX/SFace；拆开 YuNet/SFace 双锁并为 CoreML 熔断增加 15 分钟冷却恢复。

### 3. 持久多路复用 UDS、新交互工作流与零豁免工程治理
- **传输与单数据源收口**：Swift 侧升级单连接持久多路复用 `MultiplexedUnixSocketTransport`（乱序按 ID 复接、真取消、`EINTR` 重试）并接入 `events.subscribe` 服务端推送；移除生产启动时的 `.localFolder` 脑裂回退与 400ms 暂停僵尸循环；完成 `ContractModels`、`LocalInteractiveBackend`、`RPCMethods` 模块拆分，全仓 319 个生产文件实现 **0 行数豁免**。
- **新工作流**：新增 Command Palette（命令面板）、Fast Triage（快速初筛）、Storyboard（故事板）及私密保险箱恢复面板。
- **云端与契约门禁**：Cloudflare Worker + D1 上线 `install_snapshots` 快照表、限流与 10m 心跳去重、去除 `datetime()` 恢复索引与边缘缓存；66 项 RPC 契约 100% 严格对齐并纳入 7 段式 `scripts/verify.sh` 门禁。

## [2.2.1] — 2026-12-20

### 原生自更新器与云端体验加固
- **修复 Ed25519 签名清单解码**：`ReleaseUpdateInfo.build` 兼容字符串与整数双解码，并在 GitHub API 兜底路径同步拉取 `POTags-release-meta.json` 签名元数据，确保「下载并安装更新」稳定可用。
- **下载断点续传与代理兼容**：更新下载改用系统默认会话并关闭 HTTP/3，支持网络瞬断（`-1005`）下最多 4 次 `resumeData` 断点续传自动重试。
- **根治自更新重启卡死**：换包前主动关闭附着模态 `.sheet` 弹窗、标记显式自更新退出并附 `0.35s` 安全退出兜底，更新脚本改用 `open -n` 拉起新包，实现秒级无缝重启。
- **界面打磨**：更新弹窗支持 Markdown 格式化渲染更新日志；右下角「发现新版本 / 公告」浮层统一上移避让搜索悬浮球，并新增单次关闭按钮。

## [2.2.0] — 2026-12-20

### 1. 深度审计与安全加固（Wave 1 & Wave 2）
- **私密保险箱与导出加密加固**：完善保险箱 AAD 绑定、路径校验与权限收紧（`vault_crypto.rs`）；修复加密导出与恢复口令处理缺陷（`export_crypto.rs`、`export_restore.rs`、`export_stream_crypto.rs`）。
- **并发与稳定性修复**：增强 `potagsd` Unix Socket RPC 并发控制与背压管理（`rpc.rs`）；修复 Obj-C 桥接层（`image_io.m`、`video_io.m`、`speech_asr.m`、`system_metrics.m`）内存泄漏；为 SigLIP2/NSFW CPU 回退会话显式固定 `CPUExecutionProvider`，并在推理调度中加入 CoreML 3 批次熔断保护。
- **SQLite 索引与检索提速**：补齐 10 项关键查询索引，优化 FTS5 与混合检索路径为 `O(log N)` 查询复杂度。

### 2. 120Hz 交互体验与前端状态隔离
- **QuickLook 与 Hero 真实缩放动画**：重构空格键 QuickLook 卡片与大图 Hero 过渡动画、内联视频播放与进度条拖拽体验；收紧 `ThumbnailCache` 等前端缓存上限并隔离高频订阅状态域，提升高刷屏缩放与滚动流畅度。
- **多端视图与地图稳定性**：优化瀑布流网格单元、重复照片分组、地图视图、人物复核弹窗与用户标签/保险箱状态同步逻辑。

### 3. 云端协同、隐私优先遥测与原生自动更新
- **Ed25519 签名原生自动更新**：新增基于 Ed25519 验签的应用内更新流程（`AppUpdateService`、`AppUpdateSheetView`）及 `Stable` / `Beta` 更新通道，配套发布打包与签名脚本（`scripts/package-release.sh`、`scripts/sign-release.swift`）。
- **隐私优先遥测与透明说明**：新增面向用户的可读隐私说明弹窗（`TelemetryPrivacySheetView`）、3 项独立精细化授权开关与功能使用统计上报（`TelemetryService`）。
- **远程公告与管理后台**：新增 Cloudflare Worker + D1 云端服务（`cloud-service/`）、清单分发、遥测聚合与可视化管理后台，以及客户端内远程公告横幅（`CloudAnnouncementBanner`）。

### 4. 设置页与历史清单清理（`#018`）
- 移除设置页 5 处未接入的灰色占位开关（`多设备索引同步`、`极速筛选模式`、`定期加密备份`、`外部协作接口`、`共享时隐藏本地路径`），同步清理空的「归档」「协作」分组卡片与 `SettingsPlaceholderToggleRow`。
- 修复 RPC 模式下设置页图库重命名仅写本地 `UserDefaults` 导致重启回退的误导性交互（改为只读展示，待后端 `library.rename` 契约补齐后开放）。
- 统一检视器 `.technicalDetails` 模块标题为「识别详情」，消除折叠按钮悬停时的双层圆角底色叠加；完成「相机原片」（`smart-camera`）过滤逻辑复核。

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
