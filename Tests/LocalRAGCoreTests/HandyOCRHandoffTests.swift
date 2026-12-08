import CoreGraphics
import CoreText
import Foundation
import HandyOCRHandoff
import PDFKit
import Testing
@testable import LocalRAGCore

struct HandyOCRHandoffTests {
    @Test func indexesMarkedEmbeddedTextAheadOfCachedOCR() async throws {
        let bytes = NSMutableData()
        let consumer = try #require(CGDataConsumer(data: bytes as CFMutableData))
        var box = CGRect(x: 0, y: 0, width: 420, height: 300)
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, nil))
        let phrase = "Document quick create contacts."
        let font = CTFontCreateWithName("Helvetica" as CFString, 14, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(
            string: phrase, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]
        ))
        context.beginPDFPage(nil)
        context.textPosition = CGPoint(x: 40, y: 220)
        CTLineDraw(line, context)
        context.endPDFPage()
        context.closePDF()

        let document = try #require(PDFDocument(data: bytes as Data))
        document.documentAttributes = [PDFDocumentAttribute.keywordsAttribute: ["original-keyword"]]
        try HandyOCRRecord.write(to: document, pages: [1], version: "0.3.4")
        let data = try #require(document.dataRepresentation())
        let reopened = try #require(PDFDocument(data: data))
        #expect(HandyOCRRecord.pages(in: reopened) == [1])
        let keywords = reopened.documentAttributes?[PDFDocumentAttribute.keywordsAttribute] as? [String]
        #expect(keywords?.contains("original-keyword") == true)

        let destination = FileManager.default.temporaryDirectory.appending(path: "handoff-\(UUID()).pdf")
        defer { try? FileManager.default.removeItem(at: destination) }
        try data.write(to: destination)
        let result = try await Documents.extract(destination, savedOCR: [1: "Old cached OCR"], improveOCR: false) { _, _ in }
        #expect(result.chunks.map(\.text) == [phrase])
        #expect(result.ocr.isEmpty)
        #expect(Documents.textStatus(destination).handyOCR)
    }
}
