import Foundation
import SQLite3

/// One face in one photo, and who it belongs to.
struct FaceRecord: Codable, Sendable, Equatable {
    var id: String               // "<assetID>#<n>"
    var asset: String
    var face: DetectedFace
    var person: String?
    /// Put there (or confirmed) by the person using the app: clustering never moves it.
    var manual = false
    /// People this face is not (from "Not this person").
    var rejected: [String] = []
}

/// A person, as the People album shows them.
struct PersonRecord: Codable, Sendable, Equatable {
    var id: String
    var name = ""
    var hidden = false
    var favorite = false
    var birthDate: String?
    /// Face shown as the person's picture (chosen with "Make Key Photo"), else the best one.
    var coverAsset: String?
    var created = Date()
}

/// Faces and people (SQLite next to the analysis, all in memory). Thread-safe.
final class FaceStore: @unchecked Sendable {
    static let shared = FaceStore()
    /// Shown in People from this many photos on (named people always).
    static let minPhotos = 3

    private let lock = NSLock()
    private var db: OpaquePointer?
    private var faces: [String: FaceRecord] = [:]
    private var byAsset: [String: [String]] = [:]
    private var people: [String: PersonRecord] = [:]
    private var byPerson: [String: Set<String>]?      // person → asset IDs
    private(set) var revision = 0

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("faces.sqlite").path
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            db = nil; return
        }
        #if os(iOS)
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: path)
        #endif
        sqlite3_exec(db, """
            PRAGMA journal_mode=WAL;
            PRAGMA synchronous=NORMAL;
            CREATE TABLE IF NOT EXISTS face (id TEXT PRIMARY KEY, asset TEXT NOT NULL, value BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS person (id TEXT PRIMARY KEY, value BLOB NOT NULL);
            """, nil, nil, nil)
        let dec = JSONDecoder()
        for (_, v) in rows("SELECT id, value FROM face") {
            if let f = try? dec.decode(FaceRecord.self, from: v) { faces[f.id] = f; byAsset[f.asset, default: []].append(f.id) }
        }
        for (_, v) in rows("SELECT id, value FROM person") {
            if let p = try? dec.decode(PersonRecord.self, from: v) { people[p.id] = p }
        }
    }

    // MARK: Faces

    func faces(of asset: String) -> [FaceRecord] { lock.withLock { (byAsset[asset] ?? []).compactMap { faces[$0] } } }
    func face(_ id: String) -> FaceRecord? { lock.withLock { faces[id] } }
    func allFaces() -> [FaceRecord] { lock.withLock { Array(faces.values) } }
    var faceCount: Int { lock.withLock { faces.count } }

    /// Faces found in a photo by the analysis (replaces earlier ones). Who a face was – given by hand or grouped
    /// automatically – stays with the face at the same place, so analyzing again (a newer analyzer, the face
    /// model arriving later) never empties a named person.
    func put(asset: String, _ found: [DetectedFace]) {
        let old = faces(of: asset)
        var taken = Set<String>()
        var new: [FaceRecord] = []
        for (i, f) in found.enumerated() {
            var r = FaceRecord(id: "\(asset)#\(i)", asset: asset, face: f)
            let match = old.filter { !taken.contains($0.id) }
                .map { ($0, Self.overlap($0.face, f)) }
                .filter { $0.1 >= 0.5 }
                .max { $0.1 < $1.1 }?.0
            if let o = match {
                taken.insert(o.id)
                r.person = o.person; r.manual = o.manual; r.rejected = o.rejected
                // a vector the model could not make this time (landmarks missed) is not thrown away
                if r.face.embedding == nil, let e = o.face.embedding { r.face.embedding = e }
            }
            new.append(r)
        }
        lock.withLock {
            for o in old { faces[o.id] = nil }
            byAsset[asset] = new.map(\.id)
            for r in new { faces[r.id] = r }
            byPerson = nil; revision += 1
        }
        exec("BEGIN")
        delete("DELETE FROM face WHERE asset = ?", asset)
        for r in new { write(face: r) }
        exec("COMMIT")
    }

    /// Faces taken over from another device's analysis (same file content).
    func replace(asset: String, _ records: [FaceRecord]) {
        let old = faces(of: asset)
        lock.withLock {
            for o in old { faces[o.id] = nil }
            byAsset[asset] = records.map(\.id)
            for r in records { faces[r.id] = r }
            byPerson = nil; revision += 1
        }
        exec("BEGIN")
        delete("DELETE FROM face WHERE asset = ?", asset)
        for r in records { write(face: r) }
        exec("COMMIT")
    }

    /// Analyzed before the face model was there: the faces need their identity vectors. (Faces the model already
    /// looked at without result – no landmarks found – are not tried again on every run.)
    /// Faces were aligned wrongly before (the model saw an eye, not a face), so their vectors and the automatic
    /// grouping are worthless: drop both and let the analysis run again for photos with faces. Kept: faces put
    /// to a person by hand, "Not this person", and every named person.
    func resetAutomaticGrouping() {
        let changed = allFaces().map { r -> FaceRecord in
            var r = r
            r.face.embedding = nil; r.face.tried = nil
            if !r.manual { r.person = nil }
            return r
        }
        update(changed)
        let used = Set(changed.compactMap(\.person))
        removePeople(allPeople().filter { $0.name.isEmpty && !used.contains($0.id) }.map(\.id))
    }

    func needsEmbedding(_ asset: String) -> Bool {
        lock.withLock {
            (byAsset[asset] ?? []).compactMap { faces[$0] }.contains { $0.face.embedding == nil && $0.face.wantsEmbedding && $0.face.tried != true }
        }
    }

    /// Photos with a face that still needs its identity vector (`needsEmbedding`), in one pass.
    func assetsNeedingEmbedding() -> Set<String> {
        lock.withLock {
            Set(faces.values.filter { $0.face.embedding == nil && $0.face.wantsEmbedding && $0.face.tried != true }.map(\.asset))
        }
    }

    /// Unnamed people without a single face (left over from an old grouping, or taken over from another device's
    /// copy made before the faces were analysed again) – nothing to show, they only inflate the count.
    /// Only people older than `age`, so one just created by hand is not removed before its face is assigned.
    @discardableResult
    func removeEmptyUnnamedPeople(olderThan age: TimeInterval = 3600) -> Int {
        let used = lock.withLock { Set(faces.values.compactMap(\.person)) }
        let cutoff = Date().addingTimeInterval(-age)
        let empty = allPeople().filter { $0.name.isEmpty && !used.contains($0.id) && $0.created < cutoff }.map(\.id)
        if !empty.isEmpty { removePeople(empty) }
        return empty.count
    }

    /// Intersection over union of two face boxes (1 = the same place).
    static func overlap(_ a: DetectedFace, _ b: DetectedFace) -> Float {
        let ix = max(0, min(a.x + a.w, b.x + b.w) - max(a.x, b.x))
        let iy = max(0, min(a.y + a.h, b.y + b.h) - max(a.y, b.y))
        let inter = ix * iy
        let union = a.w * a.h + b.w * b.h - inter
        return union > 0 ? inter / union : 0
    }

    func update(_ changed: [FaceRecord]) {
        guard !changed.isEmpty else { return }
        lock.withLock { for r in changed { faces[r.id] = r }; byPerson = nil; revision += 1 }
        exec("BEGIN"); for r in changed { write(face: r) }; exec("COMMIT")
    }

    // MARK: People

    func person(_ id: String) -> PersonRecord? { lock.withLock { people[id] } }
    func allPeople() -> [PersonRecord] { lock.withLock { Array(people.values) } }

    /// Asset IDs with a face of this person.
    func assets(of person: String) -> Set<String> {
        lock.withLock {
            if byPerson == nil {
                var m: [String: Set<String>] = [:]
                for f in faces.values { if let p = f.person { m[p, default: []].insert(f.asset) } }
                byPerson = m
            }
            return byPerson?[person] ?? []
        }
    }

    /// Photos of a person that are still in the library. `visible`: the library's (not hidden) photos;
    /// nil counts every photo with a face of theirs.
    func count(of person: String, visible: Set<String>? = nil) -> Int {
        let all = assets(of: person)
        guard let visible else { return all.count }
        return all.count <= visible.count ? all.filter(visible.contains).count : visible.intersection(all).count
    }

    /// Number of photos of every person in one pass over the faces, counting only `visible` photos when given.
    func photoCounts(visible: Set<String>? = nil) -> [String: Int] {
        lock.withLock {
            var m: [String: Set<String>] = [:]
            for f in faces.values {
                guard let p = f.person, visible?.contains(f.asset) ?? true else { continue }
                m[p, default: []].insert(f.asset)
            }
            return m.mapValues(\.count)
        }
    }

    /// People with enough photos to be shown (and everyone named). Deleted and hidden photos do not count
    /// when `visible` is given.
    func shown(withHidden: Bool, visible: Set<String>? = nil) -> [PersonRecord] {
        shown(withHidden: withHidden, counts: photoCounts(visible: visible))
    }

    /// Same, with the photo counts already at hand (`photoCounts`).
    func shown(withHidden: Bool, counts: [String: Int]) -> [PersonRecord] {
        allPeople().filter { (withHidden || !$0.hidden) && (!$0.name.isEmpty || (counts[$0.id] ?? 0) >= Self.minPhotos) }
    }

    /// People in a photo (shown ones only, named first). `counts`: photos per person (`photoCounts`); nil counts
    /// every photo.
    func people(in asset: String, counts: [String: Int]? = nil) -> [PersonRecord] {
        let ids = Set(faces(of: asset).compactMap(\.person))
        return ids.compactMap { person($0) }
            .filter { !$0.name.isEmpty || (counts?[$0.id] ?? assets(of: $0.id).count) >= Self.minPhotos }
            .sorted { $0.name.isEmpty != $1.name.isEmpty ? !$0.name.isEmpty : $0.id < $1.id }
    }

    @discardableResult
    func createPerson(_ name: String = "") -> PersonRecord {
        let p = PersonRecord(id: "person-" + UUID().uuidString.lowercased(), name: name)
        save(p)
        return p
    }

    func save(_ p: PersonRecord) {
        lock.withLock { people[p.id] = p; revision += 1 }
        write(person: p)
    }

    func updatePerson(_ id: String, _ change: (inout PersonRecord) -> Void) {
        guard var p = person(id) else { return }
        change(&p); save(p)
    }

    func removePeople(_ ids: [String]) {
        lock.withLock { for id in ids { people[id] = nil }; revision += 1 }
        exec("BEGIN"); for id in ids { delete("DELETE FROM person WHERE id = ?", id) }; exec("COMMIT")
    }

    /// `others` become `target` (their faces too). A name is kept if the target has none.
    func merge(into target: String, _ others: [String]) {
        let moved = allFaces().filter { f in f.person.map { others.contains($0) } ?? false }.map { f -> FaceRecord in
            var f = f; f.person = target; f.manual = true; return f
        }
        update(moved)
        if let t = person(target), t.name.isEmpty, let named = others.compactMap({ person($0) }).first(where: { !$0.name.isEmpty }) {
            updatePerson(target) { $0.name = named.name; $0.birthDate = $0.birthDate ?? named.birthDate }
        }
        removePeople(others.filter { $0 != target })
    }

    /// The face is someone else: it leaves the person and never goes back there by itself.
    func reject(asset: String, person: String) {
        let changed = faces(of: asset).filter { $0.person == person }.map { f -> FaceRecord in
            var f = f; f.person = nil; f.manual = false
            if !f.rejected.contains(person) { f.rejected.append(person) }
            return f
        }
        update(changed)
    }

    func assign(_ faceID: String, to person: String) {
        guard var f = face(faceID) else { return }
        f.person = person; f.manual = true; f.rejected.removeAll { $0 == person }
        update([f])
    }

    /// The face to show for a person: the chosen key photo, else the biggest, most frontal one
    /// (from the photos in `visible`, when given).
    func coverFace(_ person: String, visible: Set<String>? = nil) -> FaceRecord? {
        let p = self.person(person)
        let mine = allFaces().filter { $0.person == person && (visible?.contains($0.asset) ?? true) }
        if let c = p?.coverAsset, let f = mine.first(where: { $0.asset == c }) { return f }
        return mine.max { ($0.face.w * $0.face.quality) < ($1.face.w * $1.face.quality) }
    }

    func reset() {
        lock.withLock { faces = [:]; byAsset = [:]; people = [:]; byPerson = nil; revision += 1 }
        exec("DELETE FROM face; DELETE FROM person;")
    }

    // MARK: SQLite

    private func exec(_ sql: String) { if let db { sqlite3_exec(db, sql, nil, nil, nil) } }

    private func rows(_ sql: String) -> [(String, Data)] {
        guard let db else { return [] }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        var out: [(String, Data)] = []
        while sqlite3_step(st) == SQLITE_ROW {
            let k = sqlite3_column_text(st, 0).map { String(cString: $0) } ?? ""
            guard let p = sqlite3_column_blob(st, 1) else { continue }
            out.append((k, Data(bytes: p, count: Int(sqlite3_column_bytes(st, 1)))))
        }
        return out
    }

    private var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    private func write(face r: FaceRecord) {
        guard let db, let data = try? JSONEncoder().encode(r) else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO face VALUES (?, ?, ?)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, r.id, -1, transient)
        sqlite3_bind_text(st, 2, r.asset, -1, transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(st, 3, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func write(person p: PersonRecord) {
        guard let db, let data = try? JSONEncoder().encode(p) else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO person VALUES (?, ?)", -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, p.id, -1, transient)
        _ = data.withUnsafeBytes { sqlite3_bind_blob(st, 2, $0.baseAddress, Int32(data.count), transient) }
        sqlite3_step(st)
    }

    private func delete(_ sql: String, _ key: String) {
        guard let db else { return }
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, key, -1, transient)
        sqlite3_step(st)
    }
}
