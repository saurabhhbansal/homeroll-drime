import Foundation
import Photos
import CryptoKit
import UIKit

/// Where a library item lives.
enum ItemSource: Sendable, Hashable {
    /// In the iPhone's photo library (and maybe also backed up)
    case local(String)
    /// Removed from the iPhone by "Free Up Space": preview on the iPhone, original in Drime (ledger key = localID)
    case freed(String)
    /// Only in Drime (backed up by Drime's app, another iPhone, or before a reinstall)
    case cloud(Int64)
}

/// One row of the library with everything the screens ask about.
struct CatalogItem: Sendable {
    var asset: Asset
    let source: ItemSource
    /// Version of the pixels: changes after an edit, keeps previews of freed items valid (used as "thumbhash").
    let token: String
    let taken: Date
    let offset: Int
    let width: Int
    let height: Int
    let latitude: Double?
    let longitude: Double?
    let filename: String?
    let size: Int64?
    let mime: String?
    let entryID: Int64?
    let entryHash: String?
    let liveHash: String?
    let tags: [String]
    var isLocal: Bool { if case .local = source { return true }; return false }
    var localID: String? { if case .local(let l) = source { return l }; return nil }
}

/// An iCloud Shared Album (view-only): shown under "Shared Albums", never part of the library – not in the
/// timeline or its counts, never backed up, analysed or freed. Its items live in `PhotoIndex.sharedItems`.
struct SharedAlbum: Sendable {
    let id: String
    /// the PHAssetCollection's localIdentifier
    let localID: String
    let title: String
    /// item IDs, oldest first
    let members: [String]
    let start: Date?
    let end: Date?
}

/// PhotoKit objects of the shared-album items (localIdentifier → asset): fetched once per build, so viewing them
/// never depends on a fetch by identifier (which only searches the library).
final class SharedAssets: @unchecked Sendable {
    let map: [String: PHAsset]
    init(_ map: [String: PHAsset] = [:]) { self.map = map }
}

/// The photo library the screens see: the iPhone's Photos library plus what lives only in Drime, with stable IDs.
/// Built in the background (≈ 30 000 items in well under a second) and rebuilt when Photos or Drime change.
@MainActor @Observable
final class PhotoIndex: NSObject, PHPhotoLibraryChangeObserver {
    static let shared = PhotoIndex()

    @ObservationIgnored private(set) var items: [String: CatalogItem] = [:]
    /// month ("yyyy-MM-01") → IDs, oldest first
    @ObservationIgnored private(set) var months: [String: [String]] = [:]
    /// Content signature per month: the timeline reloads a month when it changes (favorite, edit, freed …).
    @ObservationIgnored private(set) var signatures: [String: Int] = [:]
    @ObservationIgnored private(set) var byLocal: [String: String] = [:]
    @ObservationIgnored private(set) var hiddenIDs: [String] = []
    @ObservationIgnored private(set) var tagged: [String: [String]] = [:]
    /// Items of iCloud Shared Albums – looked up by ID only (viewer, album grid), never listed with the library.
    @ObservationIgnored private(set) var sharedItems: [String: CatalogItem] = [:]
    @ObservationIgnored private(set) var sharedAlbums: [SharedAlbum] = []
    /// Bumped on every finished build (observed by RootView → timeline reload).
    private(set) var version = 0
    private(set) var ready = false

    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var builtLedger = -1

    nonisolated static let tagPrefix = "Kategorie/"

    var authorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    func start() {
        register()
        if !ready && job == nil { rebuild() }
        else if builtAccess != authorized { rebuild() }   // access granted/changed (e.g. in Settings) since the last build
    }
    @ObservationIgnored private var builtAccess = false

    private func register() {
        if authorized && !observing { PHPhotoLibrary.shared().register(self); observing = true }
    }

    nonisolated func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in self.rebuildSoon() }
    }

    /// Several changes in a row (burst, Live Photo, edit) → one rebuild.
    func rebuildSoon(after seconds: Double = 1) {
        pending?.cancel()
        pending = Task { @MainActor in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            self.rebuild()
        }
    }

    /// Ledger changed (backup, free up, Drime listing) – only rebuild when something visible could differ.
    func ledgerChanged() {
        guard builtLedger != Ledger.shared.revision else { return }
        rebuildSoon(after: 0.5)
    }

    func rebuild() {
        register()
        let ledger = Ledger.shared
        let records = ledger.records, cloud = ledger.cloud, claimed = ledger.claimedEntries
        let ratios = ledger.extras.compactMapValues(\.ratio)
        let favorites = ledger.extras.compactMapValues(\.favorite)
        let revision = ledger.revision
        let canRead = authorized
        builtAccess = canRead
        let previous = job
        job = Task {
            await previous?.value
            let built = await Task.detached(priority: .userInitiated) {
                Self.build(canRead: canRead, records: records, cloud: cloud, claimed: claimed,
                           ratios: ratios, favorites: favorites)
            }.value
            MediaSource.shared.update(built.items, shared: built.shared, sharedAssets: built.sharedAssets)
            CloudThumbs.shared.set(Dictionary(cloud.values.compactMap { c in c.thumbnail.map { (c.entryID, $0) } },
                                              uniquingKeysWith: { a, _ in a }))
            self.items = built.items
            self.months = built.months
            self.signatures = built.signatures
            self.byLocal = built.byLocal
            self.hiddenIDs = built.hidden
            self.tagged = built.tags
            self.sharedItems = built.shared
            self.sharedAlbums = built.sharedAlbums
            self.builtLedger = revision
            self.ready = true
            Log.note("index built: auth=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue) canRead=\(canRead) items=\(built.items.count) months=\(built.months.count) hidden=\(built.hidden.count) sharedAlbums=\(built.sharedAlbums.count) sharedItems=\(built.shared.count)")
            self.version += 1
        }
    }

    /// Waits for a build in progress (callers that need fresh data).
    func settled() async {
        if !ready && job == nil { rebuild() }
        await job?.value
    }

    func item(_ id: String) -> CatalogItem? { items[id] }
    func id(forLocal lid: String) -> String? { byLocal[lid] }
    /// Library item or, failing that, an item of a shared album (screens that show one photo or one album).
    func anyItem(_ id: String) -> CatalogItem? { items[id] ?? sharedItems[id] }
    /// In an iCloud Shared Album (read-only: PhotoKit cannot change or delete it).
    func isShared(_ id: String) -> Bool { items[id] == nil && sharedItems[id] != nil }
    func sharedAlbum(_ id: String) -> SharedAlbum? { sharedAlbums.first { $0.id == id } }

    func localAsset(_ id: String) -> PHAsset? {
        guard let lid = items[id]?.localID ?? Ledger.shared.byAsset[id] else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: Self.fetchOptions(hidden: true)).firstObject
    }

    // MARK: Building

    struct Built: Sendable {
        var items: [String: CatalogItem] = [:]
        var months: [String: [String]] = [:]
        var signatures: [String: Int] = [:]
        var byLocal: [String: String] = [:]
        var hidden: [String] = []
        var tags: [String: [String]] = [:]
        var shared: [String: CatalogItem] = [:]
        var sharedAlbums: [SharedAlbum] = []
        var sharedAssets = SharedAssets()
    }

    nonisolated static func fetchOptions(hidden: Bool) -> PHFetchOptions {
        let o = PHFetchOptions()
        o.includeHiddenAssets = hidden
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return o
    }

    /// Stable ID for an iPhone asset: the UUID part of its local identifier ("…UUID…/L0/001").
    nonisolated static func assetID(forLocal lid: String) -> String {
        let head = String(lid.split(separator: "/").first ?? Substring(lid))
        if UUID(uuidString: head) != nil { return head }
        let d = SHA256.hash(data: Data(lid.utf8)).map { String(format: "%02X", $0) }.joined()
        let h = Array(d.prefix(32))
        return "\(String(h[0..<8]))-\(String(h[8..<12]))-\(String(h[12..<16]))-\(String(h[16..<20]))-\(String(h[20..<32]))"
    }

    nonisolated static func cloudID(_ entry: Int64) -> String { "drime-\(entry)" }
    nonisolated static func token(modified: Double) -> String { "~l\(Int64(modified))" }

    nonisolated static func monthKey(_ wall: Date) -> String {
        let c = Calendar.wall.dateComponents([.year, .month], from: wall)
        return String(format: "%04d-%02d-01", c.year ?? 1970, c.month ?? 1)
    }

    nonisolated static func smartAlbum(_ s: PHAssetCollectionSubtype) -> Set<String> {
        var out = Set<String>()
        let cols = PHAssetCollection.fetchAssetCollections(with: .smartAlbum, subtype: s, options: nil)
        cols.enumerateObjects { c, _, _ in
            PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in out.insert(a.localIdentifier) }
        }
        return out
    }

    nonisolated static func tags(_ a: PHAsset, selfies: Set<String>, animated: Set<String>, raw: Set<String>) -> [String] {
        var t: [String] = []
        let s = a.mediaSubtypes
        if s.contains(.photoScreenshot) { t.append("Bildschirmfotos") }
        if s.contains(.photoPanorama) { t.append("Panoramen") }
        if s.contains(.photoDepthEffect) { t.append("Porträt") }
        if s.contains(.photoLive) { t.append("Live Photos") }
        if s.contains(.videoTimelapse) { t.append("Zeitraffer") }
        if s.contains(.videoHighFrameRate) { t.append("Slo-Mo") }
        if s.contains(.videoCinematic) { t.append("Kino") }
        if a.burstIdentifier != nil { t.append("Serien") }
        let lid = a.localIdentifier
        if selfies.contains(lid) { t.append("Selfies") }
        if animated.contains(lid) { t.append("Animiert") }
        if raw.contains(lid) { t.append("RAW") }
        return t.map { tagPrefix + $0 }
    }

    /// Catalog row of a PhotoKit asset (library or shared album).
    nonisolated static func localItem(_ a: PHAsset, id: String, record rec: BackupRecord?, tags: [String]) -> CatalogItem {
        let lid = a.localIdentifier
        let taken = a.creationDate ?? a.modificationDate ?? Date(timeIntervalSince1970: 0)
        let offset = TimeZone.current.secondsFromGMT(for: taken)
        let video = a.mediaType == .video
        let w = a.pixelWidth, h = a.pixelHeight
        let live = a.mediaSubtypes.contains(.photoLive)
        let loc = a.location?.coordinate
        let asset = Asset(id: id, isImage: !video, isFavorite: a.isFavorite,
                          date: taken.addingTimeInterval(TimeInterval(offset)),
                          ratio: w > 0 && h > 0 ? Double(w) / Double(h) : 1,
                          durationMs: video ? Int(a.duration * 1000) : nil,
                          livePhotoVideoId: live ? "live-\(id)" : nil, city: nil, country: nil,
                          addedAt: nil, ownerId: nil, isHidden: a.isHidden)
        return CatalogItem(asset: asset, source: .local(lid),
                           token: token(modified: (a.modificationDate ?? taken).timeIntervalSince1970),
                           taken: taken, offset: offset, width: w, height: h,
                           latitude: loc?.latitude, longitude: loc?.longitude, filename: rec?.name,
                           size: rec?.size, mime: nil, entryID: rec?.entryID, entryHash: rec?.entryHash,
                           liveHash: rec?.liveEntryHash, tags: tags)
    }

    /// iCloud Shared Albums: their items get catalog rows (thumbnails, viewer) in a map of their own – not in
    /// `items`, `months`, the hidden list or the tags, so the library, backup, analysis and Free Up never see them.
    /// One fetch per album per build; shared albums are small.
    nonisolated static func buildShared(library: [String: CatalogItem], byLocal: [String: String])
        -> (items: [String: CatalogItem], albums: [SharedAlbum], assets: SharedAssets) {
        var items: [String: CatalogItem] = [:]
        var albums: [SharedAlbum] = []
        var assets: [String: PHAsset] = [:]
        PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil).enumerateObjects { c, _, _ in
            var members: [String] = []
            var seen = Set<String>()
            PHAsset.fetchAssets(in: c, options: nil).enumerateObjects { a, _, _ in
                autoreleasepool {
                    guard a.mediaType == .image || a.mediaType == .video else { return }
                    let lid = a.localIdentifier
                    let id = assetID(forLocal: lid)
                    // an ID the library already uses stays the library's
                    guard library[id] == nil, byLocal[lid] == nil else { return }
                    if items[id] == nil {
                        items[id] = localItem(a, id: id, record: nil, tags: [])
                        assets[lid] = a
                    }
                    if seen.insert(id).inserted { members.append(id) }
                }
            }
            members.sort { (items[$0]!.taken, $0) < (items[$1]!.taken, $1) }
            let first = members.first.flatMap { items[$0]?.taken }, last = members.last.flatMap { items[$0]?.taken }
            albums.append(SharedAlbum(id: "album-" + assetID(forLocal: c.localIdentifier), localID: c.localIdentifier,
                                      title: c.localizedTitle ?? "", members: members,
                                      start: c.startDate ?? first, end: c.endDate ?? last))
        }
        return (items, albums, SharedAssets(assets))
    }

    nonisolated static func build(canRead: Bool, records: [String: BackupRecord], cloud: [Int64: CloudItem],
                                  claimed: Set<Int64>, ratios: [String: Double], favorites: [String: Bool]) -> Built {
        var b = Built()
        func add(_ it: CatalogItem, hidden: Bool) {
            b.items[it.asset.id] = it
            if hidden { b.hidden.append(it.asset.id); return }
            b.months[monthKey(it.asset.date), default: []].append(it.asset.id)
            for t in it.tags { b.tags[t, default: []].append(it.asset.id) }
        }
        var present = Set<String>()
        if canRead {
            let selfies = smartAlbum(.smartAlbumSelfPortraits)
            let animated = smartAlbum(.smartAlbumAnimated)
            let raw = smartAlbum(.smartAlbumRAW)
            let result = PHAsset.fetchAssets(with: fetchOptions(hidden: true))
            result.enumerateObjects { a, _, _ in
                autoreleasepool {
                    // never part of the library (the shared albums below list them)
                    if a.sourceType.contains(.typeCloudShared) { return }
                    let lid = a.localIdentifier
                    present.insert(lid)
                    let id = records[lid]?.assetID ?? assetID(forLocal: lid)
                    let rec = records[lid]
                    add(localItem(a, id: id, record: rec, tags: tags(a, selfies: selfies, animated: animated, raw: raw)),
                        hidden: a.isHidden)
                    b.byLocal[lid] = id
                }
            }
        }
        // Freed: no longer on the iPhone, shown from the snapshot taken before removal.
        for r in records.values where r.freed && !present.contains(r.localID) {
            guard let s = r.snapshot else { continue }
            let ratio = s.width > 0 && s.height > 0 ? Double(s.width) / Double(s.height) : 1
            let asset = Asset(id: r.assetID, isImage: !s.isVideo, isFavorite: favorites[r.assetID] ?? s.favorite,
                              date: s.date.addingTimeInterval(TimeInterval(s.offset)), ratio: ratio,
                              durationMs: s.durationMs, livePhotoVideoId: s.live && r.liveEntryHash != nil ? "live-\(r.assetID)" : nil,
                              city: nil, country: nil)
            var t: [String] = s.screenshot ? [tagPrefix + "Bildschirmfotos"] : []
            if s.live && r.liveEntryHash != nil { t.append(tagPrefix + "Live Photos") }
            add(CatalogItem(asset: asset, source: .freed(r.localID), token: token(modified: r.modified), taken: s.date,
                            offset: s.offset, width: s.width, height: s.height, latitude: s.latitude, longitude: s.longitude,
                            filename: s.filename, size: r.size, mime: nil, entryID: r.entryID, entryHash: r.editedEntryHash ?? r.entryHash,
                            liveHash: r.liveEntryHash, tags: t), hidden: false)
        }
        // Drime-only files: pair Live Photo stills with their video (same folder and name, like Drime's own gallery).
        var loose = cloud.values.filter { !claimed.contains($0.entryID) }
        #if DEBUG && targetEnvironment(simulator)
        // Exercise real cloud preview, editing and sharing without a token or a persistent ledger row.
        if ProcessInfo.processInfo.environment["HR_VIEWER_SAMPLE"] == "cloud",
           let data = try? Data(contentsOf: URL(fileURLWithPath: "/tmp/hr-tall.png")) {
            let file = MediaSource.shared.originals.appendingPathComponent("hr-tall.png")
            if (try? data.write(to: file, options: .atomic)) != nil {
                loose.append(CloudItem(entryID: -1, hash: "hr-tall", name: "Screenshot.png",
                                       size: Int64(data.count), folder: "", mime: "image/png"))
            }
        }
        #endif
        var videosByStem: [String: CloudItem] = [:]
        for c in loose where c.isVideo { videosByStem["\(c.folder)/\(c.stem.lowercased())"] = c }
        var pairedVideos = Set<Int64>()
        for c in loose where !c.isVideo {
            if let v = videosByStem["\(c.folder)/\(c.stem.lowercased())"] { pairedVideos.insert(v.entryID) }
        }
        for c in loose where !pairedVideos.contains(c.entryID) {
            let id = cloudID(c.entryID)
            let taken = c.captured ?? c.modified ?? Date(timeIntervalSince1970: 0)
            let offset = TimeZone.current.secondsFromGMT(for: taken)
            let liveVideo = c.isVideo ? nil : videosByStem["\(c.folder)/\(c.stem.lowercased())"]
            let asset = Asset(id: id, isImage: !c.isVideo, isFavorite: favorites[id] ?? false,
                              date: taken.addingTimeInterval(TimeInterval(offset)), ratio: ratios[id] ?? 1,
                              durationMs: nil, livePhotoVideoId: liveVideo.map { _ in "live-\(id)" }, city: nil, country: nil)
            var t: [String] = []
            if liveVideo != nil { t.append(tagPrefix + "Live Photos") }
            if c.name.lowercased().hasPrefix("screenshot") || c.name.hasPrefix("Bildschirmfoto") { t.append(tagPrefix + "Bildschirmfotos") }
            add(CatalogItem(asset: asset, source: .cloud(c.entryID), token: "~c\(c.entryID)", taken: taken, offset: offset,
                            width: 0, height: 0, latitude: nil, longitude: nil, filename: c.name, size: c.size, mime: c.mime,
                            entryID: c.entryID, entryHash: c.hash, liveHash: liveVideo?.hash, tags: t), hidden: false)
        }
        if canRead {
            let shared = buildShared(library: b.items, byLocal: b.byLocal)
            b.shared = shared.items; b.sharedAlbums = shared.albums; b.sharedAssets = shared.assets
        }
        for (k, ids) in b.months {
            let sorted = ids.sorted { (b.items[$0]!.asset.date, $0) < (b.items[$1]!.asset.date, $1) }
            b.months[k] = sorted
            var h = Hasher()
            for id in sorted {
                let it = b.items[id]!
                h.combine(id); h.combine(it.token); h.combine(it.asset.isFavorite); h.combine(it.asset.ratio)
                h.combine(it.asset.livePhotoVideoId)
            }
            b.signatures[k] = h.finalize()
        }
        return b
    }
}
