import Foundation
import GameHushCore
import GameHushEngine
import Testing

/// `FileSessionStore` against real files in a temporary folder.
@Suite struct FileSessionStoreTests {
    private let directory: TemporaryDirectory
    private let fileURL: URL
    private let store: FileSessionStore

    private let record = SessionRecord(
        game: GameIdentity(bundleIdentifier: nil, name: "java", processIdentifier: 4242),
        actions: [
            ActionID(rawValue: "spotlight-shortcut"): ActionRecord(
                snapshot: ActionSnapshot(values: ["enabled": "1", "key": "49"]),
                appliedAt: Date(timeIntervalSince1970: 1_797_271_200)
            ),
            ActionID(rawValue: "hooks"): ActionRecord(snapshot: ActionSnapshot(), appliedAt: Date(timeIntervalSince1970: 1_797_271_201)),
        ]
    )

    init() throws {
        directory = try TemporaryDirectory()
        fileURL = directory.file("session.json")
        store = FileSessionStore(fileURL: fileURL)
    }

    private func write(_ text: String) throws {
        try Data(text.utf8).write(to: fileURL)
    }

    private func expectUnreadable(sourceLocation: SourceLocation = #_sourceLocation) {
        guard case .unreadable = store.load() else {
            Issue.record("Expected .unreadable, got \(store.load())", sourceLocation: sourceLocation)
            return
        }
    }

    @Test func savedRecordLoadsBack() throws {
        try store.save(record)
        #expect(store.load() == .record(record))
    }

    @Test func savesTheDocumentedFormat() throws {
        try store.save(record)

        let data = try Data(contentsOf: fileURL)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(SessionRecord.self, from: data) == record)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(json["schemaVersion"] as? Int == 1)
        let actions = try #require(json["actions"] as? [String: Any])
        let shortcut = try #require(actions["spotlight-shortcut"] as? [String: Any])
        #expect(shortcut["appliedAt"] as? String == "2026-12-14T18:00:00Z")
    }

    @Test func loadsTheExampleFromTheArchitectureDocument() throws {
        try write("""
            {
              "schemaVersion": 1,
              "game": { "bundleIdentifier": "com.example.game", "name": "Example", "processIdentifier": 42 },
              "actions": {
                "spotlight-shortcut": { "appliedAt": "2026-12-14T18:00:00Z", "snapshot": { "values": {} } }
              }
            }
            """)
        let expected = SessionRecord(
            game: GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 42),
            actions: [
                ActionID(rawValue: "spotlight-shortcut"): ActionRecord(
                    snapshot: ActionSnapshot(),
                    appliedAt: Date(timeIntervalSince1970: 1_797_271_200)
                )
            ]
        )
        #expect(store.load() == .record(expected))
    }

    @Test func loadsARecordWithoutAGame() throws {
        try write(#"{"schemaVersion":1,"actions":{}}"#)
        #expect(store.load() == .record(SessionRecord(game: nil)))
    }

    @Test func aMissingFileIsNone() {
        #expect(store.load() == .none)
    }

    @Test func anEmptyFileIsUnreadable() throws {
        try write("")
        expectUnreadable()
    }

    @Test(arguments: [
        #"{"schemaVersion":1,"actions":{"spotlight-shortcut":{"appliedAt":"2026-12-14T18:0"#,
        "not json at all",
        "[]",
        #"{"schemaVersion":1}"#,
        #"{"schemaVersion":1,"actions":{"spotlight-shortcut":{"appliedAt":"yesterday","snapshot":{"values":{}}}}}"#,
    ])
    func aDamagedFileIsUnreadable(contents: String) throws {
        try write(contents)
        expectUnreadable()
    }

    @Test func aFileFromANewerVersionIsUnreadable() throws {
        try write("""
            {"schemaVersion":2,"actions":{"spotlight-shortcut":{"appliedAt":"2026-12-14T18:00:00Z","snapshot":{"values":{}}}}}
            """)
        expectUnreadable()
    }

    @Test func saveReplacesWhateverWasThere() throws {
        try write("damaged")
        try store.save(record)
        #expect(store.load() == .record(record))

        let smaller = SessionRecord(game: record.game, actions: record.actions.filter { $0.key.rawValue == "hooks" })
        try store.save(smaller)
        #expect(store.load() == .record(smaller))
    }

    @Test func clearRemovesTheFileAndCanRunTwice() throws {
        try store.save(record)
        try store.clear()
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(store.load() == .none)
        try store.clear()
        #expect(store.load() == .none)
    }

    @Test func clearWithoutAFileSucceeds() throws {
        try store.clear()
    }

    @Test func aMissingParentFolderIsHandled() throws {
        let nested = directory.url.appending(path: "not-yet/created/session.json", directoryHint: .notDirectory)
        let store = FileSessionStore(fileURL: nested)

        #expect(store.load() == .none)
        try store.clear()

        // The contract does not say whether save creates the folder. Either way, load must
        // agree with what save reported.
        do {
            try store.save(record)
            #expect(store.load() == .record(record))
        } catch {
            #expect(store.load() == .none)
        }
    }
}
