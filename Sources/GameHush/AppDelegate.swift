import AppKit
import GameHushCore
import GameHushEngine
import os

/// Owns the process: the instance lock, starting the engine, and every way of quitting.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    enum Launch {
        case running(MenuModel)
        /// The lock could not be taken because of an error. Nothing was started.
        case failed(reason: String)
    }

    let launch: Launch
    /// Held for the life of the process.
    private let instanceLock: InstanceLock?
    private let shutdown: ShutdownCoordinator?
    private var isTerminating = false
    private var signalSources: [any DispatchSourceSignal] = []

    /// SwiftUI creates the delegate together with the app, before anything is on screen. The engine
    /// is started here rather than in `applicationDidFinishLaunching`, because `start()` also
    /// recovers from an earlier crash and should not wait for anything.
    override init() {
        ProcessInfo.processInfo.disableSuddenTermination()
        ProcessInfo.processInfo.disableAutomaticTermination("GameHush restores the Mac before it quits.")

        let environment = AppEnvironment.current()
        switch Self.acquireLock(paths: environment.paths) {
        case .acquired(let lock):
            instanceLock = lock
        case .heldByAnotherCopy:
            // The other copy owns the session. Restoring anything here would undo its changes.
            Log.app.notice("Another copy of GameHush is running. Quitting without starting.")
            exit(EXIT_SUCCESS)
        case .failed(let error):
            // Without the lock there is no telling whether another copy is in the middle of a game.
            // Starting anyway could undo that copy's changes in crash recovery and race it for the
            // session file, losing the record the guard relies on. Starting nothing is safe: a
            // leftover session stays on disk for the guard and for the next launch that gets the
            // lock. The menu says why, rather than the app vanishing.
            let nsError = error as NSError
            Log.app.error(
                "Could not take the instance lock: \(nsError.domain, privacy: .public) \(nsError.code, privacy: .public) \(nsError.localizedDescription)"
            )
            instanceLock = nil
            shutdown = nil
            launch = .failed(reason: nsError.localizedDescription)
            super.init()
            installSignalHandlers()
            return
        }

        let engine = environment.makeEngine(environment.paths)
        let startTask = Task { await engine.start() }
        // Waiting for start() first means shutdown() never overlaps crash recovery, and a quit
        // during recovery cannot leave the engine listening after shutdown() has returned.
        shutdown = ShutdownCoordinator {
            await startTask.value
            await engine.shutdown()
        }
        launch = .running(MenuModel(engine: engine, paths: environment.paths))
        Log.app.notice("GameHush started")
        super.init()
        installSignalHandlers()
    }

    // MARK: Quitting

    /// Every way of quitting ends up here: the menu item, Cmd+Q, logout and restart, and signals.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown else { return .terminateNow }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        Log.app.notice("Quitting: restoring first")
        Task {
            switch await shutdown.run() {
            case .finished:
                Log.app.notice("Restored. Quitting.")
            case .timedOut:
                Log.app.error(
                    "Restoring took longer than \(ShutdownCoordinator.defaultLimit, privacy: .public). Quitting anyway; the session file keeps what is left."
                )
            }
            NSApplication.shared.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func installSignalHandlers() {
        for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
            // Ignored by the process so that only the dispatch source sees it.
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.handleSignal(signalNumber) }
            }
            source.resume()
            signalSources.append(source)
        }
    }

    private func handleSignal(_ signalNumber: Int32) {
        Log.app.notice("Received signal \(signalNumber, privacy: .public)")
        guard !isTerminating else { return }
        NSApplication.shared.terminate(nil)
    }

    // MARK: Instance lock

    private enum LockResult {
        case acquired(InstanceLock)
        case heldByAnotherCopy
        case failed(any Error)
    }

    private static func acquireLock(paths: AppPaths) -> LockResult {
        do {
            // Only the support folder; the hook folders are created when the user opens them.
            try FileManager.default.createDirectory(at: paths.root, withIntermediateDirectories: true)
            guard let lock = try InstanceLock.acquire(at: paths.lockFile) else { return .heldByAnotherCopy }
            return .acquired(lock)
        } catch {
            return .failed(error)
        }
    }
}
