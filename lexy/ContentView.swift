import SwiftUI
import AppKit
import UniformTypeIdentifiers

// MARK: - LookupState

enum LookupState: Equatable {
    case idle
    case loading
    case success(LookupResult)
    case failure(LookupError)
}

// MARK: - LookupViewModel

@Observable
final class LookupViewModel {
    var queryText: String = "" {
        didSet { if !suppressDebounce { scheduleLookup() } }
    }
    var language: Language = .english {
        didSet { if !suppressDebounce { scheduleLookup() } }
    }
    private(set) var state: LookupState = .idle
    private(set) var history: [LookupResult] = []
    private(set) var currentImages: [URL] = []
    private(set) var currentConjugations: ConjugationTable?

    private let service: LookupService
    private var lookupTask: Task<Void, Never>?
    private var imageTask: Task<Void, Never>?
    private var conjugationTask: Task<Void, Never>?
    private var suppressDebounce = false

    init(service: LookupService) {
        self.service = service
        self.history = service.recentHistory()
    }

    func openFromHistory(_ result: LookupResult) {
        suppressDebounce = true
        queryText = result.query.word
        language = result.query.language
        suppressDebounce = false
        lookupTask?.cancel()
        state = .success(result)
        currentConjugations = nil
        imageTask?.cancel()
        conjugationTask?.cancel()
        imageTask = Task { [weak self] in
            await self?.fetchImages(for: result.query)
        }
        conjugationTask = Task { [weak self] in
            await self?.fetchConjugations(for: result.query)
        }
    }

    func deleteFromHistory(_ result: LookupResult) {
        service.deleteHistoryEntry(result)
        history = service.recentHistory()
        if case .success(let current) = state, current.id == result.id {
            state = .idle
            currentImages = []
            currentConjugations = nil
        }
    }

    func clearHistory() {
        service.clearHistory()
        history = []
        if case .success = state {
            state = .idle
            currentImages = []
            currentConjugations = nil
        }
    }

    func exportHistory() {
        guard !history.isEmpty else { return }

        let content = buildTSV()
        guard let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first else { return }
        let url = downloads.appendingPathComponent("lexy.tsv")
        do {
            try content.write(to: url, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("lexy", isDirectory: true)
            try? FileManager.default.createDirectory(at: appSupport, withIntermediateDirectories: true)
            let fallback = appSupport.appendingPathComponent("lexy.tsv")
            try? content.write(to: fallback, atomically: true, encoding: .utf8)
            NSWorkspace.shared.activateFileViewerSelecting([fallback])
        }
    }

    private func buildTSV() -> String {
        var lines = ["Word\tLanguage\tDefinitions\tExample Sentences"]
        for result in history {
            let word = tsvClean(result.query.word)
            let lang = result.query.language.displayName
            let definitions = tsvClean(result.entries.flatMap { $0.definitions }.joined(separator: "; "))
            let examples = tsvClean(result.entries.flatMap { $0.exampleSentences }.joined(separator: "; "))
            lines.append("\(word)\t\(lang)\t\(definitions)\t\(examples)")
        }
        return lines.joined(separator: "\n")
    }

    private func tsvClean(_ s: String) -> String {
        s.replacingOccurrences(of: "\t", with: " ")
         .replacingOccurrences(of: "\n", with: " ")
         .replacingOccurrences(of: "\r", with: "")
    }

    private func scheduleLookup() {
        lookupTask?.cancel()
        imageTask?.cancel()
        conjugationTask?.cancel()
        let text = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            state = .idle
            currentImages = []
            currentConjugations = nil
            return
        }

        let lang = language
        lookupTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.performLookup(word: text, language: lang)
        }
    }

    private func performLookup(word: String, language: Language) async {
        state = .loading
        currentImages = []
        currentConjugations = nil
        let query = LookupQuery(word: word, language: language)

        do {
            let result = try await service.lookup(query)
            guard !Task.isCancelled else { return }
            state = .success(result)
            history = service.recentHistory()
            async let images: Void = fetchImages(for: query)
            async let conjugations: Void = fetchConjugations(for: query)
            _ = await images
            _ = await conjugations
        } catch let error as LookupError {
            guard !Task.isCancelled else { return }
            state = .failure(error)
        } catch {
            guard !Task.isCancelled else { return }
            state = .failure(.underlying(error.localizedDescription))
        }
    }

    private func fetchConjugations(for query: LookupQuery) async {
        guard UserDefaults.standard.bool(forKey: "showConjugations") else { return }
        let table = await ConjugationSource.fetch(for: query)
        guard !Task.isCancelled else { return }
        currentConjugations = table
    }

    private func fetchImages(for query: LookupQuery) async {
        async let wiki = fetchWikipediaImages(for: query)
        async let ddg = fetchDDGImages(for: query)

        let wikiURLs = await wiki
        let ddgURLs = await ddg

        var merged: [URL] = []
        var seen = Set<String>()
        for url in wikiURLs + ddgURLs {
            let key = url.absoluteString
            if seen.insert(key).inserted {
                merged.append(url)
            }
        }

        guard !Task.isCancelled else { return }
        currentImages = Array(merged.prefix(8))
    }

    private func fetchWikipediaImages(for query: LookupQuery) async -> [URL] {
        let word = query.word.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query.word
        let lang = query.language.rawValue
        let urlString = "https://\(lang).wikipedia.org/w/api.php?action=query&generator=search&gsrsearch=\(word)&prop=pageimages&format=json&pithumbsize=256&gsrlimit=6"
        guard let url = URL(string: urlString) else { return [] }

        var request = URLRequest(url: url)
        request.setValue("Lexy/1.0 (macOS dictionary app)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let queryResult = json["query"] as? [String: Any],
              let pages = queryResult["pages"] as? [String: Any] else { return [] }

        var urls: [URL] = []
        for (_, value) in pages {
            guard let page = value as? [String: Any],
                  let thumbnail = page["thumbnail"] as? [String: Any],
                  let source = thumbnail["source"] as? String,
                  let imageURL = URL(string: source) else { continue }
            urls.append(imageURL)
        }
        return Array(urls.prefix(5))
    }

    private func fetchDDGImages(for query: LookupQuery) async -> [URL] {
        let term = query.word.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query.word
        let browserUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Safari/605.1.15"

        guard let pageURL = URL(string: "https://duckduckgo.com/?q=\(term)&iax=images&ia=images") else { return [] }
        var pageReq = URLRequest(url: pageURL)
        pageReq.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        pageReq.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")

        guard let (pageData, _) = try? await URLSession.shared.data(for: pageReq),
              let html = String(data: pageData, encoding: .utf8),
              let vqd = extractVQD(from: html) else { return [] }

        let vqdEncoded = vqd.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? vqd
        guard let jsonURL = URL(string: "https://duckduckgo.com/i.js?l=us-en&o=json&q=\(term)&vqd=\(vqdEncoded)&f=,,,&p=1") else { return [] }
        var jsonReq = URLRequest(url: jsonURL)
        jsonReq.setValue(browserUA, forHTTPHeaderField: "User-Agent")
        jsonReq.setValue("https://duckduckgo.com/", forHTTPHeaderField: "Referer")
        jsonReq.setValue("application/json", forHTTPHeaderField: "Accept")

        guard let (data, response) = try? await URLSession.shared.data(for: jsonReq),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else { return [] }

        var urls: [URL] = []
        for result in results {
            if let thumb = result["thumbnail"] as? String, let url = URL(string: thumb) {
                urls.append(url)
            }
            if urls.count >= 8 { break }
        }
        return urls
    }

    private func extractVQD(from html: String) -> String? {
        let patterns = [
            #"vqd=['"]([^'"]+)['"]"#,
            #"vqd=([\d\-]+)"#
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(html.startIndex..., in: html)
            if let match = regex.firstMatch(in: html, range: range),
               match.numberOfRanges >= 2,
               let r = Range(match.range(at: 1), in: html) {
                return String(html[r])
            }
        }
        return nil
    }
}

// MARK: - ContentView (Popover Root)

struct ContentView: View {
    var viewModel: LookupViewModel

    var body: some View {
        HStack(spacing: 0) {
            HistorySidebar(viewModel: viewModel)
                .frame(width: 180)

            Divider()

            LookupView(viewModel: viewModel)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: 620, height: 500)
        .background { FloatingWindowHelper() }
    }
}

// MARK: - FloatingWindowHelper

private struct FloatingWindowHelper: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.level = .floating
            window.collectionBehavior.insert(.canJoinAllSpaces)
            window.collectionBehavior.insert(.fullScreenAuxiliary)
        }
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - HistorySidebar

private struct HistorySidebar: View {
    var viewModel: LookupViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text("History")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Spacer()
                if !viewModel.history.isEmpty {
                    Button(action: { viewModel.exportHistory() }) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Export history as TSV")

                    Button(action: { viewModel.clearHistory() }) {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("Clear all history")
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if viewModel.history.isEmpty {
                VStack {
                    Spacer()
                    Text("No lookups yet")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .frame(maxWidth: .infinity)
                    Spacer()
                }
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(viewModel.history) { result in
                            HistoryRow(
                                result: result,
                                isSelected: selectedID == result.id
                            )
                            .onTapGesture { viewModel.openFromHistory(result) }
                            .contextMenu {
                                Button("Delete", role: .destructive) {
                                    viewModel.deleteFromHistory(result)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 8)
                }
            }

            Divider()

            HStack(spacing: 12) {
                SettingsLink {
                    Image(systemName: "gear")
                        .font(.caption)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Settings")

                Spacer()

                Button(action: { NSApp.terminate(nil) }) {
                    HStack(spacing: 4) {
                        Image(systemName: "power")
                            .font(.caption)
                        Text("Quit")
                            .font(.caption)
                    }
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .background(.background.opacity(0.5))
    }

    private var selectedID: String? {
        if case .success(let current) = viewModel.state {
            return current.id
        }
        return nil
    }
}

// MARK: - HistoryRow

private struct HistoryRow: View {
    let result: LookupResult
    let isSelected: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(result.query.word)
                    .font(.subheadline)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .lineLimit(1)
                Text(result.sourceID)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            Spacer()
            Text(result.query.language.rawValue.uppercased())
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(.quaternary)
                .clipShape(RoundedRectangle(cornerRadius: 3))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .contentShape(Rectangle())
    }
}

// MARK: - LookupView

private struct LookupView: View {
    @Bindable var viewModel: LookupViewModel
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("Look up a word…", text: $viewModel.queryText)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($isSearchFocused)

                Picker("", selection: $viewModel.language) {
                    ForEach(Language.allCases) { lang in
                        Text(lang.displayName).tag(lang)
                    }
                }
                .labelsHidden()
                .frame(width: 100)
            }
            .padding(12)

            Divider()

            switch viewModel.state {
            case .idle:
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "character.book.closed")
                        .font(.system(size: 36))
                        .foregroundStyle(.quaternary)
                    Text("Type a word to look up")
                        .font(.subheadline)
                        .foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity)
                Spacer()

            case .loading:
                Spacer()
                ProgressView()
                    .controlSize(.small)
                    .frame(maxWidth: .infinity)
                Spacer()

            case .success(let result):
                ResultView(
                    result: result,
                    images: viewModel.currentImages,
                    conjugations: viewModel.currentConjugations
                )

            case .failure(let error):
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 36))
                        .foregroundStyle(.secondary)
                    Text(error.userMessage)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .onAppear { isSearchFocused = true }
    }
}

// MARK: - ResultView

private struct ResultView: View {
    let result: LookupResult
    let images: [URL]
    let conjugations: ConjugationTable?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                // Header: word + links
                VStack(alignment: .leading, spacing: 8) {
                    Text(result.query.word)
                        .font(.largeTitle)
                        .fontWeight(.bold)

                    HStack(spacing: 6) {
                        Text("via \(result.sourceID)")
                            .font(.caption)
                            .foregroundStyle(.tertiary)

                        Spacer()

                        SourceLinks(result: result)
                    }
                }

                // Entries
                ForEach(Array(result.entries.enumerated()), id: \.offset) { index, entry in
                    if index > 0 {
                        Divider()
                    }
                    EntryView(entry: entry)
                }

                // Conjugations
                if let table = conjugations {
                    Divider()
                    ConjugationView(table: table)
                }

                // Images
                if !images.isEmpty {
                    Divider()

                    VStack(alignment: .leading, spacing: 10) {
                        Label("Images", systemImage: "photo.on.rectangle")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)

                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 8) {
                                ForEach(images, id: \.absoluteString) { url in
                                    AsyncImage(url: url) { phase in
                                        switch phase {
                                        case .success(let image):
                                            image
                                                .resizable()
                                                .aspectRatio(contentMode: .fill)
                                                .frame(width: 130, height: 100)
                                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                        case .failure:
                                            RoundedRectangle(cornerRadius: 8)
                                                .fill(.quaternary)
                                                .frame(width: 130, height: 100)
                                                .overlay {
                                                    Image(systemName: "photo")
                                                        .foregroundStyle(.tertiary)
                                                }
                                        default:
                                            RoundedRectangle(cornerRadius: 8)
                                                .fill(.quaternary.opacity(0.5))
                                                .frame(width: 130, height: 100)
                                                .overlay { ProgressView().controlSize(.small) }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - SourceLinks

private struct SourceLinks: View {
    let result: LookupResult

    var body: some View {
        HStack(spacing: 4) {
            if let url = result.wiktionaryURL {
                sourceLink("Wiktionary", url: url)
            }
            if let url = result.wikipediaURL {
                sourceLink("Wikipedia", url: url)
            }
            if let url = result.dictionaryAppURL {
                sourceLink("Dictionary", url: url)
            }
        }
    }

    private func sourceLink(_ label: String, url: URL) -> some View {
        Link(destination: url) {
            HStack(spacing: 3) {
                Text(label)
                    .font(.caption2)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 7, weight: .semibold))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(.quaternary.opacity(0.5))
            .clipShape(RoundedRectangle(cornerRadius: 4))
        }
        .foregroundStyle(.secondary)
    }
}

// MARK: - EntryView

private struct EntryView: View {
    let entry: DictionaryEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Part of speech badge
            if let pos = entry.partOfSpeech {
                Text(pos)
                    .font(.caption)
                    .fontWeight(.bold)
                    .textCase(.uppercase)
                    .tracking(0.5)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.8))
                    .clipShape(RoundedRectangle(cornerRadius: 4))
            }

            // Definitions
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(entry.definitions.enumerated()), id: \.offset) { index, definition in
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        if entry.definitions.count > 1 {
                            Text("\(index + 1)")
                                .font(.caption)
                                .fontWeight(.bold)
                                .foregroundStyle(.white)
                                .frame(width: 20, height: 20)
                                .background(Color.secondary.opacity(0.5))
                                .clipShape(Circle())
                        }
                        Text(definition)
                            .font(.body)
                            .lineSpacing(4)
                            .textSelection(.enabled)
                    }
                }
            }

            // Etymology
            if let etymology = entry.etymology {
                VStack(alignment: .leading, spacing: 6) {
                    Label("Etymology", systemImage: "clock.arrow.circlepath")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    Text(etymology)
                        .font(.callout)
                        .lineSpacing(3)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.3))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            // Example sentences
            if !entry.exampleSentences.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Label("Examples", systemImage: "text.quote")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundStyle(.secondary)
                    ForEach(entry.exampleSentences, id: \.self) { sentence in
                        Text(sentence)
                            .font(.callout)
                            .italic()
                            .lineSpacing(3)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.leading, 10)
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 1.5)
                                    .fill(Color.accentColor.opacity(0.5))
                                    .frame(width: 3)
                            }
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.blue.opacity(0.05))
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
        }
    }
}

// MARK: - ConjugationView

private struct ConjugationView: View {
    let table: ConjugationTable

    private var columnCount: Int {
        table.rows.map { $0.count }.max() ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(table.title, systemImage: "tablecells")
                .font(.caption)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)

            ScrollView(.horizontal, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(table.rows.enumerated()), id: \.offset) { rowIndex, row in
                        HStack(spacing: 0) {
                            ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                                cellView(cell)
                            }
                            // Pad short rows so columns align visually.
                            if row.count < columnCount {
                                ForEach(0..<(columnCount - row.count), id: \.self) { _ in
                                    cellView(.init(text: "", isHeader: false))
                                }
                            }
                        }
                        .background(rowIndex % 2 == 0 ? Color.clear : Color.secondary.opacity(0.06))
                    }
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.secondary.opacity(0.25), lineWidth: 1)
                )
            }
        }
    }

    @ViewBuilder
    private func cellView(_ cell: ConjugationTable.Cell) -> some View {
        Text(cell.text)
            .font(.caption)
            .fontWeight(cell.isHeader ? .semibold : .regular)
            .foregroundStyle(cell.isHeader ? Color.primary : Color.secondary)
            .lineLimit(2)
            .multilineTextAlignment(.leading)
            .frame(minWidth: 90, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(cell.isHeader ? Color.secondary.opacity(0.12) : Color.clear)
            .overlay(
                Rectangle()
                    .stroke(Color.secondary.opacity(0.15), lineWidth: 0.5)
            )
            .textSelection(.enabled)
    }
}

// MARK: - SettingsView

struct SettingsView: View {
    var viewModel: LookupViewModel
    @AppStorage("source.apple.dictionary.enabled") private var appleDictEnabled = true
    @AppStorage("source.wiktionary.enabled") private var wiktionaryEnabled = true
    @AppStorage("source.wikipedia.sentences.enabled") private var wikipediaEnabled = true
    @AppStorage("prefersNativeDefinitions") private var prefersNativeDefinitions = false
    @AppStorage("showConjugations") private var showConjugations = false

    var body: some View {
        TabView {
            Form {
                Section("Dictionary Sources") {
                    Toggle("Apple Dictionary", isOn: $appleDictEnabled)
                    Text("Built-in macOS dictionaries. Works offline.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Wiktionary", isOn: $wiktionaryEnabled)
                    Text("Structured definitions with parts of speech. Requires internet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Toggle("Wikipedia Examples", isOn: $wikipediaEnabled)
                    Text("Example sentences extracted from Wikipedia. Requires internet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Definition Language") {
                    Toggle("Use native-language definitions", isOn: $prefersNativeDefinitions)
                    Text("When on, Spanish/Japanese/Hindi lookups show definitions in that language (from the native Wiktionary). When off, definitions are in English.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Conjugations & Inflections") {
                    Toggle("Show conjugation tables", isOn: $showConjugations)
                    Text("Pulls the inflection table from en.wiktionary.org when one exists for the word (verbs, adjectives, etc.).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Sources", systemImage: "books.vertical") }

            Form {
                Section("Lookup History") {
                    LabeledContent("Saved lookups") {
                        Text("\(viewModel.history.count)")
                    }
                    Button("Clear All History", role: .destructive) {
                        viewModel.clearHistory()
                    }
                }
            }
            .formStyle(.grouped)
            .tabItem { Label("Storage", systemImage: "externaldrive") }
        }
        .frame(width: 460, height: 460)
    }
}
