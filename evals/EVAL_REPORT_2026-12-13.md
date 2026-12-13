# POTags v2 真实素材集端到端评测报告（2026-12-13）

- **测试基线**：`feat/backend-core`（Apple M4 / 16GB 统一内存 / macOS 27.2.1 / 外置 SSD）
- **复现命令**：
  ```bash
  source scripts/dev-env.sh
  export ORT_CACHE_DIR="$POTAGS_MODEL_DIR/ort-cache"
  POTAGS_EVAL_LIMIT=20 cargo run --manifest-path backend/Cargo.toml --example eval_bench --release
  ```
- **素材来源**：本地只读真实测试媒体集（均匀抽样 20 张真实 JPEG/PNG/HEIC/DNG + 注入 1 份精确字节副本）

## 实测指标汇总

| 指标 | 实测结果 | 备注 |
| :--- | :--- | :--- |
| 快速入库（20 真实多格式资产） | **1,029 ms**（~51 ms/图） | 含白名单过滤、EXIF ISO-8601 标准化、宽高读取、quick_hash |
| 全套分析管线总耗时 | **90.33 s**（~4.5 s/图，冷启动含全部 5 模型加载） | Vision OCR + Apple Aesthetics + YOLOX-S + YuNet + SFace + SigLIP2 Vision + pHash/清晰度 |
| 信号覆盖 | OCR 3 / YOLOX 20 / 人脸观察 17（聚类 10 人）/ SigLIP2 向量 20 | 100% 资产完成 768 维二进制 BLOB 向量化 |
| 清晰度（Laplacian 方差）分布 | `min = 95.5`, `median = 1114.9`, `max = 2373.1` | 20 张清晰图 0 误报模糊（阈值 `38.0`，防误报表现稳健） |
| 人脸两两余弦 Top-5 | `[0.818, 0.764, 0.762, 0.761, 0.726]` | 同人相似度清晰分离，默认聚类阈值校准为 `0.52`（可经 `POTAGS_FACE_THRESHOLD` 微调） |
| SigLIP2 中文语义搜图（冷/热） | 冷启动 `3,256 ms`，**热查询 `58 – 68 ms`** | 搜“室内人物合影” Top-1 命中室内合影 JPEG；搜“屏幕截图文字” Top-1 命中 `IMG_7570.PNG` |
| 16GB 内存峰值（进程 RSS） | 启动 `9.5 MB` → **峰值 `1,052.6 MB`**（≈ 1.03 GB） | 全套 5 个推理模型连续加载运行远低于 16GB 红线；支持闲置 TTL 自动 drop 释放会话 |

## 自动化门禁与回归测试

- `bash scripts/verify.sh`：**PASS**
- 单文件行数门禁：**37 个生产源码文件，0 WARN / 0 FAIL**
- 后端单测 + 集成测试：**37/37 PASS**
- MCP Server 契约与脱敏隔离测试：**5/5 PASS**（合计 **42/42 PASS**）
