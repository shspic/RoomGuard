import Foundation
import SQLite3

// 只在原生串行队列访问。只保存元数据，不包含音频、凭据或用户账号。
final class RecordingIndex {
    let directory: URL
    private var database: OpaquePointer?
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(directory: URL) throws {
        self.directory = directory
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var excluded = directory
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        try excluded.setResourceValues(resource)
        let path = directory.appendingPathComponent("recordings.sqlite").path
        guard sqlite3_open_v2(path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK else {
            if let database { sqlite3_close(database) }
            database = nil
            throw AudioFailure("index_open", "无法打开本地录音索引")
        }
        do {
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=FULL")
            sqlite3_busy_timeout(database, 2_000)
            try execute("""
                CREATE TABLE IF NOT EXISTS segments (
                  id TEXT PRIMARY KEY, session TEXT NOT NULL, ordinal INTEGER NOT NULL,
                  group_number INTEGER NOT NULL, name TEXT UNIQUE NOT NULL,
                  started REAL NOT NULL, ended REAL, frames INTEGER NOT NULL DEFAULT 0,
                  sample_rate REAL NOT NULL, bytes INTEGER NOT NULL DEFAULT 0,
                  status TEXT NOT NULL, reason TEXT,
                  UNIQUE(session, ordinal))
                """)
            try execute("""
                CREATE TABLE IF NOT EXISTS events (
                  id INTEGER PRIMARY KEY, at REAL NOT NULL, code TEXT NOT NULL, detail TEXT NOT NULL)
                """)
            try execute("""
                UPDATE segments SET status='recovery_required', reason='process_ended_without_seal'
                WHERE status='writing'
                """)
            // 目录保护策略被新建 SQLite/WAL/SHM 继承；仍显式检查现有文件。
            for name in ["recordings.sqlite", "recordings.sqlite-wal", "recordings.sqlite-shm"] {
                let item = directory.appendingPathComponent(name)
                if manager.fileExists(atPath: item.path) {
                    try manager.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                                              ofItemAtPath: item.path)
                }
            }
        } catch {
            sqlite3_close(database)
            database = nil
            throw error
        }
    }

    deinit { if let database { sqlite3_close(database) } }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else {
            throw AudioFailure("index_write", "本地索引写入失败；请检查可用存储空间")
        }
    }

    private func statement(_ sql: String, _ values: [Any], read: (OpaquePointer) throws -> Void) throws {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw AudioFailure("index_prepare", "本地索引查询失败")
        }
        defer { sqlite3_finalize(prepared) }
        for (position, value) in values.enumerated() {
            let offset = Int32(position + 1)
            let result: Int32
            if let text = value as? String {
                result = sqlite3_bind_text(prepared, offset, text, -1, transient)
            } else if let number = value as? Int64 {
                result = sqlite3_bind_int64(prepared, offset, number)
            } else if let number = value as? Double {
                result = sqlite3_bind_double(prepared, offset, number)
            } else {
                throw AudioFailure("index_value", "索引参数类型无效")
            }
            guard result == SQLITE_OK else { throw AudioFailure("index_bind", "索引参数写入失败") }
        }
        try read(prepared)
    }

    private func update(_ sql: String, _ values: [Any]) throws {
        try statement(sql, values) { prepared in
            guard sqlite3_step(prepared) == SQLITE_DONE else {
                throw AudioFailure("index_write", "本地索引写入失败；录音已停止")
            }
        }
    }

    func begin(id: String, session: String, ordinal: Int, name: String, at: Date, rate: Double) throws {
        try update("""
            INSERT INTO segments(id,session,ordinal,group_number,name,started,sample_rate,status)
            VALUES(?,?,?,?,?,?,?,'writing')
            """, [id, session, Int64(ordinal), Int64(SegmentPlan.group(ordinal: ordinal)), name,
                  at.timeIntervalSince1970, rate])
    }

    func seal(id: String, at: Date, frames: Int64, bytes: Int64, status: String, reason: String) throws {
        try update("UPDATE segments SET ended=?,frames=?,bytes=?,status=?,reason=? WHERE id=? AND status='writing'",
                   [at.timeIntervalSince1970, frames, bytes, status, reason, id])
    }

    func event(_ code: String, _ detail: String) throws {
        try update("INSERT INTO events(at,code,detail) VALUES(?,?,?)", [Date().timeIntervalSince1970, code, detail])
    }

    func recoverSession(_ session: String, reason: String) throws {
        try update("UPDATE segments SET status='recovery_required',reason=? WHERE session=? AND status='writing'",
                   [reason, session])
    }

    func segments() throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        try statement("""
            SELECT id,session,ordinal,group_number,name,started,ended,frames,sample_rate,bytes,status,reason
            FROM segments ORDER BY started DESC,ordinal DESC LIMIT 200
            """, []) { prepared in
            while true {
                let result = sqlite3_step(prepared)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw AudioFailure("index_read", "读取录音列表失败") }
                let rate = sqlite3_column_double(prepared, 8)
                let frames = sqlite3_column_int64(prepared, 7)
                rows.append([
                    "id": self.text(prepared, 0), "session": self.text(prepared, 1),
                    "ordinal": Int(sqlite3_column_int64(prepared, 2)),
                    "group": Int(sqlite3_column_int64(prepared, 3)), "name": self.text(prepared, 4),
                    "started": sqlite3_column_double(prepared, 5),
                    "ended": sqlite3_column_type(prepared, 6) == SQLITE_NULL ? NSNull() : sqlite3_column_double(prepared, 6) as Any,
                    "seconds": rate > 0 ? Double(frames) / rate : 0,
                    "bytes": sqlite3_column_int64(prepared, 9), "status": self.text(prepared, 10),
                    "reason": self.text(prepared, 11)
                ])
            }
        }
        return rows
    }

    func playableURL(id: String) throws -> URL {
        var name: String?
        try statement("SELECT name FROM segments WHERE id=? AND status IN ('sealed','partial')", [id]) { prepared in
            let result = sqlite3_step(prepared)
            if result == SQLITE_ROW { name = self.text(prepared, 0) }
            else if result != SQLITE_DONE { throw AudioFailure("index_read", "读取录音索引失败") }
        }
        guard let name, URL(fileURLWithPath: name).lastPathComponent == name else {
            throw AudioFailure("file_unavailable", "此文件未有效封存，不能播放")
        }
        return directory.appendingPathComponent(name)
    }

    func events() throws -> [[String: Any]] {
        var rows: [[String: Any]] = []
        try statement("SELECT at,code,detail FROM events ORDER BY id DESC LIMIT 30", []) { prepared in
            while true {
                let result = sqlite3_step(prepared)
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else { throw AudioFailure("index_read", "读取运行记录失败") }
                rows.append(["at": sqlite3_column_double(prepared, 0), "code": self.text(prepared, 1),
                             "detail": self.text(prepared, 2)])
            }
        }
        return rows
    }

    private func text(_ statement: OpaquePointer, _ column: Int32) -> String {
        guard let bytes = sqlite3_column_text(statement, column) else { return "" }
        return String(cString: bytes)
    }
}
