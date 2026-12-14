# 可重复的视频实用场景回归（v1）

不需要原作者的素材目录。用 Python 3.9+ 标准库、[FFmpeg 与 ffprobe](https://ffmpeg.org/download.html)
（已测 7.1.6，需 lavfi、libx264、AAC、display_rotation）生成约 92 KiB 的临时媒体。
FFmpeg 只负责**测试素材和独立对照**，不会成为 POTags 的运行时依赖。

仓库根目录运行：

```sh
# 只检验测试判据（包含预期失败输入）
python3 -B -m unittest discover -s scripts/video-regression -v
# 只生成素材、校验编码后的事实；明确跳过应用
python3 -B scripts/video-regression/run.py --oracle-only
# 实测本次构建的后端（自定义了 CARGO_TARGET_DIR 时替换二进制路径）
cargo build --locked --manifest-path backend/Cargo.toml --bin potagsd
python3 -B scripts/video-regression/run.py --potagsd backend/target/debug/potagsd
```

默认自动清理；加 `--generate-dir /tmp/potags-clips-001` 则保留到**不存在**的新目录，
素材在其 `media/` 下。只索引该目录，另建临时 HOME、数据库和 ORT 缓存；若需本地模型，
可在执行前设置绝对路径 `POTAGS_MODEL_DIR`。运行时无需联网。异常、超时或不满足判据均非零退出。

| 样本 | 已编码媒体的预期 | macOS 后端判据 |
|---|---|---|
| chroma.mp4 | 6 秒，同一网格、相同 Rec.709 亮度，2、4 秒仅改变色度 | 三段各保留代表帧，不因灰度相似合并 |
| cuts.mp4 | 5.7 秒，2、4 秒换色和图案；440 Hz 纯音位于 1–2 秒与最后 200 ms | 保留两个活动区间及三镜头；尾窗不丢失、不越界 |
| portrait.mov | 3 秒无音轨；编码 320×180，显示矩阵旋转 90° | 显示 180×320，无伪造音频活动 |
| vfr.mp4 | 66 秒，约 33 秒由 8 变 4 fps，22、44 秒切换 | 时间依据 PTS 而非固定帧号，三个镜头均覆盖 |
| broken.mp4 | cuts.mp4 前 512 字节，缺少 moov | 时间线标记失败，无空成功信号，同库其余视频不受影响 |

1. 先用 ffprobe 读取时长、音轨、旋转和帧时间戳，FFmpeg 全帧解码比对主色及亮度、
   检验 PCM 音段。文件 SHA-256 在每次运行前后比较，不要求跨编码器版本逐字节一致。
2. 通过真实 `potagsd --stdio` 调用建库、立即调度、任务状态、视频相册与详情，
   用只读 SQLite 确认哈希/能力落盘。每个视频都须获得独立的已验证 b3 ID。
   180 秒超时。输出 scan_ms 为建库返回时间，ready_ms 为从建库起到轮询发现结果的时间
   （200 ms 粒度，含调度等待，**不是**模型推理基准）。
3. macOS 检查片段与代表帧有序、在时长范围内，音频标记按半开区间计算。
   时长容差 130 ms，切换定位容差为一个采样步长（短片 1 秒，VFR 2.5 秒）；
   活跃区间必须与真实纯音相交，纯音刻意对齐 500 ms 窗边界与片尾，端点只容忍 125 ms 编码/解码偏移。非 macOS 只验证 RPC 入库、
   哈希及未伪造时间线，明确跳过 AVFoundation、模型和时间线判据。
4. 模型包可用性、实际存有向量的片段数及 ASR 状态单独报告。纯音不是语音，
   不能以此证明语音转写、OCR、语义搜索质量、真实相机兼容性或硬件加速收益。
