import Foundation
import Synchronization

/// Runs blocking work (`waitpid`, poll loops, sleeps) on a thread of its own.
///
/// Swift concurrency's pool has one thread per core and never grows, so work
/// that blocks it for seconds stalls unrelated async code: on a 3-core CI
/// runner, three parallel usage probes froze every other test until they
/// finished. GCD's workers are no better, since FileHandle readability
/// handlers share them.
enum BlockingWork {
    static func run<T: Sendable>(
        _ name: String,
        _ work: @escaping @Sendable () -> T
    ) async -> T {
        await withCheckedContinuation { continuation in
            start(name) { continuation.resume(returning: work()) }
        }
    }

    /// Like `run`, but cancelling the calling task sets the flag passed to
    /// `work`. Nothing interrupts `work`, so it must check the flag itself.
    static func runCancellable<T: Sendable>(
        _ name: String,
        _ work: @escaping @Sendable (CancellationFlag) throws -> T
    ) async throws -> T {
        let flag = CancellationFlag()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                start(name) { continuation.resume(with: Result { try work(flag) }) }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    private static func start(_ name: String, _ body: @escaping @Sendable () -> Void) {
        let thread = Thread(block: body)
        thread.name = name
        // Matches the utility tasks this work used to run in.
        thread.qualityOfService = .utility
        thread.start()
    }
}

/// Set once the task that started a piece of blocking work is cancelled.
final class CancellationFlag: Sendable {
    private let state = Atomic<Bool>(false)

    var isCancelled: Bool { state.load(ordering: .relaxed) }

    func cancel() { state.store(true, ordering: .relaxed) }
}
