import Foundation

/// 独立的性能预算、闲时判定规则与扩展模型包开关子存储（零观察爆炸半径，实时同步至后端引擎）
@MainActor
@Observable
public final class PerformancePreferences {
    @ObservationIgnored private let defaults: UserDefaults

    /// 后端推理与缓存最大内存预算（MB；0 表示跟随系统可用内存自适应）
    public var maxMemoryBudgetMB: Int {
        didSet { defaults.set(maxMemoryBudgetMB, forKey: Key.maxMemoryBudgetMB) }
    }
    /// 全力处理时的并行工作线程数（1 / 2 / 4 / 6）
    public var workerConcurrency: Int {
        didSet { defaults.set(workerConcurrency, forKey: Key.workerConcurrency) }
    }
    /// 无键鼠操作超过多少秒后判定设备进入「闲时」
    public var idleThresholdSeconds: Int {
        didSet { defaults.set(idleThresholdSeconds, forKey: Key.idleThresholdSeconds) }
    }
    /// 闲时模式是否要求设备接通外接电源
    public var idleRequireACPower: Bool {
        didSet { defaults.set(idleRequireACPower, forKey: Key.idleRequireACPower) }
    }
    /// 闲时判定允许的系统最高 CPU 占用率（%）
    public var idleMaxCPUPercent: Int {
        didSet { defaults.set(idleMaxCPUPercent, forKey: Key.idleMaxCPUPercent) }
    }
    /// 本地 ONNX 模型闲置自动释放时长（秒；0 表示常驻不卸载）
    public var modelUnloadTTLSeconds: Int {
        didSet { defaults.set(modelUnloadTTLSeconds, forKey: Key.modelUnloadTTLSeconds) }
    }

    // 扩展模型包启用状态（引导流与设置页共享）
    public var enableSigLIP2Pack: Bool {
        didSet { defaults.set(enableSigLIP2Pack, forKey: Key.enableSigLIP2Pack) }
    }
    public var enableYOLOXPack: Bool {
        didSet { defaults.set(enableYOLOXPack, forKey: Key.enableYOLOXPack) }
    }
    public var enableFacesONNXPack: Bool {
        didSet { defaults.set(enableFacesONNXPack, forKey: Key.enableFacesONNXPack) }
    }
    public var enableNSFWPack: Bool {
        didSet { defaults.set(enableNSFWPack, forKey: Key.enableNSFWPack) }
    }

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let savedMem = defaults.object(forKey: Key.maxMemoryBudgetMB) as? Int
        self.maxMemoryBudgetMB = savedMem ?? 4096
        let savedConc = defaults.integer(forKey: Key.workerConcurrency)
        self.workerConcurrency = (1...8).contains(savedConc) ? savedConc : 4
        let savedIdle = defaults.object(forKey: Key.idleThresholdSeconds) as? Int
        self.idleThresholdSeconds = savedIdle ?? 30
        self.idleRequireACPower = defaults.object(forKey: Key.idleRequireACPower) as? Bool ?? false
        let savedCpu = defaults.integer(forKey: Key.idleMaxCPUPercent)
        self.idleMaxCPUPercent = (20...95).contains(savedCpu) ? savedCpu : 55
        let savedTTL = defaults.object(forKey: Key.modelUnloadTTLSeconds) as? Int
        self.modelUnloadTTLSeconds = savedTTL ?? 120

        self.enableSigLIP2Pack = defaults.object(forKey: Key.enableSigLIP2Pack) as? Bool ?? true
        self.enableYOLOXPack = defaults.object(forKey: Key.enableYOLOXPack) as? Bool ?? true
        self.enableFacesONNXPack = defaults.object(forKey: Key.enableFacesONNXPack) as? Bool ?? true
        self.enableNSFWPack = defaults.object(forKey: Key.enableNSFWPack) as? Bool ?? true
    }

    public func isPackEnabled(_ pack: LocalModelPackID) -> Bool {
        switch pack {
        case .siglip2: return enableSigLIP2Pack
        case .yolox: return enableYOLOXPack
        case .faces: return enableFacesONNXPack
        case .nsfw: return enableNSFWPack
        }
    }

    public func setPackEnabled(_ pack: LocalModelPackID, enabled: Bool) {
        switch pack {
        case .siglip2: enableSigLIP2Pack = enabled
        case .yolox: enableYOLOXPack = enabled
        case .faces: enableFacesONNXPack = enabled
        case .nsfw: enableNSFWPack = enabled
        }
    }

    private enum Key {
        static let maxMemoryBudgetMB = "potags.perf.maxMemoryBudgetMB"
        static let workerConcurrency = "potags.perf.workerConcurrency"
        static let idleThresholdSeconds = "potags.perf.idleThresholdSeconds"
        static let idleRequireACPower = "potags.perf.idleRequireACPower"
        static let idleMaxCPUPercent = "potags.perf.idleMaxCPUPercent"
        static let modelUnloadTTLSeconds = "potags.perf.modelUnloadTTLSeconds"
        static let enableSigLIP2Pack = "potags.pack.siglip2"
        static let enableYOLOXPack = "potags.pack.yolox"
        static let enableFacesONNXPack = "potags.pack.faces"
        static let enableNSFWPack = "potags.pack.nsfw"
    }
}
