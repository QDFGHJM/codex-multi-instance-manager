import Foundation
import SQLite3
import XCTest
@testable import CodexManager

final class SharedProjectsTests: XCTestCase {
    func testOldManagerStateDecodesWithoutSharedProjects() throws {
        let data = Data(#"{"instances":[],"providers":[]}"#.utf8)
        let state = try JSONDecoder().decode(ManagerState.self, from: data)
        XCTAssertTrue(state.sharedProjects.isEmpty)
    }

    func testDiscoversExistingProjectRootsAndIgnoresDuplicatesAndMissingFolders() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let codexHome = root.appendingPathComponent("codex", isDirectory: true)
        let firstProject = root.appendingPathComponent("project-one", isDirectory: true)
        let secondProject = root.appendingPathComponent("project-two", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: firstProject, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: secondProject, withIntermediateDirectories: true)
        let databaseURL = codexHome.appendingPathComponent("state_1.sqlite")
        let database = try Self.open(databaseURL)
        defer { sqlite3_close(database) }
        try Self.exec("""
        CREATE TABLE projects(id TEXT PRIMARY KEY, name TEXT, position INTEGER);
        CREATE TABLE project_roots(project_id TEXT, position INTEGER, path TEXT);
        INSERT INTO projects VALUES('p1', 'Project One', 0);
        INSERT INTO projects VALUES('p2', 'Project Two', 1);
        INSERT INTO project_roots VALUES('p1', 0, '\(firstProject.path)');
        INSERT INTO project_roots VALUES('p1', 1, '\(firstProject.path)');
        INSERT INTO project_roots VALUES('p2', 0, '\(secondProject.path)');
        INSERT INTO project_roots VALUES('p2', 1, '\(root.appendingPathComponent("missing").path)');
        """, on: database)

        let projects = try MainProjectDiscovery.discover(primaryHome: codexHome)
        XCTAssertEqual(projects.map(\.url.path), [firstProject.path, secondProject.path])
        XCTAssertEqual(projects.map(\.name), ["Project One", "Project Two"])
    }

    private static func open(_ url: URL) throws -> OpaquePointer {
        var database: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        guard status == SQLITE_OK, let database else {
            throw NSError(domain: "SharedProjectsTests", code: Int(status))
        }
        return database
    }

    private static func exec(_ sql: String, on database: OpaquePointer) throws {
        let status = sqlite3_exec(database, sql, nil, nil, nil)
        guard status == SQLITE_OK else {
            throw NSError(domain: "SharedProjectsTests", code: Int(status))
        }
    }
}
