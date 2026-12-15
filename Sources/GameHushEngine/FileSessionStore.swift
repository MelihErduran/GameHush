import Foundation
import GameHushCore

/// session.json on disk.
public struct FileSessionStore: SessionStoring {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    // STUB: owned by the engine branch.
    public func load() -> SessionLoadResult { .none }
    public func save(_ record: SessionRecord) throws {}
    public func clear() throws {}
}
