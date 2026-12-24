@testable import AppBundle
import AppKit
import Common

@MainActor
final class SimWorld {
    private(set) var windows: [UInt32: TestWindow] = [:] {
        didSet { windowRegistryForTests = windows }
    }
    private(set) var dead: [TestWindow] = []
    private(set) var observations: [UInt32: (fullscreen: Bool, minimized: Bool, token: UInt64)] = [:]
    private(set) var displays: [SimDisplay]
    private var nativeOrder: [UInt32] = []
    private var hasPendingChanges = false
    private var event: RefreshSessionEvent = .ax(kAXWindowCreatedNotification as String)

    init(displays: [SimDisplay]) {
        self.displays = displays
        setUpWorkspacesForTests()
        TestApp.resetAll()
        TrayMenuModel.shared.isEnabled = true
        appForTests = TestApp.withPid(1)
        config.automaticallyTileNewWindows = true
        config.autoAddNewWindowsToTabGroup = false
        config.defaultRootContainerLayout = .tiles
        config.onFocusChanged = []
        config.onFocusedMonitorChanged = []
        config.execOnWorkspaceChange = []
        config.workspaceToMonitorForceAssignment = [:]
        config.workspaceSidebar.enabled = false
        config.workspaceSidebar.workspaceLabels = [:]
        config.workspaceSidebar.projectLabels = [:]
        for container in [macosMinimizedWindowsContainer, macosPopupWindowsContainer] as [TreeNode] {
            for child in container.children { child.unbindFromParent() }
        }
        let main = displays.first { $0.main == true } ?? displays[0]
        setMonitorsForTests([main.monitor(id: 1)])
        resetWinMuxWorkspaceStateForTests()
        windowRegistryForTests = [:]
        let start = Workspace.get(byName: "start")
        check(start.focusWorkspace())
        resetFocusHistoryForTests()
        resetFocusCacheForTests()
        plug(displays)
        setBlockingRefreshOverridesForTests(refresh: { [weak self] in
            self?.collectDeadWindows()
            Workspace.reconcileWorkspaceState()
        })
        refreshModel()
    }

    static func tearDown() {
        setBlockingRefreshOverridesForTests()
        setUpWorkspacesForTests()
        TestApp.resetAll()
        appForTests = nil
        windowRegistryForTests = nil
        resetFocusHistoryForTests()
    }

    func apply(_ step: SimStep) async throws -> [String] {
        switch step.op {
            case .expect:
                return mismatches(step)
            case .close:
                return try await close(step)
            default:
                try await perform(step)
                guard step.settle ?? true else {
                    hasPendingChanges = true
                    return []
                }
                return try await settle(stalled: Set(step.stalled ?? []))
        }
    }

    func settle(stalled: Set<UInt32> = []) async throws -> [String] {
        for id in stalled {
            windows[id]?.axFault = { query in query == .rect ? .answer : .missing }
        }
        hasPendingChanges = !stalled.isEmpty
        prevFocusedWorkspaceDate = .distantPast
        let event = event
        self.event = .ax(kAXWindowCreatedNotification as String)
        try await runRefreshSessionBlocking(event)
        for id in stalled { windows[id]?.axFault = nil }
        if nativeFocused == nil { focus.windowOrNil?.nativeFocus() }
        noteNativeFocus()
        var problems = violations()
        let before = snapshot()
        Workspace.reconcileWorkspaceState()
        if snapshot() != before {
            problems.append("a second reconcile changed the world from \(before) to \(snapshot())")
        }
        return problems
    }

    var nativeFocused: TestWindow? { (appForTests as? TestApp)?.focusedWindow as? TestWindow }

    func snapshot() -> SimSnapshot {
        let focus = focus
        var visible: [String: String] = [:]
        for (id, viewport) in winMuxWorkspaceState.monitorViewportsById {
            guard let workspace = viewport.activeWorkspaceId.flatMap({ winMuxWorkspaceState.workspaceById[$0] }) else { continue }
            visible["\(Int(id.topLeftCorner.x)),\(Int(id.topLeftCorner.y))"] = workspace.name
        }
        return SimSnapshot(
            focusedWindow: focus.windowOrNil?.windowId,
            focusedWorkspace: focus.workspace.name,
            visible: visible,
            workspaces: Dictionary(uniqueKeysWithValues: Workspace.all.map { ($0.name, $0.allLeafWindowsRecursive.map(\.windowId).sorted()) }),
            projects: Dictionary(uniqueKeysWithValues: Workspace.all.map { ($0.name, $0.projectId.rawValue) }),
            minimized: macosMinimizedWindowsContainer.children.filterIsInstance(of: Window.self).map(\.windowId).sorted(),
            labels: config.workspaceSidebar.workspaceLabels,
        )
    }

    private func perform(_ step: SimStep) async throws {
        switch step.op {
            case .open: open(step)
            case .native: try changeNativeState(step)
            case .activate:
                if step.window == nil {
                    (appForTests as? TestApp)?.focusedWindow = nil
                } else {
                    raise(try window(step))
                }
            case .config:
                if let force = step.force {
                    config.workspaceToMonitorForceAssignment = force.mapValues { $0.map(\.description) }
                }
                if let persistent = step.persistent {
                    config.persistentWorkspaces = .init(persistent)
                }
                event = .configAutoReload
            case .displays:
                plug(step.monitors ?? displays)
                event = .globalObserver(NSApplication.didChangeScreenParametersNotification.rawValue)
            case .wake:
                event = .globalObserver(NSWorkspace.didWakeNotification.rawValue)
            case .observe:
                let window = try window(step)
                observations[window.windowId] = (window.nativeIsMacosFullscreen, window.nativeIsMacosMinimized, window.nativeStateObservationToken())
            case .observed:
                let window = try window(step)
                guard let observed = observations.removeValue(forKey: window.windowId), step.timeout != true else { return }
                window.recordObservedNativeState(fullscreen: observed.fullscreen, minimized: observed.minimized, token: observed.token)
            case .idle:
                resetNewWindowReturnTargetForTests()
            case .sleep, .expect, .close:
                break
            case .focusWindow, .focusWorkspace, .moveWindow, .blank, .rename, .deleteWorkspace, .moveWorkspace,
                 .newProject, .switchProject, .deleteProject:
                try await runLightSession(.hotkeyBinding, .forceRun, shouldSchedulePostRefresh: false) {
                    try runCommand(step)
                }
                noteNativeFocus()
        }
    }

    private func runCommand(_ step: SimStep) throws {
        switch step.op {
            case .focusWindow:
                _ = try window(step).focusWindow()
            case .focusWorkspace:
                _ = target(step.workspace.orDie()).focusWorkspace()
            case .moveWindow:
                let window = try window(step)
                guard window.nodeWorkspace != nil else { return }
                _ = moveWindowToWorkspace(window, target(step.workspace.orDie()), CmdIo(stdin: .emptyStdin), focusFollowsWindow: false, failIfNoop: false)
            case .blank:
                let current = focus.workspace
                _ = createBlankWorkspace(projectId: current.projectId, monitor: current.workspaceMonitor).focusWorkspace()
            case .rename:
                guard let name = existing(step)?.name else { return }
                try renameWorkspaceForSidebar(workspaceName: name, displayName: step.label.orDie())
            case .deleteWorkspace:
                guard let name = existing(step)?.name else { return }
                try deleteWorkspaceForSidebar(workspaceName: name)
            case .moveWorkspace:
                guard let workspace = existing(step), let to = step.to else { return }
                let point = CGPoint(x: to[0], y: to[1])
                _ = activateWorkspaceOnMonitorPreservingSourceViewport(workspace, targetMonitor: point.monitorApproximation)
            case .newProject:
                _ = createWorkspaceProject()
            case .switchProject:
                guard let project = project(step) else { return }
                _ = switchWorkspaceProject(project, on: focus.workspace.workspaceMonitor)?.focusWorkspace()
            case .deleteProject:
                guard let project = project(step), project != workspaceProjectDefaultId else { return }
                try deleteWorkspaceProject(project)
            default:
                die("\(step.op) isn't a command")
        }
    }

    private func open(_ step: SimStep) {
        let id = step.window.orDie()
        let app = TestApp.withPid(step.app ?? 1)
        let kind = step.kind ?? .tiling
        let returned = kind == .popup ? nil : newWindowReturnWorkspace(appPid: app.pid)
        let workspace = returned ?? focus.workspace
        let window: TestWindow
        switch kind {
            case .popup:
                windows[id] = .new(id: id, parent: macosPopupWindowsContainer, app: app)
                return
            case .floating:
                window = .new(id: id, parent: workspace, rect: Rect(topLeftX: 100, topLeftY: 100, width: 400, height: 300), app: app)
            case .tiling:
                let binding = bindingDataForNewRegularWindow(workspace, window: nil)
                window = .new(id: id, parent: binding.parent, rect: Rect(topLeftX: 0, topLeftY: 0, width: 800, height: 600), app: app)
                window.bind(to: binding.parent, adaptiveWeight: binding.adaptiveWeight, index: binding.index)
        }
        windows[id] = window
        if returned != nil { consumeNewWindowReturnWorkspace() }
        if step.focused ?? true { raise(window) }
    }

    private func close(_ step: SimStep) async throws -> [String] {
        let window = try window(step)
        let before = focus
        let wasFocused = before.windowOrNil == window || nativeFocused === window
        dead.append(window)
        focusNextNativeWindow(after: window)
        let comparable = !wasFocused && !hasPendingChanges && hiddenFocusViolations().isEmpty
        var problems = try await settle()
        if comparable, focus != before {
            problems.append("closing unfocused window \(window.windowId) moved focus from \(debugDescribe(before)) to \(debugDescribe(focus))")
        }
        return problems
    }

    private func changeNativeState(_ step: SimStep) throws {
        let window = try window(step)
        let state = step.state.orDie()
        window.nativeIsMacosFullscreen = state == .fullscreen
        window.nativeIsMacosMinimized = state == .minimized
        if state == .minimized {
            focusNextNativeWindow(after: window)
        } else {
            raise(window)
        }
    }

    private func collectDeadWindows() {
        for window in dead {
            windows.removeValue(forKey: window.windowId)
            observations.removeValue(forKey: window.windowId)
            window.testApp._windows.removeAll { $0 === window }
            let parent = window.unbindFromParent().parent
            let currentFocus = focus
            let snapshot = refreshSessionFocusSnapshot
            let replacement = focusAfterWindowClosure(
                closingWindow: window,
                focusedWindowIdBeforeClosure: snapshot?.focus.windowId ?? currentFocus.windowOrNil?.windowId,
                deadWindowWorkspace: parent.nodeWorkspace,
                currentFocus: currentFocus,
                previousFocus: prevFocus,
                previousPreviousFocus: prevPrevFocus,
                refreshSnapshotCloseFallback: snapshot?.fallbackWhenFocusedWindowCloses?.liveOrNil,
                refreshSnapshotPreviousFocus: snapshot?.prevFocus?.liveOrNil,
                refreshSnapshotPreviousPreviousFocus: snapshot?.prevPrevFocus?.liveOrNil,
                previousFocusedWorkspace: prevFocusedWorkspace,
                previousFocusedWorkspaceDate: prevFocusedWorkspaceDate,
            )
            guard let replacement, !(parent is MacosPopupWindowsContainer), !(parent is MacosMinimizedWindowsContainer) else { continue }
            _ = setFocus(to: replacement)
            if replacement.windowOrNil != currentFocus.windowOrNil, let next = replacement.windowOrNil as? TestWindow {
                raise(next)
            }
        }
        dead = []
    }

    private func plug(_ displays: [SimDisplay]) {
        self.displays = displays
        setMonitorsForTests(displays.enumerated().map { $1.monitor(id: $0 + 1) })
    }

    private func raise(_ window: TestWindow) {
        window.nativeFocus()
        noteNativeFocus()
    }

    private func noteNativeFocus() {
        guard let id = nativeFocused?.windowId else { return }
        nativeOrder.removeAll { $0 == id }
        nativeOrder.insert(id, at: 0)
    }

    private func focusNextNativeWindow(after gone: TestWindow) {
        guard nativeFocused === gone else { return }
        gone.testApp.focusedWindow = nil
        let next = nativeOrder.lazy
            .compactMap { self.windows[$0] }
            .first { $0 !== gone && !self.dead.contains($0) && $0.testApp === gone.testApp && !$0.nativeIsMacosMinimized }
        if let next { raise(next) }
    }

    private func target(_ name: String) -> Workspace {
        if let existing = Workspace.existing(byName: name) { return existing }
        let current = focus.workspace
        let workspace = Workspace.get(byName: name)
        workspace.assignProject(current.projectId)
        workspace.seedMonitorIfNeeded(current.workspaceMonitor)
        return workspace
    }

    private func window(_ step: SimStep) throws -> TestWindow {
        guard let window = step.window.flatMap({ windows[$0] }) else { throw SimError.unknownWindow(step.json) }
        return window
    }

    private func existing(_ step: SimStep) -> Workspace? { step.workspace.flatMap(Workspace.existing(byName:)) }

    private func project(_ step: SimStep) -> WorkspaceProjectId? {
        step.project.map { WorkspaceProjectId($0) }.flatMap { winMuxWorkspaceState.projectsById[$0]?.id }
    }
}

enum SimError: Error {
    case unknownWindow(String)
}
