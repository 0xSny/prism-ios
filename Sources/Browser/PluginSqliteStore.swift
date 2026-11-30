import Foundation
import SQLite3

final class PluginSqliteStore {
    static let shared = PluginSqliteStore()
    private var handles: [String: OpaquePointer] = [:]
    private let lock = NSLock()
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private init() {}

    private func sanitize(_ raw: String, fallback: String) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyz0123456789._-")
        let lowered = raw.lowercased()
        var out = ""
        for ch in lowered.unicodeScalars {
            out.append(allowed.contains(ch) ? Character(ch) : "-")
        }
        let trimmed = out.trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return trimmed.isEmpty ? fallback : String(trimmed.prefix(64))
    }

    private func openDb(profileId: String, pluginId: String) throws -> OpaquePointer {
        let p = sanitize(profileId, fallback: "default")
        let id = sanitize(pluginId, fallback: "plugin")
        let key = "\(p)::\(id)"
        if let existing = handles[key] {
            return existing
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = base.appendingPathComponent("PrismPluginSQLite/\(p)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbPath = dir.appendingPathComponent("\(id).db").path
        var db: OpaquePointer?
        if sqlite3_open(dbPath, &db) != SQLITE_OK || db == nil {
            let msg = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Failed to open SQLite"
            if let db { sqlite3_close(db) }
            throw NSError(domain: "PrismSQLite", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
        sqlite3_exec(db, "PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL;", nil, nil, nil)
        handles[key] = db!
        return db!
    }

    private func bindParams(_ stmt: OpaquePointer?, params: [Any]) {
        for (idx, val) in params.enumerated() {
            let col = Int32(idx + 1)
            if val is NSNull {
                sqlite3_bind_null(stmt, col)
            } else if let b = val as? Bool {
                sqlite3_bind_int64(stmt, col, b ? 1 : 0)
            } else if let i = val as? Int {
                sqlite3_bind_int64(stmt, col, Int64(i))
            } else if let d = val as? Double {
                sqlite3_bind_double(stmt, col, d)
            } else if let s = val as? String {
                sqlite3_bind_text(stmt, col, s, -1, transient)
            } else {
                sqlite3_bind_text(stmt, col, String(describing: val), -1, transient)
            }
        }
    }

    func exec(profileId: String, pluginId: String, sql: String, params: [Any] = []) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let db = try openDb(profileId: profileId, pluginId: pluginId)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "PrismSQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        bindParams(stmt, params: params)
        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE && rc != SQLITE_ROW {
            throw NSError(domain: "PrismSQLite", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        return [
            "ok": true,
            "changes": Int(sqlite3_changes(db)),
            "lastInsertRowid": Int(sqlite3_last_insert_rowid(db)),
        ]
    }

    func query(profileId: String, pluginId: String, sql: String, params: [Any] = []) throws -> [[String: Any]] {
        lock.lock()
        defer { lock.unlock() }
        let db = try openDb(profileId: profileId, pluginId: pluginId)
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw NSError(domain: "PrismSQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
        }
        defer { sqlite3_finalize(stmt) }
        bindParams(stmt, params: params)

        var rows: [[String: Any]] = []
        let colCount = sqlite3_column_count(stmt)
        while sqlite3_step(stmt) == SQLITE_ROW {
            var row: [String: Any] = [:]
            for i in 0..<colCount {
                let name = sqlite3_column_name(stmt, i).map { String(cString: $0) } ?? "col_\(i)"
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER:
                    row[name] = Int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT:
                    row[name] = sqlite3_column_double(stmt, i)
                case SQLITE_TEXT:
                    row[name] = sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? ""
                default:
                    row[name] = NSNull()
                }
            }
            rows.append(row)
        }
        return rows
    }

    func batch(profileId: String, pluginId: String, statements: [[String: Any]]) throws -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        let db = try openDb(profileId: profileId, pluginId: pluginId)
        sqlite3_exec(db, "BEGIN IMMEDIATE;", nil, nil, nil)
        var totalChanges = 0
        do {
            for item in statements {
                let sql = item["sql"] as? String ?? ""
                let params = item["params"] as? [Any] ?? []
                var stmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                    throw NSError(domain: "PrismSQLite", code: 2, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
                }
                bindParams(stmt, params: params)
                let rc = sqlite3_step(stmt)
                sqlite3_finalize(stmt)
                if rc != SQLITE_DONE && rc != SQLITE_ROW {
                    throw NSError(domain: "PrismSQLite", code: 3, userInfo: [NSLocalizedDescriptionKey: String(cString: sqlite3_errmsg(db))])
                }
                totalChanges += Int(sqlite3_changes(db))
            }
            sqlite3_exec(db, "COMMIT;", nil, nil, nil)
            return ["ok": true, "totalChanges": totalChanges]
        } catch {
            sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
            throw error
        }
    }

    func closeHandles(for pluginId: String) {
        lock.lock()
        defer { lock.unlock() }
        let suffix = "::\(sanitize(pluginId, fallback: "plugin"))"
        for (k, db) in handles where k.hasSuffix(suffix) {
            sqlite3_close(db)
            handles.removeValue(forKey: k)
        }
    }
}
