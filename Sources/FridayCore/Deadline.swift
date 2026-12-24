import Foundation

/// Runs `operation` but gives up after `limit`; the loser is cancelled.
func withDeadline<T: Sendable>(
    _ limit: Duration, _ operation: @escaping @Sendable () async throws -> T
) async throws -> T {
    try await race(operation) {
        try await Task.sleep(for: limit)
        throw CleanupError.timeout
    }
}

/// First of `operation` and `timer` to finish decides. Returns at once without waiting for the
/// loser: a provider that ignores cancellation must not be able to hold the caller past its deadline.
func race<T: Sendable>(
    _ operation: @escaping @Sendable () async throws -> T,
    timer: @escaping @Sendable () async throws -> Void
) async throws -> T {
    let (results, sink) = AsyncThrowingStream.makeStream(of: T.self)
    let work = Task {
        do { sink.yield(try await operation()); sink.finish() } catch { sink.finish(throwing: error) }
    }
    let clock = Task {
        do { try await timer() } catch is CancellationError { return } catch { sink.finish(throwing: error) }
    }
    defer { work.cancel(); clock.cancel() }
    return try await withTaskCancellationHandler {
        for try await value in results { return value }
        try Task.checkCancellation()
        throw CleanupError.timeout
    } onCancel: {
        work.cancel(); clock.cancel(); sink.finish(throwing: CancellationError())
    }
}
