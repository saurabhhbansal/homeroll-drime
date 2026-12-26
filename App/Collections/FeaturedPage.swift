import Foundation

/// The photos of the Featured Photos page: those of the row in Collections and many more from the whole library.
@MainActor
enum FeaturedPage {
    /// Photos the analysis has not seen yet are looked at one by one; at most this many each time the page opens.
    nonisolated private static let checks = 60

    /// Calls `show` with the photos chosen so far, more than once while photos without an analysis are being checked.
    static func load(row: [Asset], timeline: TimelineStore, show: ([Asset]) -> Void) async {
        await timeline.loadAll()
        let all = timeline.allLoaded, account = timeline.account
        // the same photos stay out as in the row
        var out = await SensitiveFilter.ids()
        out.formUnion(await NotFeatured.assetIDs())
        out.formUnion(SensitiveFilter.known(all.map(\.id), account: account))
        out.formUnion(UserDefaults.standard.stringArray(forKey: "featured.removed") ?? [])
        out.formUnion(PhotoIndex.shared.tagged[PhotoIndex.tagPrefix + "Bildschirmfotos"] ?? [])
        for c in ["Belege", "Dokumente", "Handschrift", "QR-Codes"] { out.formUnion(VisionStore.shared.members(c)) }
        out.formUnion(PhotoIndex.shared.leftOut.ids)   // albums excluded from All Photos
        out.formUnion(row.map(\.id))   // on the page anyway
        let excluded = out, seed = MemoryPrefs.dayKey(Date()), room = max(0, FeaturedRules.most - row.count)

        let work = Task.detached(priority: .userInitiated) { () -> (seen: [String], open: [String]) in
            let analysis = VisionStore.shared.snapshot()
            var seen: [FeaturedRules.Photo] = [], open: [FeaturedRules.Photo] = []
            for a in all where a.isImage && !a.isHidden && a.trashedAt == nil && !excluded.contains(a.id) && !MemoryEngine.looksLikeScreenshot(a) {
                let p = FeaturedRules.Photo(id: a.id, date: a.date, favorite: a.isFavorite)
                if let text = analysis[a.id]?.text {
                    if !FeaturedRules.isTextHeavy(text) { seen.append(p) }
                } else { open.append(p) }
            }
            let picked = FeaturedRules.pick(seen, max: room, seed: seed)
            return (picked, FeaturedRules.pick(open, max: min(checks, room - picked.count), seed: seed))
        }
        let (seen, open) = await work.value
        guard !Task.isCancelled else { return }

        var ids = Set(row.map(\.id)).union(seen)
        func publish() {
            // by date; what was deleted or hidden meanwhile is gone
            var have = Set<String>()
            show((all + row).filter { ids.contains($0.id) && have.insert($0.id).inserted && PhotoIndex.shared.item($0.id)?.asset.isHidden == false }
                .sorted { $0.date < $1.date })
        }
        publish()
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var added = 0
        for id in open {
            guard let a = byID[id] else { continue }
            let heavy = await TextHeavy.check(a)
            guard !Task.isCancelled else { return }
            if !heavy { ids.insert(id); added += 1; if added % 20 == 0 { publish() } }
        }
        if added % 20 != 0 { publish() }
    }
}
