# Contracts（跨端契约唯一事实源）

本目录是 `backend/`、`ml-engines/`、`mcp-server/` 与 `apple-app/` 之间的唯一接口标准：
- `db/`：外置 SQLite DDL 与版本迁移规范
  - `schema_v1.sql`：冻结的 v1.0 核心表与 FTS5 契约（`schema_revision = 1`）。
  - 运行时扩展表（`analysis_*`、`job_checkpoints`、复合覆盖索引与扫描缓存表）由后端 `backend/src/db.rs` 与 `backend/src/db_migrations.rs` 幂等维护，当前内部扩展修订号为 `backend_internal_schema_rev = 3`（向后兼容 v1.0 核心表）。
- `rpc/`：跨进程 / CLI / XPC JSON Schema（通过 `scripts/check-contract-parity.py --strict` 与 `backend/src/rpc.rs` 保持 100% 方法对齐）
  - `protocol_v1.json`：核心 v1 RPC 协议（`system.ping`、库创建/重命名/合并/迁移、资产列表/详情/信号写入、分阶段搜索、相簿列表、任务状态/策略/提权、导出恢复、保险箱状态与恢复密钥）。
  - `vault_v1.json`：私密保险箱初始化、解锁/锁定、改密、移入/移出、列表与临时解密预览。
  - `mutations_and_people_v1.json`：单资产更新、废纸篓软删除/恢复、用户相簿增删改、人物聚类/主动核验及地点坐标点位查询（`places.points`）。
  - `library_and_jobs_v1.json`：多库枚举与监听根目录管理、索引清理、增量扫盘、任务暂停/重试/重算/性能配置及事件流订阅（`events.subscribe`）。
  - `backup_audit_v1.json`：只读备份覆盖审计（`assets.backup_audit`）。
  - `batch_edit.json`：批量评分/标签与撤销历史（`assets.batch_*`）。
  - `clock_v1.json`：照片时钟对齐预览/应用/历史/撤销（`clock.*`）。
  - `resumable_export.json`：断点续传原片导出（`export.*_resumable` / `export.resume` / `export.dismiss`）。
- `mcp/`：To-Agent MCP 工具输入输出 Schema 与脱敏规则
- `fixtures/`：各端单测共同消费的黄金样例 JSON

> 修改本目录任何文件前，必须先在 `../agents/RFC/` 提交提案并经确认。
