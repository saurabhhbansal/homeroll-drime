import Foundation

// Compile alongside App/Collections/SectionOrder.swift, FeaturedRules.swift and App/Library/LeftOutRules.swift. Runs without a simulator.
@main
enum CheckCollections {
    static func main() {
        let known = ["a", "b", "c", "d", "e"]
        // first start: the default order
        expect(SectionOrder.all("", known: known) == known, "default order")
        // a section that an update brings goes after its neighbour, unknown names and doubles drop out
        expect(SectionOrder.all("e,x,b,b,a", known: known) == ["e", "b", "c", "d", "a"], "new sections")
        expect(SectionOrder.all("c,b", known: ["n", "b", "c"]) == ["c", "b", "n"], "new first section")
        // a move among the shown sections leaves the hidden ones where they are
        expect(SectionOrder.merge(["a", "b", "c", "d", "e"], shown: ["e", "a", "c"]) == ["e", "b", "a", "d", "c"], "merge")
        expect(SectionOrder.merge(known, shown: known.reversed()) == known.reversed(), "nothing hidden")
        expect(SectionOrder.merge(known, shown: []) == known, "nothing shown")
        // nothing is ever lost or doubled
        for _ in 0..<500 {
            let all = known.shuffled(), shown = Array(all.shuffled().prefix(Int.random(in: 0...5)))
            let out = SectionOrder.merge(all, shown: shown)
            expect(out.sorted() == known && out.filter(shown.contains) == shown, "random move")
        }
        featured()
        leftOut()
        print("Passed collections checks")
    }

    /// The page of Featured Photos
    static func featured() {
        func photos(_ n: Int, apart: Double, favorite: (Int) -> Bool = { _ in false }) -> [FeaturedRules.Photo] {
            (0..<n).map { .init(id: "p\($0)", date: Date(timeIntervalSince1970: Double($0) * apart), favorite: favorite($0)) }
        }
        func pick(_ l: [FeaturedRules.Photo], _ max: Int, _ seed: String = "2026-12-26") -> [String] { FeaturedRules.pick(l, max: max, seed: seed) }
        let many = photos(5000, apart: 3600)
        let a = pick(many, 200)
        expect(a.count == 200 && Set(a).count == 200, "a full page, nothing twice")
        expect(a == pick(many.shuffled(), 200), "the same photos all day")
        expect(Set(a).intersection(pick(many, 200, "2026-12-27")).count < 60, "others the next day")
        expect(Set(a).subtracting(pick(many.filter { $0.id != a[0] }, 200)) == [a[0]], "a deleted photo changes nothing else")
        let thirds = a.compactMap { Int($0.dropFirst()) }.reduce(into: [0, 0, 0]) { $0[$1 * 3 / 5000] += 1 }
        expect(thirds.allSatisfy { $0 > 30 }, "from the whole library")
        // favourites: half of the places, more only when there is nothing else
        let some = photos(5000, apart: 3600) { $0 < 1000 }
        expect(pick(some, 200).filter { Int($0.dropFirst())! < 1000 }.count == 100, "half favourites")
        expect(pick(photos(500, apart: 3600) { _ in true }, 200).count == 200, "only favourites")
        // bursts: one of each; a small library shows the others too
        expect(pick(photos(5000, apart: 1), 200).count == 112, "one photo in 45 seconds")
        expect(pick(photos(36, apart: 0), 200).count == 30 && pick(photos(5, apart: 0), 200).count == 5, "small library")
        expect(pick(photos(36, apart: 0), 4).count == 4 && pick(many, 0).isEmpty && pick([], 200).isEmpty, "limits")
        expect(!FeaturedRules.isTextHeavy("") && !FeaturedRules.isTextHeavy("STOP\nExit 5"), "a sign")
        expect(FeaturedRules.isTextHeavy("a\nb\nc\nd\ne\nf") && FeaturedRules.isTextHeavy(String(repeating: "x", count: 80)), "a letter")
    }

    /// Albums excluded from All Photos
    static func leftOut() {
        let months = ["a": "2026-01-01", "b": "2026-01-01", "c": "2026-02-01"]
        // "x" is deleted or hidden; "b" is in two excluded albums
        let l = LeftOut(["a", "b", "x", "b", "c"]) { months[$0] }
        expect(l.ids == ["a", "b", "c"] && l.months == ["2026-01-01": 2, "2026-02-01": 1], "each photo once, no missing one")
        expect(l.shown("2026-01-01", of: 5) == 3 && l.shown("2026-02-01", of: 1) == 0 && l.shown("2026-03-01", of: 4) == 4, "numbers of the months")
        expect(l.shown("2026-01-01", of: 1) == 0, "never below zero while the numbers are of two builds")
        expect(l.without(["a", "d", "c"], id: { $0 }) == ["d"], "the others stay, in order")
        expect(LeftOut().without(["a"], id: { $0 }) == ["a"] && LeftOut().shown("2026-01-01", of: 2) == 2, "nothing excluded")
        let numbers = LeftOut(months: l.months)
        expect(numbers.ids.isEmpty && numbers.shown("2026-01-01", of: 5) == 3, "the numbers of the last use")
    }

    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        guard ok else { print("FAILED line \(line): \(what)"); exit(1) }
    }
}
