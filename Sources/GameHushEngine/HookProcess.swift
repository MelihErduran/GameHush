import Darwin
import Dispatch
import Foundation
import Synchronization

/// One hook script, running in its own process group with stdin from /dev/null and stdout and
/// stderr captured.
///
/// The main process is reaped only in `finish()`. Until then it stays a zombie after it exits, so
/// its pid cannot be reused and still names the process group that `stop` signals.
final class HookProcess: Sendable {
    struct LaunchError: Error {
        var reason: String
    }

    let pid: pid_t
    private let exitWatcher: ExitWatcher
    private let output: OutputCollector

    private init(pid: pid_t, outputFD: Int32, outputLimit: Int) {
        self.pid = pid
        self.exitWatcher = ExitWatcher(pid: pid)
        self.output = OutputCollector(fd: outputFD, limit: outputLimit)
    }

    static func launch(path: String, environment: [String], outputLimit: Int) throws(LaunchError) -> HookProcess {
        var pipeFDs: [Int32] = [-1, -1]
        guard pipe(&pipeFDs) == 0 else { throw LaunchError(reason: "pipe: \(String(cString: strerror(errno)))") }
        let (readEnd, writeEnd) = (pipeFDs[0], pipeFDs[1])
        // Keeps other processes this app starts at the same time from inheriting the pipe.
        for fd in pipeFDs { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_adddup2(&fileActions, writeEnd, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, writeEnd, STDERR_FILENO)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // SETPGROUP: a group of its own, so that stopping it also stops its children.
        // CLOEXEC_DEFAULT: only the three descriptors above are inherited, never the instance
        // lock or anything else the app has open.
        // SETSIGMASK and SETSIGDEF: no blocked or ignored signals carried over from the app.
        let flags = POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETSIGDEF
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)

        var pid: pid_t = 0
        let result = withCStringArray([path]) { argv in
            withCStringArray(environment) { envp in
                posix_spawn(&pid, path, &fileActions, &attributes, argv, envp)
            }
        }
        close(writeEnd)
        guard result == 0 else {
            close(readEnd)
            // posix_spawn reports exec errors directly. Unlike a shell, it does not fall back to
            // /bin/sh for a file without a #! line.
            let description = String(cString: strerror(result))
            throw LaunchError(reason: result == ENOEXEC ? "\(description): it needs a valid #! line" : description)
        }
        return HookProcess(pid: pid, outputFD: readEnd, outputLimit: outputLimit)
    }

    /// Waits for the script itself to exit. Cancelling the calling task ends the wait early.
    func waitForExit(timeout: Duration) async -> ExitWatcher.WaitResult {
        await exitWatcher.wait(timeout: timeout, interruptible: true)
    }

    /// SIGTERM to the whole group, then SIGKILL to whatever is left after `gracePeriod`.
    /// Returns once the script itself has exited. Not affected by task cancellation.
    func stop(gracePeriod: Duration) async {
        sendSignal(SIGTERM)
        let deadline = ContinuousClock.now.advanced(by: gracePeriod)
        // kill(-group, 0) fails once no member can receive signals any more. A zombie cannot,
        // so this ends early once the script and all its children are gone.
        while kill(-pid, 0) == 0, ContinuousClock.now < deadline {
            await sleepIgnoringCancellation(.milliseconds(20))
        }
        sendSignal(SIGKILL)
        _ = await exitWatcher.wait(timeout: nil, interruptible: false)
    }

    private func sendSignal(_ signal: Int32) {
        kill(-pid, signal)
        // Also directly, in case the script moved itself to another group.
        kill(pid, signal)
    }

    /// Reaps the script, which must have exited, and returns its wait status and output.
    /// Does not wait for children that still hold the output open.
    func finish() -> (waitStatus: Int32, output: OutputCollector.Captured) {
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        return (status, output.finish())
    }
}

/// Notices that a process has exited without reaping it.
final class ExitWatcher: Sendable {
    enum WaitResult: Sendable {
        case exited, timedOut, interrupted
    }

    private struct State {
        var hasExited = false
        var waiters: [Int: CheckedContinuation<WaitResult, Never>] = [:]
        var nextKey = 0
    }

    private let state = Mutex(State())

    init(pid: pid_t) {
        // A blocking waitid on a thread of its own: simple, and it cannot miss an exit that
        // happened before it started. WNOWAIT leaves the zombie for `HookProcess.finish`.
        Thread.detachNewThread { [self] in
            var info = siginfo_t()
            while waitid(P_PID, id_t(pid), &info, WEXITED | WNOWAIT) == -1, errno == EINTR {}
            markExited()
        }
    }

    func wait(timeout: Duration?, interruptible: Bool) async -> WaitResult {
        let key = state.withLock { state in
            defer { state.nextKey += 1 }
            return state.nextKey
        }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let immediate: WaitResult? = state.withLock { state in
                    if state.hasExited { return .exited }
                    // Checked after the cancellation handler may already have run and found nothing.
                    if interruptible, Task.isCancelled { return .interrupted }
                    state.waiters[key] = continuation
                    return nil
                }
                if let immediate {
                    continuation.resume(returning: immediate)
                } else if let timeout {
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout.dispatchInterval) {
                        self.resume(key, with: .timedOut)
                    }
                }
            }
        } onCancel: {
            if interruptible { resume(key, with: .interrupted) }
        }
    }

    private func resume(_ key: Int, with result: WaitResult) {
        state.withLock { $0.waiters.removeValue(forKey: key) }?.resume(returning: result)
    }

    private func markExited() {
        let waiters = state.withLock { state in
            state.hasExited = true
            defer { state.waiters = [:] }
            return state.waiters.values
        }
        for waiter in waiters { waiter.resume(returning: .exited) }
    }
}

/// Drains a pipe while the script runs, so that a chatty script never blocks on a full pipe,
/// and keeps the first `limit` bytes.
final class OutputCollector: @unchecked Sendable {
    struct Captured: Sendable {
        var data: Data
        /// Bytes read after `limit` was reached.
        var discardedByteCount: Int
    }

    // Everything below is only touched on `queue`.
    private let queue = DispatchQueue(label: "io.github.meliherduran.GameHush.hook-output")
    private let fd: Int32
    private let limit: Int
    private var source: DispatchSourceRead?
    private var captured = Captured(data: Data(), discardedByteCount: 0)

    init(fd: Int32, limit: Int) {
        self.fd = fd
        self.limit = limit
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [self] in drain() }
        source.setCancelHandler { close(fd) }
        // No handler runs before `activate`, so this assignment does not race with them.
        self.source = source
        source.activate()
    }

    /// Takes what is there now, without waiting for the end of the output, and closes the pipe.
    /// Any child still writing to it then gets SIGPIPE.
    func finish() -> Captured {
        queue.sync {
            drain()
            closePipe()
            return captured
        }
    }

    private func drain() {
        guard source != nil else { return }
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        // Bounded, so that a script writing nonstop cannot keep this loop going forever;
        // the source fires again for whatever is left.
        for _ in 0..<64 {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                let kept = min(count, limit - captured.data.count)
                captured.data.append(contentsOf: buffer[0..<kept])
                captured.discardedByteCount += count - kept
            } else if count < 0, errno == EINTR {
                continue
            } else if count < 0, errno == EAGAIN {
                return
            } else {
                // End of output, or an error that will not go away.
                closePipe()
                return
            }
        }
    }

    private func closePipe() {
        source?.cancel()
        source = nil
    }
}

private func withCStringArray<Result>(
    _ strings: [String],
    _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> Result
) -> Result {
    var pointers = strings.map { strdup($0) }
    pointers.append(nil)
    defer { for pointer in pointers { free(pointer) } }
    return pointers.withUnsafeBufferPointer { body($0.baseAddress!) }
}

private func sleepIgnoringCancellation(_ duration: Duration) async {
    await withCheckedContinuation { continuation in
        DispatchQueue.global().asyncAfter(deadline: .now() + duration.dispatchInterval) {
            continuation.resume()
        }
    }
}

extension Duration {
    var dispatchInterval: DispatchTimeInterval {
        let (seconds, attoseconds) = components
        let nanoseconds = seconds.multipliedReportingOverflow(by: 1_000_000_000)
        guard !nanoseconds.overflow else { return .never }
        return .nanoseconds(Int(nanoseconds.partialValue + attoseconds / 1_000_000_000))
    }
}
