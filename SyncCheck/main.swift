// Live check of the analysis copy in Drime (AnalysisFile: the app's own code) against a real account.
// Synthetic data only; everything is written inside a temporary folder that is moved to the Drime trash at the end.
// Prints counts, sizes and yes/no results only.
import Foundation

let api = DrimeAPI.shared
guard let token = ProcessInfo.processInfo.environment["DRIME_TOKEN"], !token.isEmpty else {
    print("CHECK token: missing"); exit(1)
}
api.useToken(token)
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("CHECK \(name): \(ok ? "ok" : "FAILED")\(detail.isEmpty ? "" : " – \(detail)")")
    if !ok { failures += 1 }
}
func hex(_ n: Int) -> String { (0..<64).map { i in String("0123456789abcdef".randomElement()!) }.joined() + "" }
func unit(_ n: Int) -> [Float] { PeopleClusterer.normalized((0..<n).map { _ in Float.random(in: -1...1) }) }
func dot(_ a: [Float], _ b: [Float]) -> Float { zip(a, b).reduce(0) { $0 + $1.0 * $1.1 } }

/// A library of `n` photos: labels and text for all, a face on every third, a picture vector for all.
func library(_ n: Int, people: [PersonRecord]) -> (AnalysisFile.File, [String: [Float]], [String: [Float]]) {
    var f = AnalysisFile.File(version: 1, items: [:], faces: [:], people: people, clip: [:])
    var faceVec: [String: [Float]] = [:], clipVec: [String: [Float]] = [:]
    let words = ["beach", "dog", "food", "sky", "tree", "car", "document", "people", "sunset_sunrise", "mountain"]
    for i in 0..<n {
        let sha = hex(i)
        var a = ContentAnalysis()
        a.labels = [words[i % words.count]: 0.8, words[(i + 3) % words.count]: 0.4]
        if i % 5 == 0 { a.text = "Line \(i)\nGrand Total 224.70" }
        a.categories = i % 50 == 0 ? ["Belege"] : []
        a.faces = i % 3 == 0 ? 1 : 0
        f.items[sha] = a
        if i % 3 == 0 {
            let e = unit(128); faceVec[sha] = e
            f.faces?[sha] = [AnalysisFile.SyncFace(x: 0.3, y: 0.2, w: 0.2, h: 0.25, q: 0.9, e: AnalysisFile.pack(e),
                                                   p: people[i % people.count].id, m: i % 30 == 0 ? true : nil, r: nil)]
        }
        let c = unit(512); clipVec[sha] = c
        f.clip?[sha] = CLIPEncoder.pack(c).base64EncodedString()
    }
    return (f, faceVec, clipVec)
}

var folder: DrimeEntry?
do {
    let people = (0..<12).map { i in PersonRecord(id: "person-\(UUID().uuidString.lowercased())", name: i < 4 ? "Test Person \(i)" : "") }
    let ts = Int(Date().timeIntervalSince1970)
    let dir = try await api.createFolder("HomeRoll Drime live check sync \(ts)", in: nil)
    folder = dir
    check("create temp folder", dir.isFolder)

    // 1. A library the size of the account's (7 365 files) – what the app uploads after the first night
    var t0 = Date()
    let (lib, faceVec, clipVec) = library(7_365, people: people)
    let packed = try AnalysisFile.encode(lib)
    print("INFO 7 365 photos: \(packed.count / 1024) KB compressed (encode \(Int(Date().timeIntervalSince(t0) * 1000)) ms)")
    t0 = Date()
    let first = try await AnalysisFile.upload(packed, to: dir, replacing: [])
    print("INFO upload \(Int(Date().timeIntervalSince(t0) * 1000)) ms via \(packed.count >= Int(DrimeAPI.multipartCutoff) ? "multipart" : "direct") upload")
    var copies = try await AnalysisFile.copies(in: dir)
    check("copy found by name", copies.count == 1 && copies.first?.id == first.id, "\(copies.count)")
    t0 = Date()
    let back = try await AnalysisFile.download(copies[0])
    print("INFO download + decode \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
    check("all photos back", back.items.count == lib.items.count, "\(back.items.count)")
    check("labels and text intact", back.items.allSatisfy { lib.items[$0.key] == $0.value })
    check("people and names intact", Set((back.people ?? []).map(\.id)) == Set(people.map(\.id))
          && (back.people ?? []).filter { !$0.name.isEmpty }.count == 4)
    var faceCos: Float = 1, faceN = 0
    for (sha, fs) in back.faces ?? [:] {
        guard let e = fs.first?.e.flatMap(AnalysisFile.unpack), let o = faceVec[sha] else { continue }
        faceCos = min(faceCos, dot(e, o)); faceN += 1
    }
    check("face vectors survive (8-bit)", faceN == faceVec.count && faceCos > 0.99, "\(faceN) faces, worst cosine \(faceCos)")
    check("face assignments survive", (back.faces ?? [:]).values.allSatisfy { $0.first?.p != nil })
    var clipCos: Float = 1, clipN = 0
    for (sha, b64) in back.clip ?? [:] {
        guard let d = Data(base64Encoded: b64), let v = CLIPEncoder.unpack(d), let o = clipVec[sha] else { continue }
        clipCos = min(clipCos, dot(PeopleClusterer.normalized(v), o)); clipN += 1
    }
    check("picture vectors survive (8-bit)", clipN == clipVec.count && clipCos > 0.99, "\(clipN) vectors, worst cosine \(clipCos)")

    // 2. The next upload replaces it (one copy in the folder; the old one goes to the trash)
    var lib2 = back
    lib2.items[hex(0)] = ContentAnalysis()
    lib2.people?[0].name = "Renamed"
    let second = try await AnalysisFile.upload(try AnalysisFile.encode(lib2), to: dir, replacing: copies)
    copies = try await AnalysisFile.copies(in: dir)
    check("one copy after replacing", copies.count == 1 && copies.first?.id == second.id, "\(copies.count) copies")
    let back2 = try await AnalysisFile.download(copies[0])
    check("newest copy is read", back2.items.count == lib.items.count + 1 && back2.people?.contains { $0.name == "Renamed" } == true)

    // 3. A big library (30 000 photos) goes through the multipart upload
    t0 = Date()
    let (big, _, _) = library(30_000, people: people)
    let bigPacked = try AnalysisFile.encode(big)
    let third = try await AnalysisFile.upload(bigPacked, to: dir, replacing: copies)
    print("INFO 30 000 photos: \(bigPacked.count / 1024) KB, \(bigPacked.count >= Int(DrimeAPI.multipartCutoff) ? "multipart" : "direct"), \(Int(Date().timeIntervalSince(t0))) s incl. encode")
    copies = try await AnalysisFile.copies(in: dir)
    let back3 = try await AnalysisFile.download(copies[0])
    check("big copy round trip", copies.count == 1 && copies[0].id == third.id && back3.items.count == 30_000, "\(back3.items.count)")

    try await api.trash([dir.id])
    folder = nil
    check("temp folder moved to trash", true)
} catch {
    check("run", false, "\(error.localizedDescription)")
    if let f = folder { try? await api.trash([f.id]); print("INFO temp folder moved to trash after the error") }
}
print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
exit(failures == 0 ? 0 : 1)
/// Same as Shared/AppGroup.swift (the app's version), kept here so the check builds without the app group code.
func safeFilename(_ raw: String, fallback: String = "file") -> String {
    let bad = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\"/\\:"))
    var s = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !bad.contains($0) })).trimmingCharacters(in: .whitespaces)
    while s.hasPrefix(".") { s.removeFirst() }
    return s.isEmpty ? fallback : String(s.prefix(200))
}
