/// Runs the engine's shutdown once, however many ways the app is asked to quit, and stops waiting
/// after a limit so that a stuck script cannot hold up a logout. Whatever is still applied then
/// stays in the session file for the guard and the next launch.
@MainActor
final class ShutdownCoordinator {
    enum Outcome: Equatable, Sendable {
        case finished
        case timedOut
    }

    static let defaultLimit: Duration = .seconds(15)

    private let limit: Duration
    private let operation: @Sendable () async -> Void
    private var outcome: Outcome?
    private var waiters: [CheckedContinuation<Outcome, Never>] = []
    private var timer: Task<Void, Never>?

    init(limit: Duration = ShutdownCoordinator.defaultLimit, operation: @escaping @Sendable () async -> Void) {
        self.limit = limit
        self.operation = operation
    }

    /// Starts the operation on the first call. Every call returns when it finishes or the limit
    /// runs out, whichever comes first. The operation is not cancelled: the process is about to end.
    func run() async -> Outcome {
        if let outcome { return outcome }
        return await withCheckedContinuation { continuation in
            waiters.append(continuation)
            guard waiters.count == 1 else { return }
            Task {
                await operation()
                finish(.finished)
            }
            timer = Task {
                do {
                    try await Task.sleep(for: limit)
                } catch {
                    return
                }
                finish(.timedOut)
            }
        }
    }

    private func finish(_ outcome: Outcome) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        timer?.cancel()
        let waiters = self.waiters
        self.waiters = []
        for waiter in waiters {
            waiter.resume(returning: outcome)
        }
    }
}
