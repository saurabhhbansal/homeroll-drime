import Foundation

/// Photos handed to iOS for an iCloud Shared Album, until they show in it. (Without iOS' frameworks: `scripts/check-album-post.swift`.)
///
/// iOS uploads them by itself and tells apps nothing about it: how many have arrived is read from the album's own count.
struct AlbumPost: Equatable, Sendable {
    /// items in the album before
    var before: Int
    var count: Int
    var began: Date

    /// Some never show (already in the album, or refused): the line does not stay for ever.
    static let patience: TimeInterval = 15 * 60

    func arrived(_ members: Int) -> Int { min(count, max(0, members - before)) }

    func pending(_ members: Int, now: Date) -> Bool {
        arrived(members) < count && now.timeIntervalSince(began) < Self.patience
    }

    /// More photos for the same album: one line for all of them while the earlier ones are on their way.
    static func adding(_ n: Int, to earlier: AlbumPost?, before: Int, members: Int, now: Date) -> AlbumPost {
        guard let e = earlier, e.pending(members, now: now) else { return AlbumPost(before: before, count: n, began: now) }
        return AlbumPost(before: e.before, count: e.count + n, began: now)
    }
}
