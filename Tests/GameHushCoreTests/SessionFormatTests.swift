import Foundation
import Testing

@testable import GameHushCore

/// Pins the on-disk format. If this fails, old session files can no longer be restored:
/// bump `currentSchemaVersion` and keep reading the old version.
@Suite struct SessionFormatTests {
    private let json = """
        {"actions":{"spotlight-shortcut":{"appliedAt":"2026-12-14T18:00:00Z","snapshot":{"values":{"k":"v"}}}},\
        "game":{"bundleIdentifier":"com.example.game","name":"Example","processIdentifier":42},"schemaVersion":1}
        """
    private let record = SessionRecord(
        game: GameIdentity(bundleIdentifier: "com.example.game", name: "Example", processIdentifier: 42),
        actions: [
            ActionID(rawValue: "spotlight-shortcut"): ActionRecord(
                snapshot: ActionSnapshot(values: ["k": "v"]),
                appliedAt: Date(timeIntervalSince1970: 1_797_271_200)
            )
        ]
    )

    @Test func encodesToTheDocumentedFormat() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        #expect(String(decoding: try encoder.encode(record), as: UTF8.self) == json)
    }

    @Test func decodesTheDocumentedFormat() throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        #expect(try decoder.decode(SessionRecord.self, from: Data(json.utf8)) == record)
    }
}
