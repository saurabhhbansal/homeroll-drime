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
    var tags: [String]
    /// Freed items: localIdentifier of their compressed copy in the Photos library (previews come from there)
    var standIn: String? = nil
    /// Further compressed copies of this photo in the Photos library (localIdentifiers): not items of their own
    var copies: [String] = []
    /// Ledger keys of records that are this photo once more (its original came back to the iPhone under a new identifier)
    var twins: [String] = []
    /// Files in Drime that are compressed copies of this photo (another app uploaded them)
    var copyEntries: [Int64] = []
    var isLocal: Bool { if case .local = source { return true }; return false }
    var localID: String? { if case .local(let l) = source { return l }; return nil }
    /// Neither the original nor a compressed copy is in Photos: only then the app stores previews of its own.
    var needsPreview: Bool { !isLocal && standIn == nil }
}

/// An iCloud Shared Album (view-only): shown under "Shared Albums", never part of the library – not in the
/// timeline or its counts, never backed up, analysed or freed. Its items live in `PhotoIndex.sharedItems`.
struct SharedAlbum: Sendable {
    let id: String
    /// the PHAssetCollection's localIdentifier; empty: gone from iCloud, shown from its copies in Drime (`AlbumSync`)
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
    /// Compressed copies in Photos that are part of another item (localIdentifiers)
    @ObservationIgnored private(set) var foldedCopies: Set<String> = []
    /// The numbers every screen shows, counted with the build
    private(set) var counts = LibraryCounts()
    /// Items of iCloud Shared Albums – looked up by ID only (viewer, album grid), never listed with the library.
    @ObservationIgnored private(set) var sharedItems: [String: CatalogItem] = [:]
    @ObservationIgnored private(set) var sharedAlbums: [SharedAlbum] = []
    /// Clips of Live Photos whose photo is not in the library (left over from shared albums, say): not videos anybody
    /// made, so they are listed under Storage only. Nothing deletes them on its own.
    private(set) var clips: [String: CatalogItem] = [:]
    /// Videos that could be such clips, not looked into yet (`ClipCheck`)
    @ObservationIgnored private(set) var unsureClips: [CatalogItem] = []
    /// Photos of the albums that are excluded from All Photos
    private(set) var leftOut = LeftOut()
    /// Bumped on every finished build (observed by RootView → timeline reload).
    private(set) var version = 0
    private(set) var ready = false

    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored private var observing = false
    @ObservationIgnored private var builtLedger = -1
    /// `Ledger.takenAway` when the finished build was begun
    @ObservationIgnored private var builtTaken = -1

    nonisolated static let tagPrefix = "Kategorie/"

    var authorized: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    func start() {
        register()
        if !ready && job == nil { rebuild() }
        else if builtAccess != authorized { rebuild() }   // access granted/changed (e.g. in Settings) since the last build
        // Restored on a new device: the first page is done, but iOS asks for the photos once more. Without waiting for
        // the answer the library would stay empty until the app is opened again.
        if BackupEngine.shared.consented, !asking, PHPhotoLibrary.authorizationStatus(for: .readWrite) == .notDetermined {
            asking = true
            Task {
                _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
                asking = false
                if builtAccess != authorized { rebuild() }
            }
        }
    }
    @ObservationIgnored private var asking = false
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
        let records = ledger.records, cloud = ledger.cloud, names = ledger.names
        let ratios = ledger.extras.compactMapValues(\.ratio)
        let favorites = ledger.extras.compactMapValues(\.favorite)
        let hidden = Set(ledger.extras.compactMap { $0.value.hidden == true ? $0.key : nil })
        let motion = ledger.extras.compactMapValues(\.motion), marks = FileMarks.shared.all
        let revision = ledger.revision, taken = ledger.takenAway
        let excluded = ExcludedAlbums.shared.ids
        let canRead = authorized
        // "Limited Access" shows some photos only: an original that is not visible may still be on the iPhone
        let full = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
        builtAccess = canRead
        let previous = job
        job = Task {
            await previous?.value
            #if DEBUG && targetEnvironment(simulator)
            // as on a busy iPhone: Photos reports a change right after the first build, and the second one takes long
            if Self.slowSecond, !self.items.isEmpty { Log.note("index: the second build waits (test)"); try? await Task.sleep(for: .seconds(120)) }
            #endif
            let begun = Date()
            var built = await Task.detached(priority: .userInitiated) {
                Self.build(canRead: canRead, full: full, records: records, cloud: cloud, names: names,
                           ratios: ratios, favorites: favorites, hidden: hidden, motion: motion, excluded: excluded, marks: marks)
            }.value
            #if DEBUG && targetEnvironment(simulator)
            if AlbumSync.shared.isSample {
                let some = built.items.values.filter { $0.localID != nil && !$0.asset.isHidden }.sorted { ($0.taken, $0.asset.id) < ($1.taken, $1.asset.id) }.prefix(6)
                for i in some { built.shared[i.asset.id] = i }
                built.sharedAlbums.append(SharedAlbum(id: AlbumSync.sampleID, localID: "sample", title: "Summer", members: some.map(\.asset.id),
                                                      start: some.first?.taken, end: some.last?.taken))
            }
            #endif
            // albums shared through Drime: apart from the library like the iCloud ones
            let drime = SharedAlbums.shared.catalog()
            // copies of iCloud albums' photos, where iCloud has them no more
            let synced = AlbumSync.shared.catalog(items: built.shared, albums: built.sharedAlbums)
            let shared = built.shared.merging(drime.items) { icloud, _ in icloud }.merging(synced.items) { first, _ in first }
            MediaSource.shared.update(built.items, shared: shared.merging(built.clips) { s, _ in s }, sharedAssets: built.sharedAssets)
            let own: [(Int64, String)] = cloud.values.compactMap { c in c.thumbnail.map { (c.entryID, $0) } }
            CloudThumbs.shared.set(drime.thumbs.merging(synced.thumbs) { a, _ in a }.merging(own) { _, library in library })
            self.items = built.items
            self.months = built.months
            self.signatures = built.signatures
            self.byLocal = built.byLocal
            self.hiddenIDs = built.hidden
            if ExcludedAlbums.shared.ids == excluded { self.setLeftOut(built.leftOut) } else { self.findLeftOut() }
            self.tagged = built.tags
            self.sharedItems = shared
            self.sharedAlbums = synced.albums + drime.albums
            if !self.clips.isEmpty || !built.clips.isEmpty { self.clips = built.clips }
            self.unsureClips = built.unsureClips
            self.foldedCopies = built.folded
            if self.counts != built.counts { self.counts = built.counts }
            ledger.saveNames(built.names)
            let current = ledger.revision == revision
            // what the build found out about the copies goes into the ledger, unless a record changed meanwhile
            var linked = 0
            ledger.together {
                for x in built.repairs where ledger.record(local: x.after.localID) == x.before { ledger.save(x.after); linked += 1 }
            }
            if linked > 0 { Log.note("compressed copies: \(linked) records linked") }
            self.builtLedger = current ? ledger.revision : revision
            self.builtTaken = taken
            self.ready = true
            Log.note("index built: auth=\(PHPhotoLibrary.authorizationStatus(for: .readWrite).rawValue) canRead=\(canRead) items=\(built.items.count) months=\(built.months.count) hidden=\(built.hidden.count) sharedAlbums=\(built.sharedAlbums.count) sharedItems=\(built.shared.count) seconds=\(String(format: "%.1f", Date().timeIntervalSince(begun)))")
            #if DEBUG && targetEnvironment(simulator)
            if Self.slowSecond, self.version == 0 { self.rebuild() }
            #endif
            self.version += 1
            self.readNames(built.unread)
            ClipCheck.shared.kick()
            FileMarks.shared.kick()
        }
    }

    private func setLeftOut(_ new: LeftOut) {
        guard leftOut != new else { return }
        leftOut = new
        ExcludedAlbums.remember(new)
        Log.note("excluded albums: \(ExcludedAlbums.shared.ids.count), \(new.ids.count) items left out of All Photos")
    }

    /// An album was excluded or shown again: at once, without reading the whole library again.
    func findLeftOut() {
        guard ready else { return }   // the build in progress does it
        let excluded = ExcludedAlbums.shared.ids, items = self.items, byLocal = self.byLocal, records = Ledger.shared.records
        let full = PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized, at = version
        Task {
            let new = await Task.detached(priority: .userInitiated) {
                Self.leftOut(excluded, items: items, byLocal: byLocal, records: records, full: full)
            }.value
            // changed once more, or the library was read meanwhile: that answer counts
            guard ExcludedAlbums.shared.ids == excluded, version == at else {
                if ExcludedAlbums.shared.ids == excluded { findLeftOut() }
                return
            }
            setLeftOut(new)
        }
    }

    /// The same items an excluded album's own page lists (`Albums.members`).
    nonisolated private static func leftOut(_ excluded: Set<String>, items: [String: CatalogItem], byLocal: [String: String],
                                            records: [String: BackupRecord], full: Bool) -> LeftOut {
        guard !excluded.isEmpty else { return LeftOut() }
        var members = Set<String>(), there = Set<String>()
        for sub in Albums.subtypes {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: sub, options: nil).enumerateObjects { c, _, _ in
                guard excluded.contains(Albums.id(c)) else { return }
                there.insert(c.localIdentifier)
                PHAsset.fetchAssets(in: c, options: fetchOptions(hidden: false)).enumerateObjects { a, _, _ in
                    if let id = byLocal[a.localIdentifier] { members.insert(id) }
                }
            }
        }
        // no longer on the iPhone: the albums they were in. A deleted album leaves nothing out; without access to all photos nobody
        // can tell whether it is deleted.
        for r in records.values where r.freed {
            if (r.snapshot?.albums ?? []).contains(where: { there.contains($0) || (!full && excluded.contains(Albums.id(forLocal: $0))) }) {
                members.insert(r.assetID)
            }
        }
        return LeftOut(members) { id in items[id].flatMap { $0.asset.isHidden ? nil : monthKey($0.asset.date) } }
    }

    @ObservationIgnored private var naming: Task<Void, Never>?

    /// Reads the names a build left out (the first run after an update or a restore), a few at a time and only once
    /// per item. Rebuilds when compressed copies turned up.
    private func readNames(_ lids: [String]) {
        guard naming == nil, !lids.isEmpty else { return }
        naming = Task {
            var found = false
            for start in stride(from: 0, to: lids.count, by: 200) {
                let part = Array(lids[start..<min(lids.count, start + 200)])
                let names = await Task.detached(priority: .utility) { Self.originalNames(part) }.value
                Ledger.shared.saveNames(names)
                if !found { found = names.values.contains(where: StandIn.isMarked) }
            }
            naming = nil
            if found { rebuild() }
        }
    }

    /// Every compressed copy in Photos is known and linked to its original afterwards, as far as there is one.
    func linkCopies() async {
        rebuild()
        await job?.value
        await naming?.value
        await job?.value
    }

    /// The finished build may answer while another one runs: it has photos, and nothing was hidden, deleted or disconnected since.
    /// For screens that would show nothing otherwise; they load again when the next build is done (`version`).
    var answersNow: Bool { ready && !months.isEmpty && builtTaken == Ledger.shared.takenAway }

    #if DEBUG && targetEnvironment(simulator)
    /// The first start on a busy iPhone, for the test: nothing stored to show, and a second build that takes two minutes
    nonisolated static let slowSecond = ProcessInfo.processInfo.environment["HR_SLOW_INDEX"] == "1"
    #endif

    /// Waits for a build in progress (callers that need fresh data).
    func settled() async {
        if !ready && job == nil { rebuild() }
        await job?.value
    }

    func item(_ id: String) -> CatalogItem? { items[id] }
    /// Library item or a clip without its photo: what can be deleted or made a favourite.
    func ownItem(_ id: String) -> CatalogItem? { items[id] ?? clips[id] }
    func id(forLocal lid: String) -> String? { byLocal[lid] }
    /// Library item or, failing that, an item of a shared album (screens that show one photo or one album).
    func anyItem(_ id: String) -> CatalogItem? { ownItem(id) ?? sharedItems[id] }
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
        var clips: [String: CatalogItem] = [:]
        var unsureClips: [CatalogItem] = []
        var folded: Set<String> = []
        var counts = LibraryCounts()
        var leftOut = LeftOut()
        /// Original names read in this build, and the items whose name is still to be read
        var names: [String: String] = [:]
        var unread: [String] = []
        var repairs: [Repair] = []
    }

    /// A ledger record the build corrected (`before` nil: a new one).
    struct Repair: Sendable { let before: BackupRecord?; let after: BackupRecord }

    nonisolated static func fetchOptions(hidden: Bool) -> PHFetchOptions {
        let o = PHFetchOptions()
        o.includeHiddenAssets = hidden
        o.predicate = NSPredicate(format: "mediaType == %d OR mediaType == %d", PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        return o
    }

    /// Many photos asked for at once and off the main thread: one by one, hundreds of them hold up the app for seconds.
    nonisolated static func assets(_ lids: [String]) async -> [PHAsset] {
        guard !lids.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) {
            var out: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: lids, options: fetchOptions(hidden: true)).enumerateObjects { a, _, _ in out.append(a) }
            return out
        }.value
    }

    /// Those of these items that Photos shows (not the other frames of a burst)
    nonisolated static func visible(_ lids: [String]) -> Set<String> {
        var out = Set<String>()
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            if a.burstIdentifier == nil || a.representsBurst || a.burstSelectionTypes.contains(.userPick) { out.insert(a.localIdentifier) }
        }
        return out
    }

    /// Photos chose another frame to stand for a burst: the record that belongs to it, by the burst (`PhotoParts.predecessor`).
    nonisolated static func movedBursts(_ records: [String: BackupRecord], present: Set<String>) -> [String: BackupRecord] {
        let lost = records.values.filter { !$0.freed && !present.contains($0.localID) }.map(\.localID)
        guard !lost.isEmpty else { return [:] }
        let o = fetchOptions(hidden: true)
        o.includeAllBurstAssets = true
        var out: [String: BackupRecord] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: lost, options: o).enumerateObjects { a, _, _ in
            if let b = a.burstIdentifier, out[b] == nil { out[b] = records[a.localIdentifier] }
        }
        return out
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
        if s.contains(.videoScreenRecording) { t.append("Bildschirmaufnahmen") }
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
        let loc = a.location?.coordinate, place = PlaceNames.shared?.place(loc?.latitude, loc?.longitude)
        let asset = Asset(id: id, isImage: !video, isFavorite: a.isFavorite,
                          date: taken.addingTimeInterval(TimeInterval(offset)),
                          ratio: w > 0 && h > 0 ? Double(w) / Double(h) : 1,
                          durationMs: video ? Int(a.duration * 1000) : nil,
                          livePhotoVideoId: live ? "live-\(id)" : nil, city: place?.city, country: place?.country,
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

    // MARK: Compressed copies

    /// Compressed copies exist since this day (with a margin); Photos stamps an item it adds as modified now.
    nonisolated static let copiesSince = Date(timeIntervalSince1970: 1_797_465_600)   // 17 Dec 2026

    /// Reading the original file name takes about a millisecond: only for items that could be a compressed copy
    /// (added since there are any, and small) or the returned original of a freed one (new and not backed up).
    nonisolated static func needsName(_ a: PHAsset, backedUp: Bool) -> Bool {
        if let m = a.modificationDate, m < copiesSince { return false }
        guard backedUp else { return true }
        if a.mediaSubtypes.contains(.photoLive) { return false }
        let short = min(a.pixelWidth, a.pixelHeight), long = max(a.pixelWidth, a.pixelHeight)
        return a.mediaType == .video ? long <= 1300 : long <= 2050 || short <= 1610
    }

    nonisolated static func originalName(_ a: PHAsset) -> String {
        let res = PHAssetResource.assetResources(for: a)
        return (res.first { $0.type == .photo || $0.type == .video } ?? res.first)?.originalFilename ?? ""
    }

    nonisolated static func originalNames(_ lids: [String]) -> [String: String] {
        var out: [String: String] = [:]
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            autoreleasepool { out[a.localIdentifier] = originalName(a) }
        }
        return out
    }

    /// What a freed item looks like, taken from its compressed copy.
    nonisolated static func snapshot(ofCopy a: PHAsset, filename: String, live: Bool) -> ItemSnapshot {
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        let video = a.mediaType == .video
        var albums: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in albums.append(c.localIdentifier) }
        let loc = a.location?.coordinate
        return ItemSnapshot(date: taken, offset: TimeZone.current.secondsFromGMT(for: taken), isVideo: video,
                            width: a.pixelWidth, height: a.pixelHeight, durationMs: video ? Int(a.duration * 1000) : nil,
                            favorite: a.isFavorite, latitude: loc?.latitude, longitude: loc?.longitude, filename: filename,
                            live: live, screenshot: false, albums: albums)
    }

    nonisolated private static func ratio(_ w: Int, _ h: Int) -> Double? { w > 0 && h > 0 ? Double(w) / Double(h) : nil }

    /// Backup records and compressed copies while a build sorts out what belongs together. An original and its copies
    /// are one item: a copy is linked to its record (after a crash, a reinstall or a second copy the ledger may not
    /// know it), and shows on its own only when there is no original anywhere. Nothing is deleted.
    struct CopyLinks {
        typealias Ref = CatalogRules.Ref
        typealias Thing = CatalogRules.Thing

        /// The iPhone's originals and its compressed copies (localIdentifier → item)
        var present: Set<String> = []
        var copies: [String: PHAsset] = [:]
        var copyNames: [(lid: String, name: String)] = []
        /// Names and times of the iPhone's originals
        var originals: [Thing] = []
        /// IDs hidden in this app
        var flagged: Set<String> = []

        private(set) var records: [String: BackupRecord]
        private let before: [String: BackupRecord]
        private var changed: Set<String> = []
        /// Freed items: favorite and hidden come from their copy in Photos
        private(set) var flags: [String: (favorite: Bool, hidden: Bool)] = [:]
        /// Item → its further copies in Photos / records that are the same photo / copies in Drime
        private(set) var extra: [Ref: [String]] = [:]
        private(set) var twins: [Ref: [String]] = [:]
        private(set) var copyEntries: [Ref: [Int64]] = [:]
        /// Records and Drime files that are part of another item
        private(set) var hiddenRecords: Set<String> = []
        private(set) var hiddenEntries: Set<Int64> = []
        /// Copies without an original: items of their own
        private(set) var alone: [String] = []
        /// Drime file → record that claims it
        private(set) var owner: [Int64: String] = [:]
        /// Drime files without a record, by name stem
        private var unclaimed: [String: [CloudItem]] = [:]

        init(_ r: [String: BackupRecord]) { records = r; before = r }

        var folded: Set<String> { Set(copies.keys).subtracting(alone) }
        var repairs: [Repair] { changed.compactMap { k in records[k].map { Repair(before: before[k], after: $0) } }.filter { $0.before != $0.after } }

        mutating func change(_ r: BackupRecord) { records[r.localID] = r; changed.insert(r.localID); claim(r) }

        private mutating func claim(_ r: BackupRecord) {
            func weight(_ k: String) -> Int { present.contains(k) ? 2 : records[k]?.freed == true ? 1 : 0 }
            for e in r.entries {
                if let o = owner[e], o != r.localID, (weight(o), r.localID) >= (weight(r.localID), o) { continue }
                owner[e] = r.localID
            }
        }

        private func hasCopy(_ r: BackupRecord) -> Bool { r.standIn.map { copies[$0] != nil } ?? false }

        /// `full`: every photo on the iPhone is visible – only then a missing original means it was removed.
        mutating func resolve(cloud: [Int64: CloudItem], full: Bool) {
            for r in records.values { claim(r) }
            // Originals back on the iPhone (Recently Deleted): no longer freed; the copy stays part of the item
            for (k, r) in records where r.freed && present.contains(k) { var x = r; x.freed = false; change(x) }
            // Hide removed the original, but the app ended before it noted that
            for (k, r) in records where HiddenRules.leftUnnoted(freed: r.freed, present: present.contains(k), snapshot: r.snapshot != nil,
                                                                hidden: flagged.contains(r.assetID), full: full) {
                var x = r; x.freed = true; change(x)
            }

            // 1. everything that can be an original; records of copies (made by earlier versions) are matched themselves
            var things = originals
            var copiedRecords: [Thing] = []
            for (k, r) in records where !present.contains(k) && copies[k] == nil {
                guard r.freed || full else { continue }
                let c = cloud[r.entryID]
                let name = r.snapshot?.filename ?? r.name
                let video = r.snapshot?.isVideo ?? c?.isVideo ?? false
                let t = Thing(ref: .record(k), name: name, video: video, date: r.snapshot?.date ?? c?.captured,
                              ratio: r.snapshot.flatMap { ratio($0.width, $0.height) },
                              rank: r.freed ? (hasCopy(r) ? 2 : 1) : 3, exactOnly: !r.freed,
                              length: r.snapshot?.durationMs.map { Double($0) / 1000 })
                if StandIn.isMarked(name) { if r.freed { copiedRecords.append(t) } } else { things.append(t) }
            }
            var cloudCopies: [Thing] = []
            for c in cloud.values {
                let marked = StandIn.isMarked(c.name)
                if let k = owner[c.entryID], let r = records[k] {
                    if r.files != nil, r.partEntries.contains(c.entryID) { continue }   // a frame, the RAW …: no name of its own
                    // Drime's name and time of an original, as another way to recognise it
                    let live = r.liveEntryID == c.entryID || c.isVideo != (r.snapshot?.isVideo ?? cloud[r.entryID]?.isVideo ?? c.isVideo)
                    guard !marked, !live, copies[k] == nil, !StandIn.isMarked(r.snapshot?.filename ?? r.name) else { continue }
                    let here = present.contains(k)
                    guard here || r.freed || full else { continue }
                    things.append(Thing(ref: here ? .local(k) : .record(k), name: c.name, video: c.isVideo, date: c.captured, dated: c.hasCaptureTime,
                                        rank: here ? 0 : r.freed ? (hasCopy(r) ? 2 : 1) : 3, exactOnly: !here && !r.freed))
                } else {
                    let t = Thing(ref: .cloud(c.entryID), name: c.name, video: c.isVideo, date: c.captured, dated: c.hasCaptureTime, rank: 4)
                    if marked { cloudCopies.append(t) } else {
                        things.append(t)
                        unclaimed[CatalogRules.stem(c.name), default: []].append(c)
                    }
                }
            }
            // 2. match the copies nobody owns (sorted: the same result on every build)
            var linked: [(lid: String, owner: String)] = []
            var loose: [Thing] = []
            var ownerOfCopy: [String: String] = [:]
            for r in records.values.sorted(by: { $0.localID < $1.localID }) { if let s = r.standIn { ownerOfCopy[s] = r.localID } }
            for (lid, name) in copyNames.sorted(by: { $0.lid < $1.lid }) {
                if let o = ownerOfCopy[lid], o != lid { linked.append((lid, o)); continue }
                guard let a = copies[lid] else { continue }
                loose.append(Thing(ref: .local(lid), name: name, video: a.mediaType == .video, date: a.creationDate,
                                   ratio: ratio(a.pixelWidth, a.pixelHeight), length: a.duration))
            }
            copiedRecords.sort { a, b in "\(a.ref)" < "\(b.ref)" }
            cloudCopies.sort { a, b in "\(a.ref)" < "\(b.ref)" }
            let found = CatalogRules.fold(copiedRecords + loose + cloudCopies, into: things)

            // 3. records of copies first: their own copies move on to the original
            for t in copiedRecords {
                guard case .record(let k) = t.ref, let m = found[t.ref] else { continue }
                hiddenRecords.insert(k)
                twins[place(m.ref), default: []].append(k)
                // the original's record was never marked as freed: it is the item now
                if case .record(let o) = m.ref, var r = records[o], !r.freed, var s = records[k]?.snapshot {
                    s.filename = r.name
                    r.freed = true; r.snapshot = r.snapshot ?? s
                    change(r)
                }
            }
            for (lid, o) in linked {
                if let m = found[.record(o)], hiddenRecords.contains(o) { attach(lid, to: m, cloud: cloud, full: full) }
                else { attach(lid, to: .init(ref: present.contains(o) ? .local(o) : .record(o), exact: true), cloud: cloud, full: full) }
            }
            for t in loose {
                guard case .local(let lid) = t.ref else { continue }
                if let m = found[t.ref] { attach(lid, to: m, cloud: cloud, full: full) } else { alone.append(lid) }
            }
            for t in cloudCopies {
                guard case .cloud(let e) = t.ref, let m = found[t.ref] else { continue }
                // the original is in Drime, but its item was removed on the iPhone: nothing to show the copy with
                if case .record(let k) = place(m.ref), records[k]?.freed != true { continue }
                hiddenEntries.insert(e)
                if m.exact { copyEntries[place(m.ref), default: []].append(e) }
            }
            foldReturned()
        }

        /// The item that shows a match: a file that has a record by now is shown by the record.
        private func place(_ ref: Ref) -> Ref {
            guard case .cloud(let e) = ref, let k = owner[e] else { return ref }
            return .record(k)
        }

        private mutating func attach(_ lid: String, to m: CatalogRules.Match, cloud: [Int64: CloudItem], full: Bool) {
            // by name only: shown as one item, but neither linked in the ledger nor deleted with it
            guard m.exact, let a = copies[lid] else { return }
            let ref = place(m.ref)
            switch ref {
            case .local:
                extra[ref, default: []].append(lid)
            case .record(let k):
                guard var r = records[k] else { return }
                if let s = r.standIn, s != lid, copies[s] != nil { extra[ref, default: []].append(lid); break }
                flags[k] = (a.isFavorite, a.isHidden)
                if r.freed, r.standIn == lid, r.snapshot != nil { break }
                // Free Up removed the original and the app ended before it noted that, or the noted copy is gone
                r.freed = true
                if r.snapshot == nil { r.snapshot = PhotoIndex.snapshot(ofCopy: a, filename: r.name, live: r.liveEntryID != nil) }
                r.standIn = lid; r.standInSize = FreeUp.size(of: a)
                change(r)
            case .cloud(let e):
                guard full, let c = cloud[e], let taken = a.creationDate else { extra[ref, default: []].append(lid); break }
                adopt(lid, a, c, taken: taken)
            }
        }

        /// After a reinstall: the copy and its original in Drime become a freed item again. It keeps the ID the file had
        /// in the library, so people, search, favorite and hidden stay.
        private mutating func adopt(_ lid: String, _ a: PHAsset, _ found: CloudItem, taken: Date) {
            let video = found.isVideo
            let same = (unclaimed[CatalogRules.stem(found.name)] ?? []).filter { c in
                owner[c.entryID] == nil && (c.captured.map { CatalogRules.sameMoment($0, taken, slack: c.isVideo && !video ? CatalogRules.motionSlack : 2) } ?? false)
            }.sorted { $0.entryID < $1.entryID }
            let main = same.first { $0.isVideo == video && !CatalogRules.isEdited($0.name) } ?? found
            let edited = CatalogRules.isEdited(main.name) ? nil : same.first { $0.isVideo == video && CatalogRules.isEdited($0.name) }
            let live = video ? nil : same.first { $0.isVideo && $0.size <= CatalogRules.motionLimit && !CatalogRules.isEdited($0.name) }
            let key = "freed/" + lid   // the original's localIdentifier is gone with it
            var r = BackupRecord(localID: key, assetID: PhotoIndex.cloudID(main.entryID), modified: taken.timeIntervalSince1970,
                                 entryID: main.entryID, entryHash: main.hash, sha256: main.fileHash, size: main.size, name: main.name)
            r.liveEntryID = live?.entryID; r.liveEntryHash = live?.hash
            r.editedEntryID = edited?.entryID; r.editedEntryHash = edited?.hash
            r.editedModified = edited != nil ? r.modified : nil
            r.verified = true; r.freed = true
            r.snapshot = PhotoIndex.snapshot(ofCopy: a, filename: main.name, live: live != nil)
            r.standIn = lid; r.standInSize = FreeUp.size(of: a)
            flags[key] = (a.isFavorite, a.isHidden)
            change(r)
        }

        /// The original is on the iPhone again under a new identifier (imported again, put back by hand), or two records
        /// have the same files in Drime: one item. (A duplicate with an edit of its own has another edited file.)
        private mutating func foldReturned() {
            struct Files: Hashable { let original: Int64; let edited: Int64? }
            var shown: [Files: Ref] = [:]
            for k in present.sorted() {
                guard let r = records[k] else { continue }
                let files = Files(original: r.entryID, edited: r.editedEntryID)
                if shown[files] == nil { shown[files] = .local(k) }
            }
            let new = CatalogRules.Moments(originals.filter { t in
                if case .local(let k) = t.ref { return records[k] == nil }
                return false
            })
            let freed = records.values.filter { $0.freed && !present.contains($0.localID) && !hiddenRecords.contains($0.localID) }
                .sorted { (hasCopy($0) ? 0 : 1, $0.localID) < (hasCopy($1) ? 0 : 1, $1.localID) }
            for r in freed {
                let returned = r.snapshot.flatMap { s -> Ref? in
                    new.at(s.date, CatalogRules.stem(s.filename), video: s.isVideo)
                        .first { t in ratio(s.width, s.height).map { a in t.ratio.map { abs($0 / a - 1) < 0.03 } ?? false } ?? false
                            && !CatalogRules.trimmed(t.length, of: s.durationMs.map { Double($0) / 1000 }) }?.ref
                }
                let files = Files(original: r.entryID, edited: r.editedEntryID)
                guard let same = shown[files] ?? returned else { shown[files] = .record(r.localID); continue }
                let old = Ref.record(r.localID)
                let itsTwins = twins.removeValue(forKey: old) ?? [], itsCopies = extra.removeValue(forKey: old) ?? []
                let itsEntries = copyEntries.removeValue(forKey: old) ?? []
                hiddenRecords.insert(r.localID)
                twins[same, default: []] += [r.localID] + itsTwins
                extra[same, default: []] += itsCopies
                if let copy = r.standIn, copies[copy] != nil { extra[same, default: []].append(copy) }
                copyEntries[same, default: []] += itsEntries
            }
        }
    }

    // MARK: Build

    nonisolated static func build(canRead: Bool, full: Bool, records: [String: BackupRecord], cloud: [Int64: CloudItem], names: [String: String],
                                  ratios: [String: Double], favorites: [String: Bool], hidden: Set<String>, motion: [String: Bool] = [:], excluded: Set<String> = [], marks: [String: String] = [:]) -> Built {
        var b = Built()
        var links = CopyLinks(records)
        links.flagged = hidden
        func add(_ item: CatalogItem, _ ref: CatalogRules.Ref) {
            var it = item
            it.tags += FileMarks.tags(marks[it.asset.id])
            it.copies = links.extra[ref] ?? []; it.twins = links.twins[ref] ?? []; it.copyEntries = links.copyEntries[ref] ?? []
            // freed items with a copy in Photos take its hidden flag (set below); other Drime items the app's own
            if !it.isLocal, it.standIn == nil { it.asset.isHidden = hidden.contains(it.asset.id) }
            // hidden in this app and waiting to leave Photos (see PrivateHide): hidden here already
            else if hidden.contains(it.asset.id) { it.asset.isHidden = true }
            // hidden under another ID of the same photo: another record, or one of its files in Drime
            if !it.asset.isHidden, !hidden.isEmpty {
                var own: [String] = it.twins
                switch ref { case .local(let k), .record(let k): own.append(k); case .cloud: break }
                let known = own.compactMap { links.records[$0] }
                let entries = known.flatMap(\.entries) + it.copyEntries + [it.entryID].compactMap { $0 }
                if known.contains(where: { hidden.contains($0.assetID) }) || HiddenRules.isHidden(it.asset.id, entries: entries, flagged: hidden) {
                    it.asset.isHidden = true
                }
            }
            b.items[it.asset.id] = it
            if it.asset.isHidden { b.hidden.append(it.asset.id); return }
            b.months[monthKey(it.asset.date), default: []].append(it.asset.id)
            for t in it.tags { b.tags[t, default: []].append(it.asset.id) }
        }

        // 1. The iPhone's library. Compressed copies of freed items are not items of their own.
        let known = Set(records.values.compactMap(\.standIn))
        var rows: [CatalogItem] = []
        let selfies = canRead ? smartAlbum(.smartAlbumSelfPortraits) : []
        let animated = canRead ? smartAlbum(.smartAlbumAnimated) : []
        let raw = canRead ? smartAlbum(.smartAlbumRAW) : []
        var bursts: [PHAsset] = [], moved: [String: BackupRecord] = [:]
        func row(_ a: PHAsset) -> CatalogItem {
            let rec = records[a.localIdentifier]
            return localItem(a, id: rec?.assetID ?? a.burstIdentifier.flatMap { moved[$0]?.assetID } ?? assetID(forLocal: a.localIdentifier), record: rec,
                             tags: tags(a, selfies: selfies, animated: animated, raw: raw))
        }
        if canRead {
            var budget = 150   // names read right away (new copies never flash up); more are read after the build
            PHAsset.fetchAssets(with: fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                autoreleasepool {
                    // never part of the library (the shared albums below list them)
                    if a.sourceType.contains(.typeCloudShared) { return }
                    let lid = a.localIdentifier
                    let rec = records[lid]
                    var original = names[lid]
                    if !known.contains(lid), original == nil, needsName(a, backedUp: rec != nil) {
                        if budget > 0 {
                            budget -= 1
                            original = originalName(a)
                            b.names[lid] = original
                        } else { b.unread.append(lid) }
                    }
                    if known.contains(lid) || (original.map(StandIn.isMarked) ?? false) {
                        links.copies[lid] = a
                        links.copyNames.append((lid, original ?? ""))
                        return
                    }
                    links.present.insert(lid)
                    let video = a.mediaType == .video
                    // every name it goes by: in Drime, in Photos, and the one it was imported with
                    var stems = Set<String>()
                    for n in [rec?.name, rec == nil ? a.value(forKey: "filename") as? String : nil, original] {
                        guard let n, !n.isEmpty, stems.insert(CatalogRules.stem(n)).inserted else { continue }
                        links.originals.append(.init(ref: .local(lid), name: n, video: video, date: a.creationDate,
                                                     ratio: ratio(a.pixelWidth, a.pixelHeight), length: a.duration))
                    }
                    if rec == nil, a.burstIdentifier != nil { bursts.append(a) } else { rows.append(row(a)) }
                }
            }
            // the photo of a burst keeps its place in the app, also hidden, whichever frame Photos shows for it
            if !bursts.isEmpty, full {
                moved = movedBursts(records, present: links.present)
                for r in moved.values { links.present.insert(r.localID) }   // it is on the iPhone
            }
            for a in bursts {
                rows.append(row(a))
                if let b = a.burstIdentifier { moved[b] = nil }   // of several frames picked by hand, one
            }
        }

        // 2. Copies and originals: one item each
        links.resolve(cloud: cloud, full: full)
        for lid in links.alone { if let a = links.copies[lid] { rows.append(row(a)) } }
        b.folded = links.folded

        // Motion of Live Photos and second copies of photos already shown are not items of their own either
        var shown = CatalogRules.Moments(links.originals)
        for it in rows {
            if case .local(let lid) = it.source { b.byLocal[lid] = it.asset.id; add(it, .local(lid)) }
        }

        // 3. Freed: no longer on the iPhone, shown from the snapshot taken before removal.
        for r in links.records.values where r.freed && !links.present.contains(r.localID) {
            guard let s = r.snapshot else { continue }
            shown.add(.init(ref: .record(r.localID), name: s.filename, video: s.isVideo, date: s.date))
            if links.hiddenRecords.contains(r.localID) { continue }
            let flags = links.flags[r.localID], place = PlaceNames.shared?.place(s.latitude, s.longitude)
            let asset = Asset(id: r.assetID, isImage: !s.isVideo, isFavorite: flags?.favorite ?? favorites[r.assetID] ?? s.favorite,
                              date: s.date.addingTimeInterval(TimeInterval(s.offset)), ratio: ratio(s.width, s.height) ?? 1,
                              durationMs: s.durationMs, livePhotoVideoId: s.live && r.liveEntryHash != nil ? "live-\(r.assetID)" : nil,
                              city: place?.city, country: place?.country, isHidden: (flags?.hidden ?? false) || hidden.contains(r.assetID))
            var t: [String] = s.screenshot ? [tagPrefix + "Bildschirmfotos"] : []
            if s.isVideo, s.screenRecording == true || CatalogRules.isScreenRecording(s.filename) { t.append(tagPrefix + "Bildschirmaufnahmen") }
            if s.live && r.liveEntryHash != nil { t.append(tagPrefix + "Live Photos") }
            add(CatalogItem(asset: asset, source: .freed(r.localID), token: token(modified: r.modified), taken: s.date,
                            offset: s.offset, width: s.width, height: s.height, latitude: s.latitude, longitude: s.longitude,
                            filename: s.filename, size: r.size, mime: nil, entryID: r.entryID, entryHash: r.editedEntryHash ?? r.entryHash,
                            liveHash: r.liveEntryHash, tags: t, standIn: flags != nil ? r.standIn : nil), .record(r.localID))
        }

        // 4. Drime-only files. Left out: the same bytes as a backed-up item or another Drime file, and the same name and
        // capture moment as an item whose backup has not linked them yet.
        var seenHashes = Set(records.values.compactMap(\.sha256))
        for c in cloud.values where links.owner[c.entryID] != nil { if let h = c.fileHash { seenHashes.insert(h) } }
        var loose = cloud.values.filter { links.owner[$0.entryID] == nil && !links.hiddenEntries.contains($0.entryID) }
            .sorted { $0.entryID < $1.entryID }.filter { c in
                if let h = c.fileHash, !seenHashes.insert(h).inserted { return false }
                if let taken = c.captured, !shown.at(taken, CatalogRules.stem(c.name), video: c.isVideo).isEmpty { return false }
                return true
            }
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
        if ProcessInfo.processInfo.environment["HR_ALBUM_SHARE"] == "clips" {
            loose.append(CloudItem(entryID: -2, hash: "hr-clip", name: "IMG_0001.mov", size: 2_000_000, folder: "", mime: "video/quicktime"))
        }
        #endif
        // Live Photos: the motion belongs to its still – one in Drime only, or one that is on the iPhone or freed
        func file(_ c: CloudItem) -> CatalogRules.CloudFile {
            .init(id: c.entryID, folder: c.folder, name: c.name, size: c.size, date: c.captured, dated: c.hasCaptureTime)
        }
        let claimedStills = cloud.values.filter { !$0.isVideo && links.owner[$0.entryID] != nil }
        let motions = CatalogRules.pairMotions(videos: loose.filter(\.isVideo).map(file),
                                               stills: (loose.filter { !$0.isVideo } + claimedStills).map(file))
        for c in loose {
            if c.isVideo {
                if motions.stillOf[c.entryID] != nil { continue }
                if c.size <= CatalogRules.motionLimit, let taken = c.captured,
                   !shown.at(taken, CatalogRules.stem(c.name), video: false, slack: CatalogRules.motionSlack).isEmpty { continue }
            }
            let id = cloudID(c.entryID)
            let taken = c.captured ?? c.modified ?? Date(timeIntervalSince1970: 0)
            let offset = TimeZone.current.secondsFromGMT(for: taken)
            let liveVideo = motions.motionOf[c.entryID].flatMap { cloud[$0] }
            let asset = Asset(id: id, isImage: !c.isVideo, isFavorite: favorites[id] ?? false,
                              date: taken.addingTimeInterval(TimeInterval(offset)), ratio: ratios[id] ?? 1,
                              durationMs: nil, livePhotoVideoId: liveVideo.map { _ in "live-\(id)" }, city: nil, country: nil)
            var t: [String] = []
            if liveVideo != nil { t.append(tagPrefix + "Live Photos") }
            if c.name.lowercased().hasPrefix("screenshot") || c.name.hasPrefix("Bildschirmfoto") { t.append(tagPrefix + "Bildschirmfotos") }
            if c.isVideo, CatalogRules.isScreenRecording(c.name) { t.append(tagPrefix + "Bildschirmaufnahmen") }
            let item = CatalogItem(asset: asset, source: .cloud(c.entryID), token: "~c\(c.entryID)", taken: taken, offset: offset,
                            width: 0, height: 0, latitude: nil, longitude: nil, filename: c.name, size: c.size, mime: c.mime,
                            entryID: c.entryID, entryHash: c.hash, liveHash: liveVideo?.hash, tags: t)
            // a clip without its photo; one that was hidden stays hidden, a favourite stays in the library
            if c.isVideo, !hidden.contains(id), favorites[id] != true {
                if motion[id] == true { b.clips[id] = item; continue }
                if motion[id] == nil, c.ext == "mov", c.size > 0, c.size <= CatalogRules.motionLimit { b.unsureClips.append(item) }
            }
            add(item, .cloud(c.entryID))
        }
        b.repairs = links.repairs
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
                h.combine(it.asset.livePhotoVideoId); h.combine(it.latitude); h.combine(it.longitude); h.combine(it.asset.city)
            }
            b.signatures[k] = h.finalize()
        }
        b.leftOut = leftOut(excluded, items: b.items, byLocal: b.byLocal, records: links.records, full: canRead && full)
        b.counts = CatalogRules.count(b.months.values.flatMap { $0 }.map { (id: $0, video: b.items[$0]!.asset.isVideo) },
                                      files: cloud.mapValues(\.size))
        return b
    }
}
