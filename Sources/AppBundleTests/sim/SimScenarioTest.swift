@testable import AppBundle
import Common
import Foundation
import XCTest

@MainActor
final class SimScenarioTest: XCTestCase {
    override func tearDown() async throws { SimWorld.tearDown() }

    func testSharedScenarios() async throws {
        let scenarios = try load(projectRoot.appending(path: "script/sim/scenarios.json"))
        XCTAssertGreaterThan(scenarios.count, 20)
        for scenario in scenarios {
            try await replay(scenario)
        }
    }

    func testRecordedTraces() async throws {
        guard let path = ProcessInfo.processInfo.environment["WINMUX_SIM_TRACES"] else {
            throw XCTSkip("WINMUX_SIM_TRACES isn't set")
        }
        for trace in try load(URL(filePath: path)) {
            try await replay(trace)
        }
    }

    private func load(_ url: URL) throws -> [SimTrace] {
        try JSONDecoder().decode(SimTraceFile.self, from: Data(contentsOf: url)).scenarios
    }

    private func replay(_ trace: SimTrace) async throws {
        let missing = Set(trace.requires ?? []).subtracting(simCapabilities)
        if !missing.isEmpty {
            print("SIM skipped '\(trace.name)', it needs \(missing.map(\.rawValue).sorted().joined(separator: ", "))")
            return
        }
        let world = SimWorld(displays: trace.monitors)
        for (index, step) in trace.steps.enumerated() {
            let problems = try await world.apply(step)
            guard problems.isEmpty else {
                XCTFail("'\(trace.name)' step \(index) \(step.json)\n" + problems.joined(separator: "\n"))
                return
            }
        }
    }
}
