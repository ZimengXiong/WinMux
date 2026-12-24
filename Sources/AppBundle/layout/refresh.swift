import AppKit
import Common

@MainActor
private var activeRefreshTask: Task<(), any Error>? = nil

private struct RefreshRequest {
    var event: RefreshSessionEvent
    var optimisticallyPreLayoutWorkspaces: Bool
    var sourcePids: Set<pid_t>?

    func merging(_ new: RefreshRequest) -> RefreshRequest {
        RefreshRequest(
            event: mergeRefreshEvents(event, new.event),
            optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces || new.optimisticallyPreLayoutWorkspaces,
            sourcePids: mergeSourcePids(sourcePids, new.sourcePids),
        )
    }
}

private func mergeSourcePids(_ old: Set<pid_t>?, _ new: Set<pid_t>?) -> Set<pid_t>? {
    guard let old, let new else { return nil }
    return old.union(new)
}

private let maxScopedWindowProbeAge: Duration = .seconds(10)

@MainActor
private var lastFullWindowProbe: ContinuousClock.Instant? = nil

@MainActor
private var activeScheduledRefresh: RefreshRequest? = nil

@MainActor
private var activeScheduledRefreshGeneration: UInt64 = 0

@MainActor
private var scheduledRefreshOverrideForTests: (@MainActor @Sendable (RefreshSessionEvent, Bool) async throws -> Void)? = nil

@MainActor
private var refreshOverrideForTests: (@MainActor @Sendable () async throws -> Void)? = nil

@MainActor
private var normalizeLayoutReasonOverrideForTests: (@MainActor @Sendable () async throws -> Void)? = nil

private func isAxGeometryRefreshEvent(_ event: RefreshSessionEvent) -> Bool {
    guard case .ax(let notif) = event else { return false }
    return notif == kAXMovedNotification as String || notif == kAXResizedNotification as String
}

private func shouldDropScheduledRefresh(_ newEvent: RefreshSessionEvent, activeEvent: RefreshSessionEvent?) -> Bool {
    guard isAxGeometryRefreshEvent(newEvent), let activeEvent else { return false }
    if isAxGeometryRefreshEvent(activeEvent) {
        return true
    }
    if case .resetManipulatedWithMouse = activeEvent {
        return true
    }
    return false
}

@MainActor
func shouldSyncFocusBackToMacOs(
    nativeFocused: Window?,
    frontmostActivationPolicy: NSApplication.ActivationPolicy?,
    frontmostPid: pid_t? = nil,
) -> Bool {
    if nativeFocused?.participatesInWorkspaceFocus == false {
        return false
    }
    if nativeFocused == nil && frontmostActivationPolicy == .accessory {
        return false
    }
    if nativeFocused == nil, let frontmostPid, isStoredFocusNativeFullscreen(appPid: frontmostPid) {
        return false
    }
    return !isUnminimizeRequested
}

@MainActor
private var pendingRefreshRequest: RefreshRequest? = nil

/// When two refresh requests coalesce, keep the event whose session does more work, so the
/// follow-up session covers the requirements of every event that arrived while one was running.
private func mergeRefreshEvents(_ old: RefreshSessionEvent, _ new: RefreshSessionEvent) -> RefreshSessionEvent {
    func score(_ e: RefreshSessionEvent) -> Int {
        // Reassertion outranks the rest: wake-from-sleep is the only event that re-parks drifted
        // hidden windows, and it ties with (so used to be replaced by) the activeSpaceDidChange
        // and leftMouseUp events that routinely arrive right after a wake. Exclude .startup so
        // later events aren't downgraded into startup placement/callback semantics.
        (!e.isStartup && e.requiresHiddenWindowsReassertion ? 4 : 0) +
            (e.requiresWindowRefreshBarrier ? 2 : 0) +
            (e.canReuseLastAppliedWindowFrames ? 0 : 1)
    }
    return score(new) >= score(old) ? new : old
}

@MainActor
func scheduleRefreshSession(
    _ event: RefreshSessionEvent,
    optimisticallyPreLayoutWorkspaces: Bool = false,
    sourcePid: pid_t? = nil,
) {
    scheduleRefresh(RefreshRequest(
        event: event,
        optimisticallyPreLayoutWorkspaces: optimisticallyPreLayoutWorkspaces,
        sourcePids: sourcePid.map { [$0] },
    ))
}

@MainActor
private func scheduleRefresh(_ request: RefreshRequest) {
    let event = request.event
    // Only a *pending* geometry/reset session makes a new geometry event redundant: it hasn't
    // started yet, so it will observe this move. The *active* one may already be past its layout
    // pass, and dropping against it lost the last kAXMoved/kAXResized of an app that resizes its
    // own tiled window (session restore, Electron) right after we laid it out, leaving the window
    // off-layout until some unrelated event. Such events coalesce into the pending follow-up.
    if shouldDropScheduledRefresh(event, activeEvent: pendingRefreshRequest?.event) {
        let pendingSourcePids = pendingRefreshRequest?.sourcePids
        pendingRefreshRequest?.sourcePids = mergeSourcePids(pendingSourcePids, request.sourcePids)
        debugFocusLog("scheduleRefreshSession dropped event=\(event) active=\(activeScheduledRefresh?.event.description ?? "nil") pending=\(pendingRefreshRequest?.event.description ?? "nil")")
        return
    }
    // Coalesce instead of cancel-and-restart: cancelling the in-flight session on every event
    // meant that during event bursts (app launch, window storms) the refresh kept restarting
    // and never completed until the burst quieted down. Let the active session finish, then
    // run a single follow-up session on behalf of all events that arrived in the meantime.
    if activeRefreshTask != nil {
        pendingRefreshRequest = pendingRefreshRequest?.merging(request) ?? request
        return
    }
    activeScheduledRefreshGeneration += 1
    let generation = activeScheduledRefreshGeneration
    activeScheduledRefresh = request
    let override = scheduledRefreshOverrideForTests
    activeRefreshTask = Task { @MainActor in
        defer {
            // Generation mismatch means someone took over (light session, test setup); they are
            // responsible for the next refresh, so don't drain the pending request from here.
            if activeScheduledRefreshGeneration == generation {
                activeRefreshTask = nil
                activeScheduledRefresh = nil
                if let pending = pendingRefreshRequest {
                    pendingRefreshRequest = nil
                    scheduleRefresh(pending)
                }
            }
        }
        do {
            try checkCancellation()
            if let override {
                try await override(event, request.optimisticallyPreLayoutWorkspaces)
            } else {
                try await runRefreshSessionBlocking(
                    event,
                    optimisticallyPreLayoutWorkspaces: request.optimisticallyPreLayoutWorkspaces,
                    sourcePids: request.sourcePids,
                )
            }
        } catch is CancellationError {
            return
        }
    }
}

@MainActor
func runRefreshSessionBlocking(
    _ event: RefreshSessionEvent,
    layoutWorkspaces shouldLayoutWorkspaces: Bool = true,
    optimisticallyPreLayoutWorkspaces: Bool = false,
    sourcePids: Set<pid_t>? = nil,
) async throws {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if !TrayMenuModel.shared.isEnabled { return }
    repairWorkspaceViewports()
    let focusSnapshot = captureRefreshSessionFocusSnapshot()
    debugFocusLog("runRefreshSessionBlocking begin event=\(event) snapshot=\(debugDescribe(focusSnapshot))")
    try await $refreshSessionEvent.withValue(event) {
        try await $_isStartup.withValue(event.isStartup) {
            try await $_refreshSessionFocusSnapshot.withValue(focusSnapshot) {
                let frontmostApp = isUnitTest ? nil : NSWorkspace.shared.frontmostApplication
                let frontmostActivationPolicy = isUnitTest ? .regular : frontmostApp?.activationPolicy
                let frontmostPid = isUnitTest ? appForTests?.pid : frontmostApp?.processIdentifier
                let nativeFocused = try await getNativeFocusedWindow()
                try checkCancellation()
                let couldFocusNativeFocused = nativeFocused?.toLiveFocusOrNil() != nil
                if let nativeFocused { try await debugWindowsIfRecording(nativeFocused) }
                updateFocusCache(nativeFocused)
                try checkCancellation()

                if shouldLayoutWorkspaces && optimisticallyPreLayoutWorkspaces { try await layoutWorkspaces() }
                try checkCancellation()

                refreshModel()
                if event.requiresWindowRefreshBarrier {
                    if let refreshOverrideForTests {
                        try await refreshOverrideForTests()
                    } else {
                        try await refresh(probedPids: scopedWindowProbePids(event, sourcePids: sourcePids))
                    }
                    try checkCancellation()
                    gcMonitors()
                }

                if event.requiresLayoutReasonNormalization {
                    if let normalizeLayoutReasonOverrideForTests {
                        try await normalizeLayoutReasonOverrideForTests()
                    } else {
                        try await normalizeLayoutReason()
                    }
                    try checkCancellation()
                    focusWindowThatBecameFocusable(nativeFocused: nativeFocused, couldFocusNativeFocused: couldFocusNativeFocused)
                    refreshModel()
                }
                // Must run after normalizeLayoutReason(): that is what moves a window that just
                // went fullscreen into the workspace's fullscreen container, which is where the
                // suppression reads it from.
                updateNativeFullscreenChromeSuppression()
                if shouldLayoutWorkspaces {
                    try await layoutWorkspaces()
                    try checkCancellation()
                    if shouldSyncFocusBackToMacOs(
                        nativeFocused: nativeFocused,
                        frontmostActivationPolicy: frontmostActivationPolicy,
                        frontmostPid: frontmostPid,
                    ) {
                        let logicalFocused = nativeFocusTarget
                        if logicalFocused?.windowId != nativeFocused?.windowId {
                            debugFocusLog(
                                "runRefreshSessionBlocking syncFocus event=\(event) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") logicalFocused=\(logicalFocused?.windowId.description ?? "nil")"
                            )
                            logicalFocused?.revealAndNativeFocus()
                        } else {
                            debugFocusLog(
                                "runRefreshSessionBlocking skipSyncFocus event=\(event) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") logicalFocused=\(logicalFocused?.windowId.description ?? "nil")"
                            )
                        }
                    }
                }
                await updateWorkspaceSidebarModel()
                SecureInputPanel.shared.refresh()
                await updateWindowTabModel()
                debugFocusLog("runRefreshSessionBlocking end event=\(event) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") focus=\(debugDescribe(focus))")
            }
        }
    }
}

@MainActor
func runLightSession<T>(
    _ event: RefreshSessionEvent,
    _: RunSessionGuard,
    shouldSchedulePostRefresh: Bool = true,
    body: @MainActor () async throws -> T,
) async throws -> T {
    let state = signposter.beginInterval(#function, "event: \(event) axTaskLocalAppThreadToken: \(axTaskLocalAppThreadToken?.idForDebug)")
    defer { signposter.endInterval(#function, state) }
    if var cancelled = activeScheduledRefresh, !cancelled.event.isStartup,
       cancelled.event.requiresWindowRefreshBarrier || cancelled.event.requiresHiddenWindowsReassertion
    {
        cancelled.optimisticallyPreLayoutWorkspaces = false
        pendingRefreshRequest = pendingRefreshRequest?.merging(cancelled) ?? cancelled
    }
    activeRefreshTask?.cancel() // Give priority to runSession
    activeRefreshTask = nil
    activeScheduledRefresh = nil
    // Invalidate the cancelled task's generation so its defer doesn't spawn a coalesced
    // follow-up session in the middle of this light session. The post-refresh scheduled at
    // the end of the light session (or any later event) picks the pending request up instead.
    activeScheduledRefreshGeneration += 1
    var postRefreshEvent: RefreshSessionEvent? = nil
    defer { scheduleRefreshAfterLightSession(postRefreshEvent) }
    repairWorkspaceViewports()
    let focusSnapshot = captureRefreshSessionFocusSnapshot()
    debugFocusLog("runLightSession begin event=\(event) snapshot=\(debugDescribe(focusSnapshot))")
    let result = try await $refreshSessionEvent.withValue(event) {
        try await $_isStartup.withValue(event.isStartup) {
            try await $_refreshSessionFocusSnapshot.withValue(focusSnapshot) {
                let nativeFocused = try await getNativeFocusedWindow()
                try checkCancellation()
                if let nativeFocused { try await debugWindowsIfRecording(nativeFocused) }
                updateFocusCache(nativeFocused)
                try checkCancellation()
                let focusBefore = nativeFocusTarget

                refreshModel()
                let result = try await body()
                try checkCancellation()
                refreshModel()

                let focusAfter = nativeFocusTarget

                updateNativeFullscreenChromeSuppression()
                try await layoutWorkspaces()
                try checkCancellation()
                if focusBefore != focusAfter && nativeFocusTarget == focusAfter {
                    focusAfter?.revealAndNativeFocus()
                }
                await updateWorkspaceSidebarModel()
                SecureInputPanel.shared.refresh()
                await updateWindowTabModel()
                debugFocusLog("runLightSession end event=\(event) nativeFocused=\(nativeFocused?.windowId.description ?? "nil") focusBefore=\(focusBefore?.windowId.description ?? "nil") focusAfter=\(focusAfter?.windowId.description ?? "nil") logicalFocus=\(debugDescribe(focus))")
                return result
            }
        }
    }
    if shouldSchedulePostRefresh { postRefreshEvent = event }
    return result
}

@MainActor
private func scheduleRefreshAfterLightSession(_ postRefreshEvent: RefreshSessionEvent?) {
    let postRefresh = postRefreshEvent.map {
        RefreshRequest(event: $0, optimisticallyPreLayoutWorkspaces: false, sourcePids: nil)
    }
    guard activeRefreshTask == nil, let pending = pendingRefreshRequest, postRefresh?.event.isStartup != true else {
        if let postRefresh { scheduleRefresh(postRefresh) }
        return
    }
    pendingRefreshRequest = nil
    scheduleRefresh(postRefresh.map(pending.merging) ?? pending)
}

@MainActor
func setScheduledRefreshOverrideForTests(
    _ override: (@MainActor @Sendable (RefreshSessionEvent, Bool) async throws -> Void)?
) {
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
    activeScheduledRefresh = nil
    pendingRefreshRequest = nil
    scheduledRefreshOverrideForTests = override
}

@MainActor
func setBlockingRefreshOverridesForTests(
    refresh: (@MainActor @Sendable () async throws -> Void)? = nil,
    normalizeLayoutReason: (@MainActor @Sendable () async throws -> Void)? = nil,
) {
    activeRefreshTask?.cancel()
    activeRefreshTask = nil
    activeScheduledRefresh = nil
    pendingRefreshRequest = nil
    refreshOverrideForTests = refresh
    normalizeLayoutReasonOverrideForTests = normalizeLayoutReason
}

@MainActor
func waitForScheduledRefreshForTests() async throws {
    // A completing session may schedule a coalesced follow-up session; drain until quiet.
    for _ in 0 ..< 100 {
        guard let task = activeRefreshTask else { return }
        activeRefreshTask = nil
        try await task.value
    }
}

struct RunSessionGuard: Sendable {
    @MainActor
    static var isServerEnabled: RunSessionGuard? { TrayMenuModel.shared.isEnabled ? forceRun : nil }
    @MainActor
    static func isServerEnabled(orIsEnableCommand command: (any Command)?) -> RunSessionGuard? {
        command is EnableCommand ? .forceRun : .isServerEnabled
    }
    @MainActor
    static func checkServerIsEnabledOrDie(
        file: StaticString = #fileID,
        line: Int = #line,
        column: Int = #column,
        function: String = #function,
    ) -> RunSessionGuard {
        .isServerEnabled ?? dieT("server is disabled", file: file, line: line, column: column, function: function)
    }
    static let forceRun = RunSessionGuard()
    private init() {}
}

@MainActor
func refreshModel() {
    Workspace.reconcileWorkspaceState()
    checkOnFocusChangedCallbacks()
    normalizeContainers()
}

@MainActor
private func scopedWindowProbePids(_ event: RefreshSessionEvent, sourcePids: Set<pid_t>?) -> Set<pid_t>? {
    guard case .ax = event, let sourcePids, let lastFullWindowProbe,
          ContinuousClock.now - lastFullWindowProbe < maxScopedWindowProbeAge
    else { return nil }
    guard let frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return sourcePids }
    return sourcePids.union([frontmostPid])
}

@MainActor
private func refresh(probedPids: Set<pid_t>?) async throws {
    // Garbage collect terminated apps and windows before working with all windows
    let mapping = try await MacApp.refreshAllAndGetAliveWindowIds(
        frontmostAppBundleId: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
        probedPids: probedPids,
    )
    let aliveWindowIds = mapping.values.flatMap { $0 }.toSet()

    for window in MacWindow.allWindows {
        if !aliveWindowIds.contains(window.windowId) {
            window.garbageCollect(skipClosedWindowsCache: false)
        }
    }
    // One task per app so the per-window AX round-trips of different apps overlap;
    // a single slow app no longer delays every other app's window registration.
    try await withThrowingTaskGroup(of: Void.self) { group in
        for (app, windowIds) in mapping {
            group.addTask { @Sendable @MainActor in
                for windowId in windowIds {
                    try await MacWindow.getOrRegister(windowId: windowId, macApp: app)
                }
            }
        }
        try await group.waitForAll()
    }
    // Floating windows are the only windows whose real frame can't be derived from the applied
    // layout, and some synchronous consumers (interaction-opacity parking, agent pane info)
    // read the cached rect directly. Re-warm just the ones invalidated by move/resize events —
    // typically none — instead of polling every window's frame each barrier.
    let staleFloatingWindows = Workspace.all.flatMap { workspace in
        workspace.floatingWindows.filter { $0.lastKnownActualRect == nil }
    }
    if !staleFloatingWindows.isEmpty {
        try await withThrowingTaskGroup(of: Void.self) { group in
            for window in staleFloatingWindows {
                group.addTask { @Sendable @MainActor in
                    _ = try? await window.getAxRect()
                }
            }
            try await group.waitForAll()
        }
    }
    if probedPids == nil {
        lastFullWindowProbe = .now
        finalizePersistedFrozenWorldAfterRefresh(aliveWindowIds: aliveWindowIds)
    }

    // Garbage collect workspaces after apps, because workspaces contain apps.
    Workspace.reconcileWorkspaceState()
}

func refreshObs(_: AXObserver, _ ax: AXUIElement, notif: CFString, _: UnsafeMutableRawPointer?) {
    let notif = notif as String
    if notif == kAXFocusedWindowChangedNotification as String || notif == kAXUIElementDestroyedNotification as String {
        debugFocusLog("refreshObs notif=\(notif)")
    }
    // Minimize state changed: drop the event-invalidated native-state cache for this window so
    // the next normalizeLayoutReason pass fetches it live. containingWindowId runs here on the
    // app's AX thread, not on the main thread.
    let isMinimizeStateNotif =
        notif == kAXWindowMiniaturizedNotification as String || notif == kAXWindowDeminiaturizedNotification as String
    let invalidateNativeStateWindowId: UInt32? = isMinimizeStateNotif ? ax.containingWindowId() : nil
    // A busy app can time out the windowId resolution. Losing this invalidation would poison
    // the cache permanently (a minimized window emits no further geometry events), so fall
    // back to invalidating every window of the emitting app.
    let invalidateNativeStateAppPid: pid_t? =
        isMinimizeStateNotif && invalidateNativeStateWindowId == nil ? axTaskLocalAppThreadToken?.pid : nil
    let sourcePid = axTaskLocalAppThreadToken?.pid
    Task { @MainActor in
        if let invalidateNativeStateWindowId {
            Window.get(byId: invalidateNativeStateWindowId)?.invalidateLastKnownNativeState()
        } else if let invalidateNativeStateAppPid {
            for window in MacWindow.allWindows where window.macApp.pid == invalidateNativeStateAppPid {
                window.invalidateLastKnownNativeState()
            }
        }
        if !TrayMenuModel.shared.isEnabled { return }
        scheduleRefreshSession(.ax(notif), sourcePid: sourcePid)
    }
}

enum OptimalHideCorner {
    case bottomLeftCorner, bottomRightCorner
}

@MainActor
private func unhideFromCornerIfShown(_ window: MacWindow) {
    if shouldKeepWindowHiddenForVisibleWorkspaceLayout(window) { return }
    let wasHidden = window.isHiddenInCorner
    window.unhideFromCorner()
    if wasHidden && !window.isHiddenInCorner {
        window.recordAuthoritativeActualRect(nil)
    }
}

@MainActor
private func layoutWorkspaces() async throws {
    if !TrayMenuModel.shared.isEnabled {
        for workspace in Workspace.all {
            workspace.allLeafWindowsRecursive.filterIsInstance(of: MacWindow.self).forEach(unhideFromCornerIfShown)
            try await workspace.layoutWorkspace() // Unhide tiling windows from corner
        }
        return
    }
    let monitors = monitors
    var monitorToOptimalHideCorner: [CGPoint: OptimalHideCorner] = [:]
    for monitor in monitors {
        let xOff = monitor.width * 0.1
        let yOff = monitor.height * 0.1
        // brc = bottomRightCorner
        let brc1 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: -yOff)
        let brc2 = monitor.rect.bottomRightCorner + CGPoint(x: -xOff, y: 2)
        let brc3 = monitor.rect.bottomRightCorner + CGPoint(x: 2, y: 2)

        // blc = bottomLeftCorner
        let blc1 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: -yOff)
        let blc2 = monitor.rect.bottomLeftCorner + CGPoint(x: xOff, y: 2)
        let blc3 = monitor.rect.bottomLeftCorner + CGPoint(x: -2, y: 2)

        func contains(_ monitor: Monitor, _ point: CGPoint) -> Int { monitor.rect.contains(point) ? 1 : 0 }
        let important = 10

        let corner: OptimalHideCorner =
            monitors.sumOfInt { contains($0, blc1) + contains($0, blc2) + important * contains($0, blc3) } <
            monitors.sumOfInt { contains($0, brc1) + contains($0, brc2) + important * contains($0, brc3) }
            ? .bottomLeftCorner
            : .bottomRightCorner
        monitorToOptimalHideCorner[monitor.rect.topLeftCorner] = corner
    }

    // to reduce flicker, first unhide visible workspaces, then hide invisible ones
    for monitor in monitors {
        let workspace = monitor.activeWorkspace
        workspace.allLeafWindowsRecursive.filterIsInstance(of: MacWindow.self).forEach(unhideFromCornerIfShown)
        try await workspace.layoutWorkspace()
        try checkCancellation()
    }
    for workspace in Workspace.all where !workspace.isVisible {
        let corner = monitorToOptimalHideCorner[workspace.workspaceMonitor.rect.topLeftCorner] ?? .bottomRightCorner
        let shouldReassertHiddenWindows = refreshSessionEvent?.requiresHiddenWindowsReassertion == true
        for window in workspace.allLeafWindowsRecursive {
            guard let macWindow = window as? MacWindow, macWindow.nodeWorkspace?.isVisible == false else { continue }
            let rectBeforeParking = macWindow.lastKnownActualRect ?? macWindow.lastAppliedLayoutPhysicalRect
            macWindow.lastAppliedLayoutPhysicalRect = nil
            macWindow.lastAppliedLayoutVirtualRect = nil
            // A nil cached rect means a geometry event arrived since the window was last
            // observed — including our own parking move, but also an app repositioning its
            // parked window (document restore, [NSWindow center], ...). Re-observe and
            // re-park exactly those windows: this keeps the drift self-heal the old
            // reassert-everything-on-every-event behavior provided, while windows with a
            // confirmed parked position cost nothing.
            let geometryUnconfirmed = macWindow.lastKnownActualRect == nil
            if geometryUnconfirmed {
                if !macWindow.isHiddenInCorner, let rectBeforeParking {
                    macWindow.recordAuthoritativeActualRect(rectBeforeParking)
                } else {
                    _ = try? await macWindow.getAxRect()
                    guard macWindow.nodeWorkspace?.isVisible == false else { continue }
                }
            }
            try await macWindow.hideInCorner(corner, force: shouldReassertHiddenWindows || geometryUnconfirmed)
            if let shownWorkspace = macWindow.nodeWorkspace, shownWorkspace.isVisible, macWindow.isHiddenInCorner {
                unhideFromCornerIfShown(macWindow)
                macWindow.lastAppliedLayoutPhysicalRect = nil
                try await shownWorkspace.layoutWorkspace()
            }
        }
    }
}

@MainActor
private func shouldKeepWindowHiddenForVisibleWorkspaceLayout(_ window: Window) -> Bool {
    guard let tabGroup = window.nearestWindowTabGroup, tabGroup.usesWindowTabBehavior else { return false }
    return tabGroup.tabActiveWindow != window
}

@MainActor
private func normalizeContainers() {
    // Can't do it only for visible workspace because most of the commands support --window-id and --workspace flags
    for workspace in Workspace.all {
        workspace.normalizeContainers()
    }
}
