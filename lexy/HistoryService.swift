import Foundation

final class HistoryService {
    private var cache: [String: LookupResult] = [:]
    private var order: [String] = []
    private let fileURL: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let appDir = appSupport.appendingPathComponent("lexy", isDirectory: true)
        try? FileManager.default.createDirectory(at: appDir, withIntermediateDirectories: true)
        fileURL = appDir.appendingPathComponent("history.json")
        load()
    }

    func find(_ query: LookupQuery) -> LookupResult? {
        cache[query.key]
    }

    func save(_ result: LookupResult) {
        let key = result.query.key
        order.removeAll { $0 == key }
        cache[key] = result
        order.append(key)
        persist()
    }

    func recent(limit: Int = 50) -> [LookupResult] {
        Array(order.suffix(limit).reversed().compactMap { cache[$0] })
    }

    func delete(_ query: LookupQuery) {
        let key = query.key
        cache.removeValue(forKey: key)
        order.removeAll { $0 == key }
        persist()
    }

    func clear() {
        cache.removeAll()
        order.removeAll()
        persist()
    }

    private func persist() {
        let results = order.compactMap { cache[$0] }
        guard let data = try? JSONEncoder().encode(results) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL),
              let results = try? JSONDecoder().decode([LookupResult].self, from: data) else { return }
        for result in results {
            let key = result.query.key
            cache[key] = result
            order.append(key)
        }
    }
}
