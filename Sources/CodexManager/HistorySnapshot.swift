import Foundation
import SQLite3

enum HistorySnapshot {
    struct Result: Equatable {
        let projects: Int
        let conversations: Int
    }

    enum Failure: LocalizedError {
        case invalidDestination
        case sourceChanged
        case invalidRollout
        case unsupported(String)
        case database(String, Int32)

        var errorDescription: String? {
            switch self {
            case .invalidDestination: "同步需要一个独立且为空的暂存目录。"
            case .sourceChanged: "读取时主账号的项目或会话发生了变化。暂停主账号的活动后重试。"
            case .invalidRollout: "无法安全复制会话日志或更新历史索引。主账号数据未修改，现有快照保持原样。"
            case .unsupported(let detail): detail
            case .database(let action, let code): "无法\(action)（SQLite \(code)）。主账号数据未修改，现有快照保持原样。"
            }
        }
    }

    static func copy(
        from sourceHome: URL,
        sqliteHome: URL,
        to stagingHome: URL,
        finalHome: URL,
        providerID: String
    ) throws -> Result {
        let files = FileManager.default
        let source = sourceHome.standardizedFileURL.resolvingSymlinksInPath()
        let sourceSQLite = sqliteHome.standardizedFileURL.resolvingSymlinksInPath()
        let staging = stagingHome.standardizedFileURL.resolvingSymlinksInPath()
        let final = finalHome.standardizedFileURL.resolvingSymlinksInPath()
        for destination in [staging, final] {
            guard !isWithin(destination, root: source), !isWithin(destination, root: sourceSQLite),
                  !isWithin(source, root: destination), !isWithin(sourceSQLite, root: destination) else {
                throw Failure.invalidDestination
            }
        }
        guard !providerID.isEmpty, providerID.utf8.count < 512,
              try files.contentsOfDirectory(atPath: staging.path).isEmpty else {
            throw Failure.invalidDestination
        }

        let stateFile = try latestDatabase("state_", in: sourceSQLite)
        let historyFile = try latestDatabase("thread_history_", in: sourceSQLite)
        guard let stateFile else {
            throw Failure.unsupported("主账号没有可读取的本地项目和对话数据库。")
        }

        let destinationSQLite = staging.appendingPathComponent("sqlite", isDirectory: true)
        try makeDirectory(destinationSQLite)
        let liveState = try Database(stateFile, flags: SQLITE_OPEN_READONLY)
        let stateVersion = try liveState.dataVersion()
        let state = try liveState.backup(to: destinationSQLite.appendingPathComponent(stateFile.lastPathComponent))
        let liveHistory = try historyFile.map { try Database($0, flags: SQLITE_OPEN_READONLY) }
        let historyVersion = try liveHistory?.dataVersion()
        let history = try historyFile.flatMap { file in
            try liveHistory?.backup(to: destinationSQLite.appendingPathComponent(file.lastPathComponent))
        }

        let columns = try state.columns(in: "threads")
        guard Set(["id", "rollout_path", "model_provider"]).isSubset(of: columns) else {
            throw Failure.unsupported("当前 Codex 的本地对话数据库版本不支持快照。")
        }
        let modeExpression = columns.contains("history_mode") ? "history_mode" : "'legacy'"
        let projectCount = try state.columns(in: "projects").isEmpty ? 0 : state.scalar("SELECT count(*) FROM projects")
        var versions: [(URL, FileVersion)] = []
        var copiedPaths: Set<String> = []
        var conversationCount = 0
        try state.execute("BEGIN IMMEDIATE")
        try history?.execute("BEGIN IMMEDIATE")
        let threads = try state.statement("SELECT id, rollout_path, \(modeExpression) FROM threads")
        var threadRows: [(id: String, rolloutPath: String)] = []
        while try threads.next() {
            let thread = threads.string(0)
            let sourcePath = threads.string(1)
            let mode = threads.string(2)
            guard !thread.isEmpty, (mode == "paginated" || mode == "legacy") else {
                throw Failure.unsupported("当前 Codex 使用了无法确认的会话存储格式。")
            }
            if mode == "paginated", history == nil {
                throw Failure.unsupported("主账号缺少分页会话历史数据库。")
            }
            threadRows.append((thread, sourcePath))
        }
        try threads.close()

        let update = try state.statement("UPDATE threads SET rollout_path = ?1, model_provider = ?2 WHERE id = ?3")
        for row in threadRows {
            let thread = row.id
            let sourcePath = row.rolloutPath
            let rollout = try locateRollout(sourcePath, in: source)
            guard copiedPaths.insert(rollout.relativePath).inserted else { throw Failure.invalidRollout }
            let fileVersion = try FileVersion(rollout.source)
            let destination = staging.appendingPathComponent(rollout.relativePath)
            try makeDirectory(destination.deletingLastPathComponent())
            let edits = try copyRollout(rollout.source, to: destination, thread: thread, providerID: providerID)
            try update.run([final.appendingPathComponent(rollout.relativePath).path, providerID, thread])
            if let history, !edits.isEmpty {
                try rewriteOffsets(in: history, thread: thread, edits: edits)
            }
            versions.append((rollout.source, fileVersion))
            conversationCount += 1
        }
        try update.close()

        if try !state.columns(in: "rollout_migration_skipped_rollouts").isEmpty {
            try state.execute("DELETE FROM rollout_migration_skipped_rollouts")
        }
        try state.execute("COMMIT")
        try history?.execute("COMMIT")

        let sourceStayedStable = try stateVersion == liveState.dataVersion()
            && historyVersion == liveHistory?.dataVersion()
            && stateFile == latestDatabase("state_", in: sourceSQLite)
            && historyFile == latestDatabase("thread_history_", in: sourceSQLite)
            && versions.allSatisfy { try FileVersion($0.0) == $0.1 }
        guard sourceStayedStable else {
            throw Failure.sourceChanged
        }
        return Result(projects: projectCount, conversations: conversationCount)
    }

    private static func isWithin(_ url: URL, root: URL) -> Bool {
        let prefix = root.path.hasSuffix("/") ? root.path : root.path + "/"
        return url.path == root.path || url.path.hasPrefix(prefix)
    }

    private static func makeDirectory(_ url: URL) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private static func latestDatabase(_ prefix: String, in directory: URL) throws -> URL? {
        let files = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        )
        let candidates = files.compactMap { url -> (Int, URL)? in
            let name = url.deletingPathExtension().lastPathComponent
            guard url.pathExtension == "sqlite", name.hasPrefix(prefix),
                  let version = Int(name.dropFirst(prefix.count)), version >= 0 else { return nil }
            return (version, url)
        }
        guard let url = candidates.max(by: { $0.0 < $1.0 })?.1 else { return nil }
        let properties = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else {
            throw Failure.unsupported("本地对话数据库需要是普通文件。")
        }
        return url
    }

    private static func locateRollout(_ value: String, in home: URL) throws -> (source: URL, relativePath: String) {
        guard value.hasPrefix("/") else { throw Failure.invalidRollout }
        let unresolved = URL(fileURLWithPath: value).standardizedFileURL
        let source = unresolved.resolvingSymlinksInPath()
        let directory = home.path.hasSuffix("/") ? home.path : home.path + "/"
        guard source.path.hasPrefix(directory),
              source.pathExtension == "jsonl",
              source.lastPathComponent.hasPrefix("rollout-") else { throw Failure.invalidRollout }
        let relative = String(source.path.dropFirst(directory.count))
        guard relative.hasPrefix("sessions/") || relative.hasPrefix("archived_sessions/") else {
            throw Failure.invalidRollout
        }
        let properties = try unresolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard properties.isRegularFile == true, properties.isSymbolicLink != true else { throw Failure.invalidRollout }
        return (source, relative)
    }

    private struct FileVersion: Equatable {
        let bytes: Int
        let modified: Date
        let fileNumber: UInt64

        init(_ url: URL) throws {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  let bytes = attributes[.size] as? NSNumber,
                  let modified = attributes[.modificationDate] as? Date,
                  let fileNumber = attributes[.systemFileNumber] as? NSNumber else { throw Failure.invalidRollout }
            self.bytes = bytes.intValue
            self.modified = modified
            self.fileNumber = fileNumber.uint64Value
        }
    }

    private struct Edit {
        let oldStart: Int64
        let oldEnd: Int64
        let delta: Int64
    }

    private enum OffsetBias {
        case start
        case end
    }

    private static func copyRollout(_ source: URL, to target: URL, thread: String, providerID: String) throws -> [Edit] {
        let data = try Data(contentsOf: source)
        guard FileManager.default.createFile(atPath: target.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw Failure.invalidDestination
        }
        let output = try FileHandle(forWritingTo: target)
        defer { try? output.close() }
        var edits: [Edit] = []
        var start = data.startIndex
        var hasMetadata = false
        while start < data.endIndex {
            let newline = data[start...].firstIndex(of: 10)
            let end = newline.map { data.index(after: $0) } ?? data.endIndex
            let original = data[start..<end]
            let line = data[start..<(newline ?? end)]
            var rewritten: Data?
            if !line.isEmpty {
                guard var value = try JSONSerialization.jsonObject(with: line) as? [String: Any],
                      let type = value["type"] as? String else { throw Failure.invalidRollout }
                if type == "session_meta" {
                    // Multi-agent rollouts can contain metadata for related threads.
                    // Require this file's own thread to appear, but migrate every
                    // valid session metadata record to the selected provider.
                    guard var payload = value["payload"] as? [String: Any],
                          let sessionID = payload["id"] as? String,
                          !sessionID.isEmpty else { throw Failure.invalidRollout }
                    if sessionID == thread { hasMetadata = true }
                    if payload["model_provider"] as? String != providerID {
                        payload["model_provider"] = providerID
                        value["payload"] = payload
                        rewritten = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
                    }
                } else if type == "event_msg",
                          var payload = value["payload"] as? [String: Any],
                          payload["type"] as? String == "thread_settings_applied",
                          var settings = payload["thread_settings"] as? [String: Any],
                          settings["model_provider_id"] as? String != providerID {
                    settings["model_provider_id"] = providerID
                    payload["thread_settings"] = settings
                    value["payload"] = payload
                    rewritten = try JSONSerialization.data(withJSONObject: value, options: [.withoutEscapingSlashes])
                }
                // Other valid record types are copied byte-for-byte. Codex adds
                // rollout event types over time, and they need not carry payload.
            }
            if var rewritten {
                if newline != nil { rewritten.append(10) }
                let difference = Int64(rewritten.count - original.count)
                if difference != 0 {
                    edits.append(Edit(oldStart: Int64(start), oldEnd: Int64(end), delta: difference))
                }
                try output.write(contentsOf: rewritten)
            } else {
                try output.write(contentsOf: original)
            }
            start = end
        }
        guard hasMetadata else { throw Failure.invalidRollout }
        return edits
    }

    private static func rewriteOffsets(in history: Database, thread: String, edits: [Edit]) throws {
        let turnColumns = try history.columns(in: "thread_turns")
        let turns = ["rollout_byte_offset", "rollout_end_byte_offset"].filter(turnColumns.contains)
        let turnUpdates = try turns.map {
            try history.statement("UPDATE thread_turns SET \($0) = ?1 WHERE thread_id = ?2 AND turn_id = ?3")
        }
        if !turns.isEmpty {
            let query = try history.statement("SELECT turn_id, \(turns.joined(separator: ", ")) FROM thread_turns WHERE thread_id = ?1")
            try query.bindText(thread, at: 1)
            var changes: [(turn: String, index: Int, offset: Int64)] = []
            while try query.next() {
                for index in turns.indices {
                    if let offset = query.integer(Int32(index + 1)) {
                        let bias: OffsetBias = turns[index] == "rollout_byte_offset" ? .start : .end
                        changes.append((query.string(0), index, newOffset(offset, edits: edits, bias: bias)))
                    }
                }
            }
            try query.close()
            for change in changes {
                let statement = turnUpdates[change.index]
                try statement.bindInteger(change.offset, at: 1)
                try statement.bindText(thread, at: 2)
                try statement.bindText(change.turn, at: 3)
                try statement.finish()
            }
        }
        if try history.columns(in: "thread_history_projection_state").contains("next_rollout_byte_offset") {
            let query = try history.statement("SELECT next_rollout_byte_offset FROM thread_history_projection_state WHERE thread_id = ?1")
            try query.bindText(thread, at: 1)
            if try query.next(), let offset = query.integer(0) {
                try query.close()
                let update = try history.statement("UPDATE thread_history_projection_state SET next_rollout_byte_offset = ?1 WHERE thread_id = ?2")
                try update.bindInteger(newOffset(offset, edits: edits, bias: .end), at: 1)
                try update.bindText(thread, at: 2)
                try update.finish()
            }
        }
    }

    private static func newOffset(_ offset: Int64, edits: [Edit], bias: OffsetBias) -> Int64 {
        var shift: Int64 = 0
        for edit in edits {
            if offset <= edit.oldStart { break }
            if offset < edit.oldEnd {
                let newStart = edit.oldStart + shift
                switch bias {
                case .start: return newStart
                case .end: return edit.oldEnd + shift + edit.delta
                }
            }
            shift += edit.delta
        }
        return offset + shift
    }

    private final class Database {
        let connection: OpaquePointer

        init(_ url: URL, flags: Int32, noFollow: Bool = true) throws {
            var pointer: OpaquePointer?
            let openFlags = noFollow ? flags | SQLITE_OPEN_NOFOLLOW : flags
            let status = sqlite3_open_v2(url.path, &pointer, openFlags, nil)
            guard status == SQLITE_OK, let pointer else {
                if let pointer { sqlite3_close(pointer) }
                throw Failure.database("打开对话数据库", status)
            }
            connection = pointer
            sqlite3_busy_timeout(pointer, 2_000)
        }

        deinit { sqlite3_close(connection) }

        func execute(_ sql: String) throws {
            let result = sqlite3_exec(connection, sql, nil, nil, nil)
            guard result == SQLITE_OK else { throw Failure.database("更新快照数据库", result) }
        }

        func statement(_ sql: String) throws -> Statement {
            try Statement(connection, query: sql)
        }

        func scalar(_ sql: String) throws -> Int {
            let query = try statement(sql)
            guard try query.next(), let value = query.integer(0) else { throw Failure.database("读取快照数据库", SQLITE_ERROR) }
            return Int(value)
        }

        func columns(in table: String) throws -> Set<String> {
            let query = try statement("PRAGMA table_info(\(table))")
            var values: Set<String> = []
            while try query.next() { values.insert(query.string(1)) }
            return values
        }

        func dataVersion() throws -> Int { try scalar("PRAGMA data_version") }

        func backup(to url: URL) throws -> Database {
            guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                throw Failure.invalidDestination
            }
            // The staging directory is private (0700) and was created empty by
            // the manager. SQLite's NOFOLLOW flag rejects macOS /var aliases
            // on some paths, so keep it for source databases but omit it for
            // this controlled destination file.
            let output = try Database(url, flags: SQLITE_OPEN_READWRITE, noFollow: false)
            guard let backup = sqlite3_backup_init(output.connection, "main", connection, "main") else {
                throw Failure.database("初始化数据库快照", sqlite3_errcode(output.connection))
            }
            let step = sqlite3_backup_step(backup, -1)
            let finish = sqlite3_backup_finish(backup)
            guard step == SQLITE_DONE, finish == SQLITE_OK else {
                throw Failure.database("复制对话数据库", step != SQLITE_DONE ? step : finish)
            }
            try output.execute("PRAGMA journal_mode=DELETE")
            return output
        }
    }

    private final class Statement {
        private var pointer: OpaquePointer?

        init(_ connection: OpaquePointer, query: String) throws {
            let result = sqlite3_prepare_v2(connection, query, -1, &pointer, nil)
            guard result == SQLITE_OK else { throw Failure.database("读取快照数据库结构", result) }
        }

        deinit { sqlite3_finalize(pointer) }

        func close() throws {
            let result = sqlite3_finalize(pointer)
            pointer = nil
            guard result == SQLITE_OK else { throw Failure.database("结束快照更新", result) }
        }

        func bindText(_ value: String, at index: Int32) throws {
            let result = sqlite3_bind_text(pointer, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            guard result == SQLITE_OK else { throw Failure.database("传入快照路径", result) }
        }

        func bindInteger(_ value: Int64, at index: Int32) throws {
            let result = sqlite3_bind_int64(pointer, index, value)
            guard result == SQLITE_OK else { throw Failure.database("传入会话偏移", result) }
        }

        func run(_ values: [String]) throws {
            for (index, value) in values.enumerated() { try bindText(value, at: Int32(index + 1)) }
            try finish()
        }

        func next() throws -> Bool {
            let result = sqlite3_step(pointer)
            switch result {
            case SQLITE_ROW: return true
            case SQLITE_DONE: return false
            default: throw Failure.database("读取会话数据", result)
            }
        }

        func finish() throws {
            guard try !next() else { throw Failure.database("更新会话数据", SQLITE_ERROR) }
            let result = sqlite3_reset(pointer)
            guard result == SQLITE_OK else { throw Failure.database("结束会话更新", result) }
        }

        func string(_ index: Int32) -> String {
            sqlite3_column_text(pointer, index).map { String(cString: $0) } ?? ""
        }

        func integer(_ index: Int32) -> Int64? {
            sqlite3_column_type(pointer, index) == SQLITE_NULL ? nil : sqlite3_column_int64(pointer, index)
        }
    }
}
