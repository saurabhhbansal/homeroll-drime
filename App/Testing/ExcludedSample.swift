#if DEBUG && targetEnvironment(simulator)
import Photos

/// An album with the three newest photos, for the option "Exclude from All Photos" (`HR_TEST_EXCLUDED`, UITests/ExcludedAlbumTests.swift).
@MainActor
enum ExcludedSample {
    static let title = "Receipts"

    static func add() async {
        let index = PhotoIndex.shared
        await index.settled()
        if let old = Albums.collections().first(where: { $0.localizedTitle == title }) { ExcludedAlbums.shared.set(Albums.id(old), false); return }
        let newest = index.items.values.filter { $0.isLocal && $0.asset.isImage && !$0.asset.isHidden }
            .sorted { ($0.taken, $0.asset.id) > ($1.taken, $1.asset.id) }.prefix(3)
        do {
            _ = try await Albums.create(title, assets: newest.map(\.asset.id))
            NotificationCenter.default.post(name: .albumsChanged, object: nil)
        } catch { Log.note("excluded sample: \(error)") }
    }
}
#endif
