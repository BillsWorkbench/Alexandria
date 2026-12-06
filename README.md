# Alexandria

*Your personal research library.*

Private knowledge. Intelligent discovery.

Alexandria is a native macOS app for searching PDF text and asking questions with page-level sources. LocalRAG is the name of the Swift package and shared index. The macOS system model handles answer generation on-device. The app and CLI open NAS files read-only and write their shared index to `~/Library/Application Support/LocalRAG/index.sqlite`.

## Build and run

Requires macOS 26 or later and Swift 6.2 or later.

```sh
./Scripts/build-app.sh
open .build/Alexandria.app
```

Choose a folder or use the default `/Volumes/Data/RAG`. Select **Update Index**, then ask a question. The first index can take tens of minutes for hundreds of PDFs. Later updates reuse unchanged files. Select a source in the sidebar to view the cited PDF page and the retrieved excerpt. Text extraction uses the PDF text layer. Files without extractable text are listed under **View Indexing Issues**.

## CLI

```sh
swift build --product rag
.build/debug/rag index --limit 10
.build/debug/rag index
.build/debug/rag search 'What does the library say about bloodstone?'
.build/debug/rag ask 'How does the library describe bloodstone?'
```

Pass `--db /absolute/local/path.sqlite` before the command to use a separate validation index. Search displays excerpts even when answer generation is unavailable.
