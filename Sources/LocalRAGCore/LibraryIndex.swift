import Accelerate
import CSQLite
import Foundation
import Darwin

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

public enum IndexMode: Sendable {
    case changed, missing, reindex, improveOCR
}

public struct LibraryBook: Identifiable, Sendable {
    public let url: URL
    public let indexed: Bool
    public let hasSearchableText: Bool?
    public let improvedOCR: Bool
    public let handyOCR: Bool
    public var id: URL { url }
}

public actor LibraryIndex {
    public static let defaultFolder = URL(fileURLWithPath: "/Volumes/Data/RAG", isDirectory: true)

    public static var defaultDatabase: URL {
        URL.applicationSupportDirectory.appending(path: "LocalRAG/index.sqlite")
    }

    private let database: Database
    private let embeddings = Embeddings()
    private var indexing = false
    private static let fileKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey
    ]

    public func books(in folder: URL) async throws -> (root: URL, books: [LibraryBook]) {
        let root = Self.canonicalURL(folder)
        let prefix = Self.folderPrefix(root)
        var indexed: [String: Bool] = [:]
        try database.run("""
            SELECT path, EXISTS(SELECT 1 FROM ocr_pages WHERE document=documents.id)
            FROM documents WHERE substr(path, 1, length(?))=?
            """, [.text(prefix), .text(prefix)]) {
                indexed[Database.text($0, 0)] = sqlite3_column_int($0, 1) != 0
            }
        return (root, try await Self.scanBooks(in: root, indexed: indexed))
    }

    @concurrent
    private static func scanBooks(in root: URL, indexed: [String: Bool]) async throws -> [LibraryBook] {
        try pdfs(in: root, keys: fileKeys).map { file in
            try Task.checkCancellation()
            let improved = indexed[file.path]
            let status = Documents.textStatus(file)
            return LibraryBook(url: file, indexed: improved != nil,
                               hasSearchableText: improved == nil ? status.searchable : true,
                               improvedOCR: improved == true || status.handyOCR, handyOCR: status.handyOCR)
        }
    }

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
        let ocr: [Int: String]
        let failures: [Int]
    }

    public func index(
        folder: URL, limit: Int? = nil, mode: IndexMode = .changed, selection: Set<URL>? = nil,
        pageProgress: @escaping @Sendable (URL, Int, Int) -> Void = { _, _, _ in },
        progress: @Sendable (Int, Int) -> Void = { _, _ in }
    ) async throws -> IndexReport {
        guard !indexing else { throw RAGError.message("An index update is already running") }
        indexing = true
        defer { indexing = false }
        let root = Self.canonicalURL(folder)
        let keys = Self.fileKeys
        let files: [URL]
        if let selection {
            let prefix = Self.folderPrefix(root)
            files = Set(selection.map(Self.canonicalURL))
                .filter { $0.path.hasPrefix(prefix) && $0.pathExtension.lowercased() == "pdf" }
                .sorted { $0.path < $1.path }
        } else {
            files = try Self.pdfs(in: root, keys: keys)
        }
        let selected = Array(files.prefix(max(0, limit ?? files.count)))
        var report = IndexReport()
        var completed = 0
        let batchSize = mode == .improveOCR ? 1 : 8
        for start in stride(from: 0, to: selected.count, by: batchSize) {
            try Task.checkCancellation()
            try await withThrowingTaskGroup(of: (URL, Result<PreparedDocument, Error>).self) { group in
                for file in selected[start..<min(start + batchSize, selected.count)] {
                    do {
                        let metadata = try file.resourceValues(forKeys: keys)
                        guard metadata.isRegularFile == true, let size = metadata.fileSize,
                              let modified = metadata.contentModificationDate else {
                            throw RAGError.message("File metadata is unavailable")
                        }
                        let timestamp = modified.timeIntervalSince1970
                        let existing = try existingCount(file, size: Int64(size), modified: timestamp, mode: mode)
                        if let existing {
                            report.unchanged += 1
                            report.passages += existing
                        } else {
                            let saved = try savedOCR(for: file, size: Int64(size), modified: timestamp)
                            group.addTask {
                                do {
                                    let prepared = try await Self.prepare(
                                        file, size: Int64(size), modified: timestamp, savedOCR: saved,
                                        improveOCR: mode == .improveOCR
                                    ) { page, total in pageProgress(file, page, total) }
                                    return (file, .success(prepared))
                                } catch {
                                    return (file, .failure(error))
                                }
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
                        let wasStored = try store(document, root: root, mode: mode)
                        if !document.failures.isEmpty {
                            let pages = document.failures.map(String.init).joined(separator: ", ")
                            report.issues.append("\(file.lastPathComponent): OCR failed on PDF pages \(pages). Used available page text.")
                        }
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
        if limit == nil, selection == nil, mode == .changed {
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

    private static func prepare(
        _ file: URL, size: Int64, modified: Double, savedOCR: [Int: String],
        improveOCR: Bool, progress: (Int, Int) -> Void
    ) async throws -> PreparedDocument {
        let result = try await Documents.extract(file, savedOCR: savedOCR, improveOCR: improveOCR, progress: progress)
        guard !result.chunks.isEmpty else { throw RAGError.message("No extractable text") }
        let embeddings = Embeddings()
        let vectors = try result.chunks.map { chunk in
            try Task.checkCancellation()
            return embeddings.vector(chunk.text).map(Embeddings.encode)
        }
        let metadata = try URL(fileURLWithPath: file.path).resourceValues(forKeys: fileKeys)
        guard metadata.fileSize.map(Int64.init) == size,
              metadata.contentModificationDate?.timeIntervalSince1970 == modified else {
            throw RAGError.message("PDF changed during indexing. Retry the operation.")
        }
        return PreparedDocument(file: file, size: size, modified: modified, chunks: result.chunks,
                                vectors: vectors, ocr: result.ocr, failures: result.failures)
    }

    private func existingCount(_ file: URL, size: Int64, modified: Double, mode: IndexMode) throws -> Int? {
        var count: Int?
        switch mode {
        case .missing:
            try database.run("SELECT chunks, size, modified FROM documents WHERE path=?", [.text(file.path)]) {
                let unchanged = sqlite3_column_int64($0, 1) == size && sqlite3_column_double($0, 2) == modified
                if unchanged || !Documents.textStatus(file).handyOCR {
                    count = Int(sqlite3_column_int64($0, 0))
                }
            }
        case .changed:
            try database.run("SELECT chunks FROM documents WHERE path=? AND size=? AND modified=?",
                             [.text(file.path), .int(size), .real(modified)]) {
                count = Int(sqlite3_column_int64($0, 0))
            }
        case .reindex, .improveOCR:
            break
        }
        return count
    }

    private func savedOCR(for file: URL, size: Int64, modified: Double) throws -> [Int: String] {
        var pages: [Int: String] = [:]
        try database.run("""
            SELECT ocr_pages.page, ocr_pages.text FROM ocr_pages
            JOIN documents ON documents.id=ocr_pages.document
            WHERE documents.path=? AND documents.size=? AND documents.modified=?
            """, [.text(file.path), .int(size), .real(modified)]) {
                pages[Int(sqlite3_column_int64($0, 0))] = Database.text($0, 1)
            }
        return pages
    }

    private func store(_ prepared: PreparedDocument, root: URL, mode: IndexMode) throws -> Bool {
        try database.transaction {
            if try existingCount(prepared.file, size: prepared.size, modified: prepared.modified, mode: mode) != nil {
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
            for (page, text) in prepared.ocr {
                try database.run("INSERT INTO ocr_pages(document,page,text) VALUES(?,?,?)", [
                    .int(document), .int(Int64(page)), .text(text)
                ])
            }
            return true
        }
    }

    public static func importIndex(from source: URL, for folder: URL) async throws -> URL {
        let sourceDatabase = try Database(url: source, readOnly: true)
        let prefix = folderPrefix(folder)
        var found = false
        try sourceDatabase.run("""
            SELECT 1 FROM documents WHERE substr(path, 1, length(?))=? LIMIT 1
            """, [.text(prefix), .text(prefix)]) { _ in found = true }
        guard found else { throw RAGError.message("This index contains no PDFs from the selected folder.") }
        let directory = defaultDatabase.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appending(path: "imported-\(UUID().uuidString).sqlite")
        do {
            try sourceDatabase.run("VACUUM INTO ?", [.text(destination.path)])
            return destination
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    public func documentCount(in folder: URL) throws -> Int {
        let prefix = Self.folderPrefix(folder)
        var count = 0
        try database.run("SELECT count(*) FROM documents WHERE substr(path, 1, length(?))=?",
                         [.text(prefix), .text(prefix)]) { count = Int(sqlite3_column_int64($0, 0)) }
        return count
    }

    private static func canonicalURL(_ url: URL) -> URL {
        guard let path = url.path.withCString({ realpath($0, nil) }) else { return url.standardizedFileURL }
        defer { free(path) }
        return URL(fileURLWithPath: String(cString: path))
    }

    private static func folderPrefix(_ folder: URL) -> String {
        let root = Self.canonicalURL(folder).path
        return root.hasSuffix("/") ? root : root + "/"
    }

    public func search(_ question: String, folder: URL? = nil, limit: Int = 6) throws -> [Passage] {
        let tokens = question.lowercased().split { !$0.isLetter && !$0.isNumber }
        let stopWords: Set<String> = ["what", "which", "where", "when", "how", "the", "a", "an", "of", "is", "in", "to", "and", "do", "for", "on", "are", "it", "with"]
        let terms = Array(Set(tokens.map(String.init)).subtracting(stopWords)).sorted()
        let fortNames = ["fort paiute", "fort piute", "paiute fort", "piute fort"]
        let normalizedQuestion = tokens.joined(separator: " ")
        let namedPhrases = fortNames.contains { (" " + normalizedQuestion + " ").contains(" " + $0 + " ") }
            ? fortNames : []
        let prefix = folder.map(Self.folderPrefix)
        let scope = prefix.map { _ in " AND substr(documents.path, 1, length(?))=?" } ?? ""
        let rootBinding: [Database.Value] = prefix.map { [.text($0), .text($0)] } ?? []
        return try database.snapshot {
            let suggestions = try spellingSuggestions(for: terms)
            return try retrieve(question: question, terms: terms, suggestions: suggestions, namedPhrases: namedPhrases,
                                scope: scope, rootBinding: rootBinding, limit: limit)
        }
    }

    private func spellingSuggestions(for terms: [String]) throws -> [String] {
        var suggestions: [String] = []
        for term in terms.filter({ (4...24).contains($0.count) && $0.allSatisfy(\.isLetter) }).prefix(12) {
            var exact = false
            try database.run("SELECT 1 FROM keyword_vocabulary WHERE term=?", [.text(term)]) { _ in exact = true }
            guard !exact, let first = term.first else { continue }

            var closest: (word: String, distance: Int, frequency: Int)?
            let maximumDistance = term.count >= 8 ? 2 : 1
            let prefix = String(first)
            try database.run("""
                SELECT term, doc FROM keyword_vocabulary
                WHERE term >= ? AND term < ? AND doc >= 2 AND length(term) BETWEEN ? AND ?
                """, [
                    .text(prefix), .text(prefix + "\u{10FFFF}"),
                    .int(Int64(term.count - maximumDistance)), .int(Int64(term.count + maximumDistance))
                ]) { row in
                    let word = Database.text(row, 0)
                    let distance = Self.spellingDistance(term, word)
                    guard distance <= maximumDistance else { return }
                    let frequency = Int(sqlite3_column_int64(row, 1))
                    if let current = closest,
                       current.distance < distance || (current.distance == distance && current.frequency >= frequency) {
                        return
                    }
                    closest = (word, distance, frequency)
                }
            if let closest { suggestions.append(closest.word) }
        }
        return suggestions
    }

    private static func spellingDistance(_ lhs: String, _ rhs: String) -> Int {
        let left = Array(lhs)
        let right = Array(rhs)
        var previous = Array(0...right.count)
        var twoRowsBack = previous
        for (i, a) in left.enumerated() {
            var current = [i + 1]
            for (j, b) in right.enumerated() {
                var distance = min(current[j] + 1, previous[j + 1] + 1, previous[j] + (a == b ? 0 : 1))
                if i > 0, j > 0, a == right[j - 1], b == left[i - 1] {
                    distance = min(distance, twoRowsBack[j - 1] + 1)
                }
                current.append(distance)
            }
            twoRowsBack = previous
            previous = current
        }
        return previous[right.count]
    }

    private func keywordMatches(_ match: String, scope: String, bindings: [Database.Value]) throws -> [Int64] {
        var matches: [Int64] = []
        try database.run("""
            SELECT keywords.rowid FROM keywords
            JOIN passages ON passages.id=keywords.rowid
            JOIN documents ON documents.id=passages.document
            WHERE keywords MATCH ?\(scope) ORDER BY rank, keywords.rowid LIMIT 40
            """, [.text(match)] + bindings) {
            matches.append(sqlite3_column_int64($0, 0))
        }
        return matches
    }

    private func retrieve(
        question: String, terms: [String], suggestions: [String], namedPhrases: [String],
        scope: String, rootBinding: [Database.Value], limit: Int
    ) throws -> [Passage] {
        var lexical: [Int64] = []
        if !terms.isEmpty {
            let expandedTerms = terms + Set(suggestions).subtracting(terms).sorted()
            let match = expandedTerms.prefix(35).map { "\"\($0)\"" }.joined(separator: " OR ")
            lexical = try keywordMatches(match, scope: scope, bindings: rootBinding)
        }

        var namedMatches: [Int64] = []
        if !namedPhrases.isEmpty {
            let phrases = namedPhrases.map { "\"\($0)\"" }.joined(separator: " OR ")
            let nameWords = Set(namedPhrases.flatMap { $0.split(separator: " ").map(String.init) })
            let details = terms.filter { !nameWords.contains($0) }.prefix(35)
                .map { "\"\($0)\"" }.joined(separator: " OR ")
            if !details.isEmpty {
                namedMatches = try keywordMatches("(\(phrases)) AND (\(details))", scope: scope, bindings: rootBinding)
            }
            let alreadyMatched = Set(namedMatches)
            namedMatches += try keywordMatches(phrases, scope: scope, bindings: rootBinding)
                .filter { !alreadyMatched.contains($0) }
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
        for (rank, id) in lexical.enumerated() {
            fused[id, default: 0] += 2 / Double(61 + rank)
        }
        for (rank, result) in semantic.prefix(40).enumerated() {
            fused[result.id, default: 0] += 1 / Double(61 + rank)
        }
        var results: [Passage] = []
        var pages: [String: Set<Int>] = [:]
        let prioritized = Set(namedMatches)
        let ranking = fused.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        let candidates = namedMatches + ranking.map(\.key).filter { !prioritized.contains($0) }
        for id in candidates {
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
