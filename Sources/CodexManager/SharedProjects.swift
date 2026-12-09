import Foundation
import SQLite3

enum MainProjectDiscovery {
    enum Failure: LocalizedError {
        case databaseMissing
        case database(String)

        var errorDescription: String? {
            switch self {
            case .databaseMissing:
                return "没有找到主账号的 Codex 项目数据库。可以直接添加项目文件夹。"
            case .database(let reason):
                return "无法读取主账号的项目目录：\(reason)"
            }
        }
    }

    static func discover(
        primaryHome overrideHome: URL? = nil,
        sqliteHome overrideSQLiteHome: URL? = nil,
        fileManager: FileManager = .default
    ) throws -> [SharedProjectFolder] {
        // This is the user's regular primary Codex home. Do not inherit CODEX_HOME
        // from the process that launched the manager: it may be another managed instance.
        let primaryHome = (overrideHome ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)).standardizedFileURL
        let sqliteHome = (overrideSQLiteHome ?? primaryHome).standardizedFileURL

        let databaseURL = try latestStateDatabase(in: sqliteHome, fileManager: fileManager)
        var database: OpaquePointer?
        let openStatus = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READONLY, nil)
        guard openStatus == SQLITE_OK, let database else {
            let message = database.map { String(cString: sqlite3_errmsg($0)) } ?? "SQLite \(openStatus)"
            if let database { sqlite3_close(database) }
            throw Failure.database(message)
        }
        defer { sqlite3_close(database) }

        let projectColumns = try columns(in: "projects", database: database)
        let rootColumns = try columns(in: "project_roots", database: database)
        guard rootColumns.isSuperset(of: ["path", "project_id"]) else { return [] }
        let nameExpression = projectColumns.contains("name") ? "p.name" : "NULL"
        let projectOrder = projectColumns.contains("position") ? "COALESCE(p.position, 0), " : ""
        let rootOrder = rootColumns.contains("position") ? "r.position, " : ""
        let query = """
        SELECT \(nameExpression), r.path
        FROM project_roots AS r
        LEFT JOIN projects AS p ON p.id = r.project_id
        ORDER BY \(projectOrder)\(rootOrder)r.path
        """
        var statement: OpaquePointer?
        let prepareStatus = sqlite3_prepare_v2(database, query, -1, &statement, nil)
        guard prepareStatus == SQLITE_OK, let statement else {
            throw Failure.database(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }

        var projects: [SharedProjectFolder] = []
        var seen = Set<String>()
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else {
                throw Failure.database(String(cString: sqlite3_errmsg(database)))
            }
            guard let pathText = sqlite3_column_text(statement, 1) else { continue }
            let candidate = URL(fileURLWithPath: String(cString: pathText), isDirectory: true)
                .standardizedFileURL.resolvingSymlinksInPath()
            var isDirectory: ObjCBool = false
            guard candidate.isFileURL,
                  fileManager.fileExists(atPath: candidate.path, isDirectory: &isDirectory),
                  isDirectory.boolValue,
                  seen.insert(candidate.path).inserted else { continue }

            let rawName = sqlite3_column_text(statement, 0).map { String(cString: $0) }
            let name = rawName?.trimmingCharacters(in: .whitespacesAndNewlines)
            projects.append(SharedProjectFolder(
                name: (name?.isEmpty == false ? name! : candidate.lastPathComponent),
                path: candidate.path
            ))
        }
        return projects
    }

    private static func columns(in table: String, database: OpaquePointer) throws -> Set<String> {
        var statement: OpaquePointer?
        let status = sqlite3_prepare_v2(database, "PRAGMA table_info(\(table))", -1, &statement, nil)
        guard status == SQLITE_OK, let statement else {
            throw Failure.database(String(cString: sqlite3_errmsg(database)))
        }
        defer { sqlite3_finalize(statement) }
        var result = Set<String>()
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { return result }
            guard step == SQLITE_ROW else { throw Failure.database(String(cString: sqlite3_errmsg(database))) }
            if let name = sqlite3_column_text(statement, 1) { result.insert(String(cString: name)) }
        }
    }

    private static func latestStateDatabase(in directory: URL, fileManager: FileManager) throws -> URL {
        let contents: [URL]
        do {
            contents = try fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
            )
        } catch {
            throw Failure.database(error.localizedDescription)
        }
        let candidates = contents.compactMap { url -> (Int, URL)? in
            let stem = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", stem.hasPrefix("state_"),
                  let version = Int(stem.dropFirst("state_".count)), version >= 0 else { return nil }
            return (version, url)
        }
        guard let database = candidates.max(by: { $0.0 < $1.0 })?.1 else {
            throw Failure.databaseMissing
        }
        let values = try database.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else {
            throw Failure.database("状态数据库不是普通文件。")
        }
        return database
    }
}
