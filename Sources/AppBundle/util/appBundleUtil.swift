import AppKit
import Common
import Foundation
import os

let signposter = OSSignposter(subsystem: winMuxAppId, category: .pointsOfInterest)

let myPid = NSRunningApplication.current.processIdentifier
let lockScreenAppBundleId = "com.apple.loginwindow"

func interceptTermination(_ _signal: Int32) {
    signal(_signal, { signal in
        check(Thread.current.isMainThread)
        Task {
            defer { exit(signal) }
            try await terminationHandler.beforeTermination()
        }
    } as sig_t)
}

@MainActor
func initTerminationHandler() {
    terminationHandler = AppServerTerminationHandler()
}

private struct AppServerTerminationHandler: TerminationHandler {
    func beforeTermination() async throws {
        defer { restoreAllEnhancedUserInterfacesForTermination() }
        persistFrozenWorldIfRuntimeReady()
        try await makeAllWindowsVisibleAndRestoreSize()
        await toggleReleaseServerIfDebug(.on)
        didCompleteTermination = true
    }

    func beginEmergencyTermination(_ pending: DispatchGroup) {
        restoreAllEnhancedUserInterfacesForTermination()
        queueWindowRestores(pending)
        persistFrozenWorldIfRuntimeReady()
        if isDebug {
            pending.enter()
            Task.detached { @Sendable in
                await toggleReleaseServerIfDebug(.on)
                pending.leave()
            }
        }
    }
}

@MainActor
private func persistFrozenWorldIfRuntimeReady() {
    if isWinMuxRuntimeReady {
        persistFrozenWorldForRestartIfPossible()
    }
}

@MainActor
private var windowsToRestore: [MacWindow] {
    MacWindow.allWindows.filter { !($0.parent is MacosPopupWindowsContainer) }
}

@MainActor
private func queueWindowRestores(_ pending: DispatchGroup) {
    for window in windowsToRestore {
        let frame = restoredFrame(window, actualRect: window.lastKnownActualRect)
        window.macApp.setAxFrame(window.windowId, frame.topLeftCorner, frame.size)
    }
    for app in MacApp.allAppsMap.values {
        app.restoreEnhancedUserInterface(pending)
    }
}

@MainActor
private func restoredFrame(_ window: MacWindow, actualRect: Rect?) -> Rect {
    let parkedOnMonitor = window.isHiddenInCorner ? window.nodeMonitor : nil
    let monitor = parkedOnMonitor ?? actualRect?.center.monitorApproximation ?? window.nodeMonitor ?? mainMonitor
    let visibleRect = monitor.visibleRect
    let size = window.lastFloatingSize ?? visibleRect.size
    return Rect(
        topLeftX: visibleRect.minX + max(0, (visibleRect.width - size.width) / 2),
        topLeftY: visibleRect.minY + max(0, (visibleRect.height - size.height) / 2),
        width: size.width,
        height: size.height,
    )
}

@MainActor
private func makeAllWindowsVisibleAndRestoreSize() async throws {
    // Make all windows fullscreen before Quit
    for window in windowsToRestore {
        let actualRect = try await window.getAxRect()
        let frame = restoredFrame(window, actualRect: actualRect)
        try await window.setAxFrameBlocking(frame.topLeftCorner, frame.size)
    }
}

@MainActor
func terminateApp() -> Never {
    NSApplication.shared.terminate(nil)
    die("Unreachable code")
}

extension String {
    func copyToClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.declareTypes([.string], owner: nil)
        pasteboard.setString(self, forType: .string)
    }
}

func - (a: CGPoint, b: CGPoint) -> CGPoint {
    CGPoint(x: a.x - b.x, y: a.y - b.y)
}

func + (a: CGPoint, b: CGPoint) -> CGPoint {
    CGPoint(x: a.x + b.x, y: a.y + b.y)
}

extension CGPoint: ConvenienceCopyable {}

extension CGPoint {
    func distance(toOuterFrame rect: Rect) -> CGFloat {
        let dx = max(rect.minX - x, 0, x - (rect.maxX - 1))
        let dy = max(rect.minY - y, 0, y - (rect.maxY - 1))
        return CGPoint(x: dx, y: dy).vectorLength
    }

    func coerce(in rect: Rect) -> CGPoint? {
        guard let xRange = rect.minX.until(incl: rect.maxX - 1) else { return nil }
        guard let yRange = rect.minY.until(incl: rect.maxY - 1) else { return nil }
        return CGPoint(x: x.coerce(in: xRange), y: y.coerce(in: yRange))
    }

    func addingXOffset(_ offset: CGFloat) -> CGPoint { CGPoint(x: x + offset, y: y) }
    func addingYOffset(_ offset: CGFloat) -> CGPoint { CGPoint(x: x, y: y + offset) }
    func addingOffset(_ orientation: Orientation, _ offset: CGFloat) -> CGPoint { orientation == .h ? addingXOffset(offset) : addingYOffset(offset) }

    func getProjection(_ orientation: Orientation) -> Double { orientation == .h ? x : y }

    var vectorLength: CGFloat { sqrt(x * x + y * y) }

    var monitorApproximation: Monitor {
        monitors.first { $0.rect.contains(self) } ?? monitors.minByOrDie { distance(toOuterFrame: $0.rect) }
    }
}

extension CGFloat {
    func div(_ denominator: Int) -> CGFloat? {
        denominator == 0 ? nil : self / CGFloat(denominator)
    }

    func coerce(in range: ClosedRange<CGFloat>) -> CGFloat {
        switch true {
            case self > range.upperBound: range.upperBound
            case self < range.lowerBound: range.lowerBound
            default: self
        }
    }
}

extension CGPoint: @retroactive Hashable { // todo migrate to self written Point
    public func hash(into hasher: inout Hasher) {
        hasher.combine(x)
        hasher.combine(y)
    }
}

#if DEBUG
    let isDebug = true
#else
    let isDebug = false
#endif

func debugFocusLog(_ message: @autoclosure () -> String) {
    guard isDebug else { return }
    fputs("[focus-debug] \(Date()) \(message())\n", stderr)
}

func debugWorkspaceSidebarRenameLog(_ message: @autoclosure () -> String) {
    guard isDebug else { return }
    fputs("[sidebar-rename-debug] \(Date()) \(message())\n", stderr)
}

func debugWorkspaceSidebarHoverLog(_ message: @autoclosure () -> String) {
    guard isDebug, ProcessInfo.processInfo.environment["WINMUX_DEBUG_SIDEBAR_HOVER"] == "1" else { return }
    fputs("[sidebar-hover-debug] \(Date()) \(message())\n", stderr)
}

func debugWorkspaceSidebarEdgeTrapLog(_ message: @autoclosure () -> String) {
    guard isDebug, ProcessInfo.processInfo.environment["WINMUX_DEBUG_SIDEBAR_EDGE_TRAP"] == "1" else { return }
    fputs("[sidebar-edge-trap-debug] \(Date()) \(message())\n", stderr)
}

func debugWorkspaceSidebarProjectLog(_ message: @autoclosure () -> String) {
    guard isDebug, ProcessInfo.processInfo.environment["WINMUX_DEBUG_SIDEBAR_PROJECT"] == "1" else { return }
    fputs("[sidebar-project-debug] \(Date()) \(message())\n", stderr)
}

@inlinable
func checkCancellation() throws(CancellationError) {
    if Task.isCancelled {
        throw CancellationError()
    }
}
