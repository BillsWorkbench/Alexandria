import Foundation
import NaturalLanguage
import PDFKit
import Accelerate

public struct Passage: Sendable, Identifiable {
    public let id: Int64
    public let path: String
    public let page: Int
    public let text: String

    public var filename: String { URL(fileURLWithPath: path).lastPathComponent }
}

struct ExtractedPassage: Sendable {
    let page: Int
    let text: String
}

enum Documents {
    static func extract(_ url: URL) throws -> [ExtractedPassage] {
        guard let document = PDFDocument(data: try Data(contentsOf: url)), !document.isLocked else {
            throw RAGError.message("PDF could not be opened")
        }
        return (0..<document.pageCount).flatMap { index -> [ExtractedPassage] in
            let words = (document.page(at: index)?.string ?? "").split(whereSeparator: \.isWhitespace)
            return stride(from: 0, to: words.count, by: 150).compactMap { start in
                guard start == 0 || start + 30 < words.count else { return nil }
                return ExtractedPassage(
                    page: index + 1,
                    text: words[start..<min(start + 180, words.count)].joined(separator: " ")
                )
            }
        }
    }
}

final class Embeddings {
    private let model = NLEmbedding.sentenceEmbedding(for: .english)
    private static let dimension = 512

    func vector(_ text: String) -> [Float]? {
        guard let raw = model?.vector(for: text), raw.count == Self.dimension else { return nil }
        let vector = raw.map(Float.init)
        let length = sqrt(vDSP.dot(vector, vector))
        guard length.isFinite, length > 0 else { return nil }
        return vDSP.divide(vector, length)
    }

    static func decode(_ data: Data) -> [Float]? {
        guard data.count == dimension * MemoryLayout<Float>.stride else { return nil }
        var vector = Array(repeating: Float.zero, count: dimension)
        _ = vector.withUnsafeMutableBytes { data.copyBytes(to: $0) }
        return vector
    }

    static func encode(_ vector: [Float]) -> Data { vector.withUnsafeBytes { Data($0) } }
}

public enum RAGError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let message): message }
    }
}
