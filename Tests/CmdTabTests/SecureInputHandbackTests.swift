import XCTest

@testable import CmdTab

/// The mode machine, which is the only part of `KeyboardOwnershipMonitor` that is not a Carbon or
/// window-server call. The things worth pinning:
///
/// * the first sample of secure input puts the key into **hot key mode**, because keeping our own
///   panel is the whole point, and the fallback exists only for a refused registration;
/// * a refused registration lands in the hand-back on the same sample, so there is no state in which
///   the key is ours and nothing is answering it;
/// * leaving a mode is debounced by `releaseDelay`, because focus moving between fields drops secure
///   input for a moment and acting on that would take the keyboard back mid-form;
/// * losing ownership drops the mode without any window-server call, in either mode.
final class SecureInputHandbackTests: XCTestCase {
    private func machine() -> SecureInputHandback { SecureInputHandback(releaseDelay: 0.4) }

    /// The good path, and the bug the whole feature exists for: with secure input on, our Carbon hot
    /// key answers ⌘-Tab and the panel stays.
    func testSecureInputEntersHotkeyModeOnTheFirstSample() {
        var handback = machine()
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 10), .enterHotkey)
        XCTAssertEqual(handback.mode, .hotkey)
        XCTAssertFalse(handback.isHandedBack)
    }

    /// One entry per secure-input session, however many samples arrive inside it.
    func testRepeatedOnSamplesDoNotEnterTwice() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        for tick in 1...20 {
            XCTAssertEqual(
                handback.observe(secureInput: true, ownsCommandTab: true, at: 10 + Double(tick)),
                .nothing)
        }
        XCTAssertEqual(handback.mode, .hotkey)
    }

    /// A window server that refuses the registration drops to the fallback in the same breath, so the
    /// key is never ours with nothing listening. This is the no-dead-key rule in miniature.
    func testRefusedRegistrationFallsBackToTheHandback() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        XCTAssertEqual(handback.hotkeyRegistrationFailed(), .handBack)
        XCTAssertEqual(handback.mode, .handedBack)
        XCTAssertTrue(handback.isHandedBack)
        XCTAssertFalse(handback.isHotkey)
        // Not asked twice for the same session.
        XCTAssertEqual(handback.hotkeyRegistrationFailed(), .nothing)
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 11), .nothing)
    }

    /// The registration result can land after secure input has already gone away. There is nothing to
    /// fall back from then, and in particular no hand-back may be asked for: that would enable the
    /// symbolic hot key while secure input is off, with the tap alive and owning it.
    func testRegistrationFailureDuringAReleaseAsksForNothing() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: false, ownsCommandTab: true, at: 10.5)
        XCTAssertEqual(handback.hotkeyRegistrationFailed(), .nothing)
        XCTAssertEqual(handback.mode, .normal, "nothing is registered, so nothing can be exited")
        XCTAssertFalse(handback.isHandedBack)
        // And the next rising edge starts over rather than believing a hot key exists.
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 10.6), .enterHotkey)
    }

    /// The falling edge is announced once — that is what the "stays for 0.4s" line is for — and then
    /// the samples inside the delay are silent.
    func testReleaseFromHotkeyModeIsDeferredAndReportedOnce() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11), .deferTakeBack)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.25), .nothing)
        XCTAssertEqual(handback.mode, .hotkey, "the hot key is not dropped until the delay has passed")
    }

    func testHotkeyModeEndsAfterTheDelay() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: false, ownsCommandTab: true, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.4), .exitHotkey)
        XCTAssertEqual(handback.mode, .normal)
        // And nothing further happens afterwards: the state machine is at rest.
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 30), .nothing)
    }

    /// The fallback mode ends the other way — the symbolic hot key has to be taken back from the
    /// window server, which is the one thing hot key mode never has to do.
    func testHandedBackModeTakesTheKeyBackAfterTheDelay() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.hotkeyRegistrationFailed()
        _ = handback.observe(secureInput: false, ownsCommandTab: true, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.4), .takeBack)
        XCTAssertEqual(handback.mode, .normal)
        XCTAssertFalse(handback.isHandedBack)
    }

    /// A sample landing exactly on the boundary counts as elapsed — the poll is coarse (0.75s), so an
    /// off-by-one-sample on the strict side would be the difference between 0.4s and 1.15s.
    func testDelayBoundaryIsInclusive() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: false, ownsCommandTab: true, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.4), .exitHotkey)
    }

    /// The case the debounce exists for: secure input flickers off for one sample between two fields
    /// and comes straight back. Nothing should change hands, and in particular the second "on" must
    /// not be treated as a fresh registration.
    func testBriefReleaseBetweenFieldsDoesNotLeaveTheMode() {
        var handback = machine()
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 10), .enterHotkey)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11), .deferTakeBack)
        XCTAssertEqual(handback.observe(secureInput: true, ownsCommandTab: true, at: 11.2), .nothing)
        XCTAssertEqual(handback.mode, .hotkey)
        // The off-period that follows is measured from its own start, not from the first one.
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12), .deferTakeBack)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12.3), .nothing)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12.4), .exitHotkey)
    }

    /// A custom trigger leaves the native switcher alone: nothing to register, nothing to hand back,
    /// and none of the secure-input bookkeeping may touch it.
    func testCustomTriggerNeverEntersAMode() {
        var handback = machine()
        for tick in 0...10 {
            XCTAssertEqual(
                handback.observe(secureInput: true, ownsCommandTab: false, at: Double(tick)),
                .nothing)
        }
        XCTAssertEqual(handback.mode, .normal)
        XCTAssertFalse(handback.isHandedBack)
        XCTAssertFalse(handback.isHotkey)
    }

    /// Losing ownership while in a mode drops the state without asking for anything from the window
    /// server. In the fallback that is because the key is already enabled, which is where a custom
    /// trigger wants it; in hot key mode the caller unregisters the Carbon hot key itself, because a
    /// Carbon registration belongs to this process and no decision can revoke it.
    func testLosingOwnershipDropsTheStateSilently() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: false, at: 11), .nothing)
        XCTAssertEqual(handback.mode, .normal)
        // And a later release does not fire a spurious decision either.
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12), .nothing)
    }

    /// Same, from the fallback: the key is with the window server and stays there.
    func testLosingOwnershipWhileHandedBackTakesNothingBack() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.hotkeyRegistrationFailed()
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: false, at: 11), .nothing)
        XCTAssertFalse(handback.isHandedBack)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12), .nothing)
    }

    /// Ownership regained while secure input is still on starts the mode again rather than assuming
    /// anything about the key.
    func testOwnershipRegainedWhileSecureInputOnEntersHotkeyAgain() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: true, ownsCommandTab: false, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 12), .enterHotkey)
    }

    /// `reset()` is the caller's own exit — it unregistered the hot key for a reason of its own — and
    /// must never ask the window server for anything.
    func testResetReturnsToNormalWithoutADecision() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        handback.reset()
        XCTAssertEqual(handback.mode, .normal)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11), .nothing)
        // And the next rising edge starts over.
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 12), .enterHotkey)
    }

    /// A fresh machine, which is what the app starts with, does nothing until secure input is seen.
    func testIdleAtRest() {
        var handback = machine()
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 0), .nothing)
        XCTAssertEqual(handback.mode, .normal)
        XCTAssertFalse(handback.isHandedBack)
    }
}
