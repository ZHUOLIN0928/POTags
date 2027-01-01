import Foundation
import CoreGraphics

public enum ThumbnailRequestPriority: Sendable {
    /// 当前可见单元格/大图：LIFO 栈优先调度（最新滚动停靠的照片最先出图）
    case visible
    /// 后台预取：低优队列，仅在有空闲槽位时执行
    case prefetch
}

/// 获得解码槽位后的归还凭据，避免 `.prefetch` 提权为 `.visible` 后释放时错减 `activePrefetch`
struct DecodeSlotLease: Sendable {
    let wasPrefetch: Bool
    let isRaw: Bool
}

/// 可取消、支持可视提权与 RAW 并发限流的解码调度器
actor PriorityDecodeLimiter {
    private struct Waiter {
        let id: UUID
        let isRaw: Bool
        let continuation: CheckedContinuation<DecodeSlotLease?, Never>
    }

    private let maxTotal: Int
    private let maxPrefetch: Int
    private let maxRaw: Int
    private let guaranteedPrefetchSlots: Int

    private var activeTotal: Int = 0
    private var activePrefetch: Int = 0
    private var activeRaw: Int = 0

    private var visibleStack: [Waiter] = []
    private var prefetchQueue: [Waiter] = []

    init(maxTotal: Int = 12, maxPrefetch: Int = 4, maxRaw: Int = 2) {
        self.maxTotal = maxTotal
        self.maxPrefetch = maxPrefetch
        self.maxRaw = maxRaw
        self.guaranteedPrefetchSlots = maxTotal > maxPrefetch ? min(2, maxPrefetch) : 0
    }

    func acquire(waiterId: UUID, priority: ThumbnailRequestPriority, isRaw: Bool) async -> DecodeSlotLease? {
        if Task.isCancelled { return nil }

        if canAcquireImmediately(priority: priority, isRaw: isRaw) {
            markAcquired(priority: priority, isRaw: isRaw)
            return DecodeSlotLease(wasPrefetch: priority == .prefetch, isRaw: isRaw)
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                let waiter = Waiter(id: waiterId, isRaw: isRaw, continuation: continuation)
                switch priority {
                case .visible:
                    visibleStack.append(waiter)
                case .prefetch:
                    prefetchQueue.append(waiter)
                    while prefetchQueue.count > 160 {
                        let dropped = prefetchQueue.removeFirst()
                        dropped.continuation.resume(returning: nil)
                    }
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterId) }
        }
    }

    /// 当可见单元格命中正在排队的 `.prefetch` 任务时，立刻提权至 `visibleStack` 顶部
    func promoteToVisible(waiterId: UUID) {
        guard let idx = prefetchQueue.firstIndex(where: { $0.id == waiterId }) else { return }
        let waiter = prefetchQueue.remove(at: idx)
        visibleStack.append(waiter)
        dispatchNextIfPossible()
    }

    func release(_ lease: DecodeSlotLease) {
        activeTotal = max(0, activeTotal - 1)
        if lease.wasPrefetch {
            activePrefetch = max(0, activePrefetch - 1)
        }
        if lease.isRaw {
            activeRaw = max(0, activeRaw - 1)
        }
        dispatchNextIfPossible()
    }

    /// 供单元测试检查活跃槽位计数是否严格归零
    func activeCountsForTesting() -> (total: Int, prefetch: Int, raw: Int) {
        (activeTotal, activePrefetch, activeRaw)
    }

    private func cancelWaiter(id: UUID) {
        if let idx = visibleStack.firstIndex(where: { $0.id == id }) {
            let w = visibleStack.remove(at: idx)
            w.continuation.resume(returning: nil)
            return
        }
        if let idx = prefetchQueue.firstIndex(where: { $0.id == id }) {
            let w = prefetchQueue.remove(at: idx)
            w.continuation.resume(returning: nil)
        }
    }

    private func canAcquireImmediately(priority: ThumbnailRequestPriority, isRaw: Bool) -> Bool {
        guard activeTotal < maxTotal else { return false }
        if isRaw && activeRaw >= maxRaw { return false }
        let activeVisible = activeTotal - activePrefetch
        switch priority {
        case .visible:
            if activeVisible < maxTotal - guaranteedPrefetchSlots {
                return true
            }
            return prefetchQueue.isEmpty && activePrefetch == 0
        case .prefetch:
            guard activePrefetch < maxPrefetch else { return false }
            if activePrefetch < guaranteedPrefetchSlots {
                return true
            }
            return visibleStack.isEmpty
        }
    }

    private func markAcquired(priority: ThumbnailRequestPriority, isRaw: Bool) {
        activeTotal += 1
        if priority == .prefetch {
            activePrefetch += 1
        }
        if isRaw {
            activeRaw += 1
        }
    }

    private func dispatchNextIfPossible() {
        while activeTotal < maxTotal {
            let activeVisible = activeTotal - activePrefetch
            if activeVisible < maxTotal - guaranteedPrefetchSlots,
               let vIdx = visibleStack.lastIndex(where: { !$0.isRaw || activeRaw < maxRaw }) {
                let nextVisible = visibleStack.remove(at: vIdx)
                markAcquired(priority: .visible, isRaw: nextVisible.isRaw)
                nextVisible.continuation.resume(
                    returning: DecodeSlotLease(wasPrefetch: false, isRaw: nextVisible.isRaw)
                )
            } else if activePrefetch < guaranteedPrefetchSlots,
                      let pIdx = prefetchQueue.firstIndex(where: { !$0.isRaw || activeRaw < maxRaw }) {
                let nextPrefetch = prefetchQueue.remove(at: pIdx)
                markAcquired(priority: .prefetch, isRaw: nextPrefetch.isRaw)
                nextPrefetch.continuation.resume(
                    returning: DecodeSlotLease(wasPrefetch: true, isRaw: nextPrefetch.isRaw)
                )
            } else if let vIdx = visibleStack.lastIndex(where: { !$0.isRaw || activeRaw < maxRaw }) {
                let nextVisible = visibleStack.remove(at: vIdx)
                markAcquired(priority: .visible, isRaw: nextVisible.isRaw)
                nextVisible.continuation.resume(
                    returning: DecodeSlotLease(wasPrefetch: false, isRaw: nextVisible.isRaw)
                )
            } else if activePrefetch < maxPrefetch,
                      let pIdx = prefetchQueue.firstIndex(where: { !$0.isRaw || activeRaw < maxRaw }) {
                let nextPrefetch = prefetchQueue.remove(at: pIdx)
                markAcquired(priority: .prefetch, isRaw: nextPrefetch.isRaw)
                nextPrefetch.continuation.resume(
                    returning: DecodeSlotLease(wasPrefetch: true, isRaw: nextPrefetch.isRaw)
                )
            } else {
                break
            }
        }
    }
}

/// 引用计数单飞去重表：
/// - 所有调用方取消时自动取消底层解码任务，彻底消灭滚动僵尸解码；
/// - 可见请求命中预取任务时立即触发 `promoteToVisible` 防止优先级倒置。
actor InFlightRegistry {
    private struct Entry {
        let taskId: UUID
        let limiterWaiterId: UUID
        let task: Task<CGImage?, Never>
        var priority: ThumbnailRequestPriority
        var callers: Set<UUID>
    }

    private var entries: [String: Entry] = [:]

    struct JoinResult {
        let task: Task<CGImage?, Never>
        let promotedWaiterId: UUID?
    }

    func join(
        key: String,
        callerId: UUID,
        priority: ThumbnailRequestPriority,
        create: @escaping @Sendable (UUID, UUID) -> Task<CGImage?, Never>
    ) -> JoinResult {
        if var existing = entries[key] {
            existing.callers.insert(callerId)
            var promoted: UUID?
            if priority == .visible && existing.priority == .prefetch {
                existing.priority = .visible
                promoted = existing.limiterWaiterId
            }
            entries[key] = existing
            return JoinResult(task: existing.task, promotedWaiterId: promoted)
        }

        let taskId = UUID()
        let limiterWaiterId = UUID()
        let task = create(taskId, limiterWaiterId)
        entries[key] = Entry(
            taskId: taskId,
            limiterWaiterId: limiterWaiterId,
            task: task,
            priority: priority,
            callers: [callerId]
        )
        return JoinResult(task: task, promotedWaiterId: nil)
    }

    func leave(key: String, callerId: UUID) {
        guard var existing = entries[key] else { return }
        existing.callers.remove(callerId)
        if existing.callers.isEmpty {
            existing.task.cancel()
            entries.removeValue(forKey: key)
        } else {
            entries[key] = existing
        }
    }

    func finish(key: String, taskId: UUID) {
        if entries[key]?.taskId == taskId {
            entries.removeValue(forKey: key)
        }
    }
}
