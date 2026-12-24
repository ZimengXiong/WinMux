@testable import AppBundle
import Common

final class TestApp: AbstractApp {
    let pid: Int32
    let rawAppBundleId: String?
    let name: String?
    let execPath: String? = nil
    let bundlePath: String? = nil
    @MainActor
    static let shared = TestApp(pid: 0)
    @MainActor
    private static var appsByPid: [Int32: TestApp] = [:]

    private init(pid: Int32) {
        self.pid = pid
        self.rawAppBundleId = pid == 0 ? "bobko.WinMux.test-app" : "bobko.WinMux.test-app-\(pid)"
        self.name = rawAppBundleId
    }

    @MainActor
    static func withPid(_ pid: Int32) -> TestApp {
        if pid == 0 { return shared }
        if let existing = appsByPid[pid] { return existing }
        let app = TestApp(pid: pid)
        appsByPid[pid] = app
        return app
    }

    @MainActor
    static func resetAll() {
        for app in [shared] + appsByPid.values {
            app.focusedWindow = nil
            app.windows = []
        }
    }

    var _windows: [Window] = []
    var windows: [Window] {
        get { _windows }
        set {
            if let focusedWindow {
                check(newValue.contains(focusedWindow))
            }
            _windows = newValue
        }
    }

    private var _focusedWindow: Window? = nil
    var focusedWindow: Window? {
        get { _focusedWindow }
        set {
            if let window = newValue {
                check(windows.contains(window))
            }
            _focusedWindow = newValue
        }
    }
    @MainActor func getFocusedWindow() -> Window? { _focusedWindow }
}
