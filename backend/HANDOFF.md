# POTags v2 后端交付与 Gemini 接手说明

交付日期为 2026 年 12 月 13 日。工作分支为 `feat/backend-core`。现有 Git worktree 位于 `/Volumes/ZHUOLIN/Project/POTags/POTags-v2/.worktrees/backend-codex`。以此分支的提交为准。前端、冻结契约和原始测试素材由各自目录管理。

## 当前可用

| 功能 | 实际行为 |
| --- | --- |
| 扫描与 BLAKE3 | 快速入库后在后台流式计算全文件哈希，再将临时 ID 晋升为 BLAKE3 ID。晋升迁移文件、已有识别信号、相簿引用和全文索引。 |
| AI 来源 | macOS ImageIO 读取 JPEG、PNG、HEIC、WebP 容器的 XMP，PNG 另读 `tEXt/iTXt/zTXt`。匹配 OpenAI、Google AI、豆包、可灵、ComfyUI 等生成器和 IPTC 标识。C2PA SDK 读取并验证 JUMBF，分别保存签名验证状态和签发信任状态。 |
| OCR | Apple Vision 返回文字和坐标。入库时使用 0.55 置信度下限及中英文字符密度过滤，清理后的文字进入 FTS5。连续中文按字索引，可搜句中短语。 |
| 目标检测 | YOLOX-S 输出 COCO 80 类中的目标框。ONNX Runtime 可使用 CoreML，保留 CPU 回退。ImageIO 在内存里生成 640 边长的缩图。目标框以归一化坐标输出。 |
| 人脸 | Apple Vision 提供脸部候选，YuNet 提取五点，基于原图裁剪对齐后由 SFace 生成 128 维向量。SQLite 持久化余弦聚类、用户标注和同名簇合并。现有模型采用 YuNet + SFace。 |
| MCP | 通过只读连接访问公开资产视图。搜索和详情排除 `encrypted_vault` 资产，详情去除路径和识别原始载荷。 |
| 模型权重 | `scripts/fetch-models.sh` 安装三份固定权重并校验 SHA-256。后端按需首次加载并复用推理会话。 |

## Gemini 本地复现

在上述 worktree 根目录的 Bash 会话中执行。将测试数据库放到共享外置盘缓存，生产库使用不同路径。

```bash
source scripts/dev-env.sh
export ORT_CACHE_DIR="$POTAGS_MODEL_DIR/ort-cache"
bash backend/scripts/fetch-models.sh
bash scripts/verify.sh
cargo run --manifest-path backend/Cargo.toml --bin potagsd -- --db "$TMPDIR/potags-handoff.sqlite" --stdio
```

本机若找不到 Cargo，可将 `/Volumes/ZHUOLIN/Project/POTags/旧的文件归档/.dev/rustup/toolchains/stable-aarch64-apple-darwin/bin` 加入 PATH。服务也能通过 `--socket` 传入自定义 Unix socket。MCP 进程通过 `POTAGS_DB` 连接已初始化的库。

- 用 `library.create` 或 `library.mount_root` 入库，使用 `jobs.status`、`assets.detail` 和 `search.query` 查看结果。
- 目标框在 `exif_extended` 信号中，`extractor_name` 为 `opencv_zoo_yolox_s`。OCR 文字行在 `ocr_text`。人脸框、人员 ID、显示名在 `face_summary` 的 `yunet_sface` 结果中。
- 通过 `assets.upsert_signal` 标注身份。传入 `signal_type=face_summary`、`extractor_name=user_identity_label`、`extractor_version=1` 和 `payload_json={"face_ordinal":0,"display_name":"姓名"}`。当前语义是命名整个现有簇，同名会合并到已有簇。单张纠正或拆簇仍需实现。

## 已验证

- 在 Mac mini 上跑通真实 JPEG 的后台入库，得到 11 个目标框和 3 张 SFace 人脸记录。早期同一张照片的热启动单阶段耗时约 204 ms（YOLOX）和 894 ms（YuNet + SFace）。该数字采自改用内存缩图前的单图实测。
- 在有效 PNG 的图像数据后注入压缩 `zTXt`，后台正确判为 AI 生成。没有复测前端报告的 4 张历史素材。
- 用受控中文 OCR 文本验证 `木栈` 可搜到 `海边木栈道`。真实照片的端到端运行未产生通过过滤的 OCR 文字。
- 将临时库资产标为 `encrypted_vault` 后，经 MCP 搜索和直接查询均无法取得该资产。
- `scripts/verify.sh` 通过。后端 12 项测试全绿，含人脸命名、OCR 噪声、压缩 PNG 元数据和 MCP 隐私隔离回归。MCP 构建通过。此 worktree 未包含 Swift 包，脚本跳过 Swift 测试。

## 待交接

1. **准确率评测**。检测、OCR、人脸评测指标已在 `src/eval.rs`。当前只有单图和受控样例，尚无新管线的标注集统计或峰值内存报告。旧库中 282 条向量对应的 202 张原始照片已无法从原路径读取，需在当前测试集上制作检测框、文字和人脸配对真值。余弦阈值 0.62 尚待实测校准。
2. **AI 来源样本与历史重跑**。分别复核 JPEG 扩展 XMP、HEIC/WebP XMP、有效及篡改的 C2PA 签名样本。当前元数据标识与签名证据分开保存。无元数据的生成图检测模型待接入。分析完成标记当前按资产保存，需补显式重跑和权重安装后的历史资产补跑。
3. **调度与模型生命周期**。后台现为单 worker、小批次，暂停及恢复通过现有 RPC 控制。系统级空闲检测、实时任务优先级、模型按需卸载和设置页连接仍待完成。SigLIP2 语义搜索、相似照片、视频抽帧及隐形水印仍待接入。
4. **人物纠正**。自动聚类目前使用增量余弦匹配。需要按人脸撤销错误归属、用稳定人员 ID 手动合并，并用真实样本验证人脸漏检与错合并。
5. **隐私库**。MCP 隔离已实现。Vault 独立加密存储、解锁授权和隐藏相簿 UI 属于后续交付。现有导出归档加密与 Vault 是独立能力。
