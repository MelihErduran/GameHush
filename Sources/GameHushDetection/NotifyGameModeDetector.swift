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
            observation.recheck(.other)
        }
    }
}

/// What an observation asks macOS. Tests give their own answers.
struct SystemProbe: Sendable {
    /// Takes the token from notifyd and returns nil if the state cannot be read.
    var notifyState: @MainActor @Sendable (Int32?) -> UInt64?
    var frontmost: @MainActor @Sendable () -> GameIdentity?
    var coversScreen: @MainActor @Sendable (Int32) -> Bool
    var isRunning: @MainActor @Sendable (Int32) -> Bool
    var sleep: @Sendable (Duration) async throws -> Void

    static let live = SystemProbe(
        notifyState: LiveObservation.notifyState,
        frontmost: LiveObservation.frontmostApp,
        coversScreen: LiveObservation.coversScreen,
        isRunning: LiveObservation.isRunning,
        sleep: { try await Task.sleep(for: $0) }
    )
}

/// One consumer's registration with notifyd and NSWorkspace. Everything runs on the main queue,
/// where NSWorkspace delivers its notifications.
@MainActor
final class LiveObservation {
    static let notificationName = "com.apple.system.game_mode_status_changed"
    /// Only a fallback: notifications and app terminations cover the usual cases.
    static let pollInterval = Duration.seconds(10)
    /// Well past the 50 ms or so by which gamepolicyd and NSWorkspace can disagree.
    static let secondLookDelay = Duration.seconds(1)

    private let continuation: AsyncStream<GameModeState>.Continuation
    private let probe: SystemProbe
    private var resolver = GameModeResolver(
        ownProcessIdentifier: getpid(),
        ownBundleIdentifier: AppInfo.bundleIdentifier
    )
    private var token: Int32?
    private var workspaceObservers: [any NSObjectProtocol] = []
    private var pollTask: Task<Void, Never>?
    private var secondLookTask: Task<Void, Never>?
    private(set) var isStopped = false

    nonisolated init(continuation: AsyncStream<GameModeState>.Continuation, probe: SystemProbe = .live) {
        self.continuation = continuation
        self.probe = probe
    }

    func start() {
        var newToken: Int32 = 0
        let status = notify_register_dispatch(Self.notificationName, &newToken, .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.recheck(.posted) }
        }
        if status == NOTIFY_STATUS_OK {
            token = newToken
        } else {
            // Every read now fails, which counts as inactive.
            Log.detector.error("notify_register_dispatch failed with status \(status, privacy: .public)")
        }

        let center = NSWorkspace.shared.notificationCenter
        // A Space change ends a full-screen transition, after which an unconfirmed "on" may be
        // confirmed by the window check.
        let triggers: [(Notification.Name, ReadTrigger)] = [
            (NSWorkspace.didWakeNotification, .other),
            (NSWorkspace.didActivateApplicationNotification, .appSwitch),
            (NSWorkspace.didTerminateApplicationNotification, .other),
            (NSWorkspace.activeSpaceDidChangeNotification, .other),
        ]
        workspaceObservers = triggers.map { name, trigger in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.recheck(trigger) }
            }
        }
        Log.detector.debug("Started observing Game Mode")
        recheck(.other)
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
        secondLookTask?.cancel()
        secondLookTask = nil
        Log.detector.debug("Stopped observing Game Mode")
    }

    func recheck(_ trigger: ReadTrigger) {
        // A callback queued before `stop()` may still arrive.
        guard !isStopped else { return }
        let raw = probe.notifyState(token)
        if trigger == .posted {
            Log.detector.debug("gamepolicyd posted \(raw.map(String.init) ?? "a state that could not be read", privacy: .public)")
        }
        let policy = PolicyState(notifyState: raw)
        let state = resolver.update(
            policy,
            trigger: trigger,
            frontmost: probe.frontmost,
            coversScreen: probe.coversScreen,
            isRunning: probe.isRunning
        )
        if let state {
            Log.detector.notice(
                "Game Mode is now \(state.logDescription, privacy: .public), gamepolicyd reports \(String(describing: policy), privacy: .public)"
            )
            continuation.yield(state)
        }
        updatePolling()
        updateSecondLook(after: trigger)
    }

    static func notifyState(_ token: Int32?) -> UInt64? {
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
            pollTask = Task { [weak self, sleep = probe.sleep] in
                while true {
                    do {
                        try await sleep(Self.pollInterval)
                    } catch {
                        return
                    }
                    guard let self else { return }
                    recheck(.other)
                }
            }
        }
    }

    private func updateSecondLook(after trigger: ReadTrigger) {
        if !resolver.awaitsSecondLook {
            secondLookTask?.cancel()
            secondLookTask = nil
        } else if secondLookTask == nil || trigger.restartsSecondLook {
            secondLookTask?.cancel()
            secondLookTask = Task { [weak self, sleep = probe.sleep] in
                try? await sleep(Self.secondLookDelay)
                // It may have been called off just after the wait ended.
                guard !Task.isCancelled else { return }
                self?.recheck(.secondLook)
            }
        }
    }

    static func frontmostApp() -> GameIdentity? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        let pid = app.processIdentifier
        // A game that is not an app bundle, such as a bare `java`, has no bundle identifier and
        // may have no localized name.
        let name = app.localizedName ?? app.executableURL?.lastPathComponent ?? "pid \(pid)"
        return GameIdentity(bundleIdentifier: app.bundleIdentifier, name: name, processIdentifier: pid)
    }

    /// Whether one of the process's on-screen windows contains a whole display, menu bar area
    /// included. Reads only owner, alpha and bounds, which need no permission; window names would.
    ///
    /// Anything less is ambiguous. On a built-in display with a notch, native full screen puts the
    /// window below the menu bar, at exactly the frame of a maximized window (measured: 1800x1130 at
    /// y=39 for both on a 1800x1169 screen), and a borderless window below the notch differs by a
    /// point. Those count as not covering, so their "on" waits for gamepolicyd to post it.
    static func coversScreen(_ pid: Int32) -> Bool {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else { return false }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        guard CGGetActiveDisplayList(displayCount, &displays, &displayCount) == .success else { return false }
        let screens = displays.prefix(Int(displayCount)).map(CGDisplayBounds)

        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        return windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? Int32 == pid,
                (window[kCGWindowAlpha as String] as? Double ?? 0) > 0,
                let dictionary = window[kCGWindowBounds as String] as? NSDictionary,
                let bounds = CGRect(dictionaryRepresentation: dictionary as CFDictionary)
            else { return false }
            return screens.contains { bounds.contains($0) }
        }
    }

    /// False for a zombie too: `kill(pid, 0)` would still succeed for one that is not reaped yet.
    /// A failed lookup also counts as gone, since an unknown state must lead to `.inactive`.
    static func isRunning(_ pid: Int32) -> Bool {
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
