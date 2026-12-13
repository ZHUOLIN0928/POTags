<p align="center">
  <img src="apple-app/Resources/AppIcon-Light.png" alt="POTags v2 App Icon" width="120" height="120" />
</p>

<h1 align="center">POTags v2</h1>

<p align="center">
  <strong>macOS 原生（Apple Silicon）本地优先智能照片与视频记忆库</strong><br/>
  非侵入式外置索引 · 原件零改动 · 多模态离线检索 · To-Agent 原生 MCP
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%2015%2B%20(Apple%20Silicon)-000000?style=flat-square&logo=apple" alt="macOS" />
  <img src="https://img.shields.io/badge/Client-SwiftUI%20%2B%20AppKit-F05138?style=flat-square&logo=swift" alt="SwiftUI" />
  <img src="https://img.shields.io/badge/Backend-Rust%20%2B%20SQLite%20WAL%2FFTS5-DEA584?style=flat-square&logo=rust" alt="Rust" />
  <img src="https://img.shields.io/badge/MCP-2024--11--05%20stdio-4B8BBE?style=flat-square" alt="MCP" />
  <img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="MIT License" />
</p>

---

## 核心理念

- **原件零改动（Non-Intrusive）**：所有索引、向量、标签、人脸聚类与缩略图均存储在独立外置数据库目录中，绝不污染原始照片文件夹；支持标准 Adobe `.xmp` Sidecar 互操作与无损导出。
- **轻量分发 + 模型按需可视下载**：安装包与代码仓库**不内置任何大型 AI 模型权重**。首次引导或 `设置 -> 模型` 面板提供可视化的状态指示与一键在线下载（支持进度条、取消与自定义存储目录）。
- **多资源库与可逆合库 / 拆库**：基于 `BLAKE3` 内容指纹与 `origin_library_id` 设计，支持外置硬盘拔盘离线浏览、跨设备路径重映射（Remap），以及多库无损合并与拆出。
- **To-Agent 原生 MCP Server**：内置纯 Rust `potags-mcp-server`（`stdio`），支持路径脱敏与私密保险箱（Vault）物理隔离。

---

## 工程结构

| 目录 | 说明 |
| :--- | :--- |
| `contracts/` | 跨端事实边界：SQLite DDL（`schema_v1.sql`）、前后端 JSON-RPC 2.0 协议（`protocol_v1.json`）、MCP 工具契约（`tools_v1.json`）与测试 Fixtures |
| `apple-app/` | macOS 原生 SwiftUI 客户端（`POTagsCore` 核心层 + `POTagsApp` 视图层 + `Resources/` 亮/暗双色图标） |
| `backend/` | Rust 核心引擎（`potags-core` 库 + `potagsd` 守护进程 + `potags-cli` + `AVFoundation`/`Vision`/`Speech` Obj-C FFI） |
| `mcp-server/` | Rust `stdio` MCP 服务（复用 `potags-core`，强制路径脱敏与隐私库隔离） |
| `ml-engines/` | 可选研究/扩展推理包占位目录（主链路零 Python） |
| `evals/` | 真实素材评测与 5K 性能基准报告 |
| `scripts/` | 环境隔离（`dev-env.sh`）、全仓 6 段门禁（`verify.sh`）、图标生成（`generate-app-icon.swift`）、开发安装与 `.dmg` 打包 |

---

## 快速开始

### 环境要求

- Apple Silicon Mac（推荐 16GB+ 统一内存，macOS 15.0+）
- Xcode Command Line Tools / Swift 6+
- Rust Toolchain（`cargo` / `rustc`）
- `sqlite3`、`jq`、`python3`（用于运行自动化门禁）

### 1. 运行全仓门禁与测试

```bash
source scripts/dev-env.sh
bash scripts/verify.sh
```

`verify.sh` 会依次校验：
1. SQLite DDL 与 JSON 契约合法性
2. 单文件行数与模块化门禁
3. SwiftUI 控件与设计卫生门禁
4. `backend` Rust 单元测试
5. `mcp-server` 脱敏与隔离测试
6. `apple-app` Swift 测试

### 2. 编译并安装本地开发版 `.app`（含图标）

```bash
source scripts/dev-env.sh
cargo build --manifest-path backend/Cargo.toml --release
swift build --package-path apple-app --scratch-path "$POTAGS_SWIFT_BUILD" -c release
bash scripts/install-dev-app.sh
```

如需生成 `.dmg` 安装镜像（同样不包含任何模型权重）：

```bash
bash scripts/package-dmg.sh
```

---

## 模型按需下载（不随包分发）

为保持客户端轻量与开源仓库整洁，仓库与 `.dmg` **不打包任何 ONNX 权重文件**。

- **系统内置零下载能力**：Apple Vision OCR、人脸初筛、美学评分、感知哈希（pHash/dHash）、清晰度评估、AVFoundation 视频抽帧与 Speech 离线语音转写。
- **软件内可视化一键下载**：在首次引导页或 `设置 -> 模型` 中按需下载以下扩展模型（自动存放至用户指定的扩展目录）：
  - **SigLIP2**（`vision_model_int8.onnx` + `text_model_int8.onnx` + `tokenizer.json`）：多语言自然语言语义搜图与零样本标签
  - **YOLOX**（`object_detection_yolox_2022nov.onnx`）：本地物体检测
  - **YuNet / SFace**：高精度人脸检测与特征聚类
  - **Falconsai NSFW**（`nsfw_vit_int8.onnx`）：离线敏感内容识别与模糊保护

---

## 当前状态与待完善清单 (Roadmap & Known Issues)

### 已实现核心能力
- 多维度媒体扫描（照片 / Live Photo / RAW+HEIC / 视频 / Apple Log 识别与 3D `.cube` LUT 还原）
- SQLite WAL + FTS5 全文检索 + SigLIP2 语义向量混合检索（RRF）
- 人物聚类、单张拆分/重归属、重复照片与画质筛选
- 地图地点聚合（MapKit + 离线城市反查）
- 加密归档导出（Argon2id + XChaCha20-Poly1305）与跨设备库合并/重映射
- 亮/暗色自适应 macOS 应用图标（`apple-app/Resources/AppIcon*.icns`）

### 尚未完成 / 已知待优化问题
1. **启动全量重遍历性能问题**：部分场景下每次打开应用仍会重新遍历目录，缺少持久化增量跳过与快速校验状态机闭环。
2. **超大子目录重复入库风险**：在深层嵌套或复杂子文件夹结构下，存在同一源文件被重复添加的边界 Bug。
3. **前后端逻辑未完全打通**：本地交互原型后端（`LocalInteractiveBackend`）与 Rust `potagsd` 守护进程之间仍有部分状态流转与写操作未彻底统一。
4. **后台模型索引自由度不足**：模型索引队列的并发度、内存上限、优先级与单项重跑控制对用户的开放程度仍不够充分。
5. **私密保险箱（Vault）完整闭环**：独立加密容器迁移、Touch ID 会话超时与临时预览清理仍需安全审计与端到端打通（v1.5 里程碑）。
6. **核心向量检索与安全加固**：5 万级以上资产的 ANN 检索加速、Unix Socket / MCP / SQLite 边界的安全红队加固。

---

## 参与贡献

欢迎通过 **Fork + Pull Request** 参与开发：
1. Fork 本仓库并创建特性分支（`feat/...` 或 `fix/...`）。
2. 提交前请确保通过 `bash scripts/verify.sh`。
3. 在 PR 中附上复现步骤、性能对比或门禁结果。

## License

本项目基于 [MIT License](LICENSE) 开源。
