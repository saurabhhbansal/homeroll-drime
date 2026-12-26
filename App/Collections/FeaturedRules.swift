import Foundation

/// Which photos the page of Featured Photos shows beside those of the row. Pure logic, checked without a simulator
/// (scripts/check-collections.swift).
enum FeaturedRules {
    /// The page shows about this many
    static let most = 200
    /// Below this, photos taken right after one another are shown too (a small library)
    static let few = 30

    struct Photo: Equatable {
        let id: String
        let date: Date
        let favorite: Bool
    }

    /// Up to `max` photos: one of each burst, favourites first in line for half of the places. `seed` decides which:
    /// the same seed always gives the same photos (one deleted or added changes nothing else), another one others.
    static func pick(_ list: [Photo], max: Int, seed: String) -> [String] {
        guard max > 0 else { return [] }
        var kept: [Photo] = [], near: [Photo] = []
        for p in list.sorted(by: { $0.date < $1.date }) {
            if let last = kept.last, p.date.timeIntervalSince(last.date) < 45, !p.favorite { near.append(p) } else { kept.append(p) }
        }
        func ranked(_ l: [Photo]) -> [Photo] {
            l.map { ($0, rank($0.id, seed)) }.sorted { $0.1 != $1.1 ? $0.1 < $1.1 : $0.0.id < $1.0.id }.map(\.0)
        }
        let favorites = ranked(kept.filter(\.favorite)), others = ranked(kept.filter { !$0.favorite })
        let first = favorites.prefix(Swift.max(max / 2, max - others.count))
        var out = first + others.prefix(max - first.count)
        if out.count < min(few, max) { out += ranked(near).prefix(min(few, max) - out.count) }
        return out.map(\.id)
    }

    /// Text-heavy like a photographed letter, form or menu (the limits of `TextHeavy`)
    static func isTextHeavy(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.split(separator: "\n").count >= 6 || text.count >= 80
    }

    /// A number that looks random but is the same at every start (Swift's own hashes are not)
    private static func rank(_ id: String, _ seed: String) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in seed.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        for b in id.utf8 { h = (h ^ UInt64(b)) &* 0x100_0000_01b3 }
        h = (h ^ (h >> 30)) &* 0xbf58_476d_1ce4_e5b9
        h = (h ^ (h >> 27)) &* 0x94d0_49bb_1331_11eb
        return h ^ (h >> 31)
    }
}
