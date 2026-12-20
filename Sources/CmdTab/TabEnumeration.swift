import AppKit
import ApplicationServices

/// Finds the tabs of a browser or terminal's windows through Accessibility, for the
/// `.tabs` scoped-trigger session.
///
/// There is no `AXTab` role and no app tells us it has tabs at all, so this is a search rather than
/// a read: walk each window, depth-bounded, for the first `AXTabGroup` whose descendants
/// include at least two `AXRadioButton`s, and treat those as the tabs. One algorithm rather than a
/// per-app table, because the shape is the same everywhere it has been measured, only the depth to
/// it differs:
///
/// - Safari: `AXWindow > AXSplitGroup > AXTabGroup > AXGroup > AXOpaqueProviderGroup >
///   AXRadioButton`. The active tab reports `AXValue == 1`; `AXSelected` is nil.
/// - Chrome/Brave/other Chromium hosts: the `AXTabGroup` sits about six anonymous `AXGroup`s down,
///   and its radio buttons are its direct children. The active tab reports `AXSelected == true`.
///   Chromium's bookmark bar also carries buttons sharing the open tabs' titles, which is why only
///   the matched `AXTabGroup`'s own descendants are ever collected — a sibling bar is never walked.
/// - Ghostty: `AXWindow > AXTabGroup > AXRadioButton`, active marked by `AXValue`. Ghostty reports
///   no windows at all while backgrounded, which is not a failure worth logging — see `enumerate`.
///
/// VS Code and Xcode are not supported: VS Code's tab strip is not an `AXTabGroup` within the depth
/// bound below, and Xcode is slow enough answering Accessibility that it is not worth the wait on
/// every tabs-scoped session. Neither gets a denylist entry — they simply find nothing, the same
/// outcome as any other app with no tabs — because a denylist keyed on bundle identifiers is a table
/// this file was written to avoid, and nothing measured here shows a false positive to justify one.
enum TabEnumeration {
    /// How far down a window to search for the tab group. Chromium's is the deepest measured case,
    /// six anonymous groups down; this leaves headroom without letting a search wander through an
    /// app's entire, possibly enormous, accessibility tree.
    static let maxSearchDepth = 12

    /// How far below a matched `AXTabGroup` to collect radio buttons from. Safari's sit three levels
    /// down, behind a group and an opaque provider; this covers that with headroom to spare without
    /// reopening the search to unrelated siblings once the tab group itself is found.
    static let maxCollectDepth = 6

    /// Total wall time a tabs-scoped session's enumeration is allowed across every app, so one slow
    /// responder cannot stall the panel — see `enumerate`.
    static let enumerationBudget: TimeInterval = 0.15

    /// One discovered tab: enough to show a tile and to act on a pick.
    struct TabRef {
        let pid: pid_t
        let window: AXUIElement
        let element: AXUIElement
        let title: String
        let isActive: Bool
    }

    // MARK: - Pure search

    /// The facts the search needs from a node in an accessibility tree, generic so the search below
    /// can be exercised against a fake tree in tests — real `AXUIElement`s only exist inside a
    /// trusted, running process, and this is the one part of the tab feature that can be tested
    /// exhaustively without one.
    protocol Node {
        var role: String? { get }
        var children: [Self] { get }
        var title: String? { get }
        /// `AXSelected`, when the host sets it (Chromium, Ghostty). nil when it does not (Safari).
        var isSelected: Bool? { get }
        /// `AXValue`, when the host uses it to mark the active tab (Safari, Ghostty). nil otherwise.
        var axValue: Int? { get }
    }

    /// The tabs of `root` — the radio-button descendants of the first `AXTabGroup` found with at
    /// least two of them — or nil when nothing in `root` looks like a tab strip at all.
    ///
    /// Also nil once `isExpired` says so, checked at every node: the depth bounds cap how far down
    /// a walk goes but not how wide, and a Finder list view or a Mail message list is thousands of
    /// rows at one depth, each a round trip. Checked only between apps, as the budget used to be,
    /// one such app ran the whole walk however long it took, on the queue the switcher's own
    /// refresh runs on. A walk cut short answers nil rather than a partial strip — a tab list with
    /// half the tabs missing reads as the whole of it.
    static func findTabs<N: Node>(in root: N, maxSearchDepth: Int = maxSearchDepth,
        maxCollectDepth: Int = maxCollectDepth, isExpired: () -> Bool = { false }
    ) -> [N]? {
        let found = findTabGroup(
            in: root, depth: 0, maxDepth: maxSearchDepth, collectDepth: maxCollectDepth,
            isExpired: isExpired)
        guard let found, !isExpired() else { return nil }
        return found
    }

    /// Depth-first, stopping at the first qualifying `AXTabGroup` rather than the best one — the
    /// first real tab strip a window exposes is the one this feature means, and continuing past it
    /// only risks a second, unrelated group (a settings pane's own tab control, say) winning by
    /// virtue of being walked later.
    ///
    /// Returns the group's radio buttons rather than the group, because qualifying it already
    /// collected them — handing back the group had `findTabs` walk the same subtree a second time.
    private static func findTabGroup<N: Node>(
        in node: N, depth: Int, maxDepth: Int, collectDepth: Int, isExpired: () -> Bool
    ) -> [N]? {
        guard depth <= maxDepth, !isExpired() else { return nil }
        if node.role == "AXTabGroup" {
            let radios = collectRadioButtons(
                under: node, depth: 0, maxDepth: collectDepth, isExpired: isExpired)
            if radios.count >= 2 { return radios }
        }
        for child in node.children {
            if let found = findTabGroup(
                in: child, depth: depth + 1, maxDepth: maxDepth, collectDepth: collectDepth,
                isExpired: isExpired)
            {
                return found
            }
            // Stop the loop, not just the next visit: each sibling would otherwise be handed to a
            // call that turns it away at once, which is cheap, but a wide node is the case this
            // check exists for.
            if isExpired() { return nil }
        }
        return nil
    }

    /// Every `AXRadioButton` under `node`, depth-bounded — the tabs of a candidate `AXTabGroup`,
    /// and the test of whether it is one.
    private static func collectRadioButtons<N: Node>(
        under node: N, depth: Int, maxDepth: Int, isExpired: () -> Bool
    ) -> [N] {
        guard depth <= maxDepth, !isExpired() else { return [] }
        var found: [N] = []
        for child in node.children {
            // Before the role read, which is the round trip.
            guard !isExpired() else { break }
            if child.role == "AXRadioButton" { found.append(child) }
            found += collectRadioButtons(
                under: child, depth: depth + 1, maxDepth: maxDepth, isExpired: isExpired)
        }
        return found
    }

    /// A tab counts as active on `AXSelected` where the host sets it, falling back to `AXValue == 1`
    /// where it does not (Safari never sets `AXSelected` at all).
    static func isActive<N: Node>(_ node: N) -> Bool {
        if let selected = node.isSelected { return selected }
        if let value = node.axValue { return value == 1 }
        return false
    }

    // MARK: - Real accessibility tree

    /// Adapts a live `AXUIElement` to the pure search above.
    private struct AXNode: Node {
        let element: AXUIElement
        var role: String? { AX.copyString(element, kAXRoleAttribute) }
        var children: [AXNode] { AX.children(of: element).map(AXNode.init) }
        var title: String? { AX.copyString(element, kAXTitleAttribute) }
        var isSelected: Bool? { AX.copyBool(element, kAXSelectedAttribute) }
        var axValue: Int? { AX.copyInt(element, kAXValueAttribute) }
    }

    /// The tabs of one window, active tab first — cheaper for a caller that only
    /// wants to show it ahead of its siblings than tagging every tile and sorting downstream. Empty
    /// when the walk runs past `deadline`; see `findTabs`. No deadline by default, for a caller
    /// with no session to keep waiting — the opt-in harness test.
    static func tabs(
        pid: pid_t, window: AXUIElement, deadline: DispatchTime = .distantFuture
    ) -> [TabRef] {
        guard
            let radios = findTabs(
                in: AXNode(element: window), isExpired: { DispatchTime.now() >= deadline })
        else { return [] }
        let refs = radios.map { node in
            TabRef(
                pid: pid, window: window, element: node.element,
                title: node.title ?? "", isActive: isActive(node))
        }
        return refs.sorted { $0.isActive && !$1.isActive }
    }

    /// Every tab of every given app's windows, gathered within `deadline` — see
    /// `enumerationBudget`. Apps stay in the order given, each with its front window's tabs first.
    ///
    /// Two passes: the front window of every app, then the other windows with the time left over.
    /// In one pass, a browser with ten windows would take the time of the apps after it.
    /// An app that reports no windows (Ghostty while backgrounded) is skipped
    /// silently rather than logged, since "not running a window right now" is routine for it, not a
    /// failure. An app the deadline catches mid-walk contributes nothing this pass — the walk stops
    /// at the node it had reached, see `findTabs` — and its tiles come back on the next tabs-scoped
    /// session, the same as any other app the switcher was too slow to reach.
    ///
    /// Each app gets a slice of what is left rather than the whole of it — see `slice`. One budget
    /// shared first-come was spent by whichever app came first with a wide tree, and a Finder list
    /// view is wide enough to spend all of it: every app after it found nothing, on every session,
    /// since the order never changed. `pids` should arrive most recently used first, so the slices
    /// go to the apps the user is most likely to want tabs from.
    ///
    /// Accessibility IPC throughout, so this belongs on the caller's background queue — same
    /// constraint as everything else in `AX`.
    static func enumerate(pids: [pid_t], deadline: DispatchTime) -> [TabRef] {
        var fronts: [pid_t: AXUIElement] = [:]
        var found: [pid_t: [TabRef]] = [:]
        forEachSlice(of: pids, deadline: deadline) { pid, own in
            guard
                let window = frontWindow(
                    ofApplication: pid, isExpired: { DispatchTime.now() >= own })
            else { return }
            fronts[pid] = window
            found[pid] = tabs(pid: pid, window: window, deadline: own)
        }
        forEachSlice(of: pids.filter { fronts[$0] != nil }, deadline: deadline) { pid, own in
            for window in AX.windows(of: AX.application(pid)) where window != fronts[pid] {
                guard DispatchTime.now() < own else { return }
                guard AX.isSwitchableWindow(window) else { continue }
                found[pid, default: []] += tabs(pid: pid, window: window, deadline: own)
            }
        }
        return pids.flatMap { found[$0] ?? [] }
    }

    private static func forEachSlice(
        of pids: [pid_t], deadline: DispatchTime, _ body: (pid_t, DispatchTime) -> Void
    ) {
        for (offset, pid) in pids.enumerated() {
            let now = DispatchTime.now()
            guard now < deadline else { return }
            body(pid, slice(now: now, deadline: deadline, appsLeft: pids.count - offset))
        }
    }

    /// The deadline for the next app: an even share of the time left, but never less than
    /// `minimumSlice`, and never past the overall deadline.
    ///
    /// Shared out of what is *left*, not of the original budget, so an app that answers quickly
    /// hands its unused time on to the ones after it.
    ///
    /// The floor is for the machine with twenty apps open: an even share there is seven
    /// milliseconds, which would cut short the very walk the session is for — the browser the user
    /// was just in, first in MRU order, whose tab group sits six groups down. With the floor, the
    /// apps at the front of the MRU order get a walk worth having and the tail gets whatever is
    /// left, which is the right way round. The number is a judgement, not a measurement.
    static func slice(now: DispatchTime, deadline: DispatchTime, appsLeft: Int) -> DispatchTime {
        guard appsLeft > 1, now < deadline else { return deadline }
        let left = deadline.uptimeNanoseconds - now.uptimeNanoseconds
        let share = max(left / UInt64(appsLeft), UInt64(minimumSlice * 1_000_000_000))
        return min(deadline, now + .nanoseconds(Int(share)))
    }

    /// The least an app is given of the budget while there is that much left — see `slice`.
    static let minimumSlice: TimeInterval = 0.03

    /// `AX.frontWindow`, with the deadline checked between its reads.
    ///
    /// The lookup is up to three round trips — focused window, main window, the window list —
    /// before the walk even starts, and it sat outside the budget entirely: an app hung past the
    /// messaging timeout cost three of them, three quarters of a second, however little of the
    /// budget was left. Checked between reads, the most one app can overrun its slice by is a
    /// single timeout. The same order and the same fallbacks as `AX.frontWindow`, so the window
    /// searched first is the one the rest of the app treats as front.
    private static func frontWindow(
        ofApplication pid: pid_t, isExpired: () -> Bool
    ) -> AXUIElement? {
        let app = AX.application(pid)
        var candidates: [AXUIElement] = []
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard !isExpired() else { return nil }
            guard let window = AX.copyElement(app, attribute as String) else { continue }
            if AX.isSwitchableWindow(window) { return window }
            candidates.append(window)
        }
        guard !isExpired() else { return nil }
        let windows = AX.windows(of: app)
        if let window = windows.first(where: AX.isSwitchableWindow) { return window }
        return candidates.first ?? windows.first(where: AX.isWindow)
    }
}
