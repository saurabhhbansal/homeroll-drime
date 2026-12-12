import Foundation
import os
import CoreGraphics
import ImageIO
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
    /// The face model looked at this face (true even when it found no landmarks to align it), so a face
    /// without a vector is not analyzed again and again. nil: analyzed before the model was there.
    var tried: Bool? = nil

    var usable: Bool { embedding != nil && quality >= 0.45 && w >= 0.035 }
    /// Worth giving to the face model.
    var wantsEmbedding: Bool { quality >= 0.45 }
}

/// Face identity on the iPhone: Vision finds the face and its landmarks, the face is aligned to the standard
/// five-point template (eyes, nose, mouth corners) and SFace (OpenCV Zoo, Apache-2.0) turns it into a 128-d vector.
/// Faces of the same person have vectors pointing the same way (cosine similarity).
final class FaceEmbedder: @unchecked Sendable {
    /// `static let`: created once, thread-safely, on first use. Only the file is looked up here; the model itself
    /// is loaded on the first face (off the main thread – on a CPU-only simulator that takes half a minute).
    static let shared: FaceEmbedder? = {
        #if os(iOS)
        guard let url = Bundle.main.url(forResource: "FaceEmbedding", withExtension: "mlmodelc") else { return nil }
        return FaceEmbedder(lazy: url)
        #else
        return nil
        #endif
    }()

    private let url: URL
    private var model: MLModel?
    private var loadFailed = false
    private let lock = NSLock()
    /// Own lock: asking whether the model works must not wait for a face being embedded (or the model loading).
    private let flagLock = NSLock()
    static let ci = CIContext(options: [.cacheIntermediates: false])
    static let log = Logger(subsystem: "org.homeroll.drime", category: "faces")

    /// Loads the model now (the macOS check wants to know at once whether it works).
    init(compiled url: URL) throws {
        self.url = url
        model = try Self.load(url)
    }

    private init(lazy url: URL) { self.url = url }

    private static func load(_ url: URL) throws -> MLModel {
        let c = MLModelConfiguration()
        c.computeUnits = .all
        return try MLModel(contentsOf: url, configuration: c)
    }

    /// False once the model failed to load: faces are then not analyzed again for it.
    var works: Bool { flagLock.withLock { !loadFailed } }

    /// ArcFace/SFace template for a 112×112 crop (pixels, origin top left).
    static let template: [CGPoint] = [CGPoint(x: 38.2946, y: 51.6963), CGPoint(x: 73.5318, y: 51.5014),
                                      CGPoint(x: 56.0252, y: 71.7366), CGPoint(x: 41.5493, y: 92.3655),
                                      CGPoint(x: 70.7299, y: 92.2041)]

    /// The five points of a face in pixel coordinates of the picture, origin bottom left (Vision and Core Image):
    /// image-left eye, image-right eye, nose tip, image-left and image-right mouth corner.
    static func points(_ f: VNFaceObservation, width: Int, height: Int) -> [CGPoint]? {
        let W = CGFloat(width), H = CGFloat(height), bb = f.boundingBox
        // Landmark points are normalized to the face's bounding box (origin bottom left): map them into the picture
        // ourselves (VNImagePointForFaceLandmarkPoint's formula) – pointsInImage gave rotated, far too small
        // layouts on iOS, so the model saw a single eye instead of a face.
        func img(_ p: CGPoint) -> CGPoint { CGPoint(x: (bb.minX + p.x * bb.width) * W, y: (bb.minY + p.y * bb.height) * H) }
        func centre(_ r: VNFaceLandmarkRegion2D?) -> CGPoint? {
            guard let r, r.pointCount > 0 else { return nil }
            let p = r.normalizedPoints.map(img)
            return CGPoint(x: p.map(\.x).reduce(0, +) / CGFloat(p.count), y: p.map(\.y).reduce(0, +) / CGFloat(p.count))
        }
        // Where the five points sit in a typical frontal face box (from the top): the framing used when the
        // landmarks disagree with the box – the same face always gets the same crop, whatever the picture size
        let fx: [CGFloat] = [0.31, 0.69, 0.50, 0.35, 0.65], fy: [CGFloat] = [0.40, 0.40, 0.60, 0.80, 0.80]
        let template = (0..<5).map { CGPoint(x: (bb.minX + fx[$0] * bb.width) * W, y: (bb.maxY - fy[$0] * bb.height) * H) }
        if let l = f.landmarks,
           let e1 = centre(l.leftPupil) ?? centre(l.leftEye), let e2 = centre(l.rightPupil) ?? centre(l.rightEye),
           let lips = l.outerLips, lips.pointCount >= 2 {
            let mouth = lips.normalizedPoints.map(img)
            if let m1 = mouth.min(by: { $0.x < $1.x }), let m2 = mouth.max(by: { $0.x < $1.x }),
               let n = l.noseCrest.flatMap({ r in r.normalizedPoints.map(img).min(by: { $0.y < $1.y }) }) ?? centre(l.nose) {
                let eyes = [e1, e2].sorted { $0.x < $1.x }
                let pts = [eyes[0], eyes[1], n, m1, m2]
                let box = CGRect(x: bb.minX * W, y: bb.minY * H, width: bb.width * W, height: bb.height * H)
                // landmarks refine the framing only when every point is close to where the box expects it
                let close = zip(pts, template).allSatisfy { hypot($0.x - $1.x, $0.y - $1.y) < box.width * 0.18 }
                if close, plausible(pts, box: box) { return pts }
            }
        }
        return template
    }

    /// Eyes a sensible distance apart, above the nose and the mouth, everything near the face box.
    static func plausible(_ p: [CGPoint], box: CGRect) -> Bool {
        let eyeDist = hypot(p[1].x - p[0].x, p[1].y - p[0].y)
        guard eyeDist > box.width * 0.2, eyeDist < box.width * 0.8 else { return false }
        let eyeY = (p[0].y + p[1].y) / 2, mouthY = (p[3].y + p[4].y) / 2
        guard eyeY > p[2].y, p[2].y > mouthY else { return false }   // y grows upwards
        let near = box.insetBy(dx: -box.width * 0.3, dy: -box.height * 0.3)
        return p.allSatisfy { near.contains($0) }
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
        let out: MLFeatureProvider? = lock.withLock {
            if model == nil, works {
                do { model = try Self.load(url) } catch {
                    Self.log.error("face model failed to load: \(error.localizedDescription, privacy: .public)")
                    flagLock.withLock { loadFailed = true }
                }
            }
            guard let model else { return nil }
            guard let constraint = model.modelDescription.inputDescriptionsByName["face"]?.imageConstraint else {
                Self.log.error("face model has no image input named face: \(model.modelDescription.inputDescriptionsByName.keys.joined(separator: ","), privacy: .public)")
                return nil
            }
            do {
                let input = try MLFeatureValue(cgImage: face, constraint: constraint, options: nil)
                return try model.prediction(from: MLDictionaryFeatureProvider(dictionary: ["face": input]))
            } catch {
                Self.log.error("face embedding failed: \(error.localizedDescription, privacy: .public)")
                return nil
            }
        }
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
            if let embedder, f.wantsEmbedding {
                if let p = points(o, width: W, height: H), let crop = aligned(ciImage, points: p) {
                    f.embedding = embedder.embed(crop)
                    #if DEBUG && targetEnvironment(simulator)
                    debugDump(crop)   // the smoke test prints these: what the model really sees
                    #endif
                }
                f.tried = embedder.works ? true : nil
            }
            out.append(f)
        }
        return out
    }

    #if DEBUG && targetEnvironment(simulator)
    nonisolated(unsafe) private static var dumped = 0
    private static func debugDump(_ img: CGImage) {
        guard dumped < 8 else { return }
        dumped += 1
        try? FileManager.default.createDirectory(atPath: "/tmp/hr-shots", withIntermediateDirectories: true)
        let url = URL(fileURLWithPath: "/tmp/hr-shots/face-crop-\(dumped).png")
        guard let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
        CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
    }
    #endif

    static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var s: Float = 0
        for i in 0..<min(a.count, b.count) { s += a[i] * b[i] }
        return s
    }
}
