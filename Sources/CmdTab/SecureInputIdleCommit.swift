import Foundation

/// The commit half of a secure-input session: a single countdown that each hot key press restarts,
/// and that commits the selection when it runs out.
///
/// It exists because of what secure input takes away. In the ordinary path the *release of ⌘* is
/// what commits, and during secure input no part of the keyboard reaches the tap — measured: not
/// through the event tap, not through a local monitor, not through a global one, and Carbon's
/// `kEventHotKeyReleased` fires on the **Tab** key-up rather than Command's. So "stop pressing Tab"
/// is the only end-of-gesture the system will tell us about, and this is that: every press restarts
/// the countdown, and the countdown running out commits. One press is one step, there is no
/// auto-repeat to ride, and the panel therefore commits on silence rather than on release.
///
/// Deliberately a value with no timer in it. The caller owns the timer and asks `due(at:)` when it
/// fires; that is what makes the countdown — the part with an off-by-one in it — testable, and what
/// keeps a late or duplicated fire harmless instead of committing twice.
struct SecureInputIdleCommit: Equatable {
    /// How long the presses have to stop for. Long enough to be a deliberate end to a gesture (a
    /// person tapping Tab twice does it in well under half a second) and short enough that the panel
    /// does not linger over a password field. One constant, no setting: this is not a preference, it
    /// is the only thing standing in for a release we cannot see.
    static let defaultDelay: TimeInterval = 0.6

    let delay: TimeInterval

    /// The last press, while a selection is pending. nil when nothing is waiting to commit.
    private(set) var lastPress: TimeInterval?

    /// Whether a selection is waiting for the countdown to run out.
    var isPending: Bool { lastPress != nil }

    init(delay: TimeInterval = SecureInputIdleCommit.defaultDelay) {
        self.delay = delay
    }

    /// A press arrived: (re)start the countdown.
    mutating func press(at now: TimeInterval) {
        lastPress = now
    }

    /// True exactly once, when the countdown has run out — and it clears itself, so a timer that
    /// fires twice, or a press that lands in the same run-loop turn as the fire, cannot commit twice.
    ///
    /// `>=` on a real clock, so a fire that lands a hair early is simply not due; the caller re-arms.
    /// Unlike the poll's debounce, the exact boundary is not load-bearing here — nothing is measured
    /// between two coarse samples, only between a press and a timer.
    mutating func due(at now: TimeInterval) -> Bool {
        guard let last = lastPress else { return false }
        guard now - last >= delay else { return false }
        reset()
        return true
    }

    /// Nothing waiting to commit. Called when the session ends for any reason other than the
    /// countdown running out, so a later fire cannot commit a selection that has been dealt with.
    mutating func reset() {
        lastPress = nil
    }

    /// The session ended with a selection still waiting — secure input was released before the
    /// countdown ran out. Answers whether there was one, and clears it, so the caller's decision is a
    /// call rather than a field read: the policy is **commit it**, because the press has already been
    /// spent and the panel is on screen, and a selection silently dropped there is a ⌘-Tab that did
    /// nothing. Keeping the decision here is what makes it testable; the caller only acts on it.
    mutating func settle() -> Bool {
        guard isPending else { return false }
        reset()
        return true
    }
}
