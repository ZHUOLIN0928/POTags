# POTags v2 后端 AI 管线定向审计与重构规范（交接给 ChatGPT 6.3 Astra）

> **编制日期**：2027-01-01  
> **目标执行者**：ChatGPT 6.3 Astra（独立后端机器，从 GitHub 拉取 `main` 后执行）  
> **审计定位**：**非全仓常规审计**。历史审计（`DEEP_AUDIT_2026-12-20.md` 等）已覆盖 SQLite WAL 并发、FTS5 行号映射、Vault 加密与 RPC 对齐；本轮精准锁定 **AI 算法准确率、推理数值稳定性、视频/音频多模态管线语义正确性、内容安全全维度防护与 LUT 元数据前置探针** 五大盲区。  
> **硬件与工程红线**：Apple M4 / 16GB 统一内存 / 256GB 内置盘禁写大文件（所有模型权重与构建缓存落盘外置盘，执行前 `source scripts/dev-env.sh`）；所有模型遵循按需加载 + 空闲 TTL 自动卸载；交付前必须通过 `bash scripts/verify.sh` 全量 7 段门禁及量化评测基准。

---

## 一、现状实证根因总览（已逐行核实）

| 模块 | 现有实现位置 | 核心缺陷 |
| :--- | :--- | :--- |
| **内容安全 / NSFW** | `backend/src/onnx_nsfw.rs`, `privacy_guard.rs`, `tag_lexicon.rs`, `video_analysis.rs` | 1) 单一 `Falconsai` INT8 224×224 全局二分类器且直接压扁纵横比，无解剖部位定位，导致火腿肠/热狗等肉色圆柱体打分 0.90–0.999 误报；2) 阈值高达 `0.88` 且只要 OCR ≥ 24 字符或命中合影/夜景/海边即飙至 `0.96`，大量真实色情图被洗白放行；3) `onnx_nsfw.rs` 缺失 `siglip2.rs` 同款 CoreML 熔断与 CPU 回退，CoreML FP16 溢出 `NaN/Inf` 时 `softmax_nsfw` 直接归 `0.0 (safe)` 并把 `v3_nsfw` 永久写死 `done`；4) 视频仅对 YOLOX 检出 `"person"` 的最多 3 帧跑 NSFW，局部特写全漏；5) 暴力/血腥图与不良文本零覆盖。 |
| **视频视觉管线** | `backend/src/video_pipeline.rs`, `video_analysis.rs`, `video_persist.rs`, `media_quality.rs` | 1) 违背 `02-MULTI-SIGNAL-AND-VIDEO-PIPELINE.md` 原则：未复用常规高清图片识别管线，反将帧压至 `512px` 跑残血 OCR/人脸（小字读不出、人脸低于 YuNet 24px 下限，出错还静默降级 Fast OCR）；2) 把全片向量平均成一个 `mean_embedding` 打标，多场景视频语义糊成垃圾标签，而 `analysis_video_segments` 表未存储逐段标签；3) 模糊过滤套用照片参数却永远传 `aesthetic = None`，误删浅景深或全糊照算；4) 硬帽 72 帧 / 24 段乱并长视频镜头。 |
| **视频音频 / ASR / 说话人** | `backend/src/video_io.m`, `speech_asr.rs`, `speech_asr.m` | 1) 所谓 VAD 仅 `-46dBFS` 音量能量阈值，风声/BGM 全算人声；2) ASR 仅接苹果 `SFSpeechRecognizer`，但 `potagsd` 无 `Info.plist` 不敢申请 TCC、`apple-app` 从未调 `requestAuthorization`，默认卡死在 `permission_required`，即使授权后 `zh-CN` 遇英文也频繁幻觉乱码；3) 说话人分离（Speaker Diarization）**0% 实现**，数据库与契约均无 `speaker_id`。 |
| **OCR** | `backend/src/vision_ocr.rs`, `video_analysis.rs` | 静态图 Apple Vision 正常，但视频强缩至 `512px` + 降级 Fast 导致不可用；缺少面向竖排中文/倾斜街景/复杂票据的本地开源增强选项。 |
| **色彩 / Log / LUT 探针** | `backend/src/scanner.rs`, `image_io.m`, `video_io.m` | 后端完全未提取 TransferFunction / ColorPrimaries / YCbCrMatrix / 厂商 Log Box / 伴生 `.cube`，迫使前端打开预览时现场盲猜与卡顿。 |

---

## 二、五大定向审计与重构任务（逐项落地要求）

### 任务 1：多维度内容安全管线重构（色情裸露 + 暴力血腥 + 不良文本）
1. **NSFW 升级为「部位定位 + 轻量全局复核」双路融合**（原则：**绝不漏检真实色情，同时大幅压低火腿肠/食物等误报**）：
   - **主力定位模型**：`NudeNet v3 (640m ONNX)`（YOLOv8m 架构，精确输出 `EXPOSED_GENITALIA_*` / `EXPOSED_BREAST_*` / `EXPOSED_BUTTOCKS` 等部位框与置信度），天然抗局部特写、抗水印/字幕干扰；
   - **全局复核模型**：`Marqo/nsfw-image-detection-384`（约 5.6M 参数、384×384 输入），替代笨重且易误判的 `Falconsai`；
   - **融合与防误报/防洗白规则**：
     - 取消“OCR ≥ 24 字或命中风景/海边标签就将阈值拉高至 0.96”的危险洗白逻辑；高危裸露部位命中即不可被文字/场景标签一票否决；
     - 启用并接线已有的安全物体上下文（YOLOX `hot dog / bowl / dining table / banana` 与 SigLIP2 食物/日常物体语义），在 NudeNet 无高置信解剖框命中时压制纯食物/手部误报；
   - **推理数值安全审计**：为全部 ONNX 安全模型补齐与 `siglip2.rs` 同等的 **NaN/Inf 校验 + 3 次连续失败 CoreML 熔断 + 自动 CPU 回退**；推理异常时走瞬态重试队列，**严禁静默落盘 `0.0 (safe)` 并标 `done`**。
   - **视频全关键帧覆盖**：取消视频 NSFW 对 YOLOX `"person"` 框的强依赖与 3 帧上限，对全部清洗后的代表关键帧执行安全检测，并支持已有视频库回填。
2. **新增暴力 / 血腥图像识别**：
   - 引入本地可跑的暴力/血腥分类维度（可通过轻量专精 ONNX 分类器或基于 SigLIP2 校准的多标签暴力/血腥/伤痛原型向量 + 阈值标定实现，确保在 16GB 内存下可按需卸载），输出独立字段（如 `violence_level` / `gore_score`）纳入 `safety_flags_json`。
3. **新增不良 / 敏感文本筛选（支持用户配置要/不要）**：
   - 基于图片 OCR 文本与视频 ASR 转写文本，建立本地可配置的敏感/不良文本检测器（支持词库正则 + 轻量语义规则分类：色情低俗、暴力血腥、赌博诈骗、辱骂等可开关子项）；
   - 通过配置开关与 RPC 参数暴露用户偏好（允许用户自主勾选开启/关闭各安全维度，筛选包含或排除命中项）。

### 任务 2：视频视觉识别管线彻底重构（100% 回归照片管线复用架构）
严格落实 `agents/principles/02-MULTI-SIGNAL-AND-VIDEO-PIPELINE.md`：
1. **阶段 A — 视频预处理（降帧 + 哈希合并 + 识别前去模糊）**：
   - 移除 `MAX_CANDIDATE_FRAMES = 72` / `MAX_KEPT_SEGMENTS = 24` 的粗暴硬帽，改为按视频时长与镜头变化率自适应采样（保留防 OOM 上限与分块流式解码）；
   - 用 `pHash + dHash + 色彩直方图` 合并连续近似重复帧为镜头段 `[start_ms, end_ms]`；
   - 校准针对视频帧的运动模糊/失焦过滤阈值（修复 `aesthetic = None` 导致的阈值错配）：在识别前剔除明显运动拖影与失焦废帧，仅在整段均为低对比度静态画面时保留段内最清晰的一帧，绝不把全片糊帧塞进推理；
   - 每段仅挑选 **1 帧最清晰的高清代表关键帧**（分辨率至少 **1280px** 长边，严禁压到 512px）。
2. **阶段 B — 100% 复用常规图片识别管线**：
   - 将每个代表关键帧统一送入与静态照片一致的视觉提取器（SigLIP2 语义向量与逐段标签、高清 OCR、YuNet+SFace 人脸检测与识别、物体检测、内容安全分级），不再维护残血缩水版视频推理代码。
3. **阶段 C — 逐段标签持久化与时间轴映射**：
   - **彻底废弃 `mean_embedding` 全片平均打标**；
   - 在 `analysis_video_segments` 持久化每段独立的语义标签、OCR、人物、安全标记与时间戳 `[start_ms, end_ms]`；资产级标签由各段高置信标签按覆盖时长与峰值置信度聚合生成（Max-Pool + 置信度汇总），确保搜索任意画面或文字都能精准命中对应时间段。

### 任务 3：独立视频音频管线（Silero VAD + 双档可选 ASR + 说话人分离）
音频作为与视觉完全解耦的独立子管线并行/分阶段运行，彻底淘汰依赖 TCC 弹窗且中英乱码的 `SFSpeechRecognizer`：
1. **真语音活动检测（VAD）**：接入 `Silero VAD`（ONNX / CoreML），先精准切出人声区间，跳过纯静音、风噪和纯 BGM；
2. **双档可选本地 ASR（让用户自主选择，并在 `evals/` 量化对比准确度与耗时）**：
   - **高准确率档（推荐默认/按需下载）**：`Qwen3-ASR`（`1.7B` / `0.6B`，Apple Silicon MLX 原生运行或本地服务封装），重点攻克中英混说、方言、日常口语及自带词级时间戳对齐；
   - **轻量零 Python 档（低内存/纯内嵌）**：`SenseVoice-Small`（via `sherpa-onnx` 纯 Rust/C++ FFI，零 Python 依赖，同时产出笑声/BGM/掌声等音频事件标签）；
   - 如需兜底多语种可保留 `Whisper Large-v3-Turbo` 接口扩展位；
   - 在设置/模型管理契约中暴露 ASR 档位选择，支持前端让用户按需切换。
3. **说话人分离（Speaker Diarization）**：
   - 接入 `sherpa-onnx` 离线说话人分离管线（`pyannote-segmentation-3.0` + `3D-Speaker / WeSpeaker CAM++` 声纹嵌入与聚类），零 Python 嵌入 Rust 后端；
   - 将 `[start_ms, end_ms, speaker_id]` 与 ASR 词/句级时间戳对齐，写入 `analysis_video_transcripts`（新增 `speaker_id`、`audio_events_json`、`asr_engine` 列与向后兼容迁移），让前端时间轴清晰展示「发言人 A / 发言人 B」及可搜索字幕。

### 任务 4：OCR 全面增强（高清原帧 Vision + 顺带接入 `PaddleOCR PP-OCRv5` ONNX）
1. 立即修复视频关键帧 OCR：切换为 `>= 1280px` 高清关键帧输入 Apple Vision，移除出错后静默降级 `Fast` 模式的行为；
2. 顺带接入本地 **`PaddleOCR PP-OCRv5` (ONNX)** 引擎（Rust `ort` 直接推理，无需 Python），作为按需可下载/可切换的增强 OCR 引擎（特别强化竖排中文、倾斜招牌、复杂表格与跨平台一致性），并统一输出到现有 `ocr_blocks` 坐标契约。

### 任务 5：色彩 / Log / LUT 后端前置探针
1. 在 `scanner.rs`、`image_io.m`、`video_io.m` 扫描与媒体探测阶段，完整提取并落库以下色彩元数据（存入 `asset_signals` 或扩展元数据列，保持 `contracts/` 向后兼容）：
   - `color_primaries`（Rec.709 / Display P3 / Rec.2020 等）；
   - `transfer_function`（Apple Log / Apple Log 2 / HLG / PQ / Linear / sRGB 等）；
   - `ycbcr_matrix` 与位深（8-bit / 10-bit）；
   - 厂商私有 Log 标识（Sony S-Log2/3、Canon C-Log/2/3、DJI D-Log/D-Log M、Panasonic V-Log、Nikon N-Log、Fujifilm F-Log/2、ARRI LogC、RED Log3G10）与同目录伴生 `.cube` 路径探测；
2. 通过现有 `assets.list` / `assets.get` RPC 向前端透出，前端打开预览即可 0ms 拿到准确色彩档案。

---

## 三、交付验收标准（DoD）

1. **全仓门禁全绿**：`source scripts/dev-env.sh && bash scripts/verify.sh` 7 段全过（含 66+ RPC 契约一致性、单文件生产代码 ≤ 550 行、0 编译警告）。
2. **量化评测报告（写入 `code/evals/`）**：
   - **安全分级回归集**：包含易误报食物/手部样本 + 真实 NSFW 样本 + 暴力血腥样本 + 不良文本截图，输出实测 Recall / Precision / False Positive Rate（明确验证“火腿肠不误报、真色情高召回、NaN 零静默洗白”）；
   - **视频与音频端到端回归**：在 `test-media/` 真实视频（含 `IMG_7640.MP4` 等中英文视频）上实测关键帧去重压缩比、逐段标签准确率、ASR 双档（`Qwen3-ASR` vs `SenseVoice-Small`）字错率与耗时、说话人分离输出、以及 16GB 内存峰值监控；
   - **OCR 对比**：视频高清原帧 Apple Vision vs `PP-OCRv5 ONNX` 实测准确率与耗时对比。
3. **契约与架构文档同步**：若需扩展 SQLite 迁移或新增 RPC 字段，同步更新 `code/contracts/`（先附简明变更说明）、`agents/ARCHITECTURE_MAP.md` 与 `agents/COMMUNICATION_STREAM.md`。
