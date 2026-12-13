# Contracts（跨端契约唯一事实源）

本目录是 `backend/`、`ml-engines/`、`mcp-server/` 与 `apple-app/` 之间的唯一接口标准：
- `db/`：外置 SQLite DDL 与版本迁移规范
- `rpc/`：跨进程 / CLI / XPC JSON Schema
- `mcp/`：To-Agent MCP 工具输入输出 Schema 与脱敏规则
- `fixtures/`：各端单测共同消费的黄金样例 JSON

> 修改本目录任何文件前，必须先在 `../agents/RFC/` 提交提案并经确认。
