import Foundation
import Photos
import CoreLocation

/// A Photos album as the screens know it (Immich album shape).
struct PhotoAlbum {
    let id: String
    let title: String
    let collection: PHAssetCollection
    let count: Int

    @MainActor var json: [String: Any] {
        var d: [String: Any] = ["id": id, "albumName": title, "assetCount": count, "shared": false]
        if let cover = Albums.cover(self) { d["albumThumbnailAssetId"] = cover }
        d["order"] = UserDefaults.standard.string(forKey: "album.order.\(id)") ?? "desc"
        let f = LocalServer.utc
        if let s = collection.startDate { d["createdAt"] = f.string(from: s) + ".000Z" }
        if let e = collection.endDate { d["endDate"] = f.string(from: e) + ".000Z"; d["updatedAt"] = f.string(from: e) + ".000Z" }
        return d
    }
}

/// The iPhone's own albums. Albums made here are real Photos albums (they show up in Apple's Photos app too),
/// and items removed by "Free Up Space" keep their album membership.
@MainActor
enum Albums {
    static func id(_ c: PHAssetCollection) -> String { "album-" + PhotoIndex.assetID(forLocal: c.localIdentifier) }

    /// The own albums' kinds (iCloud Shared Albums are listed apart, view-only: `sharedJSON`).
    static let subtypes: [PHAssetCollectionSubtype] = [.albumRegular, .albumSyncedAlbum, .albumImported]

    static func collections() -> [PHAssetCollection] {
        var out: [PHAssetCollection] = []
        for sub in subtypes {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: sub, options: nil).enumerateObjects { c, _, _ in out.append(c) }
        }
        return out
    }

    static func list(containing assetID: String? = nil) -> [PhotoAlbum] {
        let freed = freedMembers()
        if let assetID {
            if let a = MediaSource.shared.phAsset(assetID) {
                var out: [PhotoAlbum] = []
                PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in
                    if subtypes.contains(c.assetCollectionSubtype) { out.append(ref(c, freed: freed)) }
                }
                return out
            }
            return collections().filter { freed[$0.localIdentifier]?.contains(assetID) == true }.map { ref($0, freed: freed) }
        }
        return collections().map { ref($0, freed: freed) }
    }

    private static func ref(_ c: PHAssetCollection, freed: [String: Set<String>]) -> PhotoAlbum {
        let n = PHAsset.fetchAssets(in: c, options: PhotoIndex.fetchOptions(hidden: false)).count
        return PhotoAlbum(id: id(c), title: c.localizedTitle ?? "", collection: c, count: n + (freed[c.localIdentifier]?.count ?? 0))
    }

    static func album(_ id: String) -> PhotoAlbum? {
        let freed = freedMembers()
        return collections().first { Self.id($0) == id }.map { ref($0, freed: freed) }
    }

    /// Album membership of items no longer on the iPhone (collection localIdentifier → asset IDs).
    static func freedMembers() -> [String: Set<String>] {
        var out: [String: Set<String>] = [:]
        for r in Ledger.shared.records.values where r.freed {
            for a in r.snapshot?.albums ?? [] { out[a, default: []].insert(r.assetID) }
        }
        return out
    }

    static func members(_ a: PhotoAlbum) -> [String] {
        var ids: [String] = []
        let map = PhotoIndex.shared.byLocal
        PHAsset.fetchAssets(in: a.collection, options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { x, _, _ in
            if let id = map[x.localIdentifier] { ids.append(id) }
        }
        return ids + (freedMembers()[a.collection.localIdentifier] ?? [])
    }

    static func allMembers() -> Set<String> {
        var s = Set<String>()
        for c in collections() { s.formUnion(members(PhotoAlbum(id: id(c), title: "", collection: c, count: 0))) }
        return s
    }

    static func cover(_ a: PhotoAlbum) -> String? {
        if let c = UserDefaults.standard.string(forKey: "album.cover.\(a.id)"), PhotoIndex.shared.item(c) != nil { return c }
        let o = PhotoIndex.fetchOptions(hidden: false)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        o.fetchLimit = 1
        return PHAsset.fetchAssets(in: a.collection, options: o).firstObject.flatMap { PhotoIndex.shared.id(forLocal: $0.localIdentifier) }
    }
    /// An iCloud Shared Album in the server's album shape (`shared`: the screens offer no changes).
    static func sharedJSON(_ s: SharedAlbum) -> [String: Any] {
        var d: [String: Any] = ["id": s.id, "albumName": s.title, "assetCount": s.members.count, "shared": true]
        let chosen = UserDefaults.standard.string(forKey: "album.cover.\(s.id)").flatMap { s.members.contains($0) ? $0 : nil }
        if let cover = chosen ?? s.members.last { d["albumThumbnailAssetId"] = cover }
        // like Photos: a shared album reads oldest to newest
        d["order"] = UserDefaults.standard.string(forKey: "album.order.\(s.id)") ?? "asc"
        let f = LocalServer.utc
        if let st = s.start { d["createdAt"] = f.string(from: st) + ".000Z" }
        if let e = s.end { d["endDate"] = f.string(from: e) + ".000Z"; d["updatedAt"] = f.string(from: e) + ".000Z" }
        return d
    }

    static func setCover(_ id: String, _ asset: String) { UserDefaults.standard.set(asset, forKey: "album.cover.\(id)") }
    static func setOrder(_ id: String, _ order: String) { UserDefaults.standard.set(order, forKey: "album.order.\(id)") }

    private static func phAssets(_ ids: [String]) -> PHFetchResult<PHAsset> {
        let lids = ids.compactMap { PhotoIndex.shared.item($0)?.localID }
        return PHAsset.fetchAssets(withLocalIdentifiers: lids, options: nil)
    }

    static func create(_ name: String, assets: [String]) async throws -> PhotoAlbum {
        var placeholder: String?
        let list = phAssets(assets)
        try await PHPhotoLibrary.shared().performChanges {
            let r = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: name)
            if list.count > 0 { r.addAssets(list) }
            placeholder = r.placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let lid = placeholder,
              let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [lid], options: nil).firstObject
        else { throw LocalServer.Failure.notFound }
        return PhotoAlbum(id: id(c), title: name, collection: c, count: list.count)
    }

    static func rename(_ a: PhotoAlbum, to name: String) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.title = name }
    }
    static func add(_ ids: [String], to a: PhotoAlbum) async throws {
        let list = phAssets(ids)
        guard list.count > 0 else { return }
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.addAssets(list) }
    }
    static func remove(_ ids: [String], from a: PhotoAlbum) async throws {
        let list = phAssets(ids)
        if list.count > 0 {
            try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: a.collection)?.removeAssets(list) }
        }
        for id in ids {
            guard var r = Ledger.shared.record(asset: id), r.freed, var s = r.snapshot else { continue }
            s.albums.removeAll { $0 == a.collection.localIdentifier }
            r.snapshot = s
            Ledger.shared.save(r)
        }
    }
    /// Deletes the album only – its photos stay in the library.
    static func delete(_ a: PhotoAlbum) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest.deleteAssetCollections([a.collection] as NSArray) }
    }
}

/// Changes to items: in Photos for what is on the iPhone, in the app/Drime for the rest.
@MainActor
enum Actions {
    static func update(_ ids: [String], _ f: [String: Any]) async throws {
        // items of iCloud Shared Albums: PhotoKit can't change them, and nothing is kept for them here
        if ids.contains(where: { PhotoIndex.shared.isShared($0) }) { throw LocalServer.Failure.readOnly }
        let items = ids.compactMap { PhotoIndex.shared.item($0) }
        let local = items.compactMap(\.localID)
        let assets = PHAsset.fetchAssets(withLocalIdentifiers: local, options: PhotoIndex.fetchOptions(hidden: true))
        var date: Date?
        if let s = f["dateTimeOriginal"] as? String {
            let iso = ISO8601DateFormatter()
            date = iso.date(from: s) ?? DateParsing.wallClock(s).map { $0.addingTimeInterval(-TimeInterval(TimeZone.current.secondsFromGMT(for: $0))) }
        }
        var location: CLLocation?? = nil
        if let la = f["latitude"] as? Double, let lo = f["longitude"] as? Double {
            location = .some(la == 0 && lo == 0 ? nil : CLLocation(latitude: la, longitude: lo))
        }
        let favorite = f["isFavorite"] as? Bool
        let visibility = f["visibility"] as? String
        if visibility == "locked" { throw LocalServer.Failure.unsupported }
        if assets.count > 0, favorite != nil || visibility != nil || date != nil || location != nil {
            try await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in
                    let r = PHAssetChangeRequest(for: a)
                    if let favorite { r.isFavorite = favorite }
                    if let visibility { r.isHidden = visibility == "archive" }
                    if let date { r.creationDate = date }
                    if let location { r.location = location }
                }
            }
        }
        var touched = false
        for it in items where !it.isLocal {
            if let favorite { Ledger.shared.updateExtra(it.asset.id) { $0.favorite = favorite }; touched = true }
        }
        if let caption = f["description"] as? String {
            for id in ids { Ledger.shared.updateExtra(id) { $0.caption = caption.isEmpty ? nil : caption } }
        }
        if touched { PhotoIndex.shared.rebuildSoon(after: 0.2) }
    }

    /// Like iCloud Photos: removed from the iPhone (Photos asks; "Recently Deleted" keeps it 30 days) and the Drime
    /// copy moves to the Drime trash (restorable there).
    static func delete(_ ids: [String]) async throws {
        if ids.contains(where: { PhotoIndex.shared.isShared($0) }) { throw LocalServer.Failure.readOnly }
        let items = ids.compactMap { PhotoIndex.shared.item($0) }
        let local = items.compactMap(\.localID)
        if !local.isEmpty {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: local, options: PhotoIndex.fetchOptions(hidden: true))
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(assets) }
        }
        var entries: [Int64] = []
        for it in items {
            switch it.source {
            case .local(let lid), .freed(let lid):
                if let r = Ledger.shared.record(local: lid) {
                    entries += [r.entryID] + [r.liveEntryID, r.editedEntryID].compactMap { $0 }
                    Ledger.shared.remove(local: lid)
                }
            case .cloud(let e):
                entries.append(e)
                if let pair = PhotoIndex.shared.item(it.asset.id)?.liveHash,
                   let v = Ledger.shared.cloud.values.first(where: { $0.hash == pair }) { entries.append(v.entryID) }
            }
        }
        guard !entries.isEmpty else { return }
        Ledger.shared.removeCloud(entries)
        PhotoIndex.shared.rebuildSoon(after: 0.2)
        try? await DrimeAPI.shared.trash(entries)
    }

    /// "Revert to Original" (Photos keeps the original under every edit).
    static func revert(_ id: String) async throws {
        if PhotoIndex.shared.isShared(id) { throw LocalServer.Failure.readOnly }
        guard let a = MediaSource.shared.phAsset(id) else { throw LocalServer.Failure.unsupported }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).revertAssetContentToOriginal() }
    }

    /// "Save to Library" for items of an iCloud Shared Album: a copy of the file (with its capture date and place)
    /// becomes a new photo in the iPhone's library – then it is the owner's own and is backed up like any other.
    /// Returns how many were saved.
    static func saveToLibrary(_ ids: [String]) async -> Int {
        var n = 0
        for id in ids {
            guard let it = PhotoIndex.shared.anyItem(id), PhotoIndex.shared.isShared(id),
                  let file = try? await MediaSource.shared.originalFile(id) else { continue }
            defer { try? FileManager.default.removeItem(at: file) }
            let place = it.latitude.flatMap { la in it.longitude.map { lo in CLLocation(latitude: la, longitude: lo) } }
            if (try? await add(file: file, video: it.asset.isVideo, created: it.taken, location: place)) != nil { n += 1 }
        }
        if n > 0 { PhotoIndex.shared.rebuildSoon(after: 0.3) }
        return n
    }

    /// New photo/video in the iPhone's library (edits saved as a copy, video frames, the share extension).
    static func add(file: URL, video: Bool, created: Date?, location: CLLocation?, favorite: Bool = false) async throws -> String {
        var placeholder: String?
        try await PHPhotoLibrary.shared().performChanges {
            let r = PHAssetCreationRequest.forAsset()
            r.addResource(with: video ? .video : .photo, fileURL: file, options: nil)
            r.creationDate = created
            r.location = location
            r.isFavorite = favorite
            placeholder = r.placeholderForCreatedAsset?.localIdentifier
        }
        guard let lid = placeholder else { throw LocalServer.Failure.notFound }
        return PhotoIndex.assetID(forLocal: lid)
    }
}
