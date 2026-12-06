import Accelerate
import CSQLite
import Foundation

public struct IndexReport: Sendable {
    public var indexed = 0
    public var unchanged = 0
    public var removed = 0
    public var passages = 0
    public var issues: [String] = []

    public var summary: String {
        "\(indexed) indexed, \(unchanged) unchanged, \(removed) removed, \(passages) passages, \(issues.count) issues"
    }
}

public actor LibraryIndex {
    public static let defaultFolder = URL(fileURLWithPath: "/Volumes/Data/RAG", isDirectory: true)

    public static var defaultDatabase: URL {
        URL.applicationSupportDirectory.appending(path: "LocalRAG/index.sqlite")
    }

    private let database: Database
    private let embeddings = Embeddings()
    private var indexing = false

    public init(databaseURL: URL = LibraryIndex.defaultDatabase) throws {
        let location = databaseURL.standardizedFileURL.resolvingSymlinksInPath()
        guard !location.path.hasPrefix("/Volumes/") else {
            throw RAGError.message("The database must be stored locally outside /Volumes.")
        }
        try FileManager.default.createDirectory(at: location.deletingLastPathComponent(), withIntermediateDirectories: true)
        database = try Database(url: location)
    }

    private struct PreparedDocument: Sendable {
        let file: URL
        let size: Int64
        let modified: Double
        let chunks: [ExtractedPassage]
        let vectors: [Data?]
    }

    public func index(
        folder: URL, limit: Int? = nil, progress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> IndexReport {
        guard !indexing else { throw RAGError.message("An index update is already running") }
        indexing = true
        defer { indexing = false }
        let root = folder.standardizedFileURL.resolvingSymlinksInPath()
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]
        let files = try Self.pdfs(in: root, keys: keys)
        let selected = Array(files.prefix(max(0, limit ?? files.count)))
        var report = IndexReport()
        var completed = 0
        let batchSize = 8
        for start in stride(from: 0, to: selected.count, by: batchSize) {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: (URL, Result<PreparedDocument, Error>).self) { group in
                for file in selected[start..<min(start + batchSize, selected.count)] {
                    do {
                        let metadata = try file.resourceValues(forKeys: keys)
                        guard let size = metadata.fileSize, let modified = metadata.contentModificationDate else {
                            throw RAGError.message("File metadata is unavailable")
                        }
                        let timestamp = modified.timeIntervalSince1970
                        if let existing = try unchanged(file, size: Int64(size), modified: timestamp) {
                            report.unchanged += 1
                            report.passages += existing
                        } else {
                            group.addTask {
                                (file, Result { try Self.prepare(file, size: Int64(size), modified: timestamp) })
                            }
                            continue
                        }
                    } catch {
                        report.issues.append("\(file.lastPathComponent): \(error.localizedDescription)")
                    }
                    completed += 1
                    progress(completed, selected.count)
                }
                for try await (file, result) in group {
                    try Task.checkCancellation()
                    do {
                        let document = try result.get()
                        let wasStored = try store(document, root: root)
                        report.passages += document.chunks.count
                        if wasStored { report.indexed += 1 } else { report.unchanged += 1 }
                    } catch {
                        report.issues.append("\(file.lastPathComponent): \(error.localizedDescription)")
                    }
                    completed += 1
                    progress(completed, selected.count)
                }
            }
        }
        if limit == nil {
            let present = Set(files.map(\.path))
            var missing: [String] = []
            try database.transaction {
                try database.run("SELECT path FROM documents WHERE root=?", [.text(root.path)]) { row in
                    let path = Database.text(row, 0)
                    if !present.contains(path) { missing.append(path) }
                }
                for path in missing {
                    try database.run("DELETE FROM documents WHERE path=?", [.text(path)])
                }
            }
            report.removed = missing.count
        }
        return report
    }

    private static func prepare(_ file: URL, size: Int64, modified: Double) throws -> PreparedDocument {
        try Task.checkCancellation()
        let chunks = try Documents.extract(file)
        guard !chunks.isEmpty else { throw RAGError.message("No extractable text") }
        let embeddings = Embeddings()
        let vectors = try chunks.map { chunk in
            try Task.checkCancellation()
            return embeddings.vector(chunk.text).map(Embeddings.encode)
        }
        return PreparedDocument(file: file, size: size, modified: modified, chunks: chunks, vectors: vectors)
    }

    private func unchanged(_ file: URL, size: Int64, modified: Double) throws -> Int? {
        var count: Int?
        try database.run("SELECT chunks FROM documents WHERE path=? AND size=? AND modified=?",
                         [.text(file.path), .int(size), .real(modified)]) {
            count = Int(sqlite3_column_int64($0, 0))
        }
        return count
    }

    private func store(_ prepared: PreparedDocument, root: URL) throws -> Bool {
        try database.transaction {
            if try unchanged(prepared.file, size: prepared.size, modified: prepared.modified) != nil {
                return false
            }
            try database.run("DELETE FROM documents WHERE path=?", [.text(prepared.file.path)])
            try database.run("INSERT INTO documents(path,size,modified,root,chunks) VALUES(?,?,?,?,?)", [
                .text(prepared.file.path), .int(prepared.size), .real(prepared.modified),
                .text(root.path), .int(Int64(prepared.chunks.count))
            ])
            var document: Int64 = 0
            try database.run("SELECT last_insert_rowid()") { document = sqlite3_column_int64($0, 0) }
            for (chunk, vector) in zip(prepared.chunks, prepared.vectors) {
                try database.run("INSERT INTO passages(document,page,text,vector) VALUES(?,?,?,?)", [
                    .int(document), .int(Int64(chunk.page)), .text(chunk.text), vector.map { .blob($0) } ?? .null
                ])
            }
            return true
        }
    }

    public func search(_ question: String, folder: URL? = nil, limit: Int = 6) throws -> [Passage] {
        let tokens = question.lowercased().split { !$0.isLetter && !$0.isNumber }
        let stopWords: Set<String> = ["what", "which", "where", "when", "how", "the", "a", "an", "of", "is", "in", "to", "and", "do", "for", "on", "are", "it", "with"]
        let terms = Array(Set(tokens.map(String.init)).subtracting(stopWords)).sorted()
        let root = folder?.standardizedFileURL.resolvingSymlinksInPath().path
        let scope = root.map { _ in " AND substr(documents.path, 1, length(?))=?" } ?? ""
        let rootBinding: [Database.Value] = root.map {
            let prefix = $0.hasSuffix("/") ? $0 : $0 + "/"
            return [.text(prefix), .text(prefix)]
        } ?? []
        return try database.snapshot {
            try retrieve(question: question, terms: terms, scope: scope, rootBinding: rootBinding, limit: limit)
        }
    }

    private func retrieve(
        question: String, terms: [String], scope: String, rootBinding: [Database.Value], limit: Int
    ) throws -> [Passage] {
        var lexical: [Int64] = []
        if !terms.isEmpty {
            let match = terms.prefix(35).map { "\"\($0)\"" }.joined(separator: " OR ")
            try database.run("""
                SELECT keywords.rowid FROM keywords
                JOIN passages ON passages.id=keywords.rowid
                JOIN documents ON documents.id=passages.document
                WHERE keywords MATCH ?\(scope) ORDER BY rank, keywords.rowid LIMIT 40
                """, [.text(match)] + rootBinding) {
                lexical.append(sqlite3_column_int64($0, 0))
            }
        }
        var semantic: [(id: Int64, score: Float)] = []
        if let query = embeddings.vector(question) {
            try database.run("""
                SELECT passages.id,vector FROM passages JOIN documents ON documents.id=passages.document
                WHERE vector IS NOT NULL\(scope)
                """, rootBinding) { row in
                guard let bytes = sqlite3_column_blob(row, 1),
                      let vector = Embeddings.decode(Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 1))))
                else { return }
                semantic.append((sqlite3_column_int64(row, 0), vDSP.dot(query, vector)))
            }
            semantic.sort { $0.score == $1.score ? $0.id < $1.id : $0.score > $1.score }
        }
        var fused: [Int64: Double] = [:]
        for ranking in [lexical, semantic.prefix(40).map(\.id)] {
            for (rank, id) in ranking.enumerated() {
                fused[id, default: 0] += 1 / Double(61 + rank)
            }
        }
        var results: [Passage] = []
        var pages: [String: Set<Int>] = [:]
        let ranking = fused.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        for (id, _) in ranking.prefix(80) {
            guard results.count < limit else { break }
            try database.run("""
                SELECT documents.path, passages.page, passages.text FROM passages
                JOIN documents ON documents.id=passages.document WHERE passages.id=?
                """, [.int(id)]) { row in
                let path = Database.text(row, 0)
                let page = Int(sqlite3_column_int64(row, 1))
                if pages[path, default: []].insert(page).inserted {
                    results.append(Passage(id: id, path: path, page: page, text: Database.text(row, 2)))
                }
            }
        }
        return results
    }

    private static func pdfs(in folder: URL, keys: Set<URLResourceKey>) throws -> [URL] {
        var directories = [folder]
        var files: [URL] = []
        while let directory = directories.popLast() {
            for entry in try FileManager.default.contentsOfDirectory(
                at: directory, includingPropertiesForKeys: Array(keys.union([.isDirectoryKey]))
            ) {
                let values = try entry.resourceValues(forKeys: keys.union([.isDirectoryKey]))
                guard values.isSymbolicLink != true else { continue }
                if values.isDirectory == true {
                    directories.append(entry)
                } else if values.isRegularFile == true && entry.pathExtension.lowercased() == "pdf" {
                    files.append(entry)
                }
            }
        }
        return files.sorted { $0.path < $1.path }
    }
}
