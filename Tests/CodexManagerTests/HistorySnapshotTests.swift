import Foundation
import SQLite3
import XCTest
@testable import CodexManager

final class HistorySnapshotTests: XCTestCase {
    func testMigratesRelatedMetadataAndKeepsOffsetsReadable() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("primary", isDirectory: true)
        let sessions = home.appendingPathComponent("sessions", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let final = root.appendingPathComponent("final", isDirectory: true)
        try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home.appendingPathComponent("archived_sessions"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)

        let mainID = "thread-main"
        let childID = "thread-child"
        let providerID = "codex-manager-test-provider"
        let mainURL = sessions.appendingPathComponent("rollout-main.jsonl")
        let childURL = sessions.appendingPathComponent("rollout-child.jsonl")
        let mainRecords: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": mainID, "model_provider": "old"]],
            ["type": "session_meta", "payload": ["id": childID, "model_provider": "old"]],
            ["type": "event_msg", "payload": ["type": "thread_settings_applied", "thread_settings": ["model_provider_id": "old"]]],
            ["type": "inter_agent_communication_metadata", "value": "valid record without payload"]
        ]
        let childRecords: [[String: Any]] = [
            ["type": "session_meta", "payload": ["id": childID, "model_provider": "old"]],
            ["type": "response_item", "payload": ["type": "message", "role": "assistant"]]
        ]
        let originalMain = try Self.jsonLines(mainRecords)
        try originalMain.write(to: mainURL)
        try Self.jsonLines(childRecords).write(to: childURL)

        let stateURL = home.appendingPathComponent("state_1.sqlite")
        let state = try Self.open(stateURL)
        defer { sqlite3_close(state) }
        try Self.exec("CREATE TABLE threads(id TEXT PRIMARY KEY, rollout_path TEXT, history_mode TEXT, model_provider TEXT, cwd TEXT, project_id TEXT); CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT); CREATE TABLE rollout_migration_skipped_rollouts(rollout_path TEXT PRIMARY KEY);", on: state)
        try Self.exec("INSERT INTO projects VALUES('p1','fixture');", on: state)
        try Self.exec("INSERT INTO threads VALUES('\(mainID)','\(mainURL.path)','paginated','old','/tmp/work','p1');", on: state)
        try Self.exec("INSERT INTO threads VALUES('\(childID)','\(childURL.path)','paginated','old','/tmp/work','p1');", on: state)

        let historyURL = home.appendingPathComponent("thread_history_1.sqlite")
        let history = try Self.open(historyURL)
        defer { sqlite3_close(history) }
        try Self.exec("CREATE TABLE thread_turns(thread_id TEXT, turn_id TEXT, rollout_byte_offset INTEGER, rollout_end_byte_offset INTEGER); CREATE TABLE thread_history_projection_state(thread_id TEXT PRIMARY KEY, next_rollout_byte_offset INTEGER);", on: history)
        let originalLines = Self.lines(originalMain)
        let firstEnd = originalLines[0].count
        let secondEnd = firstEnd + originalLines[1].count
        try Self.exec("INSERT INTO thread_turns VALUES('\(mainID)','turn-main',3,\(firstEnd + 4));", on: history)
        try Self.exec("INSERT INTO thread_turns VALUES('\(childID)','turn-child',0,\(try Self.jsonLines(childRecords).count));", on: history)
        try Self.exec("INSERT INTO thread_history_projection_state VALUES('\(mainID)',\(secondEnd + 3));", on: history)

        let result = try HistorySnapshot.copy(from: home, sqliteHome: home, to: staging, finalHome: final, providerID: providerID)
        XCTAssertEqual(result.projects, 1)
        XCTAssertEqual(result.conversations, 2)
        let copiedMain = try Data(contentsOf: staging.appendingPathComponent("sessions/rollout-main.jsonl"))
        let copiedChild = try Data(contentsOf: staging.appendingPathComponent("sessions/rollout-child.jsonl"))
        let mainLines = Self.lines(copiedMain)
        XCTAssertEqual(mainLines[3], originalLines[3], "Unknown valid records without payload should be copied unchanged")
        for data in [copiedMain, copiedChild] {
            for line in Self.lines(data) {
                let record = try XCTUnwrap(JSONSerialization.jsonObject(with: line) as? [String: Any])
                if record["type"] as? String == "session_meta" {
                    let payload = try XCTUnwrap(record["payload"] as? [String: Any])
                    XCTAssertEqual(payload["model_provider"] as? String, providerID)
                }
            }
        }
        let copiedRelatedMetadata = try XCTUnwrap(JSONSerialization.jsonObject(with: mainLines[1]) as? [String: Any])
        XCTAssertEqual((copiedRelatedMetadata["payload"] as? [String: Any])?["id"] as? String, childID)

        let historyCopy = try Self.open(staging.appendingPathComponent("sqlite/thread_history_1.sqlite"), flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(historyCopy) }
        let turn = try Self.rows("SELECT rollout_byte_offset, rollout_end_byte_offset FROM thread_turns WHERE thread_id='\(mainID)'", on: historyCopy)
        let turnRow = try XCTUnwrap(turn.first)
        let turnStart = try XCTUnwrap(Int(try XCTUnwrap(turnRow[0])))
        let turnEnd = try XCTUnwrap(Int(try XCTUnwrap(turnRow[1])))
        XCTAssertEqual(turnStart, 0)
        XCTAssertEqual(turnEnd, mainLines[0].count + mainLines[1].count)
        let projection = try Self.rows("SELECT next_rollout_byte_offset FROM thread_history_projection_state WHERE thread_id='\(mainID)'", on: historyCopy)
        let projectionRow = try XCTUnwrap(projection.first)
        let projectionOffset = try XCTUnwrap(Int(try XCTUnwrap(projectionRow[0])))
        let expectedProjectionOffset = mainLines[0].count + mainLines[1].count + mainLines[2].count
        XCTAssertEqual(projectionOffset, expectedProjectionOffset)

        let stateCopy = try Self.open(staging.appendingPathComponent("sqlite/state_1.sqlite"), flags: SQLITE_OPEN_READONLY)
        defer { sqlite3_close(stateCopy) }
        let providers = try Self.rows("SELECT model_provider FROM threads", on: stateCopy)
        XCTAssertEqual(providers.count, 2)
        XCTAssertTrue(providers.allSatisfy { $0.first == providerID })
        let sourceProviders = try Self.rows("SELECT model_provider FROM threads", on: state)
        XCTAssertTrue(sourceProviders.allSatisfy { $0.first == "old" }, "The source account database must remain unchanged")
    }

    private static func jsonLines(_ records: [[String: Any]]) throws -> Data {
        var data = Data()
        for record in records {
            data.append(try JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]))
            data.append(10)
        }
        return data
    }

    private static func lines(_ data: Data) -> [Data] {
        var result: [Data] = []
        var start = data.startIndex
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 10)
            let end = newline.map { data.index(after: $0) } ?? data.endIndex
            result.append(data[start..<end])
            start = end
        }
        return result
    }

    private static func open(_ url: URL, flags: Int32 = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) throws -> OpaquePointer {
        var db: OpaquePointer?
        let code = sqlite3_open_v2(url.path, &db, flags, nil)
        guard code == SQLITE_OK, let db else { throw NSError(domain: "HistorySnapshotTests", code: Int(code)) }
        return db
    }

    private static func exec(_ sql: String, on db: OpaquePointer) throws {
        let code = sqlite3_exec(db, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw NSError(domain: "HistorySnapshotTests", code: Int(code)) }
    }

    private static func rows(_ sql: String, on db: OpaquePointer) throws -> [[String?]] {
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(db, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw NSError(domain: "HistorySnapshotTests", code: Int(code)) }
        defer { sqlite3_finalize(statement) }
        var result: [[String?]] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw NSError(domain: "HistorySnapshotTests", code: Int(step)) }
            result.append((0..<sqlite3_column_count(statement)).map { i in
                sqlite3_column_text(statement, i).map { String(cString: $0) }
            })
        }
    }
}
