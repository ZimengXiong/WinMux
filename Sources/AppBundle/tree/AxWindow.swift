import AppKit
import os

struct AxFrameRecord: Sendable {
    var requestedTopLeft: CGPoint?
    var requestedSize: CGSize?
    var observed: Rect?
    var isSizeAcknowledged: Bool
    var requestSerial: UInt64
    var writtenAt: ContinuousClock.Instant
}

enum AxFrameRecords {
    private struct Entry: Sendable {
        var record: AxFrameRecord? = nil
        var latestRequestSerial: UInt64 = 0
    }

    private static let entries = OSAllocatedUnfairLock(initialState: [UInt32: Entry]())

    static subscript(windowId: UInt32) -> AxFrameRecord? {
        get { entries.withLock { $0[windowId]?.record } }
        set { entries.withLock { $0[windowId, default: Entry()].record = newValue } }
    }

    static func registerRequest(_ windowId: UInt32) -> UInt64 {
        entries.withLock {
            $0[windowId, default: Entry()].latestRequestSerial += 1
            return $0[windowId, default: Entry()].latestRequestSerial
        }
    }

    static func hasPendingRequest(_ windowId: UInt32) -> Bool {
        entries.withLock {
            guard let entry = $0[windowId], entry.latestRequestSerial > 0 else { return false }
            return entry.record?.requestSerial != entry.latestRequestSerial
        }
    }

    static func remove(_ windowId: UInt32) {
        entries.withLock { $0[windowId] = nil }
    }
}

extension AXUIElement {
    func getMultiple(_ keys: [String]) -> [String: AnyObject] { getMultipleOrTimeout(keys).valueOrNil ?? [:] }

    func getMultipleOrTimeout(_ keys: [String]) -> ResOrTimeout<[String: AnyObject]> {
        var raw: CFArray?
        let error = AXUIElementCopyMultipleAttributeValues(self, keys as CFArray, AXCopyMultipleAttributeOptions(rawValue: 0), &raw)
        if error == .cannotComplete { return .timeout }
        guard error == .success, let raw, CFArrayGetCount(raw) == keys.count else { return .res(nil) }
        var result: [String: AnyObject] = [:]
        withExtendedLifetime(raw) {
            for (index, key) in keys.enumerated() {
                guard let pointer = CFArrayGetValueAtIndex(raw, index) else { continue }
                let value = Unmanaged<AnyObject>.fromOpaque(pointer).takeUnretainedValue()
                if !isMissingAxValue(value) { result[key] = value }
            }
        }
        return .res(result)
    }

    func getFrame() -> Rect? {
        getMultiple([Ax.topLeftCornerAttr.key, Ax.sizeAttr.key]).frame
    }
}

private func isMissingAxValue(_ value: AnyObject) -> Bool {
    value is NSNull || CFGetTypeID(value) == AXValueGetTypeID() && AXValueGetType(value as! AXValue) == .axError
}

extension [String: AnyObject] {
    var frame: Rect? {
        guard let topLeft = self[Ax.topLeftCornerAttr.key].flatMap(Ax.topLeftCornerAttr.getter),
              let size = self[Ax.sizeAttr.key].flatMap(Ax.sizeAttr.getter)
        else { return nil }
        return Rect(topLeftX: topLeft.x, topLeftY: topLeft.y, width: size.width, height: size.height)
    }
}

struct AxAttributeSnapshot: AxUiElementMock {
    private let element: AXUIElement
    private let keys: Set<String>
    private let values: ResOrTimeout<[String: AnyObject]>

    init(_ element: AXUIElement, _ keys: [String]) {
        self.element = element
        self.keys = Set(keys)
        self.values = element.getMultipleOrTimeout(keys)
    }

    func get<Attr: ReadableAttr>(_ attr: Attr) -> Attr.T? { getOrTimeout(attr).valueOrNil }

    func getOrTimeout<Attr: ReadableAttr>(_ attr: Attr) -> ResOrTimeout<Attr.T> {
        guard keys.contains(attr.key) else { return element.getOrTimeout(attr) }
        return switch values {
            case .res(let values): .res(values?[attr.key].flatMap(attr.getter))
            case .timeout: .timeout
        }
    }

    func containingWindowId() -> CGWindowID? { element.containingWindowId() }
}

final class AxWindow {
    let windowId: UInt32
    let ax: AXUIElement
    private let axSubscriptions: [AxSubscription]

    var frameRecord: AxFrameRecord? {
        get { AxFrameRecords[windowId] }
        set { AxFrameRecords[windowId] = newValue }
    }

    private init(windowId: UInt32, _ ax: AXUIElement, _ axSubscriptions: [AxSubscription]) {
        self.windowId = windowId
        self.ax = ax
        assert(!axSubscriptions.isEmpty)
        self.axSubscriptions = axSubscriptions
    }

    deinit {
        AxFrameRecords.remove(windowId)
    }

    static func new(windowId: UInt32, _ ax: AXUIElement, _ nsApp: NSRunningApplication, _ job: RunLoopJob) throws -> AxWindow? {
        // The 1s messaging-timeout cap set on the app element does not extend to window
        // elements — they'd use the 6s global default, so one CPU-starved app with N windows
        // could stall its AX thread for 6×N seconds per refresh.
        AXUIElementSetMessagingTimeout(ax, 1.0)
        let handlers: HandlerToNotifKeyMapping = [
            (refreshObs, [kAXUIElementDestroyedNotification, kAXWindowDeminiaturizedNotification, kAXWindowMiniaturizedNotification]),
            (movedObs, [kAXMovedNotification]),
            (resizedObs, [kAXResizedNotification]),
        ]
        let subscriptions = try AxSubscription.bulkSubscribe(nsApp, ax, job, handlers)
        return !subscriptions.isEmpty ? AxWindow(windowId: windowId, ax, subscriptions) : nil
    }
}
