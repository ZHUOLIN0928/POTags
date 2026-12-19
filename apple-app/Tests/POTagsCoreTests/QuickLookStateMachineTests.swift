import Testing
@testable import POTagsCore

@Suite("Spacebar QuickLook State Machine Tests")
struct QuickLookStateMachineTests {
    @Test("Quick tap (< 220ms) opens on keyDown, locks open on keyUp, and closes on next tap")
    func quickTapLocksOpenAndSecondTapCloses() {
        var sm = SpacebarQuickLookStateMachine()
        #expect(!sm.isOpen)

        // First press opens immediately
        #expect(sm.handleKeyDown(isRepeat: false, at: 10.00) == .openCard)
        #expect(sm.isOpen)

        // Release after 120ms locks open
        #expect(sm.handleKeyUp(at: 10.12) == .none)
        #expect(sm.isOpen)
        #expect(sm.phase == .lockedOpen)

        // Second press closes immediately
        #expect(sm.handleKeyDown(isRepeat: false, at: 12.00) == .closeCard)
        #expect(!sm.isOpen)

        // Releasing second press is a no-op
        #expect(sm.handleKeyUp(at: 12.09) == .none)
        #expect(!sm.isOpen)
    }

    @Test("Hold (>= 220ms) opens on keyDown, ignores repeats, and auto-closes on keyUp")
    func holdOpensAndAutoClosesOnRelease() {
        var sm = SpacebarQuickLookStateMachine()

        #expect(sm.handleKeyDown(isRepeat: false, at: 5.00) == .openCard)
        #expect(sm.isOpen)

        // Key repeats must be ignored and must not alter press time
        #expect(sm.handleKeyDown(isRepeat: true, at: 5.30) == .none)
        #expect(sm.handleKeyDown(isRepeat: true, at: 5.50) == .none)
        #expect(sm.isOpen)

        // Releasing after 650ms closes automatically
        #expect(sm.handleKeyUp(at: 5.65) == .closeCard)
        #expect(!sm.isOpen)
        #expect(sm.phase == .closed)
    }

    @Test("Exact 220ms boundary counts as hold and auto-closes on release")
    func exactThresholdBoundaryCloses() {
        var sm = SpacebarQuickLookStateMachine()

        #expect(sm.handleKeyDown(isRepeat: false, at: 1.000) == .openCard)
        #expect(sm.handleKeyUp(at: 1.220) == .closeCard)
        #expect(!sm.isOpen)
    }

    @Test("Just below 220ms boundary locks open")
    func justBelowThresholdLocksOpen() {
        var sm = SpacebarQuickLookStateMachine()

        #expect(sm.handleKeyDown(isRepeat: false, at: 1.000) == .openCard)
        #expect(sm.handleKeyUp(at: 1.219) == .none)
        #expect(sm.isOpen)
        #expect(sm.phase == .lockedOpen)
    }

    @Test("Key repeat while closed or locked open is safely ignored")
    func repeatsIgnoredWhenClosedOrLocked() {
        var sm = SpacebarQuickLookStateMachine()

        #expect(sm.handleKeyDown(isRepeat: true, at: 0.1) == .none)
        #expect(!sm.isOpen)

        _ = sm.handleKeyDown(isRepeat: false, at: 1.0)
        _ = sm.handleKeyUp(at: 1.08)
        #expect(sm.phase == .lockedOpen)

        #expect(sm.handleKeyDown(isRepeat: true, at: 2.0) == .none)
        #expect(sm.phase == .lockedOpen)
    }

    @Test("External dismiss closes from either pressing or locked state and tolerates trailing keyUp")
    func externalDismissResetsCleanly() {
        var sm = SpacebarQuickLookStateMachine()

        #expect(sm.dismissExternally() == .none)

        _ = sm.handleKeyDown(isRepeat: false, at: 3.0)
        #expect(sm.dismissExternally() == .closeCard)
        #expect(!sm.isOpen)
        // Late keyUp after external dismiss must not reopen or error
        #expect(sm.handleKeyUp(at: 3.4) == .none)
        #expect(!sm.isOpen)

        _ = sm.handleKeyDown(isRepeat: false, at: 4.0)
        _ = sm.handleKeyUp(at: 4.05)
        #expect(sm.phase == .lockedOpen)
        #expect(sm.dismissExternally() == .closeCard)
        #expect(!sm.isOpen)
    }

    @Test("Negative clock skew is clamped cleanly and treated as quick tap")
    func negativeClockSkewHandledSafely() {
        var sm = SpacebarQuickLookStateMachine()

        #expect(sm.handleKeyDown(isRepeat: false, at: 10.0) == .openCard)
        #expect(sm.handleKeyUp(at: 9.8) == .none)
        #expect(sm.phase == .lockedOpen)
    }
}
