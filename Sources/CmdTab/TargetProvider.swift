import AppKit
import ApplicationServices

/// Builds the switcher list and keeps it in most-recently-used order.
///
/// macOS exposes no MRU ordering, so we keep our own: seeded from the on-screen window
/// z-order at launch, then maintained from activation notifications.
///
/// Enumeration is cached. Every Accessibility call is IPC to another process, and the switcher
/// is driven from an event tap that must never stall, so `snapshot()` returns the cache
/// instantly and `refresh()` updates it off the main thread.
/// `@MainActor` states what was already true and previously only written down: every stored
/// property here is touched from the main thread, and the only work that leaves it is the `axQueue`
/// block, which is handed local copies and reaches back through `MainActor.assumeIsolated`. Under
/// Swift 5 that was a convention a new `DispatchQueue.async` could quietly break; now it is checked.
@MainActor
final class TargetProvider {
    // Every `static` below is `nonisolated`: they are pure helpers and Accessibility/CGS reads that
    // touch no instance state, and several are called from `axQueue` on purpose — keeping that work
    // off the main thread is the entire reason this class exists. Without the annotation the
    // `@MainActor` above would drag them onto the thread they were written to avoid.

    /// Cross-app order. See `RecencyList` for the two rules it enforces and why each matters.
    private var mru = RecencyList<pid_t>(limit: TargetProvider.mruLimit)
    /// Most-recently-focused window ids, newest first — the per-window analogue of `mru`.
    private var windowMRU = RecencyList<CGWindowID>(limit: TargetProvider.mruLimit)
    private var cache: [SwitchTarget] = []
    private let axQueue = DispatchQueue(label: "com.cmdtab.accessibility", qos: .userInteractive)

    /// How tiles are ordered. Recently-used keeps the MRU list; alphabetical ignores it.
    var sortOrder: SortOrder = .recentlyUsed

    /// Read the Dock for notification badges during refresh. Off skips the Accessibility walk
    /// entirely rather than merely hiding the result.
    var notificationBadges: Bool = true

    /// Bundle identifiers the user has excluded. Also keeps their windows out of the same-app cycle.
    var excludedBundleIDs: Set<String> = []

    /// Hide apps that own no on-screen window. Only meaningful in app mode — a window list has no
    /// empty apps in it to hide.
    var hideEmptyApps: Bool = false

    /// Whether a refresh builds one target per app or one per window.
    var mode: SwitcherMode = .apps

    /// Whether a window list keeps each app's windows together.
    ///
    /// On is what `windowTargets` has always done, because it walks the sorted *app* list and emits
    /// each app's windows in a run. Off flattens that: every window is ranked against every other by
    /// the per-window recency list, so the tile after the current one is the window you were last in
    /// even when it belongs to another app. Only that ranking changes — nothing is added to or
    /// removed from the list either way.
    var groupWindowsByApp: Bool = true

    /// Per-app overrides. Only apps the user has given a rule appear here.
    var appRules: [String: AppRule] = [:]

    /// Per-window rules, compiled once when the store's list changes rather than once per window
    /// per refresh. Unioned with `appRules` everywhere the latter answers "hide", "expand", or
    /// "never tile" — see `CompiledTitleRule.matches`.
    var titleRules: [CompiledTitleRule] = []

    /// Favourited apps, in the user's order. Any that aren't running are shown as launchable tiles.
    var favoriteBundleIDs: [String] = [] {
        didSet { appInfoCache = appInfoCache.filter { favoriteBundleIDs.contains($0.key) } }
    }

    /// Give the favourites the first slots of the app list, in the user's order: the running ones,
    /// then the ones that are only launchable. A favourite is then in the same place every time
    /// bar the apps you have opened or quit since, and is reachable by its number. Off leaves them
    /// to the sort, with the ones that aren't running appended at the end.
    ///
    /// App mode only. A window list has as many tiles per app as the app has windows, so no app can
    /// hold a slot in it.
    var pinFavoritesFirst: Bool = true

    /// Whether a refresh actually hoists the favourites. Never under `.byDesktop`: a pinned block
    /// puts the favourites ahead of the Desktop order that sort exists to show, and the result reads
    /// as no order at all. `tapIndex` keys off the same answer so a plain tap and the list agree.
    private var pinsFavoritesFirst: Bool {
        pinFavoritesFirst && mode == .apps && !favoriteBundleIDs.isEmpty && sortOrder != .byDesktop
    }

    /// Resolved metadata for launchable favourites, keyed by bundle id.
    ///
    /// `FavoritesStore.appInfo` is a LaunchServices lookup plus two disk reads (display name, icon),
    /// and it runs on the main thread for every favourite on every refresh — even though the answer
    /// only changes when the app is moved, updated or uninstalled. `stamp` is `bundleStamp` read
    /// when the entry was resolved; `uncheckedLaunchFavorites` re-stats it each pass and re-resolves
    /// on any difference, so an updated favourite's icon (and display name) change without this
    /// process restarting. Bounded by the favourites list, which the `didSet` above prunes it
    /// back to.
    private var appInfoCache: [String: (url: URL, name: String, icon: NSImage, stamp: Date?)] = [:]

    /// Icons for the *running* apps, keyed by bundle id.
    ///
    /// `NSRunningApplication.icon` is not the property read it looks like. Sampled on the shipping
    /// build it goes `NSWorkspace.iconForFile:` → IconServices → `NSURL.bookmarkDataWithOptions:`,
    /// which opens the quarantine database — and it does it again on every pass, one app at a time,
    /// on the thread that services the event tap. A day of the system log holds 1,662
    /// `CFURLCreateBookmarkData` activities from this process and every one of them is on the main
    /// thread. Half the cost of the enumeration was re-answering a question whose answer only
    /// changes when an app is replaced on disk.
    ///
    /// Keyed by bundle id rather than pid: two instances of one app share an icon, and a bundle id
    /// cannot be recycled onto a different app the way a pid can. Each entry carries `bundleStamp`
    /// read when the icon was faulted, and a pass that stats a different date re-reads the icon —
    /// so an app updated in place shows its new artwork on the next refresh rather than keeping
    /// the old one until it is relaunched, the same check `appInfoCache` above makes. One `stat`
    /// per app per pass buys that, against the icon fault documented above that staying cached
    /// saves.
    ///
    /// Pruned to what the pass actually saw rather than emptied from the terminate notification.
    /// The enumeration *is* the list of what is running, so a prune against it cannot miss a quit,
    /// and the cache can never outgrow the app list.
    private var iconCache: [String: (icon: NSImage, stamp: Date?)] = [:]

    /// Window titles, keyed by `CGWindowID`, with the refresh they're still good through.
    ///
    /// `AX.copyString(_:kAXTitleAttribute)` is IPC to the owning app, once per window, on every
    /// refresh — the single biggest recurring cost in `windowTargets`, since almost every refresh
    /// re-asks a question whose answer hasn't changed. There's no per-window "title changed"
    /// notification to invalidate on, so a short TTL stands in: it bounds a stale tab title or
    /// document rename to a few seconds rather than leaving it wrong until the window closes.
    /// Pruned to the ids `windowTargets` actually saw each pass, the same way `iconCache` is.
    private var titleCache: [CGWindowID: (title: String, expiry: Date)] = [:]
    private nonisolated static let titleCacheTTL: TimeInterval = 2

    /// The Dock badges the last pass that read them found, reused by every pass nobody is waiting
    /// on — see `performRefresh`.
    private var badges: [String: String] = [:]

    /// Upper bound on both MRU lists.
    ///
    /// Nothing past the switcher's own list length affects ordering, so the tail is dead weight —
    /// and without a cap `windowMRU` grows by one entry for every window ever focused and never
    /// sheds any, because a closed window posts no notification. On a machine left up for weeks that
    /// turned every activation into an O(n) scan over thousands of stale ids.
    private static let mruLimit = 256

    init() {
        // Seeded in reverse: `touch` prepends, so replaying the z-order back-to-front leaves the
        // frontmost app at the head where it belongs.
        for pid in Self.zOrderedPIDs().reversed() { mru.touch(pid) }
        let center = NSWorkspace.shared.notificationCenter
        for name: NSNotification.Name in [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didLaunchApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
            NSWorkspace.didHideApplicationNotification,
            NSWorkspace.didUnhideApplicationNotification,
        ] {
            center.addObserver(
                self, selector: #selector(workspaceChanged(_:)), name: name, object: nil)
        }
    }

    deinit { NSWorkspace.shared.notificationCenter.removeObserver(self) }

    @objc private func workspaceChanged(_ note: Notification) {
        let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        switch note.name {
        case NSWorkspace.didActivateApplicationNotification:
            if let pid = app?.processIdentifier {
                touch(pid)
                activationGeneration &+= 1
                touchFocusedWindow(of: pid, generation: activationGeneration)
            }
        case NSWorkspace.didTerminateApplicationNotification:
            // Drop the pid outright. Nothing else ever removed one, so the list only grew — see
            // `mruLimit`, which is the backstop rather than the fix.
            if let pid = app?.processIdentifier { mru.remove(pid) }
        default:
            break
        }
        MainLoopMonitor.marking("workspace change") { refresh() }
    }

    private func touch(_ pid: pid_t) {
        mru.touch(pid)
    }

    /// How many times to re-ask a just-launched app for its focused window, and how long to wait
    /// between tries.
    ///
    /// An app that activates on *launch* has no focused window to report yet: the process is up well
    /// before it has drawn, which is the same timing `LaunchArrangementWatcher` polls around. The
    /// read fails, and without a retry the window the user just opened never enters `windowMRU` —
    /// so window mode ranks it last (`Int.max`) and falls back to AX z-order until they switch away
    /// and back. Five seconds covers a cold launch; it costs nothing on the ordinary case, because
    /// an app that is already up answers on the first try and never reaches the retry at all.
    private nonisolated static let focusedWindowAttempts = 25
    private nonisolated static let focusedWindowRetryDelay: TimeInterval = 0.2

    /// How recently an app must have launched for "no focused window" to mean "has not drawn one
    /// yet" rather than "has none".
    ///
    /// Without this the poll is not confined to the launch it was written for. An app that is merely
    /// open with nothing on screen — Finder with every window closed is the standing example —
    /// answers nothing on every activation for as long as it runs, and each one would buy a
    /// five-second Accessibility poll on `axQueue`, the same serial queue a refresh and the same-app
    /// cycle run on. Generous, because it has to cover the whole poll plus however long the app took
    /// to get from process start to the activation that starts it.
    private nonisolated static let focusedWindowLaunchGrace: TimeInterval = 30

    /// Bumped on every activation. A poll carries the value it started under and stops as soon as a
    /// newer activation supersedes it.
    ///
    /// Two things, both of which the frontmost check alone got wrong. Re-activating the same app
    /// used to leave the running poll in place and start a second one beside it, so flipping between
    /// two window-less apps stacked chains on a serial queue. And the frontmost check happens before
    /// the Accessibility read, which can block for `AX.timeout` — long enough for the user to switch
    /// away and the new app to record its own window first, leaving the stale answer to land on top
    /// of it. The generation is checked again at the insert, which is the only place that matters.
    private var activationGeneration = 0

    /// Reports clicks between windows of the app already in front, which post no activation.
    private lazy var focusObserver = FocusedWindowObserver(queue: axQueue) { [weak self] pid in
        guard let self else { return }
        self.touchFocusedWindow(of: pid, generation: self.activationGeneration)
    }

    /// Follows the app in front at launch. It activated before this process was listening, so clicks
    /// between its windows went unrecorded until the first switch to another app.
    func followFrontmostApp() {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return }
        touchFocusedWindow(of: pid, generation: activationGeneration)
    }

    /// Records a window the switcher itself brought forward.
    ///
    /// A same-app pick fronts a window *within* the app that is already frontmost, so no activation
    /// fires, and `focusObserver` only hears of it if the app posts focus changes at all. Left
    /// unrecorded it is worse than not tracking anything: the single stale entry ranks 0 while every
    /// sibling ranks `Int.max`, so it stays pinned at index 0. A second tap of the same-app chord
    /// then re-selected the window already in front and the third window of an app was unreachable
    /// by tapping.
    ///
    /// No generation guard, unlike `touchFocusedWindow`: this is not a late answer to an
    /// asynchronous read, it is the switcher stating what it just did.
    func noteFocused(window id: CGWindowID) {
        windowMRU.touch(id)
    }

    /// Records `pid`'s focused window as most-recently-used, so window mode can order an app's
    /// windows by real recency rather than raw AX z-order. Called when an app activates and, through
    /// `focusObserver`, when the front app moves focus between its own windows.
    /// Runs the Accessibility read off the main thread — the same event-tap constraint as elsewhere.
    private func touchFocusedWindow(
        of pid: pid_t, generation: Int, remaining: Int = TargetProvider.focusedWindowAttempts
    ) {
        // Our own activation — opening Settings switches the policy to `.regular` and takes focus —
        // is not a window anyone can switch to: `switchableApps()` drops this process from the list,
        // so the id would sit at the head of `windowMRU` where nothing can ever match it. It also
        // keeps the read below aimed at another process, which is what makes it IPC and therefore
        // safe to run off the main thread at all.
        guard pid != ProcessInfo.processInfo.processIdentifier else { return focusObserver.stop() }
        // Ahead of the read, so a change between the two is reported rather than missed. Here and
        // not at the activation, so the retry below also covers an app too new to register with.
        focusObserver.follow(pid)
        axQueue.async { [weak self] in
            // Only a failure to read the attribute means "ask again". An app that answered with a
            // window whose `CGWindowID` will not resolve has given its final answer — that is the
            // documented Electron/Catalyst case in `windowID(matching:pid:)`, and it does not
            // improve with time. Retrying it would put a five-second poll on every activation of
            // the apps most likely to hit it.
            let (window, error) = AX.readElement(
                AX.application(pid), kAXFocusedWindowAttribute as String)
            guard let window else {
                self?.retryFocusedWindow(
                    of: pid, generation: generation, remaining: remaining, after: error)
                return
            }
            guard let id = Self.windowID(window) else { return }
            Log.targets.log(
                level: Log.traceLevel,
                "focused window: pid \(pid, privacy: .public) -> win \(id, privacy: .public) on try \(TargetProvider.focusedWindowAttempts - remaining + 1, privacy: .public)"
            )
            DispatchQueue.main.async {
                // `assumeIsolated` rather than a `Task`: this is already on the main thread, and a
                // `Task` hop would let a later activation's answer land first.
                MainActor.assumeIsolated {
                    // `windowMRU`'s head is meant to be the window in focus now, so an answer the
                    // user has already switched away from must not insert itself there — however
                    // long the read above took to come back.
                    guard let self, generation == self.activationGeneration,
                        id != self.windowMRU.entries.first
                    else { return }
                    self.windowMRU.touch(id)
                    // A quick tap picks from the cached list, so a list of windows has to be put
                    // back in order now rather than when the switcher next opens.
                    if self.cache.contains(where: { $0.windowID != nil }) { self.refresh() }
                }
            }
        }
    }

    /// Schedules another attempt at `pid`'s focused window, if one is still worth making.
    ///
    /// Three things have to hold. The failure has to be the retryable kind — see `isRetryable`. The
    /// app has to still be frontmost under the generation the poll started with, which ends it the
    /// moment attention moves on and covers an app quit mid-poll, since a dead pid is not frontmost
    /// either. And the app has to have launched recently enough for a missing window to be a window
    /// that has not arrived yet rather than one that does not exist — see `focusedWindowLaunchGrace`.
    /// `nonisolated` because it is called from `axQueue`. Nothing in it touches instance state:
    /// it consults two `nonisolated` statics, logs, and posts the next attempt to the main thread,
    /// where `assumeIsolated` re-enters the actor for the part that does.
    private nonisolated func retryFocusedWindow(
        of pid: pid_t, generation: Int, remaining: Int, after error: AXError
    ) {
        guard remaining > 1, Self.isRetryable(error) else {
            Log.targets.log(
                level: Log.traceLevel,
                "focused window: pid \(pid, privacy: .public) never reported one; giving up (AXError \(error.rawValue, privacy: .public))"
            )
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.focusedWindowRetryDelay) {
            [weak self] in
            MainActor.assumeIsolated {
                guard let self, generation == self.activationGeneration,
                    let app = NSWorkspace.shared.frontmostApplication,
                    app.processIdentifier == pid,
                    Self.isJustLaunched(app)
                else { return }
                self.touchFocusedWindow(of: pid, generation: generation, remaining: remaining - 1)
            }
        }
    }

    /// Whether a failed read is worth repeating.
    ///
    /// `.apiDisabled` is Accessibility switched off for *us*, not a slow app: this provider observes
    /// activations from the moment it is constructed, which is before `AppDelegate` has even checked
    /// trust, so an ungranted user would otherwise buy a five-second poll behind every app switch on
    /// the machine for as long as they left the prompt unanswered. `.notImplemented` is an app that
    /// does not answer the Accessibility API at all. Neither changes inside five seconds.
    private nonisolated static func isRetryable(_ error: AXError) -> Bool {
        switch error {
        case .apiDisabled, .notImplemented: return false
        default: return true
        }
    }

    /// Whether `app` is new enough that a missing focused window is a launch still in progress.
    ///
    /// An unknown launch date is treated as recent: the date is missing rarely and only for
    /// processes that could not be read, and losing the retry there would quietly reintroduce the
    /// ordering bug it exists to fix. The bounded attempt count is the backstop.
    private nonisolated static func isJustLaunched(_ app: NSRunningApplication) -> Bool {
        guard let launched = app.launchDate else { return true }
        return Date().timeIntervalSince(launched) < focusedWindowLaunchGrace
    }

    /// Whatever we last computed. Never blocks.
    func snapshot() -> [SwitchTarget] { cache }

    // MARK: - Refresh

    /// How long a refresh request waits for others to join it.
    ///
    /// `refresh()` is called from every workspace notification and from several settings setters,
    /// and its prelude runs on the main thread — the same thread that services the event tap, where
    /// a stall costs the user every keystroke on the machine. Bursts are routine: `hideOthers`
    /// posts one notification per app hidden, and an unstepped settings slider posts one per drag
    /// tick. Each used to mean a full enumeration, piling onto a serial queue behind a Dock walk
    /// that can take the full Accessibility timeout. They now collapse into a single pass.
    private let coalesceWindow: TimeInterval = 0.15
    private var coalesceWork: DispatchWorkItem?
    /// Callers waiting on the next pass; all are answered with the same result.
    private var pendingHandlers: [@Sendable ([SwitchTarget]) -> Void] = []
    /// A pass is on the queue. Never enqueue a second — the queue is serial, so it would only
    /// deepen the backlog the coalescing above exists to prevent.
    private var isRefreshing = false
    /// A request arrived while a pass was in flight; run one more once it lands.
    private var wantsAnotherRefresh = false

    /// Recomputes the list off-thread, then hands the result back on main. Coalesced — see
    /// `coalesceWindow`. `handler`, if given, fires when the next completed pass lands.
    func refresh(then handler: ((@Sendable ([SwitchTarget]) -> Void))? = nil) {
        if let handler { pendingHandlers.append(handler) }
        guard coalesceWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.coalesceWork = nil
            self.performRefresh()
        }
        coalesceWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + coalesceWindow, execute: work)
    }

    private func performRefresh() {
        // Already running: follow it with one more rather than stacking a second enumeration behind
        // it. `pendingHandlers` is deliberately left alone — the follow-up pass answers them.
        guard !isRefreshing else {
            wantsAnotherRefresh = true
            return
        }
        isRefreshing = true
        let handlers = pendingHandlers
        pendingHandlers = []

        let sortOrder = self.sortOrder
        let hideEmptyApps = self.hideEmptyApps
        let wantsBadges = self.notificationBadges
        // The Dock is walked only on a pass someone is waiting for. A handler is registered by a
        // session about to draw the list — `showWith`'s fold-in, the warm-up at start, a display
        // change under an open panel — and those are the only passes whose badges anyone sees. The
        // bare refresh every activation, launch, quit, hide and unhide posts was paying a walk of
        // the Dock's whole Accessibility tree (55 calls for 53 items, 1-2ms warm, 9ms cold) for a
        // decoration nobody was looking at; it keeps the last badges read instead.
        let readsBadges = wantsBadges && !handlers.isEmpty
        let lastBadges = wantsBadges ? badges : [:]
        let mode = self.mode
        // The app list is walked on `axQueue` below, not here: 85-odd `activationPolicy` reads and a
        // first-time icon fault per app were 3-9ms of main thread on every refresh. These are the
        // copies that walk needs.
        let excluded = excludedBundleIDs
        let icons = iconCache
        let order = mru.entries
        // Both read on the main thread, like everything else in this prelude: the window builder
        // needs them and they are only used when the mode asks for windows.
        let windowMRU = self.windowMRU.entries
        let grouped = self.groupWindowsByApp
        let rules = self.appRules
        let titleRules = self.titleRules
        // Apps the user has asked to always see window-by-window, even in app mode.
        let hasExpandRules = mode == .apps && rules.values.contains { $0.expandWindows }
        let hasExpandTitleRules = mode == .apps && titleRules.contains { $0.action == .expand }
        // Any rule that could expand an app, rather than whether one is running: the app list is
        // not known yet on this thread, and a display list is only ever read with two displays.
        let needsFrames = mode == .windows || hasExpandRules || hasExpandTitleRules
        let screenFrames = needsFrames && NSScreen.screens.count > 1 ? Self.screenCGFrames() : []
        // Favourites that aren't running, resolved here on the main thread (NSWorkspace).
        let launchTargets = launchFavorites()
        let titleCache = self.titleCache
        // Pinning has to put each favourite's tiles where the favourite sits, and a tile knows its
        // pid but not its bundle id — so the mapping is carried over from the app list.
        let pinning = pinsFavoritesFirst
        let favoriteOrder = pinning ? favoriteBundleIDs : []

        axQueue.async { [weak self] in
            // The work the tap callback is kept away from. Paired with the `tap` signpost, this is
            // what makes the separation visible in a trace: a refresh interval overlapping a tap
            // interval is the design working, one *inside* it is the bug this arrangement exists to
            // prevent.
            let refresh = Signpost.targets.beginInterval(
                "refresh", id: Signpost.targets.makeSignpostID())

            // On the background queue: reading the Dock is Accessibility IPC to another process.
            let badges = readsBadges ? DockBadges.current() : lastBadges
            let (apps, prunedIcons) = Self.enumerateApps(
                excluded: excluded, rules: rules, iconCache: icons)
            let expandingByRule = mode == .apps
                ? apps.filter { $0.bundleID.map { rules[$0]?.expandWindows == true } ?? false }
                : []
            let bundleIDsByPID = pinning
                ? Dictionary(
                    apps.compactMap { app in app.bundleID.map { (app.pid, $0) } },
                    uniquingKeysWith: { first, _ in first })
                : [:]
            var targets: [SwitchTarget]
            var freshTitles = titleCache
            // Widened here, off the main thread, by any app owning a window a title rule marks
            // `.expand`: that rule is about one window, but the splice below (same as
            // `expandWindows`) can only add or remove a whole app's tile, so a matching window
            // takes its whole app with it into the per-window list.
            var expanding = expandingByRule
            // Titles this walk read or reused, put back after the splice below — which prunes the
            // cache to the windows of the apps it expanded, and would otherwise throw away every
            // title read here for an app that stayed a single tile, to be read again next pass.
            var walkedTitles: [CGWindowID: (title: String, expiry: Date)] = [:]
            if hasExpandTitleRules {
                let alreadyExpanding = Set(expanding.map(\.pid))
                let now = Date()
                // Only the apps a rule could expand. Every app's windows used to be walked on every
                // app-mode refresh the moment any `.expand` rule existed, for rules that almost
                // always name one app — a per-window Accessibility read across the whole machine,
                // every activation, to answer a question about one bundle.
                for app in apps
                where !alreadyExpanding.contains(app.pid)
                    && Self.mayExpand(titleRules, bundleID: app.bundleID)
                {
                    for window in AX.windows(of: AX.application(app.pid)) {
                        let wid = Self.windowID(window)
                        let title: String
                        if let wid, let cached = freshTitles[wid], cached.expiry > now {
                            title = cached.title
                            walkedTitles[wid] = cached
                        } else {
                            title = AX.copyString(window, kAXTitleAttribute) ?? ""
                            if let wid {
                                let entry = (
                                    title: title,
                                    expiry: now.addingTimeInterval(Self.titleCacheTTL))
                                freshTitles[wid] = entry
                                walkedTitles[wid] = entry
                            }
                        }
                        // The title first: the rule is a local regex, and the switchable test is
                        // up to four round trips, worth paying only for a window that matched.
                        guard
                            CompiledTitleRule.matches(
                                titleRules, bundleID: app.bundleID, title: title, action: .expand),
                            AX.isSwitchableWindow(window)
                        else { continue }
                        expanding.append(app)
                        break
                    }
                }
            }
            switch mode {
            case .apps:
                targets = Self.appTargets(
                    apps, order: order, sortOrder: sortOrder, badges: badges)
                // Windows on ANY Space, so a fullscreen app (which lives on its own Space) still
                // counts as non-empty rather than being dropped. A nil answer is a window-server
                // reading that failed, not a machine with no windows on it — filtering against it
                // would remove every app there is, and an empty refresh landing under an open
                // switcher dismisses the session outright (`finishListMutation`). Leaving the list
                // unfiltered for one pass shows at worst a few empty apps; the alternative is the
                // panel vanishing a moment after it opened.
                //
                // A hidden app stays whatever it owns. Its windows are ordered out, and while the
                // size test in `windowOwningPIDs` would usually vouch for them, that is not measured
                // — and dropping a hidden app drops the one tile a ⌘-H user comes to ⌘-Tab back to.
                if hideEmptyApps, let owning = Self.windowOwningPIDs() {
                    targets.removeAll { !$0.isHidden && !owning.contains($0.pid) }
                }
                // Splice each expanded app's windows in where its single tile was, so the list keeps
                // the order the sort produced rather than gathering them at one end.
                if !expanding.isEmpty {
                    let built = Self.windowTargets(
                        expanding, order: order, sortOrder: sortOrder,
                        windowMRU: windowMRU, screenFrames: screenFrames, badges: badges,
                        titleCache: freshTitles, titleRules: titleRules)
                    freshTitles = built.titleCache
                    let windows = Self.withSpaceBadges(built.targets)
                    let byPID = Dictionary(grouping: windows, by: \.pid)
                    targets = targets.flatMap { target -> [SwitchTarget] in
                        // An expanded app with no windows keeps its app tile: dropping it would make
                        // the app vanish from the switcher entirely, which the rule never promised.
                        guard let replacement = byPID[target.pid], !replacement.isEmpty else {
                            return [target]
                        }
                        return replacement
                    }
                }
            case .windows:
                // The same walk the same-app cycle does, over every switchable app rather than one.
                // `hideEmptyApps` is skipped: an app with no windows contributes no tiles here
                // anyway, so it has nothing left to hide.
                let built = Self.windowTargets(
                    apps, order: order, sortOrder: sortOrder,
                    windowMRU: windowMRU, screenFrames: screenFrames, badges: badges,
                    grouped: grouped, titleCache: freshTitles, titleRules: titleRules)
                freshTitles = built.titleCache
                targets = Self.withSpaceBadges(built.targets)
            }
            freshTitles.merge(walkedTitles) { current, _ in current }
            // Expired entries go here, in every mode. `windowTargets` prunes to the windows it saw,
            // but in app mode it only runs for an app something expanded — so with an `.expand`
            // rule that matched nothing, the cache kept a title for every window ever walked, for
            // the life of the process.
            let cutoff = Date()
            freshTitles = freshTitles.filter { $0.value.expiry > cutoff }
            if pinning {
                // The favourites take the front of the list, each running one bringing its own
                // tiles with it and each one that isn't running contributing its launch tile, so
                // the block reads the same either way.
                targets = Self.pinningFavorites(
                    targets, order: favoriteOrder, bundleIDs: bundleIDsByPID,
                    launchTiles: Dictionary(launchTargets, uniquingKeysWith: { first, _ in first }))
            } else {
                // Launchable favourites go last otherwise. A favourite has no windows to list, but
                // it was starred precisely so it stays reachable — dropping it in window mode would
                // make a user's pin vanish on a setting they changed for an unrelated reason.
                targets += launchTargets.map(\.1)
            }
            // Ended before the hop back, so the interval is the enumeration itself rather than the
            // enumeration plus however long the main thread took to get round to us. The count is
            // the scaling factor: a refresh is per-app Accessibility IPC, so "slow" and "a lot of
            // windows open" are the same reading and the trace should say which.
            Signpost.targets.endInterval("refresh", refresh, "targets=\(targets.count)")
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.cache = targets
                    self.titleCache = freshTitles
                    self.badges = badges
                    self.iconCache = prunedIcons
                    self.isRefreshing = false
                    handlers.forEach { $0(targets) }
                    if self.wantsAnotherRefresh {
                        self.wantsAnotherRefresh = false
                        self.refresh()
                    }
                }
            }
        }
    }

    /// The frontmost app's windows, for the same-app cycle. Independent of the switcher's global
    /// mode: this shows one app's windows whether the switcher is normally in app or window mode.
    ///
    /// Deliberately not cached like `snapshot()`. The cache exists so the trigger can draw the panel
    /// without waiting; this trigger is rarer, and keeping a second list warm would mean running the
    /// per-window Accessibility walk on every refresh for a feature most sessions never use.
    /// `sortOrder` overrides the store-fed value for this one fetch — a scoped trigger's preset.
    /// A parameter rather than a temporary write to the stored property, so the global list's
    /// next rebuild never sees a session's borrowed value.
    func frontAppWindowTargets(
        sortOrder: SortOrder? = nil, then handler: @escaping @Sendable ([SwitchTarget]) -> Void
    ) {
        // Hops off the caller's turn before touching anything. The callers are the same-app
        // hotkey and the front-app scoped trigger, both handled inside the CGEventTap callback,
        // and the prelude below is not
        // cheap: `switchableApps()` enumerates every running application and faults in each one's
        // icon. Run inline that is the same overrun hazard `showWith` moves `provider.refresh` off
        // the callback to avoid — and an overrun costs the user every keystroke on the machine.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return handler([]) }
                self.collectFrontAppWindowTargets(sortOrder: sortOrder, then: handler)
            }
        }
    }

    /// Every switchable app's windows, for a scoped trigger.
    ///
    /// Uncached for the same reason `frontAppWindowTargets` is: this is the per-window Accessibility
    /// walk, and keeping a second list warm would mean paying it on every refresh for a feature most
    /// sessions never use. Hops off the caller's turn first — the caller is the event-tap callback.
    /// `sortOrder` and `groupWindowsByApp` override the store-fed values for this one fetch — a
    /// scoped trigger's presets. Parameters rather than temporary writes to the stored
    /// properties, so the global list's next rebuild never sees a session's borrowed values.
    func allWindowTargets(
        sortOrder sortOverride: SortOrder? = nil, groupWindowsByApp groupOverride: Bool? = nil,
        then handler: @escaping @Sendable ([SwitchTarget]) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return handler([]) }
                let apps = self.switchableApps()
                let sortOrder = sortOverride ?? self.sortOrder
                let order = self.mru.entries
                let windowMRU = self.windowMRU.entries
                let grouped = groupOverride ?? self.groupWindowsByApp
                // Guarded on the screen count like the other two builders: `displayIndex` is only
                // meant to be set with more than one display, and that nil is what suppresses the
                // badge. Unguarded, one display returned a one-element array and every window
                // resolved to index 0 — a "1" on every tile in a scoped session, on a machine
                // where the main switcher shows none.
                let screenFrames = NSScreen.screens.count > 1 ? Self.screenCGFrames() : []
                let titleCache = self.titleCache
                let titleRules = self.titleRules

                self.axQueue.async {
                    let built = Self.windowTargets(
                        apps, order: order, sortOrder: sortOrder,
                        windowMRU: windowMRU, screenFrames: screenFrames, grouped: grouped,
                        titleCache: titleCache, titleRules: titleRules)
                    let badged = Self.withSpaceBadges(built.targets)
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { self.titleCache = built.titleCache }
                        handler(badged)
                    }
                }
            }
        }
    }

    /// One tile per tab of the frontmost window of every switchable app that has one, for the
    /// `.tabs` scoped trigger. Active tab first within each app, apps in most-recently-used order.
    ///
    /// MRU rather than `switchableApps()`'s own order, which is launch order, and the difference is
    /// the budget: `TabEnumeration.enumerate` walks the apps in the order given and stops when the
    /// time runs out, so whichever apps come first are the ones that get tiles. In launch order
    /// that was Finder, first every time and with a tree wide enough to spend the whole budget
    /// alone. In MRU order the apps the user was just in are walked first.
    ///
    /// Uncached and gathered only on demand, like `allWindowTargets`: the walk is
    /// `TabEnumeration.enumerate`, one Accessibility round trip per app plus a depth-bounded search
    /// inside each, and almost no session ever opens this scope. `TabEnumeration.enumerationBudget`
    /// bounds the walk itself; hopping off the caller's turn first keeps the (cheap, main-thread)
    /// app enumeration off the event-tap callback the same way the other scoped fetches do.
    func tabTargets(then handler: @escaping @Sendable ([SwitchTarget]) -> Void) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return handler([]) }
                let apps = Self.sorted(
                    self.switchableApps(), by: self.mru.entries, sortOrder: .recentlyUsed)
                self.axQueue.async {
                    let deadline = DispatchTime.now() + TabEnumeration.enumerationBudget
                    let refs = TabEnumeration.enumerate(pids: apps.map(\.pid), deadline: deadline)
                    let byPID = Dictionary(
                        apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
                    let targets = Self.tabTargets(refs, apps: byPID)
                    DispatchQueue.main.async { handler(targets) }
                }
            }
        }
    }

    /// Builds one tile per discovered tab. An app that vanished from `apps` between the two reads
    /// (quit mid-walk) contributes no tile rather than one with no name or icon.
    private nonisolated static func tabTargets(
        _ refs: [TabEnumeration.TabRef], apps: [pid_t: AppInfo]
    ) -> [SwitchTarget] {
        refs.enumerated().compactMap { index, ref in
            guard let app = apps[ref.pid] else { return nil }
            return SwitchTarget(
                id: "tab:\(ref.pid):\(index)",
                kind: .tab(ref),
                title: ref.title.isEmpty ? app.name : ref.title,
                appName: app.name,
                icon: app.icon,
                isMinimized: false,
                isHidden: app.isHidden,
                bundleID: app.bundleID)
        }
    }

    private func collectFrontAppWindowTargets(
        sortOrder sortOverride: SortOrder?,
        then handler: @escaping @Sendable ([SwitchTarget]) -> Void
    ) {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier,
            let app = switchableApps().first(where: { $0.pid == pid })
        else { return handler([]) }

        let sortOrder = sortOverride ?? self.sortOrder
        let windowMRU = self.windowMRU.entries
        let screenFrames = NSScreen.screens.count > 1 ? Self.screenCGFrames() : []
        let titleCache = self.titleCache
        let titleRules = self.titleRules

        axQueue.async {
            let built = Self.windowTargets(
                [app], order: [pid], sortOrder: sortOrder,
                windowMRU: windowMRU, screenFrames: screenFrames, titleCache: titleCache,
                titleRules: titleRules)
            // Badged here, not in the hop below: `SpaceMover.placement` is a CGS round trip, and
            // evaluating it inside the `main.async` body put that IPC on the thread that services
            // the event tap.
            let badged = Self.withSpaceBadges(built.targets)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.titleCache = built.titleCache }
                handler(badged)
            }
        }
    }

    // MARK: - Window helpers

    /// The `CGWindowID` for an Accessibility window element, for the apps where
    /// `_AXUIElementGetWindow` returns 0 (Electron and Catalyst hosts, mainly).
    ///
    /// Matches on pid *and* frame, not "the app's frontmost window". An app-scoped guess moves
    /// whichever window happens to be in front — during a same-app cycle that is rarely the one
    /// selected, and under key-repeat it picks a different window each time, scattering several
    /// windows across Spaces instead of walking one.
    ///
    /// Deliberately no `.optionOnScreenOnly`: the entire point of a move-to-Space is that the window
    /// may be on a Space you are not currently looking at, which that flag excludes.
    nonisolated static func windowID(matching element: AXUIElement, pid: pid_t) -> CGWindowID? {
        guard let origin = AX.position(element), let size = AX.size(element) else { return nil }
        guard
            let info = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return nil }

        for window in info {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                window[kCGWindowOwnerPID as String] as? pid_t == pid,
                let raw = window[kCGWindowBounds as String] as? [String: CGFloat],
                let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary)
            else { continue }
            // AX position/size and CGWindowList bounds share a top-left origin space. A couple of
            // points of slack absorbs rounding rather than requiring exact equality.
            let tolerance: CGFloat = 2
            guard abs(bounds.origin.x - origin.x) < tolerance,
                abs(bounds.origin.y - origin.y) < tolerance,
                abs(bounds.width - size.width) < tolerance,
                abs(bounds.height - size.height) < tolerance
            else { continue }
            return window[kCGWindowNumber as String] as? CGWindowID
        }
        return nil
    }

    /// PIDs owning at least one window a user could switch to, wherever it is — on screen, on
    /// another Desktop, or on a fullscreen app's own Space. Used by the "hide apps with no windows"
    /// filter.
    ///
    /// Not every layer-0 window, which is what this used to count and why the setting hid next to
    /// nothing. Measured: every regular app, a Finder with no window open among them, owns four
    /// full-width 39pt menu-bar backing windows at y=0, plus 64×64 and 1×1 helper surfaces — see
    /// `SwitchTarget.placedFrontWindow` for the same phantoms. None of them is on screen and none
    /// is placed on a Space.
    ///
    /// On screen or placed is not the whole of the test, though, because the Space query does not
    /// place every real window. Measured on this machine, 2026-09-26: Ghostty owned two real
    /// 2024×1258 windows at the same frame, neither on screen and neither minimized — its Window
    /// menu named both, unmarked — and the query placed one of them on Desktop 1 and the other on
    /// no Space at all. `restoreFromDock` records the same for VS Code. A Ghostty whose placed
    /// window happened to be the one closed would have had nothing left that passed, and would
    /// have vanished from the switcher of a user who has this setting on and uses it daily.
    ///
    /// So a window that is neither also counts when it is window-sized: at least
    /// `MouseDragGeometry.minimumSize`, the size this app already holds to be the smallest a real
    /// window can usefully be. That floor is what separates the two sides of the measurement above.
    /// The menu-bar backings are 39pt tall and fall under its 90 — no separate test for their shape
    /// at y=0 is needed — and so do the 64×64 and 1×1 surfaces, while the unplaced Ghostty window
    /// clears it by a factor of ten.
    ///
    /// What it costs, and it is a real cost rather than a detail: a *minimized* window is off
    /// screen, on no Space and window-sized too, and nothing in the window server's list tells it
    /// from Ghostty's unplaced one. So an app whose windows are all minimized is listed again, as it
    /// was before any of this — which is not what the setting's own subtitle promises. Keeping
    /// Ghostty is the side of that trade taken; separating the two needs Accessibility per app, per
    /// refresh. Helper surfaces that are window-sized — the 500×500 ones Ghostty and Alfred keep,
    /// Alfred Preferences' placed one in `FrontWindowSelectionTests` — keep an otherwise empty app
    /// listed as well, the direction this can afford to be wrong in.
    ///
    /// nil when either reading failed, which is a different answer from "nobody owns a window" and
    /// has to stay distinguishable: the caller filters every app out of the switcher on an empty
    /// set, and both reads fail transiently — across a Space switch, on wake, and under
    /// window-server pressure. An empty placement map is treated as a failure too, since a machine
    /// with windows on it always places some; filtering against one would lose every small window
    /// that is not on screen.
    private nonisolated static func windowOwningPIDs() -> Set<pid_t>? {
        guard let info = CGWindowListCopyWindowInfo(
            [.excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let placed = SpaceMover.windowSpaces()
        guard !placed.isEmpty else { return nil }
        return windowOwners(in: info, placed: Set(placed.keys))
    }

    /// The rule above over values, so it can be pinned by a test: the owners of the layer-0 windows
    /// in `info` that are on screen, in `placed`, or window-sized.
    nonisolated static func windowOwners(
        in info: [[String: Any]], placed: Set<CGWindowID>
    ) -> Set<pid_t> {
        let floor = MouseDragGeometry.minimumSize
        var pids = Set<pid_t>()
        for window in info {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                let number = window[kCGWindowNumber as String] as? CGWindowID
            else { continue }
            let onScreen = window[kCGWindowIsOnscreen as String] as? Bool == true
            let bounds = (window[kCGWindowBounds as String] as? [String: CGFloat])
                .flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
            let windowSized = bounds.map {
                $0.width >= floor.width && $0.height >= floor.height
            } ?? false
            guard onScreen || placed.contains(number) || windowSized else { continue }
            pids.insert(pid)
        }
        return pids
    }

    /// Whether any `.expand` title rule could apply to an app with `bundleID` — one naming it, or
    /// one naming no app at all. The gate on the expand walk in `performRefresh`: an app no rule
    /// can expand has no window worth reading a title from.
    nonisolated static func mayExpand(_ rules: [CompiledTitleRule], bundleID: String?) -> Bool {
        rules.contains { $0.action == .expand && ($0.bundleID == nil || $0.bundleID == bundleID) }
    }

    /// Parses the `CGWindowID` back out of a `"win:<id>"` target id, if it carries one.
    /// `SwitchTarget.windowID` forwards here so the format is understood in exactly one place.
    nonisolated static func windowID(fromTargetID id: String) -> CGWindowID? {
        let parts = id.split(separator: ":")
        guard parts.count == 2, parts[0] == "win", let value = UInt32(parts[1]) else { return nil }
        return value
    }

    // MARK: - App list

    /// Metadata snapshotted from `NSRunningApplication`, which is documented thread-safe in its
    /// header — so the walk that builds these can run on `axQueue`, and the snapshot is what the
    /// rest of the pass reads rather than the live objects, which keep changing under it.
    struct AppInfo {
        let pid: pid_t
        let name: String
        let bundleID: String?
        let icon: NSImage?
        let isHidden: Bool
    }

    /// Marked for the main-loop monitor rather than at each of its call sites: this is the
    /// NSWorkspace walk plus an icon fault per app it has not seen before, and marking it here
    /// means a stall names it whichever entry point asked. The refresh path no longer comes
    /// through here — it walks on `axQueue` — but the three scoped fetches still do, on the main
    /// turn they hop to; each reads the list and acts on it in one pass, so moving them would
    /// buy nothing but a second hop.
    private func switchableApps() -> [AppInfo] {
        MainLoopMonitor.marking("app enumeration") {
            let result = Self.enumerateApps(
                excluded: excludedBundleIDs, rules: appRules, iconCache: iconCache)
            iconCache = result.iconCache
            return result.apps
        }
    }

    /// Pure over its inputs so it can run on either thread. Returns the icon cache alongside the
    /// list, built with it and swapped in by the caller rather than mutated in place: this is both
    /// the pass's answers and the prune, and doing it in one place is what keeps the cache exactly
    /// the set of apps this pass saw.
    private nonisolated static func enumerateApps(
        excluded: Set<String>, rules: [String: AppRule], iconCache: [String: (icon: NSImage, stamp: Date?)]
    ) -> (apps: [AppInfo], iconCache: [String: (icon: NSImage, stamp: Date?)]) {
        let mine = ProcessInfo.processInfo.processIdentifier
        var seen: [String: (icon: NSImage, stamp: Date?)] = [:]
        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> AppInfo? in
            guard app.activationPolicy == .regular,
                  app.processIdentifier != mine,
                  !app.isTerminated else { return nil }
            // An app with no bundle identifier can't be excluded — there is nothing stable to
            // key the exclusion on — so it always stays in the list.
            if let bundleID = app.bundleIdentifier, excluded.contains(bundleID) { return nil }
            let name = app.localizedName ?? "Unknown"
            // The per-app name override is applied here rather than at each tile, so everything
            // downstream — both tile builders, the caption, and the fuzzy match, which scores the
            // app name as well as the title — sees the name the user chose and nothing has to
            // remember to ask twice.
            let renamed = app.bundleIdentifier.map { rules[$0]?.label(or: name) ?? name } ?? name
            // An app with no bundle id has nothing to key the cache on and pays the fault every
            // pass. It is the same app that cannot be excluded or renamed either, and there is no
            // second thing to do about it.
            let icon: NSImage?
            if let bundleID = app.bundleIdentifier {
                // nil compares equal only to nil, so an app whose bundle can't be statted keeps
                // the old cache-until-quit behaviour rather than paying the fault every pass.
                let stamp = bundleStamp(app.bundleURL)
                let resolved: NSImage?
                if let cached = iconCache[bundleID], cached.stamp == stamp {
                    resolved = cached.icon
                } else {
                    resolved = app.icon
                }
                seen[bundleID] = resolved.map { ($0, stamp) }
                icon = resolved
            } else {
                icon = app.icon
            }
            return AppInfo(
                pid: app.processIdentifier,
                name: renamed,
                bundleID: app.bundleIdentifier,
                icon: icon,
                isHidden: app.isHidden)
        }
        return (apps, seen)
    }

    /// The modification date of a bundle's `Contents/Info.plist` — the on-disk marker that the app
    /// changed, read with a single `stat`.
    ///
    /// The plist rather than the `.app` directory: an updater that swaps the whole bundle
    /// (Sparkle, brew, the App Store) refreshes both, but one that rewrites contents in place only
    /// touches what it replaces, and a directory's date moves only when a *direct* child does. No
    /// version change ships without a new `Info.plist`, so its date moves in every case. nil when
    /// there is no bundle URL or the plist cannot be statted — an uninstall, mid-swap moment, or a
    /// bundle with no plist — and what nil means is the caller's call.
    /// A literal `stat` call, not `FileManager.attributesOfItem`: that builds the whole attribute
    /// dictionary — owner and group names included — to answer one date, at 35–54µs warm against
    /// under 4µs for the syscall (measured). This runs once per regular app on the main thread
    /// ahead of a same-app or scoped switcher drawing, so the dictionary was ~1ms of panel latency
    /// at 25 apps.
    nonisolated static func bundleStamp(_ bundleURL: URL?) -> Date? {
        guard let url = bundleURL else { return nil }
        var info = stat()
        guard stat(url.appendingPathComponent("Contents/Info.plist").path, &info) == 0
        else { return nil }
        return Date(
            timeIntervalSince1970: TimeInterval(info.st_mtimespec.tv_sec)
                + TimeInterval(info.st_mtimespec.tv_nsec) / 1_000_000_000)
    }

    /// Launchable tiles for favourites that aren't currently running (and aren't excluded), in the
    /// user's favourites order. Runs on the main thread — `NSWorkspace` app lookups want it, which
    /// is exactly why the resolved metadata is cached in `appInfoCache` rather than re-derived from
    /// LaunchServices and disk on every pass.
    ///
    /// Paired with the bundle identifier each tile came from: pinning has to slot a tile in at its
    /// favourite's position, and a `SwitchTarget` carries no bundle id of its own.
    private func launchFavorites() -> [(String, SwitchTarget)] {
        MainLoopMonitor.marking("favourite resolution") { uncheckedLaunchFavorites() }
    }

    private func uncheckedLaunchFavorites() -> [(String, SwitchTarget)] {
        guard !favoriteBundleIDs.isEmpty else { return [] }
        let excluded = excludedBundleIDs
        return favoriteBundleIDs.compactMap { id in
            // Asked of the favourite rather than answered by walking everything that is running.
            // Building a set of every running app's bundle id read `bundleIdentifier` on all
            // seventy-odd processes on the machine — every background daemon included — and each of
            // those reads is `_LSCopyApplicationInformation`, a synchronous XPC round trip to `lsd`
            // that the app-list change which triggered the refresh has just invalidated the cache
            // for. Measured across seven refreshes at 78 running apps: 3.1–5.9ms for the walk
            // against 0.1–0.2ms for one query per favourite, on the thread that services the event
            // tap. Same answer either way — this asks about any activation policy, exactly as a set
            // built from the full list did.
            //
            // Exclusion first, so an excluded favourite costs a set lookup and not a LaunchServices
            // query.
            guard !excluded.contains(id),
                NSRunningApplication.runningApplications(withBundleIdentifier: id).isEmpty
            else { return nil }
            // Checked against the disk before it is trusted. The stored stamp answers two
            // questions with the one `stat` the old existence check already paid: gone means
            // uninstalled or moved, so the tile is rebuilt or dropped; different means the app was
            // updated in place, so the icon and display name are re-read rather than kept until
            // this process restarts. A nil stamp is never trusted — that entry re-resolves each
            // pass rather than risking a tile for an app that is gone.
            if let cached = appInfoCache[id] {
                if cached.stamp != nil, cached.stamp == Self.bundleStamp(cached.url) {
                    return (id, Self.launchTarget(id: id, info: (cached.url, cached.name, cached.icon)))
                }
                appInfoCache[id] = nil
            }
            // A failure is deliberately not cached: an app that isn't installed yet should be picked
            // up when it arrives, rather than being remembered as missing for the whole session.
            guard let info = FavoritesStore.appInfo(for: id) else { return nil }
            appInfoCache[id] = (info.url, info.name, info.icon, Self.bundleStamp(info.url))
            return (id, Self.launchTarget(id: id, info: info))
        }
    }

    /// A launch tile's app would not open. Drops what was cached for it and rebuilds, so the next
    /// session offers whatever LaunchServices says now — the same app at a new path, or no tile.
    ///
    /// Reported by `SwitchTarget.focus`'s completion handler rather than found here: the tile was
    /// built from the cache, and only the open that failed knows the cache was wrong.
    func launchFailed(targetID: String) {
        guard targetID.hasPrefix("launch:") else { return }
        appInfoCache[String(targetID.dropFirst("launch:".count))] = nil
        refresh()
    }

    /// Moves the running favourites to the front of a built list, in the user's order, and leaves
    /// the launchable ones at the very end — behind every app that is actually open.
    ///
    /// Two blocks with the whole list between them, because the two kinds of tile are answers to
    /// different questions. Every open app is something to switch to, which is what a ⌘-Tab press
    /// almost always wants; a launch tile is a favourite that would have to start first, and no
    /// press that means "switch" should have to walk past one. Being starred orders an app among
    /// the open ones — it does not promote an app that isn't open over one that is.
    ///
    /// A favourite contributes whatever tiles it already has — one for the app, or several if it is
    /// an app the user has asked to see window-by-window. Everything else keeps the order the sort
    /// gave it, between the two blocks.
    nonisolated static func pinningFavorites(
        _ targets: [SwitchTarget], order: [String], bundleIDs: [pid_t: String],
        launchTiles: [String: SwitchTarget]
    ) -> [SwitchTarget] {
        var running: [SwitchTarget] = []
        var launchable: [SwitchTarget] = []
        var hoisted = Set<String>()
        for bundleID in order {
            let owned = targets.filter { bundleIDs[$0.pid] == bundleID }
            guard owned.isEmpty else {
                running += owned
                hoisted.formUnion(owned.map(\.id))
                continue
            }
            // Not running, uninstalled, or excluded — only the first of those has a tile.
            if let tile = launchTiles[bundleID] { launchable.append(tile) }
        }
        return running + targets.filter { !hoisted.contains($0.id) } + launchable
    }

    /// Where a plain tap — press and release the trigger without waiting for the panel — should
    /// land in a list this provider built.
    ///
    /// Normally the second tile: the frontmost app is first, so the one behind it is the one a tap
    /// means. Pinning breaks that arithmetic, since the front app can be anywhere in the list and
    /// the second tile is whichever favourite the user put there. The previous app is then found
    /// through the MRU instead, which keeps ⌘-Tab's oldest habit working — tap to go back, tap
    /// again to come back — while the pinned block keeps the front of the list.
    ///
    /// `mode` is what the list in hand *is*, and it is the one that decides — not `self.mode`. A
    /// same-app or scoped session is a window list whatever the setting says, and no window list is
    /// ever pinned; asking `pinsFavoritesFirst`, which reads the setting, gave those lists the
    /// pinned-list answer, so the opening highlight sat on the previous app's first window rather
    /// than the tile after the front one.
    func tapIndex(in targets: [SwitchTarget], mode: SwitcherMode) -> Int {
        Self.tapIndex(
            in: targets, pinned: mode == .apps && pinsFavoritesFirst, mru: mru.entries)
    }

    /// The rule above over values: the second tile, unless the list was pinned, in which case the
    /// previous app by MRU (falling back to the second tile).
    nonisolated static func tapIndex(
        in targets: [SwitchTarget], pinned: Bool, mru: [pid_t]
    ) -> Int {
        guard !targets.isEmpty else { return 0 }
        let natural = min(1, targets.count - 1)
        guard pinned else { return natural }
        return previousAppIndex(in: targets, mru: mru) ?? natural
    }

    /// The tile for the app used before the current one, by MRU. Launch tiles are skipped: they all
    /// share a placeholder pid, and an app that is not running was not used before this one either.
    nonisolated static func previousAppIndex(in targets: [SwitchTarget], mru: [pid_t]) -> Int? {
        var seenFront = false
        for pid in mru {
            guard let index = targets.firstIndex(where: { !$0.isLaunchable && $0.pid == pid })
            else { continue }
            // The first hit is the front app, or — when the front app is not in the list at all,
            // having been excluded or hidden as empty — the most recent one that is. Either way the
            // tap goes to the one behind it, which is exactly where an unpinned list would put it.
            guard seenFront else {
                seenFront = true
                continue
            }
            return index
        }
        return nil
    }

    private nonisolated static func launchTarget(
        id: String, info: (url: URL, name: String, icon: NSImage)
    ) -> SwitchTarget {
        SwitchTarget(
            id: "launch:\(id)", kind: .launch(info.url), title: info.name, appName: info.name,
            icon: info.icon, isMinimized: false, isHidden: false, bundleID: id)
    }

    /// Apps that currently own an on-screen window, front to back. Only used to seed the MRU
    /// list at launch — this needs no Screen Recording permission because we read pids and
    /// layers, never window titles.
    private nonisolated static func zOrderedPIDs() -> [pid_t] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]]
        else { return [] }

        var seen = Set<pid_t>()
        var ordered: [pid_t] = []
        for window in info {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                  let pid = window[kCGWindowOwnerPID as String] as? pid_t else { continue }
            if seen.insert(pid).inserted { ordered.append(pid) }
        }
        return ordered
    }

    nonisolated static func sorted(
        _ apps: [AppInfo], by order: [pid_t], sortOrder: SortOrder
    ) -> [AppInfo] {
        if sortOrder == .alphabetical {
            return apps.sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
        }
        let rank = RecencyList<pid_t>.ranks(of: order)
        if sortOrder == .byDesktop {
            // An app isn't on a Desktop — only its windows are — so an app tile sorts by the
            // leftmost Desktop any of its windows sits on; MRU rank breaks ties.
            let spaceIndex = appSpaceIndices(pids: apps.map(\.pid))
            return apps.enumerated().sorted { a, b in
                let ia = spaceIndex[a.element.pid] ?? Int.max
                let ib = spaceIndex[b.element.pid] ?? Int.max
                if ia != ib { return ia < ib }
                let ra = rank[a.element.pid] ?? Int.max
                let rb = rank[b.element.pid] ?? Int.max
                return ra == rb ? a.offset < b.offset : ra < rb
            }.map(\.element)
        }
        return apps.enumerated().sorted { a, b in
            let ra = rank[a.element.pid] ?? Int.max
            let rb = rank[b.element.pid] ?? Int.max
            // Fall back to the workspace's own ordering so the sort stays stable.
            return ra == rb ? a.offset < b.offset : ra < rb
        }.map(\.element)
    }

    /// Each app's leftmost occupied Desktop, keyed by pid — what `.byDesktop` sorts app tiles by.
    /// An app with windows on several Desktops sorts by whichever it also owns first.
    private nonisolated static func appSpaceIndices(pids: [pid_t]) -> [pid_t: Int] {
        guard
            let info = CGWindowListCopyWindowInfo([.excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]]
        else { return [:] }
        let wanted = Set(pids)
        var windowPIDs: [CGWindowID: pid_t] = [:]
        for window in info {
            guard let layer = window[kCGWindowLayer as String] as? Int, layer == 0,
                let pid = window[kCGWindowOwnerPID as String] as? pid_t, wanted.contains(pid),
                let number = window[kCGWindowNumber as String] as? CGWindowID
            else { continue }
            windowPIDs[number] = pid
        }
        guard !windowPIDs.isEmpty else { return [:] }
        let placement = SpaceMover.placement(of: Array(windowPIDs.keys))
        var out: [pid_t: Int] = [:]
        for (window, pid) in windowPIDs {
            guard let index = placement.indices[window] else { continue }
            out[pid] = min(out[pid] ?? Int.max, index)
        }
        return out
    }

    // MARK: - Target construction

    private nonisolated static func appTargets(
        _ apps: [AppInfo], order: [pid_t], sortOrder: SortOrder, badges: [String: String]
    ) -> [SwitchTarget] {
        sorted(apps, by: order, sortOrder: sortOrder).map { app in
            SwitchTarget(
                id: "app:\(app.pid)",
                kind: .app(app.pid),
                title: app.name,
                appName: app.name,
                icon: app.icon,
                isMinimized: false,
                isHidden: app.isHidden,
                badge: app.bundleID.flatMap { badges[$0] },
                bundleID: app.bundleID)
        }
    }

    /// One tile per window.
    ///
    /// `grouped` decides whether the result keeps each app's windows in a run. It has always done so
    /// — not by decision, but because this walks the sorted *app* list and emits each app's windows
    /// together — and that is the right default: five Chrome windows in a row read as one app with
    /// five windows, where five Chrome windows scattered through the list read as five apps.
    ///
    /// Ungrouped is the order that was previously unreachable, and it is not merely a re-sort of the
    /// same idea. Grouped, the per-window recency list only ever orders windows *within* one app,
    /// and the apps themselves are ordered by the app-level MRU; flat, every window is ranked
    /// against every other, so the tile next to the current one is the window you were actually in
    /// before this one even when it belongs to somewhere else. That is what a tap of the trigger
    /// means to some people and it could not be had at all.
    ///
    /// Alphabetical is left grouped either way, and deliberately: sorted by name, an ungrouped list
    /// would interleave the windows of different apps by title, so the same app's windows would land
    /// wherever the alphabet put them. There is no reading of "alphabetical" that anyone wants that
    /// from, and the flat order exists for recency.
    private nonisolated static func windowTargets(
        _ apps: [AppInfo], order: [pid_t], sortOrder: SortOrder,
        windowMRU: [CGWindowID], screenFrames: [CGRect], badges: [String: String] = [:],
        grouped: Bool = true, titleCache: [CGWindowID: (title: String, expiry: Date)] = [:],
        titleRules: [CompiledTitleRule] = []
    ) -> (targets: [SwitchTarget], titleCache: [CGWindowID: (title: String, expiry: Date)]) {
        let mruRank = RecencyList<CGWindowID>.ranks(of: windowMRU)
        let now = Date()
        // Mutated in place across the walk below, then pruned to what this pass actually saw —
        // the same shape as `iconCache`'s own pruning, so a window that closed can't linger here.
        var freshTitles = titleCache
        var seenIDs = Set<CGWindowID>()
        // The rank is carried out of the per-app walk rather than dropped at its end, which is the
        // one structural change the flat order needed: grouped, a rank only has to order windows
        // within one app and can be discarded as each app finishes.
        typealias Row = (target: SwitchTarget, axIndex: Int, rank: Int)
        let built: [Row] = sorted(apps, by: order, sortOrder: sortOrder).flatMap { app -> [Row] in
            // `AX.application` applies the messaging timeout: a wedged app must not wedge the
            // switcher with it.
            let windows = AX.windows(of: AX.application(app.pid))

            // Keep the AX index as a stable tiebreak, and the MRU rank to reorder within the app.
            var rows: [Row] = []
            for (index, window) in windows.enumerated() {
                let wid = windowID(window)
                let cachedTitle = wid.flatMap { freshTitles[$0] }.flatMap {
                    $0.expiry > now ? $0.title : nil
                }
                // One message per window for everything the tile needs — see `AX.WindowFacts`.
                // The id is read first because the cache decides whether the title is in it.
                let facts = AX.windowFacts(
                    window, title: cachedTitle == nil, frame: !screenFrames.isEmpty)
                guard AX.isSwitchableWindow(window, facts) else { continue }

                let title: String
                if let cachedTitle {
                    title = cachedTitle
                } else {
                    title = facts.title ?? ""
                    if let wid {
                        freshTitles[wid] = (title, now.addingTimeInterval(titleCacheTTL))
                    }
                }
                if let wid { seenIDs.insert(wid) }
                // Never listed at all, in either mode — the per-window version of an app being
                // excluded outright. Cached above like every other title, so a rule that is later
                // cleared does not have to wait out the TTL to see the window it was hiding.
                if CompiledTitleRule.matches(
                    titleRules, bundleID: app.bundleID, title: title, action: .hide
                ) { continue }
                let id = wid.map { "win:\($0)" } ?? "win:\(app.pid):\(index)"
                let display = facts.frame.flatMap { displayIndex(of: $0, in: screenFrames) }

                let target = SwitchTarget(
                    id: id,
                    kind: .window(app.pid, window),
                    title: title.isEmpty ? app.name : title,
                    appName: app.name,
                    icon: app.icon,
                    isMinimized: facts.isMinimized,
                    isHidden: app.isHidden,
                    displayIndex: display,
                    badge: app.bundleID.flatMap { badges[$0] },
                    bundleID: app.bundleID)
                rows.append((target, index, wid.flatMap { mruRank[$0] } ?? Int.max))
            }
            // Recently-used mode orders an app's windows by our tracked focus recency, falling back
            // to AX z-order; alphabetical leaves them in AX order.
            if sortOrder == .recentlyUsed {
                rows.sort { $0.rank == $1.rank ? $0.axIndex < $1.axIndex : $0.rank < $1.rank }
            }
            return rows
        }
        freshTitles = freshTitles.filter { seenIDs.contains($0.key) }
        if sortOrder == .byDesktop {
            // Primary key is the window's position in the system's left-to-right Desktop order;
            // MRU rank (falling back to the stable build position) breaks ties within a Desktop.
            let placement = SpaceMover.placement(
                of: built.compactMap { windowID(fromTargetID: $0.target.id) })
            var flat: [(row: Row, spaceIndex: Int, position: Int)] = []
            for (position, row) in built.enumerated() {
                let index = windowID(fromTargetID: row.target.id).flatMap { placement.indices[$0] }
                flat.append((row, index ?? Int.max, position))
            }
            flat.sort { a, b in
                if a.spaceIndex != b.spaceIndex { return a.spaceIndex < b.spaceIndex }
                return a.row.rank == b.row.rank ? a.position < b.position : a.row.rank < b.row.rank
            }
            return (flat.map { $0.row.target }, freshTitles)
        }
        guard !grouped, sortOrder == .recentlyUsed else {
            return (built.map { $0.target }, freshTitles)
        }
        // One sort over the whole list rather than one per app. The grouped position rides along as
        // the tiebreak, so windows the recency list has never seen — anything not focused since
        // launch, which all share `Int.max` — keep the order they already had instead of being
        // shuffled into an arbitrary one by an unstable sort.
        var flat: [(row: Row, position: Int)] = []
        for (position, row) in built.enumerated() { flat.append((row, position)) }
        flat.sort { a, b in
            a.row.rank == b.row.rank ? a.position < b.position : a.row.rank < b.row.rank
        }
        return (flat.map { $0.row.target }, freshTitles)
    }

    /// Tags each window with the Space it lives on. A no-op with a single Space, which is what keeps
    /// the badge off the tiles for everyone who doesn't use them.
    private nonisolated static func withSpaceBadges(_ targets: [SwitchTarget]) -> [SwitchTarget] {
        let placement = SpaceMover.placement(
            of: targets.compactMap { windowID(fromTargetID: $0.id) })
        // Empty is the single-Desktop machine and the failed-lookup case alike, and neither has
        // anything to tag. Both halves are filled together — see `SpaceMover.placement` — so one
        // test covers them.
        guard !placement.spaces.isEmpty else { return targets }
        return targets.map { target in
            guard let id = windowID(fromTargetID: target.id) else { return target }
            var tagged = target
            tagged.spaceIndex = placement.indices[id]
            tagged.spaceID = placement.spaces[id]
            return tagged
        }
    }

    /// Which display a window sits on: the one its centre falls on, or failing that the one it
    /// overlaps most. Drives the multi-display badge and the current-display scope.
    ///
    /// The fallback matters more than it looks. A window can sit with its centre on no display at
    /// all — dragged half off an edge, or stranded where a monitor used to be — and answering "no
    /// display" for those dropped them from the current-display scope entirely, which is a list
    /// whose whole job is to show the windows over there.
    private nonisolated static func displayIndex(of frame: CGRect, in frames: [CGRect]) -> Int? {
        // Shared with the in-switcher move and the tiling chords, so the badge on a tile and the
        // display the move counts from can no longer disagree. Full frames here rather than visible
        // areas — see `screenCGFrames` — but the rule applied to them is the one rule.
        WindowTiler.homeDisplay(of: frame, in: frames)
    }

    /// Every display's full frame in Quartz (top-left) coordinates, to match AX window positions.
    ///
    /// Full frames, deliberately: this places a window *among* the displays for the badge, where the
    /// menu bar and the Dock are part of the display a window is on. Anything that has to place a
    /// window *within* one — tiling, the cross-display move — wants `WindowTiler.visibleAreas()`
    /// instead, or it will put the window under the menu bar.
    nonisolated static func screenCGFrames() -> [CGRect] {
        let primaryHeight =
            NSScreen.primary?.frame.height ?? 0
        return NSScreen.screens.map { screen in
            let f = screen.frame
            return CGRect(
                x: f.origin.x, y: primaryHeight - f.origin.y - f.height,
                width: f.width, height: f.height)
        }
    }

    // MARK: - Accessibility helpers

    /// `_AXUIElementGetWindow` is private but gives us a stable identity for each window, which
    /// keeps SwiftUI from re-animating tiles on every refresh. Falls back to a positional id.
    private typealias GetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>)
        -> AXError

    private nonisolated static let getWindow: GetWindowFn? = {
        // The global handle only exposes it once ApplicationServices is actually loaded, so
        // fall back to the framework by path.
        let paths: [String?] = [
            nil,
            "/System/Library/Frameworks/ApplicationServices.framework/Versions/A/ApplicationServices",
        ]
        for path in paths {
            guard let handle = dlopen(path, RTLD_LAZY),
                  let symbol = dlsym(handle, "_AXUIElementGetWindow") else { continue }
            return unsafeBitCast(symbol, to: GetWindowFn.self)
        }
        return nil
    }()

    /// The `CGWindowID` for an AX window element (via the private `_AXUIElementGetWindow`). Internal
    /// so the Space move can turn a resolved window element into a window number.
    nonisolated static func windowID(_ window: AXUIElement) -> CGWindowID? {
        guard let getWindow else { return nil }
        var id: CGWindowID = 0
        guard getWindow(window, &id) == .success, id != 0 else { return nil }
        return id
    }

    /// The `CGWindowID`s of an app's switchable windows, in Accessibility order (front-to-back) so
    /// the hover preview can match window mode's ordering. This is the set window mode shows, so it
    /// already excludes the phantom backing windows Electron/Catalyst apps expose. May come back
    /// empty — or fail to line up with the captured windows — for apps whose AX windows don't map to
    /// a resolvable `CGWindowID`; the caller falls back accordingly. Runs Accessibility IPC, so keep
    /// it off the tap.
    nonisolated static func switchableWindowIDs(for pid: pid_t) -> [CGWindowID] {
        AX.windows(of: AX.application(pid)).filter(AX.isSwitchableWindow).compactMap(windowID)
    }
}
