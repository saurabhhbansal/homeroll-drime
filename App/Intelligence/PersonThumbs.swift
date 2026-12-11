import UIKit

/// The round picture of a person: their face cut from the photo's preview, with some room around it like Photos.
@MainActor
enum PersonThumbs {
    private static var cache: [String: Data] = [:]

    static func forget(_ person: String) {
        cache = cache.filter { !$0.key.hasPrefix(person + "|") }
        NotificationCenter.default.post(name: .personThumbChanged, object: person)
    }

    static func jpeg(_ person: String) async -> Data? {
        guard let f = FaceStore.shared.coverFace(person) else { return nil }
        let key = "\(person)|\(f.id)"
        if let d = cache[key] { return d }
        guard let img = await MediaSource.shared.image(f.asset, .preview), let cg = img.cgImage else { return nil }
        // the preview may still carry an orientation: crop in its upright form
        let upright = VisionAnalyzer.upright(cg, VisionIndexer.orientation(img.imageOrientation))
        let W = CGFloat(upright.width), H = CGFloat(upright.height)
        let box = CGRect(x: CGFloat(f.face.x) * W, y: CGFloat(f.face.y) * H, width: CGFloat(f.face.w) * W, height: CGFloat(f.face.h) * H)
        let side = max(box.width, box.height) * 1.7
        let square = CGRect(x: box.midX - side / 2, y: box.midY - side / 2 - box.height * 0.05, width: side, height: side)
            .intersection(CGRect(x: 0, y: 0, width: W, height: H)).integral
        guard let crop = upright.cropping(to: square) else { return nil }
        let edge: CGFloat = 320
        let out = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge)).image { _ in
            UIImage(cgImage: crop).draw(in: CGRect(x: 0, y: 0, width: edge, height: edge))
        }
        let d = out.jpegData(compressionQuality: 0.85)
        if let d { cache[key] = d }
        return d
    }
}
