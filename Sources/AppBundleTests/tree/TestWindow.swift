@testable import AppBundle
import AppKit

enum TestAxQuery: Sendable {
    case rect, fullscreen, minimized
}

enum TestAxReply: Sendable {
    case answer, missing
}

final class TestWindow: Window, CustomStringConvertible {
    private var _rect: Rect?
    let testApp: TestApp
    @MainActor var axFault: (@MainActor @Sendable (TestAxQuery) async throws -> TestAxReply)? = nil
    private var _isHiddenInCorner: Bool = false
    // Mutating the fake native state models a real state transition, which in production is
    // always accompanied by an AX event that invalidates the last-known-native-state cache.
    @MainActor var nativeIsMacosFullscreen: Bool = false {
        didSet { invalidateLastKnownNativeState() }
    }
    @MainActor var nativeIsMacosMinimized: Bool = false {
        didSet { invalidateLastKnownNativeState() }
    }

    @MainActor
    private init(_ id: UInt32, _ parent: NonLeafTreeNodeObject, _ adaptiveWeight: CGFloat, _ rect: Rect?, _ app: TestApp) {
        _rect = rect
        testApp = app
        super.init(id: id, app, lastFloatingSize: nil, parent: parent, adaptiveWeight: adaptiveWeight, index: INDEX_BIND_LAST)
        recordAuthoritativeActualRect(rect)
    }

    @discardableResult
    @MainActor
    static func new(id: UInt32, parent: NonLeafTreeNodeObject, adaptiveWeight: CGFloat = 1, rect: Rect? = nil, app: TestApp? = nil) -> TestWindow {
        let app = app ?? TestApp.shared
        let wi = TestWindow(id, parent, adaptiveWeight, rect, app)
        app._windows.append(wi)
        return wi
    }

    nonisolated var description: String { "TestWindow(\(windowId))" }

    @MainActor
    override func nativeFocus() {
        appForTests = testApp
        testApp.focusedWindow = self
    }

    override func closeAxWindow() {
        unbindFromParent()
    }

    override var title: String {
        get async { // redundant async. todo create bug report to Swift
            description
        }
    }

    @MainActor override func getAxRect() async throws -> Rect? { // todo change to not Optional
        if let axFault {
            let token = nativeStateObservationToken()
            let observed = _rect
            let rect = try await axFault(.rect) == .answer ? observed : nil
            recordObservedActualRect(rect, token: token)
            return rect
        }
        recordAuthoritativeActualRect(_rect)
        return _rect
    }

    @MainActor private(set) var nativeStateFetchCount = 0

    @MainActor override var isMacosFullscreen: Bool? {
        get async throws {
            nativeStateFetchCount += 1
            let observed = nativeIsMacosFullscreen
            if let axFault {
                return try await axFault(.fullscreen) == .answer ? observed : nil
            }
            return observed
        }
    }

    @MainActor override var isMacosMinimized: Bool {
        get async throws {
            nativeStateFetchCount += 1
            let observed = nativeIsMacosMinimized
            if let axFault {
                return try await axFault(.minimized) == .answer && observed
            }
            return observed
        }
    }

    override var isHiddenInCorner: Bool { _isHiddenInCorner }

    override func setAxFrame(_ topLeft: CGPoint?, _ size: CGSize?) {
        let currentRect = _rect ?? Rect(topLeftX: topLeft?.x ?? 0, topLeftY: topLeft?.y ?? 0, width: size?.width ?? 0, height: size?.height ?? 0)
        _rect = Rect(
            topLeftX: topLeft?.x ?? currentRect.topLeftX,
            topLeftY: topLeft?.y ?? currentRect.topLeftY,
            width: size?.width ?? currentRect.width,
            height: size?.height ?? currentRect.height,
        )
        let windowId = self.windowId
        let rect = _rect
        Task { @MainActor in
            Window.get(byId: windowId)?.recordAuthoritativeActualRect(rect)
        }
        _isHiddenInCorner = false
    }
}
