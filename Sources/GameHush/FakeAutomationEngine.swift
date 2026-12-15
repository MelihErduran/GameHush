#if DEBUG
import Foundation
import GameHushCore
import os

/// In-memory stand-in for the engine. It changes nothing on the Mac. Used by the tests and by
/// debug builds started with `GAMEHUSH_DEBUG_SUPPORT_DIR` (see `AppEnvironment`).
actor FakeAutomationEngine: AutomationControlling {
    enum Scenario: String, CaseIterable, Sendable {
        case idle, active, unnamed, background, held, paused, error

        var status: EngineStatus {
            let game = GameIdentity(bundleIdentifier: "com.example.game", name: "Example Game", processIdentifier: 1)
            var status = EngineStatus(actions: FakeAutomationEngine.sampleActions)
            switch self {
            case .idle:
                break
            case .active:
                status.gameMode = .active(game)
            case .unnamed:
                status.gameMode = .active(GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 1))
            case .background:
                status.gameMode = .paused(game)
            case .held:
                status.gameMode = .active(game)
                status.isHeldUntilNextGame = true
            case .paused:
                status.isAutomationPaused = true
            case .error:
                status.actions[0].lastError = "Could not apply: macOS did not turn the Spotlight shortcut off."
            }
            return FakeAutomationEngine.markingApplied(status)
        }
    }

    static let sampleActions = [
        ActionStatus(
            descriptor: ActionDescriptor(
                id: ActionID(rawValue: "spotlight-shortcut"), title: "Disable Spotlight shortcut",
                pauseBehavior: .undoImmediately),
            isEnabled: true),
        ActionStatus(
            descriptor: ActionDescriptor(
                id: ActionID(rawValue: "hooks"), title: "Run my scripts", pauseBehavior: .undoAfterGracePeriod),
            isEnabled: true),
    ]

    private(set) var status: EngineStatus
    private(set) var events: [String] = []
    private var continuations: [AsyncStream<EngineStatus>.Continuation] = []
    private let eventLog: URL?
    private let shutdownDuration: Duration

    init(status: EngineStatus = Scenario.idle.status, eventLog: URL? = nil, shutdownDuration: Duration = .zero) {
        self.status = status
        self.eventLog = eventLog
        self.shutdownDuration = shutdownDuration
    }

    func start() async {
        record("start")
    }

    func statusUpdates() async -> AsyncStream<EngineStatus> {
        let (stream, continuation) = AsyncStream.makeStream(of: EngineStatus.self)
        continuations.append(continuation)
        continuation.yield(status)
        return stream
    }

    func setAction(_ id: ActionID, enabled: Bool) async {
        record("setAction \(id) \(enabled)")
        update {
            guard let index = $0.actions.firstIndex(where: { $0.id == id }) else { return }
            $0.actions[index].isEnabled = enabled
        }
    }

    func setAutomationPaused(_ paused: Bool) async {
        record("setAutomationPaused \(paused)")
        update { $0.isAutomationPaused = paused }
    }

    func restoreEverything() async {
        record("restoreEverything")
        update { $0.isHeldUntilNextGame = $0.gameMode != .inactive }
    }

    func shutdown() async {
        record("shutdown begin")
        try? await Task.sleep(for: shutdownDuration)
        update { $0.gameMode = .inactive }
        record("shutdown end")
    }

    private func update(_ change: (inout EngineStatus) -> Void) {
        change(&status)
        status = Self.markingApplied(status)
        for continuation in continuations {
            continuation.yield(status)
        }
    }

    /// A rough version of the engine's rule, so that `isApplied` looks plausible.
    private static func markingApplied(_ status: EngineStatus) -> EngineStatus {
        var status = status
        var wanted = !status.isAutomationPaused && !status.isHeldUntilNextGame
        if case .active = status.gameMode {} else { wanted = false }
        for index in status.actions.indices {
            status.actions[index].isApplied = wanted && status.actions[index].isEnabled
        }
        return status
    }

    private func record(_ event: String) {
        events.append(event)
        Log.app.notice("Fake engine: \(event, privacy: .public)")
        guard let eventLog else { return }
        let line = Data("\(event)\n".utf8)
        do {
            if let handle = try? FileHandle(forWritingTo: eventLog) {
                defer { try? handle.close() }
                try handle.seekToEnd()
                try handle.write(contentsOf: line)
            } else {
                try line.write(to: eventLog)
            }
        } catch {
            Log.app.error("Fake engine could not write its log: \(error.localizedDescription)")
        }
    }
}
#endif
