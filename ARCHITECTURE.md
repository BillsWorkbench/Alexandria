# LocalRAG architecture

The CLI and SwiftUI app share a Swift package core. PDFKit extracts page text. Overlapping page chunks feed FTS5 and Natural Language embeddings. Accelerate ranks vectors by cosine similarity. Reciprocal rank fusion combines semantic and lexical rankings. Foundation Models receives retrieved excerpts with numbered source IDs. The interface displays the original document path and one-based PDF page for each source.

SQLite stores the index under Application Support. File path, size, and modification time identify unchanged files. Reindexing replaces a document atomically. A full scan reconciles removed documents.
