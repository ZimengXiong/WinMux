import Dispatch

nonisolated(unsafe) public var isCli = true
var isServer: Bool { !isCli }

nonisolated(unsafe) public var terminationHandler: TerminationHandler = EmptyTerminationHandler()

struct EmptyTerminationHandler: TerminationHandler {
    func beforeTermination() {}
    func beginEmergencyTermination(_ pending: DispatchGroup) {}
}

@MainActor
public protocol TerminationHandler: Sendable {
    func beforeTermination() async throws
    func beginEmergencyTermination(_ pending: DispatchGroup)
}
