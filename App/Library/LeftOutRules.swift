import Foundation

/// The photos of the albums a person excluded from All Photos. They are left out of the Library tab (All, Months, Years) and of what the
/// app picks by itself (memories, featured photos, Recent Days, widgets). Everything else keeps them: their albums, search, people,
/// map, trips, categories, the backup. One excluded album is enough, whatever other albums a photo is in.
/// Foundation only – scripts/check-collections.swift tests the rules.
struct LeftOut: Equatable, Sendable {
    /// item IDs
    private(set) var ids: Set<String> = []
    /// month ("2024-12-01") → how many of them it has
    private(set) var months: [String: Int] = [:]

    init() {}

    /// `month`: where an item stands in the library; nil: it is not in the library (deleted, hidden)
    init(_ members: some Sequence<String>, month: (String) -> String?) {
        for id in members {
            guard let m = month(id), ids.insert(id).inserted else { continue }
            months[m, default: 0] += 1
        }
    }

    /// Only the numbers: they are kept for the first frame of the next start, when the library has not been read yet.
    init(months: [String: Int]) { self.months = months }

    /// How many items of a month the Library shows
    func shown(_ month: String, of total: Int) -> Int { max(0, total - (months[month] ?? 0)) }

    func without<T>(_ list: [T], id: (T) -> String) -> [T] {
        ids.isEmpty ? list : list.filter { !ids.contains(id($0)) }
    }
}
