import CoreGraphics
import Foundation

/// Reads which Space a window is on, and switches a display to a Space. There is no public API for
/// either, so both go through private SkyLight symbols resolved with `dlsym` — the same approach
/// (and framework) as `SystemSwitcher`'s ⌘-Tab takeover. A missing symbol on a future macOS is a
/// graceful no-op rather than a crash. Inherently best-effort and fragile across OS versions.
///
/// Deliberately read-and-reveal only. *Moving* a window to another Space is not here because it
/// cannot be done through these APIs from an ordinary process, still true as of macOS 27:
/// `CGSMoveWindowsToManagedSpace`, `SLSMoveWindowsToManagedSpace` and the remove-then-add pair all
/// resolve, are all accepted, and all silently do nothing for a window this process does not own.
/// Re-measured on 26.6.2 with a control that settles what the failure means: the identical call
/// moves the *calling process's own* window on the first try. They are gated on ownership, not
/// broken, and the tools that get around it inject into Dock, which requires SIP partially disabled.
///
/// Re-checked on macOS 27 against another process's window (a TextEdit document, placed on Space 1,
/// asked to move to Space 3): all three routes were accepted and all three left it on Space 1. The
/// gate has not been relaxed, so `DesktopMover`'s gesture remains the only route — worth recording,
/// because a major-version bump is exactly when this would have been worth re-testing.
///
/// `DesktopMover` does the move instead, by driving the gesture a person would — see its header for
/// the three cheaper routes that were measured dead first.
enum SpaceMover {
    private typealias MainConnectionFn = @convention(c) () -> Int32
    private typealias CopyManagedFn = @convention(c) (Int32) -> Unmanaged<CFArray>?
    private typealias CopyWindowsForSpacesFn = @convention(c) (
        Int32, UInt32, CFArray, UInt32,
        UnsafeMutablePointer<UInt64>, UnsafeMutablePointer<UInt64>
    ) -> Unmanaged<CFArray>?
    private typealias SetCurrentSpaceFn = @convention(c) (Int32, CFString, UInt64) -> Void
    private typealias ShowHideSpacesFn = @convention(c) (Int32, CFArray) -> Void
    private typealias CopySpacesForWindowsFn = @convention(c) (Int32, UInt32, CFArray)
        -> Unmanaged<CFArray>?
    private typealias MenuBarVisibleFn = @convention(c) (Int32, UInt64) -> Bool
    private typealias SpaceResetMenuBarFn = @convention(c) (Int32, UInt64) -> Void

    /// `nonisolated(unsafe)` because a dyld handle is an opaque pointer and so not `Sendable`.
    /// Safe: it is a `let`, initialised once by the runtime's thread-safe lazy-static machinery and
    /// never written again, and `dlsym` against it is itself thread-safe.
    private nonisolated(unsafe) static let handle = dlopen(
        "/System/Library/PrivateFrameworks/SkyLight.framework/Versions/A/SkyLight", RTLD_LAZY)

    private static func symbol<T>(_ name: String, _ type: T.Type) -> T? {
        guard let handle, let pointer = dlsym(handle, name) else { return nil }
        return unsafeBitCast(pointer, to: T.self)
    }

    private static let mainConnection = symbol("CGSMainConnectionID", MainConnectionFn.self)
    private static let copyManaged = symbol("CGSCopyManagedDisplaySpaces", CopyManagedFn.self)
    private static let copyWindowsForSpaces =
        symbol("CGSCopyWindowsWithOptionsAndTags", CopyWindowsForSpacesFn.self)
    private static let setCurrentSpace =
        symbol("CGSManagedDisplaySetCurrentSpace", SetCurrentSpaceFn.self)
    private static let showSpaces = symbol("CGSShowSpaces", ShowHideSpacesFn.self)
    private static let hideSpaces = symbol("CGSHideSpaces", ShowHideSpacesFn.self)
    private static let copySpacesForWindows =
        symbol("CGSCopySpacesForWindows", CopySpacesForWindowsFn.self)
    /// The menu bar's two entries on 26C5056a, both window-server calls rather than AppKit's:
    /// `CGSIsMenuBarVisibleOnSpace` answers what is *drawn* for a Space, and `CGSSpaceResetMenuBar`
    /// is what AppKit itself asks for when a fullscreen app enters or leaves its Space. See
    /// `reconcileMenuBar`. Both resolve on this build; `_NSSetMenuBarVisible`,
    /// `CGSSetMenuBarVisibilityOverrideOnDisplay` and `HIMenuBarRequestVisibility` do not, so they
    /// are not used.
    private static let menuBarVisibleOnSpace =
        symbol("CGSIsMenuBarVisibleOnSpace", MenuBarVisibleFn.self)
    private static let spaceResetMenuBar =
        symbol("CGSSpaceResetMenuBar", SpaceResetMenuBarFn.self)

    /// Breadth of the per-Space window query. `0x0` misses a window or two per Space and `0x7` pulls
    /// in shadow and helper surfaces that name no switchable window; `0x2` is the setting that
    /// returned exactly the real windows when checked against `CGWindowListCopyWindowInfo`.
    private static let spaceWindowOptions: UInt32 = 0x2

    static var isAvailable: Bool {
        mainConnection != nil && copyManaged != nil && copyWindowsForSpaces != nil
    }

    /// Where a window lives and what is currently in front on that window's display.
    struct SpaceState {
        let windowSpace: UInt64
        let currentSpace: UInt64
        let display: String
    }

    /// What `reveal` found and did. The state comes back with it so callers can log where the
    /// window was without paying for the whole display/Space enumeration a second time.
    struct Reveal {
        /// nil when the layout could not be read at all.
        let state: SpaceState?
        /// Whether a Space switch was actually needed and issued.
        let switched: Bool
    }

    /// Where `window` lives and what is currently in front on that window's display.
    ///
    /// The single source of truth for every Space decision here, so the two ids can be logged side
    /// by side — the only way to tell "the window really is on this Desktop" from "the lookup is
    /// lying". nil when the layout can't be read at all, and also nil for a minimized window: one
    /// sitting in the Dock occupies no Space, which is a distinction callers need before they decide
    /// whether a pick is a Desktop switch or an unminimize.
    ///
    /// Read-only, unlike `reveal` — callers that only need to *know* where a window is must not pay
    /// a Space animation to find out.
    static func spaceState(of window: CGWindowID) -> SpaceState? {
        guard window != 0 else { return nil }
        return windowSpaces()[window]
    }

    /// Every window the window server currently places on a Space, and where it is.
    ///
    /// Built by asking each Space which windows it holds rather than asking each window which Space
    /// it is on. `CGSCopySpacesForWindows` is the natural call for the latter and on macOS 26 it no
    /// longer answers: it reports only the Space that is currently in front, and it returns the
    /// *union* over the window array it is handed rather than one entry per window. Measured against
    /// six real windows of one app spread over five Desktops, it returned `[1]` — the Desktop in
    /// front — and nothing at all for the other five, so every off-Desktop lookup came back empty
    /// and `reveal` had no Space to switch to. That failure is specific to *other* processes'
    /// windows: for a window of our own the same call answers in full, which is what
    /// `confinement(of:)` relies on — see there for the measurement.
    ///
    /// The reverse direction has no such problem, and it is per-display for free: the Space list
    /// arrives grouped by display, so each window carries the display its Space belongs to and
    /// `reveal` switches the monitor that actually holds it. A second monitor keeps its own Space
    /// list and its own "current", which is exactly what a per-window query could not express.
    ///
    /// A window on no Space at all is simply absent, which is the answer callers need rather than a
    /// failure: a minimized window sits in the Dock and occupies no Space, so there is nothing for a
    /// Space switch to reach and the caller must restore it instead.
    ///
    /// One window-server round trip per Space. Callers that need many windows placed should take the
    /// whole map once rather than calling `spaceState` in a loop.
    static func windowSpaces() -> [CGWindowID: SpaceState] {
        windowSpaces(in: managedDisplays())
    }

    /// `windowSpaces` over a display list the caller has already read.
    ///
    /// Split out for `placement`, which needs the Space *order* as well and would otherwise pay for
    /// the display walk twice over — once here and once in `userSpaceIDs`.
    private static func windowSpaces(in displays: [[String: Any]]) -> [CGWindowID: SpaceState] {
        guard let mainConnection, let copyWindowsForSpaces, !displays.isEmpty else { return [:] }
        let cid = mainConnection()
        var out: [CGWindowID: SpaceState] = [:]
        // Windows placed by a Space that was in front on its own display. A second display's
        // current Space must not take one of these back — see the note at the assignment.
        var settled: Set<CGWindowID> = []
        for display in displays {
            guard let spaces = display["Spaces"] as? [[String: Any]],
                let identifier = display["Display Identifier"] as? String
            else { continue }
            let current = (display["Current Space"] as? [String: Any]).flatMap(spaceID(from:)) ?? 0
            for space in spaces.compactMap(spaceID(from:)) {
                var setTags: UInt64 = 0
                var clearTags: UInt64 = 0
                guard
                    let raw = copyWindowsForSpaces(
                        cid, 0, [NSNumber(value: space)] as CFArray, spaceWindowOptions,
                        &setTags, &clearTags)?.takeRetainedValue(),
                    let ids = raw as? [NSNumber]
                else { continue }
                let state = SpaceState(
                    windowSpace: space, currentSpace: current, display: identifier)
                for number in ids {
                    // A window can sit on several Spaces at once — an app set to "All Desktops" in
                    // the Dock's options being the everyday case, and it is then listed by each of
                    // them. Whichever copy is on the Space already in front wins: reporting a window
                    // the user is looking at as living elsewhere would have `reveal` animate them
                    // off the Desktop they are on to "reach" it.
                    //
                    // `current` is per display, so on two monitors an "All Desktops" window is in
                    // front on *both* and matched this twice — with the later display overwriting
                    // the earlier, which is how a window visible on the monitor you are looking at
                    // came back naming the other one and had `reveal` switch the wrong display. The
                    // first such match is kept instead. Which display wins is genuinely arbitrary —
                    // the window really is on both, and nothing cheap distinguishes them — but it is
                    // now stable, and a Space in front is never displaced by another Space in front.
                    let id = number.uint32Value
                    guard !settled.contains(id) else { continue }
                    let isCurrent = space == current
                    if out[id] == nil || isCurrent { out[id] = state }
                    if isCurrent { settled.insert(id) }
                }
            }
        }
        return out
    }

    /// Switches whichever display holds `window` to the Space that window is on.
    ///
    /// Without this a window on another Desktop cannot be reached at all: `AXRaise` only orders
    /// windows *within* the Space they already occupy, and activating an app does not follow one of
    /// its windows across Desktops. Clicking the preview thumbnail of a window on Desktop 2 while
    /// looking at Desktop 1 therefore brought the app forward on Desktop 1 and left the clicked
    /// window exactly where it was.
    ///
    /// Works per display, so it covers both halves of the same problem: the target Space may be on
    /// another monitor, in which case that monitor is the one switched.
    ///
    /// Takes the placement rather than looking it up, and a nil one is the answer, not a cue to go
    /// and ask: the read behind it walks every Space on every display, and the caller has already
    /// paid for it — it has to know whether the window is on a Desktop or in the Dock before it can
    /// decide to come here at all. `nil` therefore means "on no Space", which is what it reports.
    @discardableResult
    static func reveal(window: CGWindowID, state: SpaceState?) -> Reveal {
        guard let state else {
            Log.general.notice("space reveal: no Space for window \(window, privacy: .public)")
            return Reveal(state: nil, switched: false)
        }
        // Already looking at it. Worth checking — a redundant switch still animates, which on the
        // common case (same Desktop) would put a needless lurch in front of every pick.
        guard state.windowSpace != state.currentSpace else {
            return Reveal(state: state, switched: false)
        }
        guard setCurrentSpace != nil, mainConnection != nil else {
            Log.general.notice("space reveal: cannot switch Space, private symbol unavailable")
            return Reveal(state: state, switched: false)
        }
        // The Space to hide is read here rather than taken from `state`, and that is the whole of
        // the difference between one Desktop on screen and two.
        //
        // `state` is a snapshot, and on the path that reaches this call it is an old one by
        // construction: the caller has just spent the better part of a second activating the app and
        // watching to see whether macOS would travel on its own. A Desktop change during that second
        // — the user's own, or macOS's switch landing just after the caller gave up on it — moves
        // the Desktop out from under the reading, and hiding the Space that *was* current then
        // leaves the one that actually is composited on screen with the destination shown on top of
        // it. Both Desktops are drawn at once, the picked window among them, and the next genuine
        // transition re-composites and takes it away again: "the window came over to my Desktop, and
        // went back the moment I switched Desktops by hand".
        //
        // Only the hide is affected. The destination and the display belong to the window, not to
        // wherever the user happens to be standing when the switch is issued.
        let origin = currentSpace(ofDisplay: state.display) ?? state.currentSpace
        let fresh = SpaceState(
            windowSpace: state.windowSpace, currentSpace: origin, display: state.display)
        guard origin != state.windowSpace else {
            Log.general.notice(
                """
                space reveal: window \(window, privacy: .public) is already on space \
                \(origin, privacy: .public); no switch
                """)
            return Reveal(state: fresh, switched: false)
        }
        Log.general.notice(
            "space reveal: window \(window, privacy: .public) space \(origin, privacy: .public) -> \(state.windowSpace, privacy: .public)"
        )
        switchDisplay(state.display, from: origin, to: state.windowSpace)
        return Reveal(state: fresh, switched: true)
    }

    /// Points `display` at `space`, taking `origin` down behind it: the switch `reveal` performs,
    /// for a caller that already knows both ends. `DesktopMover` uses it to put the user back on
    /// the Desktop they were looking at after moving a window it had to bring in front first.
    /// `origin` must be what the display is showing *now*, re-read rather than remembered — see
    /// `reveal` for the two-Desktops-composited bug a stale one causes.
    ///
    /// Returns false, having done nothing, when the private symbols are missing.
    @discardableResult
    static func switchDisplay(_ display: String, from origin: UInt64, to space: UInt64) -> Bool {
        guard let setCurrentSpace, let mainConnection else { return false }
        let cid = mainConnection()
        // Show the destination and hide the origin *around* the current-Space write, rather than
        // making that write the whole of the switch.
        //
        // `CGSManagedDisplaySetCurrentSpace` on its own only re-points the window server's "which
        // Space is current" field. It does not swap what is composited, and the two then disagree
        // for as long as nothing forces a redraw: every query in this file reports the new Space and
        // the screen keeps drawing the old one, with the window that was just raised painted on top
        // of it. That is precisely the reported bug — "the app I picked jumped onto the Desktop I
        // was already on, and went back to its own Desktop as soon as I switched Desktops manually."
        // Nothing had moved either time. `windowSpace` is identical before and after in every log of
        // it; the first half was a stale composite, and the second half was the next genuine
        // transition finally re-compositing and revealing where the window had been all along.
        //
        // `CGSShowSpaces`/`CGSHideSpaces` are the calls that move the Space contents, and pairing
        // them with the write is what turns this from a bookkeeping change into a switch the display
        // actually performs. Show before hide: the reverse order takes the outgoing Desktop down
        // first and flashes the empty desktop picture in between.
        //
        // The write goes *between* them rather than after both, and that is the ordering the pairing
        // above did not fix on its own. Hiding the origin while the window server still calls it the
        // current Space asks it to take down the Desktop it believes it is displaying, and it does
        // not always oblige: three days of log hold 108 travels, one decline, and that one decline
        // is the only pick in the period whose `after activation` stack still listed a window from
        // the Space just left — the stale composite this whole comment is about, surviving the
        // show/hide pair. Making the destination current first leaves the hide with nothing to
        // argue about. The three orderings measured before this one were show/hide/set,
        // hide/show/set and set alone; none of them tried the write in the middle.
        //
        // Kept optional rather than required. This is the fallback path — it runs when macOS has
        // already declined to travel on its own — and a future macOS that drops these two symbols is
        // better served by the old bookkeeping-only switch than by no switch at all.
        if let showSpaces, let hideSpaces {
            showSpaces(cid, [NSNumber(value: space)] as CFArray)
            setCurrentSpace(cid, display as CFString, space)
            hideSpaces(cid, [NSNumber(value: origin)] as CFArray)
        } else {
            Log.general.notice(
                "space switch: no show/hide symbols; the switch may not re-composite the display")
            setCurrentSpace(cid, display as CFString, space)
        }
        // The menu bar is part of what a real transition maintains and this switch does not run.
        // See `reconcileMenuBar`.
        reconcileMenuBar(onSpace: space, from: origin)
        return true
    }

    /// Whether `space` is a fullscreen app's own Space — the `type 4` entry in
    /// `CGSCopyManagedDisplaySpaces` — where the menu bar is the system's to hide, rather than a
    /// Desktop, where it is drawn. nil when the layout cannot be read.
    static func isFullScreen(space: UInt64) -> Bool? {
        isFullScreen(space: space, in: managedDisplays())
    }

    /// The rule above over a layout, so it can be tested against the `type` values without a
    /// window server.
    static func isFullScreen(space: UInt64, in displays: [[String: Any]]) -> Bool? {
        for display in displays {
            guard let spaces = display["Spaces"] as? [[String: Any]] else { continue }
            for entry in spaces where spaceID(from: entry) == space {
                return (entry["type"] as? Int) == 4
            }
        }
        return nil
    }

    /// The menu bar's own state for `space`: true when the window server is drawing it, false when
    /// it is hidden, nil when the symbol or the Space is not there.
    static func menuBarVisible(onSpace space: UInt64) -> Bool? {
        guard let menuBarVisibleOnSpace, let mainConnection else { return nil }
        return menuBarVisibleOnSpace(mainConnection(), space)
    }

    /// Makes the menu bar follow the Space a private switch has just moved to, and says in the log
    /// which way that went.
    ///
    /// The private switch re-points the window server's record of which Space is current without
    /// running the transition macOS runs for a real one, and the menu bar is maintained by that
    /// transition. Two things the user sees follow from it, both reported against 1.1.4: a
    /// fullscreen Space switched to privately keeps the menu bar drawn over its window, and coming
    /// back to a Desktop leaves the fullscreen app's menus in the bar while a different app is
    /// frontmost — the bar keeps the state of the Space it was last built for.
    ///
    /// Read rather than assumed. `menuBarVisible(onSpace:)` is the window server's own answer, so a
    /// bar that is already right costs one round trip and nothing else, and a bar that is wrong is
    /// reset through `CGSSpaceResetMenuBar` — the call AppKit makes at a fullscreen boundary, which
    /// has the server rebuild the bar for that Space. If it still disagrees afterwards, or the
    /// symbol is gone, that is logged as an error rather than left as a silent glitch: on this
    /// macOS the private switch has no way to force a re-composite, and a build that only pretends
    /// to have fixed the menu bar would be worse than the one that admits it.
    ///
    /// The second half of the repair is deferred, because the menus a Desktop's bar should carry
    /// belong to whichever app is frontmost *after* the pick's own raise and front, which land
    /// behind `SwitchTarget.spaceSettleDelay`. Called on the window server's connection from
    /// whichever queue issued the switch, which every other call in this file already does.
    static func reconcileMenuBar(onSpace space: UInt64, from origin: UInt64) {
        guard let mainConnection, let fullScreen = isFullScreen(space: space) else { return }
        let cid = mainConnection()
        let wanted = !fullScreen
        guard let before = menuBarVisible(onSpace: space) else {
            Log.general.notice(
                """
                space switch: cannot read the menu bar for space \(space, privacy: .public) \
                (CGSIsMenuBarVisibleOnSpace unavailable); leaving it alone
                """)
            return
        }
        guard before != wanted else {
            Log.general.notice(
                """
                space switch: menu bar already \(wanted ? "shown" : "hidden", privacy: .public) \
                on space \(space, privacy: .public) as \(fullScreen ? "a fullscreen Space" : "a Desktop", privacy: .public) requires
                """)
            return
        }
        guard let spaceResetMenuBar else {
            Log.general.error(
                """
                space switch: menu bar \(before ? "shown" : "hidden", privacy: .public) on space \
                \(space, privacy: .public) where it should be \(wanted ? "shown" : "hidden", privacy: .public); \
                CGSSpaceResetMenuBar unavailable, so it cannot be corrected
                """)
            return
        }
        Log.general.notice(
            """
            space switch: menu bar \(before ? "shown" : "hidden", privacy: .public) on space \
            \(space, privacy: .public) where it should be \(wanted ? "shown" : "hidden", privacy: .public); \
            resetting the bar for that Space
            """)
        spaceResetMenuBar(cid, space)
        // Off the issuing queue: `focusQueue` may still be waiting on this switch, and the bar can
        // be read back a few tenths of a second later just as well. `DispatchQueue.main` only
        // because that is where AppKit's own menu bar work is serialised.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            Self.reportMenuBar(after: space, wanted: wanted)
        }
        // Leaving a fullscreen Space is the other half of the report: the Desktop that comes up has
        // to carry the front app's menus, not the fullscreen app's. Rebuilt once the pick's front
        // has landed, which the caller does ~0.45s after the switch.
        if isFullScreen(space: origin) == true {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                spaceResetMenuBar(cid, space)
                Log.general.notice(
                    """
                    space switch: menu bar rebuilt for space \(space, privacy: .public) after leaving \
                    fullscreen space \(origin, privacy: .public)
                    """)
            }
        }
    }

    /// Says whether the reset in `reconcileMenuBar` took, once the server has had time to apply it.
    private static func reportMenuBar(after space: UInt64, wanted: Bool) {
        guard let now = menuBarVisible(onSpace: space) else { return }
        if now == wanted {
            Log.general.notice(
                """
                space switch: menu bar \(wanted ? "shown" : "hidden", privacy: .public) on space \
                \(space, privacy: .public) after the reset
                """)
        } else {
            Log.general.error(
                """
                space switch: menu bar still \(now ? "shown" : "hidden", privacy: .public) on space \
                \(space, privacy: .public) after the reset; the private switch cannot make macOS \
                re-evaluate it
                """)
        }
    }

    /// Which Space `display` is showing right now, and nothing else.
    ///
    /// One window-server round trip, where `windowSpaces` costs one *per Space* because it asks each
    /// one for its windows. That difference is the whole reason this exists: a poll waiting for a
    /// Desktop transition wants only this number, and calling `spaceState` in a loop to get it —
    /// which `spaceState` itself warns against — turned a single pick into a hundred round trips on
    /// the queue the pick is waiting on.
    ///
    /// nil when the layout cannot be read, which a caller must not confuse with "not there yet".
    static func currentSpace(ofDisplay display: String) -> UInt64? {
        for entry in managedDisplays() where (entry["Display Identifier"] as? String) == display {
            return (entry["Current Space"] as? [String: Any]).flatMap(spaceID(from:))
        }
        return nil
    }

    /// The window server's display/Space layout, one round trip.
    ///
    /// The single read every query in this file is built from, so a caller that needs two of them
    /// takes the list once and passes it down rather than asking twice for the same answer. Empty
    /// when the layout cannot be read at all, which every caller treats the same way as no displays.
    private static func managedDisplays() -> [[String: Any]] {
        guard let mainConnection, let copyManaged,
            let displays = copyManaged(mainConnection())?.takeRetainedValue() as? [[String: Any]]
        else { return [] }
        return displays
    }

    /// Whether macOS is set to travel to a window's Desktop when its app is activated — the Mission
    /// Control checkbox "When switching to an application, switch to a Space with open windows for
    /// that application".
    ///
    /// It decides which of two opposite things an ordinary activation does to a window on another
    /// Desktop: with it on, macOS switches Desktops and leaves the window alone; with it off, macOS
    /// drags the window to the Desktop in front of you. Every warning in `SwitchTarget` about
    /// activation "gathering" a window describes the *off* behaviour, so a caller that wants to lean
    /// on the system's own switch has to establish which regime it is in first.
    ///
    /// Absent means on: that is the macOS default, and the key is only written once the user has
    /// touched the checkbox.
    static var systemSwitchesSpaceOnActivate: Bool {
        guard
            let value = CFPreferencesCopyAppValue(
                "workspaces-auto-swoosh" as CFString, "com.apple.dock" as CFString)
        else { return true }
        return (value as? Bool) ?? true
    }

    /// Every user Space on one display, in order.
    ///
    /// Per display rather than flattened, unlike the badge's list below, because a Desktop move has
    /// to clamp against the ends of the list the window's own display actually has — and because
    /// Mission Control draws one Spaces Bar per display, so this is the list the drop target is
    /// indexed into. Empty when the display is unknown, which callers treat as "cannot move".
    static func userSpaceIDs(ofDisplay display: String) -> [UInt64] {
        for entry in managedDisplays() where (entry["Display Identifier"] as? String) == display {
            guard let spaces = entry["Spaces"] as? [[String: Any]] else { return [] }
            return spaces.filter { ($0["type"] as? Int) == 0 }.compactMap(spaceID(from:))
        }
        return []
    }

    /// The most user Spaces any display has right now — how many "Move to desktop N" rows name a
    /// Desktop that exists. The maximum rather than any one display's count, because the rows act
    /// on whichever display the focused window is on at press time, and a row that works on one
    /// display of a mixed desk should not vanish because the other has fewer. One round trip.
    static func maxUserSpaceCount() -> Int {
        managedDisplays().map { display in
            ((display["Spaces"] as? [[String: Any]]) ?? [])
                .filter { ($0["type"] as? Int) == 0 }.count
        }.max() ?? 0
    }

    /// Every user Space that exists right now, keyed by the UUID macOS files app bindings under.
    ///
    /// The bridge between a stored assignment and a live Desktop. `com.apple.spaces`'s
    /// `app-bindings` names its destination by UUID and nothing else, and a UUID is the only
    /// identifier here that means the same Desktop tomorrow: `ManagedSpaceID` is handed out per
    /// session — measured on this machine, the six Desktops of one display carry ids 4, 5, 6, 1, 7,
    /// 8, so it is not even an ordering — and a position in the Spaces Bar shifts the moment a
    /// Desktop is added or removed.
    ///
    /// A Space with an empty UUID is keyed under `""` — but only when it is the only one. It is the
    /// display's original Desktop, and a binding *can* name it: measured, apps assigned to the
    /// fourth Desktop here, whose UUID is empty, read back from `app-bindings` as `""`, while All
    /// Desktops reads back as `"AllSpaces"`. Skipping it, as this once did, left every app assigned
    /// there wherever a display change put it. Two such Spaces — plausible once a second display
    /// brings its own original Desktop, unmeasured — would leave `""` naming either, and handing a
    /// binding the wrong Desktop is worse than leaving the window where it is, so then neither is.
    static func spaceIDsByUUID() -> [String: UInt64] {
        let displays = managedDisplays()
        var ids = spaceIDsByUUID(in: displays)
        // The "only when it is the only one" rule above checks the desk as it is *now* — but a
        // restore only runs after the desk has changed, which is exactly when the second such
        // Space would already be gone with its display. So the ambiguity is remembered the first
        // time it is seen: a desk that has ever shown two Desktops with no UUID is a desk where
        // `""` may name the one that is now unplugged, and from then on it names neither. The
        // flag never clears itself; wrongly refusing a move leaves a window where the user put
        // it, wrongly making one files it somewhere nobody asked for.
        let defaults = UserDefaults.standard
        if blankUUIDSpaceCount(in: displays) > 1 {
            defaults.set(true, forKey: blankUUIDAmbiguousKey)
        }
        if defaults.bool(forKey: blankUUIDAmbiguousKey) {
            ids.removeValue(forKey: "")
        }
        return ids
    }

    /// Remembers that this Mac has, at least once, had two Desktops with no UUID at the same time
    /// — see `spaceIDsByUUID()`.
    static let blankUUIDAmbiguousKey = "desktopAssignmentBlankUUIDAmbiguous"

    /// How many user Spaces across the desk carry no UUID — the count `spaceIDsByUUID`'s empty-key
    /// rule turns on, separated out so the sticky-ambiguity wrapper and the tests can ask it of a
    /// layout directly.
    static func blankUUIDSpaceCount(in displays: [[String: Any]]) -> Int {
        displays.reduce(0) { count, display in
            guard let spaces = display["Spaces"] as? [[String: Any]] else { return count }
            return count
                + spaces.filter {
                    ($0["type"] as? Int) == 0 && ($0["uuid"] as? String)?.isEmpty == true
                }.count
        }
    }

    /// `spaceIDsByUUID()` over a given layout, so the empty-UUID rule can be tested against the
    /// two-display case one machine cannot be relied on to produce.
    static func spaceIDsByUUID(in displays: [[String: Any]]) -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        var blank: [UInt64] = []
        for display in displays {
            guard let spaces = display["Spaces"] as? [[String: Any]] else { continue }
            for space in spaces where (space["type"] as? Int) == 0 {
                guard let uuid = space["uuid"] as? String, let id = spaceID(from: space)
                else { continue }
                if uuid.isEmpty { blank.append(id) } else { out[uuid] = id }
            }
        }
        if blank.count == 1 { out[""] = blank[0] }
        return out
    }

    /// Every user Space in order, flattened across displays.
    ///
    /// Flattened deliberately: the badge numbers Spaces the way the user counts them ("Desktop 3"),
    /// and on the single-display setups where Spaces are actually numbered that is exactly right.
    /// `userSpaceIDs(ofDisplay:)` is the per-display one, for callers that must clamp.
    private static func userSpaceIDs(in displays: [[String: Any]]) -> [UInt64] {
        displays.flatMap { display -> [UInt64] in
            guard let spaces = display["Spaces"] as? [[String: Any]] else { return [] }
            return spaces.filter { ($0["type"] as? Int) == 0 }.compactMap(spaceID(from:))
        }
    }

    /// Where a set of windows sit: the Desktop number for the badge, and the raw Space id.
    ///
    /// Both come out of the same walk, which is the reason they are one call. The id is what the
    /// "windows on this Desktop" filter compares against, and it is deliberately the *raw* id rather
    /// than the index: an index is a position in today's Desktop ordering, so adding or removing a
    /// Desktop renumbers every window that was placed under the old one, where the id names the same
    /// Desktop for as long as it exists. The badge can afford to be renumbered — it is a label that
    /// is rebuilt on the next refresh; a filter cannot, because being renumbered means showing the
    /// wrong windows.
    ///
    /// Costs no Accessibility round-trips, but is still meant for the background refresh rather than
    /// anything on the key path.
    ///
    /// Placed from one `windowSpaces` map rather than a query per window: the per-window call this
    /// used to make reported nothing for any window that was not on the Desktop in front, so the
    /// badge went missing on precisely the windows it exists to label.
    ///
    /// The display list is read once and handed to both halves. Each used to take its own copy of
    /// the same layout, so every badge pass that got past the single-Space guard below read it
    /// twice — and the two readings could disagree, since a Desktop switch between them would order
    /// the Spaces against one layout and place the windows against another.
    struct Placement {
        /// Desktop number per window, 0-based, for the badge. Empty when there is only one Desktop,
        /// which is what keeps the badge off the tiles on a machine that has never made a second.
        var indices: [CGWindowID: Int] = [:]
        /// The Space each window is on. Empty on a single-Desktop machine, along with `indices` —
        /// see the guard in `placement`.
        var spaces: [CGWindowID: UInt64] = [:]
    }

    static func placement(of windows: [CGWindowID]) -> Placement {
        guard !windows.isEmpty else { return Placement() }
        let displays = managedDisplays()
        let ordered = userSpaceIDs(in: displays)
        // One Desktop, one answer, and it is worth taking *before* the walk below rather than after:
        // `windowSpaces` is a window-server round trip per Space and this runs on every refresh, so
        // the machine with a single Desktop — which is most of them — must not pay for a question it
        // cannot have. Empty is the right answer for both halves there. No badge, because there is
        // no number worth showing; and no Space ids, because "windows on this Desktop" on a machine
        // with one Desktop is every window, which is what a nil id already means to the filter.
        guard ordered.count > 1 else { return Placement() }

        let placed = windowSpaces(in: displays)
        var out = Placement()
        for window in windows {
            guard let space = placed[window]?.windowSpace else { continue }
            out.spaces[window] = space
            guard let index = ordered.firstIndex(of: space) else { continue }
            out.indices[window] = index
        }
        return out
    }

    /// The Space in front on each display, as raw ids.
    ///
    /// A *set*, and one entry per display rather than one answer overall, because "the current
    /// Desktop" is not a single thing on a machine with more than one monitor: each display has its
    /// own Space list and its own current Space, and a window on the second monitor's front Space is
    /// every bit as much "here" as one on the first monitor's.
    ///
    /// One window-server round trip, which is what makes it cheap enough to read at the moment the
    /// switcher opens rather than at the moment its list was built. That distinction is the whole
    /// point: a window's own Space does not change when you switch Desktops, but *which* Space is in
    /// front does — so the fresh half of the comparison has to be this one.
    static func currentSpaceIDs() -> Set<UInt64> {
        var out: Set<UInt64> = []
        for display in managedDisplays() {
            guard let current = (display["Current Space"] as? [String: Any]).flatMap(spaceID(from:))
            else { continue }
            out.insert(current)
        }
        return out
    }

    /// The one Space the window server has confined `window` to, or nil when it is tagged with
    /// every Space — or when there is only one Space, or the layout cannot be read.
    ///
    /// For a `.canJoinAllSpaces` window the server's tag, not AppKit's flag, is what decides whether
    /// an order-in draws: ordered front on a Space it is not tagged with, `isVisible` reads true and
    /// nothing appears. The two can come apart — seen 2026-09-18 with both switcher panels tagged to
    /// Desktop 1 alone while their behaviour still read `.canJoinAllSpaces`.
    ///
    /// `CGSCopySpacesForWindows` here despite the caveat on `windowSpaces`: that is about placing
    /// *other* apps' windows, where the per-window call answered only for the front Space. For a
    /// window of our own it returned the full set every time. Mask `0x7`; `0x1`, `0x2` and `0x4`
    /// all came back empty.
    ///
    /// Cheap enough to sit on every show path, including the preview strip's per-hover `present`:
    /// the tag read is one window-server round trip, measured at 0.04ms best / 0.14ms mean over 200
    /// runs *with* the display walk included — and the display walk only runs at all when the tag
    /// set has already come back as a single Space, which is the case being repaired.
    static func confinement(of window: CGWindowID) -> UInt64? {
        guard window != 0, let mainConnection, canReadConfinement, let copySpacesForWindows
        else { return nil }
        guard
            let raw = copySpacesForWindows(
                mainConnection(), 0x7, [NSNumber(value: window)] as CFArray)?.takeRetainedValue(),
            let tags = raw as? [NSNumber]
        else { return nil }
        return confinement(tags.map { $0.uint64Value }, in: managedDisplays())
    }

    /// The rule above over a tag set and a layout, and the place the "confined" judgement is made.
    ///
    /// A window that joins all Spaces is tagged with every Space **of its own display**, not of the
    /// desk: the displays composite independently, and neither the tag nor the meaning of "all
    /// Spaces" crosses between them. So a panel on a second monitor with a single Desktop
    /// legitimately comes back with exactly one tag, and judging that against the Space count of the
    /// whole desk — which is what this did — read it as pinned. That is the 1.1.4 report exactly:
    /// 59 of 60 invocations logged `confined to space 520` and a failed repair, every one of them
    /// the panel on the one-Desktop display, and the panel was in fact on every Space it could be.
    ///
    /// The pin this exists to catch is a **multi-Space** display reporting a single Space, which is
    /// what the 2026-09-18 occurrence was (one Desktop of six). A display with one Space cannot be
    /// pinned in any way that matters — there is nothing else to show the window on — so a single
    /// tag there is the healthy reading, not a fault.
    ///
    /// A tag naming a Space the layout does not know, or no tag at all, is also nil: both are a
    /// reading racing a display change, and rebuilding the panel on a guess costs more than a
    /// missed repair.
    static func confinement(_ tags: [UInt64], in displays: [[String: Any]]) -> UInt64? {
        guard tags.count == 1, let space = tags.first else { return nil }
        for display in displays {
            guard let spaces = display["Spaces"] as? [[String: Any]],
                spaces.contains(where: { spaceID(from: $0) == space })
            else { continue }
            return spaces.count > 1 ? space : nil
        }
        return nil
    }

    /// Whether the per-window tag query resolved — evaluated once, and the one place a missing
    /// symbol is said out loud. `confinement` returns nil for "healthy" and for "cannot ask" alike,
    /// so without this a macOS that dropped `CGSCopySpacesForWindows` would switch the Space repair
    /// off with nothing in the log to show it. A `static let` initialiser runs once and is
    /// thread-safe, which is all the log-once needs.
    private static let canReadConfinement: Bool = {
        if copySpacesForWindows == nil {
            Log.general.notice(
                "space confinement: CGSCopySpacesForWindows unavailable; the all-Spaces repair is off")
        }
        return copySpacesForWindows != nil
    }()

    private static func spaceID(from space: [String: Any]) -> UInt64? {
        (space["ManagedSpaceID"] as? NSNumber)?.uint64Value
            ?? (space["id64"] as? NSNumber)?.uint64Value
    }
}
