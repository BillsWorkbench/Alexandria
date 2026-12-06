# LocalRAG milestones

- [x] Compile and run the 10-PDF CLI proof of concept
- [x] Verify SQLite persistence, file removal, FTS cleanup, and page citations
- [x] Build Alexandria and verify native indexing, on-device generation, and source navigation
- [x] Verify PDFKit text extraction against all 490 NAS documents
- [x] Finish and validate the full 490-document hybrid index
- [ ] Apply the supplied app icon when the image is available
- [ ] Add App Intents and Siri integration in a later milestone

## Validation

The 10-PDF NAS run indexed 1,469 passages with 512-dimensional vectors. A separate process detected all ten documents as unchanged. A one-PDF removal test left zero document, passage, and matching FTS rows and passed SQLite integrity checking.

Alexandria indexed a one-PDF test folder, generated an answer on-device, and opened its cited page. Foundation Models returned ModelManagerServices error 1008 for both the CLI and a minimal prompt in the restricted command session. Generation succeeded from the native desktop app.

The full PDFKit validation found extractable text in all 490 PDFs across 22,662 pages. CoreGraphics emitted a PDF warning during the scan. The scanner reported zero unreadable or textless documents.

The full hybrid index stored 490 documents and 107,787 passages, each with a 512-dimensional vector. SQLite integrity, foreign-key, and FTS5 external-content integrity checks passed. Two full-index searches returned filename and page citations, and a second indexing run reused all 490 documents with zero issues.
