import Foundation
import Darwin
import IOKit.ps

/// macOS 真实进程内存与系统资源采样器（零模拟数值）：
/// - `processFootprintMB`: 当前进程真实物理内存占用（`TASK_VM_INFO.phys_footprint`）
/// - `systemCPUUsagePct`: 全机 CPU 活跃占比（`HOST_CPU_LOAD_INFO` 增量采样）
/// - `availableMemoryPct`: 系统可用内存占比（`HOST_VM_INFO64` free + inactive + purgeable）
/// - `onACPower`: IOKit 真实供电状态
public enum SystemResourceMetrics {
    public struct Snapshot: Sendable {
        public let processFootprintMB: Int
        public let systemCPUUsagePct: Double
        public let availableMemoryPct: Double
        public let onACPower: Bool
    }

    private struct CPUSample {
        let user: UInt64
        let system: UInt64
        let idle: UInt64
        let nice: UInt64
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastCPUSample: CPUSample?
    nonisolated(unsafe) private static var lastCPUPct: Double = 0

    public static func sample() -> Snapshot {
        Snapshot(
            processFootprintMB: currentProcessFootprintMB(),
            systemCPUUsagePct: currentSystemCPUUsagePct(),
            availableMemoryPct: currentAvailableMemoryPct(),
            onACPower: isOnACPower()
        )
    }

    public static func currentProcessFootprintMB() -> Int {
        var vmInfo = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), intPtr, &count)
            }
        }
        if kr == KERN_SUCCESS && vmInfo.phys_footprint > 0 {
            return max(1, Int(vmInfo.phys_footprint / (1024 * 1024)))
        }
        var basicInfo = mach_task_basic_info()
        var basicCount = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr2 = withUnsafeMutablePointer(to: &basicInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(basicCount)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &basicCount)
            }
        }
        if kr2 == KERN_SUCCESS {
            return max(1, Int(basicInfo.resident_size / (1024 * 1024)))
        }
        return 0
    }

    public static func currentAvailableMemoryPct() -> Double {
        let totalBytes = Double(ProcessInfo.processInfo.physicalMemory)
        guard totalBytes > 0 else { return 0 }
        var vmStats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &vmStats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics64(mach_host_self(), HOST_VM_INFO64, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let pageSize = Double(max(4096, sysconf(_SC_PAGESIZE)))
        let availPages = Double(vmStats.free_count) + Double(vmStats.inactive_count) + Double(vmStats.purgeable_count)
        let pct = (availPages * pageSize / totalBytes) * 100.0
        return (min(100.0, max(0.0, pct)) * 10.0).rounded() / 10.0
    }

    public static func currentSystemCPUUsagePct() -> Double {
        var cpuInfo = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &cpuInfo) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        let cur = CPUSample(
            user: UInt64(cpuInfo.cpu_ticks.0),
            system: UInt64(cpuInfo.cpu_ticks.1),
            idle: UInt64(cpuInfo.cpu_ticks.2),
            nice: UInt64(cpuInfo.cpu_ticks.3)
        )
        lock.lock()
        defer { lock.unlock() }
        if let prev = lastCPUSample {
            let dUser = cur.user &- prev.user
            let dSys = cur.system &- prev.system
            let dIdle = cur.idle &- prev.idle
            let dNice = cur.nice &- prev.nice
            let total = dUser &+ dSys &+ dIdle &+ dNice
            if total > 0 {
                let busy = dUser &+ dSys &+ dNice
                let pct = (Double(busy) / Double(total)) * 100.0
                lastCPUPct = (min(100.0, max(0.0, pct)) * 10.0).rounded() / 10.0
            }
        }
        lastCPUSample = cur
        return lastCPUPct
    }

    public static func isOnACPower() -> Bool {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else {
            return true
        }
        if let type = IOPSGetProvidingPowerSourceType(blob)?.takeUnretainedValue() as String? {
            return type == kIOPSACPowerValue
        }
        return true
    }
}
