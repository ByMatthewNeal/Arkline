import Foundation

/// Runs `work` with a wall-clock timeout. If the timeout fires first, the
/// in-flight task is cancelled and `CancellationError` is thrown. Requires
/// Swift 5.9+ structured concurrency.
///
/// Usage:
///   let result = try await withAsyncTimeout(seconds: 10) {
///       try await someSlowOperation()
///   }
func withAsyncTimeout<T: Sendable>(
    seconds: Double,
    work: @Sendable @escaping () async throws -> T
) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(for: .seconds(seconds))
            throw CancellationError()
        }
        defer { group.cancelAll() }
        return try await group.next()!
    }
}
