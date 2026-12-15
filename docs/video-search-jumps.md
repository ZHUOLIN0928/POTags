# 在已有搜索结果中定位多个视频片段

本候选只读取已索引的分段，不解码原片、不改数据库结构，也不新增 RPC 或 MCP 工具。原有视频级召回、过滤和排序保留，命中片段只在结果页内计算。

## 返回值

调用现有 `search.query`（例如 `{"library_id":"main","query":"bridge sunset","filters":{"media_kind":"video"},"limit":12}`）。一条命中的视频仍占一个结果。原有 `matched_segment` 是本地首选片段，继续包含原先的摘录或语义分。新增可选 `matched_segments` 仅含跳转元数据，示例：

```json
[
  {"source":"asr_transcript","start_ms":4100,"end_ms":6600,"seek_ms":4100},
  {"source":"video_ocr_object","start_ms":9000,"end_ms":21000,"seek_ms":18750}
]
```

- 保留优先级：字幕先于画面。同一来源按匹配词项数降序，同分保留索引先后。相同跳转时间只出现一次，最多 5 个。没有定位依据时两个字段都省略，不虚构时间戳。
- 字幕从句首播放；OCR/物体优先使用区间内实际代表帧，区间外的无效关键帧退回片段起点。没有文字或物体命中时，保留已有的 macOS 单一语义片段回退，不代表有多段语义或逐帧检索。
- `potags_search_photos` 遇到视频时可返回同一组时间点。MCP 两个命中字段只放行已知来源、数字时间及可选分数，不再转发本地首选片段中的原始字幕、OCR 或物体摘录。此处不是对其余工具或原有元数据字段作全面脱敏承诺。
- 旧端可以忽略新增字段；现有工具声明、冻结契约文件和数据库均未变更。若要在 MCP 专门按视频类型过滤，还需另行评审输入契约扩展。目前仅 RPC 已有媒体类型过滤。

## 验证

```sh
cargo test --locked --manifest-path backend/Cargo.toml --test video_matches_tests --test package_b_asr_tests --test query_ops_tests
cargo test --locked --manifest-path mcp-server/Cargo.toml
```

测试使用合成 SQLite 数据，覆盖 fast/deep/all 入口、跨库隔离、回收站、保险箱、重复与无效时间、漏掉早期弱命中后的排序、中文标点，以及真实 MCP 子进程的 JSON-RPC 标准输入输出。没有测试真实语音识别、视频解码、Apple Silicon 推理或播放延迟。不是性能优化声明。

## 原生端接入与待验

新版检视器独立显示“搜索命中”列表，即使完整时间轴或字幕尚未载入也能使用，按建议时点跳转，旧后端仅回传一个时间点时仍可使用。分阶段搜索合并时以本地素材身份为准，较晚返回的时间点即使没有改变资产排序也会显示。首次从检视器打开视频时，播放器创建后只消费一次对应的跳转。关闭、切换素材或重设图库会取消未执行的跳转；受敏感内容保护时，跳转不触发自动播放。离线素材仍能查看索引，播放需要原片可访问。

在装有 macOS SDK 的 Mac 上运行 `swift test --package-path apple-app --filter VideoSearchJumpTests` 和 `swift build --package-path apple-app`。用一条含两次同类字幕和一次画面文字的已索引视频分别验证本地镜像和 RPC 模式；检查点按时定位、切换图库、撤销搜索、键盘与 VoiceOver。Linux 的语法解析及样式门禁不代替这些原生验证。
