import Foundation

// Compile alongside App/Sharing/AlbumSyncRules.swift. Runs without a simulator, a network or an account.
@main
enum CheckAlbumSync {
    typealias R = AlbumSyncRules
    static func photo(_ n: Int, _ lid: String? = nil, name: String? = nil) -> R.Photo {
        R.Photo(lid: lid ?? "l\(n)", taken: Double(n) * 100, video: false, name: name ?? "IMG_\(n).JPG")
    }
    static func uploaded(_ a: SyncedAlbum) -> SyncedAlbum {
        var a = a
        for i in a.items.indices where a.items[i].chosen && a.items[i].entry == nil { a.items[i].entry = Int64(100 + i); a.items[i].hash = "h\(i)" }
        return a
    }

    static func main() {
        let empty = SyncedAlbum(id: "album-1", localID: "c1", title: "Trip", everything: false)
        let three = [photo(1), photo(2), photo(3)], all = Set(three.map(\.lid))

        // Everything selected: "Unsync" only once all of it is in Drime; new photos follow by themselves.
        let every = R.choose(empty, present: three, selected: all)
        precondition(every.everything && every.waiting.count == 3 && !R.complete(every, present: Array(all)))
        var done = uploaded(every)
        precondition(R.complete(done, present: Array(all)))
        let four = three + [photo(4)]
        precondition(!R.complete(done, present: four.map(\.lid)))
        let more = R.arrived(done, present: four)
        precondition(more.tell == 0 && more.album.waiting.map(\.lid) == ["l4"])
        precondition(R.arrived(more.album, present: four).album == more.album)

        // Some selected: the others stay out, also later; new ones are only told about, once.
        let some = uploaded(R.choose(empty, present: three, selected: ["l1", "l2"]))
        precondition(!some.everything && some.kept.count == 2 && some.item("l3")?.chosen == false && !R.complete(some, present: Array(all)))
        precondition(R.arrived(some, present: three).tell == 0)
        let news = R.arrived(some, present: four)
        precondition(news.tell == 1 && news.album.waiting.isEmpty && news.album.item("l4") == nil)
        precondition(R.arrived(news.album, present: four).tell == 0 && R.arrived(news.album, present: four + [photo(5)]).tell == 1)
        // … until the owner looked: then left out is decided, too.
        let looked = R.choose(news.album, present: four, selected: ["l1", "l2"])
        precondition(R.unknown(looked, present: four).isEmpty && looked.item("l4")?.chosen == false && R.arrived(looked, present: four).tell == 0)
        // the rest selected: complete, and new ones follow
        let rest = uploaded(R.choose(looked, present: four, selected: Set(four.map(\.lid))))
        precondition(rest.everything && R.complete(rest, present: four.map(\.lid)))
        // a synced one taken back
        let less = R.choose(rest, present: four, selected: ["l1", "l2", "l3"])
        precondition(less.leaving.map(\.lid) == ["l4"] && less.kept.count == 3 && !less.everything)

        // Photos not visible (album deleted, no access): nothing changes, what was synced stays.
        precondition(R.arrived(done, present: []).album == done && R.complete(done, present: []))
        precondition(R.relinked(done, present: []) == done && R.unknown(done, present: []).isEmpty)
        let cut = R.choose(empty, present: three, selected: all)
        precondition(!R.complete(cut, present: []), "nothing in Drime yet")
        // taking one out of a deleted album does not touch how new ones are treated
        precondition(R.choose(done, present: [], selected: ["l1"]).everything)

        // New identifiers: known by name and time, each photo once, never one that is still there.
        let again = [photo(1, "n1"), photo(2, "n2"), photo(3, "n3")]
        let linked = R.relinked(done, present: again)
        precondition(linked.items.map(\.lid) == ["n1", "n2", "n3"] && linked.items.map(\.entry) == done.items.map(\.entry))
        precondition(R.relinked(done, present: three + [photo(1, "copy")]).items == done.items)
        done.items[1].name = done.items[0].name; done.items[1].taken = done.items[0].taken
        let twins = R.relinked(done, present: [photo(1, "a"), photo(1, "b")])
        precondition(Set(twins.items.prefix(2).map(\.lid)) == ["a", "b"])
        precondition(R.relinked(done, present: [photo(9, "z", name: "IMG_1.JPG")]).items == done.items, "same name, another time")
        var unnamed = photo(1, "u"); unnamed.name = nil
        precondition(R.relinked(done, present: [unnamed]).items == done.items)
        precondition(R.relinked(every, to: "album-2", localID: "c2", title: "Trip", present: again)?.id == "album-2")
        precondition(R.relinked(every, to: "album-2", localID: "c2", title: "Other", present: again) == nil)
        precondition(R.relinked(every, to: "album-2", localID: "c2", title: "Trip", present: [photo(8)]) == nil, "another album of that name")

        // Names in the folder
        precondition(R.available("a.JPG", taken: []) == "a.JPG" && R.available("a.JPG", taken: ["a.jpg", "a (1).jpg"]) == "a (2).JPG")
        precondition(R.available("a", taken: ["a"]) == "a (1)")

        // Notes: back as they were; what Drime does not hold any more is due again; odd files are refused.
        var kept = uploaded(every)
        kept.items[0].liveEntry = 500; kept.items[0].liveHash = "m"
        let back = R.read(try! JSONEncoder().encode(kept))!
        precondition(back == kept)
        let r = R.restored(back, folder: 7, hash: "f", holds: [100, 101])
        precondition(r.folder == 7 && r.kept.count == 2 && r.waiting.map(\.lid) == ["l3"] && r.items[0].liveEntry == nil && r.items[0].entry == 100)
        precondition(R.read(Data("{}".utf8)) == nil && R.read(Data("x".utf8)) == nil)
        var newer = kept; newer.version = 99
        precondition(R.read(try! JSONEncoder().encode(newer)) == nil)
        // a file of a later version with fields unknown here, and one without the optional ones
        let bare = Data(#"{"id":"a","localID":"c","title":"T","everything":true,"later":1,"items":[{"lid":"x","taken":1,"video":false,"chosen":true,"new":[]}]}"#.utf8)
        precondition(R.read(bare)?.waiting.count == 1)
        print("Passed album sync: selection, new photos, deleted albums, identifiers, names and notes")
    }
}
