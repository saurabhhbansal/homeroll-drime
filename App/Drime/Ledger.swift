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
    var isVideo: Bool { mime?.hasPrefix("video/") == true || ["mov", "mp4", "m4v", "3gp", "avi", "mkv", "webm"].contains(ext) }
    var ext: String { (name as NSString).pathExtension.lowercased() }
    var stem: String { (name as NSString).deletingPathExtension }
}

/// Things the app stores per item that Photos has no field for (captions, learned aspect ratio).
struct ItemExtra: Codable, Sendable, Hashable {
    var caption: String?
    var ratio: Double?
    var favorite: Bool?
    var metadata: [String: String] = [:]
}

/// Backup memory on the iPhone (SQLite, excluded from iCloud backup). Everything is loaded into memory at launch
/// and written through, so lookups while scrolling never touch the disk.
@MainActor
final class Ledger {
    static let shared = Ledger()

    private var db: OpaquePointer?
    private(set) var records: [String: BackupRecord] = [:]      // localID → record
    private(set) var byAsset: [String: String] = [:]            // assetID → localID
    private(set) var cloud: [Int64: CloudItem] = [:]
    private(set) var extras: [String: ItemExtra] = [:]
    /// Changes whenever records or the cloud index change (catalog rebuilds compare it).
    private(set) var revision = 0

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
            """)
        let dec = JSONDecoder()
        for (k, v) in rows("SELECT local_id, value FROM backup") {
            if let r = try? dec.decode(BackupRecord.self, from: v) { records[k] = r; byAsset[r.assetID] = k }
        }
        for (_, v) in rows("SELECT entry_id, value FROM cloud") {
            if let c = try? dec.decode(CloudItem.self, from: v) { cloud[c.entryID] = c }
        }
        for (k, v) in rows("SELECT asset_id, value FROM extra") {
            if let e = try? dec.decode(ItemExtra.self, from: v) { extras[k] = e }
        }
    }

    // MARK: Backup records

    func record(local id: String) -> BackupRecord? { records[id] }
    func record(asset id: String) -> BackupRecord? { byAsset[id].flatMap { records[$0] } }

    func save(_ r: BackupRecord) {
        if let old = records[r.localID], old.assetID != r.assetID { byAsset[old.assetID] = nil }
        records[r.localID] = r
        byAsset[r.assetID] = r.localID
        write("INSERT OR REPLACE INTO backup VALUES (?, ?)", r.localID, r)
        revision += 1
    }

    func remove(local id: String) {
        guard let r = records.removeValue(forKey: id) else { return }
        byAsset[r.assetID] = nil
        delete("DELETE FROM backup WHERE local_id = ?", text: id)
        revision += 1
    }

    /// All Drime entry IDs that belong to a known iPhone asset (they are not shown a second time as cloud items).
    var claimedEntries: Set<Int64> {
        var s = Set<Int64>()
        for r in records.values {
            s.insert(r.entryID)
            if let l = r.liveEntryID { s.insert(l) }
            if let e = r.editedEntryID { s.insert(e) }
            for a in r.alternates ?? [] { s.insert(a) }
        }
        return s
    }

    // MARK: Cloud index

    /// Replace the listing of the library folders (after a full walk).
    func replaceCloud(_ items: [CloudItem]) {
        let new = Dictionary(items.map { ($0.entryID, $0) }, uniquingKeysWith: { a, _ in a })
        guard new != cloud else { return }
        exec("BEGIN")
        for id in cloud.keys where new[id] == nil { delete("DELETE FROM cloud WHERE entry_id = ?", int: id) }
        for (id, c) in new where cloud[id] != c { write("INSERT OR REPLACE INTO cloud VALUES (?, ?)", id, c) }
        exec("COMMIT")
        cloud = new
        revision += 1
    }

    func addCloud(_ c: CloudItem) {
        guard cloud[c.entryID] != c else { return }
        cloud[c.entryID] = c
        write("INSERT OR REPLACE INTO cloud VALUES (?, ?)", c.entryID, c)
        revision += 1
    }

    func removeCloud(_ ids: [Int64]) {
        for id in ids where cloud.removeValue(forKey: id) != nil { delete("DELETE FROM cloud WHERE entry_id = ?", int: id) }
        revision += 1
    }

    // MARK: Extras

    func extra(_ assetID: String) -> ItemExtra { extras[assetID] ?? ItemExtra() }

    func updateExtra(_ assetID: String, _ change: (inout ItemExtra) -> Void) {
        var e = extra(assetID)
        change(&e)
        extras[assetID] = e
        write("INSERT OR REPLACE INTO extra VALUES (?, ?)", assetID, e)
    }

    /// Disconnect: forget everything about the Drime account.
    func reset() {
        exec("DELETE FROM backup; DELETE FROM cloud;")
        records = [:]; byAsset = [:]; cloud = [:]
        revision += 1
    }

    // MARK: SQLite

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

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
        guard let db, let data = try? JSONEncoder().encode(value) else { return }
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
