import Carbon.HIToolbox
import Foundation

/// The trigger, claimed with Carbon's `RegisterEventHotKey`, for as long as secure input has the
/// event tap deaf.
///
/// This is the one public API that still delivers ⌘-Tab while a password field has focus. Measured
/// on this machine (probe and log in `.backup/hotkey-probe/`, summarised in the docs): with secure
/// input on and the symbolic hot keys *disabled* — our ordinary takeover — a registered ⌘-Tab hot
/// key fires, one press per physical Tab tap, with no auto-repeat and no separate release for
/// Command. The whole limitation set follows from that, and is why the commit is a timer
/// (`SecureInputIdleCommit`) rather than the release of the modifier.
///
/// Two things worth stating because they are easy to get wrong:
///
/// * **A registered hot key beats an event tap** — the tap's `kCGHIDEventTap`-style session tap is
///   inserted ahead of the window server's hot key dispatch, so while the tap is alive ⌘-Tab never
///   reaches this. That is measured, and it is what makes the registration safe to leave in place
///   for the duration of a secure-input window without ever double-handling a press.
/// * **`kEventHotKeyReleased` is not a gesture end.** It fires on the *Tab* key-up, about as long
///   after the press as the key was held (~80 ms), so acting on it would blink the panel. It is
///   deliberately not subscribed to.
///
/// Both symbolic ids are covered, exactly as `SystemSwitcher` moves both: a forward hot key for
/// ⌘-Tab and a backwards one for ⌘⇧-Tab, whose `id` is the same number the symbolic table uses. The
/// settings' trigger identity ignores Shift (`Hotkey.isCommandTab`), so backwards cycling has to be
/// registered here rather than derived from the trigger.
@MainActor
final class SecureInputHotkey {
    /// 'CMDT'. Distinguishes our registrations from any other process's in the same table.
    static let signature: OSType = 0x434D4454

    /// The symbolic hot key ids these two cover — 1 is "move focus to next application", 2 the same
    /// backwards. Used for the Carbon ids as well so a log line names the same thing the window
    /// server's table does.
    static let forwardID: UInt32 = 1
    static let backwardsID: UInt32 = 2

    /// Tab, as `kVK_Tab` spells it. Named rather than written as 48 so it reads as the key, not a
    /// magic number, next to the Carbon modifier masks below.
    static let tabKeyCode = UInt32(kVK_Tab)

    /// What a press should do. Set before `register()`; cleared on `unregister()` so a stale press
    /// from a registration that has just been torn down cannot reach a session that has ended.
    private var onPress: ((_ backwards: Bool) -> Void)?

    private var handler: EventHandlerRef?
    private var refs: [EventHotKeyRef] = []

    /// Whether a hot key is registered right now — the caller's answer to "do I need to unregister".
    var isRegistered: Bool { !refs.isEmpty }

    /// Registers ⌘-Tab and ⌘⇧-Tab. Returns false when the window server refused the *forward* one,
    /// which is the combination that matters; a refused backwards registration is logged by the
    /// caller-visible `lastFailure` and leaves the forward one working.
    ///
    /// `eventHotKeyExistsErr` (-9878) is the interesting failure: another application has already
    /// registered the same combination, and no amount of retrying will help.
    @discardableResult
    func register(onPress: @escaping (_ backwards: Bool) -> Void) -> Bool {
        unregister()
        self.onPress = onPress
        guard let handler = installHandler() else { return false }
        self.handler = handler
        let forward = add(
            id: Self.forwardID, keyCode: Self.tabKeyCode,
            modifiers: UInt32(cmdKey), label: "⌘-Tab")
        guard forward else {
            // Nothing half-registered is left behind: the caller is about to hand ⌘-Tab to the
            // window server, and a stray backwards hot key would then swallow ⌘⇧-Tab for nobody.
            unregister()
            return false
        }
        let backwards = add(
            id: Self.backwardsID, keyCode: Self.tabKeyCode,
            modifiers: UInt32(cmdKey | shiftKey), label: "⌘⇧-Tab")
        if !backwards {
            Log.general.error(
                """
                secure input: ⌘⇧-Tab could not be registered as a hot key — backwards cycling is \
                unavailable for the duration; forward presses still work
                """)
        }
        return true
    }

    /// Tears the registration down. Idempotent, and safe to call when nothing is registered.
    func unregister() {
        onPress = nil
        for ref in refs { UnregisterEventHotKey(ref) }
        refs.removeAll()
        if let handler {
            RemoveEventHandler(handler)
            self.handler = nil
        }
    }

    // MARK: - Registration

    private func installHandler() -> EventHandlerRef? {
        // Pressed only. See the type header for why `kEventHotKeyReleased` is not subscribed to.
        var spec = EventTypeSpec(
            eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        var ref: EventHandlerRef?
        let status = InstallEventHandler(
            GetApplicationEventTarget(), secureInputHotkeyCallback, 1, &spec,
            Unmanaged.passUnretained(self).toOpaque(), &ref)
        guard status == noErr, ref != nil else {
            Log.general.error("secure input: InstallEventHandler failed (\(status))")
            return nil
        }
        return ref
    }

    private func add(id: UInt32, keyCode: UInt32, modifiers: UInt32, label: String) -> Bool {
        let hotKeyID = EventHotKeyID(signature: Self.signature, id: id)
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            keyCode, modifiers, hotKeyID, GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else {
            Log.general.error(
                """
                secure input: RegisterEventHotKey \(label, privacy: .public) keyCode=\
                \(keyCode, privacy: .public) mods=0x\(String(modifiers, radix: 16), privacy: .public) \
                failed (\(status)\(Self.explanation(status), privacy: .public))
                """)
            return false
        }
        refs.append(ref)
        Log.general.notice(
            """
            secure input: RegisterEventHotKey \(label, privacy: .public) id=\(id, privacy: .public) \
            keyCode=\(keyCode, privacy: .public) mods=0x\(String(modifiers, radix: 16), privacy: .public) \
            -> ok
            """)
        return true
    }

    private static func explanation(_ status: OSStatus) -> String {
        switch status {
        case OSStatus(eventHotKeyExistsErr): return ", already registered by something else"
        case OSStatus(paramErr): return ", paramErr"
        default: return ""
        }
    }

    // MARK: - Press

    fileprivate func handlePress(id: UInt32) {
        guard let onPress else { return }
        onPress(id == Self.backwardsID)
    }
}

/// The Carbon callback. A C function pointer cannot capture, so the instance comes in through the
/// `userData` `InstallEventHandler` was given.
///
/// Carbon hot key events are dispatched to `GetApplicationEventTarget()` from the application's own
/// run loop, which is the main thread — but the `isMainThread` check stays, because a registration
/// that ever fired elsewhere would otherwise be a main-actor violation rather than a deferred press.
private func secureInputHotkeyCallback(
    _ call: EventHandlerCallRef?, _ event: EventRef?, _ userData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let event, let userData else { return OSStatus(eventNotHandledErr) }
    var id = EventHotKeyID()
    let status = GetEventParameter(
        event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
        nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
    guard status == noErr else { return OSStatus(eventNotHandledErr) }
    let hotkey = Unmanaged<SecureInputHotkey>.fromOpaque(userData).takeUnretainedValue()
    if Thread.isMainThread {
        MainActor.assumeIsolated { hotkey.handlePress(id: id.id) }
    } else {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { hotkey.handlePress(id: id.id) }
        }
    }
    return noErr
}
