@testable import AppBundle
import Common
import Foundation
import XCTest

@MainActor
final class SimFuzzTest: XCTestCase {
    override func tearDown() async throws { SimWorld.tearDown() }

    func testSeededWorkflowsKeepInvariants() async throws {
        let environment = ProcessInfo.processInfo.environment
        let first = environment["WINMUX_SIM_SEED"].flatMap { UInt64($0) } ?? 1
        let count = environment["WINMUX_SIM_COUNT"].flatMap { UInt64($0) } ?? 64
        let steps = environment["WINMUX_SIM_STEPS"].flatMap { Int($0) } ?? 40
        for seed in first ..< first + count {
            print("SIM seed \(seed)")
            guard try await run(seed: seed, steps: steps, verbose: count == 1) else { return }
        }
    }

    private func run(seed: UInt64, steps: Int, verbose: Bool) async throws -> Bool {
        var generator = SimGenerator(seed: seed)
        let displays = generator.displays()
        let world = SimWorld(displays: displays)
        var trace: [String] = []
        for _ in 0 ..< steps {
            let step = generator.step(for: world)
            trace.append(step.json)
            if verbose { print("SIM \(step.json)") }
            let problems = try await world.apply(step)
            guard problems.isEmpty else {
                XCTFail("seed \(seed)\n" + (problems + ["displays \(displays)"] + trace).joined(separator: "\n"))
                return false
            }
        }
        return true
    }
}

@MainActor
private struct SimGenerator {
    private var random: SimRandom
    private static let names = ["1", "2", "3", "4", "5", "mail", "web"]
    private static let forcedNames = ["1", "2", "3", "mail"]
    private static let targets: [SimDisplayTarget] = [.main, .secondary, .number(1), .number(2), .number(3)]
    private static let layouts: [[SimDisplay]] = [
        [SimDisplay(x: 0, main: true)],
        [SimDisplay(x: 0, main: true), SimDisplay(x: 1920)],
        [SimDisplay(x: 0), SimDisplay(x: 1920, main: true)],
        [SimDisplay(x: 0, main: true), SimDisplay(x: -1920)],
        [SimDisplay(x: 0, main: true), SimDisplay(x: 1920), SimDisplay(x: -1920)],
        [SimDisplay(x: 0, main: true), SimDisplay(x: 0, y: -1440, w: 2560, h: 1440)],
        [SimDisplay(x: 0, w: 1512, h: 982, main: true), SimDisplay(x: 1512, w: 3840, h: 2160)],
    ]
    private static let weights: [(op: SimOp, weight: Int)] = [
        (.open, 9), (.close, 6), (.native, 5), (.activate, 3), (.focusWindow, 4), (.focusWorkspace, 8),
        (.moveWindow, 5), (.blank, 2), (.rename, 1), (.deleteWorkspace, 2), (.moveWorkspace, 4), (.newProject, 1),
        (.switchProject, 2), (.deleteProject, 1), (.config, 5), (.displays, 4), (.wake, 2), (.observe, 3),
        (.observed, 3), (.idle, 1),
    ]
    private static let deck: [SimOp] = weights.flatMap { Array(repeating: $0.op, count: $0.weight) }

    init(seed: UInt64) { random = SimRandom(seed: seed) }

    mutating func displays() -> [SimDisplay] { random.pick(Self.layouts).orDie() }

    mutating func step(for world: SimWorld) -> SimStep {
        while true {
            guard var step = candidate(random.pick(Self.deck).orDie(), world) else { continue }
            if [.wake, .displays, .native].contains(step.op), random.chance(0.25) {
                step.settle = false
            }
            return step
        }
    }

    private mutating func candidate(_ op: SimOp, _ world: SimWorld) -> SimStep? {
        var step = SimStep(op)
        switch op {
            case .open:
                guard world.windows.count < 9 else { return nil }
                step.window = (world.windows.keys.max() ?? 0) + 1
                step.app = Int32.random(in: 1 ... 3, using: &random)
                step.kind = random.pick([.tiling, .tiling, .tiling, .tiling, .floating, .popup])
                if step.kind != .popup, random.chance(0.2) { step.focused = false }
            case .close:
                step.window = window(world) { _ in true }
                guard step.window != nil else { return nil }
            case .native:
                step.window = window(world) { !($0.parent is MacosPopupWindowsContainer) }
                guard let window = step.window.flatMap({ world.windows[$0] }) else { return nil }
                let isNormal = !window.nativeIsMacosFullscreen && !window.nativeIsMacosMinimized
                step.state = isNormal ? random.pick([.fullscreen, .minimized]) : .normal
                if simCapabilities.contains(.axTimeout), random.chance(0.15) { step.stalled = [window.windowId] }
            case .activate:
                if random.chance(0.2) { return step }
                step.window = window(world) { !$0.nativeIsMacosMinimized && $0.nodeWorkspace != nil }
                guard step.window != nil else { return nil }
            case .focusWindow:
                step.window = window(world, where: \.participatesInWorkspaceFocus)
                guard step.window != nil else { return nil }
            case .focusWorkspace:
                step.workspace = random.pick(Self.names)
            case .moveWindow:
                step.window = window(world, where: \.participatesInWorkspaceFocus)
                step.workspace = random.pick(Self.names)
                guard step.window != nil else { return nil }
            case .rename:
                step.workspace = random.pick(Workspace.all.map(\.name))
                step.label = random.pick(["Code", "Chat"])
            case .deleteWorkspace:
                step.workspace = random.pick(Workspace.all.map(\.name))
            case .moveWorkspace:
                step.workspace = random.pick(Workspace.all.map(\.name))
                step.to = random.pick(world.displays).map { [$0.x, $0.y ?? 0] }
            case .newProject:
                guard winMuxWorkspaceState.projectsById.count < 4 else { return nil }
            case .switchProject:
                step.project = random.pick(projects())
            case .deleteProject:
                step.project = random.pick(projects().filter { $0 != workspaceProjectDefaultId.rawValue })
                guard step.project != nil else { return nil }
            case .config:
                if simCapabilities.contains(.forcedRepair), random.chance(0.6) {
                    var force: [String: [SimDisplayTarget]] = [:]
                    for name in sample(Self.forcedNames, upTo: 3) { force[name] = sample(Self.targets, upTo: 2) }
                    step.force = force
                } else {
                    step.persistent = sample(Self.names, upTo: 3)
                }
            case .displays:
                step.monitors = displays()
            case .observe:
                step.window = window(world) { world.observations[$0.windowId] == nil }
                step.settle = false
                guard step.window != nil else { return nil }
            case .observed:
                step.window = random.pick(world.observations.keys.sorted())
                if random.chance(0.3) { step.timeout = true }
                guard step.window != nil else { return nil }
            case .blank, .wake, .idle:
                break
            case .sleep, .expect:
                return nil
        }
        return step
    }

    private mutating func window(_ world: SimWorld, where isWanted: (TestWindow) -> Bool) -> UInt32? {
        random.pick(world.windows.values.filter(isWanted).map(\.windowId).sorted())
    }

    private mutating func sample<T>(_ items: [T], upTo limit: Int) -> [T] {
        Array(items.shuffled(using: &random).prefix(Int.random(in: 0 ... limit, using: &random)))
    }

    private func projects() -> [String] { winMuxWorkspaceState.projectsById.keys.map(\.rawValue).sorted() }
}
