import Foundation

/// What the library counts: every item once, hidden items, shared albums and the trash left out (like Photos).
struct LibraryCounts: Equatable, Sendable {
    var photos = 0
    var videos = 0
    /// Photo and video files of the library in Drime ("Camera uploads", motion and edits included) and their size
    var drimeFiles = 0
    var drimeBytes: Int64 = 0
}

/// The rules that decide which files are one item: Live Photo motion, compressed copies, other forms of a photo.
/// Foundation only, no PhotoKit – scripts/check-catalog.swift tests them.
enum CatalogRules {
    // MARK: Names

    /// Part of the name of every compressed copy this app puts into Photos ("IMG_1234 (Drime preview).heic").
    static let marker = " (Drime preview)"

    /// Name of the original (without extension) when the file is a compressed copy, else nil. Knows what other apps
    /// make of the name: "… (Drime preview) (1).heic", "… (Drime preview) 2.heic", "…_(Drime_preview).heic".
    static func copiedStem(_ filename: String) -> String? {
        // cheap way out for nearly every file
        guard filename.utf8.contains(0x28), filename.range(of: "drime", options: .caseInsensitive) != nil else { return nil }
        for text in [marker, "_(Drime_preview)", "(Drime preview)"] {
            if let r = filename.range(of: text, options: .caseInsensitive) { return String(filename[..<r.lowerBound]) }
        }
        return nil
    }

    static func isCopy(_ filename: String) -> Bool { copiedStem(filename) != nil }

    /// "IMG_E1234.JPG" / "img_1234 (1).heic" → "img_1234"
    static func stem(_ name: String) -> String {
        var s = plainStem(name)
        if s.hasPrefix("img_e"), s.dropFirst(5).allSatisfy(\.isNumber) { s = "img_" + s.dropFirst(5) }
        return s
    }

    /// Lowercased name without extension and " (1)".
    static func plainStem(_ name: String) -> String {
        var s = (name as NSString).deletingPathExtension.lowercased()
        if s.hasSuffix(")"), let open = s.range(of: " (", options: .backwards) {
            let digits = s[open.upperBound...].dropLast()
            if !digits.isEmpty, digits.allSatisfy(\.isNumber) { s.removeSubrange(open.lowerBound...) }
        }
        return s
    }

    /// Apple's name of an edited rendition ("IMG_E1234")
    static func isEdited(_ name: String) -> Bool { plainStem(name) != stem(name) }

    /// iOS' names for a screen recording: "ScreenRecording_12-26-2026 10-15-30_1.MP4", before that "RPReplay_Final1700000000.MP4".
    /// For videos that are no longer on the iPhone; Photos itself tells for the others.
    static func isScreenRecording(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["rpreplay", "screenrecording", "screen recording", "bildschirmaufnahme"].contains { n.hasPrefix($0) }
    }

    // MARK: Time

    /// UTC offsets that are not whole hours (India, Nepal, Iran, central Australia, …), in seconds
    private static let oddOffsets: [TimeInterval] = [2.5, 3.5, 4.5, 5.5, 5.75, 6.5, 8.75, 9.5, 10.5, 12.75, 13.75].map { $0 * 3600 }

    /// Same capture moment within `slack` seconds. Some uploaders store local time as UTC, so a difference of a real
    /// time-zone offset (whole hours up to 14, and the half- and quarter-hour ones) counts as the same moment.
    static func sameMoment(_ a: Date, _ b: Date, slack: TimeInterval = 2) -> Bool {
        let d = abs(a.timeIntervalSince(b))
        guard d <= 14 * 3600 + slack else { return false }
        let r = d.truncatingRemainder(dividingBy: 3600)
        return r <= slack || r >= 3600 - slack || oddOffsets.contains { abs(d - $0) <= slack }
    }

    // MARK: Things that may be the same photo

    enum Ref: Hashable, Sendable {
        case local(String)     // iPhone item (localIdentifier)
        case record(String)    // backup record whose original is not on the iPhone (ledger key)
        case cloud(Int64)      // file in Drime no record claims
    }

    struct Thing: Sendable {
        var ref: Ref
        var name: String
        var video: Bool
        var date: Date?
        /// `date` is the capture time; false: only a file date, which can be anything
        var dated = true
        var ratio: Double?
        /// Lower = preferred when several match
        var rank = 0
        /// Only ever matched by name and time
        var exactOnly = false
        /// Videos: length in seconds
        var length: Double?
    }

    /// A clip clearly shorter than the original was trimmed: a video of its own, whatever its name and date say.
    static func trimmed(_ copy: Double?, of original: Double?) -> Bool {
        guard let copy, let original, copy > 0, original > 0 else { return false }
        return original - copy > 1.5
    }

    /// Things by name stem and kind, compared by capture time.
    struct Moments: Sendable {
        private var map: [String: [Thing]] = [:]
        init(_ things: [Thing] = []) { for t in things { add(t) } }

        private static func key(_ stem: String, _ video: Bool) -> String { stem + (video ? "|v" : "|p") }
        /// `stem`: when the name is a copy's, the original's stem
        mutating func add(_ t: Thing, stem: String? = nil) { map[Self.key(stem ?? CatalogRules.stem(t.name), t.video), default: []].append(t) }
        func all(_ stem: String, video: Bool) -> [Thing] { map[Self.key(stem, video)] ?? [] }
        func at(_ date: Date, _ stem: String, video: Bool, slack: TimeInterval = 2) -> [Thing] {
            all(stem, video: video).filter { $0.date.map { sameMoment($0, date, slack: slack) } ?? false }
        }
    }

    struct Match: Equatable, Sendable {
        var ref: Ref
        /// Same name stem and capture moment (false: the only possible original, by name)
        var exact: Bool
    }

    /// The original each compressed copy belongs to; a copy missing in the result has none and shows on its own –
    /// further copies of the same photo then belong to it. Copies are taken in the order given.
    static func fold(_ copies: [Thing], into originals: [Thing]) -> [Ref: Match] {
        guard !copies.isEmpty else { return [:] }
        var index = Moments(originals)
        var out: [Ref: Match] = [:]
        for c in copies {
            guard let name = copiedStem(c.name) else { continue }
            let stem = CatalogRules.stem(name + ".x")   // ".x": a dot in the stem is not an extension
            if let m = original(of: c, stem: stem, in: index) { out[c.ref] = m } else { index.add(c, stem: stem) }
        }
        return out
    }

    private static func original(of c: Thing, stem: String, in index: Moments) -> Match? {
        if let date = c.date {
            let exact = index.at(date, stem, video: c.video).filter { !trimmed(c.length, of: $0.length) }.min { a, b in
                if a.rank != b.rank { return a.rank < b.rank }
                return abs(a.date!.timeIntervalSince(date)) < abs(b.date!.timeIntervalSince(date))
            }
            if let exact { return Match(ref: exact.ref, exact: true) }
        }
        // Name counters start again after 9999, so without the time only a single candidate will do – one whose date is
        // unknown or not far off – and never one with another shape. Everything known about it has to fit.
        let all = index.all(stem, video: c.video).filter { !$0.exactOnly }
        guard let only = all.first, all.allSatisfy({ $0.ref == only.ref && couldBe(c, $0) }) else { return nil }
        return Match(ref: only.ref, exact: false)
    }

    private static func couldBe(_ c: Thing, _ o: Thing) -> Bool {
        if trimmed(c.length, of: o.length) { return false }
        if let a = o.ratio, let b = c.ratio, a > 0, b > 0, abs(a / b - 1) > 0.03 { return false }
        if let a = o.date, let b = c.date, o.dated, c.dated, abs(a.timeIntervalSince(b)) > 36 * 3600 { return false }
        return true
    }

    // MARK: Live Photo motion

    struct CloudFile: Sendable {
        var id: Int64
        var folder: String
        var name: String
        var size: Int64
        var date: Date?
        var dated = true
    }

    /// The motion of a Live Photo is about 3 s: a larger video is a real one, whatever it is called.
    static let motionLimit: Int64 = 30_000_000
    /// Without a matching capture time only a clip this small counts as motion.
    static let undatedMotionLimit: Int64 = 12_000_000
    /// Still and motion are stamped up to a few seconds apart.
    static let motionSlack: TimeInterval = 5

    struct Motions: Equatable, Sendable {
        /// video → the still it moves (not an item of its own)
        var stillOf: [Int64: Int64] = [:]
        /// still → the video to play
        var motionOf: [Int64: Int64] = [:]
    }

    /// Pairs Live Photo stills with their motion, also across folders (album folder / phone folder) and for edited
    /// files (IMG_E1234). A real video that only shares the name counter keeps its place in the library: it was taken
    /// at another time or is too big.
    static func pairMotions(videos: [CloudFile], stills: [CloudFile]) -> Motions {
        var out = Motions()
        guard !videos.isEmpty else { return out }
        let wanted = Set(videos.map { stem($0.name) })
        var byStem: [String: [CloudFile]] = [:]
        for s in stills {
            let k = stem(s.name)
            if wanted.contains(k) { byStem[k, default: []].append(s) }
        }
        var best: [Int64: Int] = [:]   // still → score of its motion
        for v in videos.sorted(by: { $0.id < $1.id }) {
            var hit: (still: Int64, score: Int)?
            for s in (byStem[stem(v.name)] ?? []).sorted(by: { $0.id < $1.id }) {
                if let n = motionScore(v, s), n > (hit?.score ?? 0) { hit = (s.id, n) }
            }
            guard let hit else { continue }
            out.stillOf[v.id] = hit.still
            if hit.score > best[hit.still] ?? 0 { best[hit.still] = hit.score; out.motionOf[hit.still] = v.id }
        }
        return out
    }

    private static func motionScore(_ v: CloudFile, _ s: CloudFile) -> Int? {
        guard v.size <= motionLimit else { return nil }
        let sameName = (v.name as NSString).deletingPathExtension.lowercased() == (s.name as NSString).deletingPathExtension.lowercased()
        let sameFolder = v.folder == s.folder
        if let a = v.date, let b = s.date, sameMoment(a, b, slack: motionSlack) { return 10 + (sameName ? 4 : 0) + (sameFolder ? 2 : 0) }
        // No capture time to compare (only a file date): side by side under one name, and small enough
        let unknown = v.date == nil || s.date == nil || !v.dated || !s.dated
        return unknown && sameName && sameFolder && v.size > 0 && v.size <= undatedMotionLimit ? 1 : nil
    }

    /// The first and the last bytes of a movie: is it the clip of a Live Photo? Apple marks those ("still-image-time" says
    /// where the photo was taken, the content identifier which photo it is) and they are a few seconds long.
    /// Their index is small, so it is in one of the two parts; a movie whose index is not is a longer one.
    static func isLiveClip(head: Data, tail: Data) -> Bool {
        for d in [tail, head] {
            guard let m = d.range(of: Data("mvhd".utf8)), m.upperBound + 32 <= d.endIndex else { continue }
            let marks = ["still-image-time", "com.apple.quicktime.content.identifier"]
            guard marks.contains(where: { d.range(of: Data($0.utf8)) != nil }) else { return false }
            func number(_ at: Int, _ n: Int) -> UInt64 { d[(m.upperBound + at)..<(m.upperBound + at + n)].reduce(0) { $0 << 8 | UInt64($1) } }
            let long = d[m.upperBound] == 1
            let scale = number(long ? 20 : 12, 4), length = number(long ? 24 : 16, long ? 8 : 4)
            return scale > 0 && length > 0 && Double(length) / Double(scale) <= 6
        }
        return false
    }

    // MARK: Space in Drime

    /// The bar of the Drime storage: how wide the photos and everything else are drawn, in a bar of this width.
    /// What is there stays visible, however large the plan is.
    static func spaceBar(photos: Int64, used: Int64, total: Int64, width: Double, least: Double = 5) -> (photos: Double, other: Double) {
        let photos = max(0, photos), other = max(0, used - photos), all = max(total, photos + other)
        guard all > 0, width > 0 else { return (0, 0) }
        func part(_ b: Int64) -> Double { b > 0 ? max(least, width * Double(b) / Double(all)) : 0 }
        var p = part(photos), o = part(other)
        if p + o > width { if p > o { p = max(0, width - o) } else { o = max(0, width - p) } }
        return (p, o)
    }

    // MARK: Counting

    /// Visible items (ID, is a video) and the library's files in Drime (entry ID → size).
    static func count(_ items: [(id: String, video: Bool)], files: [Int64: Int64]) -> LibraryCounts {
        var c = LibraryCounts(), seen = Set<String>()
        for i in items where seen.insert(i.id).inserted { if i.video { c.videos += 1 } else { c.photos += 1 } }
        c.drimeFiles = files.count
        c.drimeBytes = files.values.reduce(0) { $0 + max(0, $1) }
        return c
    }
}

/// Which photos and videos in Photos are the same file more than once (`Duplicates`). Only exact copies: pictures that just look
/// alike (a series, another size) can each be worth keeping.
enum DuplicateRules {
    /// What is known about an item without opening its files
    struct Look: Sendable {
        var id: String
        var video: Bool
        var width: Int, height: Int
        var durationMs: Int?
        var taken: Date
        /// SHA-256 of the original, when the backup has read it
        var sha: String?
    }

    /// Items worth a closer look: the same shape and length, and known to be the same file or taken in the same second.
    static func suspects(_ all: [Look]) -> [[String]] {
        struct Shape: Hashable { let video: Bool, width: Int, height: Int, ms: Int }
        enum Sign: Hashable { case sha(Shape, String), second(Shape, Int) }
        var first: [Sign: Int] = [:]
        var parent = Array(all.indices)
        func root(_ x: Int) -> Int { var r = x; while parent[r] != r { parent[r] = parent[parent[r]]; r = parent[r] }; return r }
        for (i, l) in all.enumerated() where l.width > 0 && l.height > 0 {
            let shape = Shape(video: l.video, width: l.width, height: l.height, ms: l.durationMs ?? 0)
            var signs = [Sign.second(shape, Int(l.taken.timeIntervalSince1970.rounded(.down)))]
            if let s = l.sha { signs.append(.sha(shape, s)) }
            for s in signs {
                if let j = first[s] { parent[root(i)] = root(j) } else { first[s] = i }
            }
        }
        return Dictionary(grouping: all.indices, by: root).values.filter { $0.count > 1 }.map { $0.map { all[$0].id }.sorted() }.sorted { $0[0] < $1[0] }
    }

    /// One of several exact copies
    struct Copy: Sendable {
        var id: String
        var taken: Date
        var backedUp = false
        var favorite = false
        var caption = false
        var albums = 0
        /// Other versions of the photo in Drime that belong to this copy: they would go with it
        var versions: Set<Int64> = []
    }

    /// The copy to keep, and those that can go. A copy with versions in Drime that the kept one does not have stays as well.
    static func choose(_ copies: [Copy]) -> (keep: String, go: [String])? {
        func rank(_ c: Copy) -> [Int] { [c.versions.count, c.backedUp ? 1 : 0, c.favorite ? 1 : 0, c.caption ? 1 : 0, c.albums] }
        let sorted = copies.sorted { a, b in
            let x = rank(a), y = rank(b)
            if x != y { return y.lexicographicallyPrecedes(x) }
            return (a.taken, a.id) < (b.taken, b.id)
        }
        guard let keep = sorted.first else { return nil }
        let go = sorted.dropFirst().filter { $0.versions.isSubset(of: keep.versions) }.map(\.id)
        return go.isEmpty ? nil : (keep.id, go)
    }

    /// The captions of all copies in one: nothing that was written is lost, nothing is said twice.
    static func caption(_ keep: String?, _ others: [String?]) -> String? {
        var out: [String] = []
        for c in [keep] + others {
            guard let c = c?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty, !out.contains(c) else { continue }
            out.append(c)
        }
        return out.isEmpty ? nil : out.joined(separator: "\n")
    }
}
