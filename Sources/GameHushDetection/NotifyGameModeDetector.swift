import AppKit
import GameHushCore
import notify

/// Reads Game Mode from gamepolicyd's Darwin notification. The decisions are in `GameModeResolver`.
public final class NotifyGameModeDetector: GameModeDetector {
    let hub = ObservationHub()

    public init() {}

    public func states() -> AsyncStream<GameModeState> {
        let (stream, continuation) = AsyncStream.makeStream(of: GameModeState.self)
        let observation = LiveObservation(continuation: continuation)
        let hub = hub
        continuation.onTermination = { _ in
            Task { @MainActor in hub.remove(observation) }
        }
        Task { @MainActor in hub.add(observation) }
        return stream
    }

    public func refresh() async {
        await hub.refreshAll()
    }
}

/// The observations currently running, so that `refresh()` can reach them.
@MainActor
final class ObservationHub {
    private var observations: [ObjectIdentifier: LiveObservation] = [:]

    nonisolated init() {}

    var count: Int { observations.count }

    func add(_ observation: LiveObservation) {
        // The consumer may already have gone before this task ran.
        guard !observation.isStopped else { return }
        observations[ObjectIdentifier(observation)] = observation
        observation.start()
    }

    func remove(_ observation: LiveObservation) {
        observations[ObjectIdentifier(observation)] = nil
        observation.stop()
    }

    func refreshAll() {
        for observation in observations.values {
            observation.recheck(posted: false)
        }
    }
}

/// One consumer's registration with notifyd and NSWorkspace. Everything runs on the main queue,
/// where NSWorkspace delivers its notifications.
@MainActor
final class LiveObservation {
    static let notificationName = "com.apple.system.game_mode_status_changed"
    /// Only a fallback: notifications and app terminations cover the usual cases.
    static let pollInterval = Duration.seconds(10)

    private let continuation: AsyncStream<GameModeState>.Continuation
    private var resolver = GameModeResolver(
        ownProcessIdentifier: getpid(),
        ownBundleIdentifier: AppInfo.bundleIdentifier
    )
    private var token: Int32?
    private var workspaceObservers: [any NSObjectProtocol] = []
    private var pollTask: Task<Void, Never>?
    private(set) var isStopped = false

    nonisolated init(continuation: AsyncStream<GameModeState>.Continuation) {
        self.continuation = continuation
    }

    func start() {
        var newToken: Int32 = 0
        let status = notify_register_dispatch(Self.notificationName, &newToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheck(posted: true) }
        }
        if status == NOTIFY_STATUS_OK {
            token = newToken
        } else {
            // Every read now fails, which counts as inactive.
            Log.detector.error("notify_register_dispatch failed with status \(status, privacy: .public)")
        }

        let center = NSWorkspace.shared.notificationCenter
        let names = [
            NSWorkspace.didWakeNotification,
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.didTerminateApplicationNotification,
        ]
        workspaceObservers = names.map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recheck(posted: false) }
            }
        }
        Log.detector.debug("Started observing Game Mode")
        recheck(posted: false)
    }

    func stop() {
        isStopped = true
        if let token {
            notify_cancel(token)
            self.token = nil
        }
        for observer in workspaceObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        workspaceObservers = []
        pollTask?.cancel()
        pollTask = nil
        Log.detector.debug("Stopped observing Game Mode")
    }

    func recheck(posted: Bool) {
        // A callback queued before `stop()` may still arrive.
        guard !isStopped else { return }
        let raw = readState()
        if posted {
            Log.detector.debug("gamepolicyd posted \(raw.map(String.init) ?? "a state that could not be read", privacy: .public)")
        }
        let policy = PolicyState(notifyState: raw)
        let state = resolver.update(
            policy,
            posted: posted,
            frontmost: Self.frontmostApp,
            isRunning: Self.isRunning
        )
        if let state {
            Log.detector.info("Game Mode is now \(state.logDescription, privacy: .public)")
            continuation.yield(state)
        }
        updatePolling()
    }

    private func readState() -> UInt64? {
        guard let token else { return nil }
        var state: UInt64 = 0
        let status = notify_get_state(token, &state)
        guard status == NOTIFY_STATUS_OK else {
            Log.detector.error("notify_get_state failed with status \(status, privacy: .public)")
            return nil
        }
        return state
    }

    /// Polls only while a game may be running, so that nothing runs while idle.
    private func updatePolling() {
        if !resolver.needsPolling {
            pollTask?.cancel()
            pollTask = nil
        } else if pollTask == nil {
            pollTask = Task { [weak self] in
                while true {
                    do {
                        try await Task.sleep(for: Self.pollInterval)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    recheck(posted: false)
                }
            }
        }
    }

    private static func frontmostApp() -> GameIdentity? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        // A game that is not an app bundle, such as a bare `java`, has no bundle identifier and
        // may have no localized name.
        let name = app.localizedName ?? app.executableURL?.lastPathComponent ?? "pid \(pid)"
        return GameIdentity(bundleIdentifier: app.bundleIdentifier, name: name, processIdentifier: pid)
    }

    /// False for a zombie too: `kill(pid, 0)` would still succeed for one that is not reaped yet.
    /// A failed lookup also counts as gone, since an unknown state must lead to `.inactive`.
    private static func isRunning(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return false }
        return Int32(info.kp_proc.p_stat) != SZOMB
    }
}

extension GameModeState {
    /// For logs. Game names and bundle identifiers are public: bug reports need them.
    var logDescription: String {
        switch self {
        case .inactive: "inactive"
        case .active(let game): "active (\(game?.logDescription ?? "unknown game"))"
        case .paused(let game): "paused (\(game?.logDescription ?? "unknown game"))"
        }
    }
}

extension GameIdentity {
    var logDescription: String {
        "\(name), \(bundleIdentifier ?? "no bundle ID"), pid \(processIdentifier)"
    }
}
