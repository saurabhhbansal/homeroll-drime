// Natural-language search checks: the tokenizer against OpenAI's reference IDs, and MobileCLIP on sample pictures.
import Foundation
import CoreML

func clipChecks(merges: String, image: String?, text: String?, pictures dir: String?) throws {
    let tok = try CLIPTokenizer(merges: URL(fileURLWithPath: merges))
    let expected: [(String, [Int32])] = [
        ("a photo of a dog", [49406, 320, 1125, 539, 320, 1929, 49407]),
        ("Sunset at the beach!", [49406, 3424, 536, 518, 2117, 256, 49407]),
        ("my daughter's 3rd birthday cake", [49406, 607, 3944, 568, 274, 1973, 1166, 2972, 49407]),
        ("Café in Zürich", [49406, 15304, 530, 89, 6522, 4021, 49407]),
        ("मंदिर", [49406, 26774, 30833, 29552, 26721, 19052, 49407]),
    ]
    for (s, ids) in expected {
        let got = tok.encode(s)
        check("tokenizer: \(s)", Array(got.prefix(ids.count)) == ids && got.count == 77 && got[ids.count] == 0,
              "\(got.prefix(ids.count + 1))")
    }

    guard let image, let text, let dir else { print("SKIP MobileCLIP (no models given)"); return }
    let enc = CLIPEncoder(image: try MLModel.compileModel(at: URL(fileURLWithPath: image)),
                          text: try MLModel.compileModel(at: URL(fileURLWithPath: text)),
                          merges: URL(fileURLWithPath: merges))
    let pictures: [(file: String, query: String)] = [("fruits.jpg", "fruit"), ("baboon.jpg", "a monkey"),
                                                     ("building.jpg", "a building"), ("messi5.jpg", "football player"),
                                                     ("aero3.jpg", "an airplane")]
    var vecs: [String: [Float]] = [:]
    for p in pictures {
        guard let img = loadImage("\(dir)/\(p.file)"), let v = enc.embed(image: img) else { check("picture vector \(p.file)", false); continue }
        vecs[p.file] = CLIPEncoder.unpack(CLIPEncoder.pack(v))   // as stored
    }
    check("picture vectors", vecs.count == pictures.count, "\(vecs.count)")
    var right = 0
    for p in pictures {
        guard let q = enc.embed(text: "a photo of " + p.query) else { check("text vector \(p.query)", false); continue }
        let sims = pictures.map { ($0.file, vecs[$0.file].map { v in zip(q, v).reduce(0) { $0 + $1.0 * $1.1 } } ?? -1) }
        let best = sims.max { $0.1 < $1.1 }!
        print("query '\(p.query)':", sims.map { "\($0.0)=\(String(format: "%.3f", $0.1))" }.joined(separator: " "))
        if best.0 == p.file { right += 1 }
        check("'\(p.query)' finds \(p.file) above the minimum", (sims.first { $0.0 == p.file }?.1 ?? 0) >= CLIPEncoder.minimum)
    }
    check("zero-shot: each query finds its picture", right == pictures.count, "\(right)/\(pictures.count)")
}
