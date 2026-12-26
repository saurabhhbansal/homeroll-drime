import CoreGraphics
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// The pictures of finished AI edits. Photos keeps the unedited photo, the settings (`EditState.patches`) and the result;
/// these files let the editor go on from the unedited photo later. Without a file (new iPhone) the finished photo is
/// simply taken as it is, see `PhotoEdits`.
enum AIPatchStore {
    nonisolated(unsafe) static var folder = URL.applicationSupportDirectory.appending(path: "Drime/ai-edits", directoryHint: .isDirectory)
    nonisolated(unsafe) private static let decoded = { let c = NSCache<NSString, CGImage>(); c.countLimit = 6; return c }()

    /// Only names this app gives: the settings could come from anywhere.
    private static func file(_ id: String) -> URL? {
        UUID(uuidString: id) == nil ? nil : folder.appending(path: id + ".jpg", directoryHint: .notDirectory)
    }
    static func save(_ jpeg: Data) throws -> String {
        let id = UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try jpeg.write(to: file(id)!, options: .atomic)
        return id
    }
    static func has(_ patches: [AIPatch]?) -> Bool {
        (patches ?? []).allSatisfy { file($0.id).map { FileManager.default.fileExists(atPath: $0.path) } ?? false }
    }
    static func picture(_ id: String) -> CGImage? {
        if let c = decoded.object(forKey: id as NSString) { return c }
        guard let f = file(id), let s = CGImageSourceCreateWithURL(f as CFURL, nil),
              let c = CGImageSourceCreateImageAtIndex(s, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else { return nil }
        decoded.setObject(c, forKey: id as NSString)
        return c
    }
    /// Edits that were thrown away before they were saved
    static func delete(_ ids: some Sequence<String>) {
        for id in ids { if let f = file(id) { try? FileManager.default.removeItem(at: f) }; decoded.removeObject(forKey: id as NSString) }
    }
}

/// Fills holes in a small map from what is around them, smoothly (pull-push): halved until nothing is missing, then back up.
enum HoleFill {
    /// weights: 1 = known, 0 = missing
    static func spread(_ v: [Float], _ a: [Float], _ w: Int, _ h: Int) -> [Float] {
        guard w > 1 || h > 1, a.contains(where: { $0 < 1 }) else { return v }
        let W = (w + 1) / 2, H = (h + 1) / 2
        var sum = [Float](repeating: 0, count: W * H), weight = sum
        for y in 0..<h { for x in 0..<w { let i = y * w + x, j = y / 2 * W + x / 2; sum[j] += v[i] * a[i]; weight[j] += a[i] } }
        for j in sum.indices { if weight[j] > 0 { sum[j] /= weight[j] }; weight[j] = min(1, weight[j]) }
        let c = spread(sum, weight, W, H)
        var out = v
        for y in 0..<h { for x in 0..<w {
            let i = y * w + x
            if a[i] < 1 { out[i] = v[i] * a[i] + at(c, W, H, (Float(x) + 0.5) / 2 - 0.5, (Float(y) + 0.5) / 2 - 0.5) * (1 - a[i]) }
        } }
        return out
    }
    /// Between four points
    static func at(_ v: [Float], _ w: Int, _ h: Int, _ x: Float, _ y: Float) -> Float {
        let x = min(max(0, x), Float(w - 1)), y = min(max(0, y), Float(h - 1))
        let x0 = Int(x), y0 = Int(y), x1 = min(w - 1, x0 + 1), y1 = min(h - 1, y0 + 1), fx = x - Float(x0), fy = y - Float(y0)
        let top = v[y0 * w + x0] * (1 - fx) + v[y0 * w + x1] * fx, low = v[y1 * w + x0] * (1 - fx) + v[y1 * w + x1] * fx
        return top * (1 - fy) + low * fy
    }
}

/// What was marked, as a picture.
enum AIMask {
    /// The mask's values, the top row first
    static func bytes(_ m: CGImage) -> [UInt8]? {
        let w = m.width, h = m.height
        var px = [UInt8](repeating: 0, count: w * h)
        let ok = px.withUnsafeMutableBytes { b -> Bool in
            guard let c = CGContext(data: b.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                    space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            c.draw(m, in: CGRect(x: 0, y: 0, width: w, height: h)); return true
        }
        return ok ? px : nil
    }
    /// rect: the part of the photo to show, in its pixels (y runs down). grow: pixels of the result added all around.
    private static func draw(_ strokes: [CleanStroke], photo: CGSize, rect: CGRect, size: CGSize, grow: CGFloat, in c: CGContext) {
        let kx = size.width / rect.width, ky = size.height / rect.height
        c.setLineCap(.round); c.setLineJoin(.round)
        for s in strokes {
            guard let first = s.points.first else { continue }
            func at(_ p: CGPoint) -> CGPoint {
                CGPoint(x: (p.x * photo.width - rect.minX) * kx, y: size.height - (p.y * photo.height - rect.minY) * ky)
            }
            let path = CGMutablePath()
            path.move(to: at(first))
            if s.points.count == 1 { path.addLine(to: at(first)) }      // a dot
            for p in s.points.dropFirst() { path.addLine(to: at(p)) }
            if s.filled == true { path.closeSubpath(); c.addPath(path); c.fillPath() }
            c.setLineWidth(CGFloat(s.width) * photo.width * kx + 2 * grow)
            c.addPath(path); c.strokePath()
        }
    }
    /// White on black
    static func gray(_ strokes: [CleanStroke], photo: CGSize, rect: CGRect, width: Int, height: Int, grow: CGFloat = 0) -> CGImage? {
        guard width > 0, height > 0, rect.width > 0, rect.height > 0,
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(),
                                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return nil }
        let size = CGSize(width: width, height: height)
        c.setFillColor(gray: 0, alpha: 1); c.fill(CGRect(origin: .zero, size: size))
        c.setFillColor(gray: 1, alpha: 1); c.setStrokeColor(gray: 1, alpha: 1)
        draw(strokes, photo: photo, rect: rect, size: size, grow: grow, in: c)
        return c.makeImage()
    }
    /// White and see-through where the photo may change, black and solid elsewhere: right for servers that go by the brightness as well as
    /// for those that go by the transparency. The colours under see-through pixels must survive, so nothing is multiplied with alpha.
    static func both(_ gray: CGImage) -> CGImage? {
        guard let v = bytes(gray), let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
        var px = [UInt8](repeating: 0, count: v.count * 4)
        for i in v.indices { px[i * 4] = v[i]; px[i * 4 + 1] = v[i]; px[i * 4 + 2] = v[i]; px[i * 4 + 3] = 255 - v[i] }
        return CGDataProvider(data: Data(px) as CFData).flatMap {
            CGImage(width: gray.width, height: gray.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: gray.width * 4, space: space,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: $0, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        }
    }
    /// White, see-through where it is marked (OpenAI)
    static func hole(_ strokes: [CleanStroke], photo: CGSize, rect: CGRect, width: Int, height: Int) -> CGImage? {
        guard width > 0, height > 0, rect.width > 0, rect.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let c = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let size = CGSize(width: width, height: height)
        c.setFillColor(red: 1, green: 1, blue: 1, alpha: 1); c.fill(CGRect(origin: .zero, size: size))
        c.setBlendMode(.clear)
        draw(strokes, photo: photo, rect: rect, size: size, grow: 0, in: c)
        return c.makeImage()
    }
}

/// One edit on its way: the request for each model that may make it, and what is needed to put the answer into the photo.
struct AIJob: @unchecked Sendable {
    var models: [String] = []
    var call: @Sendable (String) throws -> AICall = { _ in throw EditError.render }
    /// The same with only what OpenAI itself knows (`AIEdit.triesPlain`)
    var plain: (@Sendable (String) throws -> AICall)?
    /// The answer must have the shape that was asked for: who works behind this service is not known.
    var strict = false
    let region: AIRegion
    let photo: CGSize
    let strokes: [CleanStroke]
    /// What was sent, small: the answer gets the same light and colours
    let sent: [UInt8]
    /// Extend and Reframe: the canvas, and (small) where the photo lies on it
    var canvas: AICanvas?
    var cover: [UInt8]?
    /// Clean Up on the iPhone: what the model saw (its full size), everything that was marked, and the photo's grain
    var seen: [UInt8]?
    var all: [CleanStroke] = []
    var grain: Double?
}

enum AIPicture {
    private static let sRGB = CGColorSpace(name: CGColorSpace.sRGB)!
    /// The camera's colours: patches made on the iPhone keep them (up to 1.0 they were cut down to sRGB)
    private static let wide = CGColorSpace(name: CGColorSpace.displayP3)!
    private static let small = 128

    /// photo: the unedited photo with earlier AI edits, lower left corner at 0/0. Only pixels are sent: no place, date or name.
    static func job(_ photo: CIImage, strokes: [CleanStroke], text: String?, service: AIService, quality: AIQuality, key: String,
                    own: AIOwn? = nil, words: AIWords = AIWords(), context: CIContext) throws -> AIJob {
        let size = photo.extent.size
        var marked: CGRect?
        if !strokes.isEmpty {
            guard let b = CleanStroke.box(strokes, in: size) else { throw EditError.render }
            marked = b
        }
        let region = AIRegion.plan(photo: size, marked: marked, for: service)
        let w = region.width, h = region.height, r = region.rect
        let part = photo.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -(size.height - r.maxY)))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / r.width, y: CGFloat(h) / r.height), highQualityDownsample: true)
            .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        let picture = service.maskIsPicture
            ? context.jpegRepresentation(of: part, colorSpace: sRGB, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
            : context.pngRepresentation(of: part, format: .RGBA8, colorSpace: sRGB)
        guard let picture else { throw EditError.render }
        var mask: Data?
        if marked != nil {
            let m = service == .openAI ? AIMask.hole(strokes, photo: size, rect: r, width: w, height: h) : AIMask.gray(strokes, photo: size, rect: r, width: w, height: h)
            mask = (service == .custom ? m.flatMap(AIMask.both) : m).flatMap(png)
            guard mask != nil else { throw EditError.render }
        }
        let isMarked = marked != nil, sentMask = mask
        @Sendable func call(_ model: String, plain: Bool) throws -> AICall {
            try AIEdit.call(service, model: model, quality: quality, key: key, photo: picture, mask: sentMask,
                            prompt: AIEdit.prompt(text, marked: isMarked, for: service, model: model, words: words), region: region, own: own, plain: plain)
        }
        let names: [String] = if let own { [own.model.id] } else { service.models(quality) }
        let usual: @Sendable (String) throws -> AICall = { model in try call(model, plain: false) }
        var less: (@Sendable (String) throws -> AICall)?
        if service == .custom { less = { model in try call(model, plain: true) } }
        return AIJob(models: names, call: usual, plain: less,
                     strict: !service.graded, region: region, photo: size, strokes: strokes, sent: pixels(part, context))
    }

    /// For the model on this iPhone: `strokes` is filled now. What else is marked nearby must not be continued into it.
    static func here(_ photo: CIImage, strokes: [CleanStroke], all: [CleanStroke], context: CIContext) throws -> (job: AIJob, image: CGImage, mask: CGImage) {
        let size = photo.extent.size
        guard let b = CleanStroke.box(strokes, in: size) else { throw EditError.render }
        let region = AIRegion.here(photo: size, marked: b), r = region.rect, all512 = CGRect(x: 0, y: 0, width: region.width, height: region.height)
        let part = photo.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -r.minX, y: -(size.height - r.maxY)))
            .transformed(by: CGAffineTransform(scaleX: all512.width / r.width, y: all512.height / r.height), highQualityDownsample: true)
            .cropped(to: all512)
        // wider than what `laid` puts into the photo, with its soft edge: no rest of the thing may shine through
        // The model knows only sRGB: it gets the values of the wide colours under that name, and `toned` names them rightly again.
        guard let image = context.createCGImage(part, from: all512, format: .RGBA8, colorSpace: wide)?.copy(colorSpace: sRGB),
              let mask = AIMask.gray(all, photo: size, rect: r, width: region.width, height: region.height, grow: 9) else { throw EditError.render }
        var seen = [UInt8](repeating: 0, count: region.width * region.height * 4)
        context.render(part, toBitmap: &seen, rowBytes: region.width * 4, bounds: all512, format: .RGBA8, colorSpace: wide)
        return (AIJob(region: region, photo: size, strokes: strokes, sent: [], seen: seen, all: all, grain: grain(photo, around: r, marks: all, context)), image, mask)
    }

    /// The photo in its place on a larger canvas, lower left corner at 0/0, and a mask: white where the photo is, soft
    /// towards the sides where something new follows.
    static func lying(_ photo: CIImage, on c: AICanvas) -> (photo: CIImage, mask: CIImage, size: CGSize) {
        let s = c.state, size = photo.extent.size, f = s.cropFrame(size), space = s.cropSpace(size), out = c.size(size)
        var up = photo
        for _ in 0..<(s.angle / 90 % 4) { up = up.oriented(.right) }
        if s.mirrored { up = up.oriented(.upMirrored) }
        up = up.transformed(by: CGAffineTransform(translationX: -up.extent.midX, y: -up.extent.midY))
        let e = up.extent, soft = max(e.width, e.height) * 0.005, over = space.beyond(f).map { $0 > 0.5 }
        // y runs up here: the top is the largest y
        func edge(_ side: Int) -> CGFloat { over[side] ? 3 * soft : -9 * soft }
        let full = CGRect(x: e.minX + edge(3), y: e.minY + edge(2), width: e.width - edge(3) - edge(1), height: e.height - edge(2) - edge(0))
        let room = e.insetBy(dx: -12 * soft, dy: -12 * soft)
        let mask = CIImage(color: .white).cropped(to: full).composited(over: CIImage(color: .black).cropped(to: room))
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: soft]).cropped(to: room)
        func laid(_ img: CIImage) -> CIImage {
            var img = img
            if s.perspV != 0 || s.perspH != 0 {
                let r = img.extent
                func corner(_ x: CGFloat, _ y: CGFloat) -> CIVector {
                    let q = space.warp(CropPoint(Double(x), -Double(y)))
                    return CIVector(x: CGFloat(q.x), y: -CGFloat(q.y))
                }
                img = img.applyingFilter("CIPerspectiveTransform", parameters: [
                    "inputTopLeft": corner(r.minX, r.maxY), "inputTopRight": corner(r.maxX, r.maxY),
                    "inputBottomRight": corner(r.maxX, r.minY), "inputBottomLeft": corner(r.minX, r.minY)])
            }
            return img.transformed(by: CGAffineTransform(translationX: -CGFloat(f.center.x), y: CGFloat(f.center.y))
                .concatenating(CGAffineTransform(rotationAngle: -CGFloat(f.turn)))
                .concatenating(CGAffineTransform(translationX: out.width / 2, y: out.height / 2)))
        }
        let all = CGRect(origin: .zero, size: out)
        return (laid(up).cropped(to: all), laid(mask).cropped(to: all).composited(over: CIImage(color: .black).cropped(to: all)), out)
    }

    /// Extend and Reframe: the photo on its canvas is sent, and which part of that is still free.
    static func job(_ photo: CIImage, canvas c: AICanvas, service: AIService, quality: AIQuality, key: String, own: AIOwn? = nil, words: AIWords = AIWords(), context: CIContext) throws -> AIJob {
        let (lies, mask, size) = lying(photo, on: c)
        let region = AIRegion.plan(photo: size, marked: nil, for: service), r = region.rect
        let all = CGRect(x: 0, y: 0, width: region.width, height: region.height)
        func part(_ img: CIImage) -> CIImage {
            img.transformed(by: CGAffineTransform(translationX: -r.minX, y: -(size.height - r.maxY)))
                .transformed(by: CGAffineTransform(scaleX: all.width / r.width, y: all.height / r.height), highQualityDownsample: true)
                .cropped(to: all)
        }
        let picture = part(lies).composited(over: CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: all))
        let covered = part(mask).composited(over: CIImage(color: .black).cropped(to: all))
        let q = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95]
        let photoData = service.maskIsPicture ? context.jpegRepresentation(of: picture, colorSpace: sRGB, options: q)
            : context.pngRepresentation(of: picture, format: .RGBA8, colorSpace: sRGB)
        let maskImage = service == .openAI ? covered.applyingFilter("CIMaskToAlpha") : covered.applyingFilter("CIColorInvert")
        let maskData = service == .custom ? context.createCGImage(maskImage, from: all, format: .RGBA8, colorSpace: sRGB).flatMap(AIMask.both).flatMap(png)
            : context.pngRepresentation(of: maskImage, format: .RGBA8, colorSpace: sRGB)
        guard let photoData, let maskData else { throw EditError.render }
        @Sendable func call(_ model: String, plain: Bool) throws -> AICall {
            try AIEdit.call(service, model: model, quality: quality, key: key, photo: photoData, mask: maskData,
                            prompt: AIEdit.surroundings(for: service, model: model, words: words), region: region, own: own, plain: plain)
        }
        let names: [String] = if let own { [own.model.id] } else { service.models(quality) }
        let usual: @Sendable (String) throws -> AICall = { model in try call(model, plain: false) }
        var less: (@Sendable (String) throws -> AICall)?
        if service == .custom { less = { model in try call(model, plain: true) } }
        return AIJob(models: names, call: usual, plain: less,
                     strict: !service.graded, region: region, photo: size, strokes: [], sent: pixels(picture, context), canvas: c, cover: pixels(covered, context))
    }

    /// The answer becomes a file and an entry for the settings.
    static func patch(_ answer: Data, _ job: AIJob, context: CIContext) throws -> AIPatch {
        guard let src = CGImageSourceCreateWithData(answer as CFData, nil), let cg = CGImageSourceCreateImageAtIndex(src, 0, nil),
              cg.width >= 64, cg.height >= 64 else { throw AIFailure(kind: .other, text: "The picture that came back can’t be read. Try again.") }
        guard !job.strict || AIEdit.fits(width: cg.width, height: cg.height, job.region) else {
            throw AIFailure(kind: .other, text: "The picture came back in another shape than the photo. Another model may do better.")
        }
        return try patch(CIImage(cgImage: cg), job, context: context)
    }
    static func patch(_ picture: CIImage, _ job: AIJob, context: CIContext) throws -> AIPatch {
        var img = picture, space = sRGB
        if let seen = job.seen, let t = toned(picture, job, seen, context) {
            img = CIImage(cgImage: t); space = wide
        } else if !job.strokes.isEmpty || job.canvas != nil, let g = gain(job, pixels(img, context)) {
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: g[0], y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: g[1], z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: g[2], w: 0)])
        }
        guard let jpeg = context.jpegRepresentation(of: img, colorSpace: space, options: [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.95])
        else { throw EditError.render }
        let r = job.region.rect, p = job.photo
        return AIPatch(id: try AIPatchStore.save(jpeg),
                       area: CGRect(x: r.minX / p.width, y: r.minY / p.height, width: r.width / p.width, height: r.height / p.height), strokes: job.strokes, canvas: job.canvas,
                       grain: job.grain, grainWidth: job.grain == nil ? nil : p.width)
    }

    /// What the model made up, in the light of the photo. Just outside the marks, inside the wider part it filled, its picture and the
    /// photo show the same thing: how far they are apart there is carried smoothly over the whole filled part. Without this the
    /// part is a little lighter, darker or more colourful than its surroundings, and every filter makes more of it.
    private static func toned(_ picture: CIImage, _ job: AIJob, _ seen: [UInt8], _ context: CIContext) -> CGImage? {
        let w = job.region.width, h = job.region.height, r = job.region.rect, e = picture.extent
        guard seen.count == w * h * 4, e.width >= 1, e.height >= 1 else { return nil }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        let same = picture.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY))
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / e.width, y: CGFloat(h) / e.height))
        context.render(same, toBitmap: &px, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h), format: .RGBA8, colorSpace: sRGB)
        func mask(_ s: [CleanStroke], _ grow: CGFloat) -> [UInt8]? { AIMask.gray(s, photo: job.photo, rect: r, width: w, height: h, grow: grow).flatMap(AIMask.bytes) }
        guard let near = mask(job.all, 4), let far = mask(job.strokes, 8) else { return nil }
        // in squares of 8: only light and colour are compared, not the grain and leaves in them
        let W = (w + 7) / 8, H = (h + 7) / 8
        var sums = [[Float]](repeating: [Float](repeating: 0, count: W * H), count: 3), n = [Float](repeating: 0, count: W * H)
        for y in 0..<h { for x in 0..<w {
            let i = y * w + x
            guard far[i] > 127, near[i] < 10 else { continue }
            let j = y / 8 * W + x / 8
            n[j] += 1
            for k in 0..<3 { sums[k][j] += (Float(seen[i * 4 + k]) - Float(px[i * 4 + k])) / 255 }
        } }
        if n.reduce(0, +) > 60 {
            let weight = n.map { min(1, $0 / 24) }
            for k in 0..<3 {
                for j in n.indices where n[j] > 0 { sums[k][j] /= n[j] }
                let field = HoleFill.spread(sums[k], weight, W, H).map { min(0.06, max(-0.06, $0)) }
                for y in 0..<h { for x in 0..<w {
                    let i = (y * w + x) * 4 + k
                    let d = HoleFill.at(field, W, H, (Float(x) + 0.5) / 8 - 0.5, (Float(y) + 0.5) / 8 - 0.5)
                    px[i] = UInt8(min(255, max(0, (Float(px[i]) + d * 255).rounded())))
                } }
            }
        }
        return CGDataProvider(data: Data(px) as CFData).flatMap {
            CGImage(width: w, height: h, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: w * 4, space: wide,
                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue), provider: $0, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        }
    }

    /// The grain of the photo in its even parts around the marks, as `grained` wants it (nil = none to speak of).
    static func grain(_ photo: CIImage, around r: CGRect, marks: [CleanStroke], _ context: CIContext) -> Double? {
        let n = 24, grid = 6, m = 120
        guard r.width > CGFloat(n * 2), r.height > CGFloat(n * 2),
              let mask = AIMask.gray(marks, photo: photo.extent.size, rect: r, width: m, height: m, grow: 3).flatMap(AIMask.bytes) else { return nil }
        var found: [(noise: Double, light: Double)] = []
        for gy in 0..<grid { for gx in 0..<grid {
            let mx = (2 * gx + 1) * m / (2 * grid), my = (2 * gy + 1) * m / (2 * grid)
            guard mask[my * m + mx] < 10 else { continue }
            let x = (r.minX + r.width * CGFloat(mx) / CGFloat(m)).rounded(), y = (photo.extent.height - r.minY - r.height * CGFloat(my) / CGFloat(m)).rounded()
            var px = [Float](repeating: 0, count: n * n * 4)
            context.render(photo.clampedToExtent(), toBitmap: &px, rowBytes: n * 16, bounds: CGRect(x: x - CGFloat(n / 2), y: y - CGFloat(n / 2), width: CGFloat(n), height: CGFloat(n)), format: .RGBAf, colorSpace: sRGB)
            let l = (0..<(n * n)).map { (i: Int) -> Double in
                let red = 0.2126 * px[i * 4], green = 0.7152 * px[i * 4 + 1], blue = 0.0722 * px[i * 4 + 2]
                return Double(red + green + blue)
            }
            let mean = l.reduce(0, +) / Double(l.count)
            guard mean > 0.04, mean < 0.96 else { continue }
            // Immerkær: edges and slopes cancel out, only the grain is left
            var sum = 0.0
            for y in 1..<(n - 1) { for x in 1..<(n - 1) {
                let i = y * n + x
                func row(_ k: Int) -> Double { let side = l[k - 1] + l[k + 1]; return side - 2 * l[k] }
                sum += abs(row(i - n) - 2 * row(i) + row(i + n))
            } }
            let count = Double(6 * (n - 2) * (n - 2))
            found.append((noise: 1.2533 * sum / count, light: mean))
        } }
        guard found.count > 3 else { return nil }
        let even = found.sorted { $0.noise < $1.noise }[found.count / 4]
        guard even.noise > 0.0025 else { return nil }
        let room = max(0.08, even.light * (1 - even.light)), strength = min(0.02, even.noise) / (2 * room)
        return (strength * 10_000).rounded() / 10_000
    }

    /// The made up part is perfectly smooth. Next to a photo with grain that shows as soon as anything sharpens or adds contrast.
    /// width: the photo's as it was measured; on a smaller preview the grain is as weak as the photo's own.
    private static func grained(_ img: CIImage, _ amount: Double, width: Double, now: CGFloat, in rect: CGRect) -> CIImage {
        let k = min(1, Double(now) / max(1, width)), a = CGFloat(min(0.12, amount) * k / 0.408)      // 0.408: how far the sum of two random numbers spreads
        guard k > 0.3, a > 0.001 else { return img }
        let r = rect.integral
        guard let random = CIFilter(name: "CIRandomGenerator")?.outputImage else { return img }
        let sum = CIVector(x: a, y: a, z: 0, w: 0)
        let noise = random.cropped(to: r).settingAlphaOne(in: r).applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": sum, "inputGVector": sum, "inputBVector": sum, "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: 0.5 - a, y: 0.5 - a, z: 0.5 - a, w: 1)])
        return noise.applyingFilter("CISoftLightBlendMode", parameters: [kCIInputBackgroundImageKey: img.applyingFilter("CILinearToSRGBToneCurve")])
            .applyingFilter("CISRGBToneCurveToLinear").cropped(to: rect)
    }

    /// The photo with all AI edits. What was not marked stays the photo's own pixels.
    static func laid(_ patches: [AIPatch], on photo: CIImage) -> CIImage {
        var img = photo
        for p in patches {
            guard p.area.width > 0, p.area.height > 0 else { continue }
            let picture = AIPatchStore.picture(p.id)
            let onCanvas = p.canvas.map { lying(img, on: $0) }
            let e = onCanvas.map { CGRect(origin: .zero, size: $0.size) } ?? img.extent
            guard let cg = picture else { if let c = onCanvas { img = c.photo.composited(over: CIImage(color: .gray).cropped(to: e)) }; continue }
            let at = CGRect(x: e.minX + p.area.minX * e.width, y: e.minY + (1 - p.area.maxY) * e.height, width: p.area.width * e.width, height: p.area.height * e.height)
            func placed(_ c: CGImage) -> CIImage {
                CIImage(cgImage: c).clampedToExtent()
                    .transformed(by: CGAffineTransform(scaleX: at.width / CGFloat(c.width), y: at.height / CGFloat(c.height)), highQualityDownsample: true)
                    .transformed(by: CGAffineTransform(translationX: at.minX, y: at.minY)).cropped(to: at.intersection(e))
            }
            var new = placed(cg)
            if let g = p.grain, let w = p.grainWidth { new = grained(new, g, width: w, now: e.width, in: at.intersection(e)) }
            if let c = onCanvas {
                img = c.photo.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: new, kCIInputMaskImageKey: c.mask]).cropped(to: e)
                continue
            }
            guard !p.strokes.isEmpty else { img = new.composited(over: img).cropped(to: e); continue }
            // the size of the photo only matters for its shape here
            let long = 1400 / max(p.area.width * e.width, p.area.height * e.height)
            let w = max(1, Int(p.area.width * e.width * long)), h = max(1, Int(p.area.height * e.height * long))
            let rect = CGRect(x: p.area.minX * e.width, y: p.area.minY * e.height, width: p.area.width * e.width, height: p.area.height * e.height)
            guard let m = AIMask.gray(p.strokes, photo: e.size, rect: rect, width: w, height: h, grow: 9) else { continue }
            let soft = placed(m).clampedToExtent().applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 4 / long]).cropped(to: at.intersection(e))
            img = new.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: soft]).cropped(to: e)
        }
        return img
    }

    private static func png(_ c: CGImage) -> Data? {
        let out = NSMutableData()
        guard let d = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(d, c, nil)
        return CGImageDestinationFinalize(d) ? out as Data : nil
    }

    private static func pixels(_ img: CIImage, _ context: CIContext) -> [UInt8] {
        let e = img.extent, n = CGFloat(small)
        var px = [UInt8](repeating: 0, count: small * small * 4)
        let s = img.transformed(by: CGAffineTransform(translationX: -e.minX, y: -e.minY)).clampedToExtent()
            .transformed(by: CGAffineTransform(scaleX: n / e.width, y: n / e.height), highQualityDownsample: true)
        context.render(s, toBitmap: &px, rowBytes: small * 4, bounds: CGRect(x: 0, y: 0, width: n, height: n), format: .RGBA8, colorSpace: sRGB)
        return px
    }

    /// Services shift light and colours a little. Around the marked part both pictures show the same thing: the factors
    /// (in linear light) that make them alike there.
    private static func gain(_ job: AIJob, _ got: [UInt8]) -> [CGFloat]? {
        func linear(_ v: UInt8) -> Double { let x = Double(v) / 255; return x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
        func factors(_ same: (Int) -> Bool) -> [CGFloat]? {
            var a = [0.0, 0, 0], b = [0.0, 0, 0], n = 0
            for i in 0..<(small * small) where same(i) {
                n += 1
                for k in 0..<3 { a[k] += linear(job.sent[i * 4 + k]); b[k] += linear(got[i * 4 + k]) }
            }
            guard n > 30 else { return nil }
            return (0..<3).map { CGFloat(min(1.25, max(0.8, (a[$0] / Double(n) + 0.002) / (b[$0] / Double(n) + 0.002)))) }
        }
        guard job.sent.count == got.count else { return nil }
        if let cover = job.cover { return cover.count == got.count ? factors { cover[$0 * 4] > 250 } : nil }
        func ring(_ grow: CGFloat) -> [UInt8]? {
            guard let m = AIMask.gray(job.strokes, photo: job.photo, rect: job.region.rect, width: small, height: small, grow: grow) else { return nil }
            return AIMask.bytes(m)
        }
        guard let near = ring(2), let far = ring(12) else { return nil }
        return factors { far[$0] > 127 && near[$0] < 10 }
    }
}
