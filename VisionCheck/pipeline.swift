// Pipeline checks without models: search scoring over the stored picture vectors, faces kept across a new analysis,
// people counted from the photos still in the library, short words in Live Text.
import Foundation

func pipelineChecks() {
    // 1. Sentence search: Accelerate scores = the plain dot product of the stored 8-bit vectors
    let store = VisionStore.shared
    store.reset()
    var rng = SystemRandomNumberGenerator()
    func unit(_ n: Int) -> [Float] { PeopleClusterer.normalized((0..<n).map { _ in Float.random(in: -1...1, using: &rng) }) }
    let dim = 512, rows = 1100   // more than two blocks
    var stored: [String: [Float]] = [:]
    for i in 0..<rows {
        let packed = CLIPEncoder.pack(unit(dim))
        store.putCLIP("photo-\(i)", packed)
        stored["photo-\(i)"] = CLIPEncoder.unpack(packed)
    }
    let query = unit(dim)
    let scores = store.clipScores(query)
    var worst: Float = 0
    for (id, s) in scores {
        let ref = zip(stored[id]!, query).reduce(Float(0)) { $0 + $1.0 * $1.1 }
        worst = max(worst, abs(ref - s))
    }
    check("clip scores (Accelerate) match the dot product", scores.count == rows && worst < 1e-4, "\(scores.count) rows, max error \(worst)")
    store.reset()
    check("clip scores empty after reset", store.clipScores(query).isEmpty)

    // 2. Faces: a new analysis of a photo keeps who the face is (by place), and its vector if the model missed it
    let faces = FaceStore.shared
    faces.reset()
    let e = unit(128)
    faces.put(asset: "a", [DetectedFace(x: 0.30, y: 0.20, w: 0.20, h: 0.25, quality: 0.9, embedding: e, tried: true),
                           DetectedFace(x: 0.70, y: 0.20, w: 0.10, h: 0.12, quality: 0.9, embedding: unit(128), tried: true)])
    let p = faces.createPerson("Kept")
    faces.update(faces.faces(of: "a").filter { $0.face.x < 0.5 }.map { f -> FaceRecord in var f = f; f.person = p.id; return f })
    // analyzed again: the faces come in the other order, slightly moved, the first without a vector this time
    faces.put(asset: "a", [DetectedFace(x: 0.71, y: 0.21, w: 0.10, h: 0.12, quality: 0.9, embedding: unit(128), tried: true),
                           DetectedFace(x: 0.31, y: 0.21, w: 0.20, h: 0.24, quality: 0.9, embedding: nil, tried: true)])
    let again = faces.faces(of: "a")
    let big = again.first { $0.face.x < 0.5 }, small = again.first { $0.face.x > 0.5 }
    check("new analysis keeps the person of the face at the same place", big?.person == p.id && small?.person == nil,
          "\(again.map { "\($0.id)→\($0.person ?? "-")" })")
    check("new analysis keeps the vector the model missed", big?.face.embedding == e)

    // a face the model tried without result is not due again; one from before the model is
    faces.put(asset: "b", [DetectedFace(x: 0.4, y: 0.4, w: 0.2, h: 0.2, quality: 0.9, embedding: nil, tried: true)])
    faces.put(asset: "c", [DetectedFace(x: 0.4, y: 0.4, w: 0.2, h: 0.2, quality: 0.9, embedding: nil)])
    check("face tried by the model is not analyzed again", !faces.needsEmbedding("b"))
    check("face from before the model is analyzed again", faces.needsEmbedding("c"))

    // 3. People count only the photos still in the library
    for i in 0..<3 {
        faces.put(asset: "q\(i)", [DetectedFace(x: 0.3, y: 0.3, w: 0.2, h: 0.2, quality: 0.9, embedding: unit(128), tried: true)])
    }
    let q = faces.createPerson()
    faces.update((0..<3).flatMap { faces.faces(of: "q\($0)") }.map { f -> FaceRecord in var f = f; f.person = q.id; return f })
    check("person with three photos is shown", faces.shown(withHidden: false).contains { $0.id == q.id })
    let library: Set<String> = ["q0", "q1", "a"]   // q2 deleted
    check("deleted photo does not count", faces.count(of: q.id, visible: library) == 2
          && !faces.shown(withHidden: false, visible: library).contains { $0.id == q.id })
    check("named person stays with fewer photos", faces.shown(withHidden: false, visible: library).contains { $0.id == p.id })
    let counts = faces.photoCounts(visible: library)
    check("photo counts in one pass", counts[q.id] == 2 && counts[p.id] == 1 && faces.photoCounts()[q.id] == 3, "\(counts)")
    check("people in a photo by the library's counts", faces.people(in: "q0").map(\.id) == [q.id]
          && faces.people(in: "q0", counts: counts).isEmpty)
    check("cover face from a photo in the library", faces.coverFace(q.id, visible: library).map { library.contains($0.asset) } ?? false)
    faces.reset()

    // 4. Live Text: one or two letters only at the start of a word
    check("short word at a word start", SearchText.textContains("banana split", "sp") && SearchText.textContains("total 12", "12"))
    check("short word inside a word does not match", !SearchText.textContains("banana", "an") && !SearchText.textContains("banana", "a"))
    check("longer words match anywhere", SearchText.textContains("grand total", "otal"))
}
