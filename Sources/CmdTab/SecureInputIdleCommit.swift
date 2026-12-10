import Foundation

/// When a secure-input session ends: the policy half, with no timer in it.
///
/// The session's panel is opened by a Carbon hot key press, and the key that ends a normal gesture —
/// the release of ⌘ — reaches the tap only as a `flagsChanged`, which under secure input is the one
/// class of event the tap still receives. So the ordinary end of the gesture is the ordinary one, and
/// this type's job is to keep out of its way while making sure a session can never be left on screen.
///
/// What it holds:
///
/// * **What the trigger modifier is doing** — `held`, `released`, or `unknown`. `unknown` means no
///   `flagsChanged` has been seen since the app started, which is the one case the countdown exists
///   for. It is fed from `flagsChanged` alone: a Carbon hot key *event* carries no modifier flags
///   (measured — `GetEventParameter(kEventParamKeyModifiers)` answers `eventParameterNotFoundErr`,
///   -9870), so there is nothing to read off the press itself.
/// * **The 0.6 s countdown** (`defaultDelay`), armed by a press **only while the modifier state is
///   unknown**. This is the fix for the defect the owner hit: a press with ⌘ still held must not
///   start a countdown at all, so pausing between taps can never commit for him. A `held` event that
///   arrives after a countdown was armed cancels it, which covers the first press of a gesture whose
///   press of ⌘ we have not seen yet.
/// * **The long backstop** (`defaultBackstop`, 8 s), armed from the same press and reset by every
///   later one. It exists for the one failure that would be unrecoverable — a release that never
///   arrives, leaving the panel over a password field with no way to dismiss it — and it says so in
///   the log when it fires. It measures silence since the last press rather than the age of the
///   session, so a person cycling through apps for a while never meets it.
///
/// Deliberately a value with no timer in it. The caller owns both timers and asks `due(at:)` and
/// `backstopDue(at:)` when they fire; that is what makes the countdown, the cancellation and the
/// backstop — the parts with an off-by-one in them — testable, and what keeps a late or duplicated
/// fire harmless instead of committing twice: each answers true exactly once.
struct SecureInputIdleCommit: Equatable {
    /// What is known about the trigger's modifiers. `unknown` is the initial state and the only one
    /// that licenses a countdown.
    enum Modifier: Equatable {
        case held
        case released
        case unknown
    }

    /// What a press did to the countdown.
    enum Press: Equatable {
        /// No usable modifier state, so the countdown is the only thing that can end the gesture.
        case countdownArmed
        /// The trigger is still down: no countdown may run, the release will commit.
        case suppressedModifierHeld
    }

    /// What a `flagsChanged` did.
    enum ModifierOutcome: Equatable {
        /// Nothing was waiting on it.
        case ignored
        /// The modifier is still held and a countdown was running: it has been cancelled.
        case countdownCancelled
        /// The modifier was released with a selection pending — the caller's own release path commits.
        case commitNow
    }

    /// How long the presses have to stop for when nothing is known about the modifier. Long enough to
    /// be a deliberate end to a gesture and short enough that the panel does not linger. One constant,
    /// no setting: this is not a preference, it stands in for a release we cannot see.
    static let defaultDelay: TimeInterval = 0.6

    /// How long a session may sit with a selection pending before it is committed regardless. Long
    /// enough that nobody meets it by accident (it is measured from the last press, and only silence
    /// reaches it), short enough that a lost key-up does not leave the panel up for the rest of the
    /// day. One constant, no setting.
    static let defaultBackstop: TimeInterval = 8

    let delay: TimeInterval
    let backstop: TimeInterval

    /// The trigger modifier as last heard. Deliberately *not* cleared when a session ends: a press
    /// arriving while ⌘ is still down must still see `held`, which is exactly the gesture that has no
    /// `flagsChanged` between the two sessions.
    private(set) var modifier: Modifier = .unknown

    /// The last press, while a selection is pending. nil when nothing is waiting to commit.
    private(set) var lastPress: TimeInterval?

    /// Whether the 0.6s countdown is running. Only ever true while `lastPress` is set.
    private(set) var isCountdownArmed = false

    init(
        delay: TimeInterval = SecureInputIdleCommit.defaultDelay,
        backstop: TimeInterval = SecureInputIdleCommit.defaultBackstop
    ) {
        self.delay = delay
        self.backstop = backstop
    }

    /// Whether a selection is waiting to be committed by something.
    var isPending: Bool { lastPress != nil }

    /// A press arrived: note it, and start a countdown only when nothing is known about the modifier.
    mutating func press(at now: TimeInterval) -> Press {
        lastPress = now
        // Only a *known held* modifier suppresses. `released` cannot be true at the instant a ⌘-Tab
        // hot key fires — the window server checks the modifier before dispatching — so a release
        // recorded earlier means the release event we are relying on was missed, and the countdown
        // has to stand in for it exactly as it does in the unknown case.
        guard modifier != .held else {
            isCountdownArmed = false
            return .suppressedModifierHeld
        }
        isCountdownArmed = true
        return .countdownArmed
    }

    /// The tap saw a `flagsChanged`. `held` is whether the trigger's own modifiers are still down.
    mutating func modifierObserved(held: Bool, at now: TimeInterval) -> ModifierOutcome {
        if held {
            modifier = .held
            guard isCountdownArmed else { return .ignored }
            isCountdownArmed = false
            return .countdownCancelled
        }
        modifier = .released
        guard isPending else { return .ignored }
        isCountdownArmed = false
        lastPress = nil
        return .commitNow
    }

    /// True exactly once, when the countdown has run out — and it clears itself, so a timer that
    /// fires twice, or a press that lands in the same run-loop turn as the fire, cannot commit twice.
    ///
    /// `>=` on a real clock, so a fire that lands a hair early is simply not due; the caller re-arms.
    /// Unlike the poll's debounce, the exact boundary is not load-bearing here — nothing is measured
    /// between two coarse samples, only between a press and a timer.
    mutating func due(at now: TimeInterval) -> Bool {
        guard isCountdownArmed, let last = lastPress else { return false }
        guard now - last >= delay else { return false }
        reset()
        return true
    }

    /// True exactly once, when a selection has been pending for the whole backstop. See the type
    /// header for why this is measured from the last press rather than from the first.
    mutating func backstopDue(at now: TimeInterval) -> Bool {
        guard let last = lastPress else { return false }
        guard now - last >= backstop else { return false }
        reset()
        return true
    }

    /// Nothing waiting to commit. Called when the session ends for any reason other than a timer, so
    /// a later fire cannot commit a selection that has been dealt with. The modifier state survives:
    /// see `modifier`.
    mutating func reset() {
        lastPress = nil
        isCountdownArmed = false
    }

    /// The session ended with a selection still waiting — secure input was released before anything
    /// committed it. Answers whether there was one, and clears it, so the caller's decision is a call
    /// rather than a field read: the policy is **commit it**, because the press has already been spent
    /// and the panel is on screen, and a selection silently dropped there is a ⌘-Tab that did nothing.
    mutating func settle() -> Bool {
        guard isPending else { return false }
        reset()
        return true
    }
}
