import AppKit
import PDFKit
import SwiftUI
import LocalRAGCore

@main
struct LocalRAGApp: App {
    var body: some Scene {
        WindowGroup("Alexandria") { LibraryView() }
            .defaultSize(width: 940, height: 660)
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
    @State private var answer = ""
    @State private var passages: [Passage] = []
    @State private var selected: Int64?
    @State private var status = ""
    @State private var busy = false
    @State private var pickingFolder = false
    @State private var index: LibraryIndex?
    @State private var issues: [String] = []
    @State private var showingIssues = false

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
                Button("Update Index", action: buildIndex)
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
                    TextField("Ask a question about your PDFs", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(ask)
                    Button("Ask", action: ask)
                        .buttonStyle(.borderedProminent)
                        .tint(Palette.navy)
                        .keyboardShortcut(.return, modifiers: [.command])
                        .disabled(busy || query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
                if !answer.isEmpty {
                    ScrollView {
                        Text(answer)
                            .font(.system(.body, design: .serif))
                            .lineSpacing(5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: selected == nil ? .infinity : 180)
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
                passages = []
                selected = nil
                answer = ""
                issues = []
                status = ""
            }
            catch { status = error.localizedDescription }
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
        let opened = try LibraryIndex()
        index = opened
        return opened
    }

    private func buildIndex() {
        guard !busy else { return }
        busy = true
        issues = []
        status = "Scanning PDFs…"
        let currentFolder = folder
        Task {
            defer { busy = false }
            do {
                let report = try await getIndex().index(folder: currentFolder) { done, total in
                    if done.isMultiple(of: 10) {
                        Task { @MainActor in
                            if busy { status = "Scanned \(done) of \(total) PDFs" }
                        }
                    }
                }
                issues = report.issues
                status = report.summary
            } catch {
                status = error.localizedDescription
            }
        }
    }

    private func ask() {
        let question = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !busy, !question.isEmpty else { return }
        busy = true
        selected = nil
        answer = ""
        passages = []
        status = "Searching…"
        Task {
            defer { busy = false }
            do {
                let matches = try await getIndex().search(question, folder: folder)
                passages = matches
                status = "Generating on this Mac…"
                answer = try await Answers.generate(question: question, passages: matches)
                status = "\(matches.count) source pages"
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
