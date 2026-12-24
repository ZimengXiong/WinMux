import CoreGraphics
import Foundation

@MainActor
private var cache: [UInt32: MacOsWindowLevel] = [:]
@MainActor
private var lastFullQueryUptime: TimeInterval = 0

@MainActor
func getWindowLevel(for windowId: UInt32) -> MacOsWindowLevel? {
    if let existing = cache[windowId] { return existing }

    let now = ProcessInfo.processInfo.systemUptime
    if now - lastFullQueryUptime < 0.1 {
        let level = queryWindowLevels(.optionIncludingWindow, windowId)?[windowId]?.level
        cache[windowId] = level
        return level
    }
    lastFullQueryUptime = now

    guard let windows = queryWindowLevels([.optionAll, .excludeDesktopElements], CGWindowID(0)) else { return nil }
    cache = windows.filter { $0.key == windowId || $0.value.isOnScreen }.mapValues { $0.level }
    return cache[windowId]
}

private func queryWindowLevels(
    _ options: CGWindowListOption,
    _ relativeToWindow: CGWindowID,
) -> [UInt32: (level: MacOsWindowLevel, isOnScreen: Bool)]? {
    guard let windowInfos = CGWindowListCopyWindowInfo(options, relativeToWindow) as? [[String: Any]] else { return nil }
    var result: [UInt32: (level: MacOsWindowLevel, isOnScreen: Bool)] = [:]
    for dict in windowInfos {

        guard let rawWindowLayer = dict[kCGWindowLayer as String] as? NSNumber else { continue }
        let windowLayer = rawWindowLayer.intValue

        guard let rawWindowId = dict[kCGWindowNumber as String] as? NSNumber else { continue }
        let windowId = rawWindowId.uint32Value

        let isOnScreen = (dict[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue == true
        result[windowId] = (level: .new(windowLevel: windowLayer), isOnScreen: isOnScreen)
    }
    return result
}

enum MacOsWindowLevel: Sendable, Equatable {
    case normalWindow
    case alwaysOnTopWindow
    case unknown(windowLevel: Int)

    static func new(windowLevel: Int) -> MacOsWindowLevel {
        switch windowLevel {
            case 0: .normalWindow
            case 3: .alwaysOnTopWindow
            default: .unknown(windowLevel: windowLevel)
        }
    }

    static func fromJson(_ json: Json) -> MacOsWindowLevel? {
        switch json {
            case .string(let str) where str == "normalWindow": .normalWindow
            case .string(let str) where str == "alwaysOnTopWindow": .alwaysOnTopWindow
            case .int(let int): .new(windowLevel: int)
            default: nil
        }
    }

    func toJson() -> Json {
        switch self {
            case .normalWindow: .string("normalWindow")
            case .alwaysOnTopWindow: .string("alwaysOnTopWindow")
            case .unknown(let layerNumber): .int(layerNumber)
        }
    }
}
