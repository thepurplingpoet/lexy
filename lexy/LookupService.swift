import Foundation

final class LookupService {
    private let primarySources: [DictionarySource]
    private let enrichmentSource: WikipediaSentencesSource?
    private let historyService: HistoryService
    private let sourcePreferences: SourcePreferences

    init(sources: [DictionarySource], historyService: HistoryService, sourcePreferences: SourcePreferences = SourcePreferences()) {
        var primary: [DictionarySource] = []
        var enrichment: WikipediaSentencesSource?
        for source in sources {
            if let wiki = source as? WikipediaSentencesSource {
                enrichment = wiki
            } else {
                primary.append(source)
            }
        }
        self.primarySources = primary
        self.enrichmentSource = enrichment
        self.historyService = historyService
        self.sourcePreferences = sourcePreferences
    }

    func lookup(_ query: LookupQuery) async throws -> LookupResult {
        let effectiveQueries = await expandedQueries(for: query)
        let enabledSources = primarySources.filter { sourcePreferences.isEnabled($0.id) }

        for effective in effectiveQueries {
            for source in enabledSources {
                do {
                    if let result = try await source.lookup(effective) {
                        var finalResult = result
                        finalResult = await enrich(finalResult)
                        historyService.save(finalResult)
                        return finalResult
                    }
                } catch {
                    continue
                }
            }
        }

        if let cached = historyService.find(query) {
            return cached
        }

        throw LookupError.notFound
    }

    private func expandedQueries(for query: LookupQuery) async -> [LookupQuery] {
        if query.language == .japanese && RomajiConverter.isRomaji(query.word) {
            let hiragana = RomajiConverter.toHiragana(query.word)
            if hiragana != query.word {
                return [LookupQuery(word: hiragana, language: .japanese), query]
            }
        }
        if query.language == .spanish {
            if let accented = await SpanishAccentResolver.resolve(query.word) {
                return [LookupQuery(word: accented, language: .spanish), query]
            }
        }
        return [query]
    }

    private func enrich(_ result: LookupResult) async -> LookupResult {
        guard let enrichment = enrichmentSource, sourcePreferences.isEnabled(enrichment.id) else {
            return result
        }
        guard let enrichResult = try? await enrichment.lookup(result.query) else {
            return result
        }
        let additionalSentences = enrichResult.entries.flatMap { $0.exampleSentences }
        guard !additionalSentences.isEmpty, !result.entries.isEmpty else {
            return result
        }

        var updated = result
        let first = updated.entries[0]
        updated.entries[0] = DictionaryEntry(
            headword: first.headword,
            pronunciation: first.pronunciation,
            partOfSpeech: first.partOfSpeech,
            definitions: first.definitions,
            etymology: first.etymology,
            exampleSentences: first.exampleSentences + additionalSentences
        )
        return updated
    }

    func recentHistory(limit: Int = 50) -> [LookupResult] {
        historyService.recent(limit: limit)
    }

    func deleteHistoryEntry(_ result: LookupResult) {
        historyService.delete(result.query)
    }

    func clearHistory() {
        historyService.clear()
    }
}
