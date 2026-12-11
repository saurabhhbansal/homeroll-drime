import Foundation
import SQLite3
import Accelerate

/// The on-device analysis of every photo (SQLite next to the backup ledger, kept in memory for instant search).
/// Keyed by the library's asset ID; the file's SHA-256 is kept too, so the index can be shared with other
/// devices through Drime (the same bytes have the same hash everywhere).
final class VisionStore: @unchecked Sendable {
    static let shared = VisionStore()

    private let lock = NSLock()
    private var db: OpaquePointer?
    private var all: [String: ContentAnalysis] = [:]
    private var shas: [String: String] = [:]
    /// category → asset IDs (rebuilt lazily after changes)
    private var byCategory: [String: Set<String>]?
    private(set) var revision = 0

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("analysis.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            db = nil; return
        }
        #if os(iOS)
        // The overnight run works while the iPhone is locked.
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        #endif
        sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS analysis (asset_id TEXT PRIMARY KEY, sha TEXT, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS clip (asset_id TEXT PRIMARY KEY, vec BLOB NOT NULL);
            """, nil, nil, nil)
        loadCLIP()
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT asset_id, sha, value FROM analysis", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        let dec = JSONDecoder()
        while sqlite3_step(st) == SQLITE_ROW {
            let id = sqlite3_column_text(st, 0).map { String(cString: $0) } ?? ""
            let sha = sqlite3_column_text(st, 1).map { String(cString: $0) }
            guard let p = sqlite3_column_blob(st, 2) else { continue }
            let data = Data(bytes: p, count: Int(sqlite3_column_bytes(st, 2)))
            if let a = try? dec.decode(ContentAnalysis.self, from: data) { all[id] = a; if let sha { shas[id] = sha } }
        }
    }

    // MARK: Picture vectors (natural-language search)

    /// All vectors in one flat 8-bit array, so a search is a single pass over memory (≈ 15 MB for 30 000 photos).
    private var clipRow: [String: Int] = [:]
    private var clipIDs: [String] = []
    private var clipQ: [Int8] = []
    private var clipScale: [Float] = []
    private var clipDim = 0

    private func loadCLIP() {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT asset_id, vec FROM clip", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        while sqlite3_step(st) == SQLITE_ROW {
            let id = sqlite3_column_text(st, 0).map { String(cString: $0) } ?? ""
            guard let p = sqlite3_column_blob(st, 1) else { continue }
            addRow(id, Data(bytes: p, count: Int(sqlite3_column_bytes(st, 1))))
        }
    }

    /// Caller holds the lock (or is the initializer).
    private func addRow(_ id: String, _ packed: Data) {
        guard packed.count > 4 else { return }
        let dim = packed.count - 4
        if clipDim == 0 { clipDim = dim }
        guard dim == clipDim else { return }
        let scale = packed.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Float32.self) }
        let q = packed.dropFirst(4).map { Int8(bitPattern: $0) }
        if let r = clipRow[id] {
            clipScale[r] = scale
            clipQ.replaceSubrange(r * dim..<(r + 1) * dim, with: q)
        } else {
            clipRow[id] = clipIDs.count; clipIDs.append(id); clipScale.append(scale); clipQ.append(contentsOf: q)
        }
    }

    func hasCLIP(_ id: String) -> Bool { lock.withLock { clipRow[id] != nil } }

    func clipData(_ id: String) -> Data? {
        lock.withLock {
            guard let r = clipRow[id] else { return nil }
            var scale = clipScale[r]
            var d = Data(bytes: &scale, count: 4)
            d.append(contentsOf: clipQ[r * clipDim..<(r + 1) * clipDim].map { UInt8(bitPattern: $0) })
            return d
        }
    }

    func putCLIP(_ id: String, _ packed: Data) {
        lock.withLock { addRow(id, packed); revision += 1 }
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO clip VALUES (?, ?)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        let t = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(st, 1, id, -1, t)
        _ = packed.withUnsafeBytes { sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(packed.count), t) }
        sqlite3_step(st)
    }

    /// Cosine similarity of every photo to the (normalized) query vector. Accelerate, in blocks of rows: each block
    /// is widened to Float (≈ 1 MB) and multiplied with the query in one matrix–vector product.
    func clipScores(_ query: [Float]) -> [(id: String, score: Float)] {
        lock.withLock {
            let dim = clipDim, rows = clipIDs.count
            guard dim > 0, query.count == dim, rows > 0, clipQ.count >= rows * dim else { return [] }
            var scores = [Float](repeating: 0, count: rows)
            let block = 512
            var wide = [Float](repeating: 0, count: block * dim)
            clipQ.withUnsafeBufferPointer { q in
                wide.withUnsafeMutableBufferPointer { w in
                    scores.withUnsafeMutableBufferPointer { out in
                        var start = 0
                        while start < rows {
                            let n = min(block, rows - start)
                            // Int8 → Float, then (n × dim) · (dim × 1)
                            vDSP_vflt8(q.baseAddress! + start * dim, 1, w.baseAddress!, 1, vDSP_Length(n * dim))
                            vDSP_mmul(w.baseAddress!, 1, query, 1, out.baseAddress! + start, 1, vDSP_Length(n), 1, vDSP_Length(dim))
                            start += n
                        }
                        // times each row's 8-bit scale
                        vDSP_vmul(out.baseAddress!, 1, clipScale, 1, out.baseAddress!, 1, vDSP_Length(rows))
                    }
                }
            }
            return zip(clipIDs, scores).map { (id: $0, score: $1) }
        }
    }

    // MARK: Reading

    func analysis(_ id: String) -> ContentAnalysis? { lock.withLock { all[id] } }
    var count: Int { lock.withLock { all.count } }
    func snapshot() -> [String: ContentAnalysis] { lock.withLock { all } }

    /// Analyzed with the current analyzer.
    func isDone(_ id: String) -> Bool { lock.withLock { (all[id]?.version ?? 0) >= VisionAnalyzer.version } }

    func members(_ category: String) -> Set<String> {
        lock.withLock {
            if byCategory == nil {
                var m: [String: Set<String>] = [:]
                for (id, a) in all { for c in a.categories { m[c, default: []].insert(id) } }
                byCategory = m
            }
            return byCategory?[category] ?? []
        }
    }

    var categories: [String] { lock.withLock { Array(Set(all.values.flatMap(\.categories))) } }

    // MARK: Writing

    func put(_ id: String, sha: String?, _ a: ContentAnalysis) {
        lock.withLock {
            all[id] = a; if let sha { shas[id] = sha }; byCategory = nil; revision += 1
        }
        write(id, sha: sha, a)
    }

    /// Analyses for several items at once (import from Drime), only where there is none yet.
    func merge(_ items: [(id: String, sha: String, analysis: ContentAnalysis)]) -> Int {
        let new = lock.withLock { items.filter { (all[$0.id]?.version ?? 0) < $0.analysis.version } }
        guard !new.isEmpty else { return 0 }
        sqlite3_exec(db, "BEGIN", nil, nil, nil)
        for n in new { write(n.id, sha: n.sha, n.analysis) }
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
        lock.withLock {
            for n in new { all[n.id] = n.analysis; shas[n.id] = n.sha }
            byCategory = nil; revision += 1
        }
        return new.count
    }

    /// Everything with a content hash, for the copy in Drime.
    func exportable() -> [String: ContentAnalysis] {
        lock.withLock {
            var out: [String: ContentAnalysis] = [:]
            for (id, sha) in shas { if let a = all[id] { out[sha] = a } }
            return out
        }
    }

    func setSHA(_ id: String, _ sha: String) {
        let a: ContentAnalysis? = lock.withLock {
            guard shas[id] != sha, let a = all[id] else { return nil }
            shas[id] = sha; return a
        }
        if let a { write(id, sha: sha, a) }
    }

    func reset() {
        lock.withLock { all = [:]; shas = [:]; byCategory = nil; revision += 1 }
        lock.withLock { clipRow = [:]; clipIDs = []; clipQ = []; clipScale = []; clipDim = 0 }
        sqlite3_exec(db, "DELETE FROM analysis; DELETE FROM clip;", nil, nil, nil)
    }

    private func write(_ id: String, sha: String?, _ a: ContentAnalysis) {
        guard let db, let data = try? JSONEncoder().encode(a) else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO analysis VALUES (?, ?, ?)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        let t = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(st, 1, id, -1, t)
        if let sha { sqlite3_bind_text(st, 2, sha, -1, t) } else { sqlite3_bind_null(st, 2) }
        _ = data.withUnsafeBytes { sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(data.count), t) }
        sqlite3_step(st)
    }
}
