import AppKit
import Carbon
import IOKit

/// Says, in the log, when the keyboard has been taken away from the tap — and gives ⌘-Tab back to
/// macOS for as long as that lasts.
///
/// Two things take the keyboard away, and both are invisible from inside the tap, because the tap is
/// precisely what stops being called:
///
/// * **Secure event input.** While any process has it on — a password field, 1Password's prompt,
///   `sudo` in a terminal, the lock screen — the window server delivers no keyboard events to a
///   session-level event tap at all. Nothing can be done about that part, so the app stops relying
///   on the tap: see "handing ⌘-Tab back" below.
/// * **The native ⌘-Tab, re-enabled.** The symbolic hot key is global window server state, and the
///   previous instance of this app hands it back on its way out; land that after the new instance
///   has taken over and the window server consumes ⌘-Tab itself, ahead of every tap. See
///   `SystemSwitcher` for the mechanics. This one can be undone, so it is.
///
/// Both were found the same way: the report was "sometimes the switcher doesn't pop up", the log
/// for that minute was empty, and nothing in the app could say why, because the only thing that
/// would have noticed — the tap — is exactly what had been switched off.
///
/// ## Handing ⌘-Tab back
///
/// Secure input alone would only make *this* app's trigger dead, which is bad but survivable. The
/// two facts together are what the owner reported as "⌘-Tab does nothing at all in a password
/// field": the tap sees no keys **and** this app has switched the native switcher off, so the one
/// path that still works during secure input has nothing listening. Quitting the app makes ⌘-Tab
/// work again in exactly that situation, which is the proof that the native path is alive while a
/// secure field has focus.
///
/// So: on the rising edge, hand the symbolic hot key back (`SystemSwitcher.handBackToWindowServer`),
/// and take it back when secure input has been off for long enough (`SecureInputHandback` does the
/// timing). The user gets the system switcher in a password field instead of our panel, which is
/// strictly better than nothing and is what macOS would have given them anyway.
///
/// ## Why this is polled, when the rest of the type was not
///
/// Everything here used to run on app activation and two launch delays, and the header of this type
/// argued against a timer on the grounds that the answers "only change when focus does". That is
/// wrong in the one case that matters: focus entering a password field *inside the app the user is
/// already in* changes secure input without changing the frontmost application, and there is no
/// notification for it — the state lives in the window server and is only readable by asking. A
/// login form filled in one keystroke at a time is exactly that case.
///
/// What is polled is only the cheap part: `IsSecureEventInputEnabled()` is one syscall. The
/// IORegistry lookup that names the holder — the expensive half, a property read off the registry
/// root — stays transition-only, and so does every log line here.
///
/// Reported at `.error` when something is wrong, for the reason `MainLoopMonitor` gives: this
/// exists to be read back after a press the user noticed going nowhere, and a level that needs
/// verbose logging switched on beforehand would be useless for exactly that case. The ordinary
/// hand-back and its re-takeover are `.notice`, so both are readable with plain `log show` after the
/// fact.
@MainActor
enum KeyboardOwnershipMonitor {
    private static var observer: NSObjectProtocol?
    private static var timer: Timer?
    private static var secureInputWasOn = false
    private static var handback = SecureInputHandback()

    /// How often `IsSecureEventInputEnabled()` is asked. Cheap enough to ask often, slow enough to
    /// be a rounding error on any machine: 0.75s is under the time it takes to notice a dead key,
    /// and four times the debounce it has to measure.
    private static let pollInterval: TimeInterval = 0.75

    /// When to look again after launch, on top of every activation. The old instance's teardown is
    /// what these are for: `stop()` runs on its main queue behind whatever that thread was doing,
    /// so the restore can trail the new instance's takeover by a second or more.
    private static let launchChecks: [TimeInterval] = [2, 6]

    static func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated { check() }
        }
        startPolling()
        check()
        for delay in launchChecks {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                MainActor.assumeIsolated { check() }
            }
        }
    }

    /// Kept for symmetry with `start` and for tests of the state machine, which need no timer to be
    /// installed. The app itself never stops monitoring: the states it watches are not the app's.
    static func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    private static func startPolling() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: pollInterval, repeats: true) { _ in
            MainActor.assumeIsolated { checkSecureInput() }
        }
        // `.common`, for the reason the tap's run-loop source uses it: the default mode stops firing
        // while a menu is open or a window is being dragged, and those are ordinary ways to be
        // holding the keyboard.
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private static func check() {
        SystemSwitcher.reassertIfNeeded()
        checkSecureInput()
    }

    private static func checkSecureInput() {
        let isOn = IsSecureEventInputEnabled()
        if isOn != secureInputWasOn {
            secureInputWasOn = isOn
            logEdge(isOn: isOn)
        }
        // Every sample, not only the edges: the debounce is measured on the samples in between.
        let decision = handback.observe(
            secureInput: isOn,
            ownsCommandTab: SystemSwitcher.ownsCommandTab,
            at: ProcessInfo.processInfo.systemUptime)
        act(on: decision)
    }

    private static func act(on decision: SecureInputHandback.Decision) {
        switch decision {
        case .nothing:
            break
        case .handBack:
            // The log line is written by `logEdge`, which already ran for this transition and knows
            // the holder; only the failure has anything left to say.
            guard !SystemSwitcher.handBackToWindowServer() else { break }
            Log.general.error(
                """
                secure input: could not hand ⌘-Tab back to the window server — the native switcher \
                stayed off, so a trigger pressed now still does nothing; the handback will be tried \
                again when secure input is released and comes back
                """)
        case .deferTakeBack:
            Log.general.notice(
                """
                secure input: released — ⌘-Tab stays with the window server until it has stayed off \
                for \(handback.releaseDelay, privacy: .public)s, so a field-to-field tab does not \
                take it back mid-form
                """)
        case .takeBack:
            if SystemSwitcher.retakeFromWindowServer() {
                Log.general.notice(
                    """
                    secure input: still released after \(handback.releaseDelay, privacy: .public)s — took \
                    ⌘-Tab back from the window server; the tap owns it again
                    """)
            } else {
                Log.general.error(
                    """
                    secure input: still released after \(handback.releaseDelay, privacy: .public)s, but \
                    taking ⌘-Tab back failed — the window server still has it, so the trigger will not \
                    open the switcher; the menu bar's Restore System ⌘-Tab, or a relaunch, is the way out
                    """)
            }
        }
    }

    /// The two transitions, which are also the two moments the IORegistry is read. Separate from
    /// `act(on:)` because not every edge has an action: with a custom trigger nothing is handed back,
    /// and then the line has to say so rather than promise a switcher that will not come.
    private static func logEdge(isOn: Bool) {
        guard isOn else {
            Log.general.notice("secure input: released; the tap receives keys again")
            return
        }
        let holder = holderPID().map { pid in
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
            return "pid \(pid) (\(name))"
        }
        guard SystemSwitcher.ownsCommandTab else {
            Log.general.error(
                """
                secure input: on, attributed to \(holder ?? "an unknown process", privacy: .public) — the \
                event tap receives no keys until it is released; a trigger pressed now does nothing
                """)
            return
        }
        Log.general.notice(
            """
            secure input: on, attributed to \(holder ?? "an unknown process", privacy: .public) — the \
            event tap receives no keys, so ⌘-Tab is being handed back to the window server for the \
            duration; the native switcher answers it until this is released
            """)
    }

    /// Which process holds secure input, from the window server's console-user record. The only
    /// place macOS writes it down; `IsSecureEventInputEnabled` says only that somebody does.
    ///
    /// Read off the registry *root*. The property is widely documented as living on `IOHIDSystem`,
    /// and on this macOS it does not: measured with a command-line probe that enabled secure input
    /// on itself, `IOHIDSystem` carried no `IOConsoleUsers` at all, while the root entry (and
    /// `IOResources`) carried the array. The pid in it was not the probe's own but Ghostty's — the
    /// frontmost app, hosting the probe's terminal — so what this names is the app the user was in
    /// when the keyboard went away, which is the more useful answer anyway.
    ///
    /// Read on transitions only, never from the poll: this is an IORegistry property lookup, and the
    /// poll exists to be one syscall.
    private static func holderPID() -> pid_t? {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != IO_OBJECT_NULL else { return nil }
        defer { IOObjectRelease(root) }
        guard
            let users = IORegistryEntryCreateCFProperty(
                root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? [[String: Any]]
        else { return nil }
        for user in users {
            if let pid = user["kCGSSessionSecureInputPID"] as? pid_t, pid > 0 { return pid }
        }
        return nil
    }
}
