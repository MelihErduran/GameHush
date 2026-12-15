import Foundation

/// A fresh folder under `TMPDIR`, removed when the value goes away.
final class TemporaryDirectory: Sendable {
    let url: URL

    init() throws {
        // FileManager.temporaryDirectory ignores TMPDIR on macOS.
        let base = ProcessInfo.processInfo.environment["TMPDIR"].map { URL(filePath: $0, directoryHint: .isDirectory) }
            ?? FileManager.default.temporaryDirectory
        url = base.appending(path: "GameHushContractTests-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: url)
    }

    func file(_ name: String) -> URL {
        url.appending(path: name, directoryHint: .notDirectory)
    }

    func folder(_ name: String) throws -> URL {
        let folder = url.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Writes a script with the given permissions (executable by default).
    @discardableResult
    func script(_ name: String, in folder: URL, _ body: String, permissions: Int = 0o755) throws -> URL {
        let url = folder.appending(path: name, directoryHint: .notDirectory)
        try Data(body.utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
        return url
    }
}

/// Quotes a path for /bin/sh.
func shellQuoted(_ url: URL) -> String {
    "'" + url.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// The non-empty lines of a text file, or none if it does not exist.
func lines(of url: URL) -> [String] {
    guard let data = FileManager.default.contents(atPath: url.path) else { return [] }
    return String(decoding: data, as: UTF8.self).split(separator: "\n").map(String.init)
}
