<p align="center">
  <img src="apple-app/Resources/AppIcon-Light.png" alt="POTags v2 App Icon" width="120" height="120" />
</p>

<h1 align="center">POTags v2</h1>

<p align="center">
  <strong>Local-First Smart Photo &amp; Video Memory Library for Apple Silicon macOS</strong><br/>
  <strong>macOS 原生（Apple Silicon）本地优先智能照片与视频记忆库</strong><br/>
  Non-Intrusive External Index · Zero-Touch Originals · Multimodal Offline Search · Native MCP Server
</p>

<p align="center">
  <img src="https://img.shields.io/badge/Platform-macOS%2015%2B%20(Apple%20Silicon)-000000?style=flat-square&logo=apple" alt="macOS Apple Silicon" />
  <img src="https://img.shields.io/badge/Client-SwiftUI%20%2B%20AppKit-F05138?style=flat-square&logo=swift" alt="SwiftUI" />
  <img src="https://img.shields.io/badge/Backend-Rust%20%2B%20SQLite%20WAL%2FFTS5-DEA584?style=flat-square&logo=rust" alt="Rust SQLite" />
  <img src="https://img.shields.io/badge/AI-SigLIP2%20%7C%20Apple%20Vision%20%7C%20ONNX-6E40C9?style=flat-square" alt="Local AI" />
  <img src="https://img.shields.io/badge/MCP-2024--11--05%20stdio-4B8BBE?style=flat-square" alt="MCP Server" />
  <img src="https://img.shields.io/badge/License-MIT-green?style=flat-square" alt="MIT License" />
</p>

---

## What is POTags v2? (Overview)

**POTags v2** is an open-source, **local-first photo and video asset manager** built natively for **Apple Silicon Macs** (Swift 6 + SwiftUI frontend, Rust `potagsd` backend, SQLite WAL + FTS5). Designed as a non-intrusive, privacy-preserving alternative to cloud-locked photo libraries, POTags stores all indexes, embeddings, OCR text, face clusters, and offline thumbnails in an external library database—keeping your original photo folders **100% untouched**.

> **中文简介**：POTags v2 是专为 Apple Silicon Mac 打造的**非侵入式本地智能照片与视频记忆库**。原件零改动、外置 SQLite 索引、支持拔盘离线浏览、多模态离线检索（OCR / C2PA AI 来源 / SigLIP2 语义向量 / 视频时间轴与语音字幕）以及原生 To-Agent MCP 服务。

---

## Why POTags v2? (Key Differentiators)

| Capability | POTags v2 | Traditional / Cloud Photo Apps |
| :--- | :--- | :--- |
| **Original Files** | **Zero-touch read-only** (`BLAKE3` content-addressed external index + `.xmp` sidecar) | Often copies, renames, or locks files inside proprietary bundles |
| **Offline Drive Support** | Built-in ≤512px offline thumbnails; browse & search even when external SSDs are unplugged | Broken thumbnails or inaccessible libraries offline |
| **Multi-Library Workflow** | **Reversible merge & unmerge** via `origin_library_id` + cross-device path remap | One-way imports with painful deduplication |
| **Multimodal Local AI** | Apple Vision OCR, C2PA / AI provenance detection, SigLIP2 semantic search, YOLOX, YuNet/SFace, AVFoundation + Speech ASR | Cloud upload required or basic keyword/tag search only |
| **Lightweight Distribution** | **No bundled AI weights**; one-click visual in-app model download on demand | Multi-GB installers bundling unused models |
| **AI Agent Integration** | Built-in Rust **`potags-mcp-server`** (`stdio`) with path redaction & Vault isolation | No native MCP interface |

---

## 核心理念与架构亮点

- **原件零改动（Non-Intrusive）**：所有索引、向量、标签、人脸聚类与缩略图均存储在独立外置数据库目录中，绝不污染原始照片文件夹；支持标准 Adobe `.xmp` Sidecar 互操作与无损导出。
- **轻量分发 + 模型按需可视下载**：安装包与代码仓库**不内置任何大型 AI 模型权重**。首次引导或 `设置 -> 模型` 面板提供可视化的状态指示与一键在线下载（支持进度条、取消与自定义存储目录）。
- **多资源库与可逆合库 / 拆库**：基于 `BLAKE3` 内容指纹与 `origin_library_id` 设计，支持外置硬盘拔盘离线浏览、跨设备路径重映射（Remap），以及多库无损合并与拆出。
- **To-Agent 原生 MCP Server**：内置纯 Rust `potags-mcp-server`（`stdio`），支持路径脱敏与私密保险箱（Vault）物理隔离。

---

## Repository Structure (工程结构)

| Directory | Stack & Role | Description |
| :--- | :--- | :--- |
| `contracts/` | SQLite DDL + JSON Schema | Single source of truth: `schema_v1.sql`, `protocol_v1.json` (16 JSON-RPC 2.0 methods), `tools_v1.json`, `fixtures/` |
| `apple-app/` | Swift 6 + SwiftUI + AppKit | Native macOS client (`POTagsCore` + `POTagsApp` + `Resources/` adaptive light/dark AppIcon) |
| `backend/` | Rust + Obj-C FFI | Core engine (`potags-core`, `potagsd`, `potags-cli`) + `AVFoundation`/`Vision`/`Speech` native bridges |
| `mcp-server/` | Rust (`tokio` stdio) | MCP `2024-11-05` server reusing `potags-core` with path redaction & Vault isolation |
| `ml-engines/` | Extension placeholder | Reserved for optional research packs (zero Python on main pipeline) |
| `evals/` | Benchmarks | Real-media evaluation & 5K-asset performance reports |
| `scripts/` | Bash / Python / Swift | `dev-env.sh`, `verify.sh` (6-stage gate), `check-file-size.py`, `check-ui-hygiene.py`, `generate-app-icon.swift`, `install-dev-app.sh`, `package-dmg.sh` |

---

## Quick Start (快速开始)

### Prerequisites
- Apple Silicon Mac (16GB+ unified memory recommended, macOS 15.0+)
- Xcode Command Line Tools / Swift 6+
- Rust Toolchain (`cargo` / `rustc`)
- `sqlite3`, `jq`, `python3` (for automated verification gates)

### 1. Run Full Verification Gate (运行全仓 6 段门禁与测试)

```bash
source scripts/dev-env.sh
bash scripts/verify.sh
```

`verify.sh` validates:
1. SQLite DDL & JSON contracts (`contracts/`)
2. Per-file line count & modularity limits
3. SwiftUI design & hygiene rules (`check-ui-hygiene.py`)
4. `backend` Rust unit & integration tests
5. `mcp-server` redaction & Vault isolation tests
6. `apple-app` Swift tests

### 2. Build & Install Local `.app` (编译并安装本地开发版 `.app`)

```bash
source scripts/dev-env.sh
cargo build --manifest-path backend/Cargo.toml --release
swift build --package-path apple-app --scratch-path "$POTAGS_SWIFT_BUILD" -c release
bash scripts/install-dev-app.sh
```

Build a lightweight `.dmg` installer (without any bundled AI model weights):

```bash
bash scripts/package-dmg.sh
```

---

## On-Demand Model Downloads (模型按需下载，不随包分发)

To keep the repository and `.dmg` lightweight, **no ONNX model weights are bundled**.

- **Built-in Zero-Download Capabilities**: Apple Vision OCR, basic face screening, aesthetics scoring, perceptual hashing (`pHash`/`dHash`), focus sharpness analysis, `AVFoundation` video frame sampling, and `Speech.framework` offline ASR.
- **Visual One-Click In-App Download**: Available during Onboarding or in **Settings → Models** (saved to your chosen external directory):
  - **SigLIP2** (`vision_model_int8.onnx` + `text_model_int8.onnx` + `tokenizer.json`): Multilingual natural-language semantic search & zero-shot tagging
  - **YOLOX** (`object_detection_yolox_2022nov.onnx`): Local object detection
  - **YuNet / SFace**: High-precision face detection & identity clustering
  - **Falconsai NSFW** (`nsfw_vit_int8.onnx`): Offline sensitive content detection & blur guard

---

## FAQ (常见问题)

<details>
<summary><strong>How does POTags keep my original photos untouched?</strong></summary>

POTags mounts photo folders in read-only mode by default. All metadata, `BLAKE3` hashes, `FTS5` search indexes, semantic embeddings, and ≤512px offline thumbnails live in an external SQLite library directory. Metadata export uses standard `.xmp` sidecars unless you explicitly choose otherwise.
</details>

<details>
<summary><strong>How do I connect POTags to an AI assistant via MCP?</strong></summary>

Build `potags-mcp-server` (`cargo build --manifest-path mcp-server/Cargo.toml --release`) and configure it as a `stdio` MCP server with `POTAGS_DB=/path/to/potags.sqlite`. It exposes `potags_search_photos`, `potags_get_asset_signals`, and `potags_list_albums` while redacting host paths (`asset://<file_id>`) and isolating `encrypted_vault` assets.
</details>

<details>
<summary><strong>Does POTags work when my external SSD is unplugged?</strong></summary>

Yes. POTags caches lightweight offline thumbnails and all extracted text/semantic/EXIF indexes inside the library directory, allowing full browsing and search when source drives are offline.
</details>

---

## Roadmap & Known Issues (当前状态与待完善清单)

### Implemented
- Multi-format media scanning (Photos / Live Photos / RAW+HEIC / Videos / Apple Log detection & 3D `.cube` LUT restoration)
- SQLite WAL + FTS5 + SigLIP2 hybrid RRF search
- Face clustering, single-asset unassign/merge, duplicate & sharpness quality filtering
- MapKit location clustering + offline reverse geocoding
- Encrypted archive export (`Argon2id` + `XChaCha20-Poly1305`) & reversible multi-library merge/remap
- Adaptive light/dark macOS App Icon (`apple-app/Resources/AppIcon*.icns`)

### In Progress / Known Issues (Help Wanted)
1. **Startup Full Re-Scan Bug**: Opening or switching libraries can still trigger unnecessary full directory traversal instead of fast persistent snapshot skipping.
2. **Deep Subdirectory Duplicate Ingestion**: Complex nested folders or overlapping roots can cause duplicate `file_instances` for the same source file.
3. **Frontend–Backend Logic Unification**: Aligning all remaining `LocalInteractiveBackend` prototype paths with `potagsd` (`UnixSocketRPCBackend`).
4. **Fine-Grained Background Indexing Controls**: Exposing per-model concurrency, memory limits, priority queueing, and resume controls to users.
5. **Private Vault End-to-End Completion**: Full `.potags-vault` container lifecycle, Touch ID session timeout, and secure temp-file cleanup (v1.5).
6. **50K+ Vector Search & Red-Team Hardening**: SIMD/ANN acceleration for large libraries and security auditing across UDS RPC, FTS5, Vault crypto, and MCP isolation.

---

## Contributing

Contributions via **Fork + Pull Request** are welcome:
1. Fork this repository and create a feature/fix branch (`feat/...` or `fix/...`).
2. Run `bash scripts/verify.sh` before submitting.
3. Include reproduction steps, benchmark comparisons, or gate logs in your PR.

## License

Released under the [MIT License](LICENSE).
