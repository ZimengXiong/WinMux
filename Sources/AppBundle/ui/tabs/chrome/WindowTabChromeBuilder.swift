import CoreGraphics

@MainActor
func buildWindowTabChromeItemsFromSource10Tree() async -> [WindowTabChromeItem] {
    guard TrayMenuModel.shared.isEnabled, config.windowTabs.enabled else { return [] }
    pruneCachedWindowTitles()

    var items: [WindowTabChromeItem] = []
    for workspace in Workspace.all where workspace.isVisible && !shouldSuppressChromeForFullscreenContent(on: workspace.workspaceMonitor) {
        for container in workspace.tabbedContainersWithChrome {
            if let item = await makeWindowTabChromeItem(container: container, workspace: workspace) {
                items.append(item)
            }
        }
    }
    return items
}

extension Workspace {
    @MainActor
    var tabbedContainersWithChrome: [TilingContainer] {
        let containers = rootTilingContainer.allTabbedContainersRecursive
        if let fullscreenGroup = containers.first(where: \.hasFullscreenTab) { return [fullscreenGroup] }
        return rootTilingContainer.mostRecentWindowRecursive?.isFullscreen == true ? [] : containers
    }
}

@MainActor
private func makeWindowTabChromeItem(
    container: TilingContainer,
    workspace: Workspace,
) async -> WindowTabChromeItem? {
    guard let activeWindow = container.tabActiveWindow,
          let contentFrame = activeWindowContentFrame(activeWindow, container: container)
    else { return nil }
    let tabs = await makeWindowTabChromeTabs(container: container, activeWindowId: activeWindow.windowId)
    guard !tabs.isEmpty else { return nil }
    return WindowTabChromeItem(
        id: ObjectIdentifier(container),
        workspaceName: workspace.name,
        activeWindowId: activeWindow.windowId,
        orderingWindowId: activeWindow.windowId,
        contentFrame: contentFrame.toAppKitScreenRect.alignedToBackingPixels(),
        visibleFrame: container.windowTabGroupFrameRect?.toAppKitScreenRect.alignedToBackingPixels(),
        tabs: tabs,
    )
}
