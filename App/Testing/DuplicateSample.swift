#if DEBUG && targetEnvironment(simulator)
import Photos

/// Two more copies of the newest photo for the Duplicates page, one in an album and one a favorite (`HR_TEST_DUPLICATES`,
/// UITests/DuplicatesTests.swift), and what became of them.
@MainActor
enum DuplicateSample {
    static let result = "/tmp/hr-duplicates.json"
    private static var wanted = ProcessInfo.processInfo.environment["HR_TEST_DUPLICATES"] == "1"
    private static let active = wanted
    private static var album: String?

    static func add() async {
        guard wanted, active else { return }
        wanted = false
        let index = PhotoIndex.shared
        guard let it = index.items.values.filter({ $0.isLocal && $0.asset.isImage && !$0.asset.isHidden }).max(by: { ($0.taken, $0.asset.id) < ($1.taken, $1.asset.id) }),
              let a = index.localAsset(it.asset.id), let res = PHAssetResource.assetResources(for: a).first(where: { $0.type == .photo }) else { return }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("twin-" + res.originalFilename)
        defer { try? FileManager.default.removeItem(at: file) }
        do {
            try? FileManager.default.removeItem(at: file)
            try await BackupEngine.export(res, to: file, network: false)
            let first = try await Actions.add(file: file, video: false, created: it.taken, location: nil)
            _ = try await Actions.add(file: file, video: false, created: it.taken, location: nil, favorite: true)
            index.rebuild(); await index.settled()
            album = try await Albums.create("Twins", assets: [first]).collection.localIdentifier
        } catch { Log.note("duplicate sample: \(error)") }
    }

    static func check(_ kept: String, gone: [String]) {
        guard active else { return }
        let o = PhotoIndex.fetchOptions(hidden: true)
        let a = PHAsset.fetchAssets(withLocalIdentifiers: [kept], options: o).firstObject
        let c = album.flatMap { PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [$0], options: nil).firstObject }
        var inAlbum = false
        if let a, let c { inAlbum = PHAsset.fetchAssets(in: c, options: nil).contains(a) }
        let d: [String: Any] = ["favorite": a?.isFavorite ?? false, "album": inAlbum, "gone": gone.count,
                                "left": PHAsset.fetchAssets(withLocalIdentifiers: gone, options: o).count]
        try? JSONSerialization.data(withJSONObject: d).write(to: URL(fileURLWithPath: result), options: .atomic)
    }
}
#endif
