import UIKit

/// The round picture of a person: their face cut from the photo's preview, with some room around it like Photos.
@MainActor
enum PersonThumbs {
    private static var cache: [String: Data] = [:]

    static func forget(_ person: String) {
        cache = cache.filter { !$0.key.hasPrefix(person + "|") }
        NotificationCenter.default.post(name: .personThumbChanged, object: person)
    }

    /// `visible`: the photos still in the library (a deleted photo's face is not shown).
    static func jpeg(_ person: String, visible: Set<String>? = nil) async -> Data? {
        // the linked contact's photo, when chosen as the person's picture (and Contacts may be read)
        if ContactLinks.usesPhoto(person), let contact = ContactLinks.contact(for: person) {
            let key = "\(person)|contact"
            if let d = cache[key] { return d }
            if let d = await ContactSearch.photo(contact) { cache[key] = d; return d }
        }
        guard let f = FaceStore.shared.coverFace(person, visible: visible) ?? FaceStore.shared.coverFace(person) else { return nil }
        let key = "\(person)|\(f.id)"
        if let d = cache[key] { return d }
        guard let img = await MediaSource.shared.image(f.asset, .preview), let cg = img.cgImage else { return nil }
        // Face boxes are normalized to the upright picture (origin top left). The preview may still carry an
        // orientation (its pixels stored turned): crop in its upright form.
        let orientation = VisionIndexer.orientation(img.imageOrientation)
        let face = f.face
        let d = await Task.detached(priority: .userInitiated) { () -> Data? in
            let upright = VisionAnalyzer.upright(cg, orientation)
            guard let square = PersonThumbs.square(face, width: upright.width, height: upright.height),
                  let crop = upright.cropping(to: square) else { return nil }
            let edge: CGFloat = 320
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            let out = UIGraphicsImageRenderer(size: CGSize(width: edge, height: edge), format: format).image { _ in
                UIImage(cgImage: crop).draw(in: CGRect(x: 0, y: 0, width: edge, height: edge))
            }
            return out.jpegData(compressionQuality: 0.85)
        }.value
        if let d { cache[key] = d }
        return d
    }

    /// A square around the face with room like Photos (pixels, origin top left), moved – not cut – at the picture's
    /// edges so the face is never stretched; smaller only when the picture itself is smaller.
    nonisolated static func square(_ f: DetectedFace, width: Int, height: Int) -> CGRect? {
        let W = CGFloat(width), H = CGFloat(height)
        guard W > 0, H > 0 else { return nil }
        let box = CGRect(x: CGFloat(f.x) * W, y: CGFloat(f.y) * H, width: CGFloat(f.w) * W, height: CGFloat(f.h) * H)
        let side = min(max(box.width, box.height) * 1.7, W, H)
        guard side >= 8 else { return nil }
        let x = min(max(0, box.midX - side / 2), W - side)
        let y = min(max(0, box.midY - side / 2 - box.height * 0.05), H - side)
        return CGRect(x: x, y: y, width: side, height: side).integral.intersection(CGRect(x: 0, y: 0, width: W, height: H))
    }
}
