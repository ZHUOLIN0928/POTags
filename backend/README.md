# Backend（Rust 核心引擎）

职责：BLAKE3 内容指纹与 `asset_id` 映射、外置 SQLite 事务迁移、`.xmp` sidecar 读写、CLI/RPC 服务。  
约束：严格遵循 `../contracts/`，所有构建前先执行 `source ../scripts/dev-env.sh`。
