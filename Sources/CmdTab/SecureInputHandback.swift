import Foundation

/// The timing half of what happens while secure input has the tap deaf: everything except the
/// Carbon registration, the two window-server calls and the log lines, so that the awkward parts —
/// a release that must not be acted on the instant it is seen, and a mode that only *sometimes*
/// survives — can be tested without a window server.
///
/// What this decides is which of three modes the key is in. Only one of them may be in force at a
/// time, and two of them are mutually exclusive on the window server's own terms:
///
/// | Mode | Who answers ⌘-Tab | `SystemSwitcher` state |
/// | --- | --- | --- |
/// | `.normal` | the event tap | native **disabled** (ours) |
/// | `.hotkey` | our Carbon hot key — the panel, as usual | native **disabled** (ours) |
/// | `.handedBack` | the native switcher | native **enabled** |
///
/// `.hotkey` is the good one, and it is what this app does now. With secure input on the tap
/// receives no keys at all, but a Carbon `RegisterEventHotKey` for ⌘-Tab still fires — measured, and
/// only while the symbolic hot key stays *disabled* (see `KeyboardOwnershipMonitor` and the docs).
/// Handing the symbolic hot key back enables it, and from that instant Carbon gets nothing: the two
/// are mutually exclusive, so "give the native switcher the key" and "keep our own panel" cannot both
/// be true. That is why the hand-back below is now nothing but the fallback for a Carbon
/// registration the window server refuses.
///
/// The input is a *level* — `IsSecureEventInputEnabled()` — sampled repeatedly, of which only the
/// edges are interesting, and only the falling edge is late. The asymmetry is deliberate. Taking the
/// keyboard away from ourselves is something only we can undo, so it happens on the first sample
/// that shows secure input, with no delay. Coming back is something the window server will also do
/// for us, and doing it while a password field still has focus would leave the user with a dead
/// ⌘-Tab for as long as they are typing — so it waits for `releaseDelay` of continuous "off". Focus
/// moving from one field to the next drops secure input for a frame or two, and on a login form that
/// is the common case rather than the rare one.
struct SecureInputHandback: Equatable {
    /// Which of the three the key is in. See the table above.
    enum Mode: Equatable {
        /// Nothing special: the tap has the keyboard and answers ⌘-Tab.
        case normal
        /// Secure input, and our Carbon hot key is registered to answer ⌘-Tab in the tap's place.
        case hotkey
        /// Secure input, and the symbolic hot key has been given back to the window server.
        case handedBack
    }

    /// What the caller should do now. `.nothing` is the overwhelmingly common answer.
    enum Decision: Equatable {
        case nothing
        /// Secure input just came on: register the trigger as a Carbon hot key and keep ownership of
        /// ⌘-Tab. If the registration is refused, report it with `hotkeyRegistrationFailed()`, which
        /// moves to `.handedBack` and asks for the fallback.
        case enterHotkey
        /// Secure input just came on (or the Carbon registration was refused): give the symbolic hot
        /// key back to the window server.
        case handBack
        /// Secure input just went off, but leaving the mode is deferred by `releaseDelay`. Reported
        /// once per release — the first sample of the off-period — so the caller can say in the log
        /// why nothing has happened yet. Later samples inside the same delay are `.nothing`.
        case deferTakeBack
        /// Secure input has stayed off for `releaseDelay` while handed back: take the hot key back
        /// from the window server.
        case takeBack
        /// Secure input has stayed off for `releaseDelay` while in hot key mode: unregister the hot
        /// key and hand the keyboard back to the tap.
        case exitHotkey
    }

    /// How long secure input has to stay off before the key changes hands. Long enough to ride out a
    /// field-to-field tab, short enough that the user is not left wondering after they leave a
    /// password box.
    static let defaultReleaseDelay: TimeInterval = 0.4

    let releaseDelay: TimeInterval

    /// Which mode the key is in. The caller reads this rather than remembering it, so there is one
    /// answer to "is a Carbon hot key registered right now".
    private(set) var mode: Mode = .normal

    /// Whether ⌘-Tab is currently with the window server *because of this*. Not the same question as
    /// `SystemSwitcher.isNativeDisabled`, which is about the window server's state: while handed back,
    /// the key is enabled there and still ours to take back.
    var isHandedBack: Bool { mode == .handedBack }

    /// Whether ⌘-Tab is currently being answered by our Carbon hot key.
    var isHotkey: Bool { mode == .hotkey }

    /// When the current continuous off-period started, while out of `.normal`.
    private var offSince: TimeInterval?

    init(releaseDelay: TimeInterval = SecureInputHandback.defaultReleaseDelay) {
        self.releaseDelay = releaseDelay
    }

    /// Feeds one sample in and says what to do about it. `ownsCommandTab` is false when the trigger
    /// is a custom combination (or the app is not running), which leaves the native switcher alone
    /// entirely: there is nothing to hand back, nothing to register, and nothing to take back.
    ///
    /// `ownsCommandTab` also settles the "can this trigger be expressed as a Carbon hot key" half of
    /// the question, because it only ever holds for *exactly* ⌘-Tab (`Hotkey.isCommandTab`). So any
    /// trigger that reaches the hot-key branch is expressible; the only thing that can still go wrong
    /// is the window server refusing the registration, which the caller reports back through
    /// `hotkeyRegistrationFailed()`.
    mutating func observe(
        secureInput: Bool, ownsCommandTab: Bool, at now: TimeInterval
    ) -> Decision {
        guard ownsCommandTab else {
            // Both leaving the key alone and abandoning a mode are states, not acts: if the trigger
            // stops being ⌘-Tab while out of `.normal`, the caller has already put the key where the
            // new trigger wants it (`setOwnsCommandTab` does not re-disable anything), so all that is
            // left here is to stop claiming a mode.
            mode = .normal
            offSince = nil
            return .nothing
        }
        guard secureInput else {
            guard mode != .normal else { return .nothing }
            guard let since = offSince else {
                offSince = now
                return .deferTakeBack
            }
            // `<` rather than `<=`, so a sample landing exactly on the boundary counts as elapsed.
            guard now - since >= releaseDelay else { return .nothing }
            let wasHotkey = mode == .hotkey
            mode = .normal
            offSince = nil
            return wasHotkey ? .exitHotkey : .takeBack
        }
        offSince = nil
        guard mode == .normal else { return .nothing }
        // The good path, and the first one tried. Only a refused registration drops to the fallback.
        mode = .hotkey
        return .enterHotkey
    }

    /// The Carbon registration that `.enterHotkey` asked for was refused. Moves to the fallback and
    /// asks for the hand-back, so the press the user is about to make still does something.
    ///
    /// The registration result is synchronous — it lands while the on-period is still in force — so
    /// the deferred-release case below is defensive. It matters because the fallback would *enable*
    /// the symbolic hot key, and with secure input already off the tap is answering ⌘-Tab and owns
    /// it; enabling the native one there is the accident `reassertIfNeeded` exists to undo. So a
    /// failure during a release just leaves the machine at rest with nothing registered.
    mutating func hotkeyRegistrationFailed() -> Decision {
        guard mode == .hotkey else { return .nothing }
        guard offSince == nil else {
            mode = .normal
            return .nothing
        }
        mode = .handedBack
        return .handBack
    }

    /// Back to `.normal` with nothing in flight, for the paths where the key's resting state is
    /// already correct: ownership was lost (so the caller has re-enabled the native switcher), or the
    /// caller unregistered the hot key for a reason of its own. Never asks for a window-server call —
    /// that is exactly what would take a key away from a state it should stay in.
    mutating func reset() {
        mode = .normal
        offSince = nil
    }
}
