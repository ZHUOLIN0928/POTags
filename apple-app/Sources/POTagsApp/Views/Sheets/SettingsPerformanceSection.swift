import SwiftUI

/// 设置 -> 智能整理 -> 性能预算与闲时判定规则卡片
struct SettingsPerformanceSection: View {
    @Bindable var store: AppStore

    private let memoryOptions: [LiquidGlassMenuOption<Int>] = [
        LiquidGlassMenuOption(title: "1 GB（轻载）", value: 1024),
        LiquidGlassMenuOption(title: "2 GB（均衡）", value: 2048),
        LiquidGlassMenuOption(title: "4 GB（推荐）", value: 4096),
        LiquidGlassMenuOption(title: "6 GB（高性能）", value: 6144),
        LiquidGlassMenuOption(title: "8 GB（大内存）", value: 8192),
        LiquidGlassMenuOption(title: "自适应不限", value: 0)
    ]

    private let concurrencyOptions: [LiquidGlassMenuOption<Int>] = [
        LiquidGlassMenuOption(title: "节能（1 线程）", value: 1),
        LiquidGlassMenuOption(title: "均衡（2 线程）", value: 2),
        LiquidGlassMenuOption(title: "高效（4 线程）", value: 4),
        LiquidGlassMenuOption(title: "全速（6 线程）", value: 6)
    ]

    private let idleWaitOptions: [LiquidGlassMenuOption<Int>] = [
        LiquidGlassMenuOption(title: "5 秒无操作", value: 5),
        LiquidGlassMenuOption(title: "15 秒无操作", value: 15),
        LiquidGlassMenuOption(title: "30 秒无操作", value: 30),
        LiquidGlassMenuOption(title: "1 分钟无操作", value: 60),
        LiquidGlassMenuOption(title: "3 分钟无操作", value: 180),
        LiquidGlassMenuOption(title: "5 分钟无操作", value: 300)
    ]

    private let idleCPUOptions: [LiquidGlassMenuOption<Int>] = [
        LiquidGlassMenuOption(title: "低于 35%", value: 35),
        LiquidGlassMenuOption(title: "低于 55%", value: 55),
        LiquidGlassMenuOption(title: "低于 75%", value: 75),
        LiquidGlassMenuOption(title: "不限制（95%）", value: 95)
    ]

    private let modelTTLOptions: [LiquidGlassMenuOption<Int>] = [
        LiquidGlassMenuOption(title: "30 秒", value: 30),
        LiquidGlassMenuOption(title: "1 分钟", value: 60),
        LiquidGlassMenuOption(title: "2 分钟", value: 120),
        LiquidGlassMenuOption(title: "5 分钟", value: 300),
        LiquidGlassMenuOption(title: "常驻不卸载", value: 0)
    ]

    var body: some View {
        @Bindable var perf = store.performancePrefs
        VStack(alignment: .leading, spacing: 18) {
            SettingsGroupCard("性能与内存预算") {
                SettingsPickerRow(
                    title: "最大性能内存",
                    infoHint: "允许本地整理引擎在全力/自动模式下使用的内存上限；调高后可并发处理更大批次并保持模型常驻，显著提升整理速度。",
                    selection: $perf.maxMemoryBudgetMB,
                    options: memoryOptions
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "全力处理并发度",
                    infoHint: "控制哈希校验、离线缩略图与识别批次的并行线程数。",
                    selection: $perf.workerConcurrency,
                    options: concurrencyOptions
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "模型闲置卸载时长",
                    infoHint: "无推理任务时保留 ONNX 模型在内存中的时长；设为常驻可消除重复冷启动耗时。",
                    selection: $perf.modelUnloadTTLSeconds,
                    options: modelTTLOptions
                )
            }

            SettingsGroupCard("闲时判定规则") {
                SettingsPickerRow(
                    title: "空闲等待时长",
                    infoHint: "连续没有键盘和鼠标操作达到该时长后，系统判定设备进入「闲时」并自动运行重型识别。",
                    selection: $perf.idleThresholdSeconds,
                    options: idleWaitOptions
                )
                SettingsRowDivider()
                SettingsToggleRow(
                    title: "仅接通外接电源时算闲时",
                    infoHint: "开启后，使用电池供电时不会自动触发闲时重型模型推理。",
                    isOn: $perf.idleRequireACPower
                )
                SettingsRowDivider()
                SettingsPickerRow(
                    title: "闲时系统 CPU 占用上限",
                    infoHint: "只有系统整体 CPU 低于此阈值时才视为闲时，避免与其他重负载软件抢占算力。",
                    selection: $perf.idleMaxCPUPercent,
                    options: idleCPUOptions
                )
            }
        }
        .onChange(of: perf.maxMemoryBudgetMB) { _, _ in syncPerf() }
        .onChange(of: perf.workerConcurrency) { _, _ in syncPerf() }
        .onChange(of: perf.idleThresholdSeconds) { _, _ in syncPerf() }
        .onChange(of: perf.idleRequireACPower) { _, _ in syncPerf() }
        .onChange(of: perf.idleMaxCPUPercent) { _, _ in syncPerf() }
        .onChange(of: perf.modelUnloadTTLSeconds) { _, _ in syncPerf() }
    }

    private func syncPerf() {
        Task { await store.syncPerformanceConfigToDaemon() }
    }
}
