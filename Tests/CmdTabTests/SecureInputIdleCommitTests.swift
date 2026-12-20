import XCTest

@testable import CmdTab

/// The commit policy of a secure-input session: what the modifier state licenses, the 0.6 s countdown
/// that may only run when nothing is known about it, and the 8 s backstop that exists so a lost key-up
/// cannot leave the panel on screen.
///
/// The defect these are written against: with ⌘ still held, pausing between taps committed the
/// selection. A press must therefore never arm a countdown while the modifier is known to be down, and
/// hearing that it is down must cancel one that is already running.
final class SecureInputIdleCommitTests: XCTestCase {
    private func policy() -> SecureInputIdleCommit {
        SecureInputIdleCommit(delay: 0.6, backstop: 8)
    }

    /// Nothing at rest: no press, so nothing to commit, no countdown, nothing for the backstop.
    func testNothingPendingAtRest() {
        var idle = policy()
        XCTAssertFalse(idle.isPending)
        XCTAssertEqual(idle.modifier, .unknown)
        XCTAssertFalse(idle.isCountdownArmed)
        XCTAssertFalse(idle.due(at: 100))
        XCTAssertFalse(idle.backstopDue(at: 100))
    }

    /// The case the countdown exists for: a press with no modifier information at all ends the gesture
    /// 0.6 s later, exactly once.
    func testUnknownModifierArmsTheCountdownAndItFiresOnce() {
        var idle = policy()
        XCTAssertEqual(idle.press(at: 10), .countdownArmed)
        XCTAssertTrue(idle.isCountdownArmed)
        XCTAssertFalse(idle.due(at: 10.599))
        XCTAssertTrue(idle.isPending, "a fire inside the countdown must not clear it")
        XCTAssertFalse(idle.due(at: 10.6), "10.6 - 10 is 0.59999… in binary floating point")
        XCTAssertTrue(idle.due(at: 10.6001))
        XCTAssertFalse(idle.isPending, "committing clears the countdown")
        // A timer that fires twice, or a stale work item, must not commit a second selection.
        XCTAssertFalse(idle.due(at: 10.7))
        XCTAssertFalse(idle.due(at: 20))
    }

    /// Every press restarts the countdown from its own time — "commit when the presses stop", not
    /// "commit N seconds after the first press".
    func testEachPressRestartsTheCountdown() {
        var idle = policy()
        XCTAssertEqual(idle.press(at: 10), .countdownArmed)
        XCTAssertEqual(idle.press(at: 10.4), .countdownArmed)
        XCTAssertFalse(idle.due(at: 10.6), "the second press moved the deadline, not the first")
        XCTAssertFalse(idle.due(at: 10.99))
        XCTAssertTrue(idle.due(at: 11.0001))
    }

    /// **The fix.** A press while the trigger is known to be held arms nothing at all, so no amount of
    /// pausing can commit — which is the gesture the owner was making.
    func testHeldModifierSuppressesTheCountdown() {
        var idle = policy()
        XCTAssertEqual(idle.modifierObserved(held: true, at: 9), .ignored)
        XCTAssertEqual(idle.modifier, .held)
        XCTAssertEqual(idle.press(at: 10), .suppressedModifierHeld)
        XCTAssertFalse(idle.isCountdownArmed)
        XCTAssertTrue(idle.isPending, "the press is still waiting — for the release this time")
        XCTAssertFalse(idle.due(at: 10.7))
        XCTAssertFalse(idle.due(at: 60), "a held trigger means the countdown may not fire at all")
        // And another press is suppressed in the same way.
        XCTAssertEqual(idle.press(at: 12), .suppressedModifierHeld)
        XCTAssertFalse(idle.due(at: 12.7))
    }

    /// The first press of a gesture can land before the `flagsChanged` that says ⌘ went down. Hearing
    /// it afterwards must take the countdown away rather than let it commit under a held key.
    func testHeldModifierCancelsARunningCountdown() {
        var idle = policy()
        XCTAssertEqual(idle.press(at: 10), .countdownArmed)
        XCTAssertEqual(idle.modifierObserved(held: true, at: 10.35), .countdownCancelled)
        XCTAssertEqual(idle.modifier, .held)
        XCTAssertFalse(idle.isCountdownArmed)
        XCTAssertTrue(idle.isPending)
        XCTAssertFalse(idle.due(at: 10.7))
    }

    /// A held event with nothing armed is not an event: the panel is not open, or it already knows.
    func testHeldModifierWithNoCountdownIsIgnored() {
        var idle = policy()
        XCTAssertEqual(idle.modifierObserved(held: true, at: 10), .ignored)
        XCTAssertEqual(idle.modifierObserved(held: true, at: 11), .ignored)
        XCTAssertEqual(idle.modifier, .held)
    }

    /// The release is what commits, and it leaves nothing behind for either timer — the caller's own
    /// release path does the switch.
    func testReleaseCommitsAndClearsThePendingSelection() {
        var idle = policy()
        _ = idle.modifierObserved(held: true, at: 9)
        XCTAssertEqual(idle.press(at: 10), .suppressedModifierHeld)
        XCTAssertEqual(idle.modifierObserved(held: false, at: 10.8), .commitNow)
        XCTAssertEqual(idle.modifier, .released)
        XCTAssertFalse(idle.isPending)
        XCTAssertFalse(idle.due(at: 20))
        XCTAssertFalse(idle.backstopDue(at: 30))
        XCTAssertFalse(idle.settle(), "the release already dealt with it")
    }

    /// A modifier event with nothing pending — every Command press on the machine produces one of
    /// these, and it must stay inert.
    func testReleaseWithNothingPendingIsIgnored() {
        var idle = policy()
        XCTAssertEqual(idle.modifierObserved(held: false, at: 10), .ignored)
        XCTAssertEqual(idle.modifier, .released)
    }

    /// A release recorded *before* a press means the release we were relying on was missed: the window
    /// server checks the modifier before it dispatches a ⌘-Tab hot key, so a press cannot arrive with ⌘
    /// up. The state is therefore treated as unknown and the countdown stands in for the release.
    func testPressAfterAStaleReleaseArmsTheCountdown() {
        var idle = policy()
        _ = idle.modifierObserved(held: false, at: 9)
        XCTAssertEqual(idle.press(at: 10), .countdownArmed)
        XCTAssertTrue(idle.due(at: 10.6001))
    }

    /// The backstop: a held trigger, no more presses, and a key-up that never arrives. Nothing else can
    /// end the session, so this does, once, after the long delay.
    func testBackstopFiresAfterALongSilence() {
        var idle = policy()
        _ = idle.modifierObserved(held: true, at: 9)
        XCTAssertEqual(idle.press(at: 10), .suppressedModifierHeld)
        XCTAssertFalse(idle.due(at: 10.7), "the countdown is not what ends this session")
        XCTAssertFalse(idle.backstopDue(at: 17.9))
        XCTAssertTrue(idle.backstopDue(at: 18.001))
        XCTAssertFalse(idle.isPending)
        XCTAssertFalse(idle.backstopDue(at: 19), "and only once")
        XCTAssertFalse(idle.due(at: 19))
    }

    /// It measures silence since the *last* press, so somebody cycling through apps for longer than the
    /// backstop — pressing every few seconds — never meets it.
    func testBackstopMeasuresSilenceFromTheLastPress() {
        var idle = policy()
        _ = idle.modifierObserved(held: true, at: 9)
        _ = idle.press(at: 10)
        _ = idle.press(at: 15)
        XCTAssertFalse(idle.backstopDue(at: 18), "18 - 10 is past the backstop, 18 - 15 is not")
        XCTAssertFalse(idle.backstopDue(at: 22.9))
        XCTAssertTrue(idle.backstopDue(at: 23.001))
    }

    /// The countdown firing is the end of the session, so the backstop has nothing left to do.
    func testBackstopDoesNotFireAfterTheCountdownCommitted() {
        var idle = policy()
        _ = idle.press(at: 10)
        XCTAssertTrue(idle.due(at: 10.6001))
        XCTAssertFalse(idle.backstopDue(at: 30))
    }

    /// A session that ends for any other reason clears both timers, so a fire that lands afterwards
    /// cannot commit a selection that has already been dealt with.
    func testResetClearsTheCountdownAndTheBackstop() {
        var idle = policy()
        _ = idle.press(at: 10)
        idle.reset()
        XCTAssertFalse(idle.isPending)
        XCTAssertFalse(idle.isCountdownArmed)
        XCTAssertFalse(idle.due(at: 12))
        XCTAssertFalse(idle.backstopDue(at: 30))
    }

    /// Resetting keeps what is known about the modifier: two sessions inside one held gesture have no
    /// `flagsChanged` between them, and the second press must still be suppressed.
    func testResetKeepsTheKnownModifier() {
        var idle = policy()
        _ = idle.modifierObserved(held: true, at: 9)
        _ = idle.press(at: 10)
        _ = idle.modifierObserved(held: false, at: 10.5)
        idle.reset()
        XCTAssertEqual(idle.modifier, .released)
        _ = idle.modifierObserved(held: true, at: 11)
        XCTAssertEqual(idle.press(at: 11.5), .suppressedModifierHeld)
    }

    /// Secure input released before anything committed the selection: the answer is "yes, there is
    /// one", so the caller commits it rather than dropping the press. Tested here because it is the
    /// policy; the caller only acts on the answer.
    func testSettleReportsAPendingSelectionExactlyOnce() {
        var idle = policy()
        _ = idle.press(at: 10)
        XCTAssertTrue(idle.settle())
        XCTAssertFalse(idle.isPending)
        XCTAssertFalse(idle.settle())
        XCTAssertFalse(idle.due(at: 20))
    }

    /// Nothing pressed, nothing to settle — a secure-input window with no operation in it must not
    /// commit whatever the panel happened to be showing.
    func testSettleWithNothingPendingAnswersNo() {
        var idle = policy()
        XCTAssertFalse(idle.settle())
        _ = idle.press(at: 10)
        XCTAssertTrue(idle.due(at: 10.6001))
        XCTAssertFalse(idle.settle(), "the countdown already committed it")
    }

    /// The numbers the docs quote, and the fact that they are constants rather than settings.
    func testDefaultDelays() {
        XCTAssertEqual(SecureInputIdleCommit.defaultDelay, 0.6)
        XCTAssertEqual(SecureInputIdleCommit.defaultBackstop, 8)
        XCTAssertEqual(SecureInputIdleCommit().delay, SecureInputIdleCommit.defaultDelay)
        XCTAssertEqual(SecureInputIdleCommit().backstop, SecureInputIdleCommit.defaultBackstop)
    }
}
