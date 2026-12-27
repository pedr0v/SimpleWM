import AppKit
import LayoutEngine
import MacOSBridge
import os

/// Owns the engine state, the bridge services, and the config.
///
/// Event flow:
/// 1. `WindowObserver`, `DisplayManager`, `SpaceManager`, and a 2 s timer call `scheduleRefresh()`.
/// 2. `scheduleRefresh()` debounces 40 ms and waits while the left mouse button is down.
/// 3. `refresh()` reads displays, skips displays whose current Space is type 4,
///    collects tileable windows per display, reconciles each tree, computes
///    frames, and writes only frames that differ by more than 2 pt.
///    A window that the user resized with the mouse first gives its new
///    edges to the split weights (`TilingTree.fit`), as in i3.
///    A refresh waits while a Space switch or a Space animation runs, and for
///    one second after a screen change. A window joins the tree of a Space
///    only when SkyLight lists that Space as its only Space.
/// 4. Commands mutate the tree, then call `applyLayout()`.
///
/// Tiling runs only when all hold: the controller is enabled, the
/// Accessibility grant exists, and AeroSpace does not run. Space switching
/// runs while the controller is enabled, also while AeroSpace runs.
@MainActor
public final class WMController {
    public let log = Logger(subsystem: "com.simplewm.app", category: "controller")

    public private(set) var config: Config
    public private(set) var state: WMState
    public private(set) var enabled: Bool = false

    public let spaceManager: SpaceManager
    public let spaceCreator: SpaceCreator
    public let spaceRemover: SpaceRemover
    public let displayManager: DisplayManager
    public let enumerator: WindowEnumerator
    public let observer: WindowObserver
    public let hotkeys: HotkeyManager

    /// Bundle ID of AeroSpace. The app refuses to tile while it runs.
    public static let aerospaceBundleID = "bobko.aerospace"

    /// Called when `enabled`, `warning`, or `statusText` can have changed.
    public var onStatusChange: (() -> Void)?

    /// True after a Space switch, a Space creation, or a window move failed.
    /// A later successful switch or move clears it. A successful creation does not touch it.
    public private(set) var lastSwitchFailed: Bool = false

    /// True while AeroSpace runs. The timer and app events update it.
    public private(set) var aerospaceRunning: Bool = false

    /// True when the menu bar must show the warning mark.
    public var warning: Bool { lastSwitchFailed || aerospaceRunning }

    /// True when the controller must not change window frames.
    /// The environment variable `SIMPLEWM_DRY_RUN=1` sets it at launch.
    /// Hotkeys, observers, and logs still run.
    public var dryRun: Bool = false

    /// True when the controller may change window frames now.
    public var tilingActive: Bool {
        enabled && !dryRun && !aerospaceRunning && Permissions.isAccessibilityTrusted()
    }

    /// Short reason text for the menu, or nil when all is well.
    public var statusText: String? {
        if !Permissions.isAccessibilityTrusted() { return "Accessibility not granted" }
        if aerospaceRunning { return "AeroSpace is running: tiling is off" }
        if lastSwitchFailed { return "Last Space switch, creation, or move failed" }
        if !enabled { return "Disabled" }
        return nil
    }

    private var refreshTask: Task<Void, Never>?
    /// Debounced removal of empty Spaces. See `scheduleSpaceCleanup`.
    private var cleanupTask: Task<Void, Never>?
    /// Delay between the last refresh and a cleanup pass.
    static let cleanupDelayMs: UInt64 = 1500
    /// Candidate IDs of the last failed cleanup pass. The next pass runs
    /// only when the candidates differ, so a failure does not repeat on
    /// every refresh.
    private var cleanupFailedFor: Set<SpaceID> = []
    /// Count of failed cleanup passes. After `cleanupMaxFailures` the app
    /// stops cleanup until a restart.
    private var cleanupFailures = 0
    static let cleanupMaxFailures = 3
    /// Seconds without a trackpad swipe before a cleanup pass. A pass opens
    /// Mission Control, and that breaks a swipe of the user.
    static let cleanupSwipeQuiet: TimeInterval = 3
    private var timer: Timer?
    /// AX windows from the last refresh, by ID.
    private var windowCache: [WindowID: AXWindow] = [:]

    /// Time that the hold after a screen change ends. A refresh does nothing before it.
    private var layoutHoldUntil: Date = .distantPast
    /// Start of the current Space switch or animation. Nil when none runs.
    private var transitionSince: Date?
    /// First time a window was uncertain (AX timed out). A tree keeps such a
    /// window for `uncertainLimit` seconds.
    private var uncertainSince: [WindowID: Date] = [:]
    /// Windows that skip the Space check until the given time. A window that
    /// we moved to another display needs a moment until SkyLight follows.
    private var spaceGraceUntil: [WindowID: Date] = [:]
    /// Space that each display showed before its current Space.
    /// The `back-and-forth` command switches to this Space.
    private var previousSpace: [DisplayID: SpaceID] = [:]
    /// Last current Space that `trackSpaceHistory` saw for each display.
    private var seenSpace: [DisplayID: SpaceID] = [:]
    /// Last frame write per window: the target and the frame read after it.
    private struct FrameWrite {
        var target: Rect
        var result: Rect?
    }
    private var lastWrite: [WindowID: FrameWrite] = [:]
    /// Window move and resize events of our own writes end here. They do not start a refresh.
    private var selfWriteUntil: [WindowID: Date] = [:]
    /// Windows that the user resized with the mouse since the last refresh.
    /// The next refresh changes the split weights to their frames.
    private var userResized: Set<WindowID> = []
    /// Spaces that the last refresh missed in the SkyLight list. A tree goes
    /// only after two refreshes in a row miss its Space.
    private var missingSpaces: Set<SpaceID> = []

    /// Seconds without refresh after a screen change. macOS moves windows in this time.
    static let screenSettleSeconds: TimeInterval = 1.0
    /// Seconds that a tree keeps a window that AX cannot judge.
    static let uncertainLimit: TimeInterval = 10
    /// Seconds that a Space switch can hold refreshes. A stuck flag cannot stop tiling longer.
    static let transitionLimit: TimeInterval = 3
    /// Seconds in which our own move and resize events are ignored.
    static let selfWriteQuiet: TimeInterval = 0.25

    /// Builds a controller with the production services.
    public static func makeDefault(config: Config) -> WMController {
        let gesture = GestureSwitch(warpCursor: config.spaceSwitch.warpCursor)
        let ctrlN = ControlKeySwitch()
        let switches: [SpaceSwitchStrategy]
        switch config.spaceSwitch.strategy.lowercased() {
        case "gesture": switches = [gesture]
        case "ctrl-n": switches = [ctrlN]
        default: switches = [gesture, ctrlN]
        }
        let enumerator = WindowEnumerator(floatingBundleIDs: Set(config.floatingApps))
        enumerator.floatWindowsWithoutZoom = config.floatWindowsWithoutZoom
        return WMController(config: config,
                     spaceManager: SpaceManager(
                        switchStrategies: switches,
                        moveStrategies: [BridgedMove(), CompatIDMove(), ManagedSpaceMove()]),
                     spaceCreator: SpaceCreator(),
                     spaceRemover: SpaceRemover(),
                     displayManager: DisplayManager(),
                     enumerator: enumerator,
                     observer: WindowObserver(),
                     hotkeys: HotkeyManager())
    }

    public init(config: Config,
                spaceManager: SpaceManager,
                spaceCreator: SpaceCreator,
                spaceRemover: SpaceRemover,
                displayManager: DisplayManager,
                enumerator: WindowEnumerator,
                observer: WindowObserver,
                hotkeys: HotkeyManager) {
        self.config = config
        self.state = WMState()
        self.spaceManager = spaceManager
        self.spaceCreator = spaceCreator
        self.spaceRemover = spaceRemover
        self.displayManager = displayManager
        self.enumerator = enumerator
        self.observer = observer
        self.hotkeys = hotkeys
    }

    // MARK: - Lifecycle

    /// Registers hotkeys, starts observers, runs the first refresh.
    /// Refuses to start while AeroSpace (`bobko.aerospace`) runs.
    ///
    /// While AeroSpace runs, the hotkeys stay registered and Space switching
    /// works. Tiling starts on the first refresh after AeroSpace quits.
    public func start() {
        guard !enabled else { return }
        enabled = true
        lastSwitchFailed = false
        updateAeroSpaceState(notify: false)
        if aerospaceRunning {
            log.warning("AeroSpace runs. Tiling stays off until it quits.")
        }
        if !displayManager.screensHaveSeparateSpaces {
            log.warning("Displays share one Space list. Only the focused display tiles.")
        }

        registerBindings()

        observer.onEvent = { [weak self] event in
            self?.handle(event)
        }
        observer.start()
        displayManager.onChange = { [weak self] in
            self?.screenParametersChanged()
        }
        spaceManager.onSpaceChange = { [weak self] in
            self?.trackSpaceHistory()
            self?.scheduleRefresh()
        }

        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }

        log.info("Started with \(self.hotkeys.bound.count, privacy: .public) hotkeys.")
        refresh()
        onStatusChange?()
    }

    /// Unregisters hotkeys and stops observers. Leaves window frames as they are.
    public func stop() {
        guard enabled else { return }
        enabled = false
        hotkeys.unbindAll()
        observer.stop()
        observer.onEvent = nil
        displayManager.onChange = nil
        spaceManager.onSpaceChange = nil
        timer?.invalidate()
        timer = nil
        refreshTask?.cancel()
        refreshTask = nil
        cleanupTask?.cancel()
        cleanupTask = nil
        cleanupFailedFor = []
        cleanupFailures = 0
        windowCache = [:]
        lastWrite = [:]
        selfWriteUntil = [:]
        userResized = []
        uncertainSince = [:]
        spaceGraceUntil = [:]
        previousSpace = [:]
        seenSpace = [:]
        missingSpaces = []
        layoutHoldUntil = .distantPast
        log.info("Stopped.")
        onStatusChange?()
    }

    /// Reloads config from disk, then restarts when enabled.
    ///
    /// A bad file keeps the last good config. A change of
    /// `spaceSwitch.strategy` takes effect after an app restart.
    public func reloadConfig() {
        let next: Config
        do {
            next = try Config.load()
        } catch {
            log.error("Config reload failed. The last good config stays: \(String(describing: error), privacy: .public)")
            return
        }
        if next.spaceSwitch.strategy != config.spaceSwitch.strategy {
            log.notice("The new spaceSwitch.strategy applies after a restart.")
        }
        config = next
        enumerator.floatingBundleIDs = Set(next.floatingApps)
        enumerator.floatWindowsWithoutZoom = next.floatWindowsWithoutZoom
        for case let gesture as GestureSwitch in spaceManager.switchStrategies {
            gesture.warpCursor = next.spaceSwitch.warpCursor
        }
        log.info("Config reloaded.")
        if enabled {
            stop()
            start()
        } else {
            onStatusChange?()
        }
    }

    // MARK: - Refresh

    /// Debounced refresh request.
    public func scheduleRefresh() {
        scheduleRefresh(afterMs: 40)
    }

    private func scheduleRefresh(afterMs: UInt64) {
        guard enabled else { return }
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: afterMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.refreshTask = nil
            if NSEvent.pressedMouseButtons & 0x1 != 0 {
                // The user drags or resizes a window. Wait for the mouse up.
                self.scheduleRefresh(afterMs: 40)
                return
            }
            if let wait = self.refreshWaitMs() {
                self.scheduleRefresh(afterMs: wait)
                return
            }
            self.refresh()
        }
    }

    /// Milliseconds to wait before a refresh may run, or nil when it may run now.
    private func refreshWaitMs() -> UInt64? {
        let now = Date()
        if now < layoutHoldUntil {
            return UInt64(layoutHoldUntil.timeIntervalSince(now) * 1000) + 20
        }
        if spaceTransitionRunning() { return 100 }
        return nil
    }

    /// True while a Space switch or a Space animation runs. The window list
    /// is not reliable then. After `transitionLimit` seconds the hold ends, so
    /// a stuck flag cannot stop tiling.
    private func spaceTransitionRunning() -> Bool {
        guard spaceManager.isSwitching || spaceManager.isAnyDisplayAnimating() else {
            transitionSince = nil
            return false
        }
        let since = transitionSince ?? Date()
        transitionSince = since
        return Date().timeIntervalSince(since) < Self.transitionLimit
    }

    /// A screen was added, removed, or changed. macOS moves windows between
    /// displays for about a second. A layout in that time would fight macOS.
    private func screenParametersChanged() {
        guard enabled else { return }
        layoutHoldUntil = Date().addingTimeInterval(Self.screenSettleSeconds)
        scheduleRefresh(afterMs: UInt64(Self.screenSettleSeconds * 1000) + 50)
    }

    /// Full reconcile and layout pass. See type doc.
    public func refresh() {
        guard tilingActive else { return }
        guard Date() >= layoutHoldUntil, !spaceTransitionRunning() else { return }
        let displays = spaceManager.displays()
        trackSpaceHistory(displays)
        guard !displays.isEmpty else {
            log.debug("No display snapshot. SkyLight can be absent. Refresh skipped.")
            return
        }

        syncTreesWithSpaces()

        let windows = enumerator.tileableWindows()
        windowCache = Dictionary(windows.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for w in windows { observer.observe(window: w) }
        let focused = enumerator.focusedWindow()
        forgetStaleWindows()

        var targets = displays
        if !displayManager.screensHaveSeparateSpaces, displays.count > 1,
           let fd = focusedDisplay(in: displays) {
            targets = [fd]
        }

        let byDisplay = group(windows, by: displays)
        for d in targets {
            guard d.current.isUser, !spaceManager.isAnimating(d.id) else { continue }
            let key = SpaceKey(display: d.id, space: d.current.id)
            var ids = (byDisplay[d.id] ?? []).map(\.id).filter { belongsToCurrentSpace($0, on: d) }
            ids += retainedWindows(in: key, besides: ids)
            reconcile(key, present: ids, workArea: d.workArea)
            if let f = focused, ids.contains(f.id) {
                state.update(key) { $0.setFocus(f.id) }
            }
            fitUserResized(key, on: d)
            applyLayout(key, on: d)
        }
        userResized = []
        scheduleSpaceCleanup()
    }

    // MARK: - Empty Spaces

    /// Removes empty desktops after a pause, as i3 drops an empty workspace.
    ///
    /// The pass runs `cleanupDelayMs` after the last request. It runs only
    /// when the config allows it, the Accessibility grant exists, no mouse
    /// button is down, no Space transition runs, the user did not swipe in
    /// the last `cleanupSwipeQuiet` seconds, and Mission Control is closed. One spare empty desktop stays on each display. See
    /// `SpaceManager.emptySpaceCandidates(on:)` for the rules.
    private func scheduleSpaceCleanup() {
        guard enabled, config.removeEmptySpaces, !dryRun,
              cleanupFailures < Self.cleanupMaxFailures else { return }
        cleanupTask?.cancel()
        cleanupTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: Self.cleanupDelayMs * 1_000_000)
            guard !Task.isCancelled, let self else { return }
            self.cleanupTask = nil
            await self.removeEmptySpaces()
        }
    }

    private func removeEmptySpaces() async {
        guard enabled, config.removeEmptySpaces, Permissions.isAccessibilityTrusted(),
              spaceRemover.isAvailable() else { return }
        if NSEvent.pressedMouseButtons != 0 || spaceTransitionRunning() || spaceRemover.busy
            || HardwareSwipe.secondsSinceLast() < Self.cleanupSwipeQuiet || MissionControl.isOpen() {
            scheduleSpaceCleanup()
            return
        }
        for d in spaceManager.displays() {
            let candidates = spaceManager.emptySpaceCandidates(on: d)
            guard !candidates.isEmpty else { continue }
            let ids = candidates.map(\.id)
            // A failed pass does not repeat for the same Spaces.
            guard Set(ids) != cleanupFailedFor else { continue }
            log.info("Empty Spaces on \(d.id.uuid, privacy: .public): \(ids.count, privacy: .public). Removing.")
            guard let result = await spaceManager.removeSpaces(ids, on: d, remover: spaceRemover) else { continue }
            if result.failed {
                cleanupFailedFor = Set(ids)
                cleanupFailures += 1
                if cleanupFailures >= Self.cleanupMaxFailures {
                    log.error("Remove empty Spaces failed \(self.cleanupFailures, privacy: .public) times. Cleanup is off until restart.")
                }
                recordSwitch(false, what: "remove empty Spaces", reason: "The app could not remove every empty Space.")
            } else {
                cleanupFailedFor = []
                recordSwitch(true, what: "remove empty Spaces")
            }
            for id in result.removed {
                state.trees[SpaceKey(display: d.id, space: id)] = nil
            }
            // One display per pass: the list of the others can shift.
            scheduleRefresh()
            return
        }
    }

    /// Gives the live frames of user-resized windows in tree `key` to the
    /// split weights. A window outside the tree (floating, other Space) does
    /// not change the tree.
    private func fitUserResized(_ key: SpaceKey, on d: DisplaySnapshot) {
        for id in userResized where state.trees[key]?.contains(id) == true {
            guard let live = windowCache[id]?.frame else { continue }
            state.update(key) { $0.fit(id, to: live, in: d.workArea, gaps: config.gaps) }
        }
    }

    /// Moves trees to the display that now holds their Space and drops trees of
    /// deleted Spaces. Trees of hidden Spaces stay. The check uses the raw
    /// SkyLight list, so a display without geometry does not count as gone.
    /// A Space must be missing in two refreshes in a row before its tree goes.
    private func syncTreesWithSpaces() {
        let owners = spaceManager.liveSpaceOwners()
        guard !owners.isEmpty else { return }
        state.rekey(owners: owners)
        let missing = Set(state.trees.keys.map(\.space)).subtracting(owners.keys)
        let gone = missing.intersection(missingSpaces)
        missingSpaces = missing
        state.prune(liveSpaces: Set(owners.keys).union(missing.subtracting(gone)))
    }

    /// Drops cache entries of windows that do not exist anymore.
    private func forgetStaleWindows() {
        let now = Date()
        let uncertain = enumerator.uncertainWindowIDs
        uncertainSince = uncertainSince.filter { uncertain.contains($0.key) }
        spaceGraceUntil = spaceGraceUntil.filter { $0.value > now }
        selfWriteUntil = selfWriteUntil.filter { $0.value > now }
        lastWrite = lastWrite.filter { windowCache[$0.key] != nil }
    }

    /// True when `id` belongs to the current Space of `d`: SkyLight lists that
    /// Space as the only Space of the window. This keeps three kinds of window
    /// out of the tree:
    /// - a window on all desktops (several Spaces). It floats.
    /// - a window of the old Space that is still on screen while a switch ends.
    /// - a window that moved to another Space.
    /// When SkyLight gives no answer, the on-screen test stands.
    private func belongsToCurrentSpace(_ id: WindowID, on d: DisplaySnapshot) -> Bool {
        if let until = spaceGraceUntil[id], until > Date() { return true }
        let spaces = spaceManager.spaces(of: id)
        guard !spaces.isEmpty else { return true }
        return spaces == [d.current.id]
    }

    /// Windows of the tree `key` that AX cannot judge now (an app that hangs).
    /// The tree keeps them for `uncertainLimit` seconds. They are on screen,
    /// so they are not closed. Without this, a hang of 0.5 s drops the window
    /// from the tree, and the layout jumps.
    private func retainedWindows(in key: SpaceKey, besides present: [WindowID]) -> [WindowID] {
        let uncertain = enumerator.uncertainWindowIDs
        guard !uncertain.isEmpty, let tree = state.trees[key] else { return [] }
        let have = Set(present)
        let now = Date()
        var keep: [WindowID] = []
        for id in tree.windows where uncertain.contains(id) && !have.contains(id) {
            let since = uncertainSince[id] ?? now
            uncertainSince[id] = since
            if now.timeIntervalSince(since) < Self.uncertainLimit { keep.append(id) }
        }
        return keep
    }

    /// Makes the tree for `key` match `present`. A window that now lives
    /// here leaves every other tree.
    private func reconcile(_ key: SpaceKey, present: [WindowID], workArea: Rect) {
        if state.trees[key] == nil {
            state.trees[key] = TilingTree(root: config.rootOrientation(for: workArea))
        }
        let here = Set(present)
        for (other, tree) in state.trees where other != key {
            let stale = tree.windows.filter { here.contains($0) }
            guard !stale.isEmpty else { continue }
            state.update(other) { t in stale.forEach { t.remove($0) } }
        }
        state.update(key) { $0.reconcile(present: present) }
    }

    /// Computes frames for the tree of `key` and writes the frames that
    /// differ by more than 2 pt.
    ///
    /// An app can refuse a frame (minimum size, cell grid). The controller
    /// remembers the target and the result of each write. It does not write
    /// the same target again while the window still shows that result.
    private func applyLayout(_ key: SpaceKey, on display: DisplaySnapshot) {
        guard let tree = state.trees[key] else { return }
        let frames = tree.layout(in: display.workArea, gaps: config.gaps)
        for (id, rect) in frames {
            guard let w = windowCache[id], let live = w.frame else { continue }
            if live.isClose(to: rect, tolerance: 2) {
                lastWrite[id] = nil
                continue
            }
            if let last = lastWrite[id], last.target == rect,
               let result = last.result, live.isClose(to: result, tolerance: 2) {
                continue
            }
            let status = w.setFrame(rect)
            selfWriteUntil[id] = Date().addingTimeInterval(Self.selfWriteQuiet)
            lastWrite[id] = FrameWrite(target: rect, result: w.frame)
            if status != .success {
                log.debug("Frame write for \(id.description, privacy: .public) returned \(status.rawValue, privacy: .public).")
            }
        }
    }

    /// Splits windows by display. The frame center comes first: it shows where
    /// the window is now. The SkyLight display answers late after a move, so it
    /// is the fallback.
    private func group(_ windows: [AXWindow], by displays: [DisplaySnapshot]) -> [DisplayID: [AXWindow]] {
        var result: [DisplayID: [AXWindow]] = [:]
        let ids = Set(displays.map(\.id))
        for w in windows {
            if let d = displayID(of: w, displays: displays, known: ids) {
                result[d, default: []].append(w)
            }
        }
        return result
    }

    private func displayID(of w: AXWindow, displays: [DisplaySnapshot], known: Set<DisplayID>) -> DisplayID? {
        if displays.count == 1 { return displays[0].id }
        if let f = w.frame,
           let d = displays.first(where: { $0.frame.contains(x: f.midX, y: f.midY) }) {
            return d.id
        }
        if let d = spaceManager.display(of: w.id), known.contains(d) { return d }
        return nil
    }

    // MARK: - Events

    private func handle(_ event: WindowEvent) {
        switch event {
        case .focusedWindowChanged, .appActivated:
            if tilingActive, let f = enumerator.focusedWindow(), let key = state.key(of: f.id) {
                state.update(key) { $0.setFocus(f.id) }
            }
        case .appLaunched, .appTerminated:
            updateAeroSpaceState(notify: true)
        case .windowDestroyed(let id):
            if let id { enumerator.floatingWindowIDs.remove(id) }
        case .windowMoved(let id), .windowResized(let id):
            // Our own frame write causes these events. A refresh for them
            // would write the same frame again.
            if let id, let until = selfWriteUntil[id], Date() < until { return }
            // Only a resize while the left mouse button is down counts as a
            // user resize. macOS and apps also resize windows: after a screen
            // change, at a minimum size, or late after our write. Those frames
            // must not change the weights. A drag sends resize events while
            // the button is down. The refresh waits for the mouse up and then
            // reads the final frame.
            if case .windowResized = event, let id, NSEvent.pressedMouseButtons & 0x1 != 0, tilingActive {
                userResized.insert(id)
            }
        case .screenParametersChanged:
            screenParametersChanged()
            return
        case .activeSpaceChanged:
            trackSpaceHistory()
        default:
            break
        }
        scheduleRefresh()
    }

    private func tick() {
        updateAeroSpaceState(notify: true)
        observer.garbageCollect()
        scheduleRefresh()
    }

    private func updateAeroSpaceState(notify: Bool) {
        let running = NSWorkspace.shared.runningApplications
            .contains { $0.bundleIdentifier == WMController.aerospaceBundleID }
        guard running != aerospaceRunning else { return }
        aerospaceRunning = running
        if running {
            log.warning("AeroSpace started. Tiling stops.")
        } else {
            log.info("AeroSpace quit. Tiling resumes.")
        }
        if notify { onStatusChange?() }
    }

    // MARK: - Bindings

    private func registerBindings() {
        hotkeys.unbindAll()
        for (chordText, commandText) in config.bindings.sorted(by: { $0.key < $1.key }) {
            if commandText.lowercased() == "none" { continue }
            guard let chord = KeyChord(chordText) else {
                log.error("Unknown key chord \(chordText, privacy: .public). Binding skipped.")
                continue
            }
            guard let command = Command.parse(commandText) else {
                log.error("Unknown command \(commandText, privacy: .public) for \(chordText, privacy: .public). Binding skipped.")
                continue
            }
            let status = hotkeys.bind(chord) { [weak self] in
                self?.run(command)
            }
            if status == -9878 {
                log.error("Another process owns \(chordText, privacy: .public) (status -9878).")
            } else if status != noErr {
                log.error("Hotkey \(chordText, privacy: .public) failed with status \(status, privacy: .public).")
            }
        }
    }

    // MARK: - Commands

    /// Runs one user command.
    public func run(_ command: Command) {
        guard enabled else { return }
        log.debug("Command: \(String(describing: command), privacy: .public)")
        switch command {
        case .gotoSpace(let n):
            gotoSpace(n)
        case .moveToSpace(let n):
            moveToSpace(n)
        case .focus(let d):
            focus(d)
        case .move(let d):
            move(d)
        case .toggleFullscreen:
            mutateFocusedTree { tree in tree.toggleZoom() }
            if let z = focusedContext()?.tree.zoomed { windowCache[z]?.focus() }
        case .toggleSplit:
            mutateFocusedTree { $0.toggleSplit() }
        case .split(let o):
            mutateFocusedTree { $0.split(o) }
        case .balance:
            mutateFocusedTree { $0.balance() }
        case .resize(let delta):
            mutateFocusedTree { $0.resize(delta: delta) }
        case .toggleFloat:
            toggleFloat()
        case .focusMonitor(let d):
            focusMonitor(d)
        case .moveToMonitor(let d):
            moveToMonitor(d)
        case .backAndForth:
            backAndForth()
        }
    }

    /// Records the current Space of each display. When the current Space
    /// changes, the old Space becomes the previous Space of that display.
    private func trackSpaceHistory(_ displays: [DisplaySnapshot]? = nil) {
        for d in displays ?? spaceManager.displays() where seenSpace[d.id] != d.current.id {
            if let old = seenSpace[d.id] { previousSpace[d.id] = old }
            seenSpace[d.id] = d.current.id
        }
    }

    /// Switches the focused display to its previous Space, as in i3.
    /// A second call goes back to the first Space.
    private func backAndForth() {
        trackSpaceHistory()
        guard let d = focusedDisplay() else {
            log.error("back-and-forth: no display found.")
            return
        }
        guard let prev = previousSpace[d.id], prev != d.current.id else {
            log.info("back-and-forth: no previous Space on this display.")
            return
        }
        guard let index = d.spaces.firstIndex(where: { $0.id == prev }) else {
            // The user deleted the previous Space.
            previousSpace[d.id] = nil
            log.info("back-and-forth: the previous Space does not exist now.")
            return
        }
        // The ticket belongs to the key press. A running creation or switch
        // cannot replace this request later.
        let ticket = spaceManager.reserveSwitch()
        Task { [weak self] in
            guard let self else { return }
            let ok = await self.spaceManager.switchTo(userSpace: index + 1, on: d, ticket: ticket)
            self.recordSpaceSwitch(ok, what: "back-and-forth")
            self.scheduleRefresh()
        }
    }

    /// Toggles the focused window between tiled and floating. A floating
    /// window keeps its frame and leaves the tree. The next refresh fills
    /// the gap. A window that tiles again joins the tree next to the focused
    /// leaf.
    private func toggleFloat() {
        guard tilingActive, let w = enumerator.focusedWindow() else { return }
        if enumerator.floatingWindowIDs.contains(w.id) {
            enumerator.floatingWindowIDs.remove(w.id)
            log.info("Window \(w.id, privacy: .public) tiles again.")
        } else {
            enumerator.floatingWindowIDs.insert(w.id)
            if let key = state.key(of: w.id) {
                state.update(key) { $0.remove(w.id) }
            }
            log.info("Window \(w.id, privacy: .public) floats.")
        }
        refresh()
    }

    private func gotoSpace(_ n: Int) {
        guard let d = focusedDisplay() else {
            log.error("space \(n, privacy: .public): no display found.")
            return
        }
        log.debug("space \(n, privacy: .public): display \(d.id.uuid, privacy: .public), current Space \(d.current.id.description, privacy: .public), \(d.spaces.count, privacy: .public) Spaces.")
        switch spaceTarget(n, on: d, what: "space \(n)") {
        case nil:
            return
        case .existing(let index)?:
            // A running creation or switch makes `d.current` old. Then the
            // manager reads the display again. The new request also replaces
            // an older request that still waits.
            guard d.spaces[index].id != d.current.id || spaceManager.isSwitching else { return }
            // The ticket belongs to the key press. A creation that ends later
            // cannot replace this request.
            let ticket = spaceManager.reserveSwitch()
            Task { [weak self] in
                guard let self else { return }
                let ok = await self.spaceManager.switchTo(userSpace: n, on: d, ticket: ticket)
                self.recordSpaceSwitch(ok, what: "space \(n)")
                self.scheduleRefresh()
            }
        case .spare?:
            // The creation takes time. A newer key press during the creation
            // takes a newer ticket, and the switch below does not run.
            let ticket = spaceManager.reserveSwitch()
            Task { [weak self] in
                guard let self,
                      let spare = await self.spareSpace(on: d, what: "space \(n)", showTicket: ticket) else { return }
                let ok = await self.spaceManager.switchTo(userSpace: spare.index + 1, on: spare.display, ticket: ticket)
                self.recordSpaceSwitch(ok, what: "space \(n)")
                self.scheduleRefresh()
            }
        }
    }

    /// Target of a Space command that runs. `existing` holds an index into
    /// `Spaces[]`. `spare` is the empty desktop at the end of the display.
    private enum CommandTarget {
        case existing(index: Int)
        case spare
    }

    /// Target of `space N` or `move-to-space N` on `d`, or nil when the
    /// command does nothing. Logs the reason for nil. See `SpaceTargetRules`.
    private func spaceTarget(_ n: Int, on d: DisplaySnapshot, what: String) -> CommandTarget? {
        let target = SpaceTargetRules.target(n: n, count: d.spaces.count,
                                             createAllowed: config.createMissingSpaces,
                                             maxCount: SpaceManager.maxSpaceCount)
        switch target {
        case .existing(let index):
            return .existing(index: index)
        case .spare:
            return .spare
        case .unavailable(.invalidNumber):
            return nil
        case .unavailable(.creationOff):
            log.info("\(what, privacy: .public): the display has \(d.spaces.count, privacy: .public) Spaces. createMissingSpaces is off.")
            return nil
        case .unavailable(.aboveCap):
            log.info("\(what, privacy: .public): the display has \(d.spaces.count, privacy: .public) Spaces. The app does not create Spaces for N above \(SpaceManager.maxSpaceCount, privacy: .public).")
            return nil
        }
    }

    /// Gives the spare desktop at the end of `d`: the empty last Space, or
    /// one new desktop. Returns nil after a failure. A failure sets the menu
    /// bar warning. A success does not touch the warning: only the later
    /// switch or move does. With `showTicket`, a new desktop also becomes
    /// current. See `SpaceManager.spareSpace(on:creator:showTicket:)`.
    private func spareSpace(on d: DisplaySnapshot, what: String, showTicket: Int? = nil) async -> SpaceManager.SpareSpace? {
        guard let spare = await spaceManager.spareSpace(on: d, creator: spaceCreator, showTicket: showTicket) else {
            recordSwitch(false, what: what, reason: "The app could not create a Space.")
            return nil
        }
        if spare.created {
            log.info("\(what, privacy: .public): created Space \(spare.id.description, privacy: .public) at position \(spare.index + 1, privacy: .public).")
        } else {
            log.info("\(what, privacy: .public): uses the empty last Space \(spare.id.description, privacy: .public) at position \(spare.index + 1, privacy: .public).")
        }
        return spare
    }

    private func moveToSpace(_ n: Int) {
        guard let w = enumerator.focusedWindow() else {
            log.info("move-to-space \(n, privacy: .public): no focused window.")
            return
        }
        let displays = spaceManager.displays()
        let known = Set(displays.map(\.id))
        guard let did = displayID(of: w, displays: displays, known: known)
                ?? focusedDisplay(in: displays)?.id,
              let d = displays.first(where: { $0.id == did }) else {
            log.error("move-to-space \(n, privacy: .public): no display for the window.")
            return
        }
        // Native fullscreen stays untouched. A fullscreen window lives in its
        // own Space, and a move out of that Space breaks the Space.
        guard d.current.isUser, !w.isFullscreen else {
            log.info("move-to-space \(n, privacy: .public): native fullscreen Space or window. Skipped.")
            return
        }
        guard let commandTarget = spaceTarget(n, on: d, what: "move-to-space \(n)") else { return }
        if case .existing(let index) = commandTarget {
            let target = d.spaces[index]
            guard target.isUser else {
                log.info("move-to-space \(n, privacy: .public): Space \(n, privacy: .public) is a fullscreen app. Skipped.")
                return
            }
            guard target.id != d.current.id else { return }
        }
        // Read before the move: a refresh can drop the window from its tree
        // while the move runs. The window still has to reach the new tree.
        let wasTiled = state.key(of: w.id) != nil
        let from = state.key(of: w.id) ?? SpaceKey(display: d.id, space: d.current.id)
        let follow = config.followOnMove
        // The ticket belongs to the key press. A newer `space M` during the
        // move or the creation wins over the follow switch.
        let followTicket = follow ? spaceManager.reserveSwitch() : nil

        Task { [weak self] in
            guard let self else { return }
            var display = d
            var position = n
            if case .spare = commandTarget {
                guard let spare = await self.spareSpace(on: d, what: "move-to-space \(n)") else { return }
                display = spare.display
                position = spare.index + 1
            }
            let target = display.spaces[position - 1]
            guard target.isUser else {
                self.log.info("move-to-space \(n, privacy: .public): Space \(position, privacy: .public) is a fullscreen app. Skipped.")
                return
            }
            guard target.id != display.current.id else {
                self.log.info("move-to-space \(n, privacy: .public): the window is on the target Space already.")
                return
            }
            let to = SpaceKey(display: d.id, space: target.id)
            let ok = await self.spaceManager.move(w.id, toUserSpace: position, on: display)
            self.recordSwitch(ok, what: "move-to-space \(n)")
            guard ok else { return }
            if self.tilingActive, wasTiled {
                if self.state.trees[to] == nil {
                    self.state.trees[to] = TilingTree(root: self.config.rootOrientation(for: d.workArea))
                }
                self.state.transfer(w.id, from: from, to: to)
            }
            if follow {
                let switched = await self.spaceManager.switchTo(userSpace: position, on: display, ticket: followTicket)
                self.recordSpaceSwitch(switched, what: "space \(position)")
                if switched { w.focus() }
            } else if self.tilingActive, self.spaceManager.currentSpace(of: d.id) == from.space,
                      let next = self.state.trees[from]?.focused {
                // Only while the display still shows the old Space. A focus
                // on a hidden window makes macOS switch back to its Space.
                self.windowCache[next]?.focus()
            }
            self.scheduleRefresh()
        }
    }

    /// Records a Space switch result. Only the outcome `.failed` counts as a failure.
    /// A superseded request, a trackpad swipe of the user, or an
    /// out-of-range N changes nothing.
    private func recordSpaceSwitch(_ ok: Bool, what: String) {
        if ok { recordSwitch(true, what: what); return }
        switch spaceManager.lastSwitchOutcome {
        case .superseded?, .interrupted?, .outOfRange?, .alreadyCurrent?:
            log.debug("\(what, privacy: .public): no switch (\(String(describing: self.spaceManager.lastSwitchOutcome), privacy: .public)).")
        default:
            recordSwitch(false, what: what)
        }
    }

    private func recordSwitch(_ ok: Bool, what: String, reason: String = "No strategy verified.") {
        if !ok { log.error("\(what, privacy: .public) failed. \(reason, privacy: .public)") }
        if lastSwitchFailed != !ok {
            lastSwitchFailed = !ok
            onStatusChange?()
        }
    }

    /// Focused window, its display, and its tree key. Syncs the tree first.
    private struct FocusContext {
        let window: AXWindow?
        let display: DisplaySnapshot
        let key: SpaceKey
        let tree: TilingTree
    }

    private func focusedContext() -> FocusContext? {
        let displays = spaceManager.displays()
        guard let d = focusedDisplay(in: displays), d.current.isUser else { return nil }
        let key = SpaceKey(display: d.id, space: d.current.id)
        guard let tree = state.trees[key] else { return nil }
        let w = enumerator.focusedWindow().flatMap { tree.contains($0.id) ? $0 : nil }
        return FocusContext(window: w, display: d, key: key, tree: tree)
    }

    /// Syncs state, mutates the focused tree, and applies its layout.
    private func mutateFocusedTree(_ body: (inout TilingTree) -> Void) {
        guard tilingActive else { return }
        refresh()
        guard let ctx = focusedContext() else { return }
        if let w = ctx.window { state.update(ctx.key) { $0.setFocus(w.id) } }
        state.update(ctx.key, body)
        applyLayout(ctx.key, on: ctx.display)
    }

    private func focus(_ dir: Direction) {
        guard tilingActive else { return }
        refresh()
        guard let ctx = focusedContext() else {
            focusNeighborDisplay(dir, from: focusedDisplay())
            return
        }
        if let w = ctx.window { state.update(ctx.key) { $0.setFocus(w.id) } }
        if let next = state.tree(for: ctx.key).neighbor(dir) {
            state.update(ctx.key) { $0.setFocus(next) }
            applyLayout(ctx.key, on: ctx.display)
            windowCache[next]?.focus()
        } else {
            focusNeighborDisplay(dir, from: ctx.display)
        }
    }

    /// Moves focus to the next display in `dir`. The tree is not walked.
    private func focusMonitor(_ dir: Direction) {
        guard tilingActive else { return }
        refresh()
        focusNeighborDisplay(dir, from: focusedContext()?.display ?? focusedDisplay())
    }

    /// Moves the focused window to the next display in `dir`, into the
    /// tree of that display's current Space. A fullscreen Space there is
    /// skipped. The window keeps focus.
    private func moveToMonitor(_ dir: Direction) {
        guard tilingActive else { return }
        refresh()
        guard let ctx = focusedContext(), let w = ctx.window else { return }
        state.update(ctx.key) { $0.setFocus(w.id) }
        moveToNeighborDisplay(w, from: ctx, dir)
    }

    /// Transfers `w` from `ctx` to the next display in `dir`.
    /// Returns false when no display lies there or it shows a fullscreen Space.
    @discardableResult
    private func moveToNeighborDisplay(_ w: AXWindow, from ctx: FocusContext, _ dir: Direction) -> Bool {
        let displays = spaceManager.displays()
        guard let target = neighborDisplay(of: ctx.display, dir, in: displays),
              target.current.isUser else { return false }
        let to = SpaceKey(display: target.id, space: target.current.id)
        if state.trees[to] == nil {
            state.trees[to] = TilingTree(root: config.rootOrientation(for: target.workArea))
        }
        state.transfer(w.id, from: ctx.key, to: to)
        // SkyLight needs a moment to assign the window to the new display.
        // Until then the Space check must not drop the window from its new tree.
        spaceGraceUntil[w.id] = Date().addingTimeInterval(0.6)
        applyLayout(ctx.key, on: ctx.display)
        applyLayout(to, on: target)
        w.focus()
        scheduleRefresh()
        return true
    }

    private func focusNeighborDisplay(_ dir: Direction, from current: DisplaySnapshot?) {
        guard let current else { return }
        let displays = spaceManager.displays()
        guard let target = neighborDisplay(of: current, dir, in: displays) else { return }
        let key = SpaceKey(display: target.id, space: target.current.id)
        // A fullscreen Space has no tree. Use the tree only for a normal Space.
        if target.current.isUser {
            let tree = state.tree(for: key)
            if let id = tree.focused ?? tree.windows.first, let w = windowCache[id] {
                state.update(key) { $0.setFocus(id) }
                w.focus()
                return
            }
        }
        // No tiled window: focus the front window of that display. This covers
        // a fullscreen Space and a Space that holds only floating windows.
        if let w = enumerator.topWindow(in: target.frame) {
            w.focus()
            return
        }
        log.debug("focus \(dir.rawValue, privacy: .public): the next display has no window.")
    }

    private func move(_ dir: Direction) {
        guard tilingActive else { return }
        refresh()
        guard let ctx = focusedContext(), let w = ctx.window else { return }
        state.update(ctx.key) { $0.setFocus(w.id) }
        var moved = false
        state.update(ctx.key) { moved = $0.moveFocused(dir) }
        if moved {
            applyLayout(ctx.key, on: ctx.display)
            return
        }

        // Root edge: move the window to the next display in `dir`.
        moveToNeighborDisplay(w, from: ctx, dir)
    }

    /// Nearest display whose center lies in direction `dir` from `current`.
    private func neighborDisplay(of current: DisplaySnapshot, _ dir: Direction,
                                 in displays: [DisplaySnapshot]) -> DisplaySnapshot? {
        let cx = current.frame.midX, cy = current.frame.midY
        let candidates = displays.filter { d in
            guard d.id != current.id else { return false }
            let dx = d.frame.midX - cx, dy = d.frame.midY - cy
            switch dir {
            case .left: return dx < 0 && abs(dx) >= abs(dy) / 2
            case .right: return dx > 0 && abs(dx) >= abs(dy) / 2
            case .up: return dy < 0 && abs(dy) >= abs(dx) / 2
            case .down: return dy > 0 && abs(dy) >= abs(dx) / 2
            }
        }
        return candidates.min { a, b in
            score(a, cx, cy, dir) < score(b, cx, cy, dir)
        }
    }

    private func score(_ d: DisplaySnapshot, _ cx: Double, _ cy: Double, _ dir: Direction) -> Double {
        let dx = abs(d.frame.midX - cx), dy = abs(d.frame.midY - cy)
        return dir.orientation == .horizontal ? dx + 2 * dy : dy + 2 * dx
    }

    // MARK: - Focused display

    /// Display that holds keyboard focus: focused window display, then active
    /// menu bar display, then display under the mouse.
    public func focusedDisplay() -> DisplaySnapshot? {
        focusedDisplay(in: spaceManager.displays())
    }

    private func focusedDisplay(in displays: [DisplaySnapshot]) -> DisplaySnapshot? {
        guard !displays.isEmpty else { return nil }
        if displays.count == 1 { return displays[0] }
        let known = Set(displays.map(\.id))

        if Permissions.isAccessibilityTrusted(), let w = enumerator.focusedWindow(),
           let id = displayID(of: w, displays: displays, known: known),
           let d = displays.first(where: { $0.id == id }) {
            return d
        }
        if let id = spaceManager.activeMenuBarDisplay(),
           let d = displays.first(where: { $0.id == id }) {
            return d
        }
        if let info = displayManager.displayUnderMouse(),
           let d = displays.first(where: { $0.id == info.id }) {
            return d
        }
        // Last fallback: convert the AppKit mouse point to AX coordinates.
        let p = NSEvent.mouseLocation
        let mainHeight = NSScreen.screens.first { $0.frame.origin == .zero }?.frame.height
            ?? NSScreen.screens.first?.frame.height ?? 0
        let ax = (x: Double(p.x), y: Double(mainHeight - p.y))
        return displays.first { $0.frame.contains(x: ax.x, y: ax.y) } ?? displays.first
    }
}
