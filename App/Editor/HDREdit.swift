import CoreGraphics
import CoreImage
import Foundation
import ImageIO

/// How much brighter than white each part of an HDR photo shines, as a small picture: 0 = as in the ordinary picture, 1 = `peak` times
/// its light on top. The editor calculates with the ordinary picture; when it is saved the shine is laid over the result, so an edited
/// photo glows where the unedited one did. Read on macOS and the iPhone only: the simulator never applies a gain map.
struct HDRShine: @unchecked Sendable {
    var map: CIImage
    var peak: Double

    init(map: CIImage, peak: Double) { self.map = map; self.peak = peak }

    /// nil: not an HDR photo, or one without anything brighter than white
    init?(_ data: Data, context: CIContext) {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap].contains(where: { CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, $0) != nil }),
              let plain = CIImage(data: data, options: [.applyOrientationProperty: true]),
              let bright = CIImage(data: data, options: [.applyOrientationProperty: true, .expandToHDR: true]) else { return nil }
        let long = max(plain.extent.width, plain.extent.height), k = min(1, 1536 / max(1, long))
        let w = max(1, Int(plain.extent.width * k)), h = max(1, Int(plain.extent.height * k)), all = CGRect(x: 0, y: 0, width: w, height: h)
        func light(_ i: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: w * h * 4)
            let small = i.transformed(by: CGAffineTransform(translationX: -i.extent.minX, y: -i.extent.minY)).clampedToExtent()
                .transformed(by: CGAffineTransform(scaleX: all.width / i.extent.width, y: all.height / i.extent.height), highQualityDownsample: true)
            context.render(small, toBitmap: &px, rowBytes: w * 16, bounds: all, format: .RGBAf, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
            return (0..<(w * h)).map { (i: Int) -> Float in
                let red = 0.2126 * px[i * 4], green = 0.7152 * px[i * 4 + 1], blue = 0.0722 * px[i * 4 + 2]
                return max(0, red + green + blue)
            }
        }
        let a = light(plain), b = light(bright)
        // the small number keeps the noise of black parts from counting
        var v = zip(a, b).map { (p: Float, q: Float) -> Float in
            let more = (q + 0.01) / (p + 0.01) - 1
            return min(15, max(0, more))
        }
        guard let top = v.max(), top > 0.05 else { return nil }
        for i in v.indices { v[i] /= top }
        map = Self.picture(v, w, h); peak = Double(top)
    }

    static func picture(_ v: [Float], _ w: Int, _ h: Int) -> CIImage {
        var px = [Float](repeating: 1, count: w * h * 4)
        for i in 0..<(w * h) { px[i * 4] = v[i]; px[i * 4 + 1] = v[i]; px[i * 4 + 2] = v[i] }
        return CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: CGSize(width: w, height: h), format: .RGBAf, colorSpace: nil)
    }
}

extension EditRenderer {
    /// The shine of the edited picture, as large as `size`. base: the size of the unedited photo. nil: the picture has none.
    func shine(_ h: HDRShine, _ s: EditState, base: CGSize, disparity: DepthMaps?, size: CGSize) -> HDRShine? {
        // another moment has no gain map of its own; a white studio background is paper, nothing on it may glow
        guard s.keyFrame == nil, !(s.hasPortrait && s.light == .highKeyMono), size.width >= 1, size.height >= 1 else { return nil }
        var q = s.geometryOnly
        q.patches = nil; q.redEye = nil; q.light = .natural
        let maps = disparity.map { depth($0, s) }
        var img = h.map, whole = base, blurred = false
        // What was taken away does not shine any more, what was added goes on like its surroundings
        for p in s.patches ?? [] where p.area.width > 0 && p.area.height > 0 {
            var known: CIImage
            if let c = p.canvas {
                if !blurred { img = portrait(img, q, maps); blurred = true }        // as in `patched`: the effect lies below the canvas
                whole = AIPicture.lying(CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: whole)), on: c).size
                let l = AIPicture.lying(img, on: c)
                img = l.photo.composited(over: CIImage(color: .black).cropped(to: CGRect(origin: .zero, size: l.size)))
                known = l.mask
            } else {
                let e = img.extent, w = max(1, Int(e.width)), hh = max(1, Int(e.height)), all = CGRect(x: 0, y: 0, width: w, height: hh)
                if p.strokes.isEmpty {
                    let at = CGRect(x: e.minX + p.area.minX * e.width, y: e.minY + (1 - p.area.maxY) * e.height, width: p.area.width * e.width, height: p.area.height * e.height)
                    known = CIImage(color: .black).cropped(to: at).composited(over: CIImage(color: .white).cropped(to: e))
                } else {
                    // a light shines a little beyond its outline
                    guard let m = AIMask.gray(p.strokes, photo: all.size, rect: all, width: w, height: hh, grow: max(2, CGFloat(max(w, hh)) * 0.012)) else { return nil }
                    known = Self.fit(CIImage(cgImage: m), to: e).applyingFilter("CIColorInvert")
                }
            }
            guard let next = filled(img, known: known) else { return nil }
            img = next
        }
        // the same way as the photo: depth, turns, crop
        img = Self.fit(img, to: CGRect(origin: .zero, size: whole)).clampedToExtent().cropped(to: CGRect(origin: .zero, size: whole))
        let p = prepare(img, q, disparity: blurred ? nil : maps)
        var out = p.image
        let e = out.extent
        // ink is as bright as it was drawn
        if let m = s.markup, let canvas = s.markupCanvas {
            let ink = markup(CIImage(color: .clear).cropped(to: e), data: m, canvas: canvas, s, photo: p.photo).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 0, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: 0, w: 0)])
            out = ink.composited(over: out).cropped(to: e)
        }
        let all = CGRect(origin: .zero, size: size)
        return HDRShine(map: Self.fit(out, to: all).clampedToExtent().cropped(to: all), peak: h.peak)
    }

    /// Goes on smoothly from what is known (white) into what is not (black)
    private func filled(_ img: CIImage, known: CIImage) -> CIImage? {
        let e = img.extent, k = min(1, 1536 / max(e.width, e.height)), w = max(1, Int(e.width * k)), h = max(1, Int(e.height * k))
        let all = CGRect(x: 0, y: 0, width: w, height: h)
        func values(_ i: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: w * h * 4)
            context.render(Self.fit(i.cropped(to: e), to: all).clampedToExtent(), toBitmap: &px, rowBytes: w * 16, bounds: all, format: .RGBAf, colorSpace: nil)
            return (0..<(w * h)).map { min(1, max(0, px[$0 * 4])) }
        }
        let a = values(known).map { $0 > 0.98 ? 1 : 0 as Float }
        guard a.contains(1) else { return nil }
        return Self.fit(HDRShine.picture(HoleFill.spread(values(img), a, w, h), w, h), to: CGRect(origin: .zero, size: e.size))
    }

    /// The picture with its light: `shine` must be as large as it.
    static func bright(_ img: CIImage, _ shine: HDRShine) -> CIImage {
        let p = shine.peak, e = img.extent
        // light × (1 + peak × shine); Core Image calculates beyond white here
        let times = shine.map.applyingFilter("CIColorClamp").applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: p, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: p, z: 0, w: 0), "inputBVector": CIVector(x: 0, y: 0, z: p, w: 0),
            "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 0)])
        return times.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: img]).cropped(to: e)
    }

    /// The finished photo as a file; an HDR photo stays one. original: the unedited file. properties: whose date, place and camera it gets.
    func file(_ base: CIImage, _ s: EditState, disparity: DepthMaps?, original: Data, properties: Data? = nil, shine given: HDRShine? = nil) -> Data? {
        let done = apply(base, s, disparity: disparity), r = done.extent.integral
        let light = s.keyFrame == nil ? (given ?? HDRShine(original, context: context)) : nil
        return jpeg(done, originalData: properties ?? original,
                    shine: light.flatMap { shine($0, s, base: base.extent.size, disparity: disparity, size: r.size) })
    }

    /// Photos makes the pictures of an edited Live Photo without their HDR. The still one is made again with it. `rendered`: the file
    /// Photos made; its maker note ties it to the motion. nil: nothing to win, or not safe to replace.
    func liveStill(_ rendered: Data, _ base: CIImage, _ s: EditState, disparity: DepthMaps?, original: Data, shine: HDRShine? = nil) -> Data? {
        func about(_ d: Data) -> (type: String, w: Int, h: Int, motion: String?, hdr: Bool)? {
            guard let src = CGImageSourceCreateWithData(d as CFData, nil), let t = CGImageSourceGetType(src) as String?,
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let w = p[kCGImagePropertyPixelWidth] as? Int, let h = p[kCGImagePropertyPixelHeight] as? Int else { return nil }
            let turned = (p[kCGImagePropertyOrientation] as? Int ?? 1) > 4
            return (t, turned ? h : w, turned ? w : h, (p[kCGImagePropertyMakerAppleDictionary] as? [String: Any])?["17"] as? String,
                    [kCGImageAuxiliaryDataTypeHDRGainMap, kCGImageAuxiliaryDataTypeISOGainMap].contains { CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, $0) != nil })
        }
        guard s.keyFrame == nil, let light = shine ?? HDRShine(original, context: context), let old = about(rendered), old.type == "public.jpeg", !old.hdr,
              let new = file(base, s, disparity: disparity, original: original, properties: rendered, shine: light), let now = about(new),
              now.hdr, now.motion == old.motion, abs(now.w - old.w) <= 2, abs(now.h - old.h) <= 2 else { return nil }
        return new
    }
}
