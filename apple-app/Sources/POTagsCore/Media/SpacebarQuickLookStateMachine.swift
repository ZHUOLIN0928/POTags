import Foundation

/// Action emitted by `SpacebarQuickLookStateMachine` in response to keyboard or focus events.
public enum SpacebarQuickLookAction: Equatable, Sendable {
    case none
    case openCard
    case closeCard
}

/// Pure hold-vs-tap Spacebar QuickLook state machine (macOS Finder-style).
///
/// Behavior contract:
/// - While closed, initial non-repeat Space `keyDown` opens the QuickLook card immediately.
/// - Releasing Space after holding `>= holdThresholdSeconds` (default 220ms) automatically closes the card.
/// - Releasing Space before `holdThresholdSeconds` locks the card open until the next Space tap or external dismiss.
/// - Auto-repeat `keyDown` events are always ignored.
public struct SpacebarQuickLookStateMachine: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        case closed
        case pressingToOpen(pressTime: TimeInterval)
        case lockedOpen
    }

    public static let defaultHoldThresholdSeconds: TimeInterval = 0.220

    public let holdThresholdSeconds: TimeInterval
    public private(set) var phase: Phase = .closed

    public init(holdThresholdSeconds: TimeInterval = defaultHoldThresholdSeconds) {
        self.holdThresholdSeconds = max(0, holdThresholdSeconds)
    }

    public var isOpen: Bool {
        phase != .closed
    }

    public mutating func handleKeyDown(isRepeat: Bool, at timestamp: TimeInterval) -> SpacebarQuickLookAction {
        guard !isRepeat else { return .none }
        switch phase {
        case .closed:
            phase = .pressingToOpen(pressTime: timestamp)
            return .openCard
        case .lockedOpen:
            phase = .closed
            return .closeCard
        case .pressingToOpen:
            // Recover cleanly if a previous keyUp was dropped (e.g. window focus switch).
            phase = .closed
            return .closeCard
        }
    }

    public mutating func handleKeyUp(at timestamp: TimeInterval) -> SpacebarQuickLookAction {
        switch phase {
        case .pressingToOpen(let pressTime):
            let heldDuration = max(0, timestamp - pressTime)
            if heldDuration + 1e-9 >= holdThresholdSeconds {
                phase = .closed
                return .closeCard
            }
            phase = .lockedOpen
            return .none
        case .closed, .lockedOpen:
            return .none
        }
    }

    public mutating func dismissExternally() -> SpacebarQuickLookAction {
        guard phase != .closed else { return .none }
        phase = .closed
        return .closeCard
    }
}
