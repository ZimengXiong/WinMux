@testable import AppBundle
import Common
import Foundation

struct SimTraceFile: Codable {
    let scenarios: [SimTrace]
}

struct SimTrace: Codable {
    let name: String
    var requires: [SimCapability]?
    let monitors: [SimDisplay]
    var steps: [SimStep]
}

enum SimCapability: String, Codable, CaseIterable {
    case forcedRepair = "forced-repair"
    case visibleFocus = "visible-focus"
    case axTimeout = "ax-timeout"
    case lightRequeue = "light-requeue"
}

struct SimDisplay: Codable, Hashable {
    let x: Int
    var y: Int? = nil
    var w: Int? = nil
    var h: Int? = nil
    var main: Bool? = nil

    var point: CGPoint { CGPoint(x: x, y: y ?? 0) }

    func monitor(id: Int) -> TestMonitor {
        let rect = Rect(topLeftX: CGFloat(x), topLeftY: CGFloat(y ?? 0), width: CGFloat(w ?? 1920), height: CGFloat(h ?? 1080))
        return TestMonitor(
            monitorAppKitNsScreenScreensId: id,
            name: "Display \(id)",
            rect: rect,
            visibleRect: rect,
            isMain: main ?? false,
        )
    }
}

enum SimDisplayTarget: Codable, Hashable {
    case number(Int)
    case main
    case secondary

    init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let number = try? container.decode(Int.self) {
            self = .number(number)
            return
        }
        switch try container.decode(String.self) {
            case "main": self = .main
            case "secondary": self = .secondary
            case let other: throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown display '\(other)'")
        }
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
            case .number(let number): try container.encode(number)
            case .main: try container.encode("main")
            case .secondary: try container.encode("secondary")
        }
    }

    var description: MonitorDescription {
        switch self {
            case .number(let number): .sequenceNumber(number)
            case .main: .main
            case .secondary: .secondary
        }
    }
}

struct SimFocus: Codable, Hashable {
    var window: UInt32? = nil
    var workspace: String? = nil
}

enum SimWindowKind: String, Codable {
    case tiling, floating, popup
}

enum SimNativeState: String, Codable {
    case normal, fullscreen, minimized
}

enum SimOp: String, Codable {
    case open, close, native, activate, blank, rename, config, displays, sleep, wake, observe, observed, idle, expect
    case focusWindow = "focus_window"
    case focusWorkspace = "focus_workspace"
    case moveWindow = "move_window"
    case deleteWorkspace = "delete_workspace"
    case moveWorkspace = "move_workspace"
    case newProject = "new_project"
    case switchProject = "switch_project"
    case deleteProject = "delete_project"
}

struct SimStep: Codable {
    let op: SimOp
    var note: String? = nil
    var window: UInt32? = nil
    var app: Int32? = nil
    var kind: SimWindowKind? = nil
    var focused: Bool? = nil
    var state: SimNativeState? = nil
    var stalled: [UInt32]? = nil
    var timeout: Bool? = nil
    var workspace: String? = nil
    var label: String? = nil
    var project: String? = nil
    var to: [Int]? = nil
    var force: [String: [SimDisplayTarget]]? = nil
    var persistent: [String]? = nil
    var monitors: [SimDisplay]? = nil
    var settle: Bool? = nil
    var focus: SimFocus? = nil
    var visible: [String: String]? = nil
    var workspaces: [String: [UInt32]]? = nil
    var projects: [String: String]? = nil
    var minimized: [UInt32]? = nil
    var labels: [String: String]? = nil
    var gone: [String]? = nil

    init(_ op: SimOp) { self.op = op }

    var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self)).flatMap { String(data: $0, encoding: .utf8) } ?? op.rawValue
    }
}

struct SimSnapshot: Equatable {
    let focusedWindow: UInt32?
    let focusedWorkspace: String
    let visible: [String: String]
    let workspaces: [String: [UInt32]]
    let projects: [String: String]
    let minimized: [UInt32]
    let labels: [String: String]
}

struct SimRandom: RandomNumberGenerator {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }

    mutating func chance(_ probability: Double) -> Bool { Double.random(in: 0 ..< 1, using: &self) < probability }

    mutating func pick<T>(_ items: [T]) -> T? { items.randomElement(using: &self) }
}
