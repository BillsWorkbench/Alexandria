import AppKit
import LocalRAGCore
import QuickLookThumbnailing
import SwiftUI

struct BookBrowser: View {
    let rootName: String
    let busy: Bool
    let status: String
    let issues: [String]
    let revision: Int
    let load: () async throws -> (root: URL, books: [LibraryBook])
    let run: (IndexMode, Set<URL>) -> Void
    let cancel: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var books: [LibraryBook] = []
    @State private var selection: Set<URL> = []
    @State private var filter = ""
    @State private var loading = true
    @State private var error: String?

    @State private var folderPath: String? = ""
    @State private var folders: [BookFolder] = []
    @State private var indexFilter: IndexFilter = .all
    @State private var ocrFilter: OCRFilter = .all

    private enum IndexFilter: String, CaseIterable {
        case all = "Any index status"
        case indexed = "Indexed"
        case unindexed = "Not indexed"
    }

    private enum OCRFilter: String, CaseIterable {
        case all = "Any OCR status"
        case searchable = "Searchable text"
        case noText = "No searchable text"
        case improved = "OCR improved"
        case notImproved = "OCR not improved"
    }

    private var visibleBooks: [LibraryBook] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = folderPath ?? ""
        return books.filter { book in
            guard folder.isEmpty || book.url.path.hasPrefix(folder + "/"),
                  query.isEmpty || book.url.lastPathComponent.localizedStandardContains(query) else { return false }
            switch indexFilter {
            case .all: break
            case .indexed: guard book.indexed else { return false }
            case .unindexed: guard !book.indexed else { return false }
            }
            switch ocrFilter {
            case .all: return true
            case .searchable: return book.hasSearchableText == true
            case .noText: return book.hasSearchableText == false
            case .improved: return book.improvedOCR
            case .notImproved: return !book.improvedOCR
            }
        }
    }

    var body: some View {
        HSplitView {
            List(selection: $folderPath) {
                Label(rootName.isEmpty ? "All Books" : rootName, systemImage: "books.vertical")
                    .tag("")
                OutlineGroup(folders, children: \.children) { folder in
                    Label(folder.name, systemImage: "folder").tag(folder.path)
                }
            }
            .listStyle(.sidebar)
            .frame(minWidth: 185, idealWidth: 215, maxWidth: 320)
            .accessibilityLabel("Folders")
            browser
                .frame(minWidth: 665)
        }
        .frame(minWidth: 850, minHeight: 525)
        .onChange(of: folderPath) { _, _ in selection.removeAll() }
        .onChange(of: indexFilter) { _, _ in selection.removeAll() }
        .onChange(of: ocrFilter) { _, _ in selection.removeAll() }
        .onChange(of: filter) { _, _ in selection.removeAll() }
    }

    private var browser: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Books").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }
                    .disabled(busy)
            }
            HStack {
                TextField("Filter by filename", text: $filter)
                    .textFieldStyle(.roundedBorder)
                Button("Select Shown") { selection.formUnion(visibleBooks.map(\.id)) }
                    .disabled(visibleBooks.isEmpty || busy)
                Button("Clear Selection") { selection.removeAll() }
                    .disabled(selection.isEmpty || busy)
            }
            HStack {
                Picker("Index", selection: $indexFilter) {
                    ForEach(IndexFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Picker("OCR", selection: $ocrFilter) {
                    ForEach(OCRFilter.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                Spacer()
            }
            HStack {
                Text("\(selection.count) selected").monospacedDigit()
                Spacer()
                Button("Reindex") { run(.reindex, selection) }
                    .disabled(selection.isEmpty || busy)
                Button("Improve OCR and Index") { run(.improveOCR, selection) }
                    .disabled(selection.isEmpty || busy)
                Menu("Open In") {
                    openActions(selection.sorted { $0.path < $1.path })
                }
                .disabled(selection.isEmpty)
                if busy { Button("Cancel", action: cancel) }
            }
            if loading && books.isEmpty {
                ProgressView("Loading PDFs…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visibleBooks.isEmpty {
                ContentUnavailableView(books.isEmpty ? "No PDFs found" : "No matching PDFs",
                                       systemImage: "doc.richtext")
            } else {
                ScrollView {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 14)], spacing: 14) {
                        ForEach(visibleBooks) { book in
                            bookTile(book)
                        }
                    }
                    .padding(2)
                }
            }
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            if !status.isEmpty {
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Text(status).textSelection(.enabled)
                }
                .font(.callout)
            }
            if !issues.isEmpty {
                DisclosureGroup("Indexing issues (\(issues.count))") {
                    ScrollView { Text(issues.joined(separator: "\n")).textSelection(.enabled) }
                        .frame(maxHeight: 100)
                }
            }
        }
        .padding(20)
        .interactiveDismissDisabled(busy)
        .task(id: revision) {
            loading = true
            defer { loading = false }
            do {
                let loaded = try await load()
                try Task.checkCancellation()
                books = loaded.books
                folders = BookFolder.tree(for: loaded.books, root: loaded.root.path)
                selection.formIntersection(visibleBooks.map(\.id))
                error = nil
            } catch is CancellationError {
                return
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func bookTile(_ book: LibraryBook) -> some View {
        let url = book.url
        let selected = selection.contains(url)
        return VStack(alignment: .leading, spacing: 5) {
            Button {
                if selected { selection.remove(url) } else { selection.insert(url) }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    BookThumbnail(url: url)
                        .overlay(alignment: .topTrailing) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected ? Color.accentColor : .secondary)
                                .padding(5)
                        }
                    Text(url.deletingPathExtension().lastPathComponent)
                        .font(.callout.weight(.medium))
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Text(book.indexed ? "Indexed" : "Not indexed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(book.handyOCR ? "OCR by HandyOCR" : (book.improvedOCR ? "OCR improved" : (book.hasSearchableText.map {
                        $0 ? "Searchable text" : "No searchable text"
                    } ?? "Text status unavailable")))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityAddTraits(selected ? .isSelected : [])
            Menu {
                Button(book.indexed ? "Reindex" : "Index") { run(.reindex, [url]) }
                    .disabled(busy)
                Button("Improve OCR and Index") { run(.improveOCR, [url]) }
                    .disabled(busy)
                Menu("Open In") {
                    openActions([url])
                }
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } label: {
                Label("Actions", systemImage: "ellipsis.circle")
            }
            .menuStyle(.borderlessButton)
        }
        .padding(8)
        .background(selected ? Color.accentColor.opacity(0.13) : Color.secondary.opacity(0.07),
                    in: RoundedRectangle(cornerRadius: 8))
        .help(url.path)
    }
    @ViewBuilder
    private func openActions(_ urls: [URL]) -> some View {
        if let first = urls.first {
            let companion = Bundle.main.bundleURL.appending(path: "Contents/Helpers/HandyOCR.app")
            if urls.count == 1, FileManager.default.fileExists(atPath: companion.path) {
                Button("HandyOCR") {
                    Task {
                        do {
                            _ = try await NSWorkspace.shared.open([first], withApplicationAt: companion, configuration: .init())
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
            Button("Default PDF App") {
                let failed = urls.filter { !NSWorkspace.shared.open($0) }
                if !failed.isEmpty {
                    error = "Could not open: \(failed.map(\.lastPathComponent).joined(separator: ", "))."
                }
            }
            ForEach(NSWorkspace.shared.urlsForApplications(toOpen: first), id: \.self) { app in
                Button(FileManager.default.displayName(atPath: app.path)) {
                    Task {
                        do {
                            _ = try await NSWorkspace.shared.open(urls, withApplicationAt: app, configuration: .init())
                        } catch {
                            self.error = error.localizedDescription
                        }
                    }
                }
            }
        }
    }

}

private struct BookFolder: Identifiable {
    let path: String
    let children: [BookFolder]?
    var id: String { path }
    var name: String { URL(fileURLWithPath: path).lastPathComponent }

    static func tree(for books: [LibraryBook], root: String) -> [BookFolder] {
        var descendants: [String: Set<String>] = [:]
        for book in books {
            var path = book.url.deletingLastPathComponent().path
            while path != root, path != "/" {
                let parent = URL(fileURLWithPath: path).deletingLastPathComponent().path
                if !descendants[parent, default: []].insert(path).inserted { break }
                path = parent
            }
        }
        func branches(_ path: String) -> [BookFolder] {
            let paths = descendants[path, default: []]
            return paths.map { child in
                let nested = branches(child)
                return BookFolder(path: child, children: nested.isEmpty ? nil : nested)
            }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
        return branches(root)
    }
}

private struct BookThumbnail: View {
    let url: URL
    @Environment(\.displayScale) private var scale
    @State private var image: NSImage?

    var body: some View {
        ZStack {
            if let image {
                Image(nsImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "doc.richtext").font(.largeTitle).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 135)
        .accessibilityHidden(true)
        .task(id: url) {
            let request = QLThumbnailGenerator.Request(
                fileAt: url, size: CGSize(width: 145, height: 135), scale: scale, representationTypes: .thumbnail
            )
            if let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request),
               !Task.isCancelled {
                image = thumbnail.nsImage
            }
        }
    }
}
