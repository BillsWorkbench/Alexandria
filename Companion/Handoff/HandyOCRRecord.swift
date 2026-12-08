import Foundation
import PDFKit

public enum HandyOCRRecord {
    private static let prefix = "HandyOCR-v1:"
    private struct Record: Codable {
        let version: String
        let pageCount: Int
        let pages: [Int]
    }

    private static func keywords(_ document: PDFDocument) -> [String] {
        let value = document.documentAttributes?[PDFDocumentAttribute.keywordsAttribute]
        if let keywords = value as? [String] { return keywords }
        return (value as? String).map { [$0] } ?? []
    }

    public static func pages(in document: PDFDocument) -> Set<Int> {
        for keyword in keywords(document).reversed() where keyword.hasPrefix(prefix) {
            guard let bytes = Data(base64Encoded: String(keyword.dropFirst(prefix.count))),
                  let record = try? JSONDecoder().decode(Record.self, from: bytes),
                  record.pageCount > 0, record.pageCount == document.pageCount, !record.version.isEmpty,
                  record.pages.allSatisfy({ (1...record.pageCount).contains($0) }) else { continue }
            return Set(record.pages)
        }
        return []
    }

    public static func write(to document: PDFDocument, pages: Set<Int>, version: String) throws {
        let record = Record(version: version, pageCount: document.pageCount, pages: pages.sorted())
        let keyword = prefix + (try JSONEncoder().encode(record)).base64EncodedString()
        var attributes = document.documentAttributes ?? [:]
        attributes[PDFDocumentAttribute.keywordsAttribute] =
            keywords(document).filter { !$0.hasPrefix(prefix) } + [keyword]
        document.documentAttributes = attributes
    }
}
