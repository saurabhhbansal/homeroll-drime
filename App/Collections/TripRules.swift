import Foundation

/// What counts as a trip: photos away from home, abroad or not. Home is where photos are taken on the most days, not where most
/// photos are from: one wedding far away has more photos than a month at home. The towns around it are home as well, whatever
/// state or country they are in; another town of the same state may be a trip. (`scripts/check-trips.swift`)
enum TripRules {
    struct Shot: Sendable {
        let date: Date
        let lat: Double, lon: Double
        let city: String?, country: String?
    }
    struct Found: Equatable, Sendable {
        /// Indices into the photos given, oldest first
        let shots: [Int]
        /// The town in the home country, the country abroad; nil if neither is known
        let title: String?
    }

    /// Everything this near to home is home (km)
    static let around = 40.0
    /// A second home (family, work, a former one): photos in this many different months and on this share of the days of the first
    static let months = 6, share = 0.2
    /// A longer break ends a trip
    static let pause: TimeInterval = 4 * 86_400
    static let least = 3

    static func km(_ a: (lat: Double, lon: Double), _ b: (lat: Double, lon: Double)) -> Double {
        var dx = abs(a.lon - b.lon)
        if dx > 180 { dx = 360 - dx }
        let x = dx * cos((a.lat + b.lat) / 2 * .pi / 180), y = a.lat - b.lat
        return 111.2 * (x * x + y * y).squareRoot()
    }

    /// The middle of every home, the one with the most days first.
    static func homes(_ shots: [Shot]) -> [(lat: Double, lon: Double)] {
        struct Area { var lat = 0.0, lon = 0.0, n = 0.0, days = Set<Int>() }
        // squares of a quarter of a degree, at most 28 km wide
        var areas: [Int: Area] = [:]
        for s in shots {
            let key = Int((s.lat * 4).rounded(.down)) * 10_000 + Int((s.lon * 4).rounded(.down))
            areas[key, default: Area()].lat += s.lat
            areas[key]!.lon += s.lon; areas[key]!.n += 1
            areas[key]!.days.insert(Int((s.date.timeIntervalSince1970 / 86_400).rounded(.down)))
        }
        // from south to north, so that only a narrow band has to be looked at for what is near
        let all = areas.values.map { (at: (lat: $0.lat / $0.n, lon: $0.lon / $0.n), days: $0.days) }
            .sorted { ($0.at.lat, $0.at.lon) < ($1.at.lat, $1.at.lon) }
        var near = [[Int]](repeating: [], count: all.count), south = 0
        for i in all.indices {
            if Task.isCancelled { return [] }
            while all[i].at.lat - all[south].at.lat > around / 111 { south += 1 }
            near[i].append(i)
            for j in south..<i where km(all[i].at, all[j].at) <= around { near[i].append(j); near[j].append(i) }
        }
        var gone = Set<Int>(), out: [(lat: Double, lon: Double)] = [], most = 0
        while gone.count < all.count, !Task.isCancelled {
            var best: (days: Set<Int>, area: Int)?
            for i in all.indices where !gone.contains(i) {
                let around = near[i].filter { !gone.contains($0) }
                // the days together are never more than their sum: most areas need no closer look
                if let b = best, around.reduce(0, { $0 + all[$1].days.count }) < b.days.count { continue }
                let days = around.reduce(into: Set<Int>()) { $0.formUnion(all[$1].days) }
                // among squares that see the same days, the one with the most of its own is the middle
                if let b = best, (days.count, all[i].days.count) <= (b.days.count, all[b.area].days.count) { continue }
                best = (days, i)
            }
            guard let best else { break }
            if out.isEmpty { most = best.days.count } else {
                let seen = Set(best.days.map { $0 * 100 / 3044 })   // months of 30.44 days
                guard Double(best.days.count) >= share * Double(most), seen.count >= months else { break }
            }
            out.append(all[best.area].at)
            gone.formUnion(near[best.area])
        }
        return out
    }

    /// Newest first.
    static func trips(_ shots: [Shot]) -> [Found] {
        let homes = homes(shots)
        guard let first = homes.first else { return [] }
        func top(_ names: [String]) -> String? {
            Dictionary(grouping: names, by: { $0 }).max { ($0.value.count, $1.key) < ($1.value.count, $0.key) }?.key
        }
        let atHome = shots.map { s in homes.contains { km($0, (s.lat, s.lon)) <= around } }
        let homeCountry = top(shots.filter { km(first, ($0.lat, $0.lon)) <= around }.compactMap(\.country))
        var out: [Found] = [], cur: [Int] = [], country: String?
        func flush() {
            if cur.count >= least {
                let abroad = country != nil && country != homeCountry
                out.append(Found(shots: cur, title: (abroad ? country : top(cur.compactMap { shots[$0].city })) ?? country))
            }
            cur = []; country = nil
        }
        for i in shots.indices.sorted(by: { (shots[$0].date, $0) < (shots[$1].date, $1) }) {
            if Task.isCancelled { return [] }
            if atHome[i] { flush(); continue }
            let s = shots[i]
            if let l = cur.last, s.date.timeIntervalSince(shots[l].date) > pause { flush() }
            // out at sea there is no country: still the same trip
            if let c = s.country, let was = country, c != was { flush() }
            cur.append(i); country = s.country ?? country
        }
        flush()
        return out.reversed()
    }
}
