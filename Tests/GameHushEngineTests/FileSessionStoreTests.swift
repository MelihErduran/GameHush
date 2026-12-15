import Foundation
import GameHushCore
import Testing

@testable import GameHushEngine

@Suite struct FileSessionStoreTests {
    private let record = SessionRecord(
        game: GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 42),
        actions: [
            ActionID(rawValue: "spotlight-shortcut"): ActionRecord(
                snapshot: ActionSnapshot(values: ["enabled": "1"]),
                // Whole seconds: the format stores ISO 8601 without fractions.
                appliedAt: Date(timeIntervalSince1970: 1_797_271_200)
            )
        ]
    )

    private func withStore(_ body: (FileSessionStore, URL) throws -> Void) throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "GameHush/session.json")
        try body(FileSessionStore(fileURL: file), file)
    }

    @Test func roundTrips() throws {
        try withStore { store, _ in
            try store.save(record)
            #expect(store.load() == .record(record))
        }
    }

    @Test func gameAndBundleIdentifierMayBeMissing() throws {
        try withStore { store, file in
            try Data(#"{"schemaVersion":1,"actions":{}}"#.utf8).write(to: file.creatingParent())
            #expect(store.load() == .record(SessionRecord(game: nil)))
            try Data(#"{"schemaVersion":1,"game":{"name":"java","processIdentifier":7},"actions":{}}"#.utf8).write(to: file)
            #expect(store.load() == .record(SessionRecord(game: GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 7))))
        }
    }

    @Test func noFileAndNoFolderMeanNone() throws {
        try withStore { store, _ in
            #expect(store.load() == .none)
        }
    }

    @Test func saveCreatesTheFolderAndLeavesNoTemporaryFiles() throws {
        try withStore { store, file in
            try store.save(record)
            try store.save(SessionRecord(game: nil))
            let contents = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path)
            #expect(contents == ["session.json"])
            #expect(store.load() == .record(SessionRecord(game: nil)))
        }
    }

    @Test func writesTheDocumentedFormat() throws {
        try withStore { store, file in
            try store.save(record)
            let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            #expect(json["schemaVersion"] as? Int == 1)
            let actions = try #require(json["actions"] as? [String: [String: Any]])
            #expect(actions["spotlight-shortcut"]?["appliedAt"] as? String == "2026-12-14T18:00:00Z")
        }
    }

    @Test func clearRemovesTheFileAndSucceedsWithoutOne() throws {
        try withStore { store, file in
            try store.clear()
            try store.save(record)
            try store.clear()
            #expect(!FileManager.default.fileExists(atPath: file.path))
            #expect(store.load() == .none)
            try store.clear()
        }
    }

    @Test(arguments: [
        ("empty", ""),
        ("not JSON", "\u{0}\u{1}garbage"),
        ("truncated", #"{"schemaVersion":1,"actions":{"x":{"appliedAt":"#),
        ("no version", #"{"actions":{}}"#),
        ("newer version", #"{"schemaVersion":2,"somethingElse":true}"#),
        ("version zero", #"{"schemaVersion":0,"actions":{}}"#),
        ("wrong shape", #"{"schemaVersion":1,"actions":[1,2,3]}"#),
        ("bad date", #"{"schemaVersion":1,"actions":{"x":{"appliedAt":"yesterday","snapshot":{"values":{}}}}}"#),
        ("JSON array", "[]"),
    ])
    func damagedFilesAreUnreadable(name: String, contents: String) throws {
        try withStore { store, file in
            try Data(contents.utf8).write(to: file.creatingParent())
            guard case .unreadable = store.load() else {
                Issue.record("\(name) was not reported as unreadable")
                return
            }
        }
    }

    @Test func aHugeFileIsUnreadable() throws {
        try withStore { store, file in
            try Data(count: FileSessionStore.maximumFileSize + 1).write(to: file.creatingParent())
            guard case .unreadable = store.load() else {
                Issue.record("not reported as unreadable")
                return
            }
        }
    }

    @Test func aFolderInPlaceOfTheFileIsUnreadable() throws {
        try withStore { store, file in
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
            guard case .unreadable = store.load() else {
                Issue.record("not reported as unreadable")
                return
            }
            #expect(throws: (any Error).self) { try store.save(record) }
        }
    }
}

private extension URL {
    /// Creates the parent folder and returns self.
    func creatingParent() throws -> URL {
        try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
        return self
    }
}
