import Foundation

// The line "Adding 3 of 8 …" of an iCloud Shared Album (App/Sharing/AlbumPostRules.swift).
@main
enum CheckAlbumPost {
    static func main() {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { if !ok { failed += 1; print("FAILED: \(what)") } }
        let t = Date(timeIntervalSince1970: 1_800_000_000)

        let p = AlbumPost.adding(8, to: nil, before: 40, members: 40, now: t)
        check(p.arrived(40) == 0 && p.pending(40, now: t), "nothing there yet")
        check(p.arrived(43) == 3 && p.pending(43, now: t), "three of eight")
        check(!p.pending(48, now: t), "all there")
        check(p.arrived(60) == 8, "photos of other people don't count beyond the own ones")
        check(p.arrived(35) == 0, "somebody deleted photos meanwhile")
        check(!p.pending(43, now: t + AlbumPost.patience), "some never show: the line goes")

        // iOS added them before it said so
        check(!AlbumPost.adding(2, to: nil, before: 40, members: 42, now: t).pending(42, now: t), "already there")

        let more = AlbumPost.adding(2, to: p, before: 43, members: 43, now: t + 60)
        check(more.count == 10 && more.arrived(43) == 3 && more.pending(49, now: t + 60) && !more.pending(50, now: t + 60), "more while the first are on their way")
        let next = AlbumPost.adding(2, to: p, before: 48, members: 48, now: t + 60)
        check(next.count == 2 && next.before == 48, "a finished one doesn't count again")

        print(failed == 0 ? "Album post: ok" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
