# Apple App（macOS 原生 SwiftUI 客户端）

职责：Liquid Glass 原生浏览体验、故事感 Storyboard 编排、按需空间预览、人物与待确认交互。  
约束：通过 `../contracts/` 与后端解耦，不直接在 SwiftUI 主线程执行文件扫描或 SQLite I/O。
