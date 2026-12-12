// People checks: the face model on real photos (when given), and the clustering on synthetic identity vectors.
import Foundation
import CoreGraphics
import ImageIO
import CoreML
import Vision

func loadImage(_ path: String) -> CGImage? {
    guard let src = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(src, 0, nil)
}

func peopleChecks(model: String?, faces dir: String?) throws {
    // 1. Clustering: 5 made-up people × 20 photos, plus 8 strangers seen once
    var rng = SystemRandomNumberGenerator()
    func randomUnit() -> [Float] { PeopleClusterer.normalized((0..<128).map { _ in Float.random(in: -1...1, using: &rng) }) }
    func near(_ c: [Float], _ noise: Float) -> [Float] {
        PeopleClusterer.normalized(zip(c, randomUnit()).map { $0 + noise * $1 })
    }
    let store = FaceStore.shared
    store.reset()
    let centres = (0..<5).map { _ in randomUnit() }
    var truth: [String: Int] = [:]
    for (k, c) in centres.enumerated() {
        for i in 0..<20 {
            let asset = "p\(k)-\(i)"
            store.put(asset: asset, [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: near(c, 0.6))])
            truth[asset] = k
        }
    }
    for i in 0..<8 { store.put(asset: "stranger-\(i)", [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: randomUnit())]) }
    let sample = near(centres[0], 0.6)
    print("same-person cosine ≈", PeopleClusterer.dot(sample, near(centres[0], 0.6)), "different ≈", PeopleClusterer.dot(sample, centres[1]))
    let r = PeopleClusterer.run(store)
    let people = store.shown(withHidden: true)
    check("clustering finds 5 people", people.count == 5, "found \(people.count), created \(r.created)")
    var pure = true
    for p in people {
        let ks = Set(store.assets(of: p.id).compactMap { truth[$0] })
        if ks.count != 1 { pure = false }
    }
    check("every person is one identity", pure)
    check("strangers stay unassigned", (0..<8).allSatisfy { store.faces(of: "stranger-\($0)").first?.person == nil })

    // a new photo of person 2 joins them
    store.put(asset: "new-2", [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: near(centres[2], 0.6))])
    let r2 = PeopleClusterer.run(store)
    let p2 = store.faces(of: "p2-0").first?.person
    check("new photo joins the right person", p2 != nil && store.faces(of: "new-2").first?.person == p2, "joined \(r2.joined)")

    // "Not this person" sticks, naming and merging work
    if let p2 {
        store.reject(asset: "new-2", person: p2)
        PeopleClusterer.run(store)
        check("rejected face does not come back", store.faces(of: "new-2").first?.person != p2)
        store.updatePerson(p2) { $0.name = "Test Person" }
        let other = store.faces(of: "p3-0").first!.person!
        store.merge(into: p2, [other])
        check("merge moves the faces", store.faces(of: "p3-5").first?.person == p2 && store.person(other) == nil)
        check("merged person keeps the name", store.person(p2)?.name == "Test Person")
        let hits = PeopleSuggestions.similar(to: p2)
        check("suggestions exclude rejected faces", !hits.contains { $0.face.asset == "new-2" })
    }
    store.reset()

    // 2. The face model on real photos
    guard let model, let dir else { print("SKIP face model (no model given)"); return }
    let compiled = try MLModel.compileModel(at: URL(fileURLWithPath: model))
    let embedder = try FaceEmbedder(compiled: compiled)
    let files = (try FileManager.default.contentsOfDirectory(atPath: dir)).filter { $0.hasSuffix(".jpg") || $0.hasSuffix(".png") }.sorted()
    var vectors: [String: [Float]] = [:]
    for f in files {
        guard let img = loadImage("\(dir)/\(f)") else { continue }
        let found = try VisionAnalyzer.analyze(img, embedder: embedder, clip: nil).faces
        let best = found.filter { $0.embedding != nil }.max { $0.w < $1.w }
        print("faces in \(f): \(found.count), with identity: \(found.filter { $0.embedding != nil }.count)",
              found.map { "q=\($0.quality) w=\($0.w)" })
        if let e = best?.embedding { vectors[f] = e }
    }
    // the faces-only pass (photos analysed before, only the face vectors due) finds the same faces and vectors
    if let first = files.first, let img = loadImage("\(dir)/\(first)"), let a = vectors[first] {
        let only = try VisionAnalyzer.faces(img, embedder: embedder)
        let full = try VisionAnalyzer.analyze(img, embedder: embedder, clip: nil).faces
        check("faces-only pass finds the same faces", only.count == full.count, "\(only.count) vs \(full.count)")
        if let b = only.filter({ $0.embedding != nil }).max(by: { $0.w < $1.w })?.embedding {
            let s = FaceEmbedder.cosine(a, b)
            check("faces-only pass gives the same identity", s >= 0.99, "cos \(s)")
        } else { check("faces-only pass gives an identity vector", false) }
    }
    // same picture shifted and scaled: still the same person
    if let first = files.first, let img = loadImage("\(dir)/\(first)"), let a = vectors[first] {
        let crop = img.cropping(to: CGRect(x: img.width / 12, y: img.height / 14, width: img.width * 10 / 12, height: img.height * 12 / 14))!
        let found = try VisionAnalyzer.analyze(crop, embedder: embedder, clip: nil).faces
        if let b = found.filter({ $0.embedding != nil }).max(by: { $0.w < $1.w })?.embedding {
            let s = FaceEmbedder.cosine(a, b)
            check("same face after crop is the same person", s >= PeopleClusterer.join, "cos \(s)")
        } else { check("face found again after crop", false) }
    }
    let keys = vectors.keys.sorted()
    check("identity vectors for the test faces", keys.count >= 2, "\(keys.count)")
    if keys.count >= 2 {
        let s = FaceEmbedder.cosine(vectors[keys[0]]!, vectors[keys[1]]!)
        check("different people are apart", s < PeopleClusterer.join, "cos \(s)")
    }
}
