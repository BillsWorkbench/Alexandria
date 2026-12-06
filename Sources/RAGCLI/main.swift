import Foundation
import LocalRAGCore

@main
struct CLI {
    static func main() async {
        do {
            var arguments = Array(CommandLine.arguments.dropFirst())
            if arguments.isEmpty || arguments.first == "--help" {
                print("""
                    Usage: rag [--db PATH] index [FOLDER] [--limit COUNT]
                           rag [--db PATH] search QUESTION
                           rag [--db PATH] ask QUESTION
                    Default folder: \(LibraryIndex.defaultFolder.path)
                    """)
                return
            }
            var database = LibraryIndex.defaultDatabase
            if arguments.first == "--db", arguments.count >= 3 {
                database = URL(fileURLWithPath: arguments[1])
                arguments.removeFirst(2)
            }
            let command = arguments.removeFirst()
            let index = try LibraryIndex(databaseURL: database)
            switch command {
            case "index":
                var limit: Int?
                if let position = arguments.firstIndex(of: "--limit") {
                    guard position + 1 < arguments.count, let count = Int(arguments[position + 1]), count > 0 else {
                        throw RAGError.message("--limit requires a positive integer")
                    }
                    limit = count
                    arguments.removeSubrange(position...position + 1)
                }
                guard arguments.count <= 1 else { throw RAGError.message("Specify one PDF folder") }
                let folder = arguments.first.map { URL(fileURLWithPath: $0) } ?? LibraryIndex.defaultFolder
                let report = try await index.index(folder: folder, limit: limit, progress: { done, total in
                    if done.isMultiple(of: 25) || done == total {
                        FileHandle.standardError.write(Data("Scanned \(done)/\(total) PDFs\n".utf8))
                    }
                })
                print(report.summary)
                for issue in report.issues { print(issue) }
            case "search", "ask":
                let query = arguments.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !query.isEmpty else { throw RAGError.message("Enter a question") }
                let passages = try await index.search(query)
                if command == "ask" {
                    do { print(try await Answers.generate(question: query, passages: passages)) }
                    catch {
                        printSources(passages, excerpts: true)
                        throw error
                    }
                }
                printSources(passages, excerpts: command == "search")
            default:
                throw RAGError.message("Unknown command. Run rag --help.")
            }
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func printSources(_ passages: [Passage], excerpts: Bool) {
        for (offset, passage) in passages.enumerated() {
            print("[\(offset + 1)] \(passage.filename), page \(passage.page) — \(passage.path)")
            if excerpts { print(passage.text) }
        }
    }
}
