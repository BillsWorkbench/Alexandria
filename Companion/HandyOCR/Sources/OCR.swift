import AppKit
import CoreText
import PDFKit
import Vision

struct OCRLine: Sendable {
    let text: String
    let bounds: CGRect
}

struct OCRPage: Sendable {
    let transcript: String
    let lines: [OCRLine]
}

struct OCRFailure: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum OCR {
    private static let sentenceTokens = try! NSRegularExpression(
        pattern: #"[\p{L}\p{M}]+(?:['’][\p{L}\p{M}]+)*|[.!?]+(?=\s|$)|\r\n|[\r\n]"#
    )
    private static let uppercaseTerms: Set<String> = [
        "AI", "API", "CAD", "CPU", "DPI", "GPU", "HTML", "HTTP", "HTTPS",
        "ID", "ISBN", "OCR", "PDF", "PNG", "RAM", "SQL", "UI", "URL", "USB", "UUID"
    ]

    static func sentenceCase(_ text: String) -> String {
        let result = NSMutableString(string: text)
        let matches = sentenceTokens.matches(in: text, range: NSRange(text.startIndex..., in: text))
        var sentenceStart = true
        var offset = 0
        for match in matches {
            guard let range = Range(match.range, in: text), let first = text[range].first else { continue }
            let token = String(text[range])
            guard first.isLetter else {
                sentenceStart = true
                continue
            }
            let lower = token.lowercased()
            let upper = token.uppercased()
            let replacement: String
            if lower == "i" || lower.hasPrefix("i'") || lower.hasPrefix("i’") {
                replacement = "I" + lower.dropFirst()
            } else if uppercaseTerms.contains(upper) {
                replacement = upper
            } else if sentenceStart {
                replacement = lower.prefix(1).uppercased() + lower.dropFirst()
            } else {
                replacement = lower
            }
            result.replaceCharacters(in: NSRange(location: match.range.location + offset,
                                                 length: match.range.length), with: replacement)
            offset += replacement.utf16.count - match.range.length
            sentenceStart = false
        }
        return result as String
    }

    static func document(from data: Data) throws -> PDFDocument {
        guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else {
            throw OCRFailure(message: "The PDF is locked, empty, or unreadable.")
        }
        return pdf
    }

    static func recognize(
        _ data: Data, progress: @Sendable (Int, Int) async -> Void
    ) async throws -> [Int: OCRPage] {
        let pdf = try document(from: data)
        var pages: [Int: OCRPage] = [:]
        var failed: [Int] = []
        var lastError: String?
        for index in 0..<pdf.pageCount {
            try Task.checkCancellation()
            do {
                guard let page = pdf.page(at: index) else {
                    throw OCRFailure(message: "Missing PDF page.")
                }
                let image = try render(page)
                // Alexandria's Improve OCR uses this request and its default options.
                let results = try await RecognizeDocumentsRequest().perform(on: image)
                let transcript = results.map { $0.document.text.transcript }.joined(separator: "\n")
                if transcript.contains(where: { !$0.isWhitespace }) {
                    let lines = results.flatMap { result in
                        result.document.text.lines.map { line in
                            OCRLine(text: sentenceCase(line.transcript), bounds: line.boundingBox.cgRect)
                        }
                    }
                    pages[index] = OCRPage(transcript: sentenceCase(transcript), lines: lines)
                }
            } catch {
                try Task.checkCancellation()
                failed.append(index + 1)
                lastError = error.localizedDescription
            }
            await progress(index + 1, pdf.pageCount)
        }
        if pages.isEmpty, !failed.isEmpty {
            let numbers = failed.map(String.init).joined(separator: ", ")
            throw OCRFailure(message: "Recognition failed on page(s) \(numbers). \(lastError ?? "")")
        }
        return pages
    }

    // Keep Alexandria's 250 DPI target and 3,200-pixel ceiling for recognition.
    static func render(_ page: PDFPage, dpi: CGFloat = 250, limit: CGFloat = 3200) throws -> CGImage {
        let bounds = page.bounds(for: .cropBox)
        let scale = min(dpi / 72, limit / max(bounds.width, bounds.height))
        let rotated = page.rotation % 180 != 0
        let width = ceil((rotated ? bounds.height : bounds.width) * scale)
        let height = ceil((rotated ? bounds.width : bounds.height) * scale)
        guard width.isFinite, height.isFinite, width > 0, height > 0,
              let source = page.pageRef,
              let context = CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
            throw OCRFailure(message: "The PDF page could not be rendered.")
        }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(area)
        context.concatenate(source.getDrawingTransform(.cropBox, rect: area, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(source)
        guard let image = context.makeImage() else {
            throw OCRFailure(message: "The page image could not be created.")
        }
        return image
    }

    static func save(_ pages: [Int: OCRPage], original: Data, to url: URL) throws -> (Data, URL) {
        let destination = url.resolvingSymlinksInPath()
        guard try destination.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
            throw OCRFailure(message: "Save OCR on a local copy of this PDF.")
        }
        let pdf = try document(from: original)
        guard !pdf.isEncrypted else {
            throw OCRFailure(message: "Saving changes to an encrypted PDF is unsupported.")
        }
        let completedPages = HandyOCRRecord.pages(in: pdf).union(pages.keys.map { $0 + 1 })
        for index in pages.keys.sorted() {
            guard let result = pages[index], let page = pdf.page(at: index) else {
                throw OCRFailure(message: "A page is missing from the OCR results.")
            }
            let replacement = try searchablePage(page, result: result)
            pdf.removePage(at: index)
            pdf.insert(replacement, at: index)
        }
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.3.4"
        try HandyOCRRecord.write(to: pdf, pages: completedPages, version: version)
        guard let output = pdf.dataRepresentation() else {
            throw OCRFailure(message: "The searchable PDF could not be written.")
        }
        let checked = try document(from: output)
        guard checked.pageCount == pdf.pageCount, HandyOCRRecord.pages(in: checked) == completedPages,
              pages.keys.allSatisfy({ index in
            checked.page(at: index)?.string?.contains(where: { !$0.isWhitespace }) == true
        }) else {
            throw OCRFailure(message: "The saved PDF did not pass the text-layer check.")
        }

        let current = try Data(contentsOf: url)
        guard current == original else {
            throw OCRFailure(message: "This PDF changed on disk. Reopen it before saving.")
        }
        let backup = url.deletingLastPathComponent()
            .appendingPathComponent(url.lastPathComponent + ".original-" + UUID().uuidString.prefix(8) + ".backup")
        try original.write(to: backup, options: .withoutOverwriting)
        try output.write(to: url, options: .atomic)
        return (output, backup)
    }

    private static func searchablePage(_ page: PDFPage, result: OCRPage) throws -> PDFPage {
        let bounds = page.bounds(for: .cropBox)
        let rotated = page.rotation % 180 != 0
        var area = CGRect(x: 0, y: 0, width: rotated ? bounds.height : bounds.width,
                          height: rotated ? bounds.width : bounds.height)
        let bytes = NSMutableData()
        guard let consumer = CGDataConsumer(data: bytes as CFMutableData),
              let context = CGContext(consumer: consumer, mediaBox: &area, nil),
              let source = page.pageRef else {
            throw OCRFailure(message: "The searchable page could not be created.")
        }
        context.beginPDFPage(nil)
        context.saveGState()
        context.clip(to: area)
        if page.string?.contains(where: { !$0.isWhitespace }) == true || !page.annotations.isEmpty {
            // Flatten the artwork to remove stale searchable text. PDFKit also draws annotations.
            let scale = min(300.0 / 72, 4000 / max(area.width, area.height))
            let image = page.thumbnail(of: CGSize(width: area.width * scale, height: area.height * scale),
                                       for: .cropBox)
            var rect = CGRect(origin: .zero, size: image.size)
            guard let artwork = image.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
                throw OCRFailure(message: "The original page artwork could not be rendered.")
            }
            context.draw(artwork, in: area)
        } else {
            context.concatenate(source.getDrawingTransform(.cropBox, rect: area, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(source)
        }
        context.restoreGState()
        let lines = result.lines.isEmpty
            ? [OCRLine(text: result.transcript, bounds: CGRect(x: 0.05, y: 0.85, width: 0.9, height: 0.04))]
            : result.lines
        for line in lines {
            let bounds = CGRect(x: line.bounds.minX * area.width, y: line.bounds.minY * area.height,
                                width: line.bounds.width * area.width, height: line.bounds.height * area.height)
            guard bounds.width > 0, bounds.height > 0, !line.text.isEmpty else { continue }
            let font = CTFontCreateWithName("Helvetica" as CFString, max(1, bounds.height * 0.85), nil)
            let attrs = [NSAttributedString.Key(kCTFontAttributeName as String): font]
            let text = CTLineCreateWithAttributedString(NSAttributedString(string: line.text, attributes: attrs))
            let width = CTLineGetTypographicBounds(text, nil, nil, nil)
            guard width > 0 else { continue }
            context.saveGState()
            context.translateBy(x: bounds.minX, y: bounds.minY + bounds.height * 0.14)
            context.scaleBy(x: bounds.width / width, y: 1)
            context.textMatrix = .identity
            context.textPosition = .zero
            context.setTextDrawingMode(.invisible)
            CTLineDraw(text, context)
            context.restoreGState()
        }
        context.endPDFPage()
        context.closePDF()
        guard let result = PDFDocument(data: bytes as Data)?.page(at: 0) else {
            throw OCRFailure(message: "The searchable page could not be reopened.")
        }
        return result
    }
}
