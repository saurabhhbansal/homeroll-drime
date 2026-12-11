import Foundation
import CoreGraphics
import CoreImage
import CoreML
import Vision

/// A face found in a photo. Coordinates are normalized to the upright picture, origin top left.
struct DetectedFace: Codable, Sendable, Equatable {
    var x: Float, y: Float, w: Float, h: Float
    /// Face-detector confidence and how frontal the face is (1 = straight at the camera).
    var quality: Float
    /// 128 numbers describing who it is (L2-normalized); nil when the face model is not available.
    var embedding: [Float]?

    var usable: Bool { embedding != nil && quality >= 0.45 && w >= 0.035 }
}

/// Face identity on the iPhone: Vision finds the face and its landmarks, the face is aligned to the standard
/// five-point template (eyes, nose, mouth corners) and SFace (OpenCV Zoo, Apache-2.0) turns it into a 128-d vector.
/// Faces of the same person have vectors pointing the same way (cosine similarity).
final class FaceEmbedder: @unchecked Sendable {
    nonisolated(unsafe) static var shared: FaceEmbedder? = {
        #if os(iOS)
        guard let url = Bundle.main.url(forResource: "FaceEmbedding", withExtension: "mlmodelc") else { return nil }
        return try? FaceEmbedder(compiled: url)
        #else
        return nil
        #endif
    }()

    private let model: MLModel
    private let lock = NSLock()
    static let ci = CIContext(options: [.cacheIntermediates: false])

    init(compiled url: URL) throws {
        let c = MLModelConfiguration()
        c.computeUnits = .all
        model = try MLModel(contentsOf: url, configuration: c)
    }

    /// ArcFace/SFace template for a 112×112 crop (pixels, origin top left).
    static let template: [CGPoint] = [CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
                                      CGPoint(x: 56.0252, y: 71.7366), CGPoint(x: 41.5493, y: 92.3655),
                                      CGPoint(x: 70.7299, y: 92.2041)]

    /// The five points of a face in pixel coordinates of the picture, origin bottom left (Vision and Core Image):
    /// image-left eye, image-right eye, nose tip, image-left and image-right mouth corner.
    static func points(_ f: VNFaceObservation, width: Int, height: Int) -> [CGPoint]? {
        guard let l = f.landmarks else { return nil }
        let size = CGSize(width: width, height: height)
        func centre(_ r: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let r, r.pointCount > 0 else { return nil }
            let p = r.pointsInImage(imageSize: size)
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        guard let e1 = centre(l.leftPupil) ?? centre(l.leftEye), let e2 = centre(l.rightPupil) ?? centre(l.rightEye),
              let lips = l.outerLips, lips.pointCount >= 2 else { return nil }
        let mouth = lips.pointsInImage(imageSize: size)
        guard let m1 = mouth.min(by: { $0.x < $1.x }), let m2 = mouth.max(by: { $0.x < $1.x }) else { return nil }
        // nose tip: the lowest point of the nose crest (Vision's y grows upwards), else the nose outline's centre
        let nose = l.noseCrest.flatMap { r in r.pointsInImage(imageSize: size).min(by: { $0.y < $1.y }) } ?? centre(l.nose)
        guard let n = nose else { return nil }
        let eyes = [e1, e2].sorted { $0.x < $1.x }
        return [eyes[0], eyes[1], n, m1, m2]
    }

    /// Least-squares similarity transform (scale, rotation, shift) taking `src` onto `dst`.
    static func similarity(_ src: [CGPoint], _ dst: [CGPoint]) -> CGAffineTransform {
        let n = CGFloat(src.count)
        let ms = CGPoint(x: src.map(\.x).reduce(0, +) / n, y: src.map(\.y).reduce(0, +) / n)
        let md = CGPoint(x: dst.map(\.x).reduce(0, +) / n, y: dst.map(\.y).reduce(0, +) / n)
        var dot: CGFloat = 0, cross: CGFloat = 0, norm: CGFloat = 0
        for (s, d) in zip(src, dst) {
            let sx = s.x - ms.x, sy = s.y - ms.y, dx = d.x - md.x, dy = d.y - md.y
            dot += sx * dx + sy * dy; cross += sx * dy - sy * dx; norm += sx * sx + sy * sy
        }
        guard norm > 0 else { return .identity }
        let a = dot / norm, b = cross / norm
        return CGAffineTransform(a: a, b: b, c: -b, d: a, tx: md.x - (a * ms.x - b * ms.y), ty: md.y - (b * ms.x + a * ms.y))
    }

    /// The face cut out and aligned like the model was trained on (112×112).
    static func aligned(_ image: CIImage, points: [CGPoint]) -> CGImage? {
        // template is top-left based; Core Image works bottom-left
        let dst = template.map { CGPoint(x: $0.x, y: 112 - $0.y) }
        let t = similarity(points, dst)
        let out = image.transformed(by: t).cropped(to: CGRect(x: 0, y: 0, width: 112, height: 112))
        return ci.createCGImage(out, from: CGRect(x: 0, y: 0, width: 112, height: 112),
                                format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
    }

    func embed(_ face: CGImage) -> [Float]? {
        guard let constraint = model.modelDescription.inputDescriptionsByName["face"]?.imageConstraint,
              let input = try? MLFeatureValue(cgImage: face, constraint: constraint, options: nil),
              let provider = try? MLDictionaryFeatureProvider(dictionary: ["face": input]) else { return nil }
        let out: MLFeatureProvider? = lock.withLock { try? model.prediction(from: provider) }
        guard let arr = out?.featureValue(for: "embedding")?.multiArrayValue, arr.count >= 64 else { return nil }
        var v = (0..<arr.count).map { arr[$0].floatValue }
        let len = sqrt(v.reduce(0) { $0 + $1 * $1 })
        guard len > 0, len.isFinite else { return nil }
        for i in v.indices { v[i] /= len }
        return v
    }

    /// Faces of one picture (upright CGImage) with their identity vectors.
    static func faces(_ observations: [VNFaceObservation], in image: CGImage, embedder: FaceEmbedder?) -> [DetectedFace] {
        let W = image.width, H = image.height
        let ciImage = CIImage(cgImage: image)
        var out: [DetectedFace] = []
        for o in observations where o.confidence >= 0.5 {
            let b = o.boundingBox
            guard b.width >= 0.02 else { continue }
            // frontal faces cluster best; strong profiles are kept (counted) but not used for identity
            // Vision reports yaw in 45° steps: 0 and ±45° are fine for identity, ±90° (profile) is not;
            // roll is undone by the alignment
            let yaw = abs(o.yaw?.floatValue ?? 0)
            let frontal: Float = yaw > 1.2 ? 0.3 : (yaw > 0.5 ? 0.85 : 1)
            var f = DetectedFace(x: Float(b.minX), y: Float(1 - b.maxY), w: Float(b.width), h: Float(b.height),
                                 quality: (o.confidence * frontal * 1000).rounded() / 1000, embedding: nil)
            if let embedder, f.quality >= 0.45, let p = points(o, width: W, height: H), let crop = aligned(ciImage, points: p) {
                f.embedding = embedder.embed(crop)
            }
            out.append(f)
        }
        return out
    }

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }
}
