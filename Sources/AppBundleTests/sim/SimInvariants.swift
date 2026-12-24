@testable import AppBundle
import AppKit
import Common

extension SimWorld {
    func violations() -> [String] {
        let hierarchy = hierarchyViolations()
        if hierarchy.isEmpty {
            checkWorkspaceHierarchyInvariants(requireActiveMonitorViewports: true)
        }
        return hierarchy + treeViolations() + focusViolations() + cacheViolations() + overlapViolations()
    }

    func mismatches(_ step: SimStep) -> [String] {
        let actual = snapshot()
        var problems: [String] = []
        func compare<T: Equatable>(_ name: String, _ expected: T?, _ found: T) {
            guard let expected, expected != found else { return }
            problems.append("expected \(name) \(expected), got \(found)")
        }
        compare("focus", step.focus, SimFocus(window: actual.focusedWindow, workspace: actual.focusedWorkspace))
        compare("visible", step.visible, actual.visible)
        compare("workspaces", step.workspaces, actual.workspaces.filter { step.workspaces?[$0.key] != nil })
        compare("projects", step.projects, actual.projects.filter { step.projects?[$0.key] != nil })
        compare("minimized", step.minimized, actual.minimized)
        compare("labels", step.labels, actual.labels.filter { step.labels?[$0.key] != nil })
        let present = (step.gone ?? []).filter { actual.workspaces[$0] != nil }
        if !present.isEmpty { problems.append("expected \(present) to be gone") }
        return problems
    }

    private func hierarchyViolations() -> [String] {
        var problems: [String] = []
        var shown: Set<WorkspaceId> = []
        for (viewportId, viewport) in winMuxWorkspaceState.monitorViewportsById {
            guard let id = viewport.activeWorkspaceId else { continue }
            guard let workspace = winMuxWorkspaceState.workspaceById[id] else {
                problems.append("viewport \(viewportId) references missing workspace \(id)")
                continue
            }
            if !shown.insert(id).inserted {
                problems.append("workspace '\(workspace.name)' is active on more than one viewport")
            }
            if !isValidAssignment(workspace: workspace, screen: viewportId.topLeftCorner) {
                problems.append("viewport \(viewportId) has incompatible active workspace '\(workspace.name)'")
            }
        }
        for monitor in monitors where winMuxWorkspaceState.visibleWorkspace(for: monitor) == nil {
            problems.append("monitor \(monitor.rect.topLeftCorner) has no active workspace")
        }
        return problems
    }

    private func treeViolations() -> [String] {
        var problems: [String] = []
        var parents: [UInt32: Int] = [:]
        var queue: [TreeNode] = Workspace.all + [macosMinimizedWindowsContainer, macosPopupWindowsContainer]
        while let node = queue.popLast() {
            for child in node.children {
                if child.parent !== node { problems.append("\(child) is listed by a node that isn't its parent") }
                if let window = child as? Window { parents[window.windowId, default: 0] += 1 }
                queue.append(child)
            }
        }
        for (id, count) in parents where count != 1 { problems.append("window \(id) has \(count) parents") }
        if Set(parents.keys) != Set(windows.keys) {
            problems.append("tree holds windows \(parents.keys.sorted()) instead of \(windows.keys.sorted())")
        }
        return problems
    }

    private func focusViolations() -> [String] {
        let focus = focus
        var problems: [String] = []
        if winMuxWorkspaceState.workspaceById[focus.workspace.id] !== focus.workspace {
            problems.append("focus points at a removed workspace '\(focus.workspace.name)'")
        }
        if let window = focus.windowOrNil, window.nodeWorkspace !== focus.workspace || windows[window.windowId] !== window {
            problems.append("focused window \(window.windowId) isn't live on '\(focus.workspace.name)'")
        }
        if focus.windowOrNil == nil, let missed = focus.workspace.mostRecentWorkspaceFocusableWindowRecursive {
            problems.append("focus ignores window \(missed.windowId)")
        }
        return simCapabilities.contains(.visibleFocus) ? problems + hiddenFocusViolations() : problems
    }

    func hiddenFocusViolations() -> [String] {
        var problems: [String] = []
        if !focus.workspace.isVisible {
            problems.append("focused workspace '\(focus.workspace.name)' isn't on any display")
        }
        let recorded = captureRefreshSessionFocusSnapshot().focus.workspaceName
        if Workspace.existing(byName: recorded) == nil {
            problems.append("focus names missing workspace '\(recorded)'")
        }
        return problems
    }

    private func cacheViolations() -> [String] {
        windows.values.compactMap { window in
            let fullscreen = window.lastKnownNativeFullscreen ?? window.nativeIsMacosFullscreen
            let minimized = window.lastKnownNativeMinimized ?? window.nativeIsMacosMinimized
            return fullscreen == window.nativeIsMacosFullscreen && minimized == window.nativeIsMacosMinimized
                ? nil
                : "window \(window.windowId) has a stale native state cache"
        }
    }

    private func overlapViolations() -> [String] {
        var problems: [String] = []
        var queue: [TilingContainer] = Workspace.all.filter(\.isVisible).map(\.rootTilingContainer)
        while let container = queue.popLast() {
            queue += container.children.filterIsInstance(of: TilingContainer.self)
            guard container.layout == .tiles else { continue }
            let rects = container.children.compactMap(\.lastAppliedLayoutPhysicalRect)
            for (index, left) in rects.enumerated() {
                for right in rects.dropFirst(index + 1) where left.overlaps(right) {
                    problems.append("tiled siblings overlap: \(left) and \(right)")
                }
            }
        }
        return problems
    }
}

extension Rect {
    fileprivate func overlaps(_ other: Rect) -> Bool {
        let slack = 1e-6
        return maxX > other.minX + slack && other.maxX > minX + slack && maxY > other.minY + slack && other.maxY > minY + slack
    }
}

let simCapabilities: Set<SimCapability> = {
    guard let requested = ProcessInfo.processInfo.environment["WINMUX_SIM_CAPABILITIES"] else {
        return [.forcedRepair, .visibleFocus, .lightRequeue]
    }
    return requested == "all"
        ? Set(SimCapability.allCases)
        : Set(requested.split(separator: ",").compactMap { SimCapability(rawValue: String($0)) })
}()
