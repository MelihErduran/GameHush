import Darwin
import Foundation
import GameHushCore

/// session.json on disk.
public struct FileSessionStore: SessionStoring {
    /// A real session file is a few hundred bytes. Anything far larger is not ours to parse.
    static let maximumFileSize = 1 << 20

    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public func load() -> SessionLoadResult {
        let data: Data
        do {
            guard let contents = try readFile() else { return .none }
            data = contents
        } catch {
            return .unreadable(reason: error.localizedDescription)
        }
        guard !data.isEmpty else { return .unreadable(reason: "The session file is empty.") }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        // Read the version on its own first: a newer format may not decode as this one at all.
        guard let version = try? decoder.decode(VersionProbe.self, from: data).schemaVersion else {
            return .unreadable(reason: "The session file has no valid schemaVersion.")
        }
        guard (1...SessionRecord.currentSchemaVersion).contains(version) else {
            return .unreadable(reason: "The session file has unsupported schema version \(version).")
        }
        do {
            return .record(try decoder.decode(SessionRecord.self, from: data))
        } catch {
            return .unreadable(reason: "The session file is damaged: \(error)")
        }
    }

    public func save(_ record: SessionRecord) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(record)

        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        // Write a sibling and rename it over the old file, so that a crash leaves either the old
        // or the new contents, never a mix.
        let temporaryPath = directory.appending(
            path: ".\(fileURL.lastPathComponent).\(UUID().uuidString).tmp",
            directoryHint: .notDirectory
        ).path(percentEncoded: false)
        let fd = open(temporaryPath, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(errno, "create a temporary session file") }
        var renamed = false
        defer {
            if !renamed { unlink(temporaryPath) }
        }
        do {
            try Self.writeAll(data, to: fd)
            try Self.flushToDisk(fd)
        } catch {
            close(fd)
            throw error
        }
        guard close(fd) == 0 || errno == EINTR else { throw POSIXError(errno, "close the session file") }
        guard rename(temporaryPath, fileURL.path(percentEncoded: false)) == 0 else {
            throw POSIXError(errno, "replace the session file")
        }
        renamed = true
        try Self.syncDirectory(directory)
    }

    public func clear() throws {
        guard unlink(fileURL.path(percentEncoded: false)) == 0 else {
            let code = errno
            if code == ENOENT || code == ENOTDIR { return }
            throw POSIXError(code, "remove the session file")
        }
        try Self.syncDirectory(fileURL.deletingLastPathComponent())
    }

    // MARK: - Helpers

    private struct VersionProbe: Decodable {
        var schemaVersion: Int
    }

    /// Nil if there is no file.
    private func readFile() throws -> Data? {
        let fd = open(fileURL.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ENOENT { return nil }
            throw POSIXError(code, "open the session file")
        }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let data = try handle.read(upToCount: Self.maximumFileSize + 1) ?? Data()
        guard data.count <= Self.maximumFileSize else { throw POSIXError(EFBIG, "read the session file") }
        return data
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw POSIXError(errno, "write the session file")
                }
                offset += written
            }
        }
    }

    /// Plain fsync on macOS can leave the data in the drive's cache; F_FULLFSYNC does not.
    /// Not every file system supports it, hence the fallback.
    private static func flushToDisk(_ fd: Int32) throws {
        if fcntl(fd, F_FULLFSYNC) == 0 { return }
        guard fsync(fd) == 0 else { throw POSIXError(errno, "flush the session file to disk") }
    }

    /// Makes the rename or removal itself durable.
    private static func syncDirectory(_ directory: URL) throws {
        let fd = open(directory.path(percentEncoded: false), O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(errno, "open the session folder") }
        defer { close(fd) }
        guard fsync(fd) == 0 else { throw POSIXError(errno, "flush the session folder to disk") }
    }
}

extension POSIXError {
    /// Carries a readable description, since these end up in the log and in `lastError`.
    init(_ code: Int32, _ failedTo: String) {
        self.init(
            POSIXErrorCode(rawValue: code) ?? .EIO,
            userInfo: [NSLocalizedDescriptionKey: "Could not \(failedTo): \(String(cString: strerror(code)))."]
        )
    }
}
