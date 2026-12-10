import XCTest

@testable import CmdTab

/// The commit countdown of a secure-input session. It stands in for a release that cannot be seen
/// (measured: no Command key-up is delivered to the tap, a local monitor or a global one while secure
/// input is on), so the two things worth pinning are that a press restarts it and that it commits
/// exactly once when the presses stop.
final class SecureInputIdleCommitTests: XCTestCase {
    private func timer() -> SecureInputIdleCommit { SecureInputIdleCommit(delay: 0.6) }

    /// Nothing at rest: no press has been made, so there is nothing to commit and no countdown.
    func testNothingPendingAtRest() {
        var idle = timer()
        XCTAssertFalse(idle.isPending)
        XCTAssertFalse(idle.due(at: 100))
        XCTAssertFalse(idle.isPending)
    }

    /// One press commits at the delay, not before it — and exactly once.
    func testOnePressCommitsAtTheDelayAndOnlyOnce() {
        var idle = timer()
        idle.press(at: 10)
        XCTAssertTrue(idle.isPending)
        XCTAssertFalse(idle.due(at: 10.599))
        XCTAssertTrue(idle.isPending, "a fire inside the countdown must not clear it")
        XCTAssertTrue(idle.due(at: 10.6001))
        XCTAssertFalse(idle.isPending, "committing clears the countdown")
        // A timer that fires twice, or a stale work item, must not commit a second selection.
        XCTAssertFalse(idle.due(at: 10.7))
        XCTAssertFalse(idle.due(at: 20))
    }

    /// The reset: each press restarts the countdown from its own time, which is the whole point of
    /// "commit when the presses stop" rather than "commit 0.6s after the first press".
    func testEachPressRestartsTheCountdown() {
        var idle = timer()
        idle.press(at: 10)
        idle.press(at: 10.4)
        XCTAssertFalse(idle.due(at: 10.6), "the second press moved the deadline, not the first")
        XCTAssertFalse(idle.due(at: 10.99))
        XCTAssertTrue(idle.due(at: 11.0001))
    }

    /// Presses closer together than one run-loop turn can land in any order; the countdown measures
    /// the *last* one either way.
    func testTheLastPressIsTheOneThatCounts() {
        var idle = timer()
        for tick in 0...5 {
            idle.press(at: 10 + Double(tick) * 0.1)
        }
        XCTAssertFalse(idle.due(at: 10.55))
        XCTAssertTrue(idle.due(at: 11.1001))
    }

    /// A session that ends for any other reason clears the countdown, so a fire that lands after it
    /// cannot commit a selection that has already been dealt with.
    func testResetClearsAPendingCommit() {
        var idle = timer()
        idle.press(at: 10)
        idle.reset()
        XCTAssertFalse(idle.isPending)
        XCTAssertFalse(idle.due(at: 12))
    }

    /// Secure input released before the countdown ran out: the selection is still pending, and the
    /// answer is "yes, there is one" so the caller commits it rather than dropping the press. Tested
    /// here because it is the policy; the caller only acts on the answer.
    func testSettleReportsAPendingSelectionExactlyOnce() {
        var idle = timer()
        idle.press(at: 10)
        XCTAssertTrue(idle.settle())
        XCTAssertFalse(idle.isPending, "settling clears it, so a later fire cannot commit it again")
        XCTAssertFalse(idle.settle())
        XCTAssertFalse(idle.due(at: 20))
    }

    /// Nothing pressed, nothing to settle — a secure-input window with no operation in it must not
    /// commit whatever the panel happened to be showing.
    func testSettleWithNothingPendingAnswersNo() {
        var idle = timer()
        XCTAssertFalse(idle.settle())
        idle.press(at: 10)
        XCTAssertTrue(idle.due(at: 10.601))
        XCTAssertFalse(idle.settle(), "the countdown already committed it")
    }

    /// The default is the number the docs quote, and it is a single constant rather than a setting.
    func testDefaultDelay() {
        XCTAssertEqual(SecureInputIdleCommit.defaultDelay, 0.6)
        XCTAssertEqual(SecureInputIdleCommit().delay, SecureInputIdleCommit.defaultDelay)
    }
}
