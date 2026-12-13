# POTags v2 后端性能优化实测报告（2026-12-13）

## 1. 测试环境与基准脚本
- **设备**：Apple Silicon Mac（macOS 27.2.1，16GB 统一内存），外置 SSD
- **基准脚本**：`backend/examples/perf_profile.rs`（`cargo run --release --example perf_profile`）
- **数据规模**：5,000 条逻辑资产 + 5,000 条 `file_instances` + 5,000 条 768 维 `SigLIP2` 二进制向量 + 5,000 条 FTS5 文档 + 5,000 条画质/去重/隐私信号 + 25 个真实 `test-media/` 文件稳态增量扫盘

## 2. 优化前后实测对比（Release）

| 核心链路 | 优化前 Baseline | 优化后 After | 实测提升 | 核心优化手段 |
| :--- | ---: | ---: | ---: | :--- |
| `library.rescan_root` 稳态巡检（25 真实文件） | `55.53 ms` | **`2.95 ms`** | **18.8×** | `scan_root_incremental` 仅比对 `(byte_size, mtime_ns)`，未变更文件零打开/零哈希/零 EXIF 与 AVFoundation 探测 |
| `search.query` FTS + 语义混合检索（5K 热查询） | `45.13 ms` | **`5.71 ms`** | **7.9×** | `SigLIP2` 零分配 4 路展开小端 BLOB 点积（`row.get_ref().as_blob()`）+ 64 条查询向量 LRU 缓存 + `select_nth_unstable` Top-K |
| `search.query` 0-FTS 纯语义检索（5K 热查询） | `46.14 ms` | **`6.25 ms`** | **7.4×** | 语义与个人原型通道前置，仅在综合命中 `<12` 时才触发 2,000 行模糊兜底扫描 |
| `assets.list` 照片墙分页（120 项/页，5K 资产） | `8.06 ms` | **`2.30 ms`** | **3.5×** | CTE 延迟回表分页（先切片 120 行再 JOIN `file_instances`）+ `COALESCE(captured_at, imported_at)` 表达式覆盖索引 |
| `albums.list` 12 个智能相簿统计（5K 资产） | `12.99 ms` | **`4.98 ms`** | **2.6×** | 6 个核心智能相簿合并为单次 `SUM(CASE ...)` 扫描 + 复用 `analysis_media_fingerprints` 索引 + `ocr_text` / `potags_privacy_guard` 部分索引 |
| 进程峰值 RSS（5K 资产 + SigLIP2 Text） | `1319.4 MB` | **`1305.1 MB`** | **-14.3 MB** | ORT `with_inter_threads(1)` + `with_memory_pattern(true)` |

## 3. 门禁与稳定性确认
- `bash scripts/verify.sh`：**PASS**（53 个生产源码文件 **0 WARN / 0 FAIL**，Rust/Obj-C **0 编译警告**，后端 51/51 + MCP 5/5 = **56/56 测试全绿**）。
- `debug/potagsd` 与 `release/potagsd` 均已基于优化后最新源码重新编译就位。
