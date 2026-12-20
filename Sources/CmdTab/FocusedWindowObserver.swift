import AppKit
import ApplicationServices

/// Says when the app it follows moves focus from one of its windows to another.
///
/// Clicking between two windows of the app already in front posts no workspace notification, so
/// this is the only event there is for it. One app at a time: only the front app's windows can
/// take focus, and an observer costs a registration call to the app it watches.
///
/// Must outlive its registrations, because the callback holds an unretained pointer back here. Its
/// one owner is `TargetProvider`, which lives as long as the app.
@MainActor
final class FocusedWindowObserver {
    private let queue: DispatchQueue
    private let onChange: (pid_t) -> Void

    private var followedPID: pid_t?
    private var observer: AXObserver?

    /// `queue` is where the registration runs. It is Accessibility IPC, so never the main one.
    init(queue: DispatchQueue, onChange: @escaping (pid_t) -> Void) {
        self.queue = queue
        self.onChange = onChange
    }

    /// Follows `pid` in place of whatever was followed before. Does nothing when it already is.
    ///
    /// A failed registration (no Accessibility grant yet, or an app still launching) forgets the
    /// pid, so the next call for it tries again.
    func follow(_ pid: pid_t) {
        guard pid != followedPID else { return }
        stop()
        followedPID = pid
        nonisolated(unsafe) let context = Unmanaged.passUnretained(self).toOpaque()
        queue.async { [weak self] in
            nonisolated(unsafe) let registered = Self.register(pid, context: context)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.attach(registered, for: pid) }
            }
        }
    }

    func stop() {
        followedPID = nil
        guard let observer else { return }
        CFRunLoopRemoveSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        self.observer = nil
    }

    private func attach(_ registered: AXObserver?, for pid: pid_t) {
        guard pid == followedPID, observer == nil else { return }
        guard let registered else {
            followedPID = nil
            return
        }
        observer = registered
        CFRunLoopAddSource(
            CFRunLoopGetMain(), AXObserverGetRunLoopSource(registered), .defaultMode)
    }

    private func focusedWindowChanged() {
        guard let followedPID else { return }
        onChange(followedPID)
    }

    private nonisolated static func register(
        _ pid: pid_t, context: UnsafeMutableRawPointer
    ) -> AXObserver? {
        var observer: AXObserver?
        let created = AXObserverCreate(
            pid,
            { _, _, _, context in
                guard let context else { return }
                // The source is only ever on the main run loop, see `attach`.
                nonisolated(unsafe) let owner = context
                MainActor.assumeIsolated {
                    Unmanaged<FocusedWindowObserver>.fromOpaque(owner).takeUnretainedValue()
                        .focusedWindowChanged()
                }
            }, &observer)
        guard created == .success, let observer else { return nil }
        let added = AXObserverAddNotification(
            observer, AX.application(pid), kAXFocusedWindowChangedNotification as CFString, context)
        guard added == .success else {
            Log.targets.log(
                level: Log.traceLevel,
                "focused window: cannot follow pid \(pid, privacy: .public) (AXError \(added.rawValue, privacy: .public))"
            )
            return nil
        }
        return observer
    }
}
