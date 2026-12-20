import AppKit
import ApplicationServices

/// Which windows share an edge, and where that edge leaves them once it moves.
enum SharedEdge {
    enum Side: CaseIterable {
        case left, right, top, bottom

        var opposite: Side {
            switch self {
            case .left: return .right
            case .right: return .left
            case .top: return .bottom
            case .bottom: return .top
            }
        }

        var isVertical: Bool { self == .left || self == .right }

        /// Where this side of `frame` is, in top-left coordinates.
        func position(in frame: CGRect) -> CGFloat {
            switch self {
            case .left: return frame.minX
            case .right: return frame.maxX
            case .top: return frame.minY
            case .bottom: return frame.maxY
            }
        }
    }

    struct Window: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let frame: CGRect
    }

    /// How far from one gap apart two edges may be and still count as shared. A terminal rounds its
    /// height to whole lines, so a tiled one stops up to a line short of its neighbour.
    private static let tolerance: CGFloat = 20
    /// The narrowest a neighbour is pushed. Most apps stop well before this.
    static let minimumLength: CGFloat = 100

    /// The sides of a window that moved, or nil when both sides of an axis did: that is the whole
    /// window moving, or a tile growing back to its old size as it is dragged out.
    static func movedSides(from start: CGRect, to now: CGRect) -> Set<Side>? {
        let moved = Set(
            Side.allCases.filter { abs($0.position(in: now) - $0.position(in: start)) > 1 })
        if moved.isSuperset(of: [.left, .right]) || moved.isSuperset(of: [.top, .bottom]) {
            return nil
        }
        return moved
    }

    /// Every window that has to follow when `side` of `source` moves, with the side of it that does.
    ///
    /// Walks back and forth across the edge, so dragging the left side of a top-right quarter moves
    /// the left half and, through it, the bottom-right quarter too.
    static func followers(
        of source: Window, side: Side, among windows: [Window], gap: CGFloat
    ) -> [CGWindowID: Side] {
        var found: [CGWindowID: Side] = [:]
        var unvisited = windows.filter { $0.id != source.id }
        var pending = [(frame: source.frame, side: side)]
        while let (frame, side) = pending.popLast() {
            for window in unvisited where touches(frame, side, window.frame, gap: gap) {
                found[window.id] = side.opposite
                pending.append((window.frame, side.opposite))
            }
            unvisited.removeAll { found[$0.id] != nil }
        }
        return found
    }

    private static func touches(
        _ frame: CGRect, _ side: Side, _ other: CGRect, gap: CGFloat
    ) -> Bool {
        let distance = side.opposite.position(in: other) - side.position(in: frame)
        let outward = side == .right || side == .bottom ? distance : -distance
        guard abs(outward - gap) <= tolerance else { return false }
        let shared: CGFloat
        let shorter: CGFloat
        if side.isVertical {
            shared = min(frame.maxY, other.maxY) - max(frame.minY, other.minY)
            shorter = min(frame.height, other.height)
        } else {
            shared = min(frame.maxX, other.maxX) - max(frame.minX, other.minX)
            shorter = min(frame.width, other.width)
        }
        return shared > shorter / 2
    }

    /// `frame` with one side moved and the other three where they were.
    static func frame(_ frame: CGRect, moving side: Side, by delta: CGFloat) -> CGRect {
        var (left, right, top, bottom) = (frame.minX, frame.maxX, frame.minY, frame.maxY)
        let width = min(minimumLength, frame.width)
        let height = min(minimumLength, frame.height)
        switch side {
        case .left: left = min(left + delta, right - width)
        case .right: right = max(right + delta, left + width)
        case .top: top = min(top + delta, bottom - height)
        case .bottom: bottom = max(bottom + delta, top + height)
        }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
    }

    /// The windows someone can see, given the list front to back. A tile buried under another
    /// window still lines up with its old neighbours, and should not be resized behind your back.
    static func visible(_ windows: [Window]) -> [Window] {
        windows.enumerated().filter { index, window in
            !windows[..<index].contains { front in
                let overlap = front.frame.intersection(window.frame)
                return !overlap.isNull
                    && overlap.width * overlap.height
                        > window.frame.width * window.frame.height / 2
            }
        }.map(\.element)
    }
}

/// Drag the edge between two tiled windows and both of them resize.
///
/// The dragged window is resized by its own app, as always. The monitors are passive, and this only
/// reads where the window has got to and moves the neighbours' edges by the same amount.
///
/// The main thread services the keyboard tap, so past the press it does nothing but ask for a pass.
/// One pass runs at a time, and requests made during it collapse into one more: a slow app makes
/// its window lag behind the drag, and nothing else.
///
/// The monitors see neither the grow and shrink chords nor the modifier-drag, whose press its own
/// tap swallows. Those two announce themselves, through `shortcutWillResize` and `modifierDrag`.
@MainActor
final class NeighborResize {
    var isEnabled = false {
        didSet {
            guard isEnabled != oldValue else { return }
            isEnabled ? install() : uninstall()
        }
    }

    /// Whether the resizes this app makes itself count as well.
    var followsOwnResizes = false
    var gap: CGFloat = 0
    var appRules: [String: AppRule] = [:]
    var titleRules: [CompiledTitleRule] = []

    /// How far either side of a window's border a press may land. macOS starts a resize from a few
    /// points outside the window as well as inside.
    private static let grabDistance: CGFloat = 10
    /// How long after the release to look once more, for an app still catching up with the drag.
    private nonisolated static let settleDelay: TimeInterval = 0.2
    /// How soon a second press of a resize chord counts as carrying on from the first. Key repeat
    /// is far quicker than a slow neighbour, and one caught halfway no longer lines up.
    private static let repeatInterval: TimeInterval = 1

    private let queue = DispatchQueue(label: "com.cmdtab.neighborresize", qos: .userInteractive)
    private var monitors: [Any] = []
    private var session: NeighborResizeSession?
    private var isPassRunning = false
    private var isPassWanted = false
    private var lastShortcut: ShortcutResize?

    private struct ShortcutResize {
        let window: CGWindowID
        let edge: WindowDirection
        let session: NeighborResizeSession
        var pressed: Date
    }

    /// Global monitors only: AppKit runs its own event loop while one of our windows is resized, so
    /// a local monitor would see the press and none of the drag.
    private func install() {
        monitors = [
            NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                guard !SyntheticEvent.isOurs(event.cgEvent) else { return }
                MainActor.assumeIsolated { self?.mouseDown(at: NSEvent.mouseLocation) }
            },
            NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDragged) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestPass() }
            },
            NSEvent.addGlobalMonitorForEvents(matching: .leftMouseUp) { [weak self] _ in
                MainActor.assumeIsolated { self?.mouseUp() }
            },
        ].compactMap { $0 }
    }

    private func uninstall() {
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        session = nil
        lastShortcut = nil
    }

    private func mouseDown(at point: CGPoint) {
        session = nil
        guard let primary = NSScreen.primary else { return }
        let pointer = CGPoint(x: point.x, y: primary.frame.height - point.y)
        let windows = MainLoopMonitor.marking("neighbor-resize window list") {
            Self.onScreenWindows()
        }
        // Either side of the edge can be the one that resizes, and a press just outside a window is
        // inside another, so every border near the pointer is a candidate until one of them moves.
        let pressed = windows.filter {
            $0.frame.insetBy(dx: -Self.grabDistance, dy: -Self.grabDistance).contains(pointer)
                && !$0.frame.insetBy(dx: Self.grabDistance, dy: Self.grabDistance).contains(pointer)
        }
        guard !pressed.isEmpty else { return }
        session = makeSession(pressed: pressed, windows: windows)
    }

    private func makeSession(
        pressed: [SharedEdge.Window], windows: [SharedEdge.Window]
    ) -> NeighborResizeSession {
        NeighborResizeSession(
            pressed: pressed, windows: SharedEdge.visible(windows), gap: gap, appRules: appRules,
            titleRules: titleRules)
    }

    private func mouseUp() {
        guard let session else { return }
        self.session = nil
        Self.finish(session, on: queue)
    }

    private nonisolated static func finish(
        _ session: NeighborResizeSession, on queue: DispatchQueue
    ) {
        queue.async { _ = session.pass() }
        queue.asyncAfter(deadline: .now() + settleDelay) { _ = session.pass() }
    }

    /// Call before a chord moves `edge` of the front window of `pid`, and run the result once the
    /// window has been written. nil when the neighbours are to stay put.
    func shortcutWillResize(_ edge: WindowDirection, pid: pid_t) -> (@Sendable () -> Void)? {
        guard isEnabled, followsOwnResizes else { return nil }
        let windows = MainLoopMonitor.marking("neighbor-resize window list") {
            Self.onScreenWindows()
        }
        guard let front = windows.first(where: { $0.pid == pid }) else { return nil }
        let now = Date()
        let session: NeighborResizeSession
        if let last = lastShortcut, last.window == front.id, last.edge == edge,
            now.timeIntervalSince(last.pressed) < Self.repeatInterval
        {
            session = last.session
        } else {
            // All of the app's windows: the one the chord resizes is whichever it has focused.
            session = makeSession(pressed: windows.filter { $0.pid == pid }, windows: windows)
        }
        lastShortcut = ShortcutResize(
            window: front.id, edge: edge, session: session, pressed: now)
        return { [queue] in Self.finish(session, on: queue) }
    }

    func modifierDrag(_ event: MouseWindowDrag.ResizeEvent) {
        guard isEnabled, followsOwnResizes else { return }
        switch event {
        case .began(let pid, let windows):
            session = makeSession(pressed: windows.filter { $0.pid == pid }, windows: windows)
        case .resized:
            requestPass()
        case .ended:
            mouseUp()
        }
    }

    private func requestPass() {
        guard let session else { return }
        guard !isPassRunning else {
            isPassWanted = true
            return
        }
        isPassRunning = true
        queue.async { [weak self] in
            let isLive = session.pass()
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.passFinished(session, isLive: isLive) }
            }
        }
    }

    private func passFinished(_ finished: NeighborResizeSession, isLive: Bool) {
        isPassRunning = false
        if !isLive, session === finished { session = nil }
        guard isPassWanted else { return }
        isPassWanted = false
        requestPass()
    }

    /// Ordinary windows on screen, front to back.
    nonisolated static func onScreenWindows() -> [SharedEdge.Window] {
        let info =
            CGWindowListCopyWindowInfo(
                [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        return (info ?? []).compactMap { window in
            guard window[kCGWindowLayer as String] as? Int == 0,
                let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
                let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                let id = window[kCGWindowNumber as String] as? CGWindowID,
                let raw = window[kCGWindowBounds as String] as? [String: CGFloat],
                let frame = CGRect(dictionaryRepresentation: raw as CFDictionary)
            else { return nil }
            return SharedEdge.Window(id: id, pid: pid, frame: frame)
        }
    }
}

/// One press, from the windows as they were when it landed. Used on `NeighborResize.queue` alone
/// once it is built, which is what makes the unchecked conformance true.
private final class NeighborResizeSession: @unchecked Sendable {
    private struct Follower {
        let window: AXUIElement
        let start: CGRect
        /// The sides of this window that move, each with the side of `source` it copies.
        var edges: [SharedEdge.Side: SharedEdge.Side]
        var written: CGRect
    }

    private let pressed: [SharedEdge.Window]
    private let windows: [SharedEdge.Window]
    private let gap: CGFloat
    private let appRules: [String: AppRule]
    private let titleRules: [CompiledTitleRule]

    /// The window being resized, once one of `pressed` has changed size.
    private var source: SharedEdge.Window?
    private var followedSides: Set<SharedEdge.Side> = []
    private var followers: [CGWindowID: Follower] = [:]

    init(
        pressed: [SharedEdge.Window], windows: [SharedEdge.Window], gap: CGFloat,
        appRules: [String: AppRule], titleRules: [CompiledTitleRule]
    ) {
        self.pressed = pressed
        self.windows = windows
        self.gap = gap
        self.appRules = appRules
        self.titleRules = titleRules
    }

    /// Moves the neighbours to where the dragged edge is now. False once the press has turned out
    /// not to be a resize.
    func pass() -> Bool {
        if source == nil {
            for window in pressed {
                guard let now = WindowTiler.serverBounds(of: window.id) else { continue }
                guard let sides = SharedEdge.movedSides(from: window.frame, to: now) else {
                    return false
                }
                guard !sides.isEmpty else { continue }
                guard element(for: window) != nil else { return false }
                source = window
                break
            }
        }
        guard let source else { return true }
        guard let now = WindowTiler.serverBounds(of: source.id) else { return true }
        guard let sides = SharedEdge.movedSides(from: source.frame, to: now) else {
            // A modifier-drag let go in a snap corner: the window has left the edges it shared.
            for id in followers.keys { move(id, with: source.frame, now: source.frame) }
            return true
        }
        // A corner drag may reach its second side well after its first.
        for side in sides.subtracting(followedSides) { follow(side, of: source) }
        for id in followers.keys { move(id, with: source.frame, now: now) }
        return true
    }

    private func follow(_ side: SharedEdge.Side, of source: SharedEdge.Window) {
        followedSides.insert(side)
        let found = SharedEdge.followers(of: source, side: side, among: windows, gap: gap)
        for window in windows {
            guard let moving = found[window.id] else { continue }
            if followers[window.id] != nil {
                followers[window.id]?.edges[moving] = side
            } else if let element = element(for: window) {
                followers[window.id] = Follower(
                    window: element, start: window.frame, edges: [moving: side],
                    written: window.frame)
            }
        }
    }

    private func move(_ id: CGWindowID, with start: CGRect, now: CGRect) {
        guard let follower = followers[id] else { return }
        let target = follower.edges.reduce(follower.start) { frame, edge in
            SharedEdge.frame(
                frame, moving: edge.key,
                by: edge.value.position(in: now) - edge.value.position(in: start))
        }
        guard target != follower.written else { return }
        followers[id]?.written = target
        AX.setFrame(follower.window, target, sizing: true)

        // An app that refuses the size keeps the new origin, which pushes its far edge out.
        let corner: ResizeCorner
        switch (follower.edges[.left] != nil, follower.edges[.top] != nil) {
        case (true, true): corner = .topLeft
        case (true, false): corner = .bottomLeft
        case (false, true): corner = .topRight
        case (false, false): return
        }
        if let actual = AX.frame(follower.window),
            let origin = MouseDragGeometry.reanchored(target, actual: actual, corner: corner)
        {
            AX.setPosition(follower.window, origin)
        }
    }

    /// The window over Accessibility, or nil when it has none or a rule says never to tile it.
    private func element(for window: SharedEdge.Window) -> AXUIElement? {
        let bundleID = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier
        if let bundleID, appRules[bundleID]?.neverTile == true { return nil }
        guard
            let element = AX.window(
                ofApplication: window.pid, id: window.id, matching: window.frame),
            !titleRules.protectsFromTiling(element, bundleID: bundleID)
        else { return nil }
        return element
    }
}
