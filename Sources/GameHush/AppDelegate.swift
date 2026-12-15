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
        // Detached so that it does not wait for the main run loop to start.
        let startTask = Task.detached { await engine.start() }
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

    /// Quits through `applicationShouldTerminate`, and so through `shutdown()`. Use this rather than
    /// calling `terminate` directly. AppKit waits for `.terminateLater` in a nested event loop inside
    /// whatever called `terminate`. If that is a block on the main queue, as a dispatch source
    /// handler is, the main queue and with it the main actor stand still until the reply. The engine
    /// may need the main actor to shut down, so `terminate` is called from the run loop instead.
    static func quit() {
        onMainRunLoop { NSApplication.shared.terminate(nil) }
    }

    /// Every way of quitting ends up here: the menu item, Cmd+Q, logout and restart, and signals.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let shutdown else { return .terminateNow }
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        Log.app.notice("Quitting: restoring first")
        // Detached, and replying through the run loop, so that neither the wait nor its limit
        // depends on the main queue being serviced.
        Task.detached {
            switch await shutdown.run() {
            case .finished:
                Log.app.notice("Restored. Quitting.")
            case .timedOut:
                Log.app.error(
                    "Restoring took longer than \(ShutdownCoordinator.defaultLimit, privacy: .public). Quitting anyway; the session file keeps what is left."
                )
            }
            Self.onMainRunLoop { NSApplication.shared.reply(toApplicationShouldTerminate: true) }
        }
        return .terminateLater
    }

    /// Runs `body` on the main thread as a run loop block in any common mode, which includes
    /// AppKit's modal wait for the termination reply, and not as a block on the main queue.
    private nonisolated static func onMainRunLoop(_ body: @escaping @MainActor @Sendable () -> Void) {
        let mainLoop = CFRunLoopGetMain()
        CFRunLoopPerformBlock(mainLoop, CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated(body)
        }
        CFRunLoopWakeUp(mainLoop)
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
        Self.quit()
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
