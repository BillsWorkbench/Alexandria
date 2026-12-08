import AppKit
import Foundation
import HandyOCRHandoff
import Vision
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
    static func textStatus(_ url: URL) -> (searchable: Bool?, handyOCR: Bool) {
        autoreleasepool {
            guard let document = PDFDocument(url: url), !document.isLocked, document.pageCount > 0 else {
                return (nil, false)
            }
            let marked = HandyOCRRecord.pages(in: document)
            var searchable = false
            for number in 1...document.pageCount {
                if document.page(at: number - 1)?.string?.contains(where: { !$0.isWhitespace }) == true {
                    searchable = true
                    if marked.contains(number) { return (true, true) }
                }
            }
            return (searchable, false)
        }
    }

    static func extract(
        _ url: URL, savedOCR: [Int: String], improveOCR: Bool,
        progress: (Int, Int) -> Void
    ) async throws -> (chunks: [ExtractedPassage], ocr: [Int: String], failures: [Int]) {
        guard let document = PDFDocument(data: try Data(contentsOf: url)), !document.isLocked else {
            throw RAGError.message("PDF could not be opened")
        }
        let handyOCRPages = HandyOCRRecord.pages(in: document)
        var ocr = savedOCR
        var failures: [Int] = []
        var recognized = 0
        var chunks: [ExtractedPassage] = []
        for index in 0..<document.pageCount {
            try Task.checkCancellation()
            let number = index + 1
            guard let page = document.page(at: index) else {
                throw RAGError.message("PDF page \(number) could not be opened")
            }
            let embedded = page.string ?? ""
            let hasEmbedded = embedded.contains { !$0.isWhitespace }
            let useHandyOCR = handyOCRPages.contains(number) && hasEmbedded && !improveOCR
            if useHandyOCR { ocr.removeValue(forKey: number) }
            if improveOCR || (!handyOCRPages.isEmpty && !hasEmbedded && ocr[number] == nil) {
                do {
                    let image = try render(page)
                    let results = try await RecognizeDocumentsRequest().perform(on: image)
                    let text = results.map { $0.document.text.transcript }.joined(separator: "\n")
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        ocr[number] = text
                        recognized += 1
                    } else if !embedded.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        failures.append(number)
                    }
                } catch {
                    try Task.checkCancellation()
                    failures.append(number)
                }
                progress(number, document.pageCount)
            }
            let words = (ocr[number] ?? embedded).split(whereSeparator: \.isWhitespace)
            for start in stride(from: 0, to: words.count, by: 150) where start == 0 || start + 30 < words.count {
                chunks.append(ExtractedPassage(
                    page: number, text: words[start..<min(start + 180, words.count)].joined(separator: " ")
                ))
            }
        }
        if improveOCR && recognized == 0 {
            throw RAGError.message("OCR recovered no text on \(document.pageCount) pages")
        }
        return (chunks, ocr, failures)
    }

    private static func render(_ page: PDFPage) throws -> CGImage {
        let bounds = page.bounds(for: .cropBox)
        let scale = min(250.0 / 72, 3200 / max(bounds.width, bounds.height))
        let rotated = page.rotation % 180 != 0
        let width = ceil((rotated ? bounds.height : bounds.width) * scale)
        let height = ceil((rotated ? bounds.width : bounds.height) * scale)
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              let source = page.pageRef,
              let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw RAGError.message("PDF page could not be rendered")
        }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(area)
        context.concatenate(source.getDrawingTransform(.cropBox, rect: area, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(source)
        guard let image = context.makeImage() else { throw RAGError.message("PDF page image is unavailable") }
        return image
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
