import AppKit
import Common

private let fullscreenSpaceType = 4
private let menuBarWindowLayer = 24
private let coveringTolerance: CGFloat = 0.5
private let minimumOverlap: CGFloat = 8

struct FullscreenChromeSuppression: Equatable {
    var chromeMonitorIds: Set<Int> = []
    var sidebarMonitorIds: Set<Int> = []
    var coveringWindowIds: [Int: Set<UInt32>] = [:]
}

struct ManagedDisplaySpace {
    let displayIdentifier: String
    let isFullscreen: Bool
}

struct FullscreenContentWindow {
    let windowId: UInt32
    let ownerPid: pid_t
    let layer: Int
    let alpha: Double
    let rect: Rect
}

struct FullscreenContentSnapshot {
    var displaySpaces: [ManagedDisplaySpace]? = nil
    var windows: [FullscreenContentWindow] = []
    var frontmostPid: pid_t? = nil
    var topSafeAreaInsets: [Int: CGFloat] = [:]
    var isRegularApp: (pid_t) -> Bool = { _ in true }
}

@MainActor private(set) var fullscreenChromeSuppression = FullscreenChromeSuppression()
@MainActor private(set) var fullscreenChromeRecheckTask: Task<Void, Never>? = nil
@MainActor private var settledFullscreenChromeRecheckTask: Task<Void, Never>? = nil
@MainActor private var fullscreenContentSnapshotForTests: FullscreenContentSnapshot? = nil

@MainActor
func updateNativeFullscreenChromeSuppression() {
    let previous = fullscreenChromeSuppression
    let current = currentFullscreenChromeSuppression()
    fullscreenChromeSuppression = current
    syncFullscreenChromeRecheckTask()
    guard current.chromeMonitorIds != previous.chromeMonitorIds ||
        current.sidebarMonitorIds != previous.sidebarMonitorIds
    else { return }
    WorkspaceSidebarPanel.refreshAll()
    WindowTabStripPanelController.shared.refresh()
    SecureInputPanel.shared.refresh()
    if refreshSessionEvent == nil, TrayMenuModel.shared.isEnabled {
        scheduleRefreshSession(.globalObserver("fullscreenChromeSuppressionChanged"))
    }
}

@MainActor
func updateNativeFullscreenChromeSuppressionAfterTransition() {
    updateNativeFullscreenChromeSuppression()
    settledFullscreenChromeRecheckTask?.cancel()
    settledFullscreenChromeRecheckTask = $refreshSessionEvent.withValue(nil) {
        Task { @MainActor in
            for delay in [Duration.milliseconds(300), .milliseconds(700)] {
                try? await Task.sleep(for: delay)
                if Task.isCancelled { return }
                updateNativeFullscreenChromeSuppression()
            }
        }
    }
}

@MainActor
private func syncFullscreenChromeRecheckTask() {
    guard !fullscreenChromeSuppression.chromeMonitorIds.isEmpty else {
        fullscreenChromeRecheckTask?.cancel()
        fullscreenChromeRecheckTask = nil
        return
    }
    guard fullscreenChromeRecheckTask == nil else { return }
    fullscreenChromeRecheckTask = $refreshSessionEvent.withValue(nil) {
        Task { @MainActor in
            while true {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                updateNativeFullscreenChromeSuppression()
            }
        }
    }
}

@MainActor
private func currentFullscreenChromeSuppression() -> FullscreenChromeSuppression {
    guard TrayMenuModel.shared.isEnabled else { return FullscreenChromeSuppression() }
    let snapshot = isUnitTest
        ? fullscreenContentSnapshotForTests ?? FullscreenContentSnapshot()
        : currentFullscreenContentSnapshot()
    var result = detectFullscreenContent(
        snapshot,
        monitors: monitors,
        nativeFullscreenWindowIds: Set(
            Workspace.all
                .compactMap(\.existingMacOsNativeFullscreenWindowsContainer)
                .flatMap { $0.children.filterIsInstance(of: Window.self) }
                .map(\.windowId)
        ),
    )
    result.sidebarMonitorIds.formUnion(
        Workspace.all
            .filter { $0.isVisible && $0.isFullscreenWithoutOuterGaps }
            .map(\.workspaceMonitor.monitorAppKitNsScreenScreensId)
    )
    return result
}

func detectFullscreenContent(
    _ snapshot: FullscreenContentSnapshot,
    monitors: [Monitor],
    nativeFullscreenWindowIds: Set<UInt32>,
) -> FullscreenChromeSuppression {
    var suppressedIds = nativeFullscreenMonitorIds(
        snapshot,
        monitors: monitors,
        nativeFullscreenWindowIds: nativeFullscreenWindowIds,
    )
    var coveringWindowIds: [Int: Set<UInt32>] = [:]
    let candidates = snapshot.windows.filter {
        $0.alpha > 0.01 && ($0.layer == 0 || $0.layer > 0 && $0.ownerPid == snapshot.frontmostPid)
    }
    for monitor in monitors {
        let monitorId = monitor.monitorAppKitNsScreenScreensId
        let hasMenuBar = snapshot.windows.contains {
            $0.layer == menuBarWindowLayer && overlaps($0.rect, monitor.rect) && !snapshot.isRegularApp($0.ownerPid)
        }
        let topInset = hasMenuBar ? 0 : snapshot.topSafeAreaInsets[monitorId] ?? 0
        let covering = candidates.filter {
            covers($0.rect, monitor.rect, topInset: topInset) &&
                snapshot.isRegularApp($0.ownerPid) &&
                !hasTitleBarButtons($0.windowId) &&
                !isWinMuxLayout($0, covering: monitor.rect, topInset: topInset)
        }
        guard !covering.isEmpty else { continue }
        coveringWindowIds[monitorId] = Set(covering.map(\.windowId))
        let topmost = candidates.first { overlaps($0.rect, monitor.rect) && snapshot.isRegularApp($0.ownerPid) }
        if covering.contains(where: { $0.ownerPid == topmost?.ownerPid }) {
            suppressedIds.insert(monitorId)
        }
    }
    return FullscreenChromeSuppression(
        chromeMonitorIds: suppressedIds,
        sidebarMonitorIds: suppressedIds,
        coveringWindowIds: coveringWindowIds,
    )
}

private func nativeFullscreenMonitorIds(
    _ snapshot: FullscreenContentSnapshot,
    monitors: [Monitor],
    nativeFullscreenWindowIds: Set<UInt32>,
) -> Set<Int> {
    let fullscreenMonitors: [Monitor] = if let spaces = snapshot.displaySpaces {
        if let space = spaces.singleOrNil() {
            space.isFullscreen ? monitors : []
        } else {
            monitors.filter { monitor in spaces.contains { $0.isFullscreen && isSpace($0, on: monitor) } }
        }
    } else {
        snapshot.windows
            .filter { nativeFullscreenWindowIds.contains($0.windowId) }
            .compactMap { window in monitors.first { $0.rect.contains(window.rect.center) } }
    }
    return Set(fullscreenMonitors.map(\.monitorAppKitNsScreenScreensId))
}

private func isSpace(_ space: ManagedDisplaySpace, on monitor: Monitor) -> Bool {
    if space.displayIdentifier == "Main" { return monitor.isMain }
    return monitor.displayUuid?.caseInsensitiveCompare(space.displayIdentifier) == .orderedSame
}

private func overlaps(_ rect: Rect, _ monitorRect: Rect) -> Bool {
    min(rect.maxX, monitorRect.maxX) - max(rect.minX, monitorRect.minX) >= minimumOverlap &&
        min(rect.maxY, monitorRect.maxY) - max(rect.minY, monitorRect.minY) >= minimumOverlap
}

private func covers(_ rect: Rect, _ monitorRect: Rect, topInset: CGFloat) -> Bool {
    rect.minX <= monitorRect.minX + coveringTolerance &&
        rect.maxX >= monitorRect.maxX - coveringTolerance &&
        rect.maxY >= monitorRect.maxY - coveringTolerance &&
        rect.minY <= monitorRect.minY + max(topInset, coveringTolerance)
}

private func isWinMuxLayout(_ window: FullscreenContentWindow, covering monitorRect: Rect, topInset: CGFloat) -> Bool {
    guard let record = AxFrameRecords[window.windowId], isOwnFrame(window.rect, record) else { return false }
    let requested = record.requestedTopLeft.flatMap { topLeft in
        record.requestedSize.map { Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: $0.width, height: $0.height) }
    }
    return [requested, record.observed].compactMap { $0 }.contains { covers($0, monitorRect, topInset: topInset) }
}

extension Workspace {
    @MainActor
    fileprivate var isFullscreenWithoutOuterGaps: Bool {
        guard let window = rootTilingContainer.mostRecentWindowRecursive,
              !rootTilingContainer.allTabbedContainersRecursive.contains(where: \.hasFullscreenTab)
        else { return false }
        return window.isFullscreen && window.noOuterGapsInFullscreen
    }
}

@MainActor
func shouldSuppressChromeForFullscreenContent(on monitor: Monitor) -> Bool {
    fullscreenChromeSuppression.chromeMonitorIds.contains(monitor.monitorAppKitNsScreenScreensId)
}

@MainActor
func shouldSuppressWorkspaceSidebarForFullscreenContent(on monitor: Monitor) -> Bool {
    fullscreenChromeSuppression.sidebarMonitorIds.contains(monitor.monitorAppKitNsScreenScreensId)
}

@MainActor
func isBorderlessFullscreenWindow(_ windowId: UInt32, on monitor: Monitor) -> Bool {
    fullscreenChromeSuppression.coveringWindowIds[monitor.monitorAppKitNsScreenScreensId]?.contains(windowId) == true
}

@MainActor
func setFullscreenContentSnapshotForTests(_ snapshot: FullscreenContentSnapshot?) {
    fullscreenContentSnapshotForTests = snapshot
}

@MainActor
func resetFullscreenChromeSuppressionForTests() {
    fullscreenContentSnapshotForTests = nil
    fullscreenChromeSuppression = FullscreenChromeSuppression()
    syncFullscreenChromeRecheckTask()
    settledFullscreenChromeRecheckTask?.cancel()
    settledFullscreenChromeRecheckTask = nil
}

@MainActor
private func currentFullscreenContentSnapshot() -> FullscreenContentSnapshot {
    let screens = NSScreen.screens
    return FullscreenContentSnapshot(
        displaySpaces: ManagedDisplaySpaces.shared.current(),
        windows: onScreenFullscreenContentWindows(),
        frontmostPid: NSWorkspace.shared.frontmostApplication?.processIdentifier,
        topSafeAreaInsets: Dictionary(uniqueKeysWithValues: screens.enumerated().map { ($0.offset + 1, $0.element.safeAreaInsets.top) }),
        isRegularApp: { NSRunningApplication(processIdentifier: $0)?.activationPolicy == .regular },
    )
}

private func onScreenFullscreenContentWindows() -> [FullscreenContentWindow] {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let windowInfos = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
    let currentProcessId = ProcessInfo.processInfo.processIdentifier
    return windowInfos.compactMap { info in
        guard let windowId = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
              let ownerPid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
              ownerPid != currentProcessId,
              let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
              let alpha = (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue,
              let boundsDictionary = info[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsDictionary)
        else { return nil }
        return FullscreenContentWindow(
            windowId: windowId,
            ownerPid: ownerPid,
            layer: layer,
            alpha: alpha,
            rect: Rect(topLeftX: bounds.minX, topLeftY: bounds.minY, width: bounds.width, height: bounds.height),
        )
    }
}

@MainActor
private final class ManagedDisplaySpaces {
    static let shared = ManagedDisplaySpaces()

    typealias MainConnectionIdFunction = @convention(c) () -> Int32
    typealias CopyManagedDisplaySpacesFunction = @convention(c) (Int32) -> UnsafeMutableRawPointer?

    private let connectionId: Int32
    private let copyManagedDisplaySpaces: CopyManagedDisplaySpacesFunction?

    private init() {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let mainConnection = dlsym(handle, "SLSMainConnectionID")
        else {
            connectionId = 0
            copyManagedDisplaySpaces = nil
            return
        }
        connectionId = unsafeBitCast(mainConnection, to: MainConnectionIdFunction.self)()
        copyManagedDisplaySpaces = dlsym(handle, "SLSCopyManagedDisplaySpaces")
            .map { unsafeBitCast($0, to: CopyManagedDisplaySpacesFunction.self) }
    }

    func current() -> [ManagedDisplaySpace]? {
        guard let raw = copyManagedDisplaySpaces?(connectionId),
              let displays = Unmanaged<AnyObject>.fromOpaque(raw).takeRetainedValue() as? [[String: Any]],
              !displays.isEmpty
        else { return nil }
        return displays.map { display in
            let space = display["Current Space"] as? [String: Any]
            return ManagedDisplaySpace(
                displayIdentifier: display["Display Identifier"] as? String ?? "",
                isFullscreen: (space?["type"] as? NSNumber)?.intValue == fullscreenSpaceType,
            )
        }
    }
}
