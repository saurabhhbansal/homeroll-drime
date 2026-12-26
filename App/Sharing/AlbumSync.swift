import Foundation
import Photos
import UIKit
import UniformTypeIdentifiers
import UserNotifications

/// "Sync to Drime" for iCloud Shared Albums: a second home for photos other people shared, in case they delete the album.
///
/// - Apple gives apps no address of a shared photo and Drime takes no address to fetch from, so each file passes through
///   the iPhone: a temporary file, removed right after its upload. Nothing is added to the library or kept as a preview.
/// - The copies live in "Synced Albums/<album>" in the app's folder in Drime. That is outside "Camera uploads", so they
///   are not in the library either, and never count as the backup of an own photo (`holds`).
/// - What the owner chose is kept on this iPhone (`album-sync.json`) and as a note in the album's folder, so a reinstall
///   finds it again.
/// - Nothing is ever removed because something is missing in iCloud: only a choice in the review or Unsync does that.
/// - A folder deleted in Drime (or by Unsync on another device) ends the sync of its album.
@MainActor @Observable
final class AlbumSync {
    static let shared = AlbumSync()
    nonisolated static let folderName = "Synced Albums"
    nonisolated static func itemID(_ entry: Int64) -> String { "syncedfile-\(entry)" }
    private typealias Rules = AlbumSyncRules

    struct Progress: Equatable { var album: String; var done = 0; var total = 0 }
    struct Review: Identifiable { let id: String }
    /// A folder on its way to Drime's trash
    private struct Leaving: Codable { var id: Int64; var hash: String }

    private var albums: [SyncedAlbum] = []
    private(set) var progress: Progress?
    /// Why an album's last run ended early
    private var problems: [String: String] = [:]
    /// The review a notification asked for
    var reviewing: Review?

    /// Belongs to one Drime account (own file; new fields must be Optional)
    private struct Saved: Codable {
        var account: Int64?
        var albums: [SyncedAlbum]
        var leaving: [Leaving]?
        /// Every folder ever seen here: files in there are never taken for a backup
        var folders: [Int64]?
        var listedAt: Date?
    }
    @ObservationIgnored private var account: Int64?
    @ObservationIgnored private var leaving: [Leaving] = []
    @ObservationIgnored private var folders = Set<Int64>()
    @ObservationIgnored private var listedAt: Date?
    /// Drime was asked for the folders since the app was started
    @ObservationIgnored private var listed = false
    @ObservationIgnored private var made = Set<Int64>()
    /// Folders that hold no synced copies
    @ObservationIgnored private var others = Set<Int64>()
    @ObservationIgnored private var compared: [String: Date] = [:]
    @ObservationIgnored private var failed: [String: Date] = [:]
    @ObservationIgnored private var restUntil = Date.distantPast
    @ObservationIgnored private var savedAt = Date.distantPast
    @ObservationIgnored private var names: [String: String] = [:]
    /// Albums of the same title that turned out to be others
    @ObservationIgnored private var strangers = Set<String>()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var rerun = false
    private var api: DrimeAPI { DrimeAPI.shared }

    private static var store: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("album-sync.json")
    }

    private init() {
        guard let d = try? Data(contentsOf: Self.store), let s = try? JSONDecoder().decode(Saved.self, from: d) else { return }
        account = s.account; albums = s.albums; leaving = s.leaving ?? []; folders = Set(s.folders ?? []); listedAt = s.listedAt
    }

    private func save() {
        savedAt = Date()
        let s = Saved(account: account, albums: albums, leaving: leaving, folders: folders.sorted(), listedAt: listedAt)
        guard let d = try? JSONEncoder().encode(s) else { return }
        try? FileManager.default.createDirectory(at: Self.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// Disconnect: nothing of the account stays on the iPhone. What is in Drime stays there.
    func forget() {
        stop()
        for i in albums.flatMap(\.items) { if let e = i.entry { OfflineStore.shared.remove(Self.itemID(e)) } }
        clear()
        try? FileManager.default.removeItem(at: Self.store)
    }
    private func clear() {
        account = nil; albums = []; leaving = []; folders = []; listedAt = nil; listed = false
        made = []; others = []; compared = [:]; failed = [:]; problems = [:]; strangers = []; restUntil = .distantPast
    }

    /// The connected account; what belongs to another one is forgotten.
    private func user() async throws {
        guard api.isConnected else { throw SharingError.notConnected }
        let id: Int64
        if let a = DrimeAccountStore.account, a.id > 0 { id = a.id } else { id = try await api.me().id }
        if let account, account != id { clear() }
        account = id
    }

    #if DEBUG && targetEnvironment(simulator)
    private(set) var isSample = false
    nonisolated static let sampleID = "album-sample"
    /// An album made up of library photos, for the simulator test. `fresh`: nothing was chosen before.
    func sample(fresh: Bool) {
        isSample = true
        if fresh { albums = []; save() }
        reviewing = Review(id: Self.sampleID)
    }
    #else
    let isSample = false
    #endif

    // MARK: What the screens ask

    private var visible: [SyncedAlbum] {
        if isSample { return albums }
        guard api.isConnected || api.needsReconnect else { return [] }
        if let account, let now = DrimeAccountStore.account, now.id != account { return [] }
        return albums
    }
    func album(_ id: String) -> SyncedAlbum? { visible.first { $0.id == id } }

    /// The album as iCloud has it now; nil when it is gone (or can't be seen).
    func icloud(_ id: String) -> SharedAlbum? {
        PhotoIndex.shared.sharedAlbum(id).flatMap { Self.isICloud($0) ? $0 : nil }
    }
    private static func isICloud(_ a: SharedAlbum) -> Bool { a.id.hasPrefix("album-") && !a.localID.isEmpty }

    /// The menu of this album has "Sync to Drime" or "Unsync"
    func offers(_ id: String) -> Bool { album(id) != nil || ((api.isConnected || isSample) && icloud(id) != nil) }
    /// Every photo is in Drime
    func complete(_ id: String) -> Bool {
        album(id).map { Rules.complete($0, present: lids(id)) } ?? false
    }
    private func lids(_ id: String) -> [String] {
        let index = PhotoIndex.shared
        return icloud(id)?.members.compactMap { index.sharedItems[$0]?.localID } ?? []
    }

    /// What holds the sync back at the moment, by the same rules as the backup
    private var waitsFor: String? {
        if RestoreOriginals.shared.running { return String(localized: "Waiting for the restore") }
        let b = BackupEngine.shared
        if b.paused { return String(localized: "Backup Paused") }
        guard b.blocked else { return nil }
        if b.waitingForPower { return String(localized: "Waiting for the charger") }
        return Connectivity.shared.serverOffline ? String(localized: "No network connection") : String(localized: "Waiting for Wi-Fi")
    }

    /// One line under the album's name; nil for an album that is not synced.
    func status(_ id: String) -> String? {
        guard let a = album(id) else { return nil }
        if let p = progress, p.album == id, p.total > 0 { return String(localized: "Syncing \(min(p.done + 1, p.total)) of \(p.total)") }
        let here = lids(id)
        if here.isEmpty { return String(localized: "Kept in Drime") }
        if Rules.complete(a, present: here) { return String(localized: "Synced to Drime") }
        if !a.waiting.isEmpty { return waitsFor ?? problems[id] ?? String(localized: "\(a.waiting.count) waiting to sync") }
        return String(localized: "\(a.kept.count) in Drime")
    }

    /// One photo in the review
    struct Row: Identifiable {
        /// localIdentifier in Photos
        let id: String
        let asset: Asset
        /// Not in the iCloud album any more: the copy in Drime is all there is
        let onlyInDrime: Bool
        /// Came after the last review
        let new: Bool
    }
    func rows(_ id: String) -> [Row] {
        let index = PhotoIndex.shared, a = album(id), known = Set(a?.items.map(\.lid) ?? [])
        var out: [(taken: Date, row: Row)] = []
        for m in icloud(id)?.members ?? [] {
            guard let i = index.sharedItems[m], let lid = i.localID else { continue }
            out.append((i.taken, Row(id: lid, asset: i.asset, onlyInDrime: false, new: a.map { !$0.everything && !known.contains(lid) } ?? false)))
        }
        let here = Set(out.map(\.row.id))
        for x in a?.kept ?? [] where !here.contains(x.lid) {
            if let i = Self.catalogItem(x) { out.append((i.taken, Row(id: x.lid, asset: i.asset, onlyInDrime: true, new: false))) }
        }
        return out.sorted { ($0.taken, $0.row.id) < ($1.taken, $1.row.id) }.map(\.row)
    }
    /// What is selected when the review opens: everything the first time, later what was chosen.
    func selected(_ id: String, _ rows: [Row]) -> Set<String> {
        guard let a = album(id) else { return Set(rows.map(\.id)) }
        let left = Set(a.items.filter { !$0.chosen }.map(\.lid)), known = Set(a.items.map(\.lid))
        return Set(rows.map(\.id).filter { known.contains($0) ? !left.contains($0) : a.everything })
    }

    /// Albums that iCloud has no more, with photos in Drime (`RestoreOriginals`)
    var gone: [SyncedAlbum] {
        guard PhotoIndex.shared.ready, !isSample else { return [] }
        return visible.filter { icloud($0.id) == nil && !$0.kept.isEmpty }
    }

    // MARK: What the owner decides

    /// The review was confirmed.
    func confirm(_ id: String, title: String, selected: Set<String>) {
        guard !selected.isEmpty else { return unsync(id) }
        if let account, let now = DrimeAccountStore.account, now.id != account { clear() }
        account = DrimeAccountStore.account?.id ?? account
        let c = icloud(id)
        let before = albums.first { $0.id == id } ?? SyncedAlbum(version: SyncedAlbum.currentVersion, id: id, localID: c?.localID ?? "", title: title, everything: false)
        let next = Rules.choose(before, present: c.map(photos) ?? [], selected: selected)
        for x in next.leaving { if let e = x.entry { OfflineStore.shared.remove(Self.itemID(e)) } }
        replace(id, next)
        save()
        Self.withdraw(id)
        // (only somebody who left photos out is told about new ones)
        if !next.everything { Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) } }
        if !next.leaving.isEmpty { publish() }
        kick(asked: true)
    }

    /// Ends the sync; the copies go to Drime's trash.
    func unsync(_ id: String) {
        guard let a = albums.first(where: { $0.id == id }) else { return }
        for x in a.items { if let e = x.entry { OfflineStore.shared.remove(Self.itemID(e)) } }
        if let f = a.folder { leaving.append(Leaving(id: f, hash: a.folderHash ?? "")) }
        albums.removeAll { $0.id == id }
        problems[id] = nil; compared[id] = nil
        save()
        Self.withdraw(id)
        publish()
        kick(asked: true)
    }

    private func replace(_ id: String, _ a: SyncedAlbum) {
        if let i = albums.firstIndex(where: { $0.id == id }) { albums[i] = a } else { albums.append(a) }
    }
    private func change(_ id: String, _ f: (inout SyncedAlbum) -> Void) {
        if let i = albums.firstIndex(where: { $0.id == id }) { f(&albums[i]) }
    }
    private func publish() {
        PhotoIndex.shared.rebuild()
        Task { await PhotoIndex.shared.settled(); AlbumActions.changed() }
    }

    // MARK: For the catalog

    /// Photos that are gone from iCloud show from their copy in Drime, in their album or, if that is gone too, in one of
    /// its name. `items`, `albums`: what iCloud has.
    func catalog(items: [String: CatalogItem], albums icloud: [SharedAlbum]) -> (items: [String: CatalogItem], albums: [SharedAlbum], thumbs: [Int64: String]) {
        var added: [String: CatalogItem] = [:], list = icloud, thumbs: [Int64: String] = [:]
        for a in visible {
            var gone: [String] = []
            for x in a.kept where items[PhotoIndex.assetID(forLocal: x.lid)] == nil {
                guard let i = Self.catalogItem(x), let e = x.entry else { continue }
                added[i.asset.id] = i
                gone.append(i.asset.id)
                if let t = x.thumbnail { thumbs[e] = t }
            }
            guard !gone.isEmpty else { continue }
            func taken(_ id: String) -> Date { (items[id] ?? added[id])?.taken ?? .distantPast }
            let at = list.firstIndex { $0.id == a.id }, old = at.map { list[$0] }
            let members = ((old?.members ?? []) + gone).sorted { (taken($0), $0) < (taken($1), $1) }
            let whole = SharedAlbum(id: a.id, localID: old?.localID ?? "", title: old?.title ?? a.title, members: members,
                                    start: old?.start ?? members.first.map(taken), end: old?.end ?? members.last.map(taken))
            if let at { list[at] = whole } else { list.append(whole) }
        }
        return (added, list, thumbs)
    }

    private static func catalogItem(_ x: SyncedItem) -> CatalogItem? {
        guard let e = x.entry, let hash = x.hash else { return nil }
        let id = itemID(e), taken = Date(timeIntervalSince1970: x.taken)
        let offset = x.offset ?? TimeZone.current.secondsFromGMT(for: taken)
        let asset = Asset(id: id, isImage: !x.video, isFavorite: false, date: taken.addingTimeInterval(TimeInterval(offset)),
                          ratio: x.ratio ?? 1, durationMs: x.durationMs, livePhotoVideoId: x.liveHash.map { _ in "live-\(id)" }, city: nil, country: nil)
        return CatalogItem(asset: asset, source: .cloud(e), token: "~y\(e)", taken: taken, offset: offset, width: 0, height: 0,
                           latitude: nil, longitude: nil, filename: x.file ?? x.name, size: x.size, mime: x.mime, entryID: e, entryHash: hash,
                           liveHash: x.liveHash, tags: [])
    }

    /// Does this folder hold synced copies? They have the same content as a photo saved to the library, but go away with
    /// Unsync: never a backup (asked by `SharedAlbums.install`).
    func holds(_ folder: Int64) async throws -> Bool {
        try await user()
        try await list()   // after a reinstall nothing is known yet
        if folders.contains(folder) { return true }
        // a folder never seen here can be one another device made since: Drime is asked once for each
        guard !others.contains(folder) else { return false }
        listed = false
        try await list()
        if !folders.contains(folder) { others.insert(folder) }
        return folders.contains(folder)
    }

    // MARK: Running

    var running: Bool { task != nil }
    func stop() { task?.cancel() }

    /// Looks for new photos in the synced albums and does what is due. `asked`: the owner did something just now.
    func kick(asked: Bool = false) {
        if asked { failed = [:]; problems = [:]; restUntil = .distantPast }
        guard api.isConnected, !RestoreOriginals.shared.running else { return }
        // nobody uses it: Drime is asked once a day at most
        if albums.isEmpty, leaving.isEmpty, let l = listedAt, Date().timeIntervalSince(l) < 24 * 3600 { return }
        if task != nil { rerun = true; return }
        task = Task {
            let awake = BackgroundTime.begin("album sync") {
                guard !LongWork.shared.granted, !LongWork.night else { return }   // iOS gave it more than these seconds
                LongWork.shared.outOfTime()
                AlbumSync.shared.stop()
            }
            repeat { rerun = false; await pass() } while rerun && !Task.isCancelled
            progress = nil
            task = nil
            save()
            awake.end()
            WorkStatus.publish()
            // asked for while a stopped run was ending
            if rerun, UIApplication.shared.applicationState == .active { rerun = false; kick() }
        }
    }

    /// iOS woke the app up: at most `seconds`.
    func wake(seconds: TimeInterval) async {
        guard api.isConnected, !(albums.isEmpty && leaving.isEmpty) else { return }
        let end = Date().addingTimeInterval(seconds)
        PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        kick()
        while task != nil, Date() < end { try? await Task.sleep(for: .milliseconds(500)) }
        if task != nil, !LongWork.inFrontOrGranted { stop() }
    }
    var active: Bool { !albums.isEmpty || !leaving.isEmpty }

    private func pass() async {
        await check()
        guard Date() >= restUntil, waitsFor == nil, !Task.isCancelled else { return }
        do {
            try await user()
            if listedAt == nil || Date().timeIntervalSince(listedAt!) > 24 * 3600 { listed = false }
            if try await list() { await PhotoIndex.shared.settled(); await check() }
            try await clearLeaving()
        } catch {
            if !Task.isCancelled { rest(error, nil) }
            return
        }
        for id in albums.map(\.id) {
            guard !Task.isCancelled, waitsFor == nil else { return }
            do { try await sync(id) } catch {
                if Task.isCancelled { return }
                rest(error, id)
                return
            }
        }
    }

    private func rest(_ e: Error, _ id: String?) {
        Log.note("album sync: stopped (\((e as NSError).code))")
        restUntil = Date().addingTimeInterval(300)
        if let id { problems[id] = Self.short(e) }
    }
    /// It has to fit under the album's name.
    private static func short(_ e: Error) -> String {
        if e as? DrimeError == .storageFull { return String(localized: "Drime is full") }
        if e is URLError { return String(localized: "No connection to Drime") }
        return String(localized: "Sync stopped, trying again later")
    }

    // MARK: New photos

    private func photos(_ a: SharedAlbum) -> [Rules.Photo] {
        let index = PhotoIndex.shared
        return a.members.compactMap { m in
            guard let i = index.sharedItems[m], let lid = i.localID else { return nil }
            return Rules.Photo(lid: lid, taken: i.taken.timeIntervalSince1970, video: i.asset.isVideo, name: names[lid], offset: i.offset,
                               ratio: i.asset.ratio, durationMs: i.asset.durationMs)
        }
    }

    /// The names of these photos; reading one takes a millisecond, so only where they are needed and not on the main thread.
    private func readNames(_ lids: [String]) async {
        let missing = lids.filter { names[$0] == nil }
        guard !missing.isEmpty else { return }
        let assets = missing.compactMap { MediaSource.shared.phAsset(PhotoIndex.assetID(forLocal: $0)) }
        let read = await Task.detached(priority: .utility) { () -> [String: String] in
            var out: [String: String] = [:]
            for a in assets { autoreleasepool { out[a.localIdentifier] = PhotoIndex.originalName(a) } }
            return out
        }.value
        names.merge(read) { _, new in new }
    }

    private func check() async {
        guard PhotoIndex.shared.ready, !visible.isEmpty else { return }
        var shows = false
        for old in albums.map(\.id) {
            var id = old
            if icloud(id) == nil, let a = album(id) {
                // gone, or the same album under a new identifier
                for c in PhotoIndex.shared.sharedAlbums where Self.isICloud(c) && c.title == a.title && album(c.id) == nil && !strangers.contains(a.id + c.id) {
                    await readNames(photos(c).map(\.lid))
                    guard let now = album(id) else { break }
                    if let x = Rules.relinked(now, to: c.id, localID: c.localID, title: c.title, present: photos(c)) {
                        replace(id, x); id = c.id; shows = true
                        break
                    }
                    strangers.insert(a.id + c.id)
                }
            }
            guard let c = icloud(id), let a = album(id) else { continue }
            let here = Set(photos(c).map(\.lid)), lost = a.items.contains { !here.contains($0.lid) }
            await readNames(a.items.filter { $0.name == nil && here.contains($0.lid) }.map(\.lid) + (lost ? Rules.unknown(a, present: photos(c)).map(\.lid) : []))
            guard var x = album(id) else { continue }
            let before = x
            if x.title != c.title { x.title = c.title; x.changed = true }
            for i in x.items.indices where x.items[i].name == nil { if let n = names[x.items[i].lid] { x.items[i].name = n; x.changed = true } }
            let linked = Rules.relinked(x, present: photos(c))
            if linked.items.map(\.lid) != x.items.map(\.lid) { shows = true }
            let (next, tell) = Rules.arrived(linked, present: photos(c))
            guard next != before else { continue }
            replace(id, next)
            save()
            if tell > 0 { Self.tell(id, title: next.title, count: next.told?.count ?? tell) }
        }
        if shows { publish() }
    }

    private static func noticeID(_ album: String) -> String { "album-sync-\(album)" }
    /// "3 new photos …": iOS shows it only if the owner allowed notifications.
    private static func tell(_ id: String, title: String, count: Int) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = count == 1 ? String(localized: "1 new photo was added. Choose if it should be synced to Drime.")
            : String(localized: "\(count) new photos were added. Choose which ones should be synced to Drime.")
        c.userInfo = ["albumSync": id]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: noticeID(id), content: c, trigger: nil))
    }
    private static func withdraw(_ id: String) { UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [noticeID(id)]) }

    // MARK: Drime

    /// "Synced Albums" in the app's folder; nil if there is none and it is not to be made.
    private func root(create: Bool) async throws -> DrimeEntry? {
        if create { return try await api.folder(named: Self.folderName, in: try await api.ownAppFolder()) }
        guard let home = try await api.appFolder(create: false) else { return nil }
        return try await api.children(of: home, type: "folder").first { $0.isFolder && $0.name == Self.folderName }
    }

    private static func isNotes(_ e: DrimeEntry) -> Bool {
        let n = e.name.lowercased(), stem = (SyncedAlbum.notes as NSString).deletingPathExtension
        return !e.isFolder && n.hasPrefix(stem) && n.hasSuffix(".json")
    }

    /// Once since the app was started: all folders, and the albums this iPhone does not know (after a reinstall, or synced
    /// by another device). true: there are new ones.
    @discardableResult private func list() async throws -> Bool {
        guard !listed else { return false }
        var found = false
        if let r = try await root(create: false) {
            let there = try await api.children(of: r, type: "folder").filter(\.isFolder)
            folders.formUnion(there.map(\.id))
            for f in there {
                func known() -> Bool { albums.contains { $0.folder == f.id } || leaving.contains { $0.id == f.id } }
                guard !known() else { continue }
                let files = try await api.children(of: f)
                guard let note = files.filter({ Self.isNotes($0) && ($0.fileSize ?? .max) <= SyncedAlbum.maxBytes }).max(by: { $0.id < $1.id }),
                      let a = Rules.read(try await api.data(note.hash)) else { continue }
                let x = Rules.restored(a, folder: f.id, hash: f.hash, holds: Set(files.map(\.id)))
                guard !known(), !x.kept.isEmpty, !albums.contains(where: { $0.id == x.id }) else { continue }
                albums.append(x)
                found = true
            }
        }
        listed = true; listedAt = Date()
        save()
        if found { publish() }
        return found
    }

    private func clearLeaving() async throws {
        guard !leaving.isEmpty else { return }
        let top = try await root(create: false)
        let now = top == nil ? [] : try await api.children(of: top, type: "folder")
        for l in leaving {
            if let f = now.first(where: { $0.id == l.id }) {
                let inside = Set(try await api.children(of: f).map(\.id)), backup = SharedAlbums.backupEntries
                // (the backup never relies on a file in here; if it ever did, that file stays)
                try await api.trash(inside.isDisjoint(with: backup) ? [f.id] : SharedSafety.removable(inside, inFolder: inside, backup: backup))
            }
            leaving.removeAll { $0.id == l.id }
            save()
        }
    }

    /// What one run knows about an album's folder
    @MainActor private final class Folder {
        let entry: DrimeEntry
        var files: [DrimeEntry]
        private var names: Set<String>
        private var free: [String: [DrimeEntry]] = [:]
        init(_ e: DrimeEntry, _ files: [DrimeEntry], used: Set<Int64>) {
            entry = e; self.files = files; names = Set(files.map { $0.name.lowercased() })
            for f in files where !used.contains(f.id) { if let s = f.fileHash { free[s, default: []].append(f) } }
        }
        /// A file that is there already and belongs to no photo yet (the app ended before it noted it, or another device sent it)
        func adopt(_ sha: String) -> DrimeEntry? { free[sha]?.isEmpty == false ? free[sha]!.removeFirst() : nil }
        func name(_ wanted: String) -> String {
            let n = AlbumSyncRules.available(wanted, taken: names)
            names.insert(n.lowercased())
            return n
        }
    }

    private func due(_ a: SyncedAlbum) -> [(item: SyncedItem, asset: PHAsset)] {
        a.waiting.compactMap { x in
            if let f = failed[x.lid], Date().timeIntervalSince(f) < 900 { return nil }
            let id = PhotoIndex.assetID(forLocal: x.lid)
            guard MediaSource.shared.isShared(id), let p = MediaSource.shared.phAsset(id) else { return nil }
            return (x, p)
        }
    }

    private func sync(_ id: String) async throws {
        guard let a = album(id) else { return }
        let look = a.folder != nil && Date().timeIntervalSince(compared[id] ?? .distantPast) > 24 * 3600
        guard look || !due(a).isEmpty || !a.leaving.isEmpty || (a.changed == true && a.folder != nil) else { return }

        let top = try await root(create: a.folder == nil)
        let there = top == nil ? [] : try await api.children(of: top, type: "folder")
        let entry: DrimeEntry
        if let f = a.folder {
            if let e = there.first(where: { $0.id == f }) { entry = e }
            else if made.contains(f), let h = a.folderHash {
                entry = DrimeEntry(id: f, name: a.title, type: "folder", hash: h, parentId: top?.id, fileSize: nil, fileHash: nil, mime: nil,
                                   capturedAt: nil, clientLastModified: nil, createdAt: nil, thumbnailURL: nil)
            } else {
                // deleted in Drime, or no longer synced on another device
                Log.note("album sync: a folder is gone from Drime")
                albums.removeAll { $0.id == id }
                save(); publish()
                return
            }
        } else {
            guard let top else { throw DrimeError.invalidResponse }
            let name = AlbumSyncRules.available(SharedText.folderName(a.title, fallback: String(localized: "Shared Album")),
                                                taken: Set(there.map { $0.name.lowercased() }))
            let f = try await api.createFolder(name, in: top)
            guard f.isFolder, !f.hash.isEmpty else { throw DrimeError.invalidResponse }
            folders.insert(f.id); made.insert(f.id)
            // unsynced again while the folder was made
            guard album(id) != nil else { leaving.append(Leaving(id: f.id, hash: f.hash)); save(); rerun = true; return }
            change(id) { $0.folder = f.id; $0.folderHash = f.hash; $0.changed = true }
            save()
            entry = f
        }

        let files = try await api.children(of: entry), byID = Dictionary(files.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        change(id) { a in
            for i in a.items.indices {
                guard let e = a.items[i].entry else { continue }
                if let f = byID[e] { if let t = f.thumbnailURL { a.items[i].thumbnail = t } }
                // deleted in Drime: sent again as long as iCloud has it. A photo that is only there is not given up.
                else if MediaSource.shared.isShared(PhotoIndex.assetID(forLocal: a.items[i].lid)) { a.items[i].forgetCopy(); a.changed = true }
            }
        }
        compared[id] = Date()
        guard let now = album(id) else { return }
        let folder = Folder(entry, files, used: Set(now.items.flatMap(\.entries)))

        try await remove(id, folder)
        try await send(id, folder)
        try await writeNotes(id, folder)
        save()
    }

    /// Copies the owner took back
    private func remove(_ id: String, _ folder: Folder) async throws {
        guard let out = album(id)?.leaving, !out.isEmpty else { return }
        let gone = Set(out.flatMap(\.entries))
        try await api.trash(SharedSafety.removable(gone, inFolder: Set(folder.files.map(\.id)), backup: SharedAlbums.backupEntries))
        change(id) { a in
            for i in a.items.indices where a.items[i].entry.map(gone.contains) == true { a.items[i].forgetCopy() }
            a.changed = true
        }
        save()
    }

    private func send(_ id: String, _ folder: Folder) async throws {
        guard let a = album(id) else { return }
        let list = due(a)
        guard !list.isEmpty else { return }
        problems[id] = nil
        progress = Progress(album: id, total: list.count)
        defer { progress = nil }
        if list.count >= 4 { LongWork.shared.begin(max(LongWork.enough, list.count)) }
        let trouble = Trouble()
        await withTaskGroup(of: Void.self) { g in
            var next = 0, active = 0
            while true {
                while active < 3, next < list.count, trouble.error == nil, !Task.isCancelled, waitsFor == nil {
                    let x = list[next]; next += 1; active += 1
                    g.addTask { await AlbumSync.shared.one(x.item.lid, x.asset, id, folder, trouble) }
                }
                guard await g.next() != nil else { break }
                active -= 1
            }
        }
        if let e = trouble.error { throw e }
        try Task.checkCancellation()
    }
    @MainActor private final class Trouble { var error: Error?; var inARow = 0 }

    private func one(_ lid: String, _ asset: PHAsset, _ id: String, _ folder: Folder, _ trouble: Trouble) async {
        // taken back, or unsynced, meanwhile
        guard let x = album(id)?.item(lid), x.chosen, x.entry == nil else { return }
        do {
            let res = PHAssetResource.assetResources(for: asset)
            func pick(_ t: [PHAssetResourceType]) -> PHAssetResource? { t.lazy.compactMap { k in res.first { $0.type == k } }.first }
            let video = asset.mediaType == .video
            guard let main = pick(video ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo, .alternatePhoto]) else { throw BackupEngine.BackupError.noOriginal }
            let name = pick(video ? [.video] : [.photo])?.originalFilename ?? main.originalFilename
            let still = try await put(main, asset, name: name, folder)
            var motion: Put?
            if !video, let m = pick([.fullSizePairedVideo, .pairedVideo]) {
                let ext = (m.originalFilename as NSString).pathExtension
                motion = try await put(m, asset, name: (still.entry.name as NSString).deletingPathExtension + "." + (ext.isEmpty ? "MOV" : ext), folder)
            }
            if let motion, let cid = still.contentID {
                for e in [still, motion] { try? await api.setMetadata(e.entry.id, lastModified: nil, exif: ["ContentIdentifier": cid], livePhotoCID: cid) }
            }
            // (unsynced meanwhile: the file goes with its folder)
            change(id) { a in
                guard let i = a.items.firstIndex(where: { $0.lid == lid }) else { return }
                a.items[i].entry = still.entry.id; a.items[i].hash = still.entry.hash; a.items[i].file = still.entry.name
                a.items[i].size = still.size; a.items[i].mime = still.entry.mime; a.items[i].sha = still.sha
                a.items[i].thumbnail = still.entry.thumbnailURL
                a.items[i].liveEntry = motion?.entry.id; a.items[i].liveHash = motion?.entry.hash
                a.changed = true
            }
            trouble.inARow = 0
            // (a file that was not noted is found again by its content)
            if Date().timeIntervalSince(savedAt) > 5 { save() }
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            failed[lid] = Date()
            trouble.inARow += 1
            let kind = BackupEngine.reason(error).kind
            Log.note("album sync: a photo failed – \(kind.rawValue)")
            if BackupEngine.stops(error) || BackupRules.endsRun(kind, inARow: trouble.inARow) { trouble.error = error }
        }
        progress?.done += 1
    }

    private struct Put { let entry: DrimeEntry; let sha: String; let size: Int64; let contentID: String? }

    /// Out of iCloud into a temporary file, to Drime, and gone from the iPhone.
    private func put(_ res: PHAssetResource, _ asset: PHAsset, name: String, _ folder: Folder) async throws -> Put {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        try await BackupEngine.export(res, to: file, network: true)
        let (sha, size, cid) = try await Task.detached(priority: .utility) { () -> (String, Int64, String?) in
            let (h, s) = try BackupEngine.sha256(of: file)
            return (h, s, BackupEngine.contentIdentifier(file))
        }.value
        guard size > 0 else { throw BackupEngine.BackupError.noOriginal }
        if let e = folder.adopt(sha) { return Put(entry: e, sha: sha, size: size, contentID: cid) }
        let type = UTType(res.uniformTypeIdentifier)
        // an edited picture can have another format than the original it is named after
        var wanted = name
        if let ext = type?.preferredFilenameExtension, UTType(filenameExtension: (name as NSString).pathExtension) != type {
            wanted = (name as NSString).deletingPathExtension + "." + ext
        }
        wanted = folder.name(BackupRules.uploadName(wanted, ext: type?.preferredFilenameExtension, fallback: "IMG_\(sha.prefix(8))"))
        let taken = asset.creationDate ?? Date()
        let e = try await SharedAlbums.shared.send(file, name: wanted, mime: type?.preferredMIMEType ?? "application/octet-stream", modified: taken,
                                                   into: folder.entry, known: (sha, size))
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: taken)]
        if let l = asset.location?.coordinate { exif["latitude"] = l.latitude; exif["longitude"] = l.longitude }
        if asset.pixelWidth > 0 { exif["ImageWidth"] = asset.pixelWidth; exif["ImageHeight"] = asset.pixelHeight }
        try? await api.setMetadata(e.id, lastModified: Int64(taken.timeIntervalSince1970 * 1000), exif: exif, livePhotoCID: nil)
        return Put(entry: e, sha: sha, size: size, contentID: cid)
    }

    /// The choices, next to the photos: a reinstall and other devices read them.
    private func writeNotes(_ id: String, _ folder: Folder) async throws {
        guard var a = album(id), a.changed == true else { return }
        let was = a
        a.changed = nil; a.told = nil; a.version = SyncedAlbum.currentVersion
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try JSONEncoder().encode(a).write(to: file, options: .atomic)
        let e = try await SharedAlbums.shared.send(file, name: SyncedAlbum.notes, mime: "application/json", modified: Date(), into: folder.entry)
        change(id) { if $0 == was { $0.changed = nil } }
        let old = folder.files.filter { Self.isNotes($0) && $0.id != e.id }
        if !old.isEmpty { try? await api.eraseReplaced(old, in: folder.entry) }
    }
}
