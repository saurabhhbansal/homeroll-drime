import Foundation
import SQLite3

/// What a backed-up iPhone item looks like, kept so it stays in the library after "Free Up Space" removed it from
/// the iPhone (like iCloud's optimized storage: the grid keeps its preview, the original lives in Drime).
struct ItemSnapshot: Codable, Sendable, Hashable {
    var date: Date               // capture time (absolute)
    var offset: Int              // seconds from GMT at capture, for the wall-clock date
    var isVideo: Bool
    var width: Int
    var height: Int
    var durationMs: Int?
    var favorite: Bool
    var latitude: Double?
    var longitude: Double?
    var filename: String
    var live: Bool
    var screenshot: Bool = false
    /// nil: saved before this was noted; the name tells then (`CatalogRules.isScreenRecording`)
    var screenRecording: Bool? = nil
    var albums: [String] = []
}

/// One iPhone asset and where its files are in Drime.
struct BackupRecord: Codable, Sendable, Hashable {
    var localID: String
    var assetID: String
    /// PHAsset.modificationDate when the files were backed up (a later edit makes a new rendered copy due)
    var modified: Double
    var entryID: Int64
    var entryHash: String
    var sha256: String?
    var size: Int64
    var name: String
    var liveEntryID: Int64?
    var liveEntryHash: String?
    var editedEntryID: Int64?
    var editedEntryHash: String?
    var editedModified: Double?
    /// Drime computed the same SHA-256 from the stored bytes (required before Free Up Space).
    var verified: Bool = false
    /// Removed from the iPhone by Free Up Space; shown from `snapshot` + Drime.
    var freed: Bool = false
    var snapshot: ItemSnapshot?
    /// Other files in Drime that are this photo in another form (edited or converted by Drime's app,
    /// "IMG_E1234", HEIC → JPG): shown as one item, never uploaded again.
    /// Optional on purpose: records saved by earlier versions decode unchanged (new fields must stay optional).
    var alternates: [Int64]? = nil
    /// Drime holds only such another form, not these exact original bytes: kept as backed up (no re-upload),
    /// but Free Up Space never removes it (it could not prove the original).
    var alternateOnly: Bool? = nil
    /// Freed items: localIdentifier of the compressed copy ("large preview") Free Up Space put back into the Photos
    /// library in the original's place – so the item still shows in Apple's Photos and the system photo picker, and
    /// the app needs no second copy of its previews. Never backed up (the original is in Drime).
    var standIn: String? = nil
    /// Bytes of that compressed copy
    var standInSize: Int64? = nil
    /// The files Drime has proven to hold: original, motion and edited version. (`verified` alone, as written by earlier
    /// versions, can mean the original only.)
    var proven: [FileProof]? = nil
    /// Hidden photos: the files the backup leaves out, and the other frames of a burst (`PhotoParts`)
    var files: [PhotoFile]? = nil
    var frames: [PhotoFrame]? = nil
    /// Hidden photos: the file name in Photos (`name` is the one in Drime)
    var nameInPhotos: String? = nil
    /// Bursts that were hidden once: the burst IDs in their files in Drime, first that of the photo itself (`BurstID`)
    var burstIDs: [String]? = nil

    /// SHA-256 of the files as this app read them from Photos when it sent them (or found the same bytes in Drime): they need
    /// not be read again to compare. Not there for photos matched by name and size, nor from earlier versions.
    var sent: [FileProof]? = nil
    /// "Save to Device": when the original was put back (seconds since 1970). Free Up Space offers it again only a while
    /// after that, or after its last edit (`SaveToDevice.rest`).
    var kept: Double? = nil

    private var backedUp: [Int64] { [entryID] + [liveEntryID, editedEntryID].compactMap { $0 } }
    /// Every file in Drime that is this photo
    var entries: [Int64] {
        let main = backedUp + (alternates ?? [])
        return main + Set((files ?? []).map(\.entry)).subtracting(main + [0]).sorted()
    }
    /// Files in Drime that show no photo of their own while they belong to this one (a frame, the RAW …)
    var partEntries: Set<Int64> { Set((files ?? []).map(\.entry)).subtracting(backedUp + [0]) }
    /// The record when Photos shows another frame of the burst in the photo's place.
    func shown(_ n: Int) -> BackupRecord {
        guard n != 0, let list = files, let p = list.first(where: { $0.frame == n && $0.type == PhotoFile.Kind.photo }) else { return self }
        var r = self
        let edit = list.first { $0.frame == n && $0.type == PhotoFile.Kind.editedPhoto }
        r.entryID = p.entry; r.entryHash = p.hash; r.sha256 = p.sha; r.name = p.name
        r.editedEntryID = edit?.entry; r.editedEntryHash = edit?.hash
        r.liveEntryID = nil; r.liveEntryHash = nil
        r.proven = nil; r.verified = false; r.alternateOnly = nil
        r.burstIDs = burstIDs?.last.map { [$0] }
        r.files = list.map { f in var x = f; x.frame = f.frame == n ? 0 : f.frame == 0 ? n : f.frame; return x }
        // the file shown before is one of the other frames now
        r.alternates = Array(Set((alternates ?? []) + backedUp).subtracting(r.backedUp)).sorted()
        return r
    }
    /// Those only Hide uploaded: they go when the photo is shown again or deleted
    var hideEntries: Set<Int64> { Set((files ?? []).filter(\.mine).map(\.entry)).subtracting(backedUp + (alternates ?? []) + [0]) }
}

/// A media file in the Drime library folders (e.g. "Camera uploads"), from the last listing.
struct CloudItem: Codable, Sendable, Hashable {
    var entryID: Int64
    var hash: String
    var name: String
    var size: Int64
    var fileHash: String?
    var parentID: Int64?
    var folder: String          // path below the library root, e.g. "iPhone/2024/06"
    var mime: String?
    var captured: Date?
    var modified: Date?
    var thumbnail: String?
    /// Drime knows the capture time; false: `captured` is only the file's date. nil in listings of earlier versions.
    var dated: Bool? = nil
    /// The workspace in Drime; nil: the personal one
    var workspace: Int64? = nil
    /// `captured` can be trusted as the capture time.
    var hasCaptureTime: Bool { captured != nil && (dated ?? (captured != modified)) }
    var isVideo: Bool { mime?.hasPrefix("video/") == true || ["mov", "mp4", "m4v", "3gp", "avi", "mkv", "webm"].contains(ext) }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var stem: String { (name as NSString).deletingPathExtension }
}

/// Things the app stores per item that Photos has no field for (captions, learned aspect ratio).
struct ItemExtra: Codable, Sendable, Hashable {
    var caption: String?
    var ratio: Double?
    var favorite: Bool?
    var hidden: Bool?   // hidden in this app (`PrivateHide`); set only by `Ledger.setHidden`
    var hiddenAt: Double? = nil   // when that was changed last (seconds since 1970; nil: by an earlier version)
    var metadata: [String: String] = [:]
    /// Drime-only video: it is the clip of a Live Photo, says Apple's marker in the file (`ClipCheck`); nil: not looked at
    var motion: Bool? = nil
    /// The caption Photos had when it was last compared with ours (iOS 27, `PhotosCaptions`)
    var captionInPhotos: String? = nil
}

/// Backup memory on the iPhone (SQLite, excluded from iCloud backup). Everything is loaded into memory at launch
/// and written through, so lookups while scrolling never touch the disk.
@MainActor
final class Ledger {
    static let shared = Ledger()

    private var db: OpaquePointer?
    private(set) var records: [String: BackupRecord] = [:]      // localID → record
    private(set) var byAsset: [String: String] = [:]            // assetID → localID
    private(set) var standIns: [String: String] = [:]           // stand-in localID → record's localID
    private(set) var cloud: [Int64: CloudItem] = [:]
    private(set) var extras: [String: ItemExtra] = [:]
    /// Original file names of Photos items (localID → name) that could be compressed copies: reading them from
    /// Photos is slow, and they never change.
    private(set) var names: [String: String] = [:]
    /// Photos items that are compressed copies by their name, linked to a record or not
    private(set) var markedCopies: Set<String> = []
    /// Changes whenever records or the cloud index change (catalog rebuilds compare it).
    private(set) var revision = 0
    /// Counts what must not be shown any more: something was hidden, deleted or left with its account. A list of the library made
    /// before that is no answer (`PhotoIndex.answersNow`), while one that only lacks something new is.
    private(set) var takenAway = 0
    func tookAway() { takenAway += 1 }

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var d = dir; var v = URLResourceValues(); v.isExcludedFromBackup = true; try? d.setResourceValues(v)
        let path = dir.appendingPathComponent("library.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            db = nil; return
        }
        // Readable after the first unlock: the night backup runs while the iPhone is locked.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        exec("""
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS backup (local_id TEXT PRIMARY KEY, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS cloud (entry_id INTEGER PRIMARY KEY, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS extra (asset_id TEXT PRIMARY KEY, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS name (local_id TEXT PRIMARY KEY, value BLOB NOT NULL);
            """)
        let dec = JSONDecoder()
        for (k, v) in rows("SELECT local_id, value FROM backup") {
            if let r = try? dec.decode(BackupRecord.self, from: v) {
                records[k] = r; byAsset[r.assetID] = k
                if let s = r.standIn { standIns[s] = k }
            }
        }
        for (_, v) in rows("SELECT entry_id, value FROM cloud") {
            if let c = try? dec.decode(CloudItem.self, from: v) { cloud[c.entryID] = c }
        }
        for (k, v) in rows("SELECT asset_id, value FROM extra") {
            if let e = try? dec.decode(ItemExtra.self, from: v) { extras[k] = e }
        }
        for (k, v) in rows("SELECT local_id, value FROM name") {
            guard let n = String(data: v, encoding: .utf8) else { continue }
            names[k] = n
            if StandIn.isMarked(n) { markedCopies.insert(k) }
        }
    }

    // MARK: Backup records

    func record(local id: String) -> BackupRecord? { records[id] }
    func record(asset id: String) -> BackupRecord? { byAsset[id].flatMap { records[$0] } }

    /// The compressed copy of a freed item, not an item of its own (also when no record is linked to it)
    func isStandIn(_ lid: String) -> Bool { standIns[lid] != nil || markedCopies.contains(lid) }

    func saveNames(_ new: [String: String]) {
        let changed = new.filter { !$0.value.isEmpty && names[$0.key] != $0.value }   // empty: not readable now
        guard !changed.isEmpty else { return }
        exec("BEGIN")
        for (lid, n) in changed {
            names[lid] = n
            if StandIn.isMarked(n) { markedCopies.insert(lid) }
            write("INSERT OR REPLACE INTO name VALUES (?, ?)", lid, data: Data(n.utf8))
        }
        exec("COMMIT")
    }

    func save(_ r: BackupRecord) {
        if let old = records[r.localID] {
            if old.assetID != r.assetID { byAsset[old.assetID] = nil }
            if let s = old.standIn, s != r.standIn { standIns[s] = nil }
        }
        records[r.localID] = r
        byAsset[r.assetID] = r.localID
        if let s = r.standIn { standIns[s] = r.localID }
        write("INSERT OR REPLACE INTO backup VALUES (?, ?)", r.localID, r)
        revision += 1
    }

    func remove(local id: String) {
        guard let r = records.removeValue(forKey: id) else { return }
        byAsset[r.assetID] = nil
        if let s = r.standIn { standIns[s] = nil }
        delete("DELETE FROM backup WHERE local_id = ?", text: id)
        revision += 1; tookAway()
    }

    /// All Drime entry IDs that belong to a known iPhone asset (they are not shown a second time as cloud items).
    var claimedEntries: Set<Int64> {
        var s = Set<Int64>()
        for r in records.values { s.formUnion(r.entries) }
        return s
    }

    // MARK: Cloud index

    /// Replace the listing of the library folders (after a full walk).
    func replaceCloud(_ items: [CloudItem]) {
        let new = Dictionary(items.map { ($0.entryID, $0) }, uniquingKeysWith: { a, _ in a })
        guard new != cloud else { return }
        if cloud.keys.contains(where: { new[$0] == nil }) { tookAway() }
        exec("BEGIN")
        for id in cloud.keys where new[id] == nil { delete("DELETE FROM cloud WHERE entry_id = ?", int: id) }
        for (id, c) in new where cloud[id] != c { write("INSERT OR REPLACE INTO cloud VALUES (?, ?)", id, c) }
        exec("COMMIT")
        cloud = new; folderNames = [:]
        revision += 1
    }

    /// Names in a folder in small letters, kept: an upload asks for them, and going through the whole listing each time took long.
    func names(in folder: Int64) -> Set<String> {
        if let n = folderNames[folder] { return n }
        let n = Set(cloud.values.filter { $0.parentID == folder }.map { $0.name.lowercased() })
        folderNames[folder] = n
        return n
    }
    private var folderNames: [Int64: Set<String>] = [:]

    func addCloud(_ c: CloudItem) {
        guard cloud[c.entryID] != c else { return }
        if let old = cloud[c.entryID], old.parentID != c.parentID || old.name != c.name { folderNames = [:] }
        else if let p = c.parentID { folderNames[p]?.insert(c.name.lowercased()) }
        cloud[c.entryID] = c
        write("INSERT OR REPLACE INTO cloud VALUES (?, ?)", c.entryID, c)
        revision += 1
    }

    func removeCloud(_ ids: [Int64]) {
        folderNames = [:]
        for id in ids where cloud.removeValue(forKey: id) != nil { delete("DELETE FROM cloud WHERE entry_id = ?", int: id) }
        revision += 1; tookAway()
    }

    // MARK: Extras

    func extra(_ assetID: String) -> ItemExtra { extras[assetID] ?? ItemExtra() }

    func updateExtra(_ assetID: String, _ change: (inout ItemExtra) -> Void) {
        var e = extra(assetID)
        change(&e)
        extras[assetID] = e
        write("INSERT OR REPLACE INTO extra VALUES (?, ?)", assetID, e)
    }

    /// Hidden in this app, under its own ID or one of its files in Drime (`HiddenRules`).
    func isHidden(_ id: String, entries: [Int64]) -> Bool {
        extras[id]?.hidden == true || entries.contains { extras[HiddenRules.cloudID($0)]?.hidden == true }
    }
    func isHidden(_ r: BackupRecord) -> Bool { isHidden(r.assetID, entries: r.entries) }

    /// Many changes as one write: each on its own waits for the disk, and a thousand of them held the app for seconds.
    func together(_ work: () -> Void) {
        guard !writingTogether else { return work() }
        writingTogether = true
        exec("BEGIN")
        work()
        exec("COMMIT")
        writingTogether = false
    }

    /// The only place that changes the flag. `at`: when it was changed on another iPhone; nil: now, on this one.
    @discardableResult
    func setHidden(_ id: String, _ on: Bool, at: Double? = nil) -> Bool {
        let old = extra(id)
        guard old.hidden != on else {
            if let at, at > (old.hiddenAt ?? 0) { updateExtra(id) { $0.hiddenAt = at } }
            return false
        }
        updateExtra(id) { $0.hidden = on; $0.hiddenAt = at ?? HiddenRules.time(after: old.hiddenAt, now: Date().timeIntervalSince1970) }
        if on { tookAway() }
        return true
    }

    /// Flags of earlier versions have no time. Hidden ones count as hidden now, so nothing an iPhone wrote before shows them.
    func dateHidden() {
        let now = Date().timeIntervalSince1970
        together { for (id, x) in extras where x.hidden == true && x.hiddenAt == nil { updateExtra(id) { $0.hiddenAt = now } } }
    }

    /// Disconnect: forget everything about the Drime account.
    func reset() {
        exec("DELETE FROM backup; DELETE FROM cloud;")
        records = [:]; byAsset = [:]; cloud = [:]; standIns = [:]; folderNames = [:]
        HiddenSync.reset()   // read Drime's hidden list again
        revision += 1; tookAway()
    }

    // MARK: SQLite

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private var writingTogether = false
    private func exec(_ sql: String) { if let db { sqlite3_exec(db, sql, nil, nil, nil) } }

    private func rows(_ sql: String) -> [(String, Data)] {
        guard let db else { return [] }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [(String, Data)] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let key = sqlite3_column_type(st, 0) == SQLITE_INTEGER ? String(sqlite3_column_int64(st, 0))
                : (sqlite3_column_text(st, 0).map { String(cString: $0) } ?? "")
            guard let p = sqlite3_column_blob(st, 1) else { continue }
            out.append((key, Data(bytes: p, count: Int(sqlite3_column_bytes(st, 1)))))
        }
        return out
    }

    private func write<T: Encodable>(_ sql: String, _ key: String, _ value: T) {
        guard let data = try? JSONEncoder().encode(value) else { return }
        write(sql, key, data: data)
    }

    private func write(_ sql: String, _ key: String, data: Data) {
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, key, -1, transient)
        data.withUnsafeBytes { _ = sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func write<T: Encodable>(_ sql: String, _ key: Int64, _ value: T) {
        guard let db, let data = try? JSONEncoder().encode(value) else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, key)
        data.withUnsafeBytes { _ = sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func delete(_ sql: String, text: String) {
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, text, -1, transient)
        sqlite3_step(st)
    }

    private func delete(_ sql: String, int: Int64) {
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_int64(st, 1, int)
        sqlite3_step(st)
    }
}
