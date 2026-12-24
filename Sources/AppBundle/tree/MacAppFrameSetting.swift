import AppKit
import Common
import os

private let settledFrameTolerance: CGFloat = 0.5
private let repeatedRequestTolerance: CGFloat = 0.01
private let ownFrameEchoTolerance: CGFloat = 1
private let snappedSizeTolerance: CGFloat = 40
private let ownFrameEchoWindow: Duration = .seconds(2)
private let enhancedUserInterfaceIdleRestoreDelay: TimeInterval = 3

private func isClose(_ a: CGPoint, _ b: CGPoint, _ tolerance: CGFloat) -> Bool {
    abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
}

private func isClose(_ a: CGSize, _ b: CGSize, _ tolerance: CGFloat) -> Bool {
    abs(a.width - b.width) <= tolerance && abs(a.height - b.height) <= tolerance
}

func isFrameSizeSettled(current: CGSize?, requested: CGSize, _ record: AxFrameRecord?) -> Bool {
    guard let current else { return false }
    if isClose(current, requested, settledFrameTolerance) { return true }
    guard let record, record.isSizeAcknowledged,
          let lastRequested = record.requestedSize,
          let lastObserved = record.observed?.size
    else { return false }
    return isClose(lastRequested, requested, repeatedRequestTolerance) &&
        isClose(lastObserved, current, settledFrameTolerance) &&
        isClose(current, requested, snappedSizeTolerance)
}

func isOwnFrame(_ rect: Rect, _ record: AxFrameRecord) -> Bool {
    let topLefts = [record.requestedTopLeft, record.observed?.topLeftCorner].compactMap { $0 }
    guard topLefts.contains(where: { isClose($0, rect.topLeftCorner, ownFrameEchoTolerance) }) else { return false }
    if let requestedSize = record.requestedSize, isClose(requestedSize, rect.size, snappedSizeTolerance) { return true }
    guard let observedSize = record.observed?.size else { return record.requestedSize == nil }
    return isClose(observedSize, rect.size, ownFrameEchoTolerance)
}

func ownFrameEcho(windowId: UInt32?, _ ax: AXUIElement, notif: String) -> Rect? {
    guard let windowId, !isLeftMouseButtonDown,
          var record = AxFrameRecords[windowId],
          ContinuousClock.now - record.writtenAt < ownFrameEchoWindow
    else { return nil }
    AXUIElementSetMessagingTimeout(ax, 1.0)
    let values = ax.getMultiple([Ax.topLeftCornerAttr.key, Ax.sizeAttr.key, Ax.isFullscreenAttr.key])
    guard let rect = values.frame,
          values[Ax.isFullscreenAttr.key].flatMap(Ax.isFullscreenAttr.getter) != true,
          isOwnFrame(rect, record)
    else { return nil }
    record.observed = rect
    if notif == kAXResizedNotification as String { record.isSizeAcknowledged = true }
    AxFrameRecords[windowId] = record
    return rect
}

func setFrame(
    _ window: AxWindow,
    _ enhancedUserInterface: EnhancedUserInterfaceHold,
    _ topLeft: CGPoint?,
    _ size: CGSize?,
    requestSerial: UInt64,
    _ job: RunLoopJob,
) throws {
    if serverArgs.isReadOnly { return }
    let previous = window.frameRecord
    let current = window.ax.getFrame()
    let needsTopLeft = topLeft.map { topLeft in
        current.map { !isClose($0.topLeftCorner, topLeft, settledFrameTolerance) } ?? true
    } ?? false
    var needsSize = size.map { !isFrameSizeSettled(current: current?.size, requested: $0, previous) } ?? false
    if !needsTopLeft && !needsSize {
        var settled = previous ?? AxFrameRecord(
            requestedTopLeft: topLeft,
            requestedSize: size,
            observed: current,
            isSizeAcknowledged: false,
            requestSerial: requestSerial,
            writtenAt: .now,
        )
        settled.requestSerial = requestSerial
        window.frameRecord = settled
        return
    }

    try job.checkCancellation()
    enhancedUserInterface.holdOff()
    try job.checkCancellation()
    window.frameRecord = AxFrameRecord(
        requestedTopLeft: topLeft ?? previous?.requestedTopLeft,
        requestedSize: size ?? previous?.requestedSize,
        observed: nil,
        isSizeAcknowledged: false,
        requestSerial: requestSerial,
        writtenAt: .now,
    )
    if let size, needsSize, try !write(window.ax, Ax.sizeAttr, size, job) {
        return forgetAppliedFrame(window)
    }
    try job.checkCancellation()
    if let topLeft, needsTopLeft, try !write(window.ax, Ax.topLeftCornerAttr, topLeft, job) {
        return forgetAppliedFrame(window)
    }
    try job.checkCancellation()

    var observed = window.ax.getFrame()
    if let size, needsTopLeft, let observedSize = observed?.size, !isFrameSizeSettled(current: observedSize, requested: size, previous) {
        needsSize = true
        if try !write(window.ax, Ax.sizeAttr, size, job) { return forgetAppliedFrame(window) }
        observed = window.ax.getFrame()
    } else if let topLeft, !needsTopLeft, let drifted = observed?.topLeftCorner, !isClose(drifted, topLeft, settledFrameTolerance) {
        if try !write(window.ax, Ax.topLeftCornerAttr, topLeft, job) { return forgetAppliedFrame(window) }
        observed = window.ax.getFrame()
    }

    let keepsPreviousSize = if !needsSize, let before = previous?.observed?.size, let after = observed?.size {
        isClose(before, after, settledFrameTolerance)
    } else {
        false
    }
    window.frameRecord = AxFrameRecord(
        requestedTopLeft: topLeft ?? observed?.topLeftCorner,
        requestedSize: size ?? (keepsPreviousSize ? previous?.requestedSize : nil),
        observed: observed,
        isSizeAcknowledged: keepsPreviousSize && previous?.isSizeAcknowledged == true,
        requestSerial: requestSerial,
        writtenAt: .now,
    )
}

private func write<Attr: WritableAttr>(_ element: AXUIElement, _ attr: Attr, _ value: Attr.T, _ job: RunLoopJob) throws -> Bool {
    guard let raw = attr.setter(value) else { return true }
    if AXUIElementSetAttributeValue(element, attr.key as CFString, raw) != .cannotComplete { return true }
    try job.checkCancellation()
    return AXUIElementSetAttributeValue(element, attr.key as CFString, raw) != .cannotComplete
}

private func forgetAppliedFrame(_ window: AxWindow) {
    window.frameRecord = nil
    let windowId = window.windowId
    Task { @MainActor in
        guard let window = Window.get(byId: windowId) else { return }
        window.lastAppliedLayoutPhysicalRect = nil
        if !WindowMouseInteractionOpacityController.shared.shouldSuppressObserverEvent(windowId: windowId) {
            window.recordAuthoritativeActualRect(nil)
        }
    }
}

private struct HeldEnhancedUserInterfaces: Sendable {
    var pids: Set<pid_t> = []
    var isTerminating = false
}

private let heldEnhancedUserInterfaces = OSAllocatedUnfairLock(initialState: HeldEnhancedUserInterfaces())

func restoreAllEnhancedUserInterfacesForTermination() {
    let pids = heldEnhancedUserInterfaces.withLock { held in
        held.isTerminating = true
        let pids = held.pids
        held.pids = []
        return pids
    }
    for pid in pids {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        app.set(Ax.enhancedUserInterfaceAttr, true)
    }
}

final class EnhancedUserInterfaceHold: Sendable {
    private enum State {
        case unknown, notEnabled, heldOff
    }

    private let pid: pid_t
    private let axApp: ThreadGuardedValue<AXUIElement>
    private let state = ThreadGuardedValue<State>(.unknown)
    private let idleTimer = ThreadGuardedValue<Timer?>(nil)

    init(pid: pid_t, _ axApp: ThreadGuardedValue<AXUIElement>) {
        self.pid = pid
        self.axApp = axApp
    }

    func holdOff() {
        if NSWorkspace.shared.isVoiceOverEnabled || NSWorkspace.shared.isSwitchControlEnabled {
            restore()
            return
        }
        if state.threadGuarded == .unknown {
            state.threadGuarded = turnOffIfEnabled() ? .heldOff : .notEnabled
            scheduleIdleTimer()
        } else if state.threadGuarded == .heldOff {
            scheduleIdleTimer()
        }
    }

    func destroy() {
        idleTimer.threadGuarded?.invalidate()
        idleTimer.destroy()
        state.destroy()
        _ = heldEnhancedUserInterfaces.withLock { [pid] in $0.pids.remove(pid) }
    }

    private func turnOffIfEnabled() -> Bool {
        guard axApp.threadGuarded.get(Ax.enhancedUserInterfaceAttr) == true else { return false }
        let mayHold = heldEnhancedUserInterfaces.withLock { [pid] held in
            if !held.isTerminating { held.pids.insert(pid) }
            return !held.isTerminating
        }
        guard mayHold else { return false }
        switch setEnabled(false) {
            case .success, .notImplemented, .cannotComplete: break
            default:
                _ = heldEnhancedUserInterfaces.withLock { [pid] in $0.pids.remove(pid) }
                return false
        }
        if heldEnhancedUserInterfaces.withLock({ $0.isTerminating }) {
            _ = setEnabled(true)
            return false
        }
        return true
    }

    func restore() {
        idleTimer.threadGuarded?.invalidate()
        idleTimer.threadGuarded = nil
        if state.threadGuarded == .heldOff && setEnabled(true) == .cannotComplete {
            scheduleIdleTimer()
            return
        }
        state.threadGuarded = .unknown
        _ = heldEnhancedUserInterfaces.withLock { [pid] in $0.pids.remove(pid) }
    }

    private func setEnabled(_ isEnabled: Bool) -> AXError {
        AXUIElementSetAttributeValue(axApp.threadGuarded, Ax.enhancedUserInterfaceAttr.key as CFString, isEnabled as CFTypeRef)
    }

    private func scheduleIdleTimer() {
        if let timer = idleTimer.threadGuarded {
            timer.fireDate = Date(timeIntervalSinceNow: enhancedUserInterfaceIdleRestoreDelay)
            return
        }
        let timer = Timer(timeInterval: enhancedUserInterfaceIdleRestoreDelay, repeats: false) { [weak self] _ in
            self?.restore()
        }
        RunLoop.current.add(timer, forMode: .default)
        idleTimer.threadGuarded = timer
    }
}
