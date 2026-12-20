import AppKit
import Combine
import CoreGraphics
import SwiftUI

private enum Key {
    static let tab = 48
    static let escape = 53
    static let delete = 51
    static let space = 49
    static let leftArrow = 123
    static let rightArrow = 124
    static let downArrow = 125
    static let upArrow = 126
    static let enter = 36

    /// Keycodes for 1–9 and 0 on the number row and again on the keypad, mapped to the tile position
    /// each one selects. The number row is not sequential — 5, 6, 7, 8 and 9 are 23, 22, 26, 28, 25 —
    /// so this has to be a table. 0 sits past 9 on the keyboard, so it takes the tenth tile.
    ///
    /// These are physical key positions, which is right for the keys labelled 0–9 on ANSI-style
    /// layouts. A layout that puts digits behind Shift (AZERTY) would still match by position.
    static let digits: [Int: Int] = [
        18: 1, 19: 2, 20: 3, 21: 4, 23: 5, 22: 6, 26: 7, 28: 8, 25: 9, 29: 10,
        83: 1, 84: 2, 85: 3, 86: 4, 87: 5, 88: 6, 89: 7, 91: 8, 92: 9, 82: 10,
    ]
}

/// Owns the switcher's state machine and decides which key events to swallow.
///
/// Everything here runs on the main thread from inside the event tap callback, so it must stay
/// cheap. The expensive part — enumerating windows over Accessibility — is deferred to the
/// provider's background refresh and lands after the panel is already on screen.
///
/// The invariant that keeps this safe, and that any new feature on the key path has to hold to:
/// **`handle` reads cheap in-memory state, decides swallow / don't-swallow, and posts everything
/// else.** A tap that overruns the system's deadline is disabled outright, and while it is down
/// every keystroke on the machine is dropped — so SwiftUI layout, Accessibility calls, LaunchServices
/// and NSWorkspace all belong behind a `DispatchQueue.main.async`, never inline.
///
/// What that `async` does and does not buy, because the difference is easy to get wrong and the
/// failure it hides is the loudest one this app has: it gets the *callback* to return, which is the
/// only thing the callback itself can control. It does not take the work off the tap's thread. The
/// run-loop source is added to `CFRunLoopGetMain()` (see `EventTap.start`), so posted work runs on
/// the very loop the tap is serviced from, ahead of the *next* event — and the system's deadline
/// runs from when an event is posted, not from when the callback is entered, so a main thread busy
/// elsewhere starves the tap just as effectively as a slow callback would. Posting is therefore
/// necessary and not sufficient: anything landing on main has to be short as well. Work that cannot
/// promise that gets a queue of its own — `TargetProvider.axQueue`, `WindowTiler.queue`,
/// `SwitchTarget.focusQueue`, `LaunchArrangementWatcher.axQueue` — which is where every
/// Accessibility call in this app lives, and the mouse tap goes one further and takes a whole
/// thread (`MouseWindowDrag.TapThread`). The keyboard tap cannot follow it there: `handle` touches
/// main-actor state throughout, so its home is main and the burden stays on keeping main free.
@MainActor
final class SwitcherController {
    private let model = SwitcherModel()
    private let provider = TargetProvider()
    private lazy var panels = PanelGroup(model: model)
    private lazy var preview = PreviewCoordinator(switcher: panels) { [weak self] in
        self?.isVisible ?? false
    }
    /// The Space-toggled full-size preview of the highlighted tile. Off by default; see the type.
    private lazy var quickPreview = QuickPreview(switcher: panels) { [weak self] in
        self?.isVisible ?? false
    }
    /// Live window thumbnails drawn as tile artwork in window mode. Off by default; see the type.
    private let thumbnails = TileThumbnails()
    /// Republishes captures into the model as they land.
    ///
    /// A subscription rather than sampling `thumbnails.images` at the call site: the captures arrive
    /// in batches over the life of the session, long after `beginThumbnails` returned, and the whole
    /// design is that the panel does not wait for them. Sampling once would show only whatever had
    /// happened to complete before the panel drew, which on a cold list is nothing.
    private var thumbnailSubscription: AnyCancellable?
    private var tap: EventTap?
    /// Which withheld key-downs are still waiting for their key-up. See `KeyPairing`.
    private var keyPairing = KeyPairing()
    private var isVisible = false {
        didSet {
            publishTapState()
            // Focus must not wander while a list built from the old frontmost app is on screen —
            // see `FocusFollowsMouse.isSwitcherVisible`.
            focusFollows.isSwitcherVisible = isVisible
        }
    }
    /// Second source of truth for "is the trigger still down". See `startWatchdog`.
    private var watchdog: Timer?

    // Quick-switch arming: between a trigger press and the show-delay firing, the panel is not yet
    // on screen. Releasing the modifier in that window switches straight to the previous target.
    private var armed = false { didSet { publishTapState() } }
    private var armedBackwards = false
    private var armedTargets: [SwitchTarget] = []
    private var armWorkItem: DispatchWorkItem?
    /// Modifiers of whichever hotkey opened the current session; releasing them ends it.
    private var activeHeld: CGEventFlags = [.maskCommand] { didSet { publishTapState() } }
    /// The key that opened the session, which is the key that cycles it. `hotkey.keyCode` for the
    /// main trigger; the same-app and scoped chords each have their own, and a second press of one
    /// of those used to be swallowed with nothing to show for it — the chord that opened a list
    /// could not move through it, where macOS's own ⌘-` can.
    private var activeKeyCode = Key.tab

    // A same-app cycle whose window list is still being fetched. The list can't be built on the tap
    // callback (per-window Accessibility walk), so the trigger is swallowed before there is anything
    // to show — which means a modifier released inside that window has to be remembered and acted on
    // when the list lands. Without that, a quick tap — by far the most common way this key is used —
    // would do nothing at all.
    private var pendingSameApp = false { didSet { publishTapState() } }
    private var pendingSameAppReleased = false
    private var sameAppDeadline: DispatchWorkItem?
    /// How long to wait for the frontmost app's window list before abandoning the cycle.
    private let sameAppTimeout: TimeInterval = 2

    /// Bumped whenever a session begins or ends. Async work started by one session carries the token
    /// it was launched under and drops itself if the token has moved on, so a slow fetch can never
    /// reach in and mutate a session it does not belong to.
    private var sessionToken = 0

    /// Whether the open session's list was narrowed by its opener rather than built from
    /// `provider.mode`. See `showWith`, which sets it, and the background refresh it gates.
    private var isScopedSession = false

    /// Icons already resolved for launch suggestions, held across keystrokes.
    ///
    /// `NSWorkspace.icon(forFile:)` is disk-backed, and `launchSuggestions` is reached
    /// synchronously from the tap callback — the one place in this app where being slow costs the
    /// user every keystroke on the machine. Uncached it was paid per suggestion per keystroke, with
    /// a cold IconServices or a bundle on a slow volume in the tail. Favourites already get this
    /// treatment through `TargetProvider.appInfoCache`; this is the same bargain for the catalogue.
    /// Bounded by the number of installed apps, and an icon changing mid-session is not worth an
    /// invalidation path.
    private var launchIcons: [String: NSImage] = [:]
    /// Bundle ids whose icon is being fetched off the main thread — see `fetchLaunchIcon`.
    private var fetchingLaunchIcons: Set<String> = []

    /// The default browser's icon, resolved once and reused for every fallback tile — a URL/search
    /// fallback opens through the browser, so its icon is the honest answer to "what will this
    /// tile do", the same argument `launchIcons` makes for a launch suggestion's own app icon.
    /// Resolved against a throwaway `https://` URL because `urlForApplication(toOpen:)` answers
    /// for a URL's *handler*, and there is no API that just asks "what is the default browser".
    ///
    /// Warmed by `fallbackSettings` the moment a browser fallback is switched on, not left for the
    /// first fallback tile to fault in: that first tile is built on the tap callback, and this is a
    /// LaunchServices lookup plus an icon read.
    private lazy var browserIcon: NSImage? = {
        guard let placeholder = URL(string: "https://example.com"),
            let app = NSWorkspace.shared.urlForApplication(toOpen: placeholder)
        else { return nil }
        return NSWorkspace.shared.icon(forFile: app.path)
    }()

    /// Whether anything opens a URL scheme, per scheme, for the URL fallback's explicit-scheme
    /// check — see `SwitcherFallbacks.url`. That check is a LaunchServices lookup and it runs on
    /// the keystroke path, so each scheme pays it once. `http`/`https` are settled without asking:
    /// they are what the fallback builds itself, and a Mac with no browser is not a case to design
    /// the key path around. A handler installed mid-process is picked up on the next launch, which
    /// is a fair price for a cache this small.
    private var schemeHandlers: [String: Bool] = ["http": true, "https": true]

    private func hasHandler(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased() else { return false }
        if let known = schemeHandlers[scheme] { return known }
        let found = SwitcherFallbacks.handlerExists(url)
        schemeHandlers[scheme] = found
        return found
    }

    /// Whether this session is *allowed* to stay up after the trigger is released.
    private var isSticky = false { didSet { publishTapState() } }

    /// The session's end-of-life rules, as a value. See `SessionRelease` — the logic lives there so
    /// it can be tested without an event tap, a panel or Accessibility.
    private var release: SessionRelease {
        SessionRelease(isSticky: isSticky, activeHeld: activeHeld)
    }

    private var staysOpenOnRelease: Bool { release.staysOpenOnRelease }

    /// Set from Settings: whether a session stays up when the trigger is released.
    var stickyMode = false

    // MARK: - Secure input (Carbon hot key) session

    /// Whether the session on screen was opened by a Carbon hot key press while secure input had the
    /// tap deaf. It changes the session's end-of-life rules: there is no modifier release to watch
    /// for and no keyboard for the panel to own, so the watchdog and the sticky guards stand down and
    /// `secureIdle` decides when the selection commits.
    private var isSecureInputSession = false

    /// The commit policy of a secure-input session: what is known about the trigger modifier, the
    /// 0.6s countdown that only runs while nothing is known, and the 8s backstop. See
    /// `SecureInputIdleCommit`.
    private var secureIdle = SecureInputIdleCommit()

    /// The one-shot work item enforcing the countdown. One at a time: a press replaces it.
    private var secureIdleWork: DispatchWorkItem?

    /// The one-shot work item enforcing the backstop. Re-armed by every press, since the backstop
    /// measures silence rather than the age of the session.
    private var secureBackstopWork: DispatchWorkItem?
    private var stickyOutsideMonitor: Any?
    private var stickyIdleTimer: Timer?
    private var stickyCeilingTimer: Timer?
    /// When the sticky session was last touched, polled by `stickyIdleTimer`.
    private var lastStickyActivity = Date()
    /// How long a sticky session may sit untouched before it dismisses itself.
    private let stickyIdleTimeout: TimeInterval = 20
    /// Absolute cap on a sticky session, never extended by activity. The idle timer alone was not a
    /// bound at all: every keystroke resets it, and while the panel is up every keystroke on the
    /// machine is swallowed — so someone typing at a panel they cannot see (on another display, say)
    /// held their own keyboard captive indefinitely, which is the failure that started all of this.
    ///
    /// Five minutes rather than the one it began as, and the number moved because the two timers
    /// are not doing the same job. The idle timeout above is the guard that actually fires in
    /// ordinary use: a panel nobody is touching is gone in twenty seconds, which covers walking
    /// away and opening it by accident. This one can only be reached by *continuous* interaction,
    /// and a minute of that is a person using Stay open exactly as advertised — browsing, typing a
    /// filter, changing their mind. Cutting them off there produced a panel that vanished
    /// mid-sentence with nothing on screen to say why, which is the one failure a mode built to
    /// stay open must not have.
    ///
    /// It stays a hard cap and stays un-extendable, because the state it bounds is machine-wide
    /// keyboard capture and there is no keystroke-level way to tell deliberate use from someone
    /// typing at a panel they cannot see — both look like activity. Widening the window it can be
    /// wrong in from one minute to five is the whole of the trade: the keyboard is still returned
    /// on its own, and now only in the case the bound was written for.
    private let stickyMaxDuration: TimeInterval = 300

    /// Relayouts immediately when the panel is already up, so dragging a slider in settings
    /// resizes a visible switcher live.
    var metrics: Metrics {
        get { model.metrics }
        set {
            guard newValue != model.metrics else { return }
            model.metrics = newValue
            if isVisible { panels.layout() }
        }
    }

    /// The window-tiling bindings, as a snapshot the tap callback can read without touching a store.
    /// Pushed by `AppDelegate` whenever they change.
    var tiling: WindowTilingBindings = .defaults {
        didSet {
            publishTapState()
            dragSnap.gap = tiling.gap
            mouseWindowDrag.gap = tiling.gap
            let edges = DragSnap.EdgeOptions(
                topHalf: tiling.dragSnapTopHalf, bottomThirds: tiling.dragSnapBottomThirds)
            dragSnap.edgeOptions = edges
            mouseWindowDrag.edgeOptions = edges
            targetHighlight.gap = tiling.gap
            launchArrangements.gap = tiling.gap
            displayLayouts.isEnabled = tiling.restoresLayoutOnDisplayChange
            desktopAssignments.isEnabled = tiling.restoresDesktopAssignments
            guard tiling.dragSnap != oldValue.dragSnap else { return }
            dragSnap.isEnabled = tiling.dragSnap
        }
    }
    private let dragSnap = DragSnap()
    /// Remembers the window layout per set of displays, and puts it back when one returns.
    private let displayLayouts = DisplayLayouts()
    /// Puts an app macOS has assigned to a Desktop back on it after the displays change.
    private let desktopAssignments = DesktopAssignments()

    /// Hold-a-modifier-and-drag to move or resize. Pushed by `AppDelegate`, like the bindings.
    var mouseDrag: MouseDragSettings = .init() {
        didSet {
            mouseWindowDrag.settings = mouseDrag
            targetHighlight.settings = mouseDrag
        }
    }
    private let mouseWindowDrag = MouseWindowDrag()
    /// Outlines the window the chord would grab, before anything is pressed.
    private let targetHighlight = ModifierTargetHighlight()

    /// Focus follows the pointer. Pushed by `AppDelegate` on its own channel, like `mouseDrag`.
    var focusFollowsMouse: FocusFollowsMouseSettings = .init() {
        didSet { focusFollows.settings = focusFollowsMouse }
    }
    private let focusFollows = FocusFollowsMouse()

    /// Wires the one thing the two mouse gestures have to agree about.
    ///
    /// They share a chord by design and are told apart only by whether a button goes down — and the
    /// press that tells them apart is swallowed by the drag's own tap, so the pointing gesture
    /// cannot see it. Both objects are owned here, so the introduction is made here, which is where
    /// every other cross-object hook in this class is set up.
    ///
    /// In `init` rather than `start()`: the mouse gestures install themselves from settings pushed
    /// by `AppDelegate`, which happens whether or not the keyboard tap ever comes up, and `start()`
    /// returns early when it does not.
    init() {
        mouseWindowDrag.onClaimChord = { [weak self] in
            Task { @MainActor in self?.targetHighlight.standDown(claimedBy: "a drag") }
        }
    }

    /// Brings up the two mouse gestures if an earlier attempt was refused for want of Accessibility.
    ///
    /// Called alongside `start()`, because both need the same grant and neither notices it arriving:
    /// the settings that install them are pushed once, at construction, which on a first run is
    /// before the user has answered the system prompt. `start()` is the keyboard tap's equivalent
    /// and is already wired to the trust handler; this is the rest of what that handler has to
    /// revive. Idempotent — on a launch that was trusted all along, both calls do nothing.
    func retryMouseGestures() {
        mouseWindowDrag.retryInstallIfNeeded()
        targetHighlight.retryInstallIfNeeded()
    }
    /// Per-app jump chords, same arrangement.
    var activations = DirectActivations() { didSet { publishTapState() } }
    /// The hide-all / show-all chords.
    var allWindows = AllWindowsShortcuts() { didSet { publishTapState() } }
    /// Extra triggers that open a narrowed window list.
    var scopedTriggers = ScopedTriggers() { didSet { publishTapState() } }

    /// User-configurable key bindings for the in-switcher window actions.
    var shortcuts: SwitcherShortcuts = .defaults {
        didSet {
            publishTapState()
            warnAboutShadowedActions()
        }
    }
    /// Whether those bindings are live at all. Off leaves every ⌥-key to type-to-filter.
    var actionsEnabled = false {
        didSet {
            publishTapState()
            warnAboutShadowedActions()
            // The pointer's one action. Mirrored onto the model rather than read from here, because
            // the view has no route back to the controller — and mirrored from the *same* switch the
            // keys answer to, so the button can never appear on a session where ⌥W would do nothing.
            model.showsCloseButton = actionsEnabled
        }
    }
    /// Confirm before quit / force-quit.
    var confirmsDestructiveActions = true

    /// Per-app overrides. Rebuilds the list, since `expandWindows` and `displayName` both change
    /// what the targets are.
    var appRules: [String: AppRule] = [:] {
        didSet {
            guard appRules != oldValue else { return }
            provider.appRules = appRules
            dragSnap.appRules = appRules
            mouseWindowDrag.appRules = appRules
            targetHighlight.appRules = appRules
            launchArrangements.appRules = appRules
            displayLayouts.appRules = appRules
            desktopAssignments.appRules = appRules
            provider.refresh()
        }
    }

    /// Per-window rules, compiled once by `TitleRulesStore` and pushed here on every change —
    /// unioned everywhere `appRules` is, rather than replacing it. Rebuilds the list for the same
    /// reason `appRules` does: `.hide` and `.expand` change what the targets are.
    var titleRules: [CompiledTitleRule] = [] {
        didSet {
            // Every store write lands here — once per keystroke while a pattern is typed, and
            // again when the config-file mirror echoes the write back — so an unchanged list is
            // turned away before it fans out to nine consumers and a rebuild.
            guard titleRules != oldValue else { return }
            provider.titleRules = titleRules
            preview.titleRules = titleRules
            quickPreview.titleRules = titleRules
            dragSnap.titleRules = titleRules
            mouseWindowDrag.titleRules = titleRules
            targetHighlight.titleRules = titleRules
            launchArrangements.titleRules = titleRules
            displayLayouts.titleRules = titleRules
            desktopAssignments.titleRules = titleRules
            // The provider reads nothing of a `.neverTile` rule, so editing one has nothing for a
            // rebuild to find.
            let listed = { (rule: CompiledTitleRule) in rule.action != .neverTile }
            if titleRules.filter(listed) != oldValue.filter(listed) { provider.refresh() }
        }
    }

    /// Snaps an app's first window as it opens, for the apps that ask for it.
    private let launchArrangements = LaunchArrangementWatcher()

    /// Kept as a property rather than folded into `SwitcherSettings`: `ExclusionStore` pushes this
    /// on its own change notification, independently of the behaviour block.
    var excludedBundleIDs: Set<String> {
        get { provider.excludedBundleIDs }
        set {
            guard newValue != provider.excludedBundleIDs else { return }
            provider.excludedBundleIDs = newValue
            provider.refresh()
        }
    }

    /// As above, from `FavoritesStore`.
    var favoriteBundleIDs: [String] {
        get { provider.favoriteBundleIDs }
        set {
            guard newValue != provider.favoriteBundleIDs else { return }
            provider.favoriteBundleIDs = newValue
            provider.refresh()
        }
    }

    // MARK: - Settings

    /// Applies a whole settings block, rebuilding the target list at most once and laying the panel
    /// out at most once however many values changed.
    ///
    /// This is the point of `SwitcherSettings`. As twenty-six separate setters, each guarding and
    /// acting on its own, a single pass through `AppDelegate.applyBehavior` could run seven full
    /// enumerations and five layouts — and `BehaviorStore` posts its change notification once per
    /// slider tick during a drag, so that arithmetic ran on the thread servicing the event tap.
    /// Seeing the settings together is what makes the coalescing possible.
    func apply(_ settings: SwitcherSettings) {
        // --- the list itself ---
        var needsRefresh = false
        func setProvider<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<TargetProvider, T>, _ value: T) {
            guard provider[keyPath: keyPath] != value else { return }
            provider[keyPath: keyPath] = value
            needsRefresh = true
        }
        setProvider(\.mode, settings.mode)
        setProvider(\.sortOrder, settings.sortOrder)
        setProvider(\.hideEmptyApps, settings.hideEmptyApps)
        setProvider(\.groupWindowsByApp, settings.groupWindowsByApp)
        setProvider(\.pinFavoritesFirst, settings.pinFavoritesFirst)
        setProvider(\.notificationBadges, settings.notificationBadges)

        // --- the panel's shape ---
        var needsLayout = false
        func setPanels<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<PanelGroup, T>, _ value: T) {
            guard panels[keyPath: keyPath] != value else { return }
            panels[keyPath: keyPath] = value
            needsLayout = true
        }
        func setModel<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<SwitcherModel, T>, _ value: T, relayout: Bool) {
            guard model[keyPath: keyPath] != value else { return }
            model[keyPath: keyPath] = value
            if relayout { needsLayout = true }
        }
        setPanels(\.appearanceMode, settings.panelAppearance)
        setPanels(\.positionMode, settings.panelPosition)
        setPanels(\.maxColumns, settings.maxColumns)
        setModel(\.layout, settings.layout, relayout: true)
        setModel(\.titleFontName, settings.titleFontName, relayout: true)
        setModel(\.titleFontSize, settings.titleFontSize, relayout: true)
        setModel(\.blurRadius, settings.panelBlur, relayout: true)

        // Values a live panel picks up on its next draw without being laid out again.
        setModel(\.highlightColor, settings.highlightColor, relayout: false)
        setModel(\.showNumbers, settings.showNumbers, relayout: false)
        setModel(\.showDisplayBadges, settings.showDisplayBadges, relayout: false)
        setModel(\.showSpaceBadges, settings.showSpaceBadges, relayout: false)
        setModel(\.tileCorner, settings.tileCorner, relayout: false)
        setModel(\.material, settings.panelMaterial, relayout: false)

        // Neither rebuilds nor relayouts: read at the start of the next session.
        panels.screens = settings.panelScreens
        panels.fade = settings.fade
        panels.windowPreviewEnabled = settings.windowPreview
        quickPreview.isEnabled = settings.quickPreview
        // Turning it off mid-session takes an open preview down with it, or the setting would
        // read as broken until the panel next closed.
        if !settings.quickPreview { quickPreview.dismiss() }
        // Turning it off clears whatever was captured, so a later session cannot show a photograph
        // of a window as it looked before the feature was switched off.
        thumbnails.isEnabled = settings.windowThumbnailTiles
        if !settings.windowThumbnailTiles { model.thumbnails = [:] }

        // --- session behaviour, held here ---
        showDelay = settings.showDelay
        windowSpaceScope = settings.windowSpaceScope
        launchFromSearch = settings.launchFromSearch
        learnsSearchShortcuts = settings.learnSearchShortcuts
        fallbackSettings = SwitcherFallbacks.Settings(
            offerURL: settings.offerURLFallback,
            offerSearch: settings.offerSearchFallback,
            offerShell: settings.offerShellFallback,
            searchTemplate: settings.fallbackSearchTemplate)
        stickyMode = settings.stickyMode
        sameAppHotkey = settings.sameAppHotkey
        // Last, and a plain assignment so its `didSet` re-syncs the system ⌘-Tab when it changed.
        hotkey = settings.hotkey

        // Remembered whole, so a scoped session's presets know what to put back — see
        // `beginSessionOverrides`.
        appliedSettings = settings

        if needsRefresh { provider.refresh() }
        if needsLayout, isVisible { panels.layout() }
    }

    /// The last block `apply` was handed: the global settings a scoped session's presets borrow
    /// the panel from, and the values `hide()` restores.
    private var appliedSettings = SwitcherSettings()

    /// Whether the live panel state currently differs from `appliedSettings` because a scoped
    /// trigger's presets were applied — the flag `hide()` keys the restore on.
    private var sessionOverridesActive = false

    /// Points the panel at a trigger's presets for the length of one session.
    ///
    /// Applied here, before the fetch, so the panel's first layout is already in the trigger's
    /// shape — `showWith` defers `panels.show()` to the next turn, so nothing has drawn yet. Only
    /// the panel-side values are touched: the list-side presets (sort order, grouping) ride the
    /// fetch call instead, because setting them on `TargetProvider` would put the *global* cache
    /// through a rebuild coming and going. `hide()` puts these back from `appliedSettings`.
    ///
    /// A settings change landing mid-session still writes the globals straight through `apply` —
    /// the stores win, the session's borrow ends a moment early, and `hide()`'s guarded restore
    /// then matches every value it checks.
    private func beginSessionOverrides(_ overrides: ScopedTrigger.Overrides) {
        var touched = false
        if let layout = overrides.layout, model.layout != layout {
            model.layout = layout
            touched = true
        }
        if let position = overrides.panelPosition, panels.positionMode != position {
            panels.positionMode = position
            touched = true
        }
        if let thumbnails = overrides.windowThumbnailTiles,
            self.thumbnails.isEnabled != thumbnails {
            self.thumbnails.isEnabled = thumbnails
            touched = true
        }
        sessionOverridesActive = touched
    }

    /// The restore half of `beginSessionOverrides`. Guarded per value: a preset equal to the
    /// global it replaced was never applied, and one `apply` already overwrote costs nothing to
    /// re-assign.
    private func endSessionOverrides() {
        guard sessionOverridesActive else { return }
        sessionOverridesActive = false
        if model.layout != appliedSettings.layout { model.layout = appliedSettings.layout }
        if panels.positionMode != appliedSettings.panelPosition {
            panels.positionMode = appliedSettings.panelPosition
        }
        if thumbnails.isEnabled != appliedSettings.windowThumbnailTiles {
            thumbnails.isEnabled = appliedSettings.windowThumbnailTiles
        }
    }

    /// A tap that opens the switcher waits this long before drawing; released sooner, it switches
    /// straight to the previous target with no panel flash. 0 keeps the panel instant.
    var showDelay: TimeInterval = 0

    /// Which Desktops the main list may draw window tiles from.
    ///
    /// Held here rather than pushed into `TargetProvider` with the rest of the list settings, and
    /// that is the whole point of it: the provider builds its cache when an app activates, and the
    /// Desktop in front changes without activating anything — switch to an empty Desktop and no
    /// refresh happens at all. A filter baked into the cache would answer for the Desktop you left.
    /// Applied in `open` instead, against a Space reading taken at that moment — and to every
    /// background refresh that session folds in, against the same reading. See `sessionDesktops`.
    var windowSpaceScope: WindowSpaceScope = .allDesktops

    /// The Desktop narrowing the open session was opened under, so the refreshes that land while it
    /// is up apply the same one.
    ///
    /// `open` used to be the only place the "This Desktop" scope was applied, and the session then
    /// folded in two refreshes that were not: the one `showWith` starts as the panel comes up, and
    /// the renumbering after a display change. Both replace the list wholesale with the provider's
    /// — every Desktop's windows — so about 0.15s into a held ⌘-Tab the other Desktops' windows
    /// arrived in a list the setting said would not have them.
    ///
    /// The Space set is the one read when the session opened, not a fresh one per refresh: which
    /// Desktop is in front is the user's context for the whole hold, and a list that re-narrowed
    /// itself mid-session to a Desktop switched to underneath it would be answering a question
    /// nobody asked. Cleared in `hide`, set afresh by every `open`.
    private var sessionDesktops = DesktopNarrowing.off

    /// Optional second trigger that opens the frontmost app's windows instead of the whole list.
    /// nil leaves the combination alone, which matters because the default (⌘-`) is one apps use
    /// themselves.
    var sameAppHotkey: Hotkey? {
        didSet {
            publishTapState()
            if sameAppHotkey != oldValue { warnAboutShadowedActions() }
        }
    }

    /// The combination that opens the switcher. Changing it re-syncs the system ⌘-Tab: the native
    /// switcher is suppressed only while *our* trigger is exactly ⌘-Tab.
    ///
    /// The shadow warning runs on a change only. `apply` assigns this on every `BehaviorStore`
    /// notification, which a slider drag posts once per tick, and a config carrying a collision
    /// wrote the same `.error` lines into the log for every one of them.
    var hotkey: Hotkey = .commandTab {
        didSet {
            publishTapState()
            guard hotkey != oldValue else { return }
            warnAboutShadowedActions()
            guard isRunning else { return }
            SystemSwitcher.setOwnsCommandTab(hotkey.isCommandTab)
            SystemSwitcher.setNativeEnabled(!hotkey.isCommandTab)
            // A trigger that is no longer ⌘-Tab must not keep answering it: the symbolic hot key has
            // just been re-enabled for the new trigger, so a Carbon registration left behind would
            // swallow ⌘-Tab into this app's panel for up to one poll.
            if !hotkey.isCommandTab {
                KeyboardOwnershipMonitor.endSecureInputHotkey(reason: "the trigger is no longer ⌘-Tab")
            }
        }
    }

    // MARK: - Tap state mirror

    /// The decision inputs, published where a tap on another thread could read them. See `TapState`.
    ///
    /// Not yet load-bearing: the tap still runs on the main run loop and `handle` still reads the
    /// live properties. What it does today is prove itself — every keystroke checks the mirror
    /// against the truth, so a mutation that forgets to publish is a log line now rather than an
    /// intermittent misroute later.
    private let tapMirror = TapStateMirror()

    private var activeObservers: [NSObjectProtocol] = []

    /// Starts mirroring whether Cmd-Tab is frontmost. Called from `start()`, alongside the tap.
    ///
    /// `NSApp.isActive` is the one main-thread-only AppKit read on the decision path, so it is the
    /// one input a tap on another thread could not simply take with it — it has to be observed
    /// instead.
    ///
    /// The notifications re-*publish* rather than cache a bool of their own, which is what makes
    /// this self-checking. `liveTapState` reads the AppKit truth; the mirror holds the truth as of
    /// the last publish; so a notification that fails to arrive shows up in `verify` as a stale
    /// `isAppActive`, named in the log, instead of as a tiling chord that silently stops working.
    /// Caching the value from the notification name would have made the two agree by construction
    /// and checked nothing.
    private func startActiveMirror() {
        guard activeObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let republish: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.publishTapState() }
        }
        activeObservers = [
            center.addObserver(
                forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main,
                using: republish),
            center.addObserver(
                forName: NSApplication.didResignActiveNotification, object: nil, queue: .main,
                using: republish),
        ]
        // The other ambient input, and the same arrangement: a recorder arming or disarming
        // republishes, and `liveTapState` reads `KeyRecorder.isArmed` itself.
        KeyRecorder.onChange = { [weak self] in self?.publishTapState() }
        // Seeded rather than assumed: the notifications report only *changes*, and Settings can
        // already be frontmost by the time trust is granted and this runs.
        publishTapState()
    }

    private func stopActiveMirror() {
        activeObservers.forEach(NotificationCenter.default.removeObserver)
        activeObservers = []
        KeyRecorder.onChange = nil
    }

    /// The decision inputs as they are right now, read from the live properties.
    ///
    /// The single place that knows how a `TapState` is assembled, so the published copy and the copy
    /// `verify` compares against can never be built two different ways.
    private var liveTapState: TapState {
        TapState(
            isVisible: isVisible,
            armed: armed,
            pendingSameApp: pendingSameApp,
            isSticky: isSticky,
            activeHeldRaw: activeHeld.rawValue,
            hotkey: hotkey,
            sameAppHotkey: sameAppHotkey,
            scopedTriggers: scopedTriggers,
            activations: activations,
            allWindows: allWindows,
            tiling: tiling,
            shortcuts: shortcuts,
            actionsEnabled: actionsEnabled,
            // The AppKit truth, deliberately — see `startActiveMirror` for why this one field is
            // read live rather than taken from a cache the notifications maintain.
            isAppActive: NSApp.isActive,
            isRecordingShortcut: KeyRecorder.isArmed,
            hasQuery: !model.query.isEmpty)
    }

    /// Publishes the current inputs to the mirror.
    ///
    /// Called from `didSet` on every property in the set rather than from the places that assign
    /// them, and that is deliberate: there are sixteen assignment sites for the five session flags
    /// alone, and a rule that lives on the property cannot be forgotten by a new call site the way a
    /// rule that lives at the call sites can. The one thing `didSet` cannot cover is state owned
    /// elsewhere — `model.query` — which publishes from `setQuery`.
    private func publishTapState() {
        tapMirror.publish(liveTapState)
    }

    /// Logs a trigger/action modifier collision.
    ///
    /// Settings refuses to *create* this combination, but a config written before that check existed,
    /// imported from another machine, or hand-edited in the defaults plist can still arrive here —
    /// and the symptom (actions dead, their keys typing into the filter) gives no hint of the cause.
    private func warnAboutShadowedActions() {
        guard actionsEnabled else { return }
        // Every opening chord. A scoped trigger sets `activeHeld` just as the main trigger does, so
        // it shadows actions identically — and being the family no recorder checked, it is the one
        // most likely to arrive in this state.
        for chord in SwitcherShortcuts.openingChords() {
            let shadowed = shortcuts.actionsShadowed(by: chord)
            guard !shadowed.isEmpty else { continue }
            Log.tap.error(
                """
                trigger \(chord.displayString, privacy: .public) claims a modifier \
                \(shadowed.count, privacy: .public) action(s) need as an extra; they cannot fire: \
                \(shadowed.map(\.title).joined(separator: ", "), privacy: .public)
                """)
        }
    }

    var isRunning: Bool { tap?.isRunning ?? false }

    // MARK: - Lifecycle

    /// Returns false if the event tap could not be created, which in practice always means
    /// Accessibility permission is missing.
    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        let tap = EventTap { [weak self] type, event in
            self?.handle(type: type, event: event) ?? false
        }
        guard tap.start() else {
            Log.tap.error("event tap failed to create (trusted=\(Permissions.isTrusted))")
            return false
        }
        self.tap = tap
        // Alongside the tap, since it feeds the same decision and is only needed once one is live.
        startActiveMirror()
        panels.onPick = { [weak self] index, flags in self?.clickedTile(index, flags: flags) }
        panels.onClose = { [weak self] index in self?.closeTile(index) }
        panels.onScroll = { [weak self] step in
            guard let self, self.isVisible else { return }
            // Scroll and hover are the advertised way to move the selection in a stay-open session,
            // so they have to count as activity. Without this the idle timer measured *keystrokes*,
            // not use, and dismissed a panel the user was actively browsing with the mouse.
            self.resetStickyIdle()
            self.advance(step)
        }
        panels.onHoverSelect = { [weak self] in
            guard let self, self.isVisible else { return }
            // Activity, for the reason the scroll above is — and the highlight has moved, so what
            // follows it (the Space preview, VoiceOver) runs here as it does after a key step. This
            // used to ride on `onPreviewHover`, which only fires while window previews are on.
            self.resetStickyIdle()
            self.scheduleLayout(selectionOnly: true)
        }
        panels.onPreviewHover = { [weak self] target in
            // Deduped upstream to target *changes*, so this is real navigation, not a mouse twitch.
            self?.resetStickyIdle()
            self?.preview.hover(target)
        }
        panels.isOverPreview = { [weak self] point in self?.preview.isShowing(point) ?? false }
        // A display came or went under an open session. The targets carry a display badge resolved
        // against `NSScreen.screens` as it was when they were built, and the provider watches
        // NSWorkspace rather than screen parameters, so this is the only thing that renumbers them.
        panels.onDisplaysChanged = { [weak self] in
            guard let self else { return }
            // A scoped session keeps the list its opener gave it — see `showWith`. Renumbering a
            // badge is not worth widening one app's windows into every window on the machine.
            guard !self.isScopedSession else { return self.provider.refresh() }
            // With a handler, not bare: `refresh()` alone only rewrites the provider's cache, and
            // `model.update(targets:)` is the one thing that reaches the open session's list. Bare,
            // this renumbered nothing at all, which is the entire job it was wired up to do.
            let token = self.sessionToken
            self.provider.refresh { [weak self] fresh in
                MainActor.assumeIsolated {
                    guard let self, self.isVisible, token == self.sessionToken else { return }
                    self.model.update(targets: self.narrowToSessionDesktops(fresh))
                    self.finishListMutation()
                }
            }
        }
        preview.onPick = { [weak self] thumb in
            guard let self, self.isVisible else { return }
            Log.tap.notice(
                "preview pick: window \(thumb.windowID, privacy: .public) of pid \(thumb.pid, privacy: .public)"
            )
            self.hide()
            // Recorded as every other commit path records its pick — see `focus(_:)`. This one
            // calls `focusWindow` directly, so it has to say so itself: a thumbnail of a window in
            // the app already in front fires no activation, and the pick went unrecorded.
            if thumb.windowID != 0 { self.provider.noteFocused(window: thumb.windowID) }
            // Off the click, for the same reason `commit()` defers: raising a window is an AX
            // round-trip against a process that may not answer promptly.
            DispatchQueue.main.async {
                // The title rides along for the Window-menu route, which matches on nothing else
                // and cannot always read one back from a window on another Desktop.
                SwitchTarget.focusWindow(
                    id: thumb.windowID, pid: thumb.pid, title: thumb.title)
            }
        }
        // The secure-input path's two hooks. Wired here rather than in `AppDelegate` because the
        // controller is what a press has to reach — and cleared in `stop()` so a hot key that outlived
        // it cannot call into a stopped switcher.
        KeyboardOwnershipMonitor.onHotkeyPress = { [weak self] backwards in
            self?.secureInputPress(backwards: backwards)
        }
        KeyboardOwnershipMonitor.onHotkeyExit = { [weak self] in self?.secureInputEnd() }
        // Only wrestle ⌘-Tab away from the system when that is actually our trigger; a custom
        // hotkey leaves the native switcher alone.
        SystemSwitcher.setOwnsCommandTab(hotkey.isCommandTab)
        let disabled = hotkey.isCommandTab ? SystemSwitcher.setNativeEnabled(false) : false
        // Screen Recording is reported here because it is the one permission that can be revoked
        // without the user doing anything: it is pinned to the code signature, so a re-signed build
        // loses it silently and the only symptom is that hover previews stop appearing.
        Log.general.notice(
            """
            started: tap=ok nativeDisabled=\(disabled) \
            symbolAvailable=\(SystemSwitcher.isAvailable) \
            screenRecording=\(Permissions.canCaptureScreen)
            """)
        provider.refresh { [weak self] targets in
            MainActor.assumeIsolated {
                Log.targets.notice("initial refresh: \(targets.count) targets")
                // `!isVisible` because `begin` is a hard reset — it clears the query and the
                // selection the caller is expected to set afterwards, which this warm-up does not.
                // Registered before `showWith`'s handler, it would run first in the same
                // `handlers.forEach` and destroy the very anchor `update(targets:)` exists to
                // preserve. Reachable when trust is granted while running: the tap goes live before
                // this is registered, so a ⌘-Tab inside the coalesce window opens a real session.
                guard let self, !self.isVisible else { return }
                // Here rather than beside the other `warm` calls in `AppDelegate`, because a warm-up
                // that lays out an empty list warms the wrong thing: the tiles are most of what the
                // first render costs. Seeding the model is what a session opening does anyway
                // (`showWith` calls `begin` every time), so this leaves it in the state the next one
                // would have put it in regardless.
                self.model.begin(targets)
                // `begin` clears the query, and the query is mirrored — see `setQuery`. After a
                // restart that follows a session ended mid-filter, skipping this left the mirror
                // saying there was a query, which `verify` reported as a missed publish.
                self.publishTapState()
                self.panels.prewarm()
            }
        }
        return true
    }

    func stop() {
        // Before anything else: a Carbon ⌘-Tab left registered by a stopping switcher would swallow
        // the key from the native one for the rest of the process's life.
        KeyboardOwnershipMonitor.onHotkeyPress = nil
        KeyboardOwnershipMonitor.onHotkeyExit = nil
        KeyboardOwnershipMonitor.endSecureInputHotkey(reason: "the switcher is stopping")
        cancel()
        tap?.stop()
        tap = nil
        // A key held across the restart would have its key-up withheld by the next tap otherwise.
        keyPairing = KeyPairing()
        stopActiveMirror()
        // Before the restore: if the key is currently handed back to the window server, it is
        // already enabled there and the restore has nothing left to do — but the hand-back state has
        // to be dropped, because ownership is ending.
        SystemSwitcher.setOwnsCommandTab(false)
        SystemSwitcher.restoreNativeIfNeeded()
    }

    // MARK: - Event handling

    /// See `TriggerModifiers` — the arithmetic lives there so it can be tested on its own.
    private func modifiersMatch(_ flags: CGEventFlags, _ held: CGEventFlags) -> Bool {
        TriggerModifiers.opens(flags, held: held)
    }

    private func stillHeld(_ flags: CGEventFlags, _ held: CGEventFlags) -> Bool {
        TriggerModifiers.stillHeld(flags, held: held)
    }

    private func handle(type: CGEventType, event: CGEvent) -> Bool {
        // The mirror earning its keep. Both sides are readable from this thread for as long as the
        // tap lives on the main run loop, so this is the window in which a missed publish can be
        // caught for free — see `TapStateMirror.verify`. It is also the line to delete when the tap
        // moves: at that point the mirror *is* the input and there is nothing left to compare to.
        //
        // Key-downs only. This is scaffolding on the hottest path in the app, where the rule is that
        // nothing but trivial state changes hands, and building a `TapState` walks a few small
        // collections to compare them. Key-down is where every routing decision is actually taken —
        // `flagsChanged` returns below and a key-up is paired rather than decided — so restricting
        // it costs no coverage: any publish a modifier event failed to make is caught by the next
        // key-down, which is the first event that could act on it.
        if type == .keyDown { tapMirror.verify(against: liveTapState) }

        // Mask event.flags to device-independent bits only — on macOS 26, event.flags can include
        // device-dependent bits that don't match the device-independent masks we check against.
        // Polling CGEventSource.flagsState avoids those bits but races: the modifier state can
        // change between event creation and handler execution, causing stale reads.
        let flags = event.flags.intersection([
            .maskAlphaShift, .maskShift, .maskControl, .maskAlternate, .maskCommand,
            .maskHelp, .maskSecondaryFn, .maskNumericPad, .maskNonCoalesced,
        ])

        // Modifier events are never swallowed — other apps need to track modifier state, and this
        // is also the escape hatch that guarantees the panel can always be dismissed.
        if type == .flagsChanged {
            // Per-key lines are always `.debug`, never `Log.traceLevel`: verbose mode promotes that
            // to `.default`, which is persisted, and these three record what was typed and which
            // chords were pressed. Visible in `log stream --level debug`, gone afterwards.
            Log.tap.log(level: .debug, "flagsChanged: flags=\(flags.rawValue, privacy: .public) held=\(self.activeHeld.rawValue, privacy: .public) stillHeld=\(self.stillHeld(flags, self.activeHeld), privacy: .public)")
            // Recorded on **every** modifier change, session or not, and against the *trigger's* own
            // modifiers rather than the session's: a Carbon hot key event carries no modifier flags at
            // all (measured — `GetEventParameter(kEventParamKeyModifiers)` answers
            // `eventParameterNotFoundErr`, -9870), so this is the only evidence of whether ⌘ is still
            // down while secure input has the tap deaf. It also arrives before the press it belongs
            // to, which is why the press can rely on it. See `secureInputPress`.
            let triggerHeld = stillHeld(flags, hotkey.heldModifiers)
            let now = ProcessInfo.processInfo.systemUptime
            let sincePress = secureIdle.lastPress.map { now - $0 }
            switch secureIdle.modifierObserved(held: triggerHeld, at: now) {
            case .ignored:
                break
            case .countdownCancelled:
                // The press landed before we had heard about ⌘ going down (or a modifier event was
                // delivered late). A countdown must not survive knowing the trigger is held.
                secureIdleWork?.cancel()
                secureIdleWork = nil
                let into = sincePress.map { String(format: "%.3f", $0) } ?? "?"
                Log.tap.notice(
                    """
                    secure input: countdown cancelled — ⌘ is still held (\(into, privacy: .public)s into \
                    the \(self.secureIdle.delay, privacy: .public)s countdown); the panel stays up and commits \
                    when it is released
                    """)
            case .commitNow:
                // The release is the end of the gesture; the ordinary path a few lines below does the
                // committing, and this only takes the countdown out of the way first.
                secureIdleWork?.cancel()
                secureIdleWork = nil
            }
            // A sticky session is defined by *not* ending here — releasing the modifier is how the
            // user gets their hands back, not how they commit.
            if !staysOpenOnRelease, (isVisible || armed || pendingSameApp), !stillHeld(flags, activeHeld) {
                // Secure input does not starve the tap of *modifier* events, which is not what the
                // probe that established the rest of this concluded (it measured `NSEvent` monitors,
                // not the tap) and is worth a line: it means a ⌘-Tab gesture in a password field
                // ends the ordinary way after all, with `secureIdle` only as the backstop. Logged
                // per gesture. Deliberately not conditioned on `isVisible`: a release inside the
                // show-delay quick-switches without ever drawing the panel, and that is the common
                // case for a quick tap.
                if isSecureInputSession {
                    Log.tap.notice(
                        """
                        secure input: ⌘-Tab released — the tap receives no keys here but does receive \
                        modifier changes, so the selection is committed by the release, exactly as it \
                        is outside secure input
                        """)
                }
                releaseTrigger()
            }
            return false
        }

        let code = Int(event.getIntegerValueField(.keyboardEventKeycode))

        // A key-up is not decided at all: it goes wherever its own key-down went. Deciding it from
        // the session's state *now* is what sent a trigger's key-up to the app in front after the
        // session had ended, and withheld the key-up of a key held since before the panel opened —
        // see `KeyPairing`. What survives is the one thing a key-up can still *do*: end a session
        // whose modifier release never arrived as a `flagsChanged` (see
        // `SessionRelease.shouldCommit`).
        if type == .keyUp {
            if isVisible, release.shouldCommit(flags: flags) { commit() }
            return keyPairing.keyUp(code)
        }

        let isAutorepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let swallow = handleKeyDown(code, flags, event, isAutorepeat: isAutorepeat)
        keyPairing.keyDown(code, isAutorepeat: isAutorepeat, swallowed: swallow)
        return swallow
    }

    /// Everything a key-down can do, and whether it is withheld from the app in front.
    private func handleKeyDown(
        _ code: Int, _ flags: CGEventFlags, _ event: CGEvent, isAutorepeat: Bool
    ) -> Bool {
        // A key going down while a mouse chord is held is proof that chord is being used as a
        // *keyboard* gesture, so the hold-and-point gesture stands down exactly as it does when a
        // drag claims it — see `ModifierTargetHighlight.standDown(claimedBy:)`.
        //
        // Both mouse chords double as tiling modifiers: ⌃⌘ is the shipped resize chord *and* the
        // shipped chord for all four halves. Holding it arms the pointing gesture at the same
        // moment the arrow fires the tile, and the chord coming up then completes that gesture from
        // a cursor which has never left its dot — an offset `PointDirection.zone` reads as "nowhere
        // to point" and answers with `.maximize`. So the window is tiled to a half and instantly
        // replaced by a full-screen one, which reads as the shortcut being broken rather than as
        // two gestures on one chord.
        //
        // **Every key-down, not only the ones this app claims**, and that widening is the whole
        // point of the line being here rather than beside the routing decision it used to sit
        // under. `decision.swallows` answers "is this keystroke ours", which is a narrower question
        // than "is the chord in use", and the gap between them is where the bug lived:
        //
        // * macOS binds ⌃⌘ combinations of its own — ⌃⌘Space is Emoji & Symbols, ⌃⌘F is Enter Full
        //   Screen, ⌃⌘Q is Lock Screen — and this app claims none of them. Pressing one with the
        //   chord held left the gesture armed, so releasing the chord maximized whatever the cursor
        //   happened to be resting on. Nothing on screen explained it.
        // * A tiling chord pressed while our own settings window is frontmost routes to
        //   `.tilingInert`, which deliberately swallows nothing so the shortcut recorder can see
        //   the keystroke — so recording a ⌃⌘ combination maximized the Settings window the moment
        //   the chord came up, which is the single easiest way to meet this.
        //
        // Placed above the three branches below rather than inside any of them, because it holds
        // for all of them: a keystroke taken by an open panel is no more a pointing gesture than
        // one claimed by a tiling chord. Key-downs only — a key-up is the tail of a press this has
        // already answered for, and never reaches this function — and `standDown` returns at its
        // first guard when no gesture is armed, which is every keystroke on a machine where the
        // chord is not held.
        targetHighlight.standDown(claimedBy: "a keystroke")

        // While the panel is up it owns the keyboard, like the system switcher.
        if isVisible {
            Log.tap.log(level: .debug, "visible: code=\(code, privacy: .public) flags=\(flags.rawValue, privacy: .public) held=\(self.activeHeld.rawValue, privacy: .public) commit=\(self.release.shouldCommit(flags: flags), privacy: .public)")
            if release.shouldCommit(flags: flags) {
                commit()
                return false
            }
            resetStickyIdle()
            return handleVisibleKey(code, flags, event, isAutorepeat: isAutorepeat)
        }

        // Armed: a trigger press is waiting out the show-delay. A second press shows immediately.
        if armed {
            // The same sticky guard `flagsChanged` carries: a stay-open session does not end on
            // release. Without it, a key landing inside the show delay after ⌘ was let go — a
            // release `flagsChanged` had rightly ignored — quick-switched to the previous app
            // instead of showing the panel.
            if !staysOpenOnRelease, !stillHeld(flags, activeHeld) { releaseTrigger(); return true }
            // Only a repeat of the trigger key shows early — any other key while armed is not the
            // "second press" the comment above means, and must not be silently dropped.
            guard code == hotkey.keyCode else { return false }
            showFromArm()
            // `advance` rather than a bare `layout()`: this runs on the tap callback, where a full
            // NSHostingView rebuild is the one thing that must not happen inline.
            advance(flags.contains(.maskShift) ? -1 : 1)
            return true
        }

        // Idle. Which binding claims the keystroke — and whether it is swallowed — is decided by
        // `TapRouting.idle`, which is pure and tested. The precedence it encodes is the one
        // documented in `ShortcutAudit.Kind` and it is load-bearing; it used to live here as the
        // order of a run of `if` statements reachable only through a live event tap, which meant it
        // could only be checked by pressing keys and watching.
        //
        // What stays here is everything that is *not* a decision: performing the effect, and
        // logging.
        let isAppActive = NSApp.isActive
        let decision = TapRouting.idle(
            TapRouting.Event(
                keyCode: code, flags: flags, isAutorepeat: isAutorepeat,
                pressWasWithheld: keyPairing.isWithheld(code)),
            bindings: routingBindings,
            isAppActive: isAppActive,
            isRecording: KeyRecorder.isArmed)

        switch decision {
        case .pass:
            // Nothing claimed it. Logged only when a real modifier was held, which keeps this off
            // the per-keystroke path while still catching "I pressed the chord and nothing
            // happened". Skipped while we are frontmost: there the chord is inert by design, which
            // `.tilingInert` already reports, and "no binding" would be the wrong explanation.
            if !isAppActive, tiling.isEnabled,
                !flags.intersection([.maskControl, .maskAlternate, .maskCommand]).isEmpty {
                Log.tap.log(
                    level: .debug,
                    """
                    tiling: no binding for key \(code, privacy: .public) \
                    flags \(flags.rawValue, privacy: .public)
                    """)
            }
        case .consume:
            break
        case .open(let backwards):
            return open(backwards: backwards)
        case .openSameApp(let backwards):
            return openSameApp(backwards: backwards)
        case .openScoped(let trigger, let backwards):
            return openScoped(trigger, code: code, backwards: backwards)
        case .activate(let bundleID):
            GlobalActions.activate(bundleID: bundleID)
        case .allWindows(let action):
            GlobalActions.perform(action)
        case .tile(let arrangement):
            Log.tap.notice("tiling: \(arrangement.rawValue, privacy: .public) matched")
            applyTiling(arrangement)
        case .tilingInert:
            // The commonest "my shortcut does nothing": the settings window has focus, so every
            // global chord is deliberately inert. Logged once per press, and only for a chord that
            // would otherwise have fired, so this is not a line per keystroke.
            Log.tap.notice("tiling: inert — Cmd-Tab is frontmost (settings window focused)")
        }
        return decision.swallows
    }

    /// The controller's live binding tables, as the lookups `TapRouting` matches against.
    ///
    /// Built once, on the first key-down, and still live: each closure reads its stored property
    /// through `self` when it is called, so a binding the settings window changes is seen by the
    /// next key. The closures capture `self` unowned — this runs on the tap callback,
    /// synchronously, and the controller outlives the tap it owns.
    private lazy var routingBindings: TapRouting.Bindings = {
        TapRouting.Bindings(
            // `isUsableGlobally` on both built-ins, as every other global binding already checks.
            // A config carrying a key code and no modifier made a bare key an opener: every plain
            // Tab on the machine opened a session with no modifier to release — so no commit on
            // release and no watchdog — and Tab could no longer be typed anywhere.
            openerMatches: { [unowned self] code, flags in
                self.hotkey.isUsableGlobally && code == self.hotkey.keyCode
                    && self.modifiersMatch(flags, self.hotkey.heldModifiers)
            },
            sameAppMatches: { [unowned self] code, flags in
                guard let sameApp = self.sameAppHotkey, sameApp.isUsableGlobally else {
                    return false
                }
                return code == sameApp.keyCode
                    && self.modifiersMatch(flags, sameApp.heldModifiers)
            },
            scopedMatch: { [unowned self] code, flags in
                self.scopedTriggers.trigger(code: code, flags: flags)
            },
            activationMatch: { [unowned self] code, flags in
                self.activations.bundleID(code: code, flags: flags)
            },
            allWindowsMatch: { [unowned self] code, flags in
                self.allWindows.action(code: code, flags: flags)
            },
            tilingMatch: { [unowned self] code, flags in
                self.tiling.arrangement(code: code, flags: flags)
            })
    }()

    /// Snaps the focused window. Both reads here are main-thread reads and this runs on the tap's
    /// own callback (which is on the main run loop), so they happen inline; every Accessibility
    /// call — the part that can block — happens on `WindowTiler`'s queue.
    private func applyTiling(_ arrangement: WindowArrangement) {
        let cycleWidths = tiling.cycleWidths
        let gap = tiling.gap
        let follows = tiling.followsDesktopMove
        let warpsPointer = tiling.pointerFollowsDisplayMove
        // Posted, not inline. `frontmostApplication` and the screen walk are both NSWorkspace/AppKit
        // reads, which the class invariant keeps off the tap callback — and there is nothing to
        // report back, since the key is already swallowed by the time this runs.
        let rules = appRules
        let titleRules = self.titleRules
        // `[self]` stated: this one-shot block holds `self` for its own life anyway, and the inner
        // `[weak self]` on the mover's completion reads as a lie next to an implicit strong capture
        // — which is the warning the compiler raised about it.
        DispatchQueue.main.async { [self] in
            // Our own windows are tiled like anyone else's. The switcher panel does not activate
            // this app, so being frontmost means an ordinary window — Settings, or the permissions
            // window — is in front, and a chord that works on every other window has no business
            // refusing that one.
            guard let front = NSWorkspace.shared.frontmostApplication,
                let pid = Optional(front.processIdentifier)
            else {
                Log.tap.notice("tiling: no frontmost app to act on")
                return
            }
            // Focus first, and *before* the `neverTile` guard below: that rule is about this app
            // resizing someone's windows, and moving the keyboard to a window resizes nothing. An
            // app excluded from tiling is still an app you need to be able to reach.
            if let direction = arrangement.focusStep {
                WindowNavigator.focus(direction, from: pid)
                return
            }
            // Tile all and cascade all also go ahead of the guard below, and for the same reason in
            // the other direction: the front app being excluded from tiling says that app's windows
            // stay put, not that every other window on the display may not be arranged. The rule is
            // applied per window instead — see `arrangeAllWindows`.
            if arrangement.arrangesAll {
                arrangeAllWindows(arrangement, frontPID: pid, gap: gap)
                return
            }
            // An app the user has told us never to tile. Checked here rather than in `WindowTiler`
            // so the tiler stays a pure geometry writer with no opinion about settings.
            if let id = front.bundleIdentifier, rules[id]?.neverTile == true {
                Log.tap.notice("tiling: \(id, privacy: .public) is set to never tile")
                return
            }
            // A swap needs the window *next to* this one, which no frame computed from one screen
            // can express — so it never reaches the tiler either. It re-checks `neverTile` for both
            // ends; see `WindowNavigator.swap`.
            if let direction = arrangement.swapStep {
                WindowNavigator.swap(direction, from: pid, rules: rules, titleRules: titleRules)
                return
            }
            // A Desktop move is not geometry, so it does not go to the tiler. `WindowTiler.apply`
            // computes a frame and writes it over Accessibility; there is no frame that expresses
            // "one Desktop along", and the move takes seconds and drives the pointer. See
            // `DesktopMover`. Both spellings of the move — the relative step and the named
            // `desktopN` — share the branch, so the refresh below covers them alike.
            if arrangement.isDesktopMove {
                let destination: DesktopMover.Destination
                if let index = arrangement.desktopIndex {
                    Log.tap.notice(
                        "desktop move: pid \(pid, privacy: .public), desktop \(index + 1, privacy: .public)")
                    destination = .index(index)
                } else {
                    let step = arrangement.desktopStep ?? 0
                    Log.tap.notice(
                        "desktop move: pid \(pid, privacy: .public), step \(step, privacy: .public)")
                    destination = .step(step)
                }
                DesktopMover.move(
                    pid: pid, to: destination, follow: follows, titleRules: titleRules
                ) { [weak self] in
                    // The gesture activates Mission Control, so the activation notifications it
                    // fires rebuild the list while the window is between Desktops — and nothing
                    // rebuilds it again once the window has landed. Under a Desktop order that
                    // leaves the moved app sorted by wherever it was mid-flight.
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self?.provider.refresh() }
                    }
                }
                return
            }
            Log.tap.notice(
                "tiling: applying to pid \(pid, privacy: .public), gap \(Int(gap), privacy: .public)")
            WindowTiler.apply(
                arrangement, pid: pid, areas: WindowTiler.visibleAreas(),
                cycleWidths: cycleWidths, gap: gap, warpsPointer: warpsPointer, titleRules: titleRules)
        }
    }

    /// Tiles or cascades every window on the display the frontmost window is on.
    ///
    /// The display is the one the front app's first window (in z-order) is mostly on, else the one
    /// under the pointer, else the first — the same "which display is this window on" rule every
    /// other tiling path uses. The windows are the ordinary on-screen ones whose own home display
    /// is that one, so minimized windows and those on another Desktop are absent from the list to
    /// begin with, and a window on the next monitor is not dragged across.
    ///
    /// An app with `neverTile` is skipped here, per window, and the title rules on the tiler's queue
    /// (they need a resolved window to read a title from). Those windows stay where they are and
    /// the rest arrange around them, which also means a protected front app does not block the
    /// action: only its own windows sit it out.
    ///
    /// Only the cheap reads happen on this thread — the window-server list, the screens and one
    /// bundle lookup per window. Everything Accessibility is `WindowTiler.arrange`'s, on its queue.
    private func arrangeAllWindows(_ arrangement: WindowArrangement, frontPID: pid_t, gap: CGFloat) {
        let areas = WindowTiler.visibleAreas()
        let windows = WindowNavigator.onScreen()
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let pointerCell = CGRect(origin: pointer, size: CGSize(width: 1, height: 1))
        guard
            let home = windows.first(where: { $0.pid == frontPID })
                .flatMap({ WindowTiler.homeDisplay(of: $0.frame, in: areas) })
                ?? WindowTiler.homeDisplay(of: pointerCell, in: areas)
                ?? areas.indices.first
        else { return }
        let area = areas[home]
        let candidates = windows.compactMap { window -> WindowTiler.Candidate? in
            guard WindowTiler.homeDisplay(of: window.frame, in: areas) == home else { return nil }
            let id = NSRunningApplication(processIdentifier: window.pid)?.bundleIdentifier
            if let id, appRules[id]?.neverTile == true { return nil }
            return WindowTiler.Candidate(
                id: window.id, pid: window.pid, bounds: window.frame, bundleID: id)
        }
        Log.tap.notice(
            """
            \(arrangement.rawValue, privacy: .public): \(candidates.count, privacy: .public) \
            candidate(s) on display \(home, privacy: .public)
            """)
        if arrangement == .tileAll {
            WindowTiler.arrange(
                candidates, areas: areas, area: area, gap: gap, titleRules: titleRules
            ) { ArrangeAll.grid(count: $0.count, in: area, gap: gap) }
        } else {
            WindowTiler.arrange(
                candidates, areas: areas, area: area, gap: 0, titleRules: titleRules
            ) { frames in ArrangeAll.cascade(sizes: frames.map(\.size), in: area) }
        }
    }

    /// Runs a `cmdtab://` request.
    ///
    /// Routed through exactly the same functions the chords use, so a URL and a keypress cannot
    /// drift apart in what they do — which is the whole reason this is three lines rather than a
    /// second implementation of each action.
    ///
    /// The two master switches are treated differently on purpose. **Tiling's** switch is not
    /// consulted: it exists to stop this app *claiming global chords* from other applications, and a
    /// URL claims nothing from anybody — refusing to tile because a checkbox about hotkeys is off
    /// would be a setting doing something it never described. The **Desktop moves'** switch is
    /// consulted, because that one is not about chords at all: it guards a gesture that seizes the
    /// pointer and flashes Mission Control for the better part of a second, and consent to that is
    /// not something a URL should be able to route around.
    func perform(_ command: URLCommand) {
        switch command {
        case .arrangement(let arrangement):
            if arrangement.isDesktopMove, !tiling.desktopMoves {
                Log.general.notice("url: desktop moves are switched off; ignoring")
                return
            }
            applyTiling(arrangement)
        case .activate(let bundleID):
            GlobalActions.activate(bundleID: bundleID)
        case .allWindows(let action):
            GlobalActions.perform(action)
        }
    }

    /// Moves the highlight.
    private func advance(_ delta: Int) {
        model.step(delta)
        // Off the tap callback — see `scheduleLayout`. Selection only: a step changes no size.
        scheduleLayout(selectionOnly: true)
    }

    /// Moves the highlight one row up or down.
    ///
    /// The stride comes from the panel, which is the only thing that knows where the list wrapped —
    /// it is a function of the display the panel drew on and the metrics it drew with, neither of
    /// which the controller may go reading from here. See `PanelGroup.rowStride`.
    private func advanceRow(_ delta: Int) {
        model.stepRow(delta, stride: panels.rowStride)
        // Off the tap callback, exactly as `advance` is.
        scheduleLayout(selectionOnly: true)
    }

    private func handleVisibleKey(
        _ code: Int, _ flags: CGEventFlags, _ event: CGEvent, isAutorepeat: Bool
    ) -> Bool {
        // The trigger key. While the chord is held it advances the selection, the classic cycle; once
        // the chord is up — a stay-open session — it switches to whatever is highlighted, because
        // there is no longer a release to do that job. Deliberately *before* `endSteering`, so a Tab
        // out of a steered window strip still commits the window the strip has selected.
        // Or the chord that opened a narrowed session — see `activeKeyCode`.
        if code == hotkey.keyCode || code == activeKeyCode {
            // Only the real Tab key may become the go key, and only on a fresh press.
            //
            // A trigger bound to a printable key is legal (`HotkeyRecorder` takes any key with
            // ⌘/⌥/⌃, so ⌘-E is bindable), and promoting *that* key to "switch now" made it both
            // uncommittable and untypable once the chord was up: pressing `e` to filter for "Excel"
            // switched apps instead, with no way back. It cycles the highlight there, as it did
            // before Tab-commit existed.
            //
            // An auto-repeat is the user still leaning on the key from the cycle they started, not a
            // fresh press meaning "go". Letting ⌘ up a moment before Tab is the ordinary way this
            // gesture ends, and without this the next repeat commits and closes the panel — exactly
            // the stay-open failure this predicate was written to fix.
            if code == Key.tab, !isAutorepeat, release.tabCommits(flags: flags) {
                commit(.keyPress)
                return true
            }
            advance(flags.contains(.maskShift) ? -1 : 1)
            return true
        }

        // The modifiers held on top of the trigger. ⌥/⌃ mean the key is not meant as text, so it
        // never reaches type-to-filter. The trigger's own modifiers are subtracted so a trigger that
        // itself uses ⌥/⌃ (e.g. ⌘⌥-Tab) doesn't make every key look modified and swallow the query.
        let extra = flags.intersection([.maskAlternate, .maskShift, .maskControl])
            .subtracting(activeHeld)
        // Configurable window actions, ahead of the navigation switch below so a bound ⌥←/→ reaches
        // its binding rather than being eaten as a plain arrow. An arrow carrying no extra modifier
        // never gets this far, since `extra` is empty for it.
        if actionsEnabled, !extra.isEmpty {
            if let action = shortcuts.action(code: code, extra: extra) {
                Log.tap.notice(
                    "action \(action.rawValue, privacy: .public) (key \(code, privacy: .public))")
                perform(action)
                return true
            }
            // Only when ⌥/⌃ is involved. Shift alone means a typed capital going to type-to-filter,
            // which is once per keystroke — far too hot for the tap callback, where the file's own
            // header insists the work stays trivial.
            if !extra.intersection([.maskAlternate, .maskControl]).isEmpty {
                Log.tap.notice(
                    "no action for key \(code, privacy: .public) extra \(extra.rawValue, privacy: .public)")
            }
        }
        // Navigation and editing keys.
        switch code {
        case Key.escape:
            // The preview first, the session second — the same layering Quick Look gives Finder,
            // and the panel is still one further Escape away.
            if quickPreview.isOnScreen {
                quickPreview.dismiss()
                return true
            }
            cancel()
            return true
        case Key.rightArrow: advance(1); return true
        case Key.leftArrow: advance(-1); return true
        // A row rather than a tile. Both keys were swallowed and did nothing until now, which in a
        // grid is the one arrow direction there is no other way to travel in: reaching the tile
        // below meant pressing → as many times as the grid is wide.
        case Key.downArrow: advanceRow(1); return true
        case Key.upArrow: advanceRow(-1); return true
        case Key.enter: commit(.keyPress); return true
        case Key.delete:
            if !model.query.isEmpty { setQuery(String(model.query.dropLast())) }
            return true
        default: break
        }
        // A digit jumps straight to that tile — but only with no query, so a query can still contain
        // digits (typing into a filtered list rather than jumping).
        if model.query.isEmpty, let number = Key.digits[code] {
            jump(to: number)
            return true
        }
        // Space toggles the full-size preview of the highlighted tile — but only with no query,
        // the same rule the digits follow just above: once a query has started, Space is its word
        // separator. An auto-repeat is one press held, not a flurry of toggles — and not a run of
        // spaces typed into the query either, which is where it fell to: the query became "   ",
        // the empty-query rules stopped applying, and digits and Space stopped working as keys.
        if code == Key.space, quickPreview.isEnabled, model.query.isEmpty {
            if !isAutorepeat { quickPreview.toggle(for: model.selected) }
            return true
        }
        // Anything else that resolves to a visible character extends the filter query. ⌥/⌃ are action
        // modifiers, so a key held with either never types.
        if extra.intersection([.maskAlternate, .maskControl]).isEmpty,
            let character = Self.typedCharacter(
                from: event, allowsPunctuation: fallbackSettings.anyEnabled) {
            setQuery(model.query + character)
            return true
        }
        // Command is held, so passing keys through would fire shortcuts in the app behind us.
        return true
    }

    /// Applies a new filter query and relays out — the list, and often its column count, change.
    ///
    /// The suggestions are built first and handed over with the query, so the list is scored once
    /// per keystroke — see `SwitcherModel.setQuery(_:suggestions:)`. The learned binding rides
    /// along the same way: one store lookup per keystroke (a scan of a few dozen entries, safe on
    /// the tap callback), handed in rather than read by the model so the ranking stays testable.
    private func setQuery(_ query: String) {
        let learned = learnsSearchShortcuts ? SearchShortcutsStore.shared.bundleID(for: query) : nil
        model.setQuery(query, suggestions: launchSuggestions(for: query), learned: learned)
        // The one decision input `didSet` cannot reach, since the query lives on the model. Only
        // whether there *is* one is mirrored — see `TapState.hasQuery`.
        publishTapState()
        scheduleLayout()
    }

    /// Whether a query that matches nothing running may offer installed apps to launch.
    var launchFromSearch = true

    /// Whether committing a typed query remembers which app it chose — see `SearchShortcutsStore`.
    var learnsSearchShortcuts = true

    /// The fallback tier: whether, and how, a query that matches nothing running *and* nothing
    /// installed may offer to open it as a URL, search for it, or run it as a shell command. Each
    /// case is checked here rather than baked into `FallbackAction` because building the action is
    /// the one place that already knows the query, and settings on a `SwitchTarget` would mean
    /// carrying them past the point where they are decided.
    var fallbackSettings = SwitcherFallbacks.Settings(
        offerURL: false, offerSearch: false, offerShell: false,
        searchTemplate: SwitcherFallbacks.defaultSearchTemplate)
    {
        didSet {
            // Here, from the settings push, rather than inline on the first keystroke that needs
            // it — see `browserIcon`. Lazy, so this resolves once however often settings post.
            if fallbackSettings.offerURL || fallbackSettings.offerSearch { _ = browserIcon }
        }
    }

    /// Offers installed apps alongside whatever the query found running.
    ///
    /// This used to fire *only* on an empty result, on the argument that padding a list which
    /// already has what you asked for is noise. The argument was right about the noise and wrong
    /// about the cliff it produced: typing `ter` with something running that matched showed one
    /// list, and one more character — the moment the last running match dropped out — replaced it
    /// wholesale with a different one. The set of tiles changed discontinuously in the middle of a
    /// word, which is the opposite of what a filter should feel like.
    ///
    /// Two things keep the noise bounded, and both matter more than the gate did. `InstalledApps`
    /// caps its answer at five, so the tail is short whatever is installed; and
    /// `SwitcherModel.bestMatch` never selects a launchable tile while anything running matches, so
    /// the highlight — which is what a press of the trigger actually acts on — behaves exactly as it
    /// did before. The suggestions are offered, not imposed.
    ///
    /// Runs against `InstalledApps`' in-memory catalogue — a filter over a few hundred strings, no
    /// disk — so it is safe on the keystroke path. The icon lookup is the one piece of I/O, and it
    /// is memoised in `launchIcons` for exactly that reason: this is reached from `setQuery`, which
    /// is reached from the tap callback, so an uncached `icon(forFile:)` per suggestion per
    /// keystroke is disk-backed LaunchServices work inline on the key path — the one thing the
    /// class comment's invariant says must never go there.
    ///
    /// Returns the tiles rather than installing them, so `setQuery` can hand them to the model with
    /// the query in one pass.
    private func launchSuggestions(for query: String) -> [SwitchTarget] {
        let anyFallback = fallbackSettings.anyEnabled
        guard (launchFromSearch || anyFallback), !query.isEmpty else { return [] }
        // Only the apps that actually have a tile, not every app that happens to be running.
        //
        // Excluding all running apps left a hole with "hide apps with no open windows" turned on: an
        // app that is running but owns no window — a Finder whose last window was closed is the one
        // people hit — was filtered out of the switcher for having no window *and* refused a launch
        // suggestion for being running, so there was no way to reach it at all. A running app that
        // does have a tile is still excluded, which is all this was ever for: a suggestion must
        // never duplicate a tile the user is already looking at.
        //
        // Picking such a suggestion is correct rather than a fudge: `openApplication` on an already
        // running app is a reopen event, which is what makes it produce a window.
        //
        // Read off the tiles rather than by walking `NSWorkspace.runningApplications`: that walk
        // reads two properties per process, and `NSRunningApplication` drops its caches every
        // run-loop turn, so it cost 3–9 ms per keystroke with ~85 processes — on the tap callback.
        // Every tile already carries its app's `bundleID`. Launch tiles are skipped, both because
        // they are not running (a favourite that isn't is covered by `alreadyTiled` below) and
        // because the model still holds the previous keystroke's suggestions, which must not
        // exclude themselves.
        var excluded = provider.excludedBundleIDs
        for target in model.targets where !target.isLaunchable {
            if let id = target.bundleID { excluded.insert(id) }
        }
        // A favourite that isn't running already carries a `launch:<bundleID>` tile, and a
        // suggestion for the same app builds the identical id — `ForEach(id:)` then has duplicate
        // ids, so the app shows twice and both ⌘-number and hit-testing count both. The loop above
        // can never catch these: a launchable favourite is not running, by construction. Matched on
        // the id rather than the name because the two names come from different sources
        // (`FileManager.displayName` for the tile, `CFBundleDisplayName` for the catalogue), which
        // is precisely what lets a query hit one and miss the other.
        // Against the provider's tiles, not `model.targets` — see `providerTargetIDs`.
        let alreadyTiled = model.providerTargetIDs
        let suggestions: [SwitchTarget] =
            launchFromSearch
            ? InstalledApps.matches(query, excluding: excluded)
                .filter { !alreadyTiled.contains("launch:\($0.bundleID)") }
                .map { entry -> SwitchTarget in
                    let icon = launchIcons[entry.bundleID]
                    if icon == nil { fetchLaunchIcon(entry.bundleID, path: entry.url.path) }
                    return SwitchTarget(
                        id: "launch:\(entry.bundleID)", kind: .launch(entry.url), title: entry.name,
                        appName: entry.name, icon: icon, isMinimized: false, isHidden: false,
                        bundleID: entry.bundleID)
                } : []
        // The fallback tier, one rung below: only reached when this tier came up empty *and*
        // nothing already running answers the query either. Asked in that order, so the running
        // check — the one that walks the list — is skipped whenever an installed app answered. It
        // is asked of the provider's tiles alone, never the previous keystroke's suggestions.
        //
        // Where the highlight lands once these are installed is `bestMatch`'s rule — a running
        // match keeps it, a launch suggestion only takes it when nothing running answered, and a
        // fallback tile always takes it, being the last resort rather than a competing answer.
        guard anyFallback, suggestions.isEmpty else { return suggestions }
        let fallbacks = SwitcherFallbacks.tier(
            runningMatches: model.hasRunningMatch(for: query), installedMatches: false,
            query: query, settings: fallbackSettings, hasHandler: hasHandler)
        return fallbackTargets(fallbacks)
    }

    /// Resolves a launch suggestion's icon off the main thread, then swaps it into the tile.
    ///
    /// The first sight of each app used to run `icon(forFile:)` inline — about 3 ms per suggestion
    /// on the tap callback. Now that tile is drawn with the placeholder for a beat and the real icon
    /// arrives from a background queue (`icon(forFile:)` is thread-safe). The swap waits for the
    /// last outstanding fetch so a batch of five costs one redraw, keeps the highlight and query
    /// where they are (no size change, so no layout), and only happens if the panel is still
    /// showing this query's suggestion — a session that ended meanwhile keeps the icon in
    /// `launchIcons` for next time and nothing else.
    private func fetchLaunchIcon(_ bundleID: String, path: String) {
        guard fetchingLaunchIcons.insert(bundleID).inserted else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let resolved = SendableIcon(image: NSWorkspace.shared.icon(forFile: path))
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.fetchingLaunchIcons.remove(bundleID)
                    self.launchIcons[bundleID] = resolved.image
                    // Any launch tile, not only this fetch's: the last fetch to land can be for a
                    // tile the query has since dropped, while the ones still shown were built with
                    // the placeholder and have their icons cached only now. A mismatched list is
                    // ignored by `refreshSuggestionIcons` itself.
                    guard self.fetchingLaunchIcons.isEmpty, self.isVisible,
                        !self.model.query.isEmpty,
                        self.model.targets.contains(where: { $0.id.hasPrefix("launch:") })
                    else { return }
                    self.model.refreshSuggestionIcons(
                        self.launchSuggestions(for: self.model.query))
                }
            }
        }
    }

    /// `NSImage` is not `Sendable`, and this one is handed across exactly once: created on the
    /// background queue, never touched there again, read only after the hop back to main.
    private struct SendableIcon: @unchecked Sendable { let image: NSImage }

    /// Turns already-decided fallback actions into tiles, in the order they were given.
    /// `browserIcon` fits `.openURL` and `.search` — both open through the browser — but says
    /// nothing true about `.shellCommand`, which draws the plain placeholder instead.
    private func fallbackTargets(_ actions: [FallbackAction]) -> [SwitchTarget] {
        actions.map { action in
            let icon: NSImage?
            switch action {
            case .openURL, .search: icon = browserIcon
            case .shellCommand: icon = nil
            }
            return SwitchTarget(
                id: Self.fallbackID(action), kind: .fallback(action), title: action.title,
                appName: action.title, icon: icon, isMinimized: false, isHidden: false)
        }
    }

    /// A stable id per fallback *kind* rather than per value: there is at most one of each on screen
    /// at a time, and the value itself (a `URL`, a raw command string) is not the identity — the
    /// slot in the tier is.
    private static func fallbackID(_ action: FallbackAction) -> String {
        switch action {
        case .openURL: return "fallback:url"
        case .search: return "fallback:search"
        case .shellCommand: return "fallback:shell"
        }
    }

    /// Set while a relayout is already queued for the next main-loop turn.
    private var layoutQueued = false

    /// Relayout on the next main-loop turn instead of inline, and at most once per turn.
    ///
    /// `panels.layout()` reassigns the hosting view's root, runs `layoutSubtreeIfNeeded`, reads
    /// `fittingSize` and resizes the window — all synchronous SwiftUI work, and once per panel when
    /// mirrored across displays. Every caller on the key path runs inside the `CGEventTap` callback,
    /// and a tap that overruns the system's deadline is disabled outright: macOS posts
    /// `tapDisabledByTimeout` and *every* keystroke during the stall is dropped machine-wide.
    /// Type-to-filter made that a per-character risk rather than a per-Tab-press one.
    ///
    /// Hopping off the callback keeps the tap's own work trivial, but on its own it does not bound
    /// the load: a burst of key events (auto-repeat on the trigger, a fast typist filtering) posted
    /// one full layout each onto the very run loop the tap is serviced from. Collapsing the burst
    /// into one layout is what actually caps it.
    ///
    /// `selectionOnly` is for a change that moves the highlight and nothing else — Tab, the arrows.
    /// It cannot change the panel's size, and the `@Published` selection already redraws the tiles,
    /// so the layout is skipped and everything that *follows* the highlight still runs. That also
    /// means the panel is no longer re-centred on the pointer at every step under the `.cursor`
    /// position: it is placed when it opens and when the list changes, which is what "near cursor"
    /// meant. A full request in the same turn wins, so a burst that mixes the two still lays out.
    private func scheduleLayout(selectionOnly: Bool = false) {
        if !selectionOnly { fullLayoutQueued = true }
        guard !layoutQueued else { return }
        layoutQueued = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.layoutQueued = false
            let full = self.fullLayoutQueued
            self.fullLayoutQueued = false
            guard self.isVisible else { return }
            MainLoopMonitor.marking("panel layout") {
                if full {
                    self.panels.layout()
                    self.laidOutList = self.listShape()
                }
                // The list under a stationary cursor may have changed — a tile quit, closed or
                // hidden, or a background refresh folded in a new one — so the strip has to follow
                // whatever is under the pointer now. Deduped downstream, so an unchanged target
                // costs nothing.
                self.panels.refreshPreview()
                // Then the keyboard's answer, which wins where the two disagree — the last input
                // decides, and reaching this point means a key was the last input. Ordered after the
                // cursor's so it can override it; `previewSelection` declines while the cursor is on
                // the strip itself, which is the one case where overriding would be wrong.
                //
                // After `layout()` on purpose: it reads the tile's reported frame to place the
                // strip, and a selection that has just moved has not been laid out until then.
                self.panels.previewSelection()
                // The full-size preview follows the highlight the same way the strip does, with
                // its own debounce; a session that never pressed Space pays one guard here.
                self.quickPreview.selectionChanged(self.model.selected)
                self.announceSelection()
            }
        }
    }

    /// Set by any request for a full layout, cleared when the queued turn runs — see `scheduleLayout`.
    private var fullLayoutQueued = false

    /// Everything about the list that can change the panel's size, per tile: its identity, its
    /// caption text, and the Desktop it is sectioned under in the overview (which decides the
    /// headers). The count is the array's own.
    private struct ListShape: Equatable {
        let id: String
        let title: String
        let spaceIndex: Int?
    }

    private func listShape() -> [ListShape] {
        model.targets.map { ListShape(id: $0.id, title: $0.title, spaceIndex: $0.spaceIndex) }
    }

    /// The list the panel was last sized for, so a refresh that hands back the same list — the
    /// usual case, since the cache is only a moment stale — does not lay out again. Nil between
    /// sessions, so the first refresh of a session is never mistaken for a repeat.
    private var laidOutList: [ListShape]?

    /// The tile last spoken to VoiceOver, so a relayout that moved nothing says nothing.
    ///
    /// The id rather than the index: a background refresh can fold a new app into the list and shift
    /// every index below it without the highlight having moved at all, and announcing that would
    /// interrupt the user to tell them nothing changed.
    private var announcedTarget: String?

    /// Speaks the highlighted tile, for the case the panel's own labels cannot cover.
    ///
    /// The switcher is a `.nonactivatingPanel` that never becomes key and has no key handling of its
    /// own — the event tap is the only input path, which is what makes the switcher work at all. So
    /// an assistive technology cannot drive it the way it drives an ordinary window, and the
    /// per-tile labels, which are real and correct, are reachable only by exploring a panel that
    /// VoiceOver has no focus in. The result was a switcher that announced *nothing at all* while
    /// somebody cycled through it, which is the state this fixes: every ⌘-Tab now says what it
    /// landed on, out of the same sentence the tile carries.
    ///
    /// Announced rather than focused, because focus is exactly what this panel must never take.
    ///
    /// Costs nothing when VoiceOver is off, which is the overwhelming case: one `Bool` read of a
    /// cached workspace property before any string is built.
    private func announceSelection() {
        guard NSWorkspace.shared.isVoiceOverEnabled, let target = model.selected else { return }
        guard announcedTarget != target.id else { return }
        announcedTarget = target.id
        let text = TileDescription.text(
            for: target, number: model.number(for: model.selection),
            showsDisplayBadges: model.showDisplayBadges, showsSpaceBadges: model.showSpaceBadges)
        // High priority so a fast cycle is not silently coalesced away: each press is a deliberate
        // move the user is waiting to hear the result of, and the *last* one is the one that
        // matters. `NSApp` as the element because the panel is not in the focus tree — an
        // announcement posted from a window VoiceOver never focused is one it may never read.
        NSAccessibility.post(
            element: NSApp as Any, notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue,
            ])
    }

    /// The character a key event would type, ignoring ⌘/⌥/⌃ (Shift/Caps kept for case) and honouring
    /// the active keyboard layout, so type-to-filter follows the physical keys the user actually
    /// presses. Returns nil for control keys and anything `isTypable` refuses.
    private static func typedCharacter(from event: CGEvent, allowsPunctuation: Bool) -> String? {
        guard let copy = event.copy() else { return nil }
        copy.flags = copy.flags.intersection([.maskShift, .maskAlphaShift])
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 4)
        copy.keyboardGetUnicodeString(maxStringLength: 4, actualStringLength: &length, unicodeString: &buffer)
        guard length == 1 else { return nil }
        let string = String(utf16CodeUnits: buffer, count: 1)
        guard let scalar = string.unicodeScalars.first,
            isTypable(scalar, allowsPunctuation: allowsPunctuation)
        else { return nil }
        return string
    }

    /// Whether a character may extend the filter query.
    ///
    /// A plain letter, number, space, dash, underscore, dot or apostrophe — what an app or window
    /// name is written in — unless a fallback is on, when punctuation and symbols are let in too.
    /// The fallbacks are the one thing a query can do besides match a name, and each is written in
    /// characters the narrow set refused: `localhost:3000`, which `SwitcherFallbacks.url` exists to
    /// recognise, could not be typed at all, and neither could a path or a pipe for the shell.
    /// Without a fallback those characters could only ever make a query match nothing, so they stay
    /// out.
    nonisolated static func isTypable(_ scalar: Unicode.Scalar, allowsPunctuation: Bool) -> Bool {
        if nameCharacters.contains(scalar) { return true }
        guard allowsPunctuation else { return false }
        return fallbackCharacters.contains(scalar)
    }

    /// Built once rather than per keystroke: a union of `CharacterSet`s is real work — Unicode
    /// tables merged — and this is asked on the tap callback for every key typed into the filter.
    ///
    /// The space alone, not `.whitespaces`, which also holds Tab. In a session whose trigger is
    /// another key, Tab is an ordinary key, and a "\t" in the query cannot be seen but still turns
    /// off the digit jump and the Space preview, which both need an empty query.
    private nonisolated static let nameCharacters = CharacterSet.alphanumerics
        .union(CharacterSet(charactersIn: " -_.'"))
    private nonisolated static let fallbackCharacters = CharacterSet.punctuationCharacters
        .union(.symbols)

    // MARK: - Actions

    /// Opens the switcher, or arms a quick-switch if a show-delay is set. Returns false — declining
    /// to swallow — only when there is nothing to show.
    @discardableResult
    private func open(backwards: Bool) -> Bool {
        // Filtered here rather than in the cache — see `windowSpaceScope`. Only the main trigger
        // does this: the same-app cycle and the scoped triggers are each a deliberate request for a
        // named subset, and narrowing one of those by a *global* setting would mean a chord bound to
        // "all windows" quietly showing some of them.
        sessionDesktops = windowSpaceScope == .currentDesktop ? .pending : .off
        let targets = narrowToSessionDesktops(provider.snapshot())
        // Decided before anything is assigned — see `SessionOpen.plan`, which exists so the order
        // cannot drift: session state set before the bail-out left `isSticky` latched true after a
        // press that opened nothing, so the *next* session, including one from a different hotkey,
        // silently came up sticky.
        let plan = SessionOpen.plan(
            hasTargets: !targets.isEmpty, showDelay: showDelay, isSticky: stickyMode)
        guard plan != .decline else {
            Log.targets.error("trigger with an empty list; cache not warm?")
            return false
        }
        beginSession()
        activeHeld = hotkey.heldModifiers
        activeKeyCode = hotkey.keyCode
        isSticky = stickyMode
        if case .arm(let watchdog) = plan {
            armed = true
            armedBackwards = backwards
            armedTargets = targets
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.showFromArm() }
            }
            armWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + showDelay, execute: work)
            // Armed swallows keys too, and gets out the same way — so it needs the same failsafe.
            // Not for a sticky session: it does not end on release at all, so the poll can never act
            // (`watchdogTick` returns at its first guard), and nothing downstream stops it — it just
            // woke the main runloop 5×/s for the life of the panel, up to the 60 s ceiling.
            if watchdog { startWatchdog() }
            return true
        }
        showWith(targets: targets, backwards: backwards)
        return true
    }

    /// Opens the frontmost app's windows — the same-app cycle. Always swallows the key: the window
    /// list arrives asynchronously, so there is no way to know yet whether there is anything to show,
    /// and letting the chord through would fire it in the app behind us a moment later.
    private func openSameApp(backwards: Bool) -> Bool {
        guard AsyncSession.canOpen(pendingSameApp: pendingSameApp, isVisible: isVisible, armed: armed)
        else { return true }
        let token = beginSession()
        activeHeld = sameAppHotkey?.heldModifiers ?? [.maskCommand]
        activeKeyCode = sameAppHotkey?.keyCode ?? hotkey.keyCode
        // Never inherits stickiness from the main trigger's setting — this hotkey was not the one
        // the user asked to stay open.
        isSticky = false
        pendingSameApp = true
        pendingSameAppReleased = false
        startWatchdog()

        // The fetch is an Accessibility walk against an app that may be wedged, and it has no bound
        // of its own. Without a deadline a result landing long after the user gave up still switches
        // their windows — mid-sentence, in whatever they moved on to. Bumping the token is what makes
        // the late callback drop itself.
        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.pendingSameApp, token == self.sessionToken else { return }
            Log.tap.notice("same-app window fetch timed out; abandoning the cycle")
            self.beginSession()
            self.stopWatchdog()
        }
        sameAppDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + sameAppTimeout, execute: deadline)

        provider.frontAppWindowTargets { [weak self] targets in
            // `assumeIsolated`, not a `Task`: `TargetProvider` always hops back to the main thread
            // before calling a handler, so this *is* already on the main actor — the closure is
            // `@Sendable` only because it crossed `axQueue` to get here. A `Task` would defer the
            // work to a later turn, and the session it belongs to could end in between.
            MainActor.assumeIsolated {
            // The fetch is unbounded (an Accessibility walk against a possibly wedged app), so by
            // the time it lands the user may have abandoned this cycle and opened a normal session.
            // Acting on it then would stop *that* session's watchdog — deleting the failsafe that
            // stands between a missed modifier-release and a machine-wide keyboard lockout.
            guard let self else { return }
            // One window is nothing to cycle *between*, so this path wants two.
            let outcome = AsyncSession.outcome(
                isCurrent: self.pendingSameApp && token == self.sessionToken,
                count: targets.count, atLeast: 2,
                wasReleased: self.pendingSameAppReleased, backwards: backwards)
            guard outcome != .stale else { return }
            self.sameAppDeadline?.cancel()
            self.sameAppDeadline = nil
            self.pendingSameApp = false

            switch outcome {
            case .stale:
                return
            case .abandon:
                self.pendingSameAppReleased = false
                self.stopWatchdog()
            case .show:
                self.showWith(targets: targets, backwards: backwards, mode: .windows)
            case .focus(let index):
                // Tapped and released before the list landed: do the switch without ever drawing.
                self.pendingSameAppReleased = false
                self.stopWatchdog()
                let target = targets[index]
                DispatchQueue.main.async { self.switchTo(target) }
            }
            }
        }
        return true
    }

    /// Opens a scoped session: the window list narrowed to one app, one display, or the minimized
    /// ones.
    ///
    /// Shares the same-app cycle's shape — the list arrives asynchronously, so the chord is always
    /// swallowed and the same session token, deadline and watchdog guard the late callback. `.frontApp`
    /// routes through the existing front-app fetch rather than filtering the whole list: that walk
    /// touches one app instead of every running one, which is the difference between a few
    /// Accessibility round-trips and a few hundred.
    private func openScoped(
        _ trigger: ScopedTrigger, code: Int, backwards: Bool
    ) -> Bool {
        guard AsyncSession.canOpen(pendingSameApp: pendingSameApp, isVisible: isVisible, armed: armed)
        else { return true }
        let scope = trigger.scope
        let token = beginSession()
        activeHeld = trigger.hotkey.heldModifiers
        activeKeyCode = code
        // Never inherited from the main trigger's setting — this chord is not the one the user
        // asked to stay open, the same reasoning `openSameApp` uses — but the trigger's own
        // preset may opt in. Set before the fetch: a release arriving mid-fetch consults
        // `staysOpenOnRelease`, and `watchdogTick`'s first guard is what keeps the poll harmless
        // for the sticky case.
        isSticky = trigger.overrides.staysOpen
        beginSessionOverrides(trigger.overrides)
        pendingSameApp = true
        pendingSameAppReleased = false
        // A sticky session has no release to poll for; `showWith`'s sticky branch is written to
        // stop a stray one, but not starting it is the invariant `open` already keeps.
        if !isSticky { startWatchdog() }

        let deadline = DispatchWorkItem { [weak self] in
            guard let self, self.pendingSameApp, token == self.sessionToken else { return }
            Log.tap.notice("scoped window fetch timed out; abandoning")
            self.beginSession()
            self.stopWatchdog()
        }
        sameAppDeadline = deadline
        DispatchQueue.main.asyncAfter(deadline: .now() + sameAppTimeout, execute: deadline)

        // `@Sendable` because it is handed to `TargetProvider`, which builds its list on `axQueue`.
        // It is still only ever *called* on the main thread — see the note in `openSameApp`.
        let receive: @Sendable ([SwitchTarget]) -> Void = { [weak self] targets in
            MainActor.assumeIsolated {
            guard let self else { return }
            let filtered = Self.filter(targets, to: scope)
            // One hit is a successful search here, not an empty one — narrowing to "minimized
            // windows" and finding exactly one is worth switching to.
            let outcome = AsyncSession.outcome(
                isCurrent: self.pendingSameApp && token == self.sessionToken,
                count: filtered.count, atLeast: 1,
                wasReleased: self.pendingSameAppReleased, backwards: backwards)
            guard outcome != .stale else { return }
            self.sameAppDeadline?.cancel()
            self.sameAppDeadline = nil
            self.pendingSameApp = false

            switch outcome {
            case .stale:
                return
            case .abandon:
                self.pendingSameAppReleased = false
                self.stopWatchdog()
            case .show:
                self.showWith(
                    targets: filtered, backwards: backwards, mode: .windows,
                    groupsByDesktop: scope == .desktopsOverview,
                    mruOrder: scope == .desktopsOverview ? targets : nil)
            case .focus(let index):
                // Tapped and released before the list landed: switch without ever drawing.
                self.pendingSameAppReleased = false
                self.stopWatchdog()
                // `index` counts `filtered`. Only the overview re-sorted it — every other scope is a
                // subset of `targets`, not a reordering, so mapping through `targets` would name a
                // tile the filter removed.
                let target = scope == .desktopsOverview
                    ? filtered[Self.indexInGrouped(index, mruOrder: targets, grouped: filtered)]
                    : filtered[index]
                DispatchQueue.main.async { self.switchTo(target) }
            }
            }
        }

        if scope == .frontApp {
            provider.frontAppWindowTargets(sortOrder: trigger.overrides.sortOrder, then: receive)
        } else if scope == .tabs {
            // No order or grouping to override: tabs come back in the enumeration's own order,
            // active tab first per app — see `tabTargets`.
            provider.tabTargets(then: receive)
        } else {
            provider.allWindowTargets(
                sortOrder: trigger.overrides.sortOrder,
                groupWindowsByApp: trigger.overrides.groupWindowsByApp,
                then: receive)
        }
        return true
    }

    /// Narrows a window list to a scope. `.frontApp`, `.allWindows` and `.tabs` are already exactly
    /// what was fetched, so only the filtering scopes do anything here — and the overview, which
    /// keeps every window and changes only the order.
    private static func filter(_ targets: [SwitchTarget], to scope: SwitcherScope) -> [SwitchTarget] {
        switch scope {
        case .frontApp, .allWindows, .tabs:
            return targets
        case .desktopsOverview:
            return groupedByDesktop(targets)
        case .minimized:
            return targets.filter(\.isMinimized)
        case .currentDisplay:
            // `displayIndex` is only populated when there is more than one display to tell apart, so
            // with one screen every window trivially qualifies — which is the right answer anyway.
            guard NSScreen.screens.count > 1,
                let cursorScreen = NSScreen.underCursor,
                let index = NSScreen.screens.firstIndex(of: cursorScreen)
            else { return targets }
            return targets.filter { $0.displayIndex == index }
        case .currentDesktop:
            return onCurrentDesktop(targets)
        }
    }

    /// The windows on whichever Desktop is in front — of each display, on a machine with several.
    ///
    /// The current Space is read *here*, not carried on the targets. A window's own Space does not
    /// change when you switch Desktops, but which Space is in front does, and the target list is
    /// built at refresh time — which is to say, at the last moment an app happened to activate.
    /// Switching to an empty Desktop and pressing the trigger activates nothing, so a list filtered
    /// against a remembered "current" would show the Desktop you just left.
    ///
    /// A window with no Space at all is **kept**, not dropped. That is a minimized window (which
    /// occupies no Space and is in the Dock, which is everywhere) and it is also every window on a
    /// machine where the private Space calls are unavailable — so the failure mode of this filter is
    /// showing too much rather than a switcher that has silently gone empty.
    private static func onCurrentDesktop(_ targets: [SwitchTarget]) -> [SwitchTarget] {
        // Nothing to filter, so nothing to ask. This matters because the main trigger's call to this
        // happens inside the event-tap callback, and `currentSpaceIDs` is a window-server round trip
        // — small, but paid on every press. A machine with one Desktop tags no target with a Space
        // at all (see `SpaceMover.placement`), and an application list never carries one either, so
        // the scan below settles it for both without leaving the process.
        guard targets.contains(where: { $0.spaceID != nil }) else { return targets }
        return narrowed(targets, toSpaces: SpaceMover.currentSpaceIDs())
    }

    /// The overview's order: the same windows, stably sorted by the Desktop they live on, so each
    /// Desktop's windows form one contiguous run the view can put a header over. Windows with no
    /// Desktop at all — minimized ones, and anything the window server could not place — sort to
    /// the very end, one group rather than scattered. Stable, so within a Desktop the list keeps
    /// the order the provider built (MRU, usually). Pure so it can be tested.
    ///
    /// On a single-Desktop machine no target carries a `spaceIndex` and the sort is the identity,
    /// which is also what suppresses the headers — see `SwitcherModel.desktopSections`.
    nonisolated static func groupedByDesktop(_ targets: [SwitchTarget]) -> [SwitchTarget] {
        targets.enumerated().sorted { a, b in
            let ia = a.element.spaceIndex ?? Int.max
            let ib = b.element.spaceIndex ?? Int.max
            return ia == ib ? a.offset < b.offset : ia < ib
        }.map(\.element)
    }

    /// Where the tile at `index` of the provider's own (MRU) order sits once the overview has
    /// sorted the list by Desktop. A tap answers "the window used before this one", which is an
    /// MRU idea — asked of the Desktop-sorted list it names whatever happens to be second there.
    /// An index that is not in the list (an empty one) is passed through, and so is a list the sort
    /// did not touch, since both orders are then the same. So is a `grouped` list that is not a
    /// reordering of `mruOrder` — a filtered subset — where the index already counts `grouped`.
    nonisolated static func indexInGrouped(
        _ index: Int, mruOrder: [SwitchTarget], grouped: [SwitchTarget]
    ) -> Int {
        guard grouped.count == mruOrder.count, mruOrder.indices.contains(index) else {
            return index
        }
        let id = mruOrder[index].id
        return grouped.firstIndex { $0.id == id } ?? index
    }

    /// The filter itself, over a Space set already read. Pure so it can be tested: an empty set is
    /// a reading that failed and keeps everything, and a target with no Space is kept — see above.
    nonisolated static func narrowed(
        _ targets: [SwitchTarget], toSpaces spaces: Set<UInt64>
    ) -> [SwitchTarget] {
        guard !spaces.isEmpty else { return targets }
        return targets.filter { target in
            guard let space = target.spaceID else { return true }
            return spaces.contains(space)
        }
    }

    /// Where the open session stands on "This Desktop". See `sessionDesktops`.
    private enum DesktopNarrowing {
        /// The setting is off, or no session is open.
        case off
        /// On, and not read yet — nothing so far carried a Space to filter by.
        case pending
        /// On, and read: the Spaces in front when the session first needed to know.
        case spaces(Set<UInt64>)
    }

    /// `targets` narrowed to the open session's Desktops, reading them the first time a list that
    /// carries Spaces needs it and reusing that reading for the rest of the session.
    ///
    /// Read lazily rather than always in `open`, which keeps the press-time cost `onCurrentDesktop`
    /// was written to avoid: a list with no Space on any tile — one Desktop, or app mode — never
    /// asks the window server at all, and a refresh that brings the first Spaces in reads then.
    private func narrowToSessionDesktops(_ targets: [SwitchTarget]) -> [SwitchTarget] {
        switch sessionDesktops {
        case .off:
            return targets
        case .spaces(let spaces):
            return Self.narrowed(targets, toSpaces: spaces)
        case .pending:
            guard targets.contains(where: { $0.spaceID != nil }) else { return targets }
            let spaces = SpaceMover.currentSpaceIDs()
            sessionDesktops = .spaces(spaces)
            return Self.narrowed(targets, toSpaces: spaces)
        }
    }

    /// Invalidates anything still in flight from a previous session and returns the new token.
    @discardableResult
    private func beginSession() -> Int {
        sessionToken &+= 1
        pendingSameApp = false
        pendingSameAppReleased = false
        sameAppDeadline?.cancel()
        sameAppDeadline = nil
        // Here rather than only in `hide()`: a scoped fetch that abandons, times out, or
        // quick-switches without ever drawing never reaches `hide()`, and every one of those
        // paths — like every path that opens the next session — comes through here before the
        // panel next shows. `openScoped` re-applies its own presets *after* this call.
        endSessionOverrides()
        return sessionToken
    }

    /// The show-delay elapsed (or a re-press arrived) while still held: actually draw the panels.
    private func showFromArm() {
        guard armed else { return }
        armWorkItem?.cancel()
        armWorkItem = nil
        armed = false
        showWith(targets: armedTargets, backwards: armedBackwards)
    }

    /// `mode` is what the tiles *are*: it drives whether they carry their own title and whether the
    /// caption names the owning app.
    ///
    /// Defaulted to the user's setting rather than to `.apps`, so the main list presents itself the
    /// way the provider built it. The same-app cycle passes `.windows` explicitly — it shows one
    /// app's windows whatever the setting says, which is the whole point of it.
    private func showWith(
        targets: [SwitchTarget], backwards: Bool, mode: SwitcherMode? = nil,
        groupsByDesktop: Bool = false, mruOrder: [SwitchTarget]? = nil
    ) {
        // An explicit `mode` is exactly what distinguishes a narrowed session from the global one:
        // only `openSameApp` and `openScoped` pass it, and both hand in a list already filtered to
        // one app, one display, or the minimized windows. The global openers pass nothing and take
        // `provider.mode`. Recorded because the background refresh below must not touch a narrowed
        // session — see the guard there.
        isScopedSession = mode != nil
        let token = sessionToken
        let mode = mode ?? provider.mode
        model.mode = mode
        // Assigned every session rather than only by the overview, so an ordinary session after an
        // overview one draws no headers.
        model.groupsByDesktop = groupsByDesktop
        model.begin(targets)
        // The frontmost app/window is index 0, so a plain tap lands on the previous one — unless
        // pinned favourites hold the front of the list, which is what `tapIndex` answers for.
        // `mruOrder` is the list before the overview sorted it by Desktop: the tap and the "last"
        // tile are both MRU answers, so they are picked there and then located in the sorted list.
        let order = mruOrder ?? targets
        let opening = backwards ? order.count - 1 : provider.tapIndex(in: order, mode: mode)
        model.selection = Self.indexInGrouped(opening, mruOrder: order, grouped: targets)

        // The state flip stays synchronous — the very next key event has to see `isVisible` — but
        // everything that *costs* anything is deferred. `panels.show()` runs a full SwiftUI layout,
        // and `provider.refresh` does `switchableApps()`, screen-frame lookups and `launchFavorites`
        // (NSWorkspace/LaunchServices) on the calling thread before it ever reaches its background
        // queue. All of that was running inside the event-tap callback, which is the one place in
        // this app where being slow costs the user every keystroke on the machine.
        isVisible = true
        // The two session shapes get different safety nets. A held-modifier session is watched by
        // polling the hardware for the release its `flagsChanged` may never deliver; a sticky one
        // does not end on release at all, so its net is the guards below — click-away, idle, ceiling.
        //
        // A secure-input session gets neither. Its end is `SecureInputIdleCommit`, not a release, and
        // the hardware poll is worse than useless there: a flags read that comes back stale would end
        // the panel on the first tick, and it would report "trigger released with no flagsChanged"
        // about a release this path was never waiting for.
        if isSecureInputSession {
            stopWatchdog()
            stopStickyGuards()
        } else if isSticky {
            // Nothing should have started the poll for a sticky session, but this is the one place
            // that knows the session shape for certain, and an orphaned watchdog is a timer no later
            // code owns.
            stopWatchdog()
            startStickyGuards()
        } else {
            startWatchdog()
        }

        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            MainLoopMonitor.marking("panel show") { self.panels.show() }
            self.laidOutList = self.listShape()
            // The session's first tile. Every *later* move goes through `scheduleLayout`, which a
            // freshly shown panel has not been through — so without this the opening selection was
            // the one the preview never offered and VoiceOver never named.
            self.panels.previewSelection()
            self.announceSelection()
            // `.public` deliberately: interpolation redacts by default, and this line reading
            // `frame=<private>` is exactly why a log full of apparently healthy shows could not
            // tell a panel that drew from one that came up 0×0 or fully transparent. There is
            // nothing personal in a rectangle.
            Log.general.notice(
                """
                panel shown: \(self.panels.diagnostics, privacy: .public) \
                targets=\(self.model.targets.count, privacy: .public)
                """)
            // Here as well as in `finishListMutation`: a narrowed session returns at the guard
            // below, before the refresh that reaches `finishListMutation` — so the sessions that
            // are window mode by definition, the same-app cycle and the scoped triggers, never
            // asked for a thumbnail and drew icons for their whole life.
            self.beginThumbnails()

            // Only the global session folds in a fresh list. `provider.refresh` rebuilds from
            // `provider.mode` over every switchable app and has no notion of the narrowing
            // `openSameApp` and `openScoped` applied, while `model.update` replaces the list
            // wholesale — so for a narrowed session this swapped one app's windows for every window
            // on the machine, mid-hold, 0.15s after the panel came up. In the default `.apps` mode
            // the `win:` anchor is not even present in the fresh list, so `reapply` fell back to
            // `min(selection, count - 1)`, the highlight jumped, and releasing ⌘ committed the
            // wrong app.
            guard !self.isScopedSession else { return }
            // The cache can be a moment stale; fold in a fresh list without disturbing the highlight.
            self.provider.refresh { [weak self] fresh in
                // `@Sendable` because the list is built on `axQueue`; still only ever *called* on
                // the main thread, which is where `TargetProvider` hands its handlers back.
                MainActor.assumeIsolated {
                    // `token` for the same reason every other async completion here carries one: a
                    // pass outlives the session that asked for it, and answering into the next one
                    // is answering with the wrong list.
                    guard let self, self.isVisible, token == self.sessionToken else { return }
                    // Narrowed exactly as `open` narrowed the list this replaces — see
                    // `sessionDesktops`.
                    self.model.update(targets: self.narrowToSessionDesktops(fresh))
                    self.finishListMutation()
                }
            }
        }
    }

    private func hide() {
        isVisible = false
        isSticky = false
        isScopedSession = false
        sessionDesktops = .off
        // Every dismissal path funnels through here, including the one that commits on the countdown,
        // so this is the single place a secure-input session can end: a countdown or backstop left
        // pending would fire into the next session and commit a selection nobody made.
        isSecureInputSession = false
        cancelSecureIdleCommit()
        cancelSecureBackstop()
        secureIdle.reset()
        // So the next session announces its opening tile rather than treating it as unchanged. The
        // two sessions can genuinely start on the same app, which is exactly when that would be
        // wrong — a ⌘-Tab that says nothing reads as one the machine ignored.
        announcedTarget = nil
        // The marked set is session-scoped — every dismissal path funnels through here, which is
        // what makes this the one place that has to remember to clear it.
        model.clearMarks()
        // Anything still in flight belongs to the session just ended.
        beginSession()
        stopWatchdog()
        stopStickyGuards()
        panels.hide()
        preview.teardown()
        quickPreview.dismiss()
        // A thumbnail is a photograph of a moment. Showing the next session what the last one
        // looked like is worse than showing it an icon.
        thumbnails.cancel()
        model.thumbnails = [:]
        laidOutList = nil
    }

    /// Brings a target forward, recording a window pick on the way.
    ///
    /// Every commit path goes through here so the window MRU sees the pick. See
    /// `TargetProvider.noteFocused(window:)` for why the activation notification cannot: a same-app
    /// pick never changes the frontmost app, so it never fires one.
    private func focus(_ target: SwitchTarget) {
        if let id = target.windowID { provider.noteFocused(window: id) }
        let targetID = target.id
        target.focus(onLaunchFailure: { [weak self] in
            self?.provider.launchFailed(targetID: targetID)
        })
    }

    /// How a commit was asked for, which decides what it may take.
    private enum CommitKind {
        /// The trigger was let go — the way almost every session ends, and the one that has to be
        /// safe to do without looking.
        case release
        /// A key that means "go": Return, or Tab in a session that stayed open.
        case keyPress
        /// The tile was named outright — clicked, or ⌘-numbered.
        case named
    }

    /// - Parameter kind: how the commit was asked for. A query that matches nothing leaves the
    ///   highlight on a dimmed tile the user was not choosing; releasing on it used to switch
    ///   there anyway, so anything short of naming the tile now just closes the panel. A named
    ///   tile is still taken, dimmed or not. And a tile that runs something only a deliberate
    ///   press may take (`SwitchTarget.commitsOnlyWhenNamed`) is never taken by a release.
    private func commit(_ kind: CommitKind = .release) {
        guard isVisible else { return }
        let picked = kind == .named
        var target = picked || model.matchesAnything ? model.selected : nil
        if !picked, !model.matchesAnything {
            Log.tap.notice("commit: query matched nothing — closing without switching")
        }
        if kind == .release, target?.commitsOnlyWhenNamed == true {
            Log.tap.notice("commit: released on a shell fallback — closing without running it")
            target = nil
        }
        // Read before `hide()`, whose session teardown is what ends the query's life.
        let query = model.query
        hide()
        // Off the tap callback — activating an app is an AX / NSWorkspace round-trip against a
        // process that may not answer promptly.
        DispatchQueue.main.async {
            guard let target else { return }
            // A committed query learns the app it chose, so the same query ranks it first next
            // time — see `SearchShortcutsStore`. Off the tap callback with the switch itself,
            // since learning persists to `UserDefaults`. Launch tiles learn too (committing a
            // query to something not yet running is the same statement of intent); the fallback
            // tiles carry no bundle id, so they never do.
            if self.learnsSearchShortcuts, let bundleID = target.bundleID {
                SearchShortcutsStore.shared.learn(query: query, bundleID: bundleID)
            }
            self.switchTo(target)
        }
    }

    /// Takes a committed target: hides it when the user's rule says a pick of the app already in
    /// front means that, otherwise brings it forward. The one place every commit lands — the
    /// panel's, the armed quick-switch's and the async sessions' — so the three cannot disagree
    /// about what a pick of the front app does.
    ///
    /// Main-thread only — `NSWorkspace` and `NSRunningApplication` both want it. Callers hop here
    /// from the tap callback.
    private func switchTo(_ target: SwitchTarget) {
        let front = NSWorkspace.shared.frontmostApplication
        let rule = front?.bundleIdentifier.flatMap { appRules[$0] }
        if Self.hidesInsteadOfSwitching(
            to: target, frontPID: front?.processIdentifier, frontRule: rule)
        {
            Log.tap.notice("commit: pid \(target.pid, privacy: .public) is already front — hiding")
            target.hideApp()
            return
        }
        // The ordinary switch used to be the one outcome that logged nothing, so a session read
        // back afterwards ended at "panel shown" with no record of what it picked — and an app
        // pick leaves no other trace at all, since only the cross-Desktop window path narrates
        // itself. The target id is `app:<pid>` / `win:<id>` / `launch:<bundle>`, which names the
        // kind and the thing without carrying a window title.
        Log.tap.notice(
            "commit: \(target.id, privacy: .public) pid \(target.pid, privacy: .public)")
        focus(target)
    }

    /// Whether committing to `target` should hide it rather than switch to it.
    ///
    /// Only when it is *already* frontmost, and only for an app the user has asked this of. Cycling
    /// back to where you started and releasing is otherwise a no-op — the one commit that cannot
    /// mean "bring this forward", since it is already there.
    ///
    /// **App tiles only.** A window or tab tile of the front app is a request for *that window*,
    /// which is usually not the one in front — that is why the user cycled to it. Checking the pid
    /// alone hid the whole app instead, so with the rule on, the front app's other windows could
    /// not be reached from the switcher at all. A launch or fallback tile is not running, so it is
    /// never frontmost either, and its -1 pid would match any other launch tile's.
    ///
    /// Over values, so the rule can be tested without a frontmost app.
    nonisolated static func hidesInsteadOfSwitching(
        to target: SwitchTarget, frontPID: pid_t?, frontRule: AppRule?
    ) -> Bool {
        guard case .app(let pid) = target.kind, pid == frontPID else { return false }
        return frontRule?.hideWhenFrontmost == true
    }

    /// Modifier released. In the tap window this is a quick-switch to the previous target with no
    /// panel; once the panel is up it is a normal commit.
    private func releaseTrigger() {
        // The list is still in flight; remember the release so the fetch can act on it.
        //
        // And stop the poll: the release it exists to catch has now been caught. Left running, it
        // saw the modifier up on every tick until the list landed and logged each one as a missed
        // `flagsChanged` — a false `.error` five times a second, on the one path where nothing had
        // gone wrong. Nothing is left for it to guard, either: the fetch's outcome for a released
        // session is to switch or to abandon, never to draw, and `sameAppDeadline` still bounds a
        // fetch that never lands.
        if pendingSameApp {
            pendingSameAppReleased = true
            stopWatchdog()
            return
        }
        if armed {
            armWorkItem?.cancel()
            armWorkItem = nil
            armed = false
            stopWatchdog()
            let index = armedBackwards
                ? armedTargets.count - 1
                : provider.tapIndex(in: armedTargets, mode: provider.mode)
            if armedTargets.indices.contains(index) {
                let target = armedTargets[index]
                DispatchQueue.main.async { self.switchTo(target) }
            }
            return
        }
        commit()
    }

    // MARK: - Secure input (Carbon hot key) session

    /// A press of ⌘-Tab that arrived as a Carbon hot key, because secure input has the tap deaf.
    ///
    /// One press, one step. Carbon delivers no auto-repeat for a registered hot key (measured: a 1.2s
    /// hold with 23 synthetic repeats produced one press), so "hold Tab to cycle" does not exist on
    /// this path — but tapping Tab repeatedly with ⌘ still held steps just as it does through the tap,
    /// and the panel now *stays up* between taps. The first press opens the panel with exactly the
    /// selection a normal ⌘-Tab gives, the previously used target; every press after it moves by one.
    /// It ends the way the gesture always ends: the release of ⌘, which the tap receives as a
    /// `flagsChanged`. `secureIdle` only stands in for that release when nothing is known about the
    /// modifier, and its backstop catches a release that never arrives — see `SecureInputIdleCommit`.
    ///
    /// Everything else — the target ordering, the panel, the switch, the cross-Desktop travel — is
    /// the tap path's own code, deliberately: this must not be a second switcher that can disagree
    /// with the first.
    func secureInputPress(backwards: Bool) {
        guard SystemSwitcher.ownsCommandTab else {
            // Ownership can end between the poll that registered the hot key and this press.
            Log.tap.error("secure input: hot key press while ⌘-Tab is no longer ours; ignoring")
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        let gap = secureIdle.lastPress.map { now - $0 }
        let direction = backwards ? -1 : 1
        if isVisible {
            advance(direction)
        } else if armed {
            // A show-delay armed the panel; the second press is the one that draws it, exactly as in
            // the tap path. Armed here can only come from this path — `open` also started the
            // countdown, so this press just shortens the wait the first one began.
            showFromArm()
            advance(direction)
        } else {
            // Before `open`, so `showWith` knows not to start the modifier watchdog or the sticky
            // guards for the session it is about to draw.
            isSecureInputSession = true
            guard open(backwards: backwards) else {
                isSecureInputSession = false
                return
            }
        }
        let outcome = secureIdle.press(at: now)
        armSecureBackstop()
        let sinceLast =
            gap.map { String(format: "%.3fs after the previous press", $0) } ?? "opening the panel"
        let delay = secureIdle.delay
        let backstop = secureIdle.backstop
        switch outcome {
        case .suppressedModifierHeld:
            // The fix for the defect this became: pausing between taps must not commit. Nothing is
            // armed, so no length of pause can end the gesture — only the release can, with the
            // backstop as the one safety net.
            cancelSecureIdleCommit()
            Log.tap.notice(
                """
                secure input: ⌘-Tab press \(backwards ? "backwards" : "forward", privacy: .public) — \
                \(sinceLast, privacy: .public); selection \(self.model.selected?.id ?? "nothing", privacy: .public), \
                no countdown for a held ⌘ — the panel stays up and commits when it is released \
                (backstop \(backstop, privacy: .public)s)
                """)
        case .countdownArmed:
            armSecureIdleCommit()
            Log.tap.notice(
                """
                secure input: ⌘-Tab press \(backwards ? "backwards" : "forward", privacy: .public) — \
                \(sinceLast, privacy: .public); selection \(self.model.selected?.id ?? "nothing", privacy: .public), \
                no modifier state seen so a \(delay, privacy: .public)s countdown is armed as the only \
                way to end the gesture
                """)
        }
    }

    /// Secure input was released and the Carbon hot key is gone, so the tap owns ⌘-Tab again.
    ///
    /// A selection the countdown has not committed yet is **committed now**, not dropped. The press
    /// has already been spent and the panel is on screen, so the alternatives are the switch the user
    /// asked for or a press that evaporates under their fingers because the password field happened
    /// to lose focus first. Committing is also what the ordinary path does the instant its gesture
    /// ends; this is the same moment, arrived at by the only signal the system gives.
    func secureInputEnd() {
        guard isSecureInputSession else { return }
        cancelSecureIdleCommit()
        cancelSecureBackstop()
        let now = ProcessInfo.processInfo.systemUptime
        let waited = secureIdle.lastPress.map { now - $0 }
        let held = secureIdle.modifier == .held
        isSecureInputSession = false
        // The policy lives in `settle()` — commit the selection rather than drop the press. With the
        // countdown suppressed while ⌘ is held this is reachable for a press that is still in flight
        // when secure input goes: leaving a mode needs 0.4s of "off" measured on a 0.75s poll, and a
        // held ⌘ means no countdown is running to beat it.
        guard secureIdle.settle() else { return }
        let sinceLast = waited.map { String(format: "%.3fs", $0) } ?? "no press"
        let delay = secureIdle.delay
        let reason =
            held
            ? "⌘ was still held, so no countdown was running"
            : "before the \(String(format: "%.1f", delay))s countdown ran out"
        guard isVisible else {
            // Nothing drawn yet — a show-delay had only armed the panel. Dropped rather than let it
            // appear a moment later with no secure-input session behind it.
            if armed {
                armWorkItem?.cancel()
                armWorkItem = nil
                armed = false
            }
            return
        }
        Log.tap.notice(
            """
            secure input: released with a selection still pending (\(sinceLast, privacy: .public) after \
            the last press, \(reason, privacy: .public)) — committing it rather than dropping the \
            press; selection \(self.model.selected?.id ?? "nothing", privacy: .public)
            """)
        commit()
    }

    /// Restarts the fallback countdown. One shot, cancelled and replaced by each press rather than a
    /// repeating timer: what is being measured is silence, not time. Only ever armed when the modifier
    /// state is unknown — see `SecureInputIdleCommit.press(at:)`.
    private func armSecureIdleCommit() {
        cancelSecureIdleCommit()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.secureIdleFire() }
        }
        secureIdleWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + secureIdle.delay, execute: work)
    }

    private func cancelSecureIdleCommit() {
        secureIdleWork?.cancel()
        secureIdleWork = nil
    }

    private func secureIdleFire() {
        guard isSecureInputSession, isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let waited = secureIdle.lastPress.map { now - $0 } ?? 0
        // `due` rather than a bare commit: it answers "has it really been quiet for the delay", and it
        // clears itself, so a fire that lands a hair early — a press in the same run-loop turn — or
        // one that arrives twice cannot commit a selection twice.
        guard secureIdle.due(at: now) else {
            armSecureIdleCommit()
            return
        }
        secureIdleWork = nil
        let delay = secureIdle.delay
        Log.tap.notice(
            """
            secure input: idle commit after \(String(format: "%.3f", waited), privacy: .public)s with \
            no press (countdown \(delay, privacy: .public)s) — committing \
            \(self.model.selected?.id ?? "nothing", privacy: .public)
            """)
        commit()
    }

    /// Arms (or re-arms) the long backstop. Called on every press, because it measures silence since
    /// the last one: a person cycling through apps for longer than the backstop never meets it.
    private func armSecureBackstop() {
        secureBackstopWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.secureBackstopFire() }
        }
        secureBackstopWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + secureIdle.backstop, execute: work)
    }

    private func cancelSecureBackstop() {
        secureBackstopWork?.cancel()
        secureBackstopWork = nil
    }

    /// The last resort, and deliberately not the normal path: a release of ⌘ that never arrived, and no
    /// more presses either. Committing is the only safe answer — the alternative is a panel over a
    /// password field that nothing on the keyboard can dismiss — so it commits and says loudly that
    /// this is what happened.
    private func secureBackstopFire() {
        guard isSecureInputSession, isVisible else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let waited = secureIdle.lastPress.map { now - $0 } ?? 0
        guard secureIdle.backstopDue(at: now) else { return }
        secureBackstopWork = nil
        Log.tap.error(
            """
            secure input: backstop — no press and no release of ⌘ for \
            \(String(format: "%.1f", waited), privacy: .public)s (backstop \
            \(self.secureIdle.backstop, privacy: .public)s), so the key-up was lost; committing \
            \(self.model.selected?.id ?? "nothing", privacy: .public) rather than leaving the panel \
            on screen
            """)
        commit()
    }

    private func cancel() {
        armed = false
        armWorkItem?.cancel()
        armWorkItem = nil
        beginSession()
        stopWatchdog()
        guard isVisible else { return }
        hide()
    }

    // MARK: - Session watchdog

    /// Polls the *real* modifier state for as long as a session is open.
    ///
    /// The normal way a session ends is a `.flagsChanged` telling us the trigger modifier came up.
    /// That event is not guaranteed to arrive: another session-level, head-inserted tap ahead of
    /// ours can consume it, and keyboard remappers (Karabiner and the like) both rewrite and
    /// synthesize modifier events. A missed release used to be unrecoverable — `isVisible` stayed
    /// true, and since `handleVisibleKey` swallows every key that reaches it, the result was a
    /// system-wide keyboard lockout with no way out but killing the app or logging out.
    ///
    /// Querying the hardware state gives us an exit that does not depend on an event being
    /// delivered. Deliberately *not* a timeout: holding the trigger for a long time is legitimate,
    /// so the session ends when the modifier is actually up, never merely because time passed.
    private func startWatchdog() {
        // A secure-input session has no release to watch for — the Carbon press is the whole gesture
        // and `SecureInputIdleCommit` is its end. See `showWith`.
        guard !isSecureInputSession else { return }
        guard watchdog == nil else { return }
        let timer = Timer(timeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.watchdogTick() }
        }
        // A failsafe poll, so the exact instant it fires does not matter. The tolerance lets the run
        // loop batch it with other work instead of forcing a wakeup of its own — this runs on the
        // same loop the event tap is serviced from, and only ever while a session is open.
        timer.tolerance = 0.05
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
    }

    // MARK: - Sticky session guards

    /// A sticky session has no held modifier, so `startWatchdog`'s hardware poll has nothing to
    /// check — and this is still a state that swallows every key on the machine. These two guards
    /// are what replace it: a click anywhere outside the panel, and a hard inactivity ceiling.
    /// Escape stays the immediate manual exit, as everywhere else.
    private func startStickyGuards() {
        // Idempotent. `showWith` can run twice for one visible panel — the case that first showed it
        // was a menu-bar open racing an in-flight arm, and that entry point is gone, but assigning
        // straight over `stickyOutsideMonitor` orphaned the previous one: a global mouse monitor
        // that outlived every later session and cancelled them. Cheap insurance to keep.
        stopStickyGuards()
        // A global monitor only sees events bound for *other* apps. Our panels are non-activating
        // and receive their clicks through `sendEvent`, so anything arriving here is by definition
        // a click outside the switcher.
        stickyOutsideMonitor = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isSticky else { return }
                self.cancel()
            }
        }
        // One repeating check against `lastStickyActivity`, rather than tearing down and rebuilding
        // a one-shot timer on every keystroke — that churned a run-loop source per key, on the loop
        // that has to service the event tap. The coarse interval is deliberate: this only has to
        // notice a panel that was walked away from.
        lastStickyActivity = Date()
        let idle = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isSticky,
                    Date().timeIntervalSince(self.lastStickyActivity) >= self.stickyIdleTimeout
                else { return }
                Log.tap.notice("sticky session idle; dismissing so the keyboard is not held")
                self.cancel()
            }
        }
        idle.tolerance = 0.5
        RunLoop.main.add(idle, forMode: .common)
        stickyIdleTimer = idle

        // The absolute cap, started once and never restarted. This is the piece that actually bounds
        // how long the keyboard can stay captured; the idle timer only measures *quiet*, and a
        // session being typed into is never quiet.
        let ceiling = Timer(timeInterval: stickyMaxDuration, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isSticky else { return }
                Log.tap.error("sticky session hit its ceiling; dismissing to release the keyboard")
                self.cancel()
            }
        }
        ceiling.tolerance = 1
        RunLoop.main.add(ceiling, forMode: .common)
        stickyCeilingTimer = ceiling
    }

    private func stopStickyGuards() {
        if let stickyOutsideMonitor { NSEvent.removeMonitor(stickyOutsideMonitor) }
        stickyOutsideMonitor = nil
        stickyIdleTimer?.invalidate()
        stickyIdleTimer = nil
        stickyCeilingTimer?.invalidate()
        stickyCeilingTimer = nil
    }

    /// Restarts the inactivity countdown. Called on every keystroke the panel handles, so it only
    /// bites when the switcher has genuinely been abandoned — walked away from, or opened by accident
    /// and forgotten. It is *not* the bound on keyboard capture; `stickyCeilingTimer` is.
    ///
    /// A bare timestamp write: the timer that reads it is started once per sticky session in
    /// `startStickyGuards`. This is on the key path, where the rule is that nothing but cheap
    /// in-memory state changes hands.
    private func resetStickyIdle() {
        guard isSticky else { return }
        lastStickyActivity = Date()
    }

    private func watchdogTick() {
        // A sticky session has no modifier to poll, so the release this looks for is meaningless —
        // acting on it quick-switches out of a session the user asked to stay open. `flagsChanged`
        // already carries this guard; the watchdog is the other half and was missing it, which made
        // sticky mode silently do nothing whenever a show-delay let the watchdog start first. Neither
        // `open` nor `showWith` starts the poll for a sticky session any more, so this is now the
        // backstop rather than the fix — a session that turns sticky under a running timer stops it
        // in `showWith`, and this makes the window between the two harmless.
        guard !staysOpenOnRelease else { return }
        guard isVisible || armed || pendingSameApp else {
            stopWatchdog()
            return
        }
        // `.combinedSessionState` is the post-tap view of what is physically held, so it stays
        // right even when the event that would have told us never reached our callback.
        guard !stillHeld(CGEventSource.flagsState(.combinedSessionState), activeHeld) else { return }
        Log.tap.error("watchdog: trigger released with no flagsChanged; ending session")
        releaseTrigger()
    }

    /// Switches straight to the numbered tile rather than just moving the highlight — the number
    /// is a shortcut, and waiting for ⌘ to come up would make it slower than the arrow keys.
    ///
    /// A digit past the end of the list is still swallowed. Letting it through would fire ⌘-7 in
    /// whatever app is behind the panel, which is a far worse outcome than doing nothing.
    private func jump(to number: Int) {
        let index = number - 1
        guard model.targets.indices.contains(index) else {
            Log.tap.notice("cmd-\(number): no such target (\(self.model.targets.count) shown)")
            return
        }
        model.selection = index
        // The id rather than the title: titles are deliberately left redacted (see `Log`), and
        // a line reading "cmd-4: -> <private>" said nothing the commit line after it did not.
        Log.tap.notice("cmd-\(number): -> \(self.model.targets[index].id, privacy: .public)")
        commit(.named)
    }

    /// Dismiss only when nothing is left at all (a query matching nothing keeps the panel up),
    /// otherwise relayout.
    private func finishListMutation() {
        if !model.hasAnyTarget {
            // Worth a line: the session opened with a list, so something emptied it underneath the
            // user. That is a legitimate outcome (the last window closed) and also what a failed
            // window-list read used to look like, which made the panel appear to vanish on its own.
            Log.targets.notice("refresh emptied the list under an open session; dismissing")
            cancel()
        } else {
            beginThumbnails()
            // An identical list has the size it already has; only the follow-ups are owed, for a
            // highlight the merge may have moved.
            scheduleLayout(selectionOnly: laidOutList == listShape())
        }
    }

    /// Starts (or extends) thumbnail capture for the current list, and republishes what has landed.
    ///
    /// Nothing waits on this: the panel is already on screen drawing icons, and each tile swaps to
    /// its capture when that capture arrives. A no-op unless the feature is on and the mode is
    /// window mode — an app tile has no single window to photograph.
    private func beginThumbnails() {
        guard thumbnails.isEnabled, model.mode == .windows else { return }
        if thumbnailSubscription == nil {
            thumbnailSubscription = thumbnails.$images
                .sink { [weak self] images in self?.model.thumbnails = images }
        }
        // The tile's icon square in pixels, at the sharpest display's scale so a panel on the
        // Retina screen is never upscaled. A thumbnail is drawn no taller than that square.
        let scale = NSScreen.screens.map(\.backingScaleFactor).max() ?? 2
        thumbnails.begin(
            for: model.targets, maxHeight: (model.metrics.windowIconSize * scale).rounded(.up))
    }

    // MARK: - In-switcher window actions

    /// Dispatches a bound window action to its handler. A not-running favourite (launch tile) has no
    /// window or process to act on — and every such tile shares the -1 pid sentinel, so letting an
    /// action through would hit *all* of them (or, for hide-others, hide the entire session).
    private func perform(_ action: SwitcherAction) {
        guard model.selected?.isLaunchable == false else { return }
        // Off the tap callback: every one of these reaches Accessibility or NSWorkspace, and
        // `hideOthers` walks the whole running-application list. See the type's doc comment.
        //
        // A run-loop hop rather than the usual dispatch one, because quit and force-quit may put up
        // `confirmThenExecute`'s modal from inside it, and a modal inside a main-queue block
        // freezes the main queue while the tap keeps firing — see `MainRunLoop`.
        MainRunLoop.perform { [weak self] in
            guard let self, self.isVisible else { return }
            guard !self.confirmsDestructiveActions || !action.isDestructive else {
                self.confirmThenExecute(action)
                return
            }
            self.execute(action)
        }
    }

    /// The targets a set-capable action acts on: the marked set when one exists, else the
    /// highlighted tile alone — see `SwitcherAction` cases excluded from this by `execute`, which
    /// call their single-target handler directly instead of going through this resolver.
    private func actionTargets() -> [SwitchTarget] {
        let marked = model.markedTargets
        if !marked.isEmpty { return marked }
        return model.selected.map { [$0] } ?? []
    }

    /// Asks before quitting. The panel is torn down first: it sits above every other window at a
    /// level an `NSAlert` cannot clear, so the sheet would otherwise open *behind* the switcher with
    /// the keyboard still swallowed by the tap — an app that appears wedged.
    ///
    /// The target is captured before the dismissal, since dismissing clears the selection.
    private func confirmThenExecute(_ action: SwitcherAction) {
        let targets = actionTargets()
        guard !targets.isEmpty else { return }
        cancel()
        let alert = NSAlert()
        alert.alertStyle = .warning
        let verb = action == .forceQuit ? "Force-quit" : "Quit"
        if targets.count > 1 {
            // One confirmation for the whole marked set, naming the count rather than every app —
            // a dialog listing three to nine names is a wall of text nobody actually reads before
            // clicking through it.
            alert.messageText = "\(verb) \(targets.count) apps?"
            alert.informativeText =
                action == .forceQuit
                ? "Each will be terminated immediately. Unsaved changes in any of their windows are "
                    + "lost."
                : "Every window each has open will close. Unsaved changes may be lost."
        } else {
            let name = targets[0].appName
            alert.messageText = "\(verb) \(name)?"
            alert.informativeText =
                action == .forceQuit
                ? "\(name) will be terminated immediately. Unsaved changes in every one of its "
                    + "windows are lost."
                : "Every window \(name) has open will close. Unsaved changes may be lost."
        }
        alert.addButton(withTitle: action == .forceQuit ? "Force Quit" : "Quit")
        alert.addButton(withTitle: "Cancel")
        // Activation is taken to put the alert in front and handed straight back, which is the only
        // place in this app that borrows it for a chord rather than for the settings window.
        //
        // Cmd-Tab is `.accessory` and normally never becomes frontmost — the switcher panel is
        // non-activating precisely so that it does not, since being frontmost is what makes *us*
        // the app a ⌘-Tab measures itself from and shifts every target along by one. That is the
        // effect the docs already record for the settings window being open, arriving here by
        // a different route: an alert cannot be shown without activating, and nothing gave the
        // activation back afterwards, so confirming a quit left the user frontmost in an app with
        // no windows.
        //
        // Conditional on where we started, so the settings window — which legitimately holds
        // activation, and from which the switcher can still be opened — is not sent behind by a
        // chord the user pressed while looking at it.
        let wasActive = NSApp.isActive
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if !wasActive { NSApp.deactivate() }
        guard response == .alertFirstButtonReturn else { return }
        // The panel is already down, so this acts on the captured targets rather than the selection.
        for target in targets {
            if action == .forceQuit { target.forceQuitApp() } else { target.quitApp() }
        }
        Log.tap.notice(
            "execute \(action.rawValue, privacy: .public) on \(targets.count, privacy: .public) target(s) (confirmed)")
    }

    private func execute(_ action: SwitcherAction) {
        // pid, not title: titles carry document names, mail subjects and URLs, and `.public` would
        // persist them in the unified log for anything that can run `log show` to read.
        Log.tap.notice(
            "execute \(action.rawValue, privacy: .public) on pid \(self.model.selected?.pid ?? -1, privacy: .public)")
        switch action {
        case .quit: quitTargets(actionTargets())
        case .forceQuit: forceQuitTargets(actionTargets())
        case .close: closeTargets(actionTargets())
        case .hide: hideTargets(actionTargets())
        // Always single-target: hiding one app while keeping it up is a statement about *that*
        // app, and a marked set has no sensible reading of "these stay, everything else hides".
        case .hideOthers: hideOthers()
        case .minimize: minimizeTargets(actionTargets())
        // Zoom is the green button: there is no "maximize several windows at once" gesture on
        // macOS for this to echo, so it stays pinned to the highlighted tile regardless of marks.
        case .zoom: zoomSelected()
        case .moveDisplayPrev: moveSelectedWindow(acrossDisplays: -1)
        case .moveDisplayNext: moveSelectedWindow(acrossDisplays: 1)
        case .tileLeftHalf, .tileRightHalf, .tileTopHalf, .tileBottomHalf:
            guard let arrangement = action.arrangement else { return }
            tileSelectedWindow(arrangement)
        case .mark:
            model.toggleMark(at: model.selection)
            scheduleLayout()
        case .tileMarked: tileMarkedWindows()
        }
    }

    /// Quits every target in the set (the marked set, or the highlighted tile alone), then clears
    /// the marks and drops each from the list.
    private func quitTargets(_ targets: [SwitchTarget]) {
        guard !targets.isEmpty else { return }
        for target in targets { target.quitApp() }
        let pids = Set(targets.map(\.pid))
        model.remove { pids.contains($0.pid) }
        model.clearMarks()
        finishListMutation()
    }

    /// Force-terminates every target in the set.
    private func forceQuitTargets(_ targets: [SwitchTarget]) {
        guard !targets.isEmpty else { return }
        for target in targets { target.forceQuitApp() }
        let pids = Set(targets.map(\.pid))
        model.remove { pids.contains($0.pid) }
        model.clearMarks()
        finishListMutation()
    }

    /// Closes the highlighted window (window mode) or the frontmost window of the highlighted app
    /// (app mode), then drops it from the list without dismissing the switcher.
    ///
    /// Optimistic like `quitSelected`, and deliberately without a refresh: the close is an async AX
    /// call on another queue, so refreshing here can enumerate the window before it is gone and fold
    /// it straight back in.
    ///
    /// `clearsMarks` is false only for a tile's own close button, which acts on that tile and so
    /// has no business discarding a marked set it never touched — see `closeTile`.
    ///
    /// Tab tiles are refused — see `SwitchTarget.canClose` — and said so in the log, since a marked
    /// set can mix them with windows and only the windows close.
    private func closeTargets(_ targets: [SwitchTarget], clearsMarks: Bool = true) {
        let closable = targets.filter(\.canClose)
        if closable.count < targets.count {
            Log.tap.notice(
                "close: refused \(targets.count - closable.count, privacy: .public) tab tile(s)")
        }
        guard !closable.isEmpty else { return }
        for target in closable { target.closeWindow() }
        // Window mode: drop every tile that stood for a closed window. App mode: the app stays (it
        // may have other windows). By element as well as by id, so a tile of any kind that named
        // the same window goes with it — the id only ever matched the one tile that was closed.
        let closedIDs = Set(closable.filter { $0.windowElement != nil }.map(\.id))
        let closedWindows = closable.compactMap(\.windowElement)
        model.remove { tile in
            if closedIDs.contains(tile.id) { return true }
            guard let window = tile.windowElement else { return false }
            return closedWindows.contains { CFEqual($0, window) }
        }
        if clearsMarks { model.clearMarks() }
        finishListMutation()
    }

    /// Hides every target in the set and takes each (and any of its windows) out of the list.
    private func hideTargets(_ targets: [SwitchTarget]) {
        guard !targets.isEmpty else { return }
        for target in targets { target.hideApp() }
        let pids = Set(targets.map(\.pid))
        model.remove { pids.contains($0.pid) }
        model.clearMarks()
        finishListMutation()
    }

    /// Minimizes every target in the set. The tiles stay — a minimized window is still switchable —
    /// so this just clears the marks and relays out.
    private func minimizeTargets(_ targets: [SwitchTarget]) {
        guard !targets.isEmpty else { return }
        for target in targets { target.minimizeWindow() }
        model.clearMarks()
        scheduleLayout()
    }

    /// Zooms (maximize / restore) the selected window.
    private func zoomSelected() {
        model.selected?.zoomWindow()
    }

    /// Moves the selected window to the next/previous display, wrapping around.
    ///
    /// Visible areas, not full display frames: this is the same move the ⌃⌘⇧-arrow chords make, and
    /// they measure against `visibleAreas` too. Handed the full frames instead, a window sitting at
    /// the top of one display landed under the destination's menu bar — and the two paths disagreed
    /// by the menu bar and Dock insets, which is exactly the promise `WindowTiler.apply` documents
    /// they keep.
    /// `neverTile` is honoured here for the same reason `tileSelectedWindow` honours it: the chord
    /// this row mirrors refuses such apps before `.nextDisplay`, and the move now runs through
    /// `WindowTiler.apply`, which re-tiles a window still sitting where a tile left it — so this
    /// path skipping the check did not merely carry a protected window across, it resized it.
    private func moveSelectedWindow(acrossDisplays delta: Int) {
        guard let target = model.selected else { return }
        let id = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
        if id.map({ appRules[$0]?.neverTile == true }) ?? false
            || CompiledTitleRule.matches(
                titleRules, bundleID: id, title: target.title, action: .neverTile) {
            Log.tap.notice("tiling: \(id ?? target.title, privacy: .public) is set to never tile")
            return
        }
        target.moveWindow(
            acrossDisplays: delta, visibleAreas: WindowTiler.visibleAreas(), gap: tiling.gap)
    }

    /// Tiles the highlighted window, through the same tiler as the global ⌃⌘-arrow chords: one
    /// restore point, one width cycle, one gap, so the two routes cannot drift apart.
    ///
    /// Deliberately *not* gated on `tiling.isEnabled`. That switch exists so the sizing chords are
    /// not claimed system-wide on an install that never asked for them; these keys are claimed from
    /// nobody, being live only while the panel is up and only with window actions switched on. A row
    /// under "Window actions" that did nothing because of a checkbox on the Windows tab is exactly
    /// the failure `WindowTilingBindings.arrangement(code:flags:)` already refuses to ship.
    ///
    /// `neverTile` is honoured, as it is on every other snap path — see `MouseWindowDrag.appRules`,
    /// which lists them. An app told never to be tiled is left alone from here too.
    private func tileSelectedWindow(_ arrangement: WindowArrangement) {
        guard let target = model.selected else { return }
        let id = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
        if id.map({ appRules[$0]?.neverTile == true }) ?? false
            || CompiledTitleRule.matches(
                titleRules, bundleID: id, title: target.title, action: .neverTile) {
            Log.tap.notice("tiling: \(id ?? target.title, privacy: .public) is set to never tile")
            return
        }
        target.tileWindow(
            arrangement, visibleAreas: WindowTiler.visibleAreas(),
            cycleWidths: tiling.cycleWidths, gap: tiling.gap)
    }

    /// Lays 2-4 marked *window* tiles side by side on the first marked tile's display — the
    /// leftHalf/rightHalf, thirds or quarters `WindowArrangement` cases already used by the halves
    /// chords, so gap and never-tile are honoured for free rather than reimplemented here.
    ///
    /// Anything outside that shape — 1, 5+ marked, or an app tile among them, which has no single
    /// window to place in a slot — is a silent no-op, the same tolerance a digit past the end of the
    /// list gets from `jump(to:)`: doing nothing is far cheaper than guessing what was meant.
    ///
    /// Each window is handed the *same* one-display area rather than its own current display, so
    /// `WindowTiler`'s home-display resolution (which otherwise measures where a window already
    /// sits) lands every one of them together — which is the entire point of tiling a set instead of
    /// tiling each window where `⌥T` happened to catch it.
    ///
    /// A target with no `displayIndex` on a machine with one display is on that display. The
    /// provider only resolves an index when there is more than one display to tell apart, so
    /// requiring one refused every set on every Mac without an external monitor. With several
    /// displays a missing index is a window that could not be placed, and that still refuses.
    private func tileMarkedWindows() {
        let marked = model.markedTargets
        let areas = WindowTiler.visibleAreas()
        guard let arrangement = MarkedTiling.arrangements(for: marked.count),
            marked.allSatisfy({ if case .window = $0.kind { true } else { false } }),
            let displayIndex = marked[0].displayIndex ?? (areas.count == 1 ? 0 : nil),
            areas.indices.contains(displayIndex)
        else {
            Log.tap.notice("tileMarked: refusing (\(marked.count, privacy: .public) marked)")
            return
        }
        let area = [areas[displayIndex]]
        for (target, slot) in zip(marked, arrangement) {
            let id = NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier
            if id.map({ appRules[$0]?.neverTile == true }) ?? false
                || CompiledTitleRule.matches(
                    titleRules, bundleID: id, title: target.title, action: .neverTile) {
                Log.tap.notice("tiling: \(id ?? target.title, privacy: .public) is set to never tile")
                continue
            }
            target.tileWindow(slot, visibleAreas: area, cycleWidths: false, gap: tiling.gap)
        }
        model.clearMarks()
        scheduleLayout()
    }

    /// Hides every other regular app, leaving the selected one (and Cmd-Tab) alone.
    private func hideOthers() {
        guard let keep = model.selected?.pid else { return }
        let mine = ProcessInfo.processInfo.processIdentifier
        for app in NSWorkspace.shared.runningApplications
        where app.activationPolicy == .regular
            && app.processIdentifier != keep && app.processIdentifier != mine {
            app.hide()
        }
    }

    /// A tile was clicked: select and commit it in one go.
    private func pick(_ index: Int) {
        guard isVisible, model.targets.indices.contains(index) else { return }
        model.selection = index
        commit(.named)
    }

    /// A tile's close button was clicked.
    ///
    /// Closes *that tile*, resolved at the click, and deliberately not through `perform(.close)`.
    /// ⌥W acts on `actionTargets()`, which is the marked set whenever there is one — right for a
    /// key, which is aimed at nothing in particular, and wrong for a button drawn on one tile: with
    /// two tiles marked, clicking a third tile's ✕ closed the two marked windows and left the one
    /// clicked open. What the two routes must agree on is still shared: `closeTargets` does the
    /// close and the list bookkeeping for both (leaving the marked set alone here, since this never
    /// acted on it), the launch-tile guard is repeated below, and the hop keeps the list from
    /// changing under the click that is still being dispatched.
    ///
    /// The selection is still moved, so the highlight sits where the list closes up around it.
    private func closeTile(_ index: Int) {
        guard isVisible, actionsEnabled, model.targets.indices.contains(index) else { return }
        let target = model.targets[index]
        // The model draws no ✕ on these (see `SwitcherModel.showsClose`); refused here as well so a
        // click that lands as the list changes under it cannot reach one.
        guard target.canClose else { return }
        model.selection = index
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isVisible else { return }
            // pid, not title, for the reason `execute` gives.
            Log.tap.notice("close button on pid \(target.pid, privacy: .public)")
            self.closeTargets([target], clearsMarks: false)
        }
    }

    /// A tile was clicked: a pick, or with ⌥ held a mark toggle — unless ⌥ is part of the trigger
    /// being held. The panel used to read ⌥ itself, so under ⌥-Tab every click carried it and none
    /// ever picked. The keyboard path subtracts `activeHeld` before reading a key's modifiers (see
    /// `extra` in `handleKeyDown`); this is the same subtraction for the mouse.
    ///
    /// Marking is an in-switcher action, so with those off an ⌥-click is an ordinary click. The
    /// gate used to sit only inside `toggleMarkedTile`, which made the click neither mark nor pick.
    private func clickedTile(_ index: Int, flags: NSEvent.ModifierFlags) {
        if actionsEnabled, Self.clickTogglesMark(flags: flags, held: activeHeld) {
            toggleMarkedTile(index)
        } else {
            pick(index)
        }
    }

    /// Whether a click's modifiers mean "mark" rather than "pick".
    static func clickTogglesMark(flags: NSEvent.ModifierFlags, held: CGEventFlags) -> Bool {
        flags.contains(.option) && !held.contains(.maskAlternate)
    }

    /// A tile was ⌥-clicked: toggle its mark, the mouse's way of doing what ⌥-Space does from the
    /// keyboard. Only reached with in-switcher actions on — `clickedTile` sends the click to a pick
    /// otherwise, since an ⌥-click with the feature off is an ordinary click's modifier going
    /// unnoticed, not a mark appearing unbidden.
    private func toggleMarkedTile(_ index: Int) {
        guard isVisible, model.targets.indices.contains(index) else { return }
        model.toggleMark(at: index)
        scheduleLayout()
    }

}
