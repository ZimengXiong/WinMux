@MainActor
func buildWorkspaceSidebarItems(
    for workspace: Workspace,
    currentFocus: LiveFocus,
) async -> [WorkspaceSidebarItemViewModel] {
    var items = await buildWorkspaceSidebarItems(
        from: workspace.rootTilingContainer,
        workspaceName: workspace.name,
        currentFocus: currentFocus,
    )
    let nativeSpecialStateWindows = (workspace.existingMacOsNativeFullscreenWindowsContainer?.allLeafWindowsRecursive ?? []) +
        (workspace.existingMacOsNativeHiddenAppsWindowsContainer?.allLeafWindowsRecursive ?? [])
    for window in workspace.floatingWindows + nativeSpecialStateWindows where window.isBound {
        items.append(.init(kind: .window(await makeWorkspaceSidebarWindowViewModel(
            for: window,
            workspaceName: workspace.name,
            currentFocus: currentFocus,
        ))))
    }
    return items
}
