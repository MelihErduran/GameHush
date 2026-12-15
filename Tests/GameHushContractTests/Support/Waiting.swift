import Synchronization
import Testing

/// How long a test waits for something that should take milliseconds. Real time, and only a
/// failure limit: a correct engine never gets near it, a stub or a deadlock hits it.
let failureLimit: Duration = .seconds(10)

struct WaitTimedOut: Error, CustomStringConvertible {
    let what: String
    let limit: Duration
    let sourceLocation: SourceLocation

    var description: String {
        "Timed out after \(limit) waiting for: \(what) (\(sourceLocation.fileName):\(sourceLocation.line))"
    }
}

/// Lets a test wait for a condition on a growing list without polling. Everything that appends
/// re-checks the waiters, so a wait ends the moment its condition becomes true.
final class Waitable<Element: Sendable>: Sendable {
    private struct Waiter {
        let predicate: @Sendable ([Element]) -> Bool
        let continuation: CheckedContinuation<[Element], any Error>
    }

    private struct State {
        var elements: [Element] = []
        var waiters: [Int: Waiter] = [:]
        var nextID = 0
    }

    private let state = Mutex(State())

    var elements: [Element] { state.withLock { $0.elements } }

    func append(_ element: Element) {
        update { $0.append(element) }
    }

    /// Changes the elements and wakes every waiter whose condition now holds.
    func update(_ body: (inout [Element]) -> Void) {
        let ready = state.withLock { state -> [(CheckedContinuation<[Element], any Error>, [Element])] in
            body(&state.elements)
            var ready: [(CheckedContinuation<[Element], any Error>, [Element])] = []
            for (id, waiter) in state.waiters where waiter.predicate(state.elements) {
                state.waiters[id] = nil
                ready.append((waiter.continuation, state.elements))
            }
            return ready
        }
        for (continuation, elements) in ready {
            continuation.resume(returning: elements)
        }
    }

    /// Returns the elements as soon as `predicate` holds for them. Throws `WaitTimedOut` after
    /// `limit`, and `CancellationError` if the test is cancelled.
    @discardableResult
    func wait(
        for what: String,
        limit: Duration = failureLimit,
        sourceLocation: SourceLocation = #_sourceLocation,
        until predicate: @escaping @Sendable ([Element]) -> Bool
    ) async throws -> [Element] {
        let id = state.withLock { state in
            state.nextID += 1
            return state.nextID
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let immediate = state.withLock { state -> [Element]? in
                    if predicate(state.elements) { return state.elements }
                    state.waiters[id] = Waiter(predicate: predicate, continuation: continuation)
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                    return
                }
                if Task.isCancelled {
                    fail(id, with: CancellationError())
                    return
                }
                Task { [weak self] in
                    try? await Task.sleep(for: limit)
                    self?.fail(id, with: WaitTimedOut(what: what, limit: limit, sourceLocation: sourceLocation))
                }
            }
        } onCancel: {
            fail(id, with: CancellationError())
        }
    }

    private func fail(_ id: Int, with error: any Error) {
        let waiter = state.withLock { $0.waiters.removeValue(forKey: id) }
        waiter?.continuation.resume(throwing: error)
    }
}

/// Runs `operation` and gives up after `limit` instead of hanging the test run. On timeout the
/// operation is cancelled and abandoned.
@discardableResult
func within<T: Sendable>(
    _ limit: Duration = failureLimit,
    _ what: String,
    sourceLocation: SourceLocation = #_sourceLocation,
    _ operation: @escaping @Sendable () async -> T
) async throws -> T {
    let pending = Mutex<CheckedContinuation<T, any Error>?>(nil)
    // Whichever of the operation and the timer finishes first resumes the caller.
    let finish: @Sendable (Result<T, any Error>) -> Bool = { result in
        let continuation = pending.withLock { stored -> CheckedContinuation<T, any Error>? in
            defer { stored = nil }
            return stored
        }
        continuation?.resume(with: result)
        return continuation != nil
    }
    return try await withCheckedThrowingContinuation { continuation in
        pending.withLock { $0 = continuation }
        let task = Task { _ = finish(.success(await operation())) }
        Task {
            try? await Task.sleep(for: limit)
            if finish(.failure(WaitTimedOut(what: what, limit: limit, sourceLocation: sourceLocation))) {
                task.cancel()
            }
        }
    }
}
