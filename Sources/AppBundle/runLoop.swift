import Common
import Foundation
import os

extension Thread {
    @discardableResult
    func runInLoopAsync(
        job: RunLoopJob = RunLoopJob(),
        _ body: @Sendable @escaping (RunLoopJob) -> (),
    ) -> RunLoopJob {
        let action = RunLoopAction(job: job, body)
        // Alternative: CFRunLoopPerformBlock + CFRunLoopWakeUp
        action.perform(#selector(action.action), on: self, with: nil, waitUntilDone: false)
        return job
    }

    func runInLoop<T>(_ body: @Sendable @escaping (RunLoopJob) throws -> T) async throws -> T { // todo try to convert to typed throws
        try checkCancellation()
        let job = RunLoopJob()
        let pending = ResumeOnceContinuation<T>()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                guard pending.store(cont) else {
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.runInLoopAsync(job: job) { job in
                    do {
                        let result = try body(job)
                        pending.take()?.resume(returning: result)
                    } catch {
                        pending.take()?.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            job.cancel()
            pending.take()?.resume(throwing: CancellationError())
        }
    }
}

private final class ResumeOnceContinuation<T>: Sendable {
    private enum State: Sendable {
        case empty
        case waiting(CheckedContinuation<T, any Error>)
        case finished
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: .empty)

    func store(_ cont: CheckedContinuation<T, any Error>) -> Bool {
        state.withLock { state in
            guard case .empty = state else { return false }
            state = .waiting(cont)
            return true
        }
    }

    func take() -> CheckedContinuation<T, any Error>? {
        state.withLock { state in
            defer { state = .finished }
            guard case .waiting(let cont) = state else { return nil }
            return cont
        }
    }
}

private final class RunLoopAction: NSObject, Sendable {
    private let _action: @Sendable (RunLoopJob) -> ()
    let job: RunLoopJob
    private let _refreshSessionEvent: RefreshSessionEvent?
    init(job: RunLoopJob, _ action: @escaping @Sendable (RunLoopJob) -> ()) {
        self.job = job
        _action = action
        _refreshSessionEvent = refreshSessionEvent
    }
    @objc func action() {
        if job.isCancelled { return }
        $refreshSessionEvent.withValue(_refreshSessionEvent) {
            _action(job)
        }
    }
}

final class RunLoopJob: Sendable, WinMuxAny {
    // Alternative 1. In macOS 15, it's possible to use `Atomic<Bool>` from `Synchronization` module
    // Alternative 2. https://github.com/apple/swift-atomics/tree/main but I don't want to add one more dependency just for
    //                AtomicBool
    nonisolated(unsafe) private var _isCancelled: Int32 = 0
    var isCancelled: Bool { _isCancelled == 1 }
    func cancel() {
        while !isCancelled {
            OSAtomicCompareAndSwapInt(0, 1, &_isCancelled)
        }
    }

    static let cancelled: RunLoopJob = RunLoopJob().also { $0.cancel() }

    func checkCancellation() throws {
        if isCancelled {
            throw CancellationError()
        }
    }
}
