private let popupSettlingPeriod: Duration = .seconds(10)
private let popupRecheckInterval: Duration = .seconds(2)

private struct PopupCheck {
    let nativeStateToken: UInt64
    let firstCheckedAt: ContinuousClock.Instant
    let checkedAt: ContinuousClock.Instant
}

@MainActor private var popupChecks: [UInt32: PopupCheck] = [:]

@MainActor
func normalizeLayoutReason() async throws {
    for workspace in Workspace.all {
        let windows: [Window] = workspace.allLeafWindowsRecursive
        try await _normalizeLayoutReason(workspace: workspace, windows: windows)
    }
    try await _normalizeLayoutReason(workspace: focus.workspace, windows: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self))
    try await validateStillPopups()
}

@MainActor
private func validateStillPopups() async throws {
    let popups = macosPopupWindowsContainer.children.filterIsInstance(of: MacWindow.self)
    let popupIds = popups.map(\.windowId).toSet()
    popupChecks = popupChecks.filter { popupIds.contains($0.key) }
    let candidates = popups.filter(shouldRecheckPopup)
    let promotedIndices = try await withThrowingTaskGroup(of: Int?.self) { group in
        for (index, popup) in candidates.enumerated() {
            let windowLevel = getWindowLevel(for: popup.windowId)
            group.addTask { @Sendable @MainActor in
                let nativeStateToken = popup.nativeStateObservationToken()
                let isWindow = try await popup.isWindowHeuristic(windowLevel)
                let now = ContinuousClock.now
                popupChecks[popup.windowId] = PopupCheck(
                    nativeStateToken: nativeStateToken,
                    firstCheckedAt: popupChecks[popup.windowId]?.firstCheckedAt ?? now,
                    checkedAt: now,
                )
                return isWindow ? index : nil
            }
        }
        var result: [Int] = []
        for try await index in group {
            if let index { result.append(index) }
        }
        return result.sorted()
    }
    for index in promotedIndices {
        let popup = candidates[index]
        guard popup.parent === macosPopupWindowsContainer else { continue }
        popupChecks[popup.windowId] = nil
        try await popup.relayoutWindow(on: focus.workspace)
        try await tryOnWindowDetected(popup)
    }
}

@MainActor
private func shouldRecheckPopup(_ popup: MacWindow) -> Bool {
    guard let lastCheck = popupChecks[popup.windowId] else { return true }
    let now = ContinuousClock.now
    return lastCheck.nativeStateToken != popup.nativeStateObservationToken() ||
        now - lastCheck.firstCheckedAt < popupSettlingPeriod ||
        now - lastCheck.checkedAt >= popupRecheckInterval
}

@MainActor
private func _normalizeLayoutReason(workspace: Workspace, windows: [Window]) async throws {
    // Phase 1: gather native state. Windows with an intact event-invalidated cache are answered
    // synchronously; only windows whose state may have changed (a moved/resized/miniaturized/
    // deminiaturized event arrived since the last observation) go over AX, with one concurrent
    // task per window so round-trips to different apps overlap instead of serializing.
    // Phase 2: apply tree mutations sequentially to keep binding order deterministic.
    var axState = [(isMacosFullscreen: Bool, isMacosMinimized: Bool)?](repeating: nil, count: windows.count)
    try await withThrowingTaskGroup(of: (Int, Bool, Bool)?.self) { group in
        for (index, window) in windows.enumerated() {
            if let cachedFullscreen = window.lastKnownNativeFullscreen,
               let cachedMinimized = window.lastKnownNativeMinimized
            {
                axState[index] = (cachedFullscreen, cachedMinimized)
                continue
            }
            group.addTask { @Sendable @MainActor in
                let observationToken = window.nativeStateObservationToken()
                guard let isMacosFullscreen = try await window.isMacosFullscreen else { return nil }
                let isMacosMinimized = try await (!isMacosFullscreen).andAsync { @MainActor @Sendable in try await window.isMacosMinimized }
                // Token-guarded: a transition that completed while these round-trips were in
                // flight already consumed its invalidation events; writing the pre-transition
                // values back would look valid forever.
                window.recordObservedNativeState(fullscreen: isMacosFullscreen, minimized: isMacosMinimized, token: observationToken)
                return (index, isMacosFullscreen, isMacosMinimized)
            }
        }
        for try await observation in group {
            guard let (index, isFullscreen, isMinimized) = observation else { continue }
            axState[index] = (isFullscreen, isMinimized)
        }
    }
    for (index, window) in windows.enumerated() {
        guard let (isMacosFullscreen, isMacosMinimized) = axState[index], window.parent != nil else { continue }
        // Safe cast rather than macAppUnsafe: identical in production (all windows are
        // MacWindow), and non-Mac windows (tests) are simply never "windows of a hidden app".
        let isMacosWindowOfHiddenApp = !isMacosFullscreen && !isMacosMinimized &&
            !config.automaticallyUnhideMacosHiddenApps && (window.app as? MacApp)?.nsApp.isHidden == true
        switch window.layoutReason {
            case .standard:
                switch true {
                    case isMacosFullscreen:
                        window.rememberMacOsLayoutOrigin()
                        window.bind(to: workspace.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    case isMacosMinimized:
                        window.rememberMacOsLayoutOrigin(detachFromWorkspace: true)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case isMacosWindowOfHiddenApp:
                        window.rememberMacOsLayoutOrigin()
                        window.bind(to: workspace.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                    default: break
                }
            case .macos(let prevParentKind, let prevWorkspaceName):
                let home = window.nodeWorkspace ?? prevWorkspaceName.flatMap { Workspace.existing(byName: $0) } ?? workspace
                switch true {
                    case isMacosFullscreen:
                        if window.parent is MacosFullscreenWindowsContainer { continue }
                        window.bind(to: home.macOsNativeFullscreenWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                        window.rememberMacOsLayoutOrigin()
                    case isMacosMinimized:
                        if window.parent is MacosMinimizedWindowsContainer { continue }
                        window.rememberMacOsLayoutOrigin(detachFromWorkspace: true)
                        window.bind(to: macosMinimizedWindowsContainer, adaptiveWeight: 1, index: INDEX_BIND_LAST)
                    case isMacosWindowOfHiddenApp:
                        if window.parent is MacosHiddenAppsWindowsContainer { continue }
                        window.bind(to: home.macOsNativeHiddenAppsWindowsContainer, adaptiveWeight: WEIGHT_DOESNT_MATTER, index: INDEX_BIND_LAST)
                        window.rememberMacOsLayoutOrigin()
                    default:
                        try await exitMacOsNativeUnconventionalState(
                            window: window,
                            prevParentKind: prevParentKind,
                            prevWorkspaceName: prevWorkspaceName,
                            workspace: workspace,
                        )
                }
        }
    }
}

@MainActor
func exitMacOsNativeUnconventionalState(
    window: Window,
    prevParentKind: NonLeafTreeNodeKind,
    prevWorkspaceName: String?,
    workspace fallbackWorkspace: Workspace,
) async throws {
    window.layoutReason = .standard
    let workspace = prevWorkspaceName
        .flatMap { Workspace.existing(byName: $0) }
        ?? fallbackWorkspace
    workspace.seedMonitorIfNeeded(fallbackWorkspace.workspaceMonitor)
    switch prevParentKind {
        case .workspace:
            window.bindAsFloatingWindow(to: workspace)
        case .tilingContainer:
            try await window.relayoutWindow(on: workspace, forceTile: true)
        case .macosPopupWindowsContainer: // Since the window was minimized/fullscreened it was mistakenly detected as popup. Relayout the window
            try await window.relayoutWindow(on: workspace)
        case .macosMinimizedWindowsContainer, .macosFullscreenWindowsContainer, .macosHiddenAppsWindowsContainer: // wtf case, should never be possible. But If encounter it, let's just re-layout window
            try await window.relayoutWindow(on: workspace)
    }
}
