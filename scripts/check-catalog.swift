import Foundation

// Compile alongside App/Drime/CatalogRules.swift. Runs without a simulator.
@main
enum CheckCatalog {
    typealias R = CatalogRules
    static func main() {
        names(); moments(); copies(); motion(); clips(); screenRecordings(); counts(); duplicates()
        print("Passed catalog checks")
    }

    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        guard !ok else { return }
        print("FAILED (line \(line)): \(what)")
        exit(1)
    }

    static func duplicates() {
        typealias D = DuplicateRules
        func look(_ id: String, _ s: TimeInterval, sha: String? = nil, w: Int = 4032, video: Bool = false, ms: Int? = nil) -> D.Look {
            D.Look(id: id, video: video, width: w, height: 3024, durationMs: ms, taken: after(s), sha: sha)
        }
        expect(D.suspects([look("a", 0), look("b", 0.4), look("c", 5)]) == [["a", "b"]], "the same second")
        expect(D.suspects([look("a", 0, sha: "x"), look("b", 9_000, sha: "x"), look("c", 50, sha: "y")]) == [["a", "b"]], "the same file, another date")
        expect(D.suspects([look("a", 0, sha: "x"), look("b", 9_000, sha: "x"), look("c", 9_000)]) == [["a", "b", "c"]], "one not backed up yet joins them")
        expect(D.suspects([look("a", 0), look("b", 0, w: 2016), look("c", 0, video: true, ms: 900), look("d", 0, video: true, ms: 800)]).isEmpty, "another size, kind or length")
        expect(D.suspects([look("a", 0, w: 0), look("b", 0, w: 0)]).isEmpty, "nothing known about the size")
        func copy(_ id: String, _ s: TimeInterval = 0, _ edit: (inout D.Copy) -> Void = { _ in }) -> D.Copy { var c = D.Copy(id: id, taken: after(s)); edit(&c); return c }
        func chosen(_ l: [D.Copy]) -> [String]? { D.choose(l).map { [$0.keep] + $0.go } }
        expect(chosen([copy("a", 5), copy("b")]) == ["b", "a"], "the first one taken stays")
        expect(chosen([copy("a") { $0.favorite = true; $0.albums = 3 }, copy("b") { $0.backedUp = true }]) == ["b", "a"], "a backed-up copy before all")
        expect(chosen([copy("a"), copy("b") { $0.albums = 1 }, copy("c") { $0.favorite = true }]) == ["c", "b", "a"], "a favorite, then one in an album")
        expect(chosen([copy("a") { $0.backedUp = true }, copy("b") { $0.versions = [7] }]) == ["b", "a"], "versions in Drime stay with their copy")
        expect(chosen([copy("a") { $0.versions = [7] }, copy("b") { $0.versions = [8] }]) == nil, "each has versions of its own: both stay")
        expect(chosen([copy("a")]) == nil && chosen([]) == nil, "one is no duplicate")
        expect(D.caption(nil, ["Beach", nil, " Beach ", ""]) == "Beach" && D.caption("Me", ["You"]) == "Me\nYou" && D.caption(" ", [nil]) == nil, "captions")
    }

    static let t = Date(timeIntervalSince1970: 1_750_000_000)
    static func after(_ s: TimeInterval) -> Date { t.addingTimeInterval(s) }

    static func names() {
        for (name, stem) in [
            ("IMG_1234 (Drime preview).heic", "IMG_1234"), ("IMG_1234 (Drime preview) (1).heic", "IMG_1234"),
            ("IMG_1234 (Drime preview) 2.mp4", "IMG_1234"), ("IMG_1234_(Drime_preview).heic", "IMG_1234"),
            ("img_1234 (drime preview).HEIC", "img_1234"), ("IMG_1234 (1) (Drime preview).heic", "IMG_1234 (1)"),
            ("IMG_1234 (Drime preview) (Drime preview).heic", "IMG_1234"), ("(Drime preview).heic", "")
        ] { expect(R.copiedStem(name) == stem, name) }
        for name in ["IMG_1234.HEIC", "IMG_1234 (1).HEIC", "Drime preview.heic", "Drime (x).heic", ""] { expect(!R.isCopy(name), name) }
        for (name, stem) in [
            ("IMG_1234.HEIC", "img_1234"), ("IMG_E1234.JPG", "img_1234"), ("img_1234 (12).heic", "img_1234"), ("IMG_E1234 (1).MOV", "img_1234"),
            ("IMG_Eiffel.jpg", "img_eiffel"), ("Paris (a).jpg", "paris (a)"), ("a (b) (2).jpg", "a (b)"), ("x().jpg", "x()"), ("noext", "noext")
        ] { expect(R.stem(name) == stem, name) }
        expect(R.isEdited("IMG_E1234 (1).JPG") && !R.isEdited("IMG_1234 (1).JPG"), "edited name")
    }

    static func moments() {
        let same: [TimeInterval] = [0, 1.5, 3600, 7199, 19800, 20702, 50400, 34200]          // 5:30, 5:45, 14 h, 9:30
        for d in same { expect(R.sameMoment(t, after(d)) && R.sameMoment(after(d), t), "same \(d)") }
        let other: [TimeInterval] = [3, 60, 900, 1800, 2700, 4500, 18900, 54000, 86400]
        for d in other { expect(!R.sameMoment(t, after(d)), "other \(d)") }
        expect(R.sameMoment(t, after(4), slack: 5) && !R.sameMoment(t, after(6), slack: 5), "slack")
    }

    static func thing(_ ref: R.Ref, _ name: String, _ d: TimeInterval?, video: Bool = false, dated: Bool = true, ratio: Double? = nil,
                      rank: Int = 0, exactOnly: Bool = false) -> R.Thing {
        R.Thing(ref: ref, name: name, video: video, date: d.map(after), dated: dated, ratio: ratio, rank: rank, exactOnly: exactOnly)
    }

    static func copies() {
        let copy = thing(.local("c"), "IMG_1234 (Drime preview).heic", 0, ratio: 0.75)
        func one(_ originals: [R.Thing], _ c: R.Thing? = nil) -> R.Match? { let c = c ?? copy; return R.fold([c], into: originals)[c.ref] }
        // the same photo on the iPhone, freed, or in Drime (local time stored as UTC in a half-hour zone)
        expect(one([thing(.local("o"), "IMG_1234.HEIC", 0)]) == .init(ref: .local("o"), exact: true), "local")
        expect(one([thing(.record("r"), "IMG_1234 (1).HEIC", 1)]) == .init(ref: .record("r"), exact: true), "record")
        expect(one([thing(.cloud(1), "img_1234.jpg", 5.5 * 3600)]) == .init(ref: .cloud(1), exact: true), "half-hour zone")
        // the iPhone's original wins, then the lower rank
        expect(one([thing(.cloud(1), "IMG_1234.HEIC", 0, rank: 4), thing(.record("r"), "IMG_1234.HEIC", 0, rank: 1),
                    thing(.local("o"), "IMG_1234.HEIC", 0)])?.ref == .local("o"), "rank")
        // photo ≠ video, another name, nothing at all
        expect(one([thing(.cloud(1), "IMG_1234.MOV", 0, video: true)]) == nil, "kind")
        expect(one([thing(.cloud(1), "IMG_1235.HEIC", 0)]) == nil, "name")
        expect(one([]) == nil, "none")
        // counter reused: a photo with the same number taken another year is not the original
        expect(one([thing(.cloud(1), "IMG_1234.HEIC", 400 * 86400)]) == nil, "other year")
        expect(one([thing(.cloud(1), "IMG_1234.HEIC", 400 * 86400), thing(.cloud(2), "IMG_1234.HEIC", 0)])?.ref == .cloud(2), "right year")
        // no usable capture time: the only one with that name, if the shape fits
        expect(one([thing(.cloud(1), "IMG_1234.HEIC", 400 * 86400, dated: false)]) == .init(ref: .cloud(1), exact: false), "file date")
        expect(one([thing(.cloud(1), "IMG_1234.HEIC", nil)]) == .init(ref: .cloud(1), exact: false), "no date")
        expect(one([thing(.cloud(1), "IMG_1234.HEIC", nil), thing(.cloud(2), "IMG_1234.JPG", nil)]) == nil, "ambiguous")
        expect(one([thing(.local("o"), "IMG_1234.HEIC", 600, ratio: 1.5)]) == nil, "other shape")
        expect(one([thing(.record("r"), "IMG_1234.HEIC", 600, exactOnly: true)]) == nil, "exact only")
        expect(one([thing(.record("r"), "IMG_1234.HEIC", 0, exactOnly: true)])?.exact == true, "exact only, exact")
        // Drime's file date does not outweigh the capture time the record knows
        expect(one([thing(.record("r"), "IMG_1234.HEIC", 400 * 86400), thing(.record("r"), "IMG_1234.HEIC", 401 * 86400, dated: false)]) == nil, "known date")
        // a clip trimmed from a copy is a video of its own; a slowed-down copy is not
        func clip(_ ref: R.Ref, _ name: String, _ s: Double) -> R.Thing { var t = thing(ref, name, 0, video: true); t.length = s; return t }
        let whole = clip(.record("v"), "IMG_5.MOV", 20)
        expect(R.fold([clip(.local("t"), "IMG_5 (Drime preview).mp4", 6)], into: [whole]).isEmpty, "trimmed")
        expect(R.fold([clip(.local("t"), "IMG_5 (Drime preview).mp4", 19.8), clip(.local("s"), "IMG_5 (Drime preview).mp4", 60)], into: [whole]).count == 2, "same length, slow motion")
        // no original: the first copy shows, the others belong to it
        let second = thing(.cloud(9), "IMG_1234 (Drime preview) (1).heic", 1), other = thing(.local("d"), "IMG_1234 (Drime preview).heic", 90 * 86400)
        let alone = R.fold([copy, second, other], into: [])
        expect(alone[copy.ref] == nil && alone[other.ref] == nil && alone[second.ref] == .init(ref: copy.ref, exact: true), "copies alone")
        // a copy of a copy (freed once more by an earlier version)
        expect(one([thing(.record("r"), "IMG_1234.HEIC", 0)], thing(.record("x"), "IMG_1234 (Drime preview) (Drime preview).heic", 0))?.ref == .record("r"), "nested")
        expect(R.fold([thing(.local("o"), "IMG_1234.HEIC", 0)], into: [thing(.local("p"), "IMG_1234.HEIC", 0)]).isEmpty, "not a copy")
    }

    static func file(_ id: Int64, _ name: String, _ d: TimeInterval?, _ mb: Double = 3, folder: String = "Phone", dated: Bool = true) -> R.CloudFile {
        R.CloudFile(id: id, folder: folder, name: name, size: Int64(mb * 1_000_000), date: d.map(after), dated: dated)
    }

    static func motion() {
        let still = file(1, "IMG_1234.HEIC", 0)
        func of(_ v: R.CloudFile, _ stills: [R.CloudFile]? = nil) -> Int64? { R.pairMotions(videos: [v], stills: stills ?? [still]).stillOf[v.id] }
        expect(of(file(2, "IMG_1234.MOV", 1)) == 1, "pair")
        expect(of(file(2, "img_1234.mov", 3.5, folder: "Phone/Paris")) == 1, "other folder")
        expect(of(file(2, "IMG_E1234.MOV", 0)) == 1, "edited motion")
        expect(of(file(2, "IMG_1234 (1).MOV", 5.5 * 3600)) == 1, "numbered, other zone")
        // real videos that share the counter
        expect(of(file(2, "IMG_1234.MOV", 400 * 86400)) == nil, "other year")
        expect(of(file(2, "IMG_1234.MOV", 60)) == nil, "a minute later")
        expect(of(file(2, "IMG_1234.MOV", 0, 80)) == nil, "too big")
        expect(of(file(2, "IMG_1235.MOV", 0)) == nil, "other name")
        // only a file date: the same folder and name, and small
        expect(of(file(2, "IMG_1234.MOV", 9 * 86400, dated: false)) == 1, "file date")
        expect(of(file(2, "IMG_1234.MOV", nil)) == 1, "no date")
        expect(of(file(2, "IMG_1234.MOV", nil, 20)) == nil, "no date, big")
        expect(of(file(2, "IMG_1234.MOV", nil, 0)) == nil, "no date, unknown size")
        expect(of(file(2, "IMG_1234.MOV", nil, folder: "Other")) == nil, "no date, other folder")
        // still and edited still, each with its motion; a copy of the motion in another folder is folded as well
        let m = R.pairMotions(videos: [file(4, "IMG_E1234.MOV", 0), file(3, "IMG_1234.MOV", 0), file(5, "IMG_1234.MOV", 0, folder: "Album")],
                              stills: [still, file(2, "IMG_E1234.JPG", 0)])
        expect(m.stillOf == [3: 1, 4: 2, 5: 1] && m.motionOf == [1: 3, 2: 4], "edited pair")
        // the right year among two stills
        expect(of(file(9, "IMG_1234.MOV", 1), [file(1, "IMG_1234.HEIC", 400 * 86400), file(2, "IMG_1234.HEIC", 0, folder: "Album")]) == 2, "right still")
        expect(R.pairMotions(videos: [], stills: [still]) == R.Motions(), "empty")
    }

    /// The end of a movie file as far as it matters: its header (duration and scale) and the names of its metadata.
    static func movie(_ seconds: Double, _ marks: [String], long: Bool = false) -> Data {
        func b(_ v: UInt64, _ n: Int) -> [UInt8] { (0..<n).reversed().map { UInt8(v >> (UInt64($0) * 8) & 255) } }
        var d = Data([9, 9, 9]) + Data("mvhd".utf8) + Data([long ? 1 : 0, 0, 0, 0])
        d += Data(count: long ? 16 : 8) + Data(b(600, 4)) + Data(b(UInt64(seconds * 600), long ? 8 : 4)) + Data(count: 80)
        for m in marks { d += Data(m.utf8) + Data(count: 5) }
        return d
    }

    static func clips() {
        let id = "com.apple.quicktime.content.identifier", still = "com.apple.quicktime.still-image-time"
        let none = Data(count: 500)
        expect(R.isLiveClip(head: none, tail: movie(2.9, [id, still])), "clip")
        expect(R.isLiveClip(head: movie(1.5, [still]), tail: none), "index at the start")
        expect(R.isLiveClip(head: none, tail: movie(2.9, [id], long: true)), "long header")
        expect(!R.isLiveClip(head: none, tail: movie(2.9, ["com.apple.quicktime.make"])), "short video")
        expect(!R.isLiveClip(head: none, tail: movie(40, [id])), "long video")
        expect(!R.isLiveClip(head: none, tail: movie(0, [id])), "no length")
        expect(!R.isLiveClip(head: none, tail: Data(id.utf8)) && !R.isLiveClip(head: Data(), tail: Data()), "no header")
        expect(!R.isLiveClip(head: none, tail: movie(2.9, [id]).prefix(30)), "cut off")
        let slice = (Data(count: 77) + movie(2.9, [id])).dropFirst(50)
        expect(R.isLiveClip(head: none, tail: slice), "part of a larger piece")
    }

    static func screenRecordings() {
        for n in ["ScreenRecording_12-26-2026 10-15-30_1.MP4", "RPReplay_Final1700000000.mp4", "Screen Recording 2026-12-26 at 10.15.30.mov", "Bildschirmaufnahme 2026-12-26.mov"] {
            expect(R.isScreenRecording(n), n)
        }
        for n in ["IMG_1234.MOV", "Screenshot 2026-12-26.png", "Bildschirmfoto.png", "my screen recording.mov", ""] { expect(!R.isScreenRecording(n), "not one: \(n)") }
    }

    static func counts() {
        let c = R.count([("a", false), ("b", true), ("a", false), ("c", false)], files: [1: 100, 2: 50, 3: -1])
        expect(c == LibraryCounts(photos: 2, videos: 1, drimeFiles: 3, drimeBytes: 150), "counts")
        expect(R.count([], files: [:]) == LibraryCounts(), "empty")
        // the bar of the Drime storage
        let gb: Int64 = 1 << 30, b = R.spaceBar(photos: 100 * gb, used: 300 * gb, total: 1000 * gb, width: 200)
        expect(abs(b.photos - 20) < 0.001 && abs(b.other - 40) < 0.001, "in proportion")
        let small = R.spaceBar(photos: gb, used: 3 * gb, total: 5 * 1024 * gb, width: 300)
        expect(small.photos == 5 && small.other == 5, "little stays visible")
        expect(R.spaceBar(photos: 0, used: 0, total: gb, width: 300) == (0, 0) && R.spaceBar(photos: 0, used: 0, total: 0, width: 300) == (0, 0), "empty")
        for (p, u, t) in [(10, 10, 10), (0, 10, 10), (1, 1000, 1000), (999, 1000, 1000), (20, 10, 5), (5, 50, 10)] as [(Int64, Int64, Int64)] {
            let b = R.spaceBar(photos: p * gb, used: u * gb, total: t * gb, width: 300)
            expect(b.photos + b.other <= 300.001 && b.photos >= (p > 0 ? 4.999 : 0) && b.other >= (u > p ? 4.999 : 0), "full \(p) \(u) \(t) \(b)")
        }
    }
}
