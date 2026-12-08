import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

private struct FileNode: Identifiable {
    let id: URL
    let children: [FileNode]?
    var name: String { id.lastPathComponent }

    static func scan(_ folder: URL) throws -> [FileNode] {
        let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        return try FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            .compactMap { url in
                guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isSymbolicLink != true else {
                    return nil
                }
                if values.isDirectory == true {
                    return FileNode(id: url, children: (try? scan(url)) ?? [])
                }
                guard values.isRegularFile == true, url.pathExtension.lowercased() == "pdf" else { return nil }
                return FileNode(id: url, children: nil)
            }
    }

    var firstPDF: URL? {
        guard let children else { return id }
        return children.lazy.compactMap(\.firstPDF).first
    }
}

@MainActor
private final class Workspace: ObservableObject {
    @Published var folder: URL?
    @Published var files: [FileNode] = []
    @Published var url: URL?
    @Published var pdf: PDFDocument?
    @Published var page = 0
    @Published var results: [Int: OCRPage] = [:]
    @Published var showImproved = true
    @Published var progress: Double?
    @Published var saving = false
    @Published var message = ""
    @Published var error: String?
    private var source: Data?
    private var recognition: Task<Void, Never>?

    var busy: Bool { progress != nil || saving }
    var hasPreview: Bool { !results.isEmpty }
    var count: Int { pdf?.pageCount ?? 0 }
    var embedded: String { pdf?.page(at: page)?.string ?? "" }
    var displayText: String {
        if showImproved, let preview = results[page] { return preview.transcript }
        return embedded
    }

    func transcriptionPage(engine: TranscriptionEngine) -> TranscriptionPage? {
        guard let source, let url, page >= 0, page < count else { return nil }
        return TranscriptionPage(pdf: source, engine: engine, name: url.lastPathComponent, index: page)
    }

    func start() {
        guard folder == nil else { return }
        let sample = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("HandyOCR")
        let initial = UserDefaults.standard.url(forKey: "lastFolder") ?? sample
        if FileManager.default.fileExists(atPath: initial.path) { loadFolder(initial) }
    }

    private func canSwitch() -> Bool {
        guard !busy else { return false }
        guard hasPreview else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved OCR?"
        alert.addButton(withTitle: "Keep Reviewing")
        alert.addButton(withTitle: "Discard")
        return alert.runModal() == .alertSecondButtonReturn
    }

    func choose(folder selectingFolder: Bool) {
        guard canSwitch() else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = selectingFolder
        panel.canChooseFiles = !selectingFolder
        if !selectingFolder { panel.allowedContentTypes = [.pdf] }
        panel.directoryURL = folder
        guard panel.runModal() == .OK, let chosen = panel.url else { return }
        loadFolder(selectingFolder ? chosen : chosen.deletingLastPathComponent(),
                   preferred: selectingFolder ? nil : chosen)
    }

    private func loadFolder(_ chosen: URL, preferred: URL? = nil) {
        do {
            let tree = try FileNode.scan(chosen)
            folder = chosen
            files = tree
            UserDefaults.standard.set(chosen, forKey: "lastFolder")
            if let first = preferred ?? tree.lazy.compactMap(\.firstPDF).first { load(first) }
            else {
                url = nil
                pdf = nil
                source = nil
                results = [:]
                page = 0
                message = "No PDFs in this folder."
            }
        } catch { self.error = error.localizedDescription }
    }

    func open(_ selected: URL) {
        guard selected.isFileURL, selected.pathExtension.lowercased() == "pdf",
              selected != url, canSwitch() else { return }
        loadFolder(selected.deletingLastPathComponent(), preferred: selected)
    }

    func select(_ selected: URL) {
        guard selected != url, canSwitch() else { return }
        load(selected)
    }

    private func load(_ selected: URL) {
        do {
            let bytes = try Data(contentsOf: selected)
            let document = try OCR.document(from: bytes)
            source = bytes
            url = selected
            page = 0
            pdf = document
            results = [:]
            showImproved = true
            message = ""
        } catch { self.error = error.localizedDescription }
    }

    func improve() {
        guard !busy, let source else { return }
        progress = 0
        message = "Recognizing page 1 of \(count)…"
        recognition = Task { [self] in
            let worker = Task.detached(priority: .userInitiated) { [weak self] in
                try await OCR.recognize(source) { [weak self] done, total in
                    await self?.updateProgress(done, total)
                }
            }
            defer {
                progress = nil
                recognition = nil
            }
            do {
                let pages = try await withTaskCancellationHandler {
                    try await worker.value
                } onCancel: {
                    worker.cancel()
                }
                try Task.checkCancellation()
                results = pages
                showImproved = true
                message = pages.isEmpty ? "No text recognized." :
                    "OCR ready on \(pages.count) of \(count) pages · Review before saving"
            } catch is CancellationError {
                message = "OCR cancelled."
            } catch {
                message = ""
                self.error = error.localizedDescription
            }
        }
    }

    private func updateProgress(_ done: Int, _ total: Int) {
        progress = Double(done) / Double(total)
        message = "Processed \(done) of \(total) pages…"
    }

    func cancel() { recognition?.cancel() }

    func save() {
        guard !busy, hasPreview, let url, let source else { return }
        let pages = results
        saving = true
        message = "Saving searchable PDF…"
        Task {
            defer { saving = false }
            do {
                let (data, backup) = try await Task.detached(priority: .userInitiated) {
                    try OCR.save(pages, original: source, to: url)
                }.value
                self.source = data
                pdf = try OCR.document(from: data)
                results = [:]
                message = "Saved searchable PDF · Original backed up beside it"
                NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                                     userInfo: [.announcement: "Saved PDF. Backup: \(backup.lastPathComponent)"])
            } catch {
                message = "OCR preview still available"
                self.error = error.localizedDescription
            }
        }
    }
}

private struct PDFPreview: NSViewRepresentable {
    let document: PDFDocument
    @Binding var page: Int

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.displayMode = .singlePage
        view.autoScales = true
        view.backgroundColor = .windowBackgroundColor
        context.coordinator.observe(view)
        return view
    }

    func updateNSView(_ view: PDFView, context: Context) {
        context.coordinator.page = $page
        context.coordinator.updating = true
        defer { context.coordinator.updating = false }
        if view.document !== document { view.document = document; view.autoScales = true }
        if let target = document.page(at: page), view.currentPage !== target { view.go(to: target) }
    }

    @MainActor final class Coordinator: NSObject {
        var page: Binding<Int>?
        var updating = false

        func observe(_ view: PDFView) {
            NotificationCenter.default.addObserver(
                self, selector: #selector(pageChanged), name: .PDFViewPageChanged, object: view
            )
        }

        @objc private func pageChanged(_ note: Notification) {
            guard !updating, let view = note.object as? PDFView,
                  let document = view.document, let current = view.currentPage else { return }
            let index = document.index(for: current)
            if index < document.pageCount, index != page?.wrappedValue { page?.wrappedValue = index }
        }
    }
}

@MainActor
private final class SaveConfirmation: ObservableObject {
    @Published var isPresented = false
}

@MainActor
private struct ReviewWindow: View {
    @ObservedObject var state: Workspace
    @StateObject private var confirmation = SaveConfirmation()
    @StateObject private var transcription = TranscriptionSession()

    var body: some View {
        HSplitView {
            sidebar.frame(minWidth: 205, idealWidth: 250, maxWidth: 420)
            original.frame(minWidth: 325, idealWidth: 550, maxWidth: .infinity)
            transcript.frame(minWidth: 315, idealWidth: 430, maxWidth: .infinity)
        }
        .frame(minWidth: 900, minHeight: 540)
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if state.progress != nil {
                    Button("Cancel OCR", action: state.cancel)
                }
                Button("Improve OCR", systemImage: "text.viewfinder", action: state.improve)
                    .disabled(state.pdf == nil || state.busy)
                if #available(macOS 27, *) {
                    Button("Apple Intelligence", systemImage: "apple.intelligence") {
                        if let page = state.transcriptionPage(engine: .apple) { transcription.open(page) }
                    }
                    .help("Transcribe this page on your Mac")
                    .disabled(state.pdf == nil || state.busy)
                }
                Button("ChatGPT Transcribe This Page", systemImage: "text.page") {
                    if let page = state.transcriptionPage(engine: .openAI) { transcription.open(page) }
                }
                .disabled(state.pdf == nil || state.busy)
                Button("Save", systemImage: "square.and.arrow.down") { confirmation.isPresented = true }
                    .disabled(!state.hasPreview || state.busy)
                    .keyboardShortcut("s")
            }
        }
        .navigationTitle(state.url?.lastPathComponent ?? "HandyOCR")
        .onAppear(perform: state.start)
        .sheet(item: $transcription.page, onDismiss: transcription.cancel) { page in
            TranscriptionReview(session: transcription, page: page)
        }
        .alert("Save OCR to this PDF?", isPresented: $confirmation.isPresented) {
            Button("Cancel", role: .cancel) {}
            Button("Save PDF", action: state.save)
        } message: {
            Text("HandyOCR will write the searchable text into the selected PDF and keep a backup beside it.")
        }
        .alert("HandyOCR", isPresented: Binding(
            get: { state.error != nil }, set: { if !$0 { state.error = nil } }
        )) {
            Button("OK") { state.error = nil }
        } message: { Text(state.error ?? "") }
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            HStack {
                Text(state.folder?.lastPathComponent ?? "Folders").font(.headline).lineLimit(1)
                    .help(state.folder?.path ?? "Choose a PDF folder")
                Spacer()
                Button { state.choose(folder: true) } label: { Image(systemName: "folder.badge.plus") }
                    .help("Open Folder").disabled(state.busy)
            }
            .padding(12)
            Divider()
            List {
                OutlineGroup(state.files, children: \.children) { node in
                    if node.children != nil {
                        Label(node.name, systemImage: "folder")
                    } else {
                        Button { state.select(node.id) } label: {
                            Label(node.name, systemImage: "doc")
                                .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 5).padding(.horizontal, 4)
                                .background(node.id == state.url ? Color.accentColor.opacity(0.2) : .clear,
                                            in: RoundedRectangle(cornerRadius: 5))
                        }
                        .buttonStyle(.plain)
                        .help(node.name)
                        .disabled(state.busy)
                    }
                }
            }.listStyle(.sidebar)
        }
        .background(.background)
    }

    private var original: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Original PDF").font(.headline)
                Spacer()
                if state.count > 0 {
                    Button { state.page -= 1 } label: { Image(systemName: "chevron.left") }
                        .help("Previous Page").disabled(state.page <= 0)
                    Text("\(state.page + 1) / \(state.count)").monospacedDigit().foregroundStyle(.secondary)
                    Button { state.page += 1 } label: { Image(systemName: "chevron.right") }
                        .help("Next Page").disabled(state.page + 1 >= state.count)
                }
            }
            .frame(height: 28).padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            if let pdf = state.pdf {
                PDFPreview(document: pdf, page: $state.page)
            } else {
                ContentUnavailableView {
                    Label("Open a PDF", systemImage: "doc")
                } actions: {
                    Button("Open PDF…") { state.choose(folder: false) }
                }
            }
        }
    }

    private var transcript: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Page Text").font(.headline)
                Spacer()
                if state.hasPreview {
                    Picker("Text version", selection: $state.showImproved) {
                        Text("Current").tag(false)
                        Text("Improved").tag(true)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                }
            }
            .frame(height: 28).padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            ScrollView {
                if state.displayText.contains(where: { !$0.isWhitespace }) {
                    Text(verbatim: state.displayText)
                        .font(.system(size: 14)).lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(18)
                        .id(state.page)
                } else if state.pdf != nil {
                    Text(state.hasPreview && state.showImproved
                         ? "No text was recovered on this page."
                         : "This page has no embedded text. Select Improve OCR to recognize it.")
                        .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(18)
                }
            }.frame(maxHeight: .infinity)
            if !state.message.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    if let value = state.progress { ProgressView(value: value) }
                    Text(state.message).font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading).padding(12)
            }
        }.background(.background)
    }
}

@MainActor
private final class HandyOCRDelegate: NSObject, NSApplicationDelegate {
    let workspace = Workspace()

    func application(_ application: NSApplication, open urls: [URL]) {
        if let url = urls.first { workspace.open(url) }
    }
}

@main @MainActor
struct HandyOCRApp: App {
    @NSApplicationDelegateAdaptor(HandyOCRDelegate.self) private var delegate
    private var state: Workspace { delegate.workspace }

    var body: some Scene {
        Window("HandyOCR", id: "review") { ReviewWindow(state: state) }
            .defaultSize(width: 1280, height: 800)
            .commands {
                CommandGroup(replacing: .newItem) {
                    Button("Open PDF…") { state.choose(folder: false) }.keyboardShortcut("o")
                        .disabled(state.busy)
                    Button("Open Folder…") { state.choose(folder: true) }.keyboardShortcut("o", modifiers: [.command, .shift])
                        .disabled(state.busy)
                }
            }
    }
}
