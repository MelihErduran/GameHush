import Foundation

/// Held for the life of the process so that a second copy cannot undo the first one's changes.
public final class InstanceLock: Sendable {
    private init() {}

    /// Returns nil if another running process holds the lock. The kernel releases it on any exit.
    // STUB: owned by the engine branch.
    public static func acquire(at fileURL: URL) throws -> InstanceLock? { InstanceLock() }
}
