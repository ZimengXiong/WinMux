@testable import AppBundle
import AppKit
import Common
import XCTest

@MainActor
final class RefreshQueueInterleavingTest: XCTestCase {
    private static let moved = RefreshSessionEvent.ax(kAXMovedNotification as String)
    private static let created = RefreshSessionEvent.ax(kAXWindowCreatedNotification as String)
    private static let focused = RefreshSessionEvent.ax(kAXFocusedWindowChangedNotification as String)
    private static let wake = RefreshSessionEvent.globalObserver(NSWorkspace.didWakeNotification.rawValue)

    override func setUp() async throws {
        setUpWorkspacesForTests()
        config.onFocusChanged = []
        config.onFocusedMonitorChanged = []
        TrayMenuModel.shared.isEnabled = true
    }

    override func tearDown() async throws { setScheduledRefreshOverrideForTests(nil) }

    func testBarrierArrivingDuringFocusSessionGetsItsOwnSession() async throws {
        let queue = RefreshQueueProbe()
        queue.arrive(Self.focused)
        try await queue.waitForSessions(1)
        queue.arrive(Self.created)
        queue.arrive(Self.focused)
        try await queue.drain()
        XCTAssertEqual(queue.unserved, [])
        XCTAssertEqual(queue.sessions.map(\.event.description), [Self.focused, Self.created].map(\.description))
    }

    func testBurstCollapsesIntoOneFollowUp() async throws {
        let queue = RefreshQueueProbe()
        queue.arrive(Self.created)
        try await queue.waitForSessions(1)
        for event in [Self.focused, Self.moved, Self.moved, Self.created, .onTabSwitched, Self.moved] { queue.arrive(event) }
        try await queue.drain()
        XCTAssertEqual(queue.unserved, [])
        XCTAssertEqual(queue.sessions.count, 2)
    }

    func testWakeOutranksEventsThatFollowIt() async throws {
        let queue = RefreshQueueProbe()
        queue.arrive(Self.moved)
        try await queue.waitForSessions(1)
        for event in [Self.wake, .globalObserverLeftMouseUp, Self.moved, .hotkeyBinding] { queue.arrive(event) }
        try await queue.drain()
        XCTAssertEqual(queue.unserved, [])
        XCTAssertEqual(queue.sessions.last?.event.requiresHiddenWindowsReassertion, true)
    }

    func testHotkeyDuringWakeStillReassertsHiddenWindows() async throws {
        let queue = RefreshQueueProbe()
        queue.arrive(Self.wake)
        try await queue.waitForSessions(1)
        try await queue.lightSession(postRefresh: true)
        try await queue.drain()
        XCTAssertEqual(queue.unserved, [])
    }

    func testEventsArrivingInsideLightSessionAreServed() async throws {
        let queue = RefreshQueueProbe()
        try await queue.lightSession(postRefresh: true) {
            queue.arrive(Self.created)
            try await queue.waitForSessions(1)
            queue.arrive(Self.moved)
            queue.arrive(Self.wake)
        }
        try await queue.drain()
        XCTAssertEqual(queue.unserved, [])
    }

    func testLightSessionWithoutPostRefreshRequeuesTheCancelledBarrier() async throws {
        try XCTSkipUnless(simCapabilities.contains(.lightRequeue), "needs \(SimCapability.lightRequeue.rawValue)")
        for event in [Self.created, Self.moved, Self.wake] {
            let queue = RefreshQueueProbe()
            queue.arrive(event)
            try await queue.waitForSessions(1)
            queue.arrive(Self.focused)
            try await queue.lightSession(postRefresh: false)
            try await queue.drain()
            XCTAssertEqual(queue.unserved, [])
        }
    }

    func testSeededInterleavingsServeEveryEvent() async throws {
        let isRepaired = simCapabilities.contains(.lightRequeue)
        let arrivals = [Self.moved, Self.created, Self.focused, Self.wake, .onTabSwitched, .resetManipulatedWithMouse]
        for seed in 1 ... 40 as ClosedRange<UInt64> {
            var random = SimRandom(seed: seed)
            let queue = RefreshQueueProbe()
            var trace: [String] = []
            for _ in 0 ..< 12 {
                switch Int.random(in: 0 ..< 10, using: &random) {
                    case 0 ..< 6:
                        let event = random.pick(arrivals).orDie()
                        trace.append(event.description)
                        queue.arrive(event)
                    case 6 ..< 9:
                        trace.append("finish")
                        try await queue.finishActiveSession()
                    default:
                        guard isRepaired else { continue }
                        let postRefresh = random.chance(0.5)
                        trace.append("light postRefresh=\(postRefresh)")
                        try await queue.lightSession(postRefresh: postRefresh)
                }
            }
            try await queue.drain()
            XCTAssertEqual(queue.unserved, [], "seed \(seed): \(trace.joined(separator: ", "))")
        }
    }
}

@MainActor
private final class RefreshQueueProbe {
    final class Session {
        let event: RefreshSessionEvent
        let gate = AwaitableOneTimeBroadcastLatch()
        var isOver = false
        var isCompleted = false

        init(_ event: RefreshSessionEvent) { self.event = event }
    }

    private(set) var sessions: [Session] = []
    private var arrivals: [(event: RefreshSessionEvent, sessionsBefore: Int)] = []
    private var isDraining = false

    init() {
        setScheduledRefreshOverrideForTests { [weak self] event, _ in
            try await self?.run(event)
        }
    }

    var unserved: [String] {
        arrivals.filter { arrival in
            !sessions.dropFirst(arrival.sessionsBefore).contains { session in
                session.isCompleted &&
                    arrival.event.requiresWindowRefreshBarrier.implies(session.event.requiresWindowRefreshBarrier) &&
                    arrival.event.requiresHiddenWindowsReassertion.implies(session.event.requiresHiddenWindowsReassertion) &&
                    (!arrival.event.canReuseLastAppliedWindowFrames).implies(!session.event.canReuseLastAppliedWindowFrames)
            }
        }.map(\.event.description)
    }

    func arrive(_ event: RefreshSessionEvent) {
        arrivals.append((event, sessions.count))
        scheduleRefreshSession(event)
    }

    func lightSession(postRefresh: Bool, body: @MainActor () async throws -> Void = {}) async throws {
        try await runLightSession(.hotkeyBinding, .forceRun, shouldSchedulePostRefresh: postRefresh, body: body)
    }

    func waitForSessions(_ count: Int) async throws {
        try await wait { self.sessions.count >= count }
    }

    func finishActiveSession() async throws {
        await Task.yield()
        guard let session = sessions.last, !session.isOver else { return }
        await session.gate.signalToAll()
        try await wait { session.isOver }
    }

    func drain() async throws {
        isDraining = true
        for session in sessions { await session.gate.signalToAll() }
        try await waitForScheduledRefreshForTests()
    }

    private func run(_ event: RefreshSessionEvent) async throws {
        let session = Session(event)
        sessions.append(session)
        defer { session.isOver = true }
        if !isDraining { try await session.gate.await() }
        try checkCancellation()
        session.isCompleted = true
    }

    private func wait(until condition: () -> Bool) async throws {
        for _ in 0 ..< 2000 where !condition() {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for a refresh session")
    }
}
