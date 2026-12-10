import Foundation

/// The timing half of handing ⌘-Tab back while secure input is on: everything except the two
/// window-server calls and the log lines, so that the awkward part — a release that must not be
/// acted on the instant it is seen — can be tested without a window server.
///
/// Why a hand-back at all, and why debounced, is in `KeyboardOwnershipMonitor`. What matters here is
/// the shape of the input: a *level* — `IsSecureEventInputEnabled()` — sampled repeatedly, of which
/// only the edges are interesting, and only the falling edge is late.
///
/// The asymmetry is deliberate. Taking the keyboard away from ourselves is something only we can
/// undo, so it happens on the first sample that shows secure input, with no delay. Taking it back is
/// something the window server will also do for us, and doing it while a password field still has
/// focus would leave the user with a dead ⌘-Tab for as long as they are typing — so it waits for
/// `releaseDelay` of continuous "off". Focus moving from one field to the next drops secure input
/// for a frame or two, and on a login form that is the common case rather than the rare one.
struct SecureInputHandback: Equatable {
    /// What the caller should do now. `.nothing` is the overwhelmingly common answer.
    enum Decision: Equatable {
        case nothing
        /// Secure input just came on: give the symbolic hot key back to the window server.
        case handBack
        /// Secure input just went off, but the take-back is deferred by `releaseDelay`. Reported
        /// once per release — the first sample of the off-period — so the caller can say in the log
        /// why nothing has happened yet. Later samples inside the same delay are `.nothing`.
        case deferTakeBack
        /// Secure input has stayed off for `releaseDelay`: take the hot key back.
        case takeBack
    }

    /// How long secure input has to stay off before the hot key is taken back. Long enough to ride
    /// out a field-to-field tab, short enough that the user is not left wondering after they leave a
    /// password box.
    static let defaultReleaseDelay: TimeInterval = 0.4

    let releaseDelay: TimeInterval

    /// Whether ⌘-Tab is currently with the window server *because of this*. Not the same question as
    /// `SystemSwitcher.isNativeDisabled`, which is about the window server's state: while handed back,
    /// the key is enabled there and still ours to take back.
    private(set) var isHandedBack = false

    /// When the current continuous off-period started, while handed back.
    private var offSince: TimeInterval?

    init(releaseDelay: TimeInterval = SecureInputHandback.defaultReleaseDelay) {
        self.releaseDelay = releaseDelay
    }

    /// Feeds one sample in and says what to do about it. `ownsCommandTab` is false when the trigger
    /// is a custom combination (or the app is not running), which leaves the native switcher alone
    /// entirely: there is nothing to hand back, and nothing to take back.
    mutating func observe(
        secureInput: Bool, ownsCommandTab: Bool, at now: TimeInterval
    ) -> Decision {
        guard ownsCommandTab else {
            // Handing the key back is a state, not an act: if the trigger stops being ⌘-Tab while
            // handed back, the key is already where it belongs and must not be re-disabled here.
            isHandedBack = false
            offSince = nil
            return .nothing
        }
        guard secureInput else {
            guard isHandedBack else { return .nothing }
            guard let since = offSince else {
                offSince = now
                return .deferTakeBack
            }
            // `<` rather than `<=`, so a sample landing exactly on the boundary counts as elapsed.
            guard now - since >= releaseDelay else { return .nothing }
            isHandedBack = false
            offSince = nil
            return .takeBack
        }
        offSince = nil
        guard !isHandedBack else { return .nothing }
        isHandedBack = true
        return .handBack
    }
}
