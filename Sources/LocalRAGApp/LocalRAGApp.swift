import AppKit
import PDFKit
import SwiftUI
import LocalRAGCore

@main
struct LocalRAGApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        WindowGroup("Alexandria") { LibraryView() }
            .defaultSize(width: 940, height: 660)
    }
}

private final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        if let url = Bundle.main.url(forResource: "Alexandria", withExtension: "icns"),
           let icon = NSImage(contentsOf: url) {
            NSApp.applicationIconImage = icon
        }
    }
}

private enum Palette {
    static let navy = Color(red: 20.0 / 255, green: 43.0 / 255, blue: 62.0 / 255)
    static let gold = Color(red: 214.0 / 255, green: 183.0 / 255, blue: 120.0 / 255)
    static let ivory = Color(red: 245.0 / 255, green: 240.0 / 255, blue: 230.0 / 255)
}

private struct LibraryView: View {
    @State private var folder = LibraryIndex.defaultFolder
    @State private var query = ""
    @State private var conversation: [Turn] = []

    private struct Turn: Identifiable {
        let id = UUID()
        let question: String
        let answer: String
        let sources: [Passage]
    }
    @State private var passages: [Passage] = []
    @State private var selected: Int64?
    @State private var status = ""
    @State private var busy = false
    @State private var pickingFolder = false
    @State private var pickingIndex = false
    @AppStorage("activeIndexPath") private var activeIndexPath = ""
    @State private var index: LibraryIndex?
    @State private var issues: [String] = []
    @State private var showingIssues = false
    @State private var showingBooks = false
    @State private var indexTask: Task<Void, Never>?
    @State private var indexRunID: UUID?
    @State private var bookRevision = 0

    var body: some View {
        HSplitView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(alignment: .leading, spacing: 7) {
                    Text("ALEXANDRIA")
                        .font(.system(.title2, design: .serif).weight(.semibold))
                        .tracking(3)
                        .foregroundStyle(Palette.gold)
                        .accessibilityAddTraits(.isHeader)
                    Text("Your personal research library.").font(.system(.callout, design: .serif).italic())
                    Text("Private knowledge. Intelligent discovery.")
                        .font(.caption)
                        .foregroundStyle(Palette.ivory.opacity(0.75))
                }
                .padding(.bottom, 8)
                Text(folder.path)
                    .font(.caption)
                    .foregroundStyle(Palette.ivory.opacity(0.75))
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .help(folder.path)
                    .textSelection(.enabled)
                Button("Choose Folder…") { pickingFolder = true }
                    .disabled(busy)
                Button("Browse Books…") { showingBooks = true }
                    .disabled(busy)
                Button("Update Index") { buildIndex() }
                    .disabled(busy)
                Button("Import Index…") { pickingIndex = true }
                    .disabled(busy)
                if busy { ProgressView().controlSize(.small) }
                Text(status).font(.callout).foregroundStyle(Palette.ivory.opacity(0.8)).textSelection(.enabled)
                if !issues.isEmpty {
                    Button("View Indexing Issues") { showingIssues = true }
                }
                Rectangle().fill(Palette.gold.opacity(0.35)).frame(height: 1)
                    .accessibilityHidden(true)
                List(selection: $selected) {
                    ForEach(Array(passages.enumerated()), id: \.element.id) { offset, passage in
                        VStack(alignment: .leading, spacing: 5) {
                            Text("[\(offset + 1)] \(passage.filename)").font(.callout)
                            Text("Page \(passage.page)").font(.caption).foregroundStyle(Palette.ivory.opacity(0.78))
                        }
                        .padding(.vertical, 4)
                        .listRowBackground(selected == passage.id ? Palette.gold.opacity(0.22) : Color.clear)
                        .tag(passage.id)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .tint(Palette.gold)
            }
            .padding(22)
            .frame(minWidth: 250, idealWidth: 285, maxWidth: 340)
            .foregroundStyle(Palette.ivory)
            .background(Palette.navy)
            .environment(\.colorScheme, .dark)
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    TextField(conversation.isEmpty ? "Ask a question about your PDFs" : "Ask a follow-up question", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(ask)
                    Button("Ask", action: ask)
                        .buttonStyle(.borderedProminent)
                        .tint(Palette.navy)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !conversation.isEmpty {
                    Button("New Conversation", action: clearConversation)
                        .disabled(busy)
                    ScrollViewReader { proxy in
                        ScrollView {
                            VStack(alignment: .leading, spacing: 20) {
                                ForEach(conversation) { turn in
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(turn.question).font(.headline)
                                        Text(turn.answer)
                                            .font(.system(.body, design: .serif))
                                            .lineSpacing(5)
                                        if !turn.sources.isEmpty {
                                            Button("Show Sources (\(turn.sources.count))") {
                                                selected = nil
                                                passages = turn.sources
                                            }
                                            .disabled(busy)
                                        }
                                    }
                                    .textSelection(.enabled)
                                    .id(turn.id)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .onChange(of: conversation.last?.id) { _, id in
                            if let id { proxy.scrollTo(id, anchor: .bottom) }
                        }
                    }
                    .frame(maxHeight: selected == nil ? .infinity : 210)
                }
                if let passage = passages.first(where: { $0.id == selected }) {
                    Divider()
                    Text("\(passage.filename) · Page \(passage.page)")
                        .font(.headline)
                    SourcePDF(passage: passage).id(passage.id)
                    DisclosureGroup("Retrieved excerpt") {
                        ScrollView { Text(passage.text).textSelection(.enabled) }
                            .frame(maxHeight: 130)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(minWidth: 440)
            .foregroundStyle(Palette.navy)
            .background(Palette.ivory)
            .environment(\.colorScheme, .light)
        }
        .fileImporter(isPresented: $pickingFolder, allowedContentTypes: [.folder]) { result in
            do {
                folder = try result.get()
                clearConversation()
                issues = []
            }
            catch { status = error.localizedDescription }
        }
        .fileImporter(isPresented: $pickingIndex, allowedContentTypes: [.item], onCompletion: importIndex)
        .sheet(isPresented: $showingBooks) {
            BookBrowser(rootName: folder.lastPathComponent, busy: busy, status: status, issues: issues, revision: bookRevision,
                        load: { try await getIndex().books(in: folder) },
                        run: { mode, selection in buildIndex(mode: mode, selection: selection) },
                        cancel: { indexTask?.cancel() })
        }
        .sheet(isPresented: $showingIssues) {
            VStack(alignment: .leading) {
                Text("Indexing Issues").font(.headline)
                ScrollView { Text(issues.joined(separator: "\n")).textSelection(.enabled) }
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Done") { showingIssues = false }
            }
            .padding()
            .frame(width: 600, height: 380)
        }
    }

    private func getIndex() throws -> LibraryIndex {
        if let index { return index }
        let url = activeIndexPath.isEmpty ? LibraryIndex.defaultDatabase : URL(fileURLWithPath: activeIndexPath)
        let opened = try LibraryIndex(databaseURL: url)
        index = opened
        return opened
    }

    private func importIndex(_ result: Result<URL, Error>) {
        guard !busy else { return }
        busy = true
        status = "Importing index…"
        let currentFolder = folder
        Task {
            defer { busy = false }
            do {
                let source = try result.get()
                let accessing = source.startAccessingSecurityScopedResource()
                defer { if accessing { source.stopAccessingSecurityScopedResource() } }
                let destination = try await LibraryIndex.importIndex(from: source, for: currentFolder)
                let imported = try LibraryIndex(databaseURL: destination)
                let count = try await imported.documentCount(in: currentFolder)
                index = imported
                activeIndexPath = destination.path
                clearConversation()
                issues = []
                status = "\(count) PDFs ready"
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func buildIndex(mode: IndexMode = .missing, selection: Set<URL>? = nil) {
        guard !busy else { return }
        busy = true
        issues = []
        status = selection == nil ? "Scanning PDFs…" : "Preparing selected PDFs…"
        let currentFolder = folder
        let runID = UUID()
        indexRunID = runID
        indexTask = Task {
            defer {
                indexRunID = nil
                indexTask = nil
                busy = false
                bookRevision += 1
            }
            do {
                let report = try await getIndex().index(
                    folder: currentFolder, mode: mode, selection: selection,
                    pageProgress: { file, page, total in
                        Task { @MainActor in
                            guard indexRunID == runID else { return }
                            status = "OCR: \(file.lastPathComponent) · page \(page) of \(total)"
                        }
                    }
                ) { done, total in
                    if selection != nil || done.isMultiple(of: 10) || done == total {
                        Task { @MainActor in
                            guard indexRunID == runID else { return }
                            status = "Processed \(done) of \(total) PDFs"
                        }
                    }
                }
                issues = report.issues
                status = report.summary
            } catch is CancellationError {
                status = "Indexing cancelled. Completed books are available."
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func clearConversation() {
        conversation = []
        query = ""
        passages = []
        selected = nil
        status = ""
    }

    private func ask() {
        let question = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !question.isEmpty else { return }
        busy = true
        selected = nil
        let previousTurns = Array(conversation.suffix(3))
        let earlierQuestions = previousTurns.map { String($0.question.prefix(250)) }
        let searchQuery = ([question] + earlierQuestions.reversed()).joined(separator: " ")
        let context = previousTurns.map {
            "Earlier question: \(String($0.question.prefix(250)))\nEarlier reply: \(String($0.answer.prefix(350)))"
        }.joined(separator: "\n\n")
        status = "Searching…"
        Task {
            defer { busy = false }
            do {
                let current = try getIndex()
                guard try await current.documentCount(in: folder) > 0 else {
                    status = "This folder has no indexed PDFs. Choose Update Index or Import Index."
                    return
                }
                let matches = try await current.search(searchQuery, folder: folder)
                passages = matches
                query = ""
                status = "Generating on this Mac…"
                let reply: String
                do {
                    reply = try await Answers.generate(question: question, passages: matches, conversationContext: context)
                    status = "\(matches.count) source pages"
                } catch {
                    let sourceNote = matches.isEmpty ? "" : "\n\nYou can still open the retrieved pages and excerpts."
                    reply = error.localizedDescription + sourceNote
                    status = matches.isEmpty ? "Answer unavailable" : "\(matches.count) source pages available"
                }
                conversation.append(Turn(question: question, answer: reply, sources: matches))
            } catch {
                status = error.localizedDescription
            }
        }
    }
}

private struct SourcePDF: NSViewRepresentable {
    let passage: Passage

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        if let document = PDFDocument(url: URL(fileURLWithPath: passage.path)) {
            view.document = document
            if let page = document.page(at: passage.page - 1) { view.go(to: page) }
        }
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {}
}
