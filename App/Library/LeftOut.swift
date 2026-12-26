import Foundation
import Observation

/// Which albums are excluded (album IDs). Kept on this device like an album's order and key photo.
@MainActor @Observable
final class ExcludedAlbums {
    static let shared = ExcludedAlbums()
    private static let key = "album.excluded", countsKey = "album.excluded.months"

    private(set) var ids = Set(UserDefaults.standard.stringArray(forKey: ExcludedAlbums.key) ?? [])

    func set(_ id: String, _ on: Bool) {
        guard ids.contains(id) != on else { return }
        if on { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(ids.sorted(), forKey: Self.key)
        PhotoIndex.shared.findLeftOut()
    }

    /// As the last use left it
    static var lastCounts: LeftOut { LeftOut(months: UserDefaults.standard.dictionary(forKey: countsKey) as? [String: Int] ?? [:]) }
    static func remember(_ l: LeftOut) { UserDefaults.standard.set(l.months, forKey: countsKey) }
}
