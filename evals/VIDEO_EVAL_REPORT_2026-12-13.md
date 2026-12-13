# POTags v2 视频解析管线真实素材基准报告（2026-12-13）

- **测试基线**：`feat/backend-core`（TASK-006，Apple M4 / 16GB 统一内存 / macOS 27.2.1）
- **核心架构**：复用 macOS 原生 `AVFoundation` / `VideoToolbox` 硬件抽帧 + `AVAssetReader` 16kHz 音频活跃段 + 自适应稀疏降帧 & 模糊废帧过滤 & `image_hasher` pHash 镜头去冗余合并 → **100% 复用照片管线（Vision OCR / YOLOX-S / SigLIP2）** → 写入 `analysis_video_segments` 统一时间轴与视频级语义向量（零 ffmpeg、零 Python）。
- **复现命令**：
  ```bash
  source scripts/dev-env.sh
  export ORT_CACHE_DIR="$POTAGS_MODEL_DIR/ort-cache"
  cargo run --manifest-path backend/Cargo.toml --example video_eval_bench --release
  ```

## 5 段 313.6 MB 真实视频实测数据

- **快速入库（含真实时长与自然旋转宽高探测）**：**24 ms**
- **全套分析总耗时（含 313.6MB BLAKE3 校验 + 离线封面 + 抽帧去冗余 + OCR/YOLOX/SigLIP2 + 音频段）**：**11.22 s**
- **视频开放语义搜图**（`"城市夜景灯光"`, `media_kind = "video"`）：**78 ms** 命中 `20260818_212445_iPhone17.mov`
- **进程物理内存（RSS）**：启动 `9.1 MB` → **峰值 `1,436.8 MB`（~1.40 GB）** → 卸载 3 模型后 **`1,081.6 MB`**（回落 355 MB，稳守 16GB 红线）

| 真实视频样本 | 规格 | 原始估算帧数 | 抽样帧 | 压缩代表段 | 帧压缩率 | 音频活跃段 | 语义定位区间 |
| :--- | :--- | :---: | :---: | :---: | :---: | :---: | :--- |
| `20260818_212445_iPhone17.mov` | 4.0s · 1920×1080 @ 24fps | ~97 | 4 | **1** | **97.0×** | 1 | `[0.2s – 4.0s]` |
| `20260818_204821_iPhone17.mov` | 1.9s · 1080×1920 @ 30fps | ~58 | 2 | **2** | **29.0×** | 1 | `[1.2s – 1.9s]` |
| `20260818_213832_Video.mov` | 17.1s · 1920×1080 @ 30fps | ~514 | 12 | **6** | **85.7×** | 1 | `[0.2s – 4.8s]` |
| `20260818_225446_DJI.mp4` | 24.0s · 1080×1920 @ 60fps | ~1,438 | 16 | **8** | **179.8×** | 2 | `[18.2s – 19.8s]` |
| `20260818_225730_iPhone.mp4` | 34.2s · 2160×3840 @ 60fps | ~2,052 | 23 | **8** | **256.5×** | 1 | `[21.2s – 24.2s]` |
