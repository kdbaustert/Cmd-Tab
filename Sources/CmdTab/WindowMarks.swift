import AppKit
import CoreGraphics

// Window marks: one chord puts the window in front in a numbered slot, another goes back to it.
//
// Direct activation reaches an app; this reaches one window of it, on whichever Desktop it is. Only
// the chords are persisted. A mark names a live window by its `CGWindowID`, which means nothing once
// that window has closed, so a mark lasts as long as its window or this process, whichever ends
// first.

/// What a mark chord does.
enum WindowMarkAction: Hashable, CaseIterable {
    case save(Int)
    case jump(Int)

    static let slots = 1...4

    static let allCases: [WindowMarkAction] = slots.flatMap { [.save($0), .jump($0)] }

    /// The spelling in the settings file.
    var key: String {
        switch self {
        case .save(let slot): return "save\(slot)"
        case .jump(let slot): return "jump\(slot)"
        }
    }

    var title: String {
        switch self {
        case .save(let slot): return "Save window as mark \(slot)"
        case .jump(let slot): return "Jump to mark \(slot)"
        }
    }
}

/// The mark chords, matched against a keypress by the controller. Unbound by default, like the
/// other chords with no natural home key.
struct WindowMarkShortcuts: Equatable {
    var bindings: [WindowMarkAction: Hotkey] = [:]

    func action(code: Int, flags: CGEventFlags) -> WindowMarkAction? {
        guard !bindings.isEmpty else { return nil }
        let chordModifiers: CGEventFlags = [
            .maskCommand, .maskAlternate, .maskControl, .maskShift,
        ]
        let held = flags.intersection(chordModifiers)
        // In `allCases` order rather than the dictionary's, so a duplicate chord always resolves to
        // the same action.
        return WindowMarkAction.allCases.first {
            guard let hotkey = bindings[$0], hotkey.isUsableGlobally else { return false }
            return hotkey.keyCode == code
                && hotkey.modifiers.intersection(chordModifiers) == held
        }
    }
}

/// The marked windows themselves.
@MainActor
final class WindowMarks {
    private struct Mark {
        let window: CGWindowID
        let pid: pid_t
    }

    /// Which window is in front is an Accessibility question, so it is asked here and never on main.
    private static let queue = DispatchQueue(label: "com.cmdtab.windowmarks", qos: .userInitiated)
    private static let flashDuration: TimeInterval = 0.35

    private var marks: [Int: Mark] = [:]
    private let onJump: (CGWindowID) -> Void

    /// `onJump` runs on main just before a marked window is focused.
    init(onJump: @escaping (CGWindowID) -> Void) {
        self.onJump = onJump
    }

    /// Returns at once: the caller is the event-tap callback.
    func perform(_ action: WindowMarkAction) {
        switch action {
        case .save(let slot): save(to: slot)
        case .jump(let slot): jump(to: slot)
        }
    }

    private func save(to slot: Int) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        Self.queue.async { [weak self] in
            let window = AX.frontWindow(ofApplication: pid)
            let id = window.flatMap {
                TargetProvider.windowID($0) ?? TargetProvider.windowID(matching: $0, pid: pid)
            }
            let frame = window.flatMap(AX.frame)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let id else {
                        Log.general.notice(
                            "mark \(slot, privacy: .public): pid \(pid, privacy: .public) has no window to save")
                        NSSound.beep()
                        return
                    }
                    self.marks[slot] = Mark(window: id, pid: pid)
                    Log.general.notice(
                        "mark \(slot, privacy: .public): saved window \(id, privacy: .public)")
                    if let frame { self.flash(frame) }
                }
            }
        }
    }

    private func jump(to slot: Int) {
        let mark = marks[slot]
        Self.queue.async { [weak self] in
            let isOpen = mark.map { Self.owner(of: $0.window) == $0.pid } ?? false
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let mark, isOpen else {
                        Log.general.notice("mark \(slot, privacy: .public): no window to jump to")
                        self?.marks[slot] = nil
                        NSSound.beep()
                        return
                    }
                    self.onJump(mark.window)
                    SwitchTarget.focusWindow(id: mark.window, pid: mark.pid)
                }
            }
        }
    }

    /// The process owning a window, or nil once the window is gone.
    private nonisolated static func owner(of id: CGWindowID) -> pid_t? {
        let info = CGWindowListCopyWindowInfo([.optionIncludingWindow], id) as? [[String: Any]]
        return info?.first?[kCGWindowOwnerPID as String] as? pid_t
    }

    /// Shows which window was saved. Nothing else on screen changes when a mark is set.
    private func flash(_ frame: CGRect) {
        SnapPreview.shared.show(frame)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.flashDuration) {
            MainActor.assumeIsolated { SnapPreview.shared.hide() }
        }
    }
}
