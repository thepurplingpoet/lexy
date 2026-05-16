import Foundation
import CoreServices

// MARK: - Language

enum Language: String, Codable, CaseIterable, Hashable, Identifiable {
    case english = "en"
    case spanish = "es"
    case japanese = "ja"
    case hindi = "hi"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: "English"
        case .spanish: "Español"
        case .japanese: "日本語"
        case .hindi: "हिन्दी"
        }
    }

    var nativeName: String {
        switch self {
        case .english: "English"
        case .spanish: "Español"
        case .japanese: "日本語"
        case .hindi: "हिन्दी"
        }
    }
}

// MARK: - LookupQuery

struct LookupQuery: Equatable, Hashable, Codable {
    let word: String
    let language: Language

    var key: String { "\(language.rawValue):\(word.lowercased())" }
}

// MARK: - DictionaryEntry

struct DictionaryEntry: Equatable, Hashable, Codable, Identifiable {
    var id: String { "\(headword)|\(partOfSpeech ?? "")" }
    let headword: String
    let pronunciation: String?
    let partOfSpeech: String?
    let definitions: [String]
    let etymology: String?
    let exampleSentences: [String]
}

// MARK: - LookupResult

struct LookupResult: Equatable, Codable, Identifiable {
    var id: String { query.key }
    let query: LookupQuery
    var entries: [DictionaryEntry]
    let sourceID: String
    let fetchedAt: Date
}

// MARK: - LookupError

enum LookupError: Error, Equatable {
    case notFound
    case networkUnavailable
    case rateLimited
    case parseFailure(String)
    case underlying(String)

    var userMessage: String {
        switch self {
        case .notFound: "No definitions found."
        case .networkUnavailable: "No internet connection."
        case .rateLimited: "Too many requests. Try again later."
        case .parseFailure: "Could not parse the response."
        case .underlying(let msg): msg
        }
    }
}

// MARK: - DictionarySource Protocol

protocol DictionarySource {
    var id: String { get }
    var displayName: String { get }
    var requiresNetwork: Bool { get }
    func lookup(_ query: LookupQuery) async throws -> LookupResult?
}

// MARK: - Source Preferences

struct SourcePreferences {
    private let defaults = UserDefaults.standard

    func isEnabled(_ sourceID: String) -> Bool {
        let key = "source.\(sourceID).enabled"
        if defaults.object(forKey: key) == nil { return true }
        return defaults.bool(forKey: key)
    }

    var prefersNativeDefinitions: Bool {
        defaults.bool(forKey: "prefersNativeDefinitions")
    }
}

// MARK: - AppleDictionarySource

struct AppleDictionarySource: DictionarySource {
    let id = "apple.dictionary"
    let displayName = "Apple Dictionary"
    let requiresNetwork = false

    func lookup(_ query: LookupQuery) async throws -> LookupResult? {
        let term = query.word
        guard let unmanaged = DCSCopyTextDefinition(nil, term as CFString, CFRangeMake(0, term.utf16.count)) else {
            return nil
        }
        let rawText = unmanaged.takeRetainedValue() as String
        guard !rawText.isEmpty else { return nil }

        let entry = parseRawDefinition(rawText, word: term)
        return LookupResult(query: query, entries: [entry], sourceID: id, fetchedAt: Date())
    }

    private func parseRawDefinition(_ text: String, word: String) -> DictionaryEntry {
        var body = text
        var etymology: String? = nil

        for marker in ["ETIMOLOGÍA ", "ETYMOLOGY ", "Origin\n", "Origin "] {
            if let range = body.range(of: marker, options: .caseInsensitive) {
                etymology = String(body[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                body = String(body[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }

        let lowWord = word.lowercased()
        let lowBody = body.lowercased()
        if lowBody.hasPrefix(lowWord) {
            body = String(body.dropFirst(word.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix("|") {
                if let close = body.dropFirst().firstIndex(of: "|") {
                    body = String(body[body.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return DictionaryEntry(
            headword: word, pronunciation: nil, partOfSpeech: nil,
            definitions: [body], etymology: etymology, exampleSentences: []
        )
    }
}

// MARK: - WiktionarySource

struct WiktionarySource: DictionarySource {
    let id = "wiktionary"
    let displayName = "Wiktionary"
    let requiresNetwork = true

    func lookup(_ query: LookupQuery) async throws -> LookupResult? {
        let prefersNative = SourcePreferences().prefersNativeDefinitions

        // For non-English with native preference: try wikitext parser on native Wiktionary
        if query.language != .english && prefersNative {
            if let result = try await fetchNativeWikitext(query: query) {
                return result
            }
        }

        // REST API: try language-specific first, then English fallback
        if let result = try await fetchFromRESTAPI(query: query, wikiLang: query.language.rawValue) {
            return result
        }
        if query.language != .english {
            if let result = try await fetchFromRESTAPI(query: query, wikiLang: "en") {
                return result
            }
        }
        return nil
    }

    // MARK: Native wikitext parser (es/ja/hi.wiktionary.org)

    private func fetchNativeWikitext(query: LookupQuery) async throws -> LookupResult? {
        let encoded = query.word.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query.word
        let lang = query.language.rawValue
        let urlString = "https://\(lang).wiktionary.org/w/api.php?action=parse&page=\(encoded)&format=json&prop=wikitext"
        guard let url = URL(string: urlString) else { return nil }

        var request = URLRequest(url: url)
        request.setValue("Lexy/1.0 (macOS dictionary app)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch { return nil }

        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parse = json["parse"] as? [String: Any],
              let wikitextObj = parse["wikitext"] as? [String: Any],
              let text = wikitextObj["*"] as? String else { return nil }

        guard text.count < 80000 else { return nil }
        return parseWikitext(text, query: query)
    }

    private func parseWikitext(_ text: String, query: LookupQuery) -> LookupResult? {
        let lines = text.components(separatedBy: "\n")
        var entries: [DictionaryEntry] = []
        var currentPOS: String? = nil
        var currentDefs: [String] = []

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            // Level 3-4 headers: POS sections (space-insensitive: ===X=== or === X ===)
            if let headerContent = parseHeader(trimmed, levels: 3...4) {
                if !currentDefs.isEmpty {
                    entries.append(makeEntry(query: query, pos: currentPOS, defs: currentDefs))
                    currentDefs = []
                }
                let cleaned = cleanWikiMarkup(headerContent)
                if isNonPOSHeading(cleaned) {
                    currentPOS = nil
                } else if !cleaned.isEmpty {
                    currentPOS = cleaned
                }
            }
            // Definition: ;N: text
            else if trimmed.hasPrefix(";") {
                let content = String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                let withoutNum = content.replacingOccurrences(
                    of: #"^\d+\s*(?:\{\{[^}]*\}\}\s*)?:?\s*"#, with: "", options: .regularExpression)
                let cleaned = cleanWikiMarkup(withoutNum)
                if !cleaned.isEmpty && cleaned.count > 2 {
                    currentDefs.append(cleaned)
                }
            }
            // Definition: # text (not sub-items)
            else if trimmed.hasPrefix("# ") && !trimmed.hasPrefix("## ") && !trimmed.hasPrefix("#*") && !trimmed.hasPrefix("#:") {
                let def = String(trimmed.dropFirst(2))
                let cleaned = cleanWikiMarkup(def)
                if !cleaned.isEmpty && cleaned.count > 2 {
                    currentDefs.append(cleaned)
                }
            }
        }

        if !currentDefs.isEmpty {
            entries.append(makeEntry(query: query, pos: currentPOS, defs: currentDefs))
        }

        guard !entries.isEmpty else { return nil }
        return LookupResult(query: query, entries: entries, sourceID: "wiktionary", fetchedAt: Date())
    }

    private func makeEntry(query: LookupQuery, pos: String?, defs: [String]) -> DictionaryEntry {
        DictionaryEntry(
            headword: query.word, pronunciation: nil, partOfSpeech: pos,
            definitions: defs, etymology: nil, exampleSentences: []
        )
    }

    private func parseHeader(_ line: String, levels: ClosedRange<Int>) -> String? {
        var leading = 0
        for c in line { if c == "=" { leading += 1 } else { break } }
        var trailing = 0
        for c in line.reversed() { if c == "=" { trailing += 1 } else { break } }
        let level = min(leading, trailing)
        guard levels.contains(level), line.count > level * 2 else { return nil }
        let start = line.index(line.startIndex, offsetBy: level)
        let end = line.index(line.endIndex, offsetBy: -level)
        return String(line[start..<end]).trimmingCharacters(in: .whitespaces)
    }

    private func isNonPOSHeading(_ heading: String) -> Bool {
        let lower = heading.lowercased()
        let englishKeywords = ["etimol", "etymol", "pronun", "conjug", "declin",
                               "refran", "inform", "véase", "relac", "translat",
                               "anagram", "see also", "related", "deriv", "compound"]
        if englishKeywords.contains(where: lower.contains) { return true }
        // Japanese non-POS section markers
        let jaMarkers = ["発音", "活用", "語源", "翻訳", "関連語", "派生語",
                         "成句", "熟語", "参照", "用例"]
        if jaMarkers.contains(where: heading.contains) { return true }
        // Hindi non-POS section markers
        let hiMarkers = ["उच्चारण", "व्युत्पत्ति", "अनुवाद"]
        if hiMarkers.contains(where: heading.contains) { return true }
        return false
    }

    private func cleanWikiMarkup(_ text: String) -> String {
        var r = text
        r = r.replacingOccurrences(of: #"\{\{plm\|([^}|]+)(?:\|[^}]*)?\}\}"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\{\{ucf\|([^}|]+)(?:\|[^}]*)?\}\}"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\{\{ámbito\|([^}]+)\}\}"#, with: "($1)", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\{\{lengua\|([^}]+)\}\}"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\{\{([^}|]+)\|[^}]*\}\}"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\{\{[^}]*\}\}"#, with: "", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\[\[[^|\]]*\|([^\]]+)\]\]"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: #"\[\[([^\]]+)\]\]"#, with: "$1", options: .regularExpression)
        r = r.replacingOccurrences(of: "'''", with: "")
        r = r.replacingOccurrences(of: "''", with: "")
        r = r.replacingOccurrences(of: #"<[^>]+>"#, with: "", options: .regularExpression)
        return r.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: REST API (reliable on en.wiktionary.org)

    private func fetchFromRESTAPI(query: LookupQuery, wikiLang: String) async throws -> LookupResult? {
        let encoded = query.word
            .replacingOccurrences(of: " ", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query.word
        guard let url = URL(string: "https://\(wikiLang).wiktionary.org/api/rest_v1/page/definition/\(encoded)") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.setValue("Lexy/1.0 (macOS dictionary app)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch let urlError as URLError where urlError.code == .notConnectedToInternet || urlError.code == .networkConnectionLost {
            throw LookupError.networkUnavailable
        }

        guard let http = response as? HTTPURLResponse else { return nil }
        switch http.statusCode {
        case 200: break
        case 404: return nil
        case 429: throw LookupError.rateLimited
        default: return nil
        }

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }

        if let langEntries = json[query.language.rawValue] as? [[String: Any]] {
            return parseRESTEntries(langEntries, query: query)
        }
        for (_, value) in json where value is [[String: Any]] {
            if let entries = value as? [[String: Any]] {
                return parseRESTEntries(entries, query: query)
            }
        }
        return nil
    }

    private func parseRESTEntries(_ sections: [[String: Any]], query: LookupQuery) -> LookupResult? {
        var entries: [DictionaryEntry] = []

        for section in sections {
            let partOfSpeech = section["partOfSpeech"] as? String
            guard let definitions = section["definitions"] as? [[String: Any]] else { continue }

            var defs: [String] = []
            var examples: [String] = []

            for def in definitions {
                if let defText = def["definition"] as? String {
                    let cleaned = stripHTML(defText)
                    if !cleaned.isEmpty { defs.append(cleaned) }
                }
                if let parsedExamples = def["parsedExamples"] as? [[String: Any]] {
                    for ex in parsedExamples {
                        if let example = ex["example"] as? String {
                            examples.append(stripHTML(example))
                        }
                    }
                }
                if let exampleList = def["examples"] as? [String] {
                    examples.append(contentsOf: exampleList.map { stripHTML($0) })
                }
            }

            guard !defs.isEmpty else { continue }
            entries.append(DictionaryEntry(
                headword: query.word, pronunciation: nil, partOfSpeech: partOfSpeech,
                definitions: defs, etymology: nil, exampleSentences: examples
            ))
        }

        guard !entries.isEmpty else { return nil }
        return LookupResult(query: query, entries: entries, sourceID: "wiktionary", fetchedAt: Date())
    }

    private func stripHTML(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

// MARK: - ConjugationTable

struct ConjugationTable: Equatable {
    let title: String
    let rows: [[Cell]]

    struct Cell: Equatable {
        let text: String
        let isHeader: Bool
    }
}

// MARK: - ConjugationSource

struct ConjugationSource {
    static func fetch(for query: LookupQuery) async -> ConjugationTable? {
        let encoded = query.word
            .replacingOccurrences(of: " ", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query.word
        let urlString = "https://en.wiktionary.org/w/api.php?action=parse&page=\(encoded)&prop=text&format=json"
        guard let url = URL(string: urlString) else { return nil }

        var req = URLRequest(url: url)
        req.setValue("Lexy/1.0 (macOS dictionary app)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let parse = json["parse"] as? [String: Any],
              let textObj = parse["text"] as? [String: Any],
              let html = textObj["*"] as? String else { return nil }

        return extractInflectionTable(html: html, language: query.language, word: query.word)
    }

    private static func languageHeadline(_ language: Language) -> String {
        switch language {
        case .english: "English"
        case .spanish: "Spanish"
        case .japanese: "Japanese"
        case .hindi: "Hindi"
        }
    }

    private static func extractInflectionTable(html: String, language: Language, word: String) -> ConjugationTable? {
        let headline = languageHeadline(language)
        let langMarker = "id=\"\(headline)\""
        guard let langRange = html.range(of: langMarker) else { return nil }

        let afterLang = langRange.upperBound
        let nextH2 = html.range(of: "<h2", range: afterLang..<html.endIndex)
        let sectionEnd = nextH2?.lowerBound ?? html.endIndex
        let section = String(html[afterLang..<sectionEnd])

        guard let tableHTML = findFirstInflectionTable(in: section) else { return nil }
        guard let rows = parseTableRows(tableHTML) else { return nil }
        guard rows.contains(where: { $0.count >= 2 }) else { return nil }

        let titleText = extractTitle(from: section, near: tableHTML) ?? "Inflection of \(word)"
        return ConjugationTable(title: titleText, rows: rows)
    }

    private static func findFirstInflectionTable(in html: String) -> String? {
        let patterns = [
            #"<table[^>]*class=\"[^\"]*inflection[^\"]*\"[^>]*>"#,
            #"<table[^>]*class=\"[^\"]*es-conj[^\"]*\"[^>]*>"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let nsrange = NSRange(html.startIndex..., in: html)
            guard let match = regex.firstMatch(in: html, range: nsrange),
                  let openRange = Range(match.range, in: html) else { continue }
            guard let close = html.range(of: "</table>", range: openRange.upperBound..<html.endIndex) else { continue }
            return String(html[openRange.lowerBound..<close.upperBound])
        }
        return nil
    }

    private static func extractTitle(from section: String, near tableHTML: String) -> String? {
        // Look for <div class="NavHead">...</div> just before the table, or a preceding heading.
        if let tableRange = section.range(of: tableHTML),
           let navHeadRange = section.range(of: #"<div[^>]*class=\"[^\"]*NavHead[^\"]*\"[^>]*>([\s\S]*?)</div>"#,
                                            options: .regularExpression,
                                            range: section.startIndex..<tableRange.lowerBound) {
            let raw = String(section[navHeadRange])
            return stripHTML(raw)
        }
        return nil
    }

    private static func parseTableRows(_ html: String) -> [[ConjugationTable.Cell]]? {
        guard let rowRegex = try? NSRegularExpression(pattern: #"<tr[^>]*>([\s\S]*?)</tr>"#) else { return nil }
        let nsrange = NSRange(html.startIndex..., in: html)
        var rows: [[ConjugationTable.Cell]] = []
        rowRegex.enumerateMatches(in: html, range: nsrange) { match, _, _ in
            guard let match = match, match.numberOfRanges >= 2,
                  let r = Range(match.range(at: 1), in: html) else { return }
            let cells = parseCells(String(html[r]))
            if !cells.isEmpty { rows.append(cells) }
        }
        return rows.isEmpty ? nil : rows
    }

    private static func parseCells(_ rowHTML: String) -> [ConjugationTable.Cell] {
        guard let regex = try? NSRegularExpression(pattern: #"<(th|td)[^>]*>([\s\S]*?)</\1>"#) else { return [] }
        let nsrange = NSRange(rowHTML.startIndex..., in: rowHTML)
        var cells: [ConjugationTable.Cell] = []
        regex.enumerateMatches(in: rowHTML, range: nsrange) { match, _, _ in
            guard let match = match, match.numberOfRanges >= 3,
                  let tagRange = Range(match.range(at: 1), in: rowHTML),
                  let contentRange = Range(match.range(at: 2), in: rowHTML) else { return }
            let isHeader = (rowHTML[tagRange] == "th")
            let text = cleanCellContent(String(rowHTML[contentRange]))
            cells.append(ConjugationTable.Cell(text: text, isHeader: isHeader))
        }
        return cells
    }

    private static func cleanCellContent(_ html: String) -> String {
        var s = html
        s = s.replacingOccurrences(of: #"<br\s*/?>"#, with: " / ", options: .regularExpression)
        s = stripHTML(s)
        // Collapse repeated " / " separators
        s = s.replacingOccurrences(of: #"\s*/\s*/\s*"#, with: " / ", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func stripHTML(_ html: String) -> String {
        var s = html
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "&amp;", with: "&")
        s = s.replacingOccurrences(of: "&lt;", with: "<")
        s = s.replacingOccurrences(of: "&gt;", with: ">")
        s = s.replacingOccurrences(of: "&quot;", with: "\"")
        s = s.replacingOccurrences(of: "&#39;", with: "'")
        s = s.replacingOccurrences(of: "&#160;", with: " ")
        s = s.replacingOccurrences(of: "&nbsp;", with: " ")
        return s
    }
}

// MARK: - WikipediaSentencesSource

struct WikipediaSentencesSource: DictionarySource {
    let id = "wikipedia.sentences"
    let displayName = "Wikipedia Examples"
    let requiresNetwork = true

    func lookup(_ query: LookupQuery) async throws -> LookupResult? {
        // Full-text search w/ stemming - finds conjugated forms (ponía, puso, pongo for "poner")
        let sentences = await searchSentences(query: query)
        guard !sentences.isEmpty else { return nil }

        let entry = DictionaryEntry(
            headword: query.word, pronunciation: nil, partOfSpeech: nil,
            definitions: [], etymology: nil, exampleSentences: sentences
        )
        return LookupResult(query: query, entries: [entry], sourceID: id, fetchedAt: Date())
    }

    private func searchSentences(query: LookupQuery) async -> [String] {
        let lang = query.language.rawValue
        let term = query.word.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? query.word
        let urlString = "https://\(lang).wikipedia.org/w/api.php?action=query&list=search&srsearch=\(term)&srprop=snippet&srlimit=15&format=json"
        guard let url = URL(string: urlString) else { return [] }

        var request = URLRequest(url: url)
        request.setValue("Lexy/1.0 (macOS dictionary app)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let queryResult = json["query"] as? [String: Any],
              let search = queryResult["search"] as? [[String: Any]] else { return [] }

        // Collect stems matched by Wikipedia's CirrusSearch (variants of the query word)
        var matchedForms = Set<String>()
        var rawSnippets: [String] = []
        for hit in search {
            guard let snippet = hit["snippet"] as? String else { continue }
            rawSnippets.append(snippet)
            for form in extractHighlightedForms(snippet) {
                matchedForms.insert(form.lowercased())
            }
        }
        matchedForms.insert(query.word.lowercased())

        var sentences: [String] = []
        var seen = Set<String>()
        for snippet in rawSnippets {
            for sentence in sentencesFromSnippet(snippet, matchedForms: matchedForms) {
                let normalized = sentence.lowercased()
                guard !seen.contains(normalized) else { continue }
                seen.insert(normalized)
                sentences.append(sentence)
                if sentences.count >= 6 { return sentences }
            }
        }
        return sentences
    }

    private func extractHighlightedForms(_ snippet: String) -> [String] {
        var forms: [String] = []
        let pattern = #"<span class=\"searchmatch\">([^<]+)</span>"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(snippet.startIndex..., in: snippet)
        regex.enumerateMatches(in: snippet, range: range) { match, _, _ in
            guard let match = match, match.numberOfRanges >= 2,
                  let r = Range(match.range(at: 1), in: snippet) else { return }
            forms.append(String(snippet[r]))
        }
        return forms
    }

    private func sentencesFromSnippet(_ snippet: String, matchedForms: Set<String>) -> [String] {
        let cleaned = decodeAndStripHTML(snippet)
        // Snippets use " ... " for elisions and "&#32;" between fragments.
        let fragments = cleaned.components(separatedBy: " ... ")
            .flatMap { $0.components(separatedBy: "...") }

        var results: [String] = []
        for fragment in fragments {
            let trimmed = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count > 20 else { continue }

            // Split into sentence-like chunks; keep ones containing a matched form.
            let parts = splitIntoSentences(trimmed)
            for raw in parts {
                let sentence = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard sentence.count >= 25, sentence.count <= 280 else { continue }
                let lower = sentence.lowercased()
                let containsForm = matchedForms.contains { form in
                    lower.range(of: "\\b\(NSRegularExpression.escapedPattern(for: form))\\b",
                                options: .regularExpression) != nil
                }
                guard containsForm else { continue }
                results.append(finalizeSentence(sentence))
            }
        }
        return results
    }

    private func splitIntoSentences(_ text: String) -> [String] {
        var sentences: [String] = []
        var current = ""
        for char in text {
            current.append(char)
            if char == "." || char == "!" || char == "?" || char == "。" {
                sentences.append(current)
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespaces).isEmpty {
            sentences.append(current)
        }
        return sentences
    }

    private func finalizeSentence(_ s: String) -> String {
        var out = s
        let last = out.last
        if last != "." && last != "!" && last != "?" && last != "。" {
            out += "."
        }
        return out
    }

    private func decodeAndStripHTML(_ html: String) -> String {
        html.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#032;", with: " ")
            .replacingOccurrences(of: "&#32;", with: " ")
            .replacingOccurrences(of: "&nbsp;", with: " ")
    }
}

// MARK: - Romaji Converter

struct RomajiConverter {
    static func isRomaji(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0 == "'" || $0 == "-") }
    }

    static func toHiragana(_ romaji: String) -> String {
        var result = ""
        var input = romaji.lowercased()

        while !input.isEmpty {
            var matched = false

            // 3-character syllables
            if input.count >= 3 {
                let three = String(input.prefix(3))
                if let h = threeMap[three] {
                    result += h
                    input = String(input.dropFirst(3))
                    matched = true
                }
            }

            // 2-character syllables
            if !matched && input.count >= 2 {
                let two = String(input.prefix(2))
                if let h = twoMap[two] {
                    result += h
                    input = String(input.dropFirst(2))
                    matched = true
                }
                // Double consonant → っ (but not "nn")
                else if let first = two.first, let second = two.last, first == second,
                        first.isLetter && !"aiueon".contains(first) {
                    result += "っ"
                    input = String(input.dropFirst(1))
                    matched = true
                }
            }

            // 1-character
            if !matched {
                let one = String(input.prefix(1))
                if let h = oneMap[one] {
                    result += h
                } else {
                    result += one
                }
                input = String(input.dropFirst(1))
            }
        }
        return result
    }

    private static let threeMap: [String: String] = [
        "shi": "し", "chi": "ち", "tsu": "つ", "sha": "しゃ", "shu": "しゅ", "sho": "しょ",
        "cha": "ちゃ", "chu": "ちゅ", "cho": "ちょ",
        "kya": "きゃ", "kyu": "きゅ", "kyo": "きょ",
        "nya": "にゃ", "nyu": "にゅ", "nyo": "にょ",
        "hya": "ひゃ", "hyu": "ひゅ", "hyo": "ひょ",
        "mya": "みゃ", "myu": "みゅ", "myo": "みょ",
        "rya": "りゃ", "ryu": "りゅ", "ryo": "りょ",
        "gya": "ぎゃ", "gyu": "ぎゅ", "gyo": "ぎょ",
        "bya": "びゃ", "byu": "びゅ", "byo": "びょ",
        "pya": "ぴゃ", "pyu": "ぴゅ", "pyo": "ぴょ",
        "jya": "じゃ", "jyu": "じゅ", "jyo": "じょ",
    ]

    private static let twoMap: [String: String] = [
        "ka": "か", "ki": "き", "ku": "く", "ke": "け", "ko": "こ",
        "sa": "さ", "si": "し", "su": "す", "se": "せ", "so": "そ",
        "ta": "た", "ti": "ち", "tu": "つ", "te": "て", "to": "と",
        "na": "な", "ni": "に", "nu": "ぬ", "ne": "ね", "no": "の",
        "ha": "は", "hi": "ひ", "fu": "ふ", "hu": "ふ", "he": "へ", "ho": "ほ",
        "ma": "ま", "mi": "み", "mu": "む", "me": "め", "mo": "も",
        "ya": "や", "yu": "ゆ", "yo": "よ",
        "ra": "ら", "ri": "り", "ru": "る", "re": "れ", "ro": "ろ",
        "wa": "わ", "wo": "を",
        "ga": "が", "gi": "ぎ", "gu": "ぐ", "ge": "げ", "go": "ご",
        "za": "ざ", "ji": "じ", "zi": "じ", "zu": "ず", "ze": "ぜ", "zo": "ぞ",
        "da": "だ", "de": "で", "do": "ど",
        "ba": "ば", "bi": "び", "bu": "ぶ", "be": "べ", "bo": "ぼ",
        "pa": "ぱ", "pi": "ぴ", "pu": "ぷ", "pe": "ぺ", "po": "ぽ",
        "ja": "じゃ", "ju": "じゅ", "jo": "じょ",
        "nn": "ん", "n'": "ん",
    ]

    private static let oneMap: [String: String] = [
        "a": "あ", "i": "い", "u": "う", "e": "え", "o": "お", "n": "ん",
    ]
}

// MARK: - Spanish Accent Resolver

struct SpanishAccentResolver {
    /// Returns the accented form of a Spanish word if one exists in Wiktionary
    /// (e.g. "comunicacion" -> "comunicación"). Returns nil if no diacritic-different
    /// match exists.
    static func resolve(_ word: String) async -> String? {
        // Skip if the input already has any diacritics (or ñ).
        let folded = word.folding(options: .diacriticInsensitive, locale: Locale(identifier: "es"))
        guard folded == word else { return nil }
        guard !word.isEmpty else { return nil }

        let encoded = word.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? word
        let urlString = "https://es.wiktionary.org/w/api.php?action=opensearch&search=\(encoded)&limit=10&namespace=0&format=json"
        guard let url = URL(string: urlString) else { return nil }

        var req = URLRequest(url: url)
        req.setValue("Lexy/1.0 (macOS dictionary app)", forHTTPHeaderField: "User-Agent")

        guard let (data, response) = try? await URLSession.shared.data(for: req),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }

        // opensearch format: [searchTerm, [titles], [descriptions], [urls]]
        guard let outer = try? JSONSerialization.jsonObject(with: data) as? [Any],
              outer.count >= 2,
              let titles = outer[1] as? [String] else { return nil }

        let target = word.lowercased()
        for title in titles {
            let titleFolded = title.folding(options: .diacriticInsensitive,
                                            locale: Locale(identifier: "es")).lowercased()
            if titleFolded == target && title.lowercased() != target {
                return title
            }
        }
        return nil
    }
}

// MARK: - LookupResult URL Helpers

extension LookupResult {
    var wiktionaryURL: URL? {
        let encoded = query.word
            .replacingOccurrences(of: " ", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query.word
        return URL(string: "https://\(query.language.rawValue).wiktionary.org/wiki/\(encoded)")
    }

    var wikipediaURL: URL? {
        let encoded = query.word
            .replacingOccurrences(of: " ", with: "_")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query.word
        return URL(string: "https://\(query.language.rawValue).wikipedia.org/wiki/\(encoded)")
    }

    var dictionaryAppURL: URL? {
        let encoded = query.word
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? query.word
        return URL(string: "dict:///\(encoded)")
    }
}
