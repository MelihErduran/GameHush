import Foundation
import GameHushCore

/// Runs `on.d` when a game starts and `off.d` when it ends.
public struct HooksAction: Action {
    public static let id = ActionID(rawValue: "hooks")

    public let descriptor = ActionDescriptor(
        id: Self.id,
        title: "Run my scripts",
        pauseBehavior: .undoAfterGracePeriod,
        // The scripts get the game's name and bundle ID, which must not be a guess.
        needsGame: true
    )
    private let paths: AppPaths
    private let runner: HookRunner

    public init(paths: AppPaths, runner: HookRunner = HookRunner()) {
        self.paths = paths
        self.runner = runner
    }

    /// There is no state to read. The snapshot only records that the "on" scripts are about to run,
    /// so that the "off" scripts run even after a crash.
    public func captureState() async throws -> ActionSnapshot? {
        ActionSnapshot()
    }

    /// Never throws: a failing script is the user's to fix and is logged. Cancelling the task
    /// stops the running script and skips the rest.
    public func activate(_ context: ActionContext) async throws {
        await run(.on, in: paths.onHooksDirectory, context)
    }

    public func deactivate(_ context: ActionContext, restoring snapshot: ActionSnapshot?) async throws {
        // Without a record the "on" scripts did not run, so there is nothing to answer with "off".
        guard snapshot != nil else {
            Log.hooks.info("Not running off hooks (\(context.trigger.rawValue, privacy: .public)): no record that on hooks ran")
            return
        }
        await run(.off, in: paths.offHooksDirectory, context)
    }

    private func run(_ event: HookEvent, in directory: URL, _ context: ActionContext) async {
        let results = await runner.run(event, in: directory, game: context.game)
        let failures = results.filter { !$0.outcome.isSuccess }
        if failures.isEmpty {
            Log.hooks.notice(
                "Ran \(results.count, privacy: .public) \(event.rawValue, privacy: .public) hooks (\(context.trigger.rawValue, privacy: .public))"
            )
        } else {
            Log.hooks.error(
                "\(failures.count, privacy: .public) of \(results.count, privacy: .public) \(event.rawValue, privacy: .public) hooks failed: \(failures.map(\.script).joined(separator: ", "), privacy: .public)"
            )
        }
    }
}
