import XCTest

@testable import CmdTab

/// The hand-back timing, which is the only part of `KeyboardOwnershipMonitor` that is not a window
/// server call. The two things worth pinning: a hand-back happens on the first sample (so a password
/// field does not have to wait for the poll after next), and a take-back does not, because focus
/// moving between fields drops secure input for a moment and taking the key back then would leave the
/// user with a dead ⌘-Tab inside the form they are still filling in.
final class SecureInputHandbackTests: XCTestCase {
    private func machine() -> SecureInputHandback { SecureInputHandback(releaseDelay: 0.4) }

    /// The bug this exists to fix: with the tap deaf during secure input, holding the symbolic hot
    /// key was what made ⌘-Tab do nothing.
    func testSecureInputHandsBackOnTheFirstSample() {
        var handback = machine()
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 10),
            .handBack)
        XCTAssertTrue(handback.isHandedBack)
    }

    /// One hand-back per secure-input session, however many samples arrive inside it.
    func testRepeatedOnSamplesDoNotHandBackTwice() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        for tick in 1...20 {
            XCTAssertEqual(
                handback.observe(secureInput: true, ownsCommandTab: true, at: 10 + Double(tick)),
                .nothing)
        }
    }

    /// The falling edge is announced once — that is what the "stays off for 0.4s" line is for — and
    /// then the samples inside the delay are silent.
    func testReleaseIsDeferredAndReportedOnce() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11), .deferTakeBack)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.25), .nothing)
        XCTAssertTrue(handback.isHandedBack, "the key is not ours again until the delay has passed")
    }

    func testTakeBackAfterTheDelay() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: false, ownsCommandTab: true, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.4), .takeBack)
        XCTAssertFalse(handback.isHandedBack)
        // And nothing further happens afterwards: the state machine is at rest.
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 30), .nothing)
    }

    /// A sample landing exactly on the boundary counts as elapsed — the poll is coarse (0.75s), so an
    /// off-by-one-sample on the strict side would be the difference between 0.4s and 1.15s.
    func testDelayBoundaryIsInclusive() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: false, ownsCommandTab: true, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11.4), .takeBack)
    }

    /// The case the debounce exists for: secure input flickers off for one sample between two fields
    /// and comes straight back. Nothing should change hands, and in particular the second "on" must
    /// not be treated as a fresh hand-back.
    func testBriefReleaseBetweenFieldsDoesNotTakeTheKeyBack() {
        var handback = machine()
        XCTAssertEqual(handback.observe(secureInput: true, ownsCommandTab: true, at: 10), .handBack)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 11), .deferTakeBack)
        XCTAssertEqual(handback.observe(secureInput: true, ownsCommandTab: true, at: 11.2), .nothing)
        XCTAssertTrue(handback.isHandedBack)
        // The off-period that follows is measured from its own start, not from the first one.
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12), .deferTakeBack)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12.3), .nothing)
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12.4), .takeBack)
    }

    /// A custom trigger leaves the native switcher alone: nothing to hand back, and none of the
    /// secure-input bookkeeping may touch it.
    func testCustomTriggerNeverHandsBack() {
        var handback = machine()
        for tick in 0...10 {
            XCTAssertEqual(
                handback.observe(secureInput: true, ownsCommandTab: false, at: Double(tick)),
                .nothing)
        }
        XCTAssertFalse(handback.isHandedBack)
    }

    /// Losing ownership while handed back — the trigger changed to a custom chord, or the app is
    /// stopping — drops the state without asking for the key back. The key is already enabled in the
    /// window server, which is where a custom trigger wants it; re-disabling it here would leave ⌘-Tab
    /// dead with nothing left to restore it.
    func testLosingOwnershipDropsTheStateWithoutTakingTheKeyBack() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: false, at: 11), .nothing)
        XCTAssertFalse(handback.isHandedBack)
        // And a later release does not fire a spurious take-back either.
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 12), .nothing)
    }

    /// Ownership regained while secure input is still on starts a fresh hand-back rather than
    /// assuming the key is ours.
    func testOwnershipRegainedWhileSecureInputOnHandsBackAgain() {
        var handback = machine()
        _ = handback.observe(secureInput: true, ownsCommandTab: true, at: 10)
        _ = handback.observe(secureInput: true, ownsCommandTab: false, at: 11)
        XCTAssertEqual(
            handback.observe(secureInput: true, ownsCommandTab: true, at: 12), .handBack)
    }

    /// A fresh machine, which is what the app starts with, does nothing until secure input is seen.
    func testIdleAtRest() {
        var handback = machine()
        XCTAssertEqual(
            handback.observe(secureInput: false, ownsCommandTab: true, at: 0), .nothing)
        XCTAssertFalse(handback.isHandedBack)
    }
}
