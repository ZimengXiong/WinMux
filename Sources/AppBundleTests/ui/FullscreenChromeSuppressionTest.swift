@testable import AppBundle
import AppKit
import Common
import XCTest

private struct FullscreenTestMonitor: Monitor {
    let monitorAppKitNsScreenScreensId: Int
    let rect: Rect
    let isMain: Bool
    let displayUuid: String?

    var name: String { "Monitor \(monitorAppKitNsScreenScreensId)" }
    var visibleRect: Rect { rect }
    var width: CGFloat { rect.width }
    var height: CGFloat { rect.height }
}

private let gamePid: pid_t = 501
private let chatPid: pid_t = 502
private let windowServerPid: pid_t = 100
private let leftMonitor = FullscreenTestMonitor(
    monitorAppKitNsScreenScreensId: 1,
    rect: Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1080),
    isMain: true,
    displayUuid: "AAAAAAAA-0000-0000-0000-000000000001",
)
private let rightMonitor = FullscreenTestMonitor(
    monitorAppKitNsScreenScreensId: 2,
    rect: Rect(topLeftX: 1920, topLeftY: 0, width: 2560, height: 1440),
    isMain: false,
    displayUuid: "BBBBBBBB-0000-0000-0000-000000000002",
)

private func window(_ id: UInt32, _ pid: pid_t, _ rect: Rect, layer: Int = 0, alpha: Double = 1) -> FullscreenContentWindow {
    FullscreenContentWindow(windowId: id, ownerPid: pid, layer: layer, alpha: alpha, rect: rect)
}

private func snapshot(
    _ windows: [FullscreenContentWindow],
    spaces: [ManagedDisplaySpace]? = nil,
    frontmostPid: pid_t? = gamePid,
    topSafeAreaInsets: [Int: CGFloat] = [:],
) -> FullscreenContentSnapshot {
    FullscreenContentSnapshot(
        displaySpaces: spaces,
        windows: windows,
        frontmostPid: frontmostPid,
        topSafeAreaInsets: topSafeAreaInsets,
        isRegularApp: { $0 == gamePid || $0 == chatPid },
    )
}

private func detect(
    _ snapshot: FullscreenContentSnapshot,
    monitors: [Monitor] = [leftMonitor, rightMonitor],
    nativeFullscreenWindowIds: Set<UInt32> = [],
) -> FullscreenChromeSuppression {
    detectFullscreenContent(snapshot, monitors: monitors, nativeFullscreenWindowIds: nativeFullscreenWindowIds)
}

@MainActor
final class FullscreenChromeSuppressionTest: XCTestCase {
    override func setUp() async throws {
        setUpWorkspacesForTests()
        setScheduledRefreshOverrideForTests { _, _ in }
    }

    override func tearDown() async throws {
        resetFullscreenChromeSuppressionForTests()
        setScheduledRefreshOverrideForTests(nil)
        setMonitorsForTests(nil)
        for id in UInt32(9000) ... 9010 {
            AxFrameRecords.remove(id)
            recordTitleBarButtons(id, false)
        }
    }

    func testBorderlessWindowSuppressesOnlyItsOwnMonitor() {
        let result = detect(snapshot([window(9000, gamePid, rightMonitor.rect)]))

        XCTAssertEqual(result.chromeMonitorIds, [2])
        XCTAssertEqual(result.sidebarMonitorIds, [2])
        XCTAssertEqual(result.coveringWindowIds, [2: [9000]])
    }

    func testTitledWindowFillingTheMonitorIsNotBorderlessFullscreen() {
        recordTitleBarButtons(9001, true)
        let game = window(9000, gamePid, leftMonitor.rect)
        let titled = window(9001, chatPid, rightMonitor.rect)

        let result = detect(snapshot([titled, game]))
        XCTAssertEqual(result.chromeMonitorIds, [1])
        XCTAssertEqual(result.sidebarMonitorIds, [1])
        XCTAssertEqual(result.coveringWindowIds, [1: [9000]])

        recordTitleBarButtons(9001, false)
        XCTAssertEqual(detect(snapshot([titled, game])).coveringWindowIds, [1: [9000], 2: [9001]])
    }

    func testLayoutTilesTitledWindowThatFillsTheMonitor() async throws {
        setMonitorsForTests([leftMonitor])
        let root = focus.workspace.rootTilingContainer
        let titled = TestWindow.new(id: 9000, parent: root, rect: leftMonitor.rect)
        TestWindow.new(id: 9001, parent: root, rect: Rect(topLeftX: 5, topLeftY: 5, width: 50, height: 50))
        recordTitleBarButtons(9000, true)
        setFullscreenContentSnapshotForTests(snapshot([window(9000, gamePid, leftMonitor.rect)]))
        updateNativeFullscreenChromeSuppression()

        try await focus.workspace.layoutWorkspace()

        let rect = try await titled.getAxRect()
        XCTAssertNotEqual(rect, leftMonitor.rect)
        XCTAssertEqual(rect, titled.lastAppliedLayoutPhysicalRect)
    }

    func testBorderlessDetectionToleratesHalfAPointButNotMore() {
        let close = Rect(topLeftX: 0.5, topLeftY: 0.5, width: 1919, height: 1079)
        let short = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1079)

        XCTAssertEqual(detect(snapshot([window(9000, gamePid, close)])).chromeMonitorIds, [1])
        XCTAssertEqual(detect(snapshot([window(9000, gamePid, short)])), FullscreenChromeSuppression())
    }

    func testNotchedDisplayAllowsSafeAreaGapOnlyWithoutMenuBar() {
        let belowNotch = window(9000, gamePid, Rect(topLeftX: 0, topLeftY: 32, width: 1920, height: 1048))
        let belowTooMuch = window(9000, gamePid, Rect(topLeftX: 0, topLeftY: 40, width: 1920, height: 1040))
        let menuBar = window(9001, windowServerPid, Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 32), layer: 24)
        let otherMenuBar = window(9001, windowServerPid, Rect(topLeftX: 1920, topLeftY: 0, width: 2560, height: 24), layer: 24)
        let insets: [Int: CGFloat] = [1: 32]

        XCTAssertEqual(detect(snapshot([belowNotch], topSafeAreaInsets: insets)).chromeMonitorIds, [1])
        XCTAssertEqual(detect(snapshot([otherMenuBar, belowNotch], topSafeAreaInsets: insets)).chromeMonitorIds, [1])
        XCTAssertTrue(detect(snapshot([menuBar, belowNotch], topSafeAreaInsets: insets)).chromeMonitorIds.isEmpty)
        XCTAssertTrue(detect(snapshot([belowTooMuch], topSafeAreaInsets: insets)).chromeMonitorIds.isEmpty)
        XCTAssertTrue(detect(snapshot([belowNotch])).chromeMonitorIds.isEmpty)
    }

    func testWinMuxOwnLayoutIsNotBorderlessFullscreen() {
        let rect = leftMonitor.rect
        AxFrameRecords[9000] = AxFrameRecord(
            requestedTopLeft: rect.topLeftCorner,
            requestedSize: rect.size,
            observed: rect,
            isSizeAcknowledged: true,
            requestSerial: 1,
            writtenAt: .now,
        )

        XCTAssertEqual(detect(snapshot([window(9000, gamePid, rect)])), FullscreenChromeSuppression())
    }

    func testWindowThatOutgrewItsTileIsBorderlessFullscreen() {
        let tile = Rect(topLeftX: 0, topLeftY: 0, width: 1920, height: 1079)
        AxFrameRecords[9000] = AxFrameRecord(
            requestedTopLeft: tile.topLeftCorner,
            requestedSize: tile.size,
            observed: tile,
            isSizeAcknowledged: true,
            requestSerial: 1,
            writtenAt: .now,
        )

        XCTAssertEqual(detect(snapshot([window(9000, gamePid, leftMonitor.rect)])).chromeMonitorIds, [1])
    }

    func testOnlyTheTopmostAppCanSuppressChrome() {
        let game = window(9000, gamePid, leftMonitor.rect)
        let gamePopup = window(9001, gamePid, Rect(topLeftX: 100, topLeftY: 100, width: 300, height: 200))
        let chat = window(9002, chatPid, Rect(topLeftX: 100, topLeftY: 100, width: 300, height: 200))
        let parked = window(9002, chatPid, Rect(topLeftX: 1919, topLeftY: 1079, width: 300, height: 200))
        let utility = window(9003, 777, Rect(topLeftX: 100, topLeftY: 100, width: 300, height: 200))
        let transparent = window(9002, chatPid, chat.rect, alpha: 0)

        XCTAssertEqual(detect(snapshot([gamePopup, game])).chromeMonitorIds, [1])
        XCTAssertEqual(detect(snapshot([parked, game])).chromeMonitorIds, [1])
        XCTAssertEqual(detect(snapshot([utility, game])).chromeMonitorIds, [1])
        XCTAssertEqual(detect(snapshot([transparent, game])).chromeMonitorIds, [1])

        let covered = detect(snapshot([chat, game], frontmostPid: chatPid))
        XCTAssertTrue(covered.chromeMonitorIds.isEmpty)
        XCTAssertEqual(covered.coveringWindowIds, [1: [9000]])
    }

    func testRaisedLayerCountsOnlyForTheFrontmostApp() {
        let game = window(9000, gamePid, leftMonitor.rect, layer: 1000)

        XCTAssertEqual(detect(snapshot([game])).chromeMonitorIds, [1])
        XCTAssertTrue(detect(snapshot([game], frontmostPid: chatPid)).chromeMonitorIds.isEmpty)
    }

    func testFullscreenSpacesAreMatchedPerDisplay() {
        let left = leftMonitor.displayUuid.orDie()
        let right = rightMonitor.displayUuid.orDie().lowercased()

        XCTAssertEqual(detect(snapshot([], spaces: [
            ManagedDisplaySpace(displayIdentifier: left, isFullscreen: false),
            ManagedDisplaySpace(displayIdentifier: right, isFullscreen: true),
        ])).chromeMonitorIds, [2])
        XCTAssertEqual(detect(snapshot([], spaces: [
            ManagedDisplaySpace(displayIdentifier: "Main", isFullscreen: true),
            ManagedDisplaySpace(displayIdentifier: right, isFullscreen: false),
        ])).chromeMonitorIds, [1])
        XCTAssertEqual(detect(snapshot([], spaces: [
            ManagedDisplaySpace(displayIdentifier: "Main", isFullscreen: true),
        ])).chromeMonitorIds, [1, 2])
        XCTAssertEqual(detect(snapshot([], spaces: [
            ManagedDisplaySpace(displayIdentifier: "Main", isFullscreen: false),
        ])).chromeMonitorIds, [])
    }

    func testWindowListFallbackIgnoresOffScreenCenters() {
        let onRight = window(9000, windowServerPid, Rect(topLeftX: 1920, topLeftY: 0, width: 2560, height: 1440))
        let offScreen = window(9000, windowServerPid, Rect(topLeftX: -9000, topLeftY: 0, width: 1920, height: 1080))

        XCTAssertEqual(detect(snapshot([onRight]), nativeFullscreenWindowIds: [9000]).chromeMonitorIds, [2])
        XCTAssertEqual(detect(snapshot([offScreen]), nativeFullscreenWindowIds: [9000]).chromeMonitorIds, [])
    }

    func testSuppressionChangeRefreshesTheSidebarBothWays() {
        let monitor = FullscreenTestMonitor(
            monitorAppKitNsScreenScreensId: 1,
            rect: Rect(topLeftX: 0, topLeftY: 0, width: 1711, height: 1003),
            isMain: true,
            displayUuid: nil,
        )
        let other = FullscreenTestMonitor(
            monitorAppKitNsScreenScreensId: 2,
            rect: Rect(topLeftX: 1711, topLeftY: 7, width: 1111, height: 997),
            isMain: false,
            displayUuid: nil,
        )
        config.workspaceSidebar.enabled = true
        config.workspaceSidebar.monitor = []
        setMonitorsForTests([monitor, other])
        let otherScopeId = workspaceSidebarMonitorScopeId(for: other)
        WorkspaceSidebarPanel.refreshAll()
        XCTAssertNotNil(WorkspaceSidebarPanel.panel(for: otherScopeId))

        setMonitorsForTests([monitor])
        setFullscreenContentSnapshotForTests(snapshot([window(9000, gamePid, monitor.rect)]))
        updateNativeFullscreenChromeSuppression()
        XCTAssertTrue(shouldSuppressWorkspaceSidebarForFullscreenContent(on: monitor))
        XCTAssertNil(WorkspaceSidebarPanel.panel(for: otherScopeId))

        setMonitorsForTests([monitor, other])
        updateNativeFullscreenChromeSuppression()
        XCTAssertNil(WorkspaceSidebarPanel.panel(for: otherScopeId))

        setFullscreenContentSnapshotForTests(snapshot([]))
        updateNativeFullscreenChromeSuppression()
        XCTAssertFalse(shouldSuppressWorkspaceSidebarForFullscreenContent(on: monitor))
        XCTAssertNotNil(WorkspaceSidebarPanel.panel(for: otherScopeId))
    }

    func testPeriodicRecheckClearsSuppressionAndThenStops() async throws {
        setMonitorsForTests([leftMonitor])
        updateNativeFullscreenChromeSuppression()
        XCTAssertNil(fullscreenChromeRecheckTask)

        setFullscreenContentSnapshotForTests(snapshot([window(9000, gamePid, leftMonitor.rect)]))
        updateNativeFullscreenChromeSuppression()
        let recheck = try XCTUnwrap(fullscreenChromeRecheckTask)

        setFullscreenContentSnapshotForTests(snapshot([]))
        await recheck.value

        XCTAssertFalse(shouldSuppressChromeForFullscreenContent(on: leftMonitor))
        XCTAssertNil(fullscreenChromeRecheckTask)
    }

    func testTransitionRechecksPickUpLateState() async throws {
        setMonitorsForTests([leftMonitor])
        updateNativeFullscreenChromeSuppressionAfterTransition()
        setFullscreenContentSnapshotForTests(snapshot([window(9000, gamePid, leftMonitor.rect)]))
        XCTAssertFalse(shouldSuppressChromeForFullscreenContent(on: leftMonitor))

        try await Task.sleep(for: .milliseconds(600))

        XCTAssertTrue(shouldSuppressChromeForFullscreenContent(on: leftMonitor))
    }

    func testFullscreenWithoutOuterGapsHidesOnlyTheSidebar() {
        setMonitorsForTests([leftMonitor])
        let window = TestWindow.new(id: 9000, parent: focus.workspace.rootTilingContainer)
        window.isFullscreen = true
        updateNativeFullscreenChromeSuppression()
        XCTAssertFalse(shouldSuppressWorkspaceSidebarForFullscreenContent(on: leftMonitor))

        window.noOuterGapsInFullscreen = true
        updateNativeFullscreenChromeSuppression()
        XCTAssertTrue(shouldSuppressWorkspaceSidebarForFullscreenContent(on: leftMonitor))
        XCTAssertFalse(shouldSuppressChromeForFullscreenContent(on: leftMonitor))
        XCTAssertNil(fullscreenChromeRecheckTask)

        window.isFullscreen = false
        updateNativeFullscreenChromeSuppression()
        XCTAssertFalse(shouldSuppressWorkspaceSidebarForFullscreenContent(on: leftMonitor))
    }

    func testOpenSidebarAndExpansionAreIgnoredOnSuppressedMonitor() throws {
        config.workspaceSidebar.enabled = true
        setMonitorsForTests([leftMonitor])
        TrayMenuModel.shared.workspaceSidebarFocusedMonitorScopeId = workspaceSidebarMonitorScopeId(for: leftMonitor)
        defer { TrayMenuModel.shared.workspaceSidebarFocusedMonitorScopeId = "" }
        WorkspaceSidebarPanel.refreshAll()
        let panel = try XCTUnwrap(WorkspaceSidebarPanel.panel(for: workspaceSidebarMonitorScopeId(for: leftMonitor)))
        setFullscreenContentSnapshotForTests(snapshot([window(9000, gamePid, leftMonitor.rect)]))

        panel.expandSidebar(to: 240)
        XCTAssertTrue(panel.isSuppressedByFullscreenContent)
        XCTAssertFalse(panel.viewModel.isWorkspaceSidebarExpanded)

        openWorkspaceSidebarFromCommand()
        XCTAssertFalse(panel.commandExpansionLocksCollapse)
        XCTAssertFalse(panel.inlineTextEditingActive)

        var didCancel = false
        panel.beginInlineTextEditing(onCancel: { didCancel = true })
        XCTAssertTrue(didCancel)
        XCTAssertFalse(panel.inlineTextEditingActive)
        XCTAssertTrue(panel.inlineTextEditingEventMonitors.isEmpty)
        XCTAssertNil(panel.inlineTextEditingKeyEventTap)
    }

    func testPanelMonitorComesFromItsOwnScope() {
        config.workspaceSidebar.monitor = []
        setMonitorsForTests([leftMonitor, rightMonitor])
        let rightScopeId = workspaceSidebarMonitorScopeId(for: rightMonitor)
        XCTAssertEqual(workspaceSidebarPanelMonitor(forScopeId: rightScopeId)?.monitorAppKitNsScreenScreensId, 2)

        setMonitorsForTests([leftMonitor])
        XCTAssertNil(workspaceSidebarPanelMonitor(forScopeId: rightScopeId))
    }

    func testHidingOnePanelKeepsDropTargetsOfOtherMonitors() {
        let rect = Rect(topLeftX: 0, topLeftY: 0, width: 10, height: 10)
        workspaceSidebarDropTargets = [
            WorkspaceSidebarDropTarget(kind: .workspace("a"), rect: rect, monitorScopeId: "monitor:0,0"),
            WorkspaceSidebarDropTarget(kind: .workspace("b"), rect: rect, monitorScopeId: "monitor:1920,0"),
        ]
        defer { workspaceSidebarDropTargets = [] }

        clearWorkspaceSidebarDropTargets(onMonitorScopeId: "monitor:0,0")

        XCTAssertEqual(workspaceSidebarDropTargets.map(\.kind), [.workspace("b")])
    }

    func testLayoutLeavesBorderlessGameAloneAndTilesItAfterwards() async throws {
        setMonitorsForTests([leftMonitor])
        let root = focus.workspace.rootTilingContainer
        let game = TestWindow.new(id: 9000, parent: root, rect: leftMonitor.rect)
        let chat = TestWindow.new(id: 9001, parent: root, rect: Rect(topLeftX: 5, topLeftY: 5, width: 50, height: 50))
        setFullscreenContentSnapshotForTests(snapshot([window(9000, gamePid, leftMonitor.rect)]))
        updateNativeFullscreenChromeSuppression()

        try await focus.workspace.layoutWorkspace()
        let gameRect = try await game.getAxRect()
        XCTAssertEqual(gameRect, leftMonitor.rect)
        XCTAssertNil(game.lastAppliedLayoutPhysicalRect)
        let chatRect = try await chat.getAxRect()
        XCTAssertEqual(chatRect, chat.lastAppliedLayoutPhysicalRect)

        setFullscreenContentSnapshotForTests(snapshot([]))
        updateNativeFullscreenChromeSuppression()
        try await $refreshSessionEvent.withValue(.hotkeyBinding) { try await focus.workspace.layoutWorkspace() }
        let tiledRect = try await game.getAxRect()
        XCTAssertNotEqual(tiledRect, leftMonitor.rect)
        XCTAssertEqual(tiledRect, game.lastAppliedLayoutPhysicalRect)
    }

    func testTabChromeIsBuiltOnlyForTheFullscreenGroup() {
        let root = focus.workspace.rootTilingContainer
        let first = TilingContainer(parent: root, adaptiveWeight: WEIGHT_AUTO, .v, .tabGroup, index: INDEX_BIND_LAST)
        let second = TilingContainer(parent: root, adaptiveWeight: WEIGHT_AUTO, .v, .tabGroup, index: INDEX_BIND_LAST)
        let single = TestWindow.new(id: 9004, parent: root)
        let tab = TestWindow.new(id: 9000, parent: first)
        _ = TestWindow.new(id: 9001, parent: first)
        _ = TestWindow.new(id: 9002, parent: second)
        _ = TestWindow.new(id: 9003, parent: second)
        XCTAssertEqual(focus.workspace.tabbedContainersWithChrome.count, 2)

        tab.isFullscreen = true
        XCTAssertTrue(focus.workspace.tabbedContainersWithChrome.singleOrNil() === first)

        tab.isFullscreen = false
        single.isFullscreen = true
        single.markAsMostRecentChild()
        XCTAssertTrue(focus.workspace.tabbedContainersWithChrome.isEmpty)
    }
}
