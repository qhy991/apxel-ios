import Foundation
import SQLite3

struct MemoryBook: Equatable {
    var enabled = false
    var automatic = false
    var reflection = false
    var entries: [PersonalMemory] = []
    var summaries: [MemorySummary] = []
    var version: Int64 = 0
}

/// Open only during the operation so file protection can take effect on lock.
struct MemoryDatabase: Sendable {
    private struct Legacy: Decodable {
        var enabled: Bool
        var automatic: Bool
        var entries: [PersonalMemory]
    }

    let directory: URL
    private var file: URL { directory.appending(path: "memories.sqlite") }
    private var legacy: URL { directory.appending(path: "preferences.json") }
    private enum Failure: Error { case database, invalid, stale }

    func load() throws -> MemoryBook {
        let fm = FileManager.default
        let old = fm.fileExists(atPath: legacy.path)
        guard old || fm.fileExists(atPath: file.path) else { return MemoryBook() }
        let result = try transaction { db in
            var book = MemoryBook()
            var hasSettings = false
            try db.run("SELECT enabled,automatic,reflection,revision FROM settings WHERE id=1") { stmt in
                hasSettings = true
                book.enabled = sqlite3_column_int(stmt,0) != 0
                book.automatic = sqlite3_column_int(stmt,1) != 0
                book.reflection = sqlite3_column_int(stmt,2) != 0
                book.version = sqlite3_column_int64(stmt,3)
            }
            if !hasSettings, old {
                let prior = try JSONDecoder().decode(Legacy.self, from: Data(contentsOf: legacy))
                guard Set(prior.entries.map(\.id)).count == prior.entries.count,
                      prior.entries.allSatisfy({ $0.mentions > 0 && $0.mentions < Int.max }) else { throw Failure.invalid }
                book.enabled = prior.enabled
                book.automatic = prior.automatic
                book.entries = prior.entries
                try db.save(book, previous: MemoryBook())
                book.version = 1
                return book
            }
            try db.run("SELECT id,text,mentions,updated,source FROM facts ORDER BY updated DESC, rowid DESC") { stmt in
                guard let id = UUID(uuidString: db.string(stmt, 0)) else { throw Failure.invalid }
                let mentions = Int(sqlite3_column_int64(stmt,2))
                guard mentions > 0 && mentions < Int.max else { throw Failure.invalid }
                book.entries.append(PersonalMemory(id: id, text: db.string(stmt,1), mentions: mentions,
                    updated: Date(timeIntervalSince1970: sqlite3_column_double(stmt,3)),
                    source: MemorySource(rawValue: db.string(stmt,4))))
            }
            try db.run("SELECT payload FROM summaries ORDER BY updated DESC") { stmt in
                let data = Data(db.string(stmt,0).utf8)
                book.summaries.append(try JSONDecoder().decode(MemorySummary.self, from: data))
            }
            return book
        }
        // The transaction has committed. A crash before unlink is harmless on the next load.
        if old { try fm.removeItem(at: legacy) }
        return result
    }

    func write(_ next: MemoryBook, previous: MemoryBook) throws {
        try transaction { try $0.save(next, previous: previous) }
    }

    struct Key: Hashable, Sendable {
        let id: UUID
        let slot: Int  // -1 for a fact, otherwise the line index in a summary
    }

    func vectors(encoder: String, dimension: Int, version: Int64) throws -> [Key: [Float]] {
        try transaction { db in
            try db.check(version)
            var result = [Key: [Float]]()
            try db.run("SELECT owner,slot,vector FROM vectors WHERE encoder=?", [encoder]) { stmt in
                guard let id = UUID(uuidString: db.string(stmt, 0)),
                      sqlite3_column_bytes(stmt, 2) == dimension * MemoryLayout<Float>.stride,
                      let bytes = sqlite3_column_blob(stmt, 2) else { return }
                var v = [Float](repeating: 0, count: dimension)
                v.withUnsafeMutableBytes { $0.baseAddress!.copyMemory(from: bytes, byteCount: $0.count) }
                guard v.allSatisfy(\.isFinite) else { return }
                result[Key(id: id, slot: Int(sqlite3_column_int(stmt, 1)))] = v
            }
            return result
        }
    }

    // Never hold a transaction during inference. Reject late results after edits or deletion.
    func cache(_ vectors: [Key: [Float]], encoder: String, version: Int64) throws {
        try transaction { db in
            try db.check(version)
            for (key, vector) in vectors {
                try db.run("INSERT OR REPLACE INTO vectors VALUES(?,?,?,?)",
                           [key.id.uuidString, String(key.slot), encoder], vector: vector)
            }
        }
    }

    private func transaction<T>(_ body: (Connection) throws -> T) throws -> T {
        var folder = directory
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        var attributes = URLResourceValues()
        attributes.isExcludedFromBackup = true
        try folder.setResourceValues(attributes)
        #if os(iOS)
        try fm.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: directory.path)
        #endif
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { sqlite3_close(handle) }
        guard rc == SQLITE_OK, let handle else { throw Failure.database }
        let db = Connection(handle: handle)
        try db.run("PRAGMA secure_delete=ON")
        try db.run("BEGIN IMMEDIATE")
        do {
            try db.run("CREATE TABLE IF NOT EXISTS settings(id INTEGER PRIMARY KEY CHECK(id=1),enabled INTEGER,automatic INTEGER,reflection INTEGER,revision INTEGER)")
            try db.run("CREATE TABLE IF NOT EXISTS facts(id TEXT PRIMARY KEY,text TEXT NOT NULL,mentions INTEGER,updated REAL,source TEXT)")
            try db.run("CREATE TABLE IF NOT EXISTS summaries(id TEXT PRIMARY KEY,updated REAL,payload TEXT NOT NULL)")
            try db.run("CREATE TABLE IF NOT EXISTS vectors(owner TEXT,slot INTEGER,encoder TEXT,vector BLOB NOT NULL,PRIMARY KEY(owner,slot,encoder))")
            let result = try body(db)
            try db.run("COMMIT")
            return result
        } catch {
            try? db.run("ROLLBACK")
            throw error
        }
    }

    private struct Connection {
        let handle: OpaquePointer

        func string(_ stmt: OpaquePointer, _ i: Int32) -> String {
            sqlite3_column_text(stmt,i).map { String(cString: $0) } ?? ""
        }

        func run(_ sql: String, _ values: [String] = [], vector: [Float]? = nil, row: (OpaquePointer) throws -> Void = { _ in }) throws {
            var raw: OpaquePointer?
            guard sqlite3_prepare_v2(handle,sql,-1,&raw,nil) == SQLITE_OK, let stmt = raw else { throw Failure.database }
            defer { sqlite3_finalize(stmt) }
            for (index,value) in values.enumerated() {
                guard sqlite3_bind_text(stmt,Int32(index+1),value,-1,unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                    throw Failure.database
                }
            }
            if let vector {
                let rc = vector.withUnsafeBytes {
                    sqlite3_bind_blob(stmt, Int32(values.count + 1), $0.baseAddress, Int32($0.count),
                                      unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard rc == SQLITE_OK else { throw Failure.database }
            }
            while true {
                switch sqlite3_step(stmt) {
                case SQLITE_ROW: try row(stmt)
                case SQLITE_DONE: return
                default: throw Failure.database
                }
            }
        }

        func check(_ expected: Int64) throws {
            var version: Int64 = 0
            try run("SELECT revision FROM settings WHERE id=1") { version = sqlite3_column_int64($0,0) }
            guard expected == version else { throw Failure.stale }
        }

        func save(_ book: MemoryBook, previous: MemoryBook) throws {
            try check(previous.version)
            try run("INSERT OR REPLACE INTO settings VALUES(1,?,?,?,?)",
                    [book.enabled ? "1":"0",book.automatic ? "1":"0",book.reflection ? "1":"0",String(previous.version+1)])
            let ids = Set(book.entries.map(\.id))
            for item in previous.entries where !ids.contains(item.id) {
                try run("DELETE FROM vectors WHERE owner=?", [item.id.uuidString])
                try run("DELETE FROM facts WHERE id=?", [item.id.uuidString])
            }
            let prior = Dictionary(uniqueKeysWithValues: previous.entries.map { ($0.id, $0) })
            for item in book.entries.reversed() where item != prior[item.id] {
                if let old = prior[item.id], old.text != item.text {
                    try run("DELETE FROM vectors WHERE owner=?", [item.id.uuidString])
                }
                try run("INSERT OR REPLACE INTO facts VALUES(?,?,?,?,?)",
                        [item.id.uuidString,item.text,String(item.mentions),String(item.updated.timeIntervalSince1970),item.source?.rawValue ?? ""])
            }
            let sessions = Set(book.summaries.map(\.id))
            for item in previous.summaries where !sessions.contains(item.id) {
                try run("DELETE FROM vectors WHERE owner=?", [item.id.uuidString])
                try run("DELETE FROM summaries WHERE id=?", [item.id.uuidString])
            }
            for item in book.summaries where !previous.summaries.contains(item) {
                try run("DELETE FROM vectors WHERE owner=?", [item.id.uuidString])
                try run("INSERT OR REPLACE INTO summaries VALUES(?,?,?)", [item.id.uuidString,
                    String(item.updated.timeIntervalSince1970), String(decoding: try JSONEncoder().encode(item), as: UTF8.self)])
            }
        }
    }
}
