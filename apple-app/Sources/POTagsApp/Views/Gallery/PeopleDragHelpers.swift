import SwiftUI
import AppKit
import Observation
import POTagsCore

public enum PeopleSortOrder: String, CaseIterable, Identifiable {
    case byCount = "按照片数"
    case byName = "按姓名"
    case custom = "自定义排序"

    public var id: String { rawValue }

    func sorted(_ people: [PersonCluster], filterText: String, customOrderIds: [String]) -> [PersonCluster] {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let base = q.isEmpty ? people : people.filter { $0.name.lowercased().contains(q) }
        switch self {
        case .byCount:
            return base.sorted { $0.photoCount > $1.photoCount }
        case .byName:
            return base.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case .custom:
            let rank = Dictionary(uniqueKeysWithValues: customOrderIds.enumerated().map { ($1, $0) })
            return base.sorted { lhs, rhs in
                let l = rank[lhs.personId] ?? Int.max
                let r = rank[rhs.personId] ?? Int.max
                return l != r ? l < r : lhs.photoCount > rhs.photoCount
            }
        }
    }
}

/// 拖拽命中检测结果
struct PeopleDragHitTarget {
    let id: String
    let rect: CGRect
    let center: CGPoint
    let radius: CGFloat
    let dist: CGFloat
}

/// 人物卡片非观察几何与手势追踪容器：
/// - 避免 `.onGeometryChange` 在 120Hz 避让弹簧动画每一帧写入 `@State` 触发整树重绘；
/// - 统一托管拖拽会话令牌、命中几何计算与归位/吸收异步任务，杜绝旧任务回写新拖拽状态。
@MainActor
final class PeopleCardFrameBox {
    var frames: [String: CGRect] = [:]
    var previousDragPoint: CGPoint?
    var pendingReorderTargetId: String?
    var pendingReorderEnteredAt: Date = .distantPast
    var lastReorderSwapTime: Date = .distantPast
    var activeSessionId: UUID = UUID()
    var settleTask: Task<Void, Never>?

    func resetTracking() {
        previousDragPoint = nil
        pendingReorderTargetId = nil
        pendingReorderEnteredAt = .distantPast
    }

    func invalidateSession() {
        activeSessionId = UUID()
        settleTask?.cancel()
        settleTask = nil
    }

    func avatarGeometry(for personId: String) -> (center: CGPoint, radius: CGFloat)? {
        guard let rect = frames[personId] else { return nil }
        let radius = max(50, (rect.width - 16) * 0.5)
        let center = CGPoint(x: rect.midX, y: rect.minY + 8 + radius)
        return (center, radius)
    }

    func nearestHitTarget(
        excluding sourceId: String,
        validIds: Set<String>,
        at point: CGPoint
    ) -> PeopleDragHitTarget? {
        var hitTarget: PeopleDragHitTarget?
        for (pid, rect) in frames where pid != sourceId && validIds.contains(pid) {
            let radius = max(50, (rect.width - 16) * 0.5)
            let center = CGPoint(x: rect.midX, y: rect.minY + 8 + radius)
            guard rect.insetBy(dx: -12, dy: -8).contains(point) else { continue }
            let d = hypot(point.x - center.x, point.y - center.y)
            if hitTarget == nil || d < hitTarget!.dist {
                hitTarget = PeopleDragHitTarget(id: pid, rect: rect, center: center, radius: radius, dist: d)
            }
        }
        return hitTarget
    }

    func shouldTriggerReorderSwap(for targetId: String, now: Date = Date()) -> Bool {
        if pendingReorderTargetId != targetId {
            pendingReorderTargetId = targetId
            pendingReorderEnteredAt = now
            return false
        }
        guard now.timeIntervalSince(pendingReorderEnteredAt) >= 0.18,
              now.timeIntervalSince(lastReorderSwapTime) > 0.26 else {
            return false
        }
        lastReorderSwapTime = now
        pendingReorderTargetId = nil
        return true
    }
}

/// 隔离于 `PeopleView` 网格树的 120Hz 浮空拖拽状态：
/// - 仅被 `PeopleFloatingDragLayer` 订阅，更新 `position` 时零触发底层 `LazyVGrid` 重算。
@MainActor
@Observable
final class PeopleDragOverlayState {
    var position: CGPoint = .zero
    var diameter: CGFloat = 156
    var isMergeArmed: Bool = false
    var isAbsorbing: Bool = false
    var isSettlingBack: Bool = false

    func reset() {
        isMergeArmed = false
        isAbsorbing = false
        isSettlingBack = false
    }
}

/// 仅订阅 `PeopleDragOverlayState` 的独立浮空人物层，确保 120Hz 拖动手势局部重绘
struct PeopleFloatingDragLayer: View {
    let person: PersonCluster
    let coverFilePath: String?
    let overlayState: PeopleDragOverlayState

    var body: some View {
        FloatingDraggedPersonOverlay(
            person: person,
            coverFilePath: coverFilePath,
            isCoverOnline: coverFilePath != nil,
            diameter: overlayState.diameter,
            position: overlayState.position,
            isMergeArmed: overlayState.isMergeArmed,
            isAbsorbing: overlayState.isAbsorbing,
            isSettlingBack: overlayState.isSettlingBack
        )
    }
}

/// AppKit 拖拽安全网（仅在拖拽期间挂载）：
/// - 监听本地 `leftMouseUp`、全局跨窗口 `leftMouseUp` 及窗口/应用失焦通知；
/// - 彻底避免鼠标拖出窗口或焦点被系统抢占后 SwiftUI `DragGesture.onEnded` 丢失导致人物卡死在半空。
struct PeopleDragReleaseGuard: NSViewRepresentable {
    let isDragging: Bool
    let onForceRelease: (_ cancelMerge: Bool) -> Void

    func makeNSView(context: Context) -> GuardView {
        let view = GuardView()
        view.onForceRelease = onForceRelease
        view.setDragging(isDragging)
        return view
    }

    func updateNSView(_ nsView: GuardView, context: Context) {
        nsView.onForceRelease = onForceRelease
        nsView.setDragging(isDragging)
    }

    static func dismantleNSView(_ nsView: GuardView, coordinator: ()) {
        nsView.teardown()
    }

    final class GuardView: NSView {
        var onForceRelease: ((_ cancelMerge: Bool) -> Void)?
        private var isDraggingActive: Bool = false
        nonisolated(unsafe) private var localMonitor: Any?
        nonisolated(unsafe) private var globalMonitor: Any?
        nonisolated(unsafe) private var resignKeyObserver: NSObjectProtocol?
        nonisolated(unsafe) private var appResignObserver: NSObjectProtocol?

        func setDragging(_ active: Bool) {
            isDraggingActive = active
            if active {
                if window != nil {
                    installMonitors()
                }
            } else {
                teardown()
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil && isDraggingActive {
                installMonitors()
            } else if window == nil {
                teardown()
            }
        }

        private func installMonitors() {
            if localMonitor == nil {
                localMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                    if let self {
                        Task { @MainActor in
                            self.triggerRelease(cancelMerge: false)
                        }
                    }
                    return event
                }
            }

            if globalMonitor == nil {
                globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
                    guard let self else { return }
                    Task { @MainActor in
                        self.triggerRelease(cancelMerge: true)
                    }
                }
            }

            if resignKeyObserver == nil, let hostWindow = window {
                resignKeyObserver = NotificationCenter.default.addObserver(
                    forName: NSWindow.didResignKeyNotification,
                    object: hostWindow,
                    queue: .main
                ) { [weak self] _ in
                    guard let self else { return }
                    Task { @MainActor in
                        self.triggerRelease(cancelMerge: true)
                    }
                }
            }

            if appResignObserver == nil {
                appResignObserver = NotificationCenter.default.addObserver(
                    forName: NSApplication.didResignActiveNotification,
                    object: nil,
                    queue: .main
                ) { [weak self] _ in
                    guard let self else { return }
                    Task { @MainActor in
                        self.triggerRelease(cancelMerge: true)
                    }
                }
            }
        }

        private func triggerRelease(cancelMerge: Bool) {
            guard isDraggingActive else { return }
            onForceRelease?(cancelMerge)
        }

        func teardown() {
            isDraggingActive = false
            if let monitor = localMonitor {
                NSEvent.removeMonitor(monitor)
                localMonitor = nil
            }
            if let monitor = globalMonitor {
                NSEvent.removeMonitor(monitor)
                globalMonitor = nil
            }
            if let observer = resignKeyObserver {
                NotificationCenter.default.removeObserver(observer)
                resignKeyObserver = nil
            }
            if let observer = appResignObserver {
                NotificationCenter.default.removeObserver(observer)
                appResignObserver = nil
            }
        }

        deinit {
            if let monitor = localMonitor { NSEvent.removeMonitor(monitor) }
            if let monitor = globalMonitor { NSEvent.removeMonitor(monitor) }
            if let observer = resignKeyObserver { NotificationCenter.default.removeObserver(observer) }
            if let observer = appResignObserver { NotificationCenter.default.removeObserver(observer) }
        }
    }
}
