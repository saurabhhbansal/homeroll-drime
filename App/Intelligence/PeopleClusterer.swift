import Foundation
import Accelerate

/// Groups faces into people, like Photos' People album, in three steps:
/// 1. a new face joins the person whose faces it resembles most (if it clearly does),
/// 2. faces that fit no one are grouped among themselves (Chinese Whispers on a similarity graph);
///    groups with enough photos become new, unnamed people,
/// 3. unnamed people that turn out to be the same as another person are merged into them.
/// What the person using the app did by hand (assign, merge, "Not this person") is never undone.
enum PeopleClusterer {
    /// Cosine similarity of SFace vectors. OpenCV's own same-person threshold is 0.363; ours are stricter
    /// because a wrong merge is worse than a person split in two (which is fixed with one merge).
    static let join: Float = 0.45
    static let edge: Float = 0.50
    static let mergeCentroids: Float = 0.62
    static let exemplarsPerPerson = 40

    struct Result: Sendable { var joined = 0; var created = 0; var merged = 0 }
    private static let serial = NSLock()

    /// `library`: the photos still in the library (not deleted, not hidden). Faces of other photos are left as they
    /// are but neither start nor grow a person. nil: all faces take part.
    /// What the last run saw (diagnostics): faces, pool, group sizes as faces/photos.
    nonisolated(unsafe) static var lastNote = ""

    @discardableResult
    static func run(_ store: FaceStore = .shared, library: Set<String>? = nil) -> Result {
        // one run at a time (the import from Drime and the analysis may both cluster): two runs over the same
        // unassigned faces would create the same person twice
        serial.lock(); defer { serial.unlock() }
        var result = Result()
        let all = store.allFaces().filter { $0.face.usable && (library?.contains($0.asset) ?? true) }
        guard !all.isEmpty else { return result }

        // 1. join existing people
        var exemplars: [(person: String, vec: [Float])] = []
        var byPerson: [String: [FaceRecord]] = [:]
        for f in all { if let p = f.person { byPerson[p, default: []].append(f) } }
        for (p, fs) in byPerson {
            let best = fs.sorted { ($0.manual ? 1 : 0, $0.face.quality * $0.face.w) > ($1.manual ? 1 : 0, $1.face.quality * $1.face.w) }
            for f in best.prefix(exemplarsPerPerson) { if let e = f.face.embedding { exemplars.append((p, e)) } }
        }
        var pool: [FaceRecord] = []
        var changed: [FaceRecord] = []
        let unassigned = all.filter { $0.person == nil }
        if !exemplars.isEmpty, !unassigned.isEmpty {
            let sims = similarities(unassigned.map { $0.face.embedding! }, exemplars.map(\.vec))
            for (i, f) in unassigned.enumerated() {
                var best: [String: Float] = [:]
                for j in exemplars.indices {
                    let s = sims[i * exemplars.count + j]
                    if s > best[exemplars[j].person] ?? -1 { best[exemplars[j].person] = s }
                }
                let candidates = best.filter { !f.rejected.contains($0.key) }.sorted { $0.value > $1.value }
                if let top = candidates.first, top.value >= join,
                   candidates.count < 2 || top.value - candidates[1].value >= 0.03 {   // clearly one person
                    var g = f; g.person = top.key; changed.append(g); result.joined += 1
                } else {
                    pool.append(f)
                }
            }
        } else {
            pool = unassigned
        }

        // 2. group the rest
        var note = "faces \(all.count), pool \(pool.count)"
        if pool.count >= FaceStore.minPhotos {
            let labels = whispers(pool.map { $0.face.embedding! })
            var groups: [Int: [Int]] = [:]
            for (i, l) in labels.enumerated() { groups[l, default: []].append(i) }
            note += ", groups " + groups.values.map { m in "\(m.count)/\(Set(m.map { pool[$0].asset }).count)" }.joined(separator: " ")
            for members in groups.values {
                let assets = Set(members.map { pool[$0].asset })
                guard assets.count >= FaceStore.minPhotos else { continue }
                let p = store.createPerson()
                result.created += 1
                for i in members where !pool[i].rejected.contains(p.id) {
                    var g = pool[i]; g.person = p.id; changed.append(g)
                }
            }
        }
        store.update(changed)
        lastNote = note

        // 3. merge unnamed duplicates
        result.merged = mergeDuplicates(store, library: library)
        return result
    }

    /// Unnamed people whose average face is very close to another person's are the same person.
    static func mergeDuplicates(_ store: FaceStore, library: Set<String>? = nil) -> Int {
        var vectors: [String: [Float]] = [:], counts: [String: Int] = [:]
        for f in store.allFaces() where f.face.usable && (library?.contains(f.asset) ?? true) {
            guard let p = f.person, let e = f.face.embedding else { continue }
            var v = vectors[p] ?? [Float](repeating: 0, count: e.count)
            vDSP.add(v, e, result: &v)
            vectors[p] = v; counts[p, default: 0] += 1
        }
        let people = store.allPeople().filter { vectors[$0.id] != nil }
        var centroid: [String: [Float]] = [:]
        for p in people { centroid[p.id] = normalized(vectors[p.id]!) }
        // biggest (and named) first: they absorb the others
        let order = people.sorted { (!$0.name.isEmpty ? 1 : 0, counts[$0.id] ?? 0) > (!$1.name.isEmpty ? 1 : 0, counts[$1.id] ?? 0) }
        var gone = Set<String>(), merged = 0
        for (i, a) in order.enumerated() where !gone.contains(a.id) {
            var into: [String] = []
            for b in order[(i + 1)...] where !gone.contains(b.id) && b.name.isEmpty && !b.hidden {
                if dot(centroid[a.id]!, centroid[b.id]!) >= mergeCentroids { into.append(b.id); gone.insert(b.id) }
            }
            if !into.isEmpty { mergeKeepingAutomatic(store, into: a.id, into); merged += into.count }
        }
        return merged
    }

    /// Like a merge by hand, but the faces stay movable (they were grouped automatically).
    private static func mergeKeepingAutomatic(_ store: FaceStore, into target: String, _ others: [String]) {
        let set = Set(others)
        let moved = store.allFaces().filter { $0.person.map(set.contains) ?? false }
            .filter { !$0.rejected.contains(target) }
            .map { f -> FaceRecord in var f = f; f.person = target; return f }
        store.update(moved)
        store.removePeople(others)
    }

    // MARK: Math

    /// Row-major a.count × b.count matrix of dot products (Accelerate).
    static func similarities(_ a: [[Float]], _ b: [[Float]]) -> [Float] {
        guard let d = a.first?.count, d > 0, !b.isEmpty else { return [] }
        let A = a.flatMap { $0 }
        var BT = [Float](repeating: 0, count: d * b.count)     // d × b.count
        for (j, v) in b.enumerated() { for k in 0..<d { BT[k * b.count + j] = v[k] } }
        var C = [Float](repeating: 0, count: a.count * b.count)
        vDSP_mmul(A, 1, BT, 1, &C, 1, vDSP_Length(a.count), vDSP_Length(b.count), vDSP_Length(d))
        return C
    }

    /// Chinese Whispers (Biemann 2006, as in dlib): every face takes the label most of its similar faces carry.
    /// Returns a group label per face.
    static func whispers(_ vecs: [[Float]], iterations: Int = 25) -> [Int] {
        let n = vecs.count
        var neighbours = [[(Int, Float)]](repeating: [], count: n)
        let block = 512
        var start = 0
        while start < n {
            let end = min(n, start + block)
            let sims = similarities(Array(vecs[start..<end]), vecs)
            for i in start..<end {
                let row = (i - start) * n
                for j in 0..<n where j != i {
                    let s = sims[row + j]
                    if s >= edge { neighbours[i].append((j, s)) }
                }
            }
            start = end
        }
        var label = Array(0..<n)
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<iterations {
            var moved = false
            for i in (0..<n).shuffled(using: &rng) where !neighbours[i].isEmpty {
                var votes: [Int: Float] = [:]
                for (j, s) in neighbours[i] { votes[label[j], default: 0] += s }
                if let best = votes.max(by: { $0.value < $1.value })?.key, best != label[i] { label[i] = best; moved = true }
            }
            if !moved { break }
        }
        return label
    }

    static func normalized(_ v: [Float]) -> [Float] {
        let len = sqrt(dot(v, v))
        return len > 0 ? v.map { $0 / len } : v
    }

    static func dot(_ a: [Float], _ b: [Float]) -> Float { vDSP.dot(a, b) }
}

/// "Is this …?" suggestions: faces given to no one that resemble a person.
enum PeopleSuggestions {
    struct Hit: Sendable { let face: FaceRecord; let similarity: Float }

    /// `library`: only faces in these photos (still in the library, not hidden); nil: all.
    static func similar(to person: String, limit: Int = 60, store: FaceStore = .shared, library: Set<String>? = nil) -> [Hit] {
        let all = store.allFaces().filter { $0.face.usable && (library?.contains($0.asset) ?? true) }
        let mine = all.filter { $0.person == person }.compactMap(\.face.embedding)
        guard !mine.isEmpty else { return [] }
        var sum = [Float](repeating: 0, count: mine[0].count)
        for e in mine { vDSP.add(sum, e, result: &sum) }
        let centre = PeopleClusterer.normalized(sum)
        return all.filter { $0.person == nil && !$0.rejected.contains(person) }
            .compactMap { f in f.face.embedding.map { Hit(face: f, similarity: PeopleClusterer.dot(centre, $0)) } }
            .filter { $0.similarity >= 0.30 }
            .sorted { $0.similarity > $1.similarity }
            .prefix(limit).map { $0 }
    }
}
