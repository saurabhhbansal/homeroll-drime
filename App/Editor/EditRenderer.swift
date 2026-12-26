import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import PencilKit
import UniformTypeIdentifiers
#if canImport(UIKit)
import UIKit
#endif

/// Rendering and decoding for the editor: a queue of its own. Core Image blocks the thread until the picture is there,
/// and Swift's shared pool has only one thread per core.
enum EditWork {
    private static let queue = DispatchQueue(label: "fotos.editor", qos: .userInitiated)
    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in
            queue.async { autoreleasepool { c.resume(returning: work()) } }
        }
    }
}

/// Tiefendaten eines Porträtfotos aus dem Original (HEIC): Tiefenkarte und – falls vorhanden – Personen-Matte.
struct DepthMaps: @unchecked Sendable {
    /// A face as fractions of the photo, lower left corner at 0/0 (like Vision and Core Image)
    struct Face: Sendable { var box: CGRect; var upright: Bool }
    var disparity: CIImage
    var matte: CIImage?
    /// Found once by the editor (`EditSession`), never while rendering
    var faces: [Face] = []
    /// The aperture the photo was taken with, as the Camera writes it next to the depth
    var aperture: Double?
    init(disparity: CIImage, matte: CIImage?) { self.disparity = disparity; self.matte = matte }
    init?(data: Data) {
        guard let d = CIImage(data: data, options: [.auxiliaryDisparity: true, .applyOrientationProperty: true]) else { return nil }
        disparity = d
        matte = CIImage(data: data, options: [.auxiliaryPortraitEffectsMatte: true, .applyOrientationProperty: true])
        if let src = CGImageSourceCreateWithData(data as CFData, nil),
           let info = [kCGImageAuxiliaryDataTypeDisparity, kCGImageAuxiliaryDataTypeDepth].lazy.compactMap({ CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, $0) as? [CFString: Any] }).first,
           let meta = info[kCGImageAuxiliaryDataInfoMetadata], CFGetTypeID(meta as CFTypeRef) == CGImageMetadataGetTypeID(),
           let text = CGImageMetadataCopyStringValueWithPath(meta as! CGImageMetadata, nil, "depthBlurEffect:SimulatedAperture" as CFString) as String?,
           let f = Double(text), f >= 1, f <= 32 { aperture = f }
    }
}

/// Rechnet Bearbeitungen mit Core Image (Vorschau live, Endfassung in voller Auflösung).
final class EditRenderer: @unchecked Sendable {
    /// One context for the whole app: building one costs ≈ 100 ms and its own shader cache.
    private static let shared = CIContext(options: [.cacheIntermediates: false])
    var context: CIContext { Self.shared }

    /// The finished picture. `base` is the unedited photo, upright.
    /// disparity: Tiefenkarte des Originals (Porträtfotos) für die Blende.
    func apply(_ base: CIImage, _ s: EditState, disparity: DepthMaps? = nil) -> CIImage {
        let p = prepare(base, s, disparity: disparity)
        return finish(p, s)
    }

    /// The photo with depth, light and geometry, but without colour: stays the same while a colour slider moves.
    struct Prepared: @unchecked Sendable {
        var image: CIImage
        /// Size of the whole photo at the same scale (markup needs it)
        var photo: CGSize
    }

    /// edge: preview only – the longest side the result needs, the photo is made smaller first.
    /// geometry=false: the whole photo without crop and turns (the crop view does those itself).
    func prepare(_ base: CIImage, _ s: EditState, disparity: DepthMaps? = nil, edge: CGFloat? = nil, geometry: Bool = true) -> Prepared {
        let early = s.isExtended        // the effect is part of what lies on the canvas, see `patched`
        let start = patched(base, s, disparity)
        var img = s.redEye == true ? withoutRedEyes(start) ?? start : start
        if let edge {
            let e = img.extent, f = s.cropFrame(e.size)
            let long = geometry ? CGFloat(2 * max(f.a, f.b)) : max(e.width, e.height)
            if long > edge {
                // to whole pixels, or the last row would be half see-through
                let k = edge / long, w = max(1, (e.width * k).rounded()), h = max(1, (e.height * k).rounded())
                img = img.transformed(by: CGAffineTransform(scaleX: w / e.width, y: h / e.height))
            }
        }
        let photo = img.extent.size
        if !early { img = portrait(img, s, disparity) }
        guard geometry else { return Prepared(image: Self.toOrigin(img), photo: photo) }
        return Prepared(image: s.geometryVersion == nil ? savedGeometry(img, s) : place(img, s), photo: photo)
    }

    func portrait(_ input: CIImage, _ s: EditState, _ maps: DepthMaps?) -> CIImage {
        guard let maps, s.hasPortrait else { return input }
        let disparity = depth(maps, s)
        var img = input
        if let f = s.aperture { img = depthBlur(img, depth: disparity, aperture: f, focus: s.focus) }
        if s.light != .natural { img = portraitLight(img, depth: disparity, s) }
        return img
    }

    func finish(_ p: Prepared, _ s: EditState, markup drawn: Bool = true) -> CIImage {
        var img = color(p.image, s)
        if s.hasPro { img = pro(img, s) }
        if drawn, let m = s.markup, let size = s.markupCanvas { img = markup(img, data: m, canvas: size, s, photo: p.photo) }
        return img
    }

    /// The last photo with its AI edits: the same object again, so that `withoutRedEyes` knows it.
    /// The depth belongs to the first photo. On a canvas of Extend or Reframe the Portrait effect is therefore part of what lies there:
    /// first what was cleaned up on the photo, then the effect, then the canvas and what was changed on it.
    private let patchLock = NSLock()
    private var patchedLast: (of: CIImage, with: EditState, depth: CIImage?, result: CIImage)?
    func patched(_ img: CIImage, _ s: EditState, _ disparity: DepthMaps? = nil) -> CIImage {
        guard let list = s.patches, !list.isEmpty else { return img }
        var key = EditState()
        key.patches = list
        let early = s.isExtended && s.hasPortrait && disparity != nil
        if early { key.aperture = s.aperture; key.focus = s.focus; key.light = s.light; key.lightStrength = s.lightStrength }
        let of = early ? disparity?.disparity : nil
        patchLock.lock(); defer { patchLock.unlock() }
        if let p = patchedLast, p.of === img, p.with == key, p.depth === of { return p.result }
        let first = early ? list.firstIndex { $0.canvas != nil } ?? list.count : list.count
        var result = AIPicture.laid(Array(list[..<first]), on: img)
        if early { result = AIPicture.laid(Array(list[first...]), on: portrait(result, s, disparity)) }
        patchedLast = (img, key, of, result)
        return result
    }

    /// The depth map without what Clean Up took away. The photo's own map still has its shape: it stayed sharp in front of a blurred
    /// background, was lit, or cut out as a person. There the depth goes on from the surroundings, like the picture.
    private let depthLock = NSLock()
    private var depthLast: (of: CIImage, without: [CleanStroke], faces: Int, result: DepthMaps)?
    func depth(_ d: DepthMaps, _ s: EditState) -> DepthMaps {
        let strokes = s.removedStrokes, de = d.disparity.extent
        guard !strokes.isEmpty, de.width >= 8, de.height >= 8 else { return d }
        depthLock.lock(); defer { depthLock.unlock() }
        if let l = depthLast, l.of === d.disparity, l.without == strokes, l.faces == d.faces.count { return l.result }
        let k = min(1, 320 / max(de.width, de.height)), w = Int(de.width * k), h = Int(de.height * k)
        let size = CGSize(width: w, height: h), whole = CGRect(origin: .zero, size: size)
        // depth maps are coarse: the thing reaches a little beyond its outline there
        let grow = max(1.5, CGFloat(w) * 0.018)
        guard let mask = AIMask.gray(strokes, photo: size, rect: whole, width: w, height: h, grow: grow), let hole = AIMask.bytes(mask),
              let rim = AIMask.gray(strokes, photo: size, rect: whole, width: w, height: h, grow: grow + 4).flatMap(AIMask.bytes) else { return d }
        func values(_ m: CIImage) -> [Float] {
            var px = [Float](repeating: 0, count: w * h * 4)
            context.render(Self.fit(m, to: whole).clampedToExtent(), toBitmap: &px, rowBytes: w * 16, bounds: whole, format: .RGBAf, colorSpace: nil)
            return (0..<(w * h)).map { px[$0 * 4] }
        }
        func filled(_ m: CIImage, _ v: [Float]) -> CIImage {
            let px = v.flatMap { [$0, $0, $0, 1] as [Float] }, e = m.extent
            let new = CIImage(bitmapData: px.withUnsafeBufferPointer { Data(buffer: $0) }, bytesPerRow: w * 16, size: size, format: .RGBAf, colorSpace: nil)
            return Self.fit(new, to: e).clampedToExtent().cropped(to: e)
                .applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: m, kCIInputMaskImageKey: Self.fit(CIImage(cgImage: mask), to: e)]).cropped(to: e)
        }
        let near = values(d.disparity), person = d.matte.map(values)
        // Was it part of the person who stays, or something in front of the background next to them?
        let edge = (0..<(w * h)).filter { rim[$0] > 127 && hole[$0] < 10 }
        let ofPerson = person.map { p in edge.filter { p[$0] > 0.5 }.count * 2 >= max(1, edge.count) } ?? true
        let known = (0..<(w * h)).map { i -> Float in hole[i] >= 10 || !near[i].isFinite || (!ofPerson && (person?[i] ?? 0) > 0.3) ? 0 : 1 }
        guard known.contains(1) else { return d }
        var out = d
        out.disparity = filled(d.disparity, HoleFill.spread(near.map { $0.isFinite ? $0 : 0 }, known, w, h))
        if let matte = d.matte, let person {
            out.matte = filled(matte, ofPerson ? HoleFill.spread(person, hole.map { $0 >= 10 ? 0 : 1 }, w, h) : [Float](repeating: 0, count: w * h))
        }
        out.faces = d.faces.filter { f in
            let x = min(w - 1, max(0, Int(f.box.midX * CGFloat(w)))), y = min(h - 1, max(0, Int((1 - f.box.midY) * CGFloat(h))))
            return hole[y * w + x] < 127
        }
        depthLast = (d.disparity, strokes, d.faces.count, out)
        return out
    }

    /// The last photo without red eyes: looking for faces takes far longer than a frame
    private let eyes = NSLock()
    private var eyesDone: (of: CIImage, result: CIImage?)?
    /// Core Image finds the red eyes itself. nil = there are none.
    func withoutRedEyes(_ img: CIImage) -> CIImage? {
        eyes.lock(); defer { eyes.unlock() }
        if let d = eyesDone, d.of === img { return d.result }
        var out = img
        let found = img.autoAdjustmentFilters(options: [.redEye: true, .enhance: false])
        for f in found { f.setValue(out, forKey: kCIInputImageKey); out = f.outputImage ?? out }
        let result = found.isEmpty ? nil : out.cropped(to: img.extent)
        eyesDone = (img, result)
        return result
    }

    private static func toOrigin(_ img: CIImage) -> CIImage {
        img.extent.origin == .zero ? img : img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
    }

    /// 90° turns and mirroring, lower left corner at 0/0
    private func upright(_ img: CIImage, _ s: EditState) -> CIImage {
        var img = img
        for _ in 0..<(s.angle / 90 % 4) { img = img.oriented(.right) }   // 90° im Uhrzeigersinn
        if s.mirrored { img = img.oriented(.upMirrored) }
        return Self.toOrigin(img)
    }

    /// Turns, perspective, tilt and crop as `CropSpace` defines them (there y runs down, here up).
    private func place(_ input: CIImage, _ s: EditState) -> CIImage {
        let f = s.cropFrame(input.extent.size), space = s.cropSpace(input.extent.size)
        var img = upright(input, s)
        let e = img.extent, warped = s.perspV != 0 || s.perspH != 0
        if !warped && s.straighten == 0 {
            // whole pixels, so an untilted crop stays sharp
            let x = (e.midX + CGFloat(f.center.x - f.a)).rounded(), y = (e.midY - CGFloat(f.center.y + f.b)).rounded()
            let r = CGRect(x: x, y: y, width: max(1, CGFloat(2 * f.a).rounded()), height: max(1, CGFloat(2 * f.b).rounded())).intersection(e)
            return r.isNull || r == e ? img : Self.toOrigin(img.cropped(to: r))
        }
        if warped {
            func corner(_ i: Int) -> CGPoint { CGPoint(x: space.corners[i].x, y: -space.corners[i].y) }
            let p = CIFilter.perspectiveTransform(); p.inputImage = img
            p.topLeft = corner(0); p.topRight = corner(1); p.bottomRight = corner(2); p.bottomLeft = corner(3)
            img = p.outputImage ?? img
        } else {
            img = img.clampedToExtent().transformed(by: CGAffineTransform(translationX: -e.midX, y: -e.midY))   // clamped: no see-through edge pixels
        }
        img = img.transformed(by: CGAffineTransform(translationX: -CGFloat(f.center.x), y: CGFloat(f.center.y))
            .concatenating(CGAffineTransform(rotationAngle: -CGFloat(f.turn))))
        let trim: CGFloat = warped && min(f.a, f.b) > 20 ? 1 : 0
        let w = max(1, CGFloat(2 * f.a).rounded(.down) - 2 * trim), h = max(1, CGFloat(2 * f.b).rounded(.down) - 2 * trim)
        return img.transformed(by: CGAffineTransform(translationX: w / 2, y: h / 2)).cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
    }

    /// The calculation of 2.0.11 and before, for edits that still carry its perspective values: crop first, then the rest.
    private func savedGeometry(_ input: CIImage, _ s: EditState) -> CIImage {
        var img = input
        if !s.crop.isApprox(EditState.unit) {
            let e = img.extent, r = s.crop
            img = img.cropped(to: CGRect(x: e.minX + r.minX * e.width, y: e.minY + (1 - r.maxY) * e.height,
                                         width: r.width * e.width, height: r.height * e.height))
        }
        return geometry(upright(img, s), s)
    }

    /// Tonwerte → Kurven → Selektive Farbe (Reihenfolge wie die Bricks in Fotos auf dem Mac).
    func pro(_ input: CIImage, _ s: EditState) -> CIImage {
        var img = input
        if let l = s.levels, l.count == 3 {
            let black = min(l[0], l[2] - 0.02), span = max(0.02, l[2] - black)
            img = img.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 1 / span, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: 0, y: 1 / span, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 1 / span, w: 0),
                "inputBiasVector": CIVector(x: -black / span, y: -black / span, z: -black / span, w: 0)])
                .applyingFilter("CIColorClamp")
            if abs(l[1] - 1) > 0.003 { img = img.applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1 / max(0.25, min(4, l[1]))]) }
        }
        if let c = s.curves, c.count == 5 {
            img = img.applyingFilter("CIToneCurve", parameters: [
                "inputPoint0": CIVector(x: 0, y: c[0]), "inputPoint1": CIVector(x: 0.25, y: c[1]), "inputPoint2": CIVector(x: 0.5, y: c[2]),
                "inputPoint3": CIVector(x: 0.75, y: c[3]), "inputPoint4": CIVector(x: 1, y: c[4])])
        }
        if s.selective.values.contains(where: { $0.contains { abs($0) > 0.003 } }), let cube = selectiveCube(s.selective) {
            img = img.applyingFilter("CIColorCubeWithColorSpace", parameters: [
                "inputCubeDimension": 32, "inputCubeData": cube, "inputColorSpace": CGColorSpace(name: CGColorSpace.sRGB)!])
        }
        return img
    }

    /// Farbwürfel für die selektive Farbe (gemerkt je Einstellung, ≈ 5 ms beim ersten Mal).
    private var cubeCache: ([String: [Double]], Data)?
    private let cubeLock = NSLock()
    private func selectiveCube(_ sel: [String: [Double]]) -> Data? {
        if let c = cubeLock.withLock({ cubeCache }), c.0 == sel { return c.1 }
        let n = 32
        var out = [Float](repeating: 0, count: n * n * n * 4)
        for b in 0..<n { for g in 0..<n { for r in 0..<n {
            var (h, sat, v) = Self.hsv(Double(r) / Double(n - 1), Double(g) / Double(n - 1), Double(b) / Double(n - 1))
            var dh = 0.0, ds = 0.0, dv = 0.0
            for hue in SelectiveHue.allCases {
                guard let p = sel[hue.rawValue], p.count == 3 else { continue }
                // weiche Gewichtung um die Mitte des Farbbereichs (±1/8 Farbkreis), graue Töne bleiben unberührt
                var d = abs(h - hue.center); d = min(d, 1 - d)
                let w = max(0, 1 - d / 0.11) * min(1, sat * 4)
                dh += w * p[0] * 0.08; ds += w * p[1]; dv += w * p[2] * 0.5
            }
            h = (h + dh + 1).truncatingRemainder(dividingBy: 1)
            sat = min(1, max(0, sat * (1 + ds)))
            v = min(1, max(0, v * (1 + dv)))
            let (rr, gg, bb) = Self.rgb(h, sat, v)
            let i = ((b * n + g) * n + r) * 4
            out[i] = Float(rr); out[i + 1] = Float(gg); out[i + 2] = Float(bb); out[i + 3] = 1
        } } }
        let d = out.withUnsafeBufferPointer { Data(buffer: $0) }
        cubeLock.withLock { cubeCache = (sel, d) }
        return d
    }

    static func hsv(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let mx = max(r, g, b), mn = min(r, g, b), d = mx - mn
        var h = 0.0
        if d > 0 {
            if mx == r { h = ((g - b) / d).truncatingRemainder(dividingBy: 6) }
            else if mx == g { h = (b - r) / d + 2 } else { h = (r - g) / d + 4 }
            h /= 6; if h < 0 { h += 1 }
        }
        return (h, mx == 0 ? 0 : d / mx, mx)
    }

    static func rgb(_ h: Double, _ s: Double, _ v: Double) -> (Double, Double, Double) {
        let i = Int(h * 6) % 6, f = h * 6 - Double(Int(h * 6))
        let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
        switch i {
        case 0: return (v, t, p); case 1: return (q, v, p); case 2: return (p, v, t)
        case 3: return (p, q, v); case 4: return (t, p, v); default: return (v, p, q)
        }
    }

    /// Porträt-Unschärfe wie Apples Blende (PIDepthAdjustment): kleinere ƒ-Zahl = stärkere Unschärfe.
    /// Eigene Rechnung statt CIDepthBlurEffect (der braucht Apples interne Porträt-Bibliothek und stürzt ohne sie ab):
    /// Schärfeebene = Tiefe der Person (Porträt-Matte, sonst Gesicht per Vision), davor und dahinter wächst die
    /// Unschärfe mit dem Abstand; die Person selbst bleibt über die Matte immer scharf.
    func depthBlur(_ img: CIImage, depth: DepthMaps, aperture f: Double, focus point: CGPoint? = nil) -> CIImage {
        let disparity = depth.disparity
        let e = img.extent, de = disparity.extent
        guard de.width > 0, de.height > 0 else { return img }
        // Spanne der Tiefenwerte (Disparität: groß = nah)
        guard let mm = pixel(disparity.applyingFilter("CIAreaMinMaxRed", parameters: [kCIInputExtentKey: CIVector(cgRect: de)])) else { return img }
        let lo = Double(min(mm[0], mm[1])), hi = Double(max(mm[0], mm[1]))   // R = Minimum, G = Maximum
        let span = hi - lo
        guard span > 0.001 else { return img }
        let focus = point.flatMap { tapDisparity(depth, at: $0) } ?? focusDisparity(depth) ?? (hi - span * 0.15)
        // Wie Fotos: Unschärfe wächst linear mit dem Nähe-Abstand HINTER der Schärfeebene und umgekehrt mit der ƒ-Zahl,
        // höchstens 3 % der Bildbreite; was vor der Schärfeebene liegt, bleibt scharf. 2,8 = bei ƒ4.5 etwa halbe Unschärfe
        // für eine Wand im Abstand 0,8 hinter der Person, bei ƒ1.4 schon ab 0,25 die volle.
        let k = 2.8 / f
        var mask = Self.fit(disparity.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: -k, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: -k, y: 0, z: 0, w: 0),
            "inputBVector": CIVector(x: -k, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
            "inputBiasVector": CIVector(x: k * focus, y: k * focus, z: k * focus, w: 1)])
            .applyingFilter("CIColorClamp")
            .applyingFilter("CIGammaAdjust", parameters: ["inputPower": 1.3])   // nahe der Ebene erst sanft (quadratischer Anlauf)
            .cropped(to: de), to: e)
        // Person über die Matte scharf halten (ab ~50 % Matte voll scharf) – außer der Fokus liegt bewusst neben der Person
        if let matte = depth.matte, point.map({ onPerson(depth, at: $0) }) ?? true {
            let keep = Self.fit(matte, to: e).applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: -2, y: 0, z: 0, w: 0), "inputGVector": CIVector(x: -2, y: 0, z: 0, w: 0),
                "inputBVector": CIVector(x: -2, y: 0, z: 0, w: 0), "inputAVector": CIVector(x: 0, y: 0, z: 0, w: 0),
                "inputBiasVector": CIVector(x: 1, y: 1, z: 1, w: 1)]).applyingFilter("CIColorClamp")
            mask = mask.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: keep])
        }
        mask = mask.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: max(1, e.width / 1500)])   // schmaler Kantenübergang
            .cropped(to: e)
        let radius = e.width * 0.03
        guard radius > 0.5 else { return img }
        return img.clampedToExtent()
            .applyingFilter("CIMaskedVariableBlur", parameters: ["inputMask": mask, kCIInputRadiusKey: radius])
            .cropped(to: e)
    }

    // MARK: Porträtlicht

    /// Stärke-Regler → wirksame Stärke je Effekt (wie Fotos): Studio/High-Key steigen anfangs schneller (Potenz 0,75),
    /// Kontur/Bühne noch steiler (1,8·s − 0,8·s²); 50 % ergeben so ~59 % bzw. 70 %.
    static func appliedStrength(_ l: PortraitLight, _ s: Double) -> Double {
        let s = max(0, min(1, s))
        switch l {
        case .natural: return 0
        case .studio, .highKeyMono: return pow(s, 0.75)
        case .contour, .stage, .stageMono: return 1.8 * s - 0.8 * s * s
        }
    }

    /// Gesichter für das Licht: nur breiter als ~15 % des Bildes und weniger als ~60° geneigt (CI = unten links).
    private func lightFaces(_ e: CGRect, _ depth: DepthMaps) -> [CGRect] {
        depth.faces.filter { $0.upright && $0.box.width > 0.15 }.map(\.box).map {
            CGRect(x: e.minX + $0.minX * e.width, y: e.minY + $0.minY * e.height, width: $0.width * e.width, height: $0.height * e.height)
        }
    }

    /// Weicher elliptischer Lichtfleck (1 innen → 0 außen) als Maske.
    private static func spot(_ r: CGRect, in e: CGRect, softness: CGFloat = 1) -> CIImage {
        let c = CIVector(x: r.midX, y: r.midY), rad = max(r.width, r.height) / 2
        let g = CIFilter.radialGradient()
        g.center = CGPoint(x: c.x, y: c.y); g.radius0 = Float(rad * (1 - 0.6 * softness)); g.radius1 = Float(rad)
        g.color0 = CIColor(red: 1, green: 1, blue: 1); g.color1 = CIColor(red: 0, green: 0, blue: 0)
        // Kreis auf Ellipse stauchen
        let sx = r.width / max(1, max(r.width, r.height)), sy = r.height / max(1, max(r.width, r.height))
        return g.outputImage!.transformed(by: CGAffineTransform(translationX: -r.midX, y: -r.midY)
            .concatenating(CGAffineTransform(scaleX: sx, y: sy)).concatenating(CGAffineTransform(translationX: r.midX, y: r.midY))).cropped(to: e)
    }

    private static func blend(_ a: CIImage, _ b: CIImage, mask: CIImage) -> CIImage {
        b.applyingFilter("CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: a, kCIInputMaskImageKey: mask])
    }
    private static func mono(_ img: CIImage) -> CIImage {
        img.applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 0, kCIInputContrastKey: 1.12])
    }

    /// Porträtlicht wie Fotos: Studio hellt das Gesicht auf (Wangen-Lichter, leichter Schatten unters Kinn), Kontur setzt
    /// Schatten an die Gesichtsseiten und dunkelt den Rand ab, Bühne stellt die Person vor Schwarz, High-Key Mono vor Weiß.
    /// Der Effekt wird nach der Stärke mit dem Bild gemischt; Schwarz/Weiß im Hintergrund hängt nur an der Personen-Maske.
    func portraitLight(_ input: CIImage, depth: DepthMaps, _ s: EditState) -> CIImage {
        let l = s.light
        guard l != .natural else { return input }
        let e = input.extent
        let st = Self.appliedStrength(l, s.strength(l))
        let faces = lightFaces(e, depth)
        var fx = input
        // Studio-Grundlage (für alle außer „Natürlich“): Gesicht aufhellen + Wangen-Kicker + Kinnschatten, Farben anreichern
        var faceMask = CIImage(color: .black).cropped(to: e)
        for f in faces {
            let ell = f.insetBy(dx: -f.width * 0.08, dy: -f.height * 0.12)
            faceMask = Self.spot(ell, in: e, softness: 0.8).applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: faceMask])
        }
        let bright = fx.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.35])
            .applyingFilter("CIHighlightShadowAdjust", parameters: ["inputShadowAmount": 0.35, "inputHighlightAmount": 0.95])
            .applyingFilter("CIVibrance", parameters: ["inputAmount": 0.15])
        fx = Self.blend(fx, bright, mask: faceMask)
        for f in faces {
            // Wangen-Lichter links/rechts unterhalb der Augen, Schatten unters Kinn
            for side in [0.28, 0.72] {
                let cheek = CGRect(x: f.minX + f.width * side - f.width * 0.16, y: f.minY + f.height * 0.25, width: f.width * 0.32, height: f.height * 0.24)
                fx = Self.blend(fx, fx.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.3]), mask: Self.spot(cheek, in: e))
            }
            let chin = CGRect(x: f.midX - f.width * 0.3, y: f.minY - f.height * 0.18, width: f.width * 0.6, height: f.height * 0.22)
            fx = Self.blend(fx, fx.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.35]), mask: Self.spot(chin, in: e))
        }
        if l == .contour || l == .stage || l == .stageMono {
            // Schatten an den Gesichtsseiten + Rand rund ums Gesicht abdunkeln, mehr lokaler Kontrast
            for f in faces {
                for x in [f.minX - f.width * 0.05, f.maxX - f.width * 0.25] {
                    let edge = CGRect(x: x, y: f.minY + f.height * 0.1, width: f.width * 0.3, height: f.height * 0.75)
                    fx = Self.blend(fx, fx.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.55]), mask: Self.spot(edge, in: e))
                }
            }
            var keep = faceMask
            if let m = depth.matte { keep = Self.fit(m, to: e).applyingFilter("CILightenBlendMode", parameters: [kCIInputBackgroundImageKey: faceMask]) }
            let dark = fx.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: -0.6])
            fx = Self.blend(dark, fx, mask: keep.applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: e.width / 60]).cropped(to: e))
            fx = fx.applyingFilter("CIUnsharpMask", parameters: [kCIInputRadiusKey: e.width / 120, kCIInputIntensityKey: 0.25])
        }
        // nach Stärke mischen
        var out = fx
        if st < 0.999 { out = input.applyingFilter("CIDissolveTransition", parameters: ["inputTargetImage": fx, kCIInputTimeKey: st]) }
        // Bühne: Hintergrund schwarz, High-Key: weiß – über die Personen-Maske (weiche Schwelle), unabhängig von der Stärke
        if l == .stage || l == .stageMono || l == .highKeyMono, let m = depth.matte {
            let person = Self.fit(m, to: e).applyingFilter("CIColorControls", parameters: [kCIInputContrastKey: 1.6])
                .applyingFilter("CIColorClamp").cropped(to: e)
            if l == .highKeyMono { out = out.applyingFilter("CIExposureAdjust", parameters: [kCIInputEVKey: 0.25]) }
            let ground = CIImage(color: l == .highKeyMono ? .white : .black).cropped(to: e)
            out = Self.blend(ground, out.applyingFilter("CISharpenLuminance", parameters: [kCIInputSharpnessKey: 0.3]), mask: person)
        }
        if l == .stageMono || l == .highKeyMono { out = Self.mono(out) }
        return out.cropped(to: e)
    }

    /// Bild auf ein Zielrechteck strecken (Tiefenkarte/Matte haben eine kleinere Auflösung als das Foto).
    static func fit(_ m: CIImage, to t: CGRect) -> CIImage {
        let s = m.extent
        return m.transformed(by: CGAffineTransform(translationX: -s.minX, y: -s.minY)
            .concatenating(CGAffineTransform(scaleX: t.width / s.width, y: t.height / s.height))
            .concatenating(CGAffineTransform(translationX: t.minX, y: t.minY)))
    }

    /// Tiefe der Person: Mittel der Tiefenkarte unter der Porträt-Matte, ohne Matte am größten Gesicht.
    /// Einmal je Foto gerechnet.
    private var focusCache: (CIImage, Double?)?
    private let focusLock = NSLock()
    private func focusDisparity(_ depth: DepthMaps) -> Double? {
        let disparity = depth.disparity, de = disparity.extent, ext = CIVector(cgRect: de)
        if let c = focusLock.withLock({ focusCache }), c.0 === disparity { return c.1 }
        var value: Double?
        if let matte = depth.matte {
            let m = Self.fit(matte, to: de)
            if let num = pixel(disparity.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: m])
                                .applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: ext])),
               let den = pixel(m.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: ext])), den[0] > 0.001 {
                value = Double(num[0] / den[0])
            }
        }
        if value == nil, let box = depth.faces.map(\.box).max(by: { $0.width * $0.height < $1.width * $1.height }) {
            // innere Hälfte des größten Gesichts auf der Tiefenkarte
            let r = CGRect(x: de.minX + (box.minX + box.width * 0.25) * de.width, y: de.minY + (box.minY + box.height * 0.25) * de.height,
                           width: box.width * 0.5 * de.width, height: box.height * 0.5 * de.height)
            value = pixel(disparity.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: r)])).map { Double($0[0]) }
        }
        focusLock.withLock { focusCache = (disparity, value) }
        return value
    }

    /// Liegt der Punkt auf der Person (Porträt-Matte)? Ohne Matte: ja.
    private func onPerson(_ depth: DepthMaps, at p: CGPoint) -> Bool {
        guard let m = depth.matte else { return true }
        let e = m.extent
        let r = CGRect(x: e.minX + p.x * e.width - 2, y: e.minY + (1 - p.y) * e.height - 2, width: 4, height: 4).intersection(e)
        guard !r.isEmpty else { return false }
        return (pixel(m.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: r)]))?[0] ?? 1) > 0.5
    }

    /// Fokus per Tippen wie Fotos: im Quadrat von etwa 20 % der Bildbreite um den Punkt wird das 75-%-Quantil der Nähe
    /// zur Schärfeebene (eher das Nähere im Ausschnitt, nicht der Mittelwert).
    private func tapDisparity(_ depth: DepthMaps, at p: CGPoint) -> Double? {
        let de = depth.disparity.extent
        let w = de.width * 0.2, h = min(de.height, w)
        let cx = de.minX + p.x * de.width, cy = de.minY + (1 - p.y) * de.height   // Core Image zählt von unten
        let r = CGRect(x: cx - w / 2, y: cy - h / 2, width: w, height: h).intersection(de).integral
        guard r.width >= 1, r.height >= 1 else { return nil }
        let n = Int(r.width) * Int(r.height)
        var px = [Float](repeating: 0, count: n * 4)
        context.render(depth.disparity, toBitmap: &px, rowBytes: Int(r.width) * 16, bounds: r, format: .RGBAf, colorSpace: nil)
        let vals = stride(from: 0, to: px.count, by: 4).map { px[$0] }.filter { $0.isFinite }.sorted()
        guard !vals.isEmpty else { return nil }
        return Double(vals[min(vals.count - 1, Int(Double(vals.count) * 0.75))])
    }

    /// Ein Pixel (RGBA float) aus einem 1×1-Ergebnis lesen.
    private func pixel(_ img: CIImage) -> [Float]? {
        var px = [Float](repeating: 0, count: 4)
        context.render(img, toBitmap: &px, rowBytes: 16, bounds: CGRect(x: img.extent.minX, y: img.extent.minY, width: 1, height: 1),
                       format: .RGBAf, colorSpace: nil)
        return px
    }

    /// Markierungen (PencilKit) über das Bild legen. Drawn on another crop, they move along with the photo.
    func markup(_ img: CIImage, data: Data, canvas: CGSize, _ s: EditState, photo: CGSize) -> CIImage {
        guard let drawing = try? PKDrawing(data: data), canvas.width > 0, canvas.height > 0 else { return img }
        let e = img.extent
        // size of the picture the drawing was made on, at this scale
        var drawnOn = e.size, move = CGAffineTransform.identity
        if let m = s.markupFrame, m != s.currentMarkupFrame {
            var old = s
            old.crop = m.crop; old.angle = m.angle; old.mirrored = m.mirrored; old.straighten = m.straighten
            let f = old.cropFrame(photo)
            drawnOn = CGSize(width: 2 * f.a, height: 2 * f.b)
            let a = EditState.placement(crop: m.crop, angle: m.angle, mirrored: m.mirrored, straighten: m.straighten, photo)
            let b = EditState.placement(crop: s.crop, angle: s.angle, mirrored: s.mirrored, straighten: s.straighten, photo)
            let t = Affine(d: -1, ty: 2 * f.b).then(a.inverse).then(b).then(Affine(d: -1, ty: Double(e.height)))
            move = CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty)
        }
        guard let cg = Self.ink(drawing, canvas: canvas, scale: drawnOn.width / canvas.width) else { return img }
        let over = CIImage(cgImage: cg)
            .transformed(by: CGAffineTransform(scaleX: drawnOn.width / CGFloat(cg.width), y: drawnOn.height / CGFloat(cg.height)).concatenating(move))
            .transformed(by: CGAffineTransform(translationX: e.minX, y: e.minY))
        return over.composited(over: img).cropped(to: e)
    }

    /// The drawing in the colours it was drawn with (in dark mode PencilKit would turn black ink white).
    private static func ink(_ d: PKDrawing, canvas: CGSize, scale: CGFloat) -> CGImage? {
        let r = CGRect(origin: .zero, size: canvas)
        #if canImport(UIKit)
        var out: CGImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent { out = d.image(from: r, scale: scale).cgImage }
        return out
        #else
        return d.image(from: r, scale: scale).cgImage(forProposedRect: nil, context: nil, hints: nil)
        #endif
    }

    /// Begradigen (dreht und vergrößert, damit keine Ecken leer bleiben) + Perspektive.
    private func geometry(_ input: CIImage, _ s: EditState) -> CIImage {
        var img = input
        let e = img.extent
        if s.perspV != 0 || s.perspH != 0 {
            let dv = CGFloat(s.perspV) * e.width * 0.18, dh = CGFloat(s.perspH) * e.height * 0.18
            let f = CIFilter.perspectiveTransform(); f.inputImage = img
            f.topLeft = CGPoint(x: e.minX + max(0, dv), y: e.maxY - max(0, -dh))
            f.topRight = CGPoint(x: e.maxX - max(0, dv), y: e.maxY - max(0, dh))
            f.bottomLeft = CGPoint(x: e.minX + max(0, -dv), y: e.minY + max(0, -dh))
            f.bottomRight = CGPoint(x: e.maxX - max(0, -dv), y: e.minY + max(0, dh))
            if let out = f.outputImage {
                // leere Ränder abschneiden, dann auf Ausgangsgröße bringen
                let inset = e.insetBy(dx: abs(dv), dy: abs(dh))
                img = out.cropped(to: inset).transformed(by: CGAffineTransform(translationX: -inset.minX, y: -inset.minY))
                    .transformed(by: CGAffineTransform(scaleX: e.width / inset.width, y: e.height / inset.height))
            }
        }
        if s.straighten != 0 {
            let f = CIFilter.straighten(); f.inputImage = img; f.angle = Float(-s.straighten * .pi / 180)
            img = (f.outputImage ?? img).cropped(to: img.extent)
        }
        return img
    }

    func color(_ input: CIImage, _ s: EditState) -> CIImage {
        var img = input
        let extent = img.extent
        let v = s.value
        // Radien in Pixeln an die Bildgröße koppeln, damit Vorschau (≈1440 px) und Endfassung gleich aussehen
        let k = max(extent.width, extent.height) / 1440

        if v(.exposure) != 0 { let f = CIFilter.exposureAdjust(); f.inputImage = img; f.ev = Float(v(.exposure) * 1.2); img = f.outputImage ?? img }

        // Brillanz hellt Schatten auf und holt Lichter zurück; Glanzlichter ↓ / Schatten über Licht-Schatten-Ausgleich
        let shadow = v(.shadows) * 0.75 + v(.brilliance) * 0.45
        let highlight = 1 - max(0, -v(.highlights)) * 0.9 - max(0, v(.brilliance)) * 0.35
        if shadow != 0 || highlight != 1 {
            let f = CIFilter.highlightShadowAdjust(); f.inputImage = img
            f.shadowAmount = Float(min(1, max(-1, shadow))); f.highlightAmount = Float(min(1, max(0, highlight)))
            img = f.outputImage ?? img
        }

        // Glanzlichter ↑, Brillanz ↓ (Lichter heller) und Schwarzpunkt über eine Tonkurve
        let hlUp = max(0, v(.highlights)) * 0.5 + max(0, -v(.brilliance)) * 0.2, bp = v(.blackPoint) * 0.1
        if hlUp != 0 || bp != 0 {
            func curve(_ x: Double) -> Double {
                var y = bp > 0 ? max(0, (x - bp) / (1 - bp)) : -bp + x * (1 + bp)
                y += hlUp * 4 * y * y * (1 - y)
                return min(1, max(0, y))
            }
            let f = CIFilter.toneCurve(); f.inputImage = img
            let xs = [0, 0.25, 0.5, 0.75, 1.0].map { CGPoint(x: $0, y: curve($0)) }
            f.point0 = xs[0]; f.point1 = xs[1]; f.point2 = xs[2]; f.point3 = xs[3]; f.point4 = xs[4]
            img = f.outputImage ?? img
        }

        // Brillanz ↓ macht kontrastreicher, ↑ etwas flacher – wie bei Apple
        let contrast = v(.contrast) * 0.3 - v(.brilliance) * 0.08
        if contrast != 0 || v(.saturation) != 0 {
            let f = CIFilter.colorControls(); f.inputImage = img
            f.contrast = Float(1 + contrast); f.saturation = Float(1 + v(.saturation))
            img = f.outputImage ?? img
        }
        // Helligkeit wirkt auf die Mitteltöne, nicht als platte Aufhellung
        if v(.brightness) != 0 { let f = CIFilter.gammaAdjust(); f.inputImage = img; f.power = Float(1 - v(.brightness) * 0.4); img = f.outputImage ?? img }
        if v(.vibrance) != 0 { let f = CIFilter.vibrance(); f.inputImage = img; f.amount = Float(v(.vibrance)); img = f.outputImage ?? img }
        if v(.warmth) != 0 || v(.tint) != 0 { img = temperature(img, warm: v(.warmth), tint: v(.tint)) }
        if v(.noiseReduction) > 0 {
            let f = CIFilter.noiseReduction(); f.inputImage = img.clampedToExtent(); f.noiseLevel = Float(v(.noiseReduction) * 0.04); f.sharpness = 0.4
            img = f.outputImage?.cropped(to: extent) ?? img
        }
        // Auflösung (Definition) = lokaler Kontrast: Unscharfmaske mit großem Radius
        if v(.definition) != 0 {
            let f = CIFilter.unsharpMask(); f.inputImage = img.clampedToExtent(); f.radius = Float(24 * k); f.intensity = Float(v(.definition) * 0.35)
            img = f.outputImage?.cropped(to: extent) ?? img
        }
        if v(.sharpness) > 0 {
            let f = CIFilter.sharpenLuminance(); f.inputImage = img.clampedToExtent(); f.sharpness = Float(v(.sharpness) * 0.8); f.radius = Float(1.6 * k)
            img = f.outputImage?.cropped(to: extent) ?? img
        }
        if v(.vignette) != 0 {
            // Vignette folgt dem Bildformat (elliptisch): kurz quadratisch stauchen, abdunkeln, zurückstrecken
            let sx = extent.height / extent.width
            let f = CIFilter.vignette(); f.inputImage = img.transformed(by: CGAffineTransform(scaleX: sx, y: 1))
            f.intensity = Float(v(.vignette) * 1.2); f.radius = 1.4
            img = f.outputImage?.transformed(by: CGAffineTransform(scaleX: 1 / sx, y: 1)) ?? img
        }
        img = photoStyle(img, s)
        if s.filter != .original {
            let filtered = filter(img, s.filter)
            if s.filterAmount >= 0.999 { img = filtered }
            else { let f = CIFilter.dissolveTransition(); f.inputImage = img; f.targetImage = filtered; f.time = Float(s.filterAmount); img = f.outputImage ?? img }
        }
        return img.cropped(to: extent)
    }

    /// Fotografischer Stil: Grundstimmung, dann Ton (Tiefe der Schatten/Kontrast) und Farbe (Sättigung),
    /// Palette blendet die Stilfarben zwischen Original (0) und voll (1).
    func photoStyle(_ input: CIImage, _ s: EditState) -> CIImage {
        guard s.hasStyle else { return input }
        let b = s.style.base
        var img = input
        if b.warm != 0 || b.tint != 0 { img = temperature(img, warm: b.warm, tint: b.tint) }
        let sat = 1 + b.sat + s.styleColor * 0.45
        let con = 1 + b.con + s.styleTone * 0.22
        let cc = CIFilter.colorControls(); cc.inputImage = img; cc.saturation = Float(b.mono ? 0 : max(0, sat)); cc.contrast = Float(con)
        img = cc.outputImage ?? img
        // Ton: negativ hellt Schatten auf (flacher, „ruhig“), positiv vertieft sie
        let lift = b.lift - s.styleTone * 0.25
        if lift != 0 {
            let f = CIFilter.highlightShadowAdjust(); f.inputImage = img
            f.shadowAmount = Float(max(-1, min(1, lift))); f.highlightAmount = 1
            img = f.outputImage ?? img
        }
        if s.styleColor > 0, !b.mono { let v = CIFilter.vibrance(); v.inputImage = img; v.amount = Float(s.styleColor * 0.4); img = v.outputImage ?? img }
        if s.stylePalette < 0.999 {
            let f = CIFilter.dissolveTransition(); f.inputImage = input; f.targetImage = img; f.time = Float(s.stylePalette)
            img = f.outputImage ?? img
        }
        // Größen relativ zur Bildbreite, damit Vorschau und volle Auflösung gleich aussehen
        let ext = input.extent, unit = max(ext.width, ext.height) / 1500
        if abs(s.styleTexture) > 0.005 {
            if s.styleTexture > 0 {   // feiner lokaler Kontrast (Haut, Stoff, Blätter)
                let f = CIFilter.unsharpMask(); f.inputImage = img.clampedToExtent(); f.radius = Float(2.5 * unit); f.intensity = Float(s.styleTexture * 0.9)
                img = f.outputImage?.cropped(to: ext) ?? img
            } else {                  // weicher: feine Details leicht glätten
                let blur = img.clampedToExtent().applyingGaussianBlur(sigma: 1.6 * unit).cropped(to: ext)
                let f = CIFilter.dissolveTransition(); f.inputImage = img; f.targetImage = blur; f.time = Float(-s.styleTexture * 0.7)
                img = f.outputImage ?? img
            }
        }
        if s.styleGrain > 0.005 {
            // Filmkorn: feste Zufallsstruktur (gleich bei jedem Rendern), grau, per „Weiches Licht“ eingemischt
            let n = CIFilter.randomGenerator().outputImage!
                .transformed(by: CGAffineTransform(scaleX: max(1, unit * 1.2), y: max(1, unit * 1.2)))
                .transformed(by: CGAffineTransform(translationX: ext.minX, y: ext.minY))
            let a = CGFloat(s.styleGrain * 0.55)
            let m = CIFilter.colorMatrix(); m.inputImage = n
            // nur der Rotkanal als Grauwert, um 0,5 zentriert und auf die Stärke gedämpft
            m.rVector = CIVector(x: a, y: 0, z: 0, w: 0); m.gVector = CIVector(x: a, y: 0, z: 0, w: 0); m.bVector = CIVector(x: a, y: 0, z: 0, w: 0)
            m.aVector = CIVector(x: 0, y: 0, z: 0, w: 0); m.biasVector = CIVector(x: 0.5 - a / 2, y: 0.5 - a / 2, z: 0.5 - a / 2, w: 1)
            if let grain = m.outputImage?.cropped(to: ext) {
                let f = CIFilter.softLightBlendMode(); f.inputImage = grain; f.backgroundImage = img
                img = f.outputImage ?? img
            }
        }
        return img.cropped(to: input.extent)
    }

    /// Was „Auto“ vorschlägt – als Werte pro Regler (wie Apple, damit man sie danach verfeinern kann).
    /// The rules are in `AutoTone`; Apple's own enhancement (`autoAdjustmentFilters`: histogram, faces) has a say in shadows, vibrance
    /// and skin. `base`: the photo with its AI edits. Takes a moment (faces): never on the main thread.
    func autoValues(for base: CIImage) -> [Adjust: Double] {
        let e = base.extent
        guard e.width > 4, e.height > 4 else { return [:] }
        func small(_ edge: CGFloat) -> CIImage {
            let k = min(1, edge / max(e.width, e.height)), w = max(1, (e.width * k).rounded(.down)), h = max(1, (e.height * k).rounded(.down))
            return Self.toOrigin(base).clampedToExtent().transformed(by: CGAffineTransform(scaleX: w / e.width, y: h / e.height), highQualityDownsample: true)
                .cropped(to: CGRect(x: 0, y: 0, width: w, height: h))
        }
        let tiny = small(128), w = Int(tiny.extent.width), h = Int(tiny.extent.height)
        guard w > 4, h > 4 else { return [:] }
        var px = [UInt8](repeating: 0, count: w * h * 4)
        context.render(tiny, toBitmap: &px, rowBytes: w * 4, bounds: tiny.extent, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        // what one step of our two colour sliders does to grey
        func cast(_ p: [Float]) -> (warm: Double, green: Double) {
            let c = p.prefix(3).map { log2(Double(max(0.0005, $0))) }
            return (c[0] - c[2], (c[0] + c[2]) / 2 - c[1])
        }
        let grey = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5)).cropped(to: CGRect(x: 0, y: 0, width: 4, height: 4))
        var light = AutoTone.Colour()
        if let n = pixel(grey), let a = pixel(temperature(grey, warm: 0.2, tint: 0)), let b = pixel(temperature(grey, warm: 0, tint: 0.2)) {
            light.warmth = (cast(a).warm - cast(n).warm) / 0.2; light.tint = (cast(b).green - cast(n).green) / 0.2
        }
        var apple = AutoTone.Apple()
        let photo = small(1024)
        for f in photo.autoAdjustmentFilters(options: [.enhance: true, .redEye: false]) {
            switch f.name {
            case "CIVibrance": apple.vibrance = (f.value(forKey: "inputAmount") as? NSNumber)?.doubleValue
            case "CIHighlightShadowAdjust": apple.shadows = (f.value(forKey: "inputShadowAmount") as? NSNumber)?.doubleValue
            case "CIFaceBalance":
                f.setValue(photo, forKey: kCIInputImageKey)
                func mean(_ i: CIImage) -> [Float]? { pixel(i.applyingFilter("CIAreaAverage", parameters: [kCIInputExtentKey: CIVector(cgRect: photo.extent)])) }
                if let to = f.outputImage.flatMap(mean), let from = mean(photo) {
                    apple.skin = (cast(to).warm - cast(from).warm, cast(to).green - cast(from).green)
                }
            default: break
            }
        }
        return AutoTone.values(px, width: w, height: h, colour: light, apple: apple)
    }

    private func temperature(_ img: CIImage, warm: Double, tint: Double) -> CIImage {
        let f = CIFilter.temperatureAndTint(); f.inputImage = img
        // The filter turns the light `neutral` into `targetNeutral`: treating the photo as taken in bluer light than
        // it was makes it warmer. Up to 2.0.11 both were swapped, so “warmer” cooled the photo down.
        f.neutral = CIVector(x: 6500 + warm * 2500, y: tint * 60)
        f.targetNeutral = CIVector(x: 6500, y: 0)
        return f.outputImage ?? img
    }

    private func filter(_ img: CIImage, _ p: PhotoFilter) -> CIImage {
        func controls(_ i: CIImage, sat: Double, con: Double) -> CIImage {
            let f = CIFilter.colorControls(); f.inputImage = i; f.saturation = Float(sat); f.contrast = Float(con); return f.outputImage ?? i
        }
        func effect(_ name: String) -> CIImage { CIFilter(name: name, parameters: [kCIInputImageKey: img])?.outputImage ?? img }
        switch p {
        case .original: return img
        case .vivid: return controls(img, sat: 1.25, con: 1.08)
        case .vividWarm: return temperature(controls(img, sat: 1.2, con: 1.08), warm: 0.35, tint: 0)
        case .vividCool: return temperature(controls(img, sat: 1.2, con: 1.08), warm: -0.35, tint: 0)
        case .dramatic: return controls(img, sat: 0.85, con: 1.3)
        case .dramaticWarm: return temperature(controls(img, sat: 0.9, con: 1.3), warm: 0.4, tint: 0)
        case .dramaticCool: return temperature(controls(img, sat: 0.9, con: 1.3), warm: -0.4, tint: 0)
        case .mono: return effect("CIPhotoEffectMono")
        case .silvertone: return effect("CIPhotoEffectTonal")
        case .noir: return effect("CIPhotoEffectNoir")
        }
    }

    /// In Display P3 like the camera's photos (without a colour space Core Image cuts down to sRGB).
    private static let space = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    func cgImage(_ img: CIImage) -> CGImage? {
        context.createCGImage(img, from: img.extent.integral, format: .RGBA8, colorSpace: Self.space)
    }

    /// Endfassung als JPEG, Metadaten (Datum, Ort, Kamera) vom Original übernommen.
    func jpeg(_ img: CIImage, originalData: Data, shine: HDRShine? = nil) -> Data? {
        guard let cg = cgImage(img) else { return nil }
        var props: [CFString: Any] = [:]
        if let src = CGImageSourceCreateWithData(originalData as CFData, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] { props = p }
        props[kCGImagePropertyOrientation] = 1
        if var tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { tiff[kCGImagePropertyTIFFOrientation] = 1; props[kCGImagePropertyTIFFDictionary] = tiff }
        if var exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = cg.width; exif[kCGImagePropertyExifPixelYDimension] = cg.height
            props[kCGImagePropertyExifDictionary] = exif
        }
        props[kCGImagePropertyPixelWidth] = cg.width; props[kCGImagePropertyPixelHeight] = cg.height
        if let shine {
            var p = props
            // Apple's older way of noting the brightness, for the gain map of the original: this file gets its own
            if var maker = p[kCGImagePropertyMakerAppleDictionary] as? [String: Any] { maker["33"] = nil; maker["48"] = nil; p[kCGImagePropertyMakerAppleDictionary] = maker }
            let flat = CIImage(cgImage: cg), named = Dictionary(uniqueKeysWithValues: p.map { ($0.key as String as AnyHashable, $0.value) })
            if let d = context.jpegRepresentation(of: flat.settingProperties(named), colorSpace: Self.space, options: [
                .hdrImage: Self.bright(flat, shine), CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): 0.92]) { return d }
        }
        props[kCGImageDestinationLossyCompressionQuality] = 0.92
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, cg, props as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }
}

