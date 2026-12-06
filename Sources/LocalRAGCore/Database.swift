import CSQLite
import Foundation

final class Database {
    private let handle: OpaquePointer
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    init(url: URL, readOnly: Bool = false) throws {
        var handle: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE
        let result = sqlite3_open_v2(url.path, &handle, flags, nil)
        guard result == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw RAGError.message("Could not open index at \(url.path)")
        }
        self.handle = handle
        sqlite3_busy_timeout(handle, 5_000)
        guard !readOnly else { return }
        try run("PRAGMA journal_mode=WAL")
        try run("PRAGMA foreign_keys=ON")
        try run("""
            CREATE TABLE IF NOT EXISTS documents (
                id INTEGER PRIMARY KEY, root TEXT NOT NULL, path TEXT UNIQUE NOT NULL,
                size INTEGER NOT NULL, modified REAL NOT NULL, chunks INTEGER NOT NULL
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS passages (
                id INTEGER PRIMARY KEY, document INTEGER NOT NULL REFERENCES documents ON DELETE CASCADE,
                page INTEGER NOT NULL, text TEXT NOT NULL, vector BLOB
            )
            """)
        try run("""
            CREATE TABLE IF NOT EXISTS ocr_pages (
                document INTEGER NOT NULL REFERENCES documents ON DELETE CASCADE,
                page INTEGER NOT NULL, text TEXT NOT NULL, PRIMARY KEY(document, page)
            )
            """)
        try run("CREATE INDEX IF NOT EXISTS passage_document ON passages(document)")
        try run("CREATE VIRTUAL TABLE IF NOT EXISTS keywords USING fts5(text, content='passages', content_rowid='id')")
        try run("CREATE VIRTUAL TABLE IF NOT EXISTS keyword_vocabulary USING fts5vocab(keywords, 'row')")
        try run("""
            CREATE TRIGGER IF NOT EXISTS passage_insert AFTER INSERT ON passages BEGIN
                INSERT INTO keywords(rowid, text) VALUES(new.id, new.text);
            END
            """)
        try run("""
            CREATE TRIGGER IF NOT EXISTS passage_delete AFTER DELETE ON passages BEGIN
                INSERT INTO keywords(keywords, rowid, text) VALUES('delete', old.id, old.text);
            END
            """)
    }

    deinit { sqlite3_close(handle) }

    enum Value {
        case text(String), int(Int64), real(Double), blob(Data), null
    }

    func run(_ sql: String, _ values: [Value] = [], row: (OpaquePointer) -> Void = { _ in }) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw error
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in values.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, transient)
            case .int(let number): result = sqlite3_bind_int64(statement, index, number)
            case .real(let number): result = sqlite3_bind_double(statement, index, number)
            case .blob(let data):
                result = data.withUnsafeBytes {
                    sqlite3_bind_blob(statement, index, $0.baseAddress, Int32($0.count), transient)
                }
            case .null: result = sqlite3_bind_null(statement, index)
            }
            guard result == SQLITE_OK else { throw error }
        }
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: row(statement)
            case SQLITE_DONE: return
            default: throw error
            }
        }
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try transaction(begin: "BEGIN IMMEDIATE", body)
    }

    func snapshot<T>(_ body: () throws -> T) throws -> T {
        try transaction(begin: "BEGIN", body)
    }

    private func transaction<T>(begin: String, _ body: () throws -> T) throws -> T {
        try run(begin)
        do {
            let value = try body()
            try run("COMMIT")
            return value
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    static func text(_ row: OpaquePointer, _ index: Int32) -> String {
        sqlite3_column_text(row, index).map { String(cString: $0) } ?? ""
    }

    private var error: RAGError {
        .message("SQLite: \(String(cString: sqlite3_errmsg(handle)))")
    }
}
