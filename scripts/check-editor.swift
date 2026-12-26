import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if RENDER
import CoreImage
import PencilKit
#endif

// The editor's maths, without a simulator:
//   swiftc App/Editor/EditState.swift App/Editor/CropMath.swift App/Editor/DialScale.swift scripts/check-editor.swift
// On a Mac add App/Editor/{EditRenderer,HDREdit,AIEdit,AIPatches}.swift, App/Viewer/HDRPhoto.swift and -D RENDER: then every slider's direction, the crop and the pictures
// of edits saved by earlier versions are checked in real pixels too.

#if !canImport(Darwin)
extension String { init(localized s: String) { self = s } }
#endif

@main
enum CheckEditor {
    nonisolated(unsafe) static var checks = 0
    static func check(_ ok: @autoclosure () -> Bool, _ what: @autoclosure () -> String, line: Int = #line) {
        checks += 1
        guard ok() else { print("FAILED line \(line): \(what())"); exit(1) }
    }
    static func near(_ a: Double, _ b: Double, _ e: Double = 1e-6) -> Bool { abs(a - b) <= e }

    static func main() throws {
        dial(); history(); try canvas(); try fuzz(); auto(); crop(); turns(); markup(); try saved()
        #if RENDER
        Pixels.run()
        #endif
        print("Passed", checks, "editor checks")
    }

    struct Dice: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }
    /// One thing a finger can do in the editor
    static func touch(_ s: inout EditState, _ size: CGSize, _ d: inout Dice) {
        let photo = s.canvasSize(size)
        func some(_ r: ClosedRange<Double>) -> Double { Double.random(in: r, using: &d) }
        switch Int.random(in: 0..<14, using: &d) {
        case 0: s.rotateLeft()
        case 1: s.flip()
        case 2, 3:
            if Bool.random(using: &d) { s.straighten = some(-45...45) } else { s.perspV = some(-1...1); s.perspH = some(-1...1) }
            var f = s.cropFrame(photo); f.turn = s.straighten * .pi / 180
            s.setCropFrame(s.cropSpace(photo).fit(f), photo)
        case 4, 5:
            let f = s.cropFrame(photo), space = s.cropSpace(photo), far = Double(max(photo.width, photo.height))
            let edges: [CropSpace.Edge] = [.near, .none, .far]
            let g = space.resize(f, x: edges.randomElement(using: &d)!, y: edges.randomElement(using: &d)!, by: CropPoint(some(-far...far), some(-far...far)),
                                 ratio: Bool.random(using: &d) ? some(0.3...3) : nil, least: 20)
            s.setCropFrame(g, photo)
        case 6: s.setCropFrame(s.cropSpace(photo).largest(ratio: some(0.2...5), near: s.cropFrame(photo)), photo)
        case 7: s.resetGeometry()
        case 8: s.filter = PhotoFilter.allCases.randomElement(using: &d)!; s.filterAmount = some(0...1)
        case 9, 10: let a = Adjust.allCases.randomElement(using: &d)!; s.values[a] = some(a.range)
        case 11: s.style = PhotoStyle.allCases.randomElement(using: &d)!; s.styleTone = some(-1...1); s.styleColor = some(-1...1)
        case 12: s.auto.toggle()
        default:
            guard (s.patches ?? []).count < 3 else { return }
            var wide = s
            let f = s.cropFrame(photo)
            wide.setCropFrame(s.cropSpace(photo, margin: 0.5).fit(f.scaled(some(1...1.6))), photo)
            s.patches = (s.patches ?? []) + [AIPatch(id: "x\(Int.random(in: 0...99, using: &d))", area: EditState.unit, strokes: [], canvas: AICanvas(wide))]
            s.resetGeometry()
        }
    }
    /// Thousands of edits in any order: the frame never leaves the photo, undo and redo find every step again, and what is saved is read
    /// back the same.
    static func fuzz() throws {
        for seed in 1...150 as ClosedRange<UInt64> {
            var d = Dice(s: seed)
            let size = CGSize(width: Double.random(in: 40...6000, using: &d).rounded(), height: Double.random(in: 40...6000, using: &d).rounded())
            var s = EditState(), h = EditHistory(s), steps = [s]
            for _ in 0..<60 {
                let before = s
                touch(&s, size, &d)
                let photo = s.canvasSize(size), f = s.cropFrame(photo)
                check(s.cropSpace(photo).contains(f, slack: 1), "seed \(seed): the frame stays on the photo \(f) in \(photo)")
                check(f.a > 0 && f.b > 0 && f.a.isFinite && f.b.isFinite && f.center.x.isFinite, "seed \(seed): a frame has a size \(f)")
                check(photo.width >= 1 && photo.height >= 1 && photo.width < 200_000, "seed \(seed): canvas \(photo)")
                let m = s.shown(photo), p = CGPoint(x: Double.random(in: 0...1, using: &d), y: Double.random(in: 0...1, using: &d)), q = m.fromPhoto(m.toPhoto(p))
                if s.perspV == 0, s.perspH == 0 { check(near(q.x, p.x, 1e-4) && near(q.y, p.y, 1e-4), "seed \(seed): there and back \(p) \(q)") }
                if s != before { steps.append(s); check(EditState.change(before, s) != nil || s.markup == before.markup, "named") }
                h.commit(s)
            }
            for want in steps.dropLast().reversed() { check(h.undo(from: h.committed) == want, "seed \(seed): undo") }
            check(!h.canUndo && h.undo(from: h.committed) == nil, "nothing before the start")
            for want in steps.dropFirst() { check(h.redo() == want, "seed \(seed): redo") }
            check(!h.canRedo, "nothing after the end")
            let back = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s))
            check(back == s, "seed \(seed): read back")
        }
    }

    /// Extend and Reframe
    static func canvas() throws {
        let size = CGSize(width: 4000, height: 3000), whole = EditState().cropFrame(size), space = CropSpace(width: 4000, height: 3000)
        check(space.beyond(whole).allSatisfy { abs($0) < 1e-6 }, "the whole photo ends at its edges")
        let more = space.beyond(whole.moving(right: 500))
        check(near(more[1], 500, 1e-6) && more[3] < 1e-6 && more[0] < 1e-6, "right side \(more)")
        let loose = CropSpace(width: 4000, height: 3000, margin: 0.5)
        check(loose.contains(whole.scaled(1.9)) && !loose.contains(whole.scaled(2.1)), "room around the photo")
        var s = EditState()
        s.setCropFrame(whole.moving(right: 1000), size)
        check(AICanvas(s).size(size) == CGSize(width: 5000, height: 3000), "larger canvas")
        s.patches = [AIPatch(id: "a", area: EditState.unit, strokes: [], canvas: AICanvas(s))]
        check(s.isExtended && s.canvasSize(size) == CGSize(width: 5000, height: 3000), "everything later counts from it")
        let back = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s))
        check(back == s, "kept")
        let old = try JSONDecoder().decode(AIPatch.self, from: Data(#"{"id":"a","area":[[0,0],[1,1]],"strokes":[]}"#.utf8))
        check(old.canvas == nil, "edits of earlier versions")
        var a = EditState(), b = EditState()
        b.angle = 90; check(EditState.change(a, b) == "Rotation", "names what undo takes back")
        b = a; b.filter = .vivid; check(EditState.change(a, b) == "Change Filter", "filter")
        a.video = VideoTrim(); b = a; b.video?.speed = 0.5; check(EditState.change(a, b) == "Speed", "speed")
        check(EditState.change(a, a) == nil, "nothing")
        let trim = try JSONDecoder().decode(VideoTrim.self, from: Data(#"{"start":1}"#.utf8))
        check(trim.speed == nil && trim.start == 1, "trims of earlier versions")
    }

    static func dial() {
        for r in [-1.0...1.0, 0.0...1.0] {
            let d = DialScale(range: r)
            for i in Int(r.lowerBound * 100)...Int(r.upperBound * 100) {
                let v = Double(i) / 100
                check(abs(i) == 1 || near(d.value(d.offset(v)), v), "dial round trip \(v)")
            }
            check(d.value(-500) == r.lowerBound && d.value(9999) == r.upperBound, "dial ends")
            check(d.value(d.offset(0) + 1) == 0, "0 holds")
        }
        let d = DialScale()
        check(d.tick(from: 0.04, to: 0.05) == .mark && d.tick(from: 0.05, to: 0.06) == .none, "tick per mark")
        check(d.tick(from: 0.03, to: 0) == .stop && d.tick(from: -0.02, to: 0.02) == .stop && d.tick(from: 0.98, to: 1) == .stop, "stop")
        check(d.tick(from: 0, to: 0) == .none, "rest")
    }

    static func history() {
        var h = EditHistory(0)
        for i in 1...3 { h.commit(i) }
        h.commit(3)
        check(h.undoSteps == [0, 1, 2], "one step per commit")
        check(h.undo(from: 3) == 2, "undo"); h.commit(2)
        check(h.canRedo && h.redo() == 3, "redo survives undo's own commit")
        check(h.undo(from: 9) == 3 && h.redo() == 9, "an unfinished change is kept")
        _ = h.undo(from: 9); h.commit(7)
        check(!h.canRedo, "a new change ends redo")
    }

    static func auto() {
        func photo(_ c: (Double, Double) -> (Double, Double, Double)) -> [Adjust: Double] {
            var px = [UInt8]()
            for y in 0..<96 { for x in 0..<128 { let v = c(Double(x) / 127, Double(y) / 95); for k in [v.0, v.1, v.2, 1] { px.append(UInt8(min(255, max(0, k * 255)))) } } }
            return AutoTone.values(px, width: 128, height: 96)
        }
        let L = AutoTone.linear, E = AutoTone.encoded
        func grey(_ a: Double, _ b: Double) -> [Adjust: Double] { photo { x, _ in let v = a + (b - a) * x; return (v, v, v) } }
        check((grey(0, 0.4)[.exposure] ?? 0) > 0.3, "a dark photo gets lighter \(grey(0, 0.4))")
        check(grey(0.02, 0.98).values.allSatisfy { abs($0) <= 0.12 }, "a good one stays \(grey(0.02, 0.98))")
        check((grey(0.7, 1)[.exposure] ?? 0) >= -0.08 && (grey(0.7, 1)[.blackPoint] ?? 0) < 0.1, "snow stays white \(grey(0.7, 1))")
        let haze = grey(0.35, 0.65)
        check((haze[.blackPoint] ?? 0) > 0.5 && (haze[.contrast] ?? 0) > 0.2, "haze goes \(haze)")
        check(photo { _, _ in (0.4, 0.4, 0.4) }.isEmpty, "an even surface has nothing to correct")
        let night = photo { x, y in x > 0.48 && x < 0.52 && y > 0.48 && y < 0.54 ? (1, 0.9, 0.6) : (0.04, 0.04, 0.05) }
        check((night[.exposure] ?? 0) <= 0.35 && (night[.shadows] ?? 0) < 0.1, "night stays night \(night)")
        func cast(_ r: Double, _ g: Double, _ b: Double) -> [Adjust: Double] { photo { x, _ in let v = L(0.1 + 0.75 * x); return (E(v * r), E(v * g), E(v * b)) } }
        check((cast(0.85, 1, 1.25)[.warmth] ?? 0) > 0.05 && (cast(1.2, 1, 0.85)[.warmth] ?? 0) < -0.05, "cold light gets warmer, warm light colder")
        check((cast(0.88, 1.1, 0.88)[.tint] ?? 0) > 0.05 && cast(1, 1, 1)[.warmth] == nil, "green goes; without a cast nothing \(cast(0.88, 1.1, 0.88))")
        let wall = photo { x, y in x < 0.35 ? (0.8, 0.8, 0.8) : (0.85 - 0.3 * y, 0.78 - 0.3 * y, 0.6 - 0.2 * y) }
        check(abs(wall[.warmth] ?? 0) < 0.05, "a yellow wall under white clouds stays yellow \(wall)")
        let sunset = photo { _, y in y < 0.6 ? (0.35 + 0.55 * y, 0.12 + 0.4 * y, 0.1) : (0.08, 0.05, 0.04) }
        check(sunset[.warmth] == nil && (sunset[.exposure] ?? 0) < 0.5, "a sunset stays warm \(sunset)")
        check(photo { x, _ in (x, x, x) }[.vibrance] == nil, "no colour in black and white")
        for a in stride(from: 0.0, to: 0.9, by: 0.1) {
            for (k, v) in grey(a, 1) { check(k.range.contains(v), "auto in range") }
        }
    }

    static func crop() {
        for (w, h) in [(4000.0, 3000.0), (3000, 4000), (1000, 1000), (9000, 2000)] {
            for vertical in [-1.0, -0.3, 0, 0.6, 1] { for horizontal in [-1.0, 0, 0.7] {
                let s = CropSpace(width: w, height: h, vertical: vertical, horizontal: horizontal)
                check(s.contains(CropFrame(a: 1, b: 1)), "the middle is always on the photo")
                for deg in stride(from: -45.0, through: 45, by: 15) {
                    let full = CropFrame(a: w / 2, b: h / 2, turn: deg * .pi / 180)
                    let f = s.fit(full)
                    check(s.contains(f), "fit stays on the photo"); check(near(f.a / f.b, w / h, 1e-3), "fit keeps the ratio")
                    check(f.a > w * 0.05, "fit is not tiny")
                    check(!s.contains(f.scaled(1.02)) || f == full || s.fit(f.scaled(1.02)).a > f.a, "fit is the largest")
                    // moving a small frame anywhere ends inside, at an unchanged size
                    let small = f.scaled(0.3)
                    for dx in [-1.0, 0, 1] { for dy in [-1.0, 1] {
                        var m = small; m.center = m.center + CropPoint(dx * w, dy * h)
                        let g = s.fit(m)
                        check(s.contains(g) && near(g.a, small.a, 1e-6), "pan only moves")
                        for x in [CropSpace.Edge.near, .far, .none] { for y in [CropSpace.Edge.near, .far, .none] {
                            for ratio in [nil, 1.0, 1.5] as [Double?] {
                                var start = small
                                if let ratio { start = s.fit(CropFrame(center: small.center, a: small.b * ratio, b: small.b, turn: small.turn)) }
                                let r = s.resize(start, x: x, y: y, by: .init(dx * w, dy * h * 0.2), ratio: ratio, least: 50)
                                check(s.contains(r), "resize stays on the photo")
                                check(r.a >= 24.9 && r.b >= 24.9, "resize keeps a least size \(r)")
                                if let ratio { check(near(r.a / r.b, ratio, 1e-3), "resize keeps the ratio") }
                            }
                        } }
                    } }
                }
            } }
        }
        // the opposite corner does not move
        let s = CropSpace(width: 4000, height: 3000)
        let f = CropFrame(a: 500, b: 400), g = s.resize(f, x: .far, y: .near, by: .init(100, -50), ratio: nil, least: 50)
        check(near(g.center.x - g.a, -500) && near(g.center.y + g.b, 400) && near(g.a, 550) && near(g.b, 425), "corner drag")
        // 45° in a square: the largest upright square has half the diagonal
        let q = CropSpace(width: 1000, height: 1000).fit(CropFrame(a: 500, b: 500, turn: .pi / 4))
        check(near(q.a, 500 / 2.0.squareRoot(), 0.01), "45°")
        check(near(s.largest(ratio: 1, near: f).a, 1500, 0.01), "square")
        // vertical + narrows the top, horizontal + narrows the right side
        let v = CropSpace(width: 1000, height: 1000, vertical: 1), z = CropSpace(width: 1000, height: 1000, horizontal: 1)
        check(v.corners[1].x < v.corners[2].x && z.corners[1].y > z.corners[0].y, "perspective direction")
    }

    static func turns() {
        let size = CGSize(width: 4000, height: 3000)
        var s = EditState()
        s.crop = CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4); s.straighten = 10; s.perspV = 0.4; s.perspH = -0.2
        let start = s
        for flip in [false, true] {
            s = start; if flip { s.flip(); s.flip(); check(s == start, "flip twice"); s.flip() }
            let before = s.cropFrame(size)
            for _ in 0..<4 {
                let a = s.cropFrame(size), inside = s.cropSpace(size).contains(a)
                s.rotateLeft()
                let b = s.cropFrame(size)
                check(near(b.center.x, a.center.y, 1e-6) && near(b.center.y, -a.center.x, 1e-6) && near(a.a, b.b) && near(a.turn, b.turn), "a quarter to the left on the screen")
                check(inside && s.cropSpace(size).contains(b), "still on the photo")
            }
            let after = s.cropFrame(size)
            check(near(before.center.x, after.center.x) && near(before.a, after.a), "four quarters")
        }
        s = EditState(); s.straighten = 20
        s.setCropFrame(s.cropSpace(size).fit(s.cropFrame(size)), size)
        let f = s.cropFrame(size)
        s.setCropFrame(f, size)
        check(near(s.cropFrame(size).a, f.a, 1e-6), "frame round trip")
        s.resetGeometry(); check(s.isIdentity, "reset")
    }

    static func markup() {
        let size = CGSize(width: 4000, height: 3000), unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        let plain = EditState.placement(crop: unit, angle: 0, mirrored: false, straighten: 0, size)
        check(near(plain.apply(.init(7, 9)).x, 7) && near(plain.apply(.init(7, 9)).y, 9), "whole photo")
        let left = EditState.placement(crop: unit, angle: 270, mirrored: false, straighten: 0, size)   // to the left
        check(near(left.apply(.init(4000, 0)).x, 0) && near(left.apply(.init(4000, 0)).y, 0), "top right goes to the top left")
        let odd = EditState.placement(crop: CGRect(x: 0.2, y: 0.1, width: 0.5, height: 0.3), angle: 90, mirrored: true, straighten: 12, size)
        let p = odd.then(odd.inverse).apply(.init(123, 456))
        check(near(p.x, 123, 1e-6) && near(p.y, 456, 1e-6), "inverse")
    }

    static func saved() throws {
        // new round trip
        var s = EditState()
        s.values = [.exposure: 0.2, .warmth: -0.4]; s.filter = .vividWarm; s.straighten = 5; s.perspH = 0.3
        s.disabled = [.exposure]; s.markupFrame = MarkupFrame(crop: s.crop, angle: 90, mirrored: true, straighten: 2)
        s.video = VideoTrim(start: 1, end: 4, muted: true, slowStart: 1.5, slowEnd: 3)
        let again = try JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s))
        check(again == s, "state round trip")

        // as 2.0.11 wrote it: no versions, straighten on the cropped picture, warmth the wrong way round
        let old = """
        {"values":["warmth",0.5,"exposure",0.1],"auto":false,"autoValues":[],"autoStrength":0,"disabled":[],"filter":"dramaticCool",
         "angle":90,"mirrored":false,"crop":[[0.1,0.2],[0.5,0.6]],"straighten":10,"perspV":0,"perspH":0,"filterAmount":0.8}
        """
        var o = try JSONDecoder().decode(EditState.self, from: Data(old.utf8))
        check(o.values[.warmth] == -0.5 && o.values[.exposure] == 0.1 && o.filter == .dramaticWarm && o.filterAmount == 0.8, "old colours")
        check(o.geometryVersion == nil && o.crop.width == 0.5, "old geometry is marked")
        let size = CGSize(width: 4000, height: 3000), before = o.cropFrame(size)
        o.upgradeGeometry(size)
        let after = o.cropFrame(size)
        check(o.geometryVersion == 2 && near(after.center.x, before.center.x, 1e-6) && after.a < before.a && near(after.a / after.b, before.a / before.b, 1e-6), "smaller, same middle")
        check(near(after.a * (cos(after.turn) + sin(after.turn) * before.a / before.b), before.a, 1e-6)
              || near(after.a * (cos(after.turn) + sin(after.turn) * before.b / before.a), before.a, 1e-6), "old zoom")
        // inside the rectangle it was cut from
        let box = CropSpace(width: before.a * 2, height: before.b * 2)
        check(box.contains(CropFrame(a: after.a, b: after.b, turn: after.turn)), "old picture had no empty corners")
        let plain = try JSONDecoder().decode(EditState.self, from: Data(#"{"angle":90}"#.utf8))
        check(plain.geometryVersion == 2 && plain.colorVersion == 2 && plain.angle == 90, "nothing to convert")
        var warped = try JSONDecoder().decode(EditState.self, from: Data(#"{"perspV":0.5}"#.utf8))
        warped.upgradeGeometry(size); check(warped.geometryVersion == nil, "old perspective keeps its calculation")
        warped.upgradeGeometry(size, force: true)
        check(warped.geometryVersion == 2 && warped.cropSpace(size).contains(warped.cropFrame(size)), "until it is touched")
    }
}

#if RENDER
/// Real pictures, on a Mac: does every slider do what its name says, and is the crop where the frame was?
enum Pixels {
    static let r = EditRenderer()
    static func check(_ ok: Bool, _ what: String, line: Int = #line) { CheckEditor.check(ok, what, line: line) }

    static func fill(_ c: (Double, Double, Double), _ rect: CGRect) -> CIImage {
        CIImage(color: CIColor(red: c.0, green: c.1, blue: c.2, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)!).cropped(to: rect)
    }
    /// Mean colour (sRGB 0…1) around a point given as fractions from the top left.
    static func at(_ img: CIImage, _ x: Double, _ y: Double, _ size: CGFloat = 8) -> (r: Double, g: Double, b: Double) {
        let e = img.extent, c = CGPoint(x: e.minX + e.width * x, y: e.minY + e.height * (1 - y))
        let box = CGRect(x: c.x - size / 2, y: c.y - size / 2, width: size, height: size).integral
        let n = Int(box.width) * Int(box.height)
        var px = [UInt8](repeating: 0, count: n * 4)
        r.context.render(img, toBitmap: &px, rowBytes: Int(box.width) * 4, bounds: box, format: .RGBA8, colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        func mean(_ k: Int) -> Double { stride(from: k, to: px.count, by: 4).reduce(0.0) { $0 + Double(px[$1]) } / Double(n) / 255 }
        return (mean(0), mean(1), mean(2))
    }
    static func light(_ c: (r: Double, g: Double, b: Double)) -> Double { (c.r + c.g + c.b) / 3 }
    static func colour(_ c: (r: Double, g: Double, b: Double)) -> Double { max(c.r, c.g, c.b) - min(c.r, c.g, c.b) }

    static func run() { samples(); hdr(); cleaned(); auto(); sliders(); filters(); geometry(); older(); drawing(); chaos() }

    /// Any edits in any order, really drawn: the size that was promised, and no empty spot in it.
    static func chaos() {
        for seed in 1...70 as ClosedRange<UInt64> {
            var d = CheckEditor.Dice(s: seed), s = EditState()
            let size = CGSize(width: Double.random(in: 200...900, using: &d).rounded(), height: Double.random(in: 200...900, using: &d).rounded())
            let white = fill((1, 1, 1), CGRect(origin: .zero, size: size))
            for _ in 0..<12 { CheckEditor.touch(&s, size, &d); if s.isExtended { s.patches = nil; s.resetGeometry() } }
            let o = r.apply(white, s), f = s.cropFrame(size)
            // a tilted picture is rounded down and trimmed by a pixel all round (`EditRenderer`): up to 3 smaller, never larger
            let less = [2 * f.a - o.extent.width, 2 * f.b - o.extent.height]
            check(less.allSatisfy { $0 > -1 && $0 < 3 }, "seed \(seed): \(o.extent) for \(f)")
            guard o.extent.width > 12, o.extent.height > 12 else { continue }
            let g = r.apply(white, s.geometryOnly)
            for (x, y) in [(0.0, 0.0), (1, 0), (0, 1), (1, 1), (0.5, 0.5)] {
                let px = min(g.extent.width - 3, max(3, g.extent.width * x)) / g.extent.width, py = min(g.extent.height - 3, max(3, g.extent.height * y)) / g.extent.height
                check(light(at(g, px, py, 1)) > 0.95, "seed \(seed): empty at \(x)/\(y): \(at(g, px, py, 1)), \(s.crop) \(s.straighten) \(s.perspV) \(s.perspH)")
            }
        }
    }

    /// An edited HDR photo stays one: bright where the original was, through colour, crop, turns and Clean Up.
    static func hdr() {
        AIPatchStore.folder = FileManager.default.temporaryDirectory.appending(path: "check-hdr-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: AIPatchStore.folder) }
        let e = CGRect(x: 0, y: 0, width: 1200, height: 800), p3 = CGColorSpace(name: CGColorSpace.displayP3)!, linear = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
        // grey; a bright window at the top left, a lamp at the bottom right
        let window = CGRect(x: 0, y: 500, width: 300, height: 300), lamp = CGRect(x: 850, y: 150, width: 100, height: 100)
        func scene(_ v: Double) -> CIImage {
            let c = CIImage(color: CIColor(red: v, green: v, blue: v, colorSpace: linear)!)
            return c.cropped(to: window).composited(over: c.cropped(to: lamp)).composited(over: fill((0.5, 0.5, 0.5), e))
        }
        let about: [AnyHashable: Any] = [kCGImagePropertyExifDictionary as String: [kCGImagePropertyExifDateTimeOriginal as String: "2024:05:06 07:08:09"]]
        let data = r.context.jpegRepresentation(of: scene(1).settingProperties(about), colorSpace: p3, options: [.hdrImage: scene(4)])!
        let photo = CIImage(data: data, options: [.applyOrientationProperty: true])!
        guard let shine = HDRShine(data, context: r.context) else { return check(false, "the brightness is read") }
        check(abs(shine.peak - 3) < 0.4, "four times as bright as white: \(shine.peak)")
        /// Linear light of the file read as HDR, from the top left
        func lit(_ d: Data?, _ x: Double, _ y: Double) -> Double {
            guard let d, let i = CIImage(data: d, options: [.applyOrientationProperty: true, .expandToHDR: true]) else { return -1 }
            var px = [Float](repeating: 0, count: 4)
            let q = CGRect(x: (i.extent.width * x).rounded(), y: (i.extent.height * (1 - y)).rounded(), width: 1, height: 1)
            r.context.render(i, toBitmap: &px, rowBytes: 16, bounds: q, format: .RGBAf, colorSpace: linear)
            return Double(px[1])
        }
        func isHDR(_ d: Data?) -> Bool { d.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.map(HDRPhoto.hasGainMap) == true }
        func save(_ s: EditState, _ m: DepthMaps? = nil) -> Data? { r.file(photo, s, disparity: m, original: data) }
        var s = EditState(); s.values[.warmth] = 0.1
        let warm = save(s)
        check(isHDR(warm) && lit(warm, 0.1, 0.15) > 3, "still HDR after an edit: \(lit(warm, 0.1, 0.15))")
        check(lit(warm, 0.5, 0.5) < 0.35, "the rest as before: \(lit(warm, 0.5, 0.5))")
        let taken = warm.flatMap { CGImageSourceCreateWithData($0 as CFData, nil) }.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
        check((taken?[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] as? String == "2024:05:06 07:08:09", "with its date")
        // the ordinary picture inside is the one that was saved until now
        let flat = warm.flatMap { CIImage(data: $0) }, was = r.apply(photo, s)
        for x in [0.1, 0.5, 0.75] { check(abs(light(at(flat!, x, 0.2)) - light(at(was, x, 0.2))) < 0.015, "the ordinary picture is unchanged at \(x)") }
        s.angle = 90; s.mirrored = true
        let turned = save(s)      // top left, turned clockwise = top right, mirrored = top left again
        check(turned.flatMap { CIImage(data: $0) }?.extent.size == CGSize(width: 800, height: 1200) && lit(turned, 0.15, 0.1) > 3 && lit(turned, 0.85, 0.1) < 0.5, "turned along")
        s = EditState(); s.crop = CGRect(x: 0.5, y: 0.5, width: 0.5, height: 0.5)
        check(lit(save(s), 0.5, 0.5) > 3 && lit(save(s), 0.1, 0.15) < 0.5, "cropped along: \(lit(save(s), 0.5, 0.5))")
        // the lamp is taken away: its place is grey, and does not glow
        let c = [CGPoint(x: 0.69, y: 0.66), .init(x: 0.81, y: 0.66), .init(x: 0.81, y: 0.84), .init(x: 0.69, y: 0.84)]
        let grey = r.context.jpegRepresentation(of: fill((0.5, 0.5, 0.5), e), colorSpace: p3)!
        let gone = AIPatch(id: try! AIPatchStore.save(grey), area: EditState.unit, strokes: [CleanStroke(points: c, width: 0.01, filled: true)], removed: true)
        s = EditState(); s.patches = [gone]
        let clean = save(s)
        check(lit(clean, 0.75, 0.75) < 0.35 && lit(clean, 0.1, 0.15) > 3, "what was taken away does not glow: \(lit(clean, 0.75, 0.75))")
        // on a larger canvas the window stays where it was put
        var wide = EditState(); wide.crop = CGRect(x: -0.25, y: 0, width: 1.5, height: 1)
        s.patches = [gone, AIPatch(id: gone.id, area: EditState.unit, strokes: [], canvas: AICanvas(wide))]
        let more = save(s)
        check(lit(more, (0.25 + 0.1) / 1.5, 0.15) > 3 && lit(more, 0.6, 0.5) < 0.5, "after Extend: \(lit(more, 0.35 / 1.5, 0.15))")
        // black stage: nothing glows behind the person
        let k = CGAffineTransform(scaleX: 0.25, y: 0.25), body = fill((1, 1, 1), CGRect(x: 500, y: 100, width: 200, height: 500).applying(k)).composited(over: fill((0, 0, 0), e.applying(k)))
        s = EditState(); s.light = .stage
        let stage = save(s, DepthMaps(disparity: body, matte: body))
        check(lit(stage, 0.1, 0.15) < 0.1, "dark on the stage: \(lit(stage, 0.1, 0.15))")
        // an ordinary photo is saved as before, and so is another moment of a Live Photo
        let plain = r.context.jpegRepresentation(of: scene(1), colorSpace: p3)!
        check(!isHDR(r.file(photo, EditState(), disparity: nil, original: plain)), "an ordinary photo stays one")
        s = EditState(); s.keyFrame = 0.5
        check(!isHDR(save(s)), "another frame has no brightness of its own")
    }

    /// Clean Up took something away in front: Portrait must not see it any more, and Extend must not bring it out of the blur.
    static func cleaned() {
        AIPatchStore.folder = FileManager.default.temporaryDirectory.appending(path: "check-editor-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: AIPatchStore.folder) }
        let e = CGRect(x: 0, y: 0, width: 1200, height: 900), space = CGColorSpace(name: CGColorSpace.sRGB)!
        // fine stripes: what is blurred is grey, what is sharp is not. Somebody on the left, the thing that is taken away on the right.
        let stripes = CIFilter(name: "CIStripesGenerator", parameters: ["inputWidth": 6, "inputColor0": CIColor.white, "inputColor1": CIColor.black, "inputSharpness": 1])!.outputImage!.cropped(to: e)
        let thing = CGRect(x: 800, y: 350, width: 200, height: 200), body = CGRect(x: 200, y: 200, width: 250, height: 500)
        func map(_ also: Bool) -> CIImage {
            let k = CGAffineTransform(scaleX: 0.25, y: 0.25), base = fill((1, 1, 1), body.applying(k)).composited(over: fill((0, 0, 0), e.applying(k)))
            return also ? fill((1, 1, 1), thing.applying(k)).composited(over: base) : base
        }
        var maps = DepthMaps(disparity: map(true), matte: map(true))
        maps.faces = [DepthMaps.Face(box: CGRect(x: 0.7, y: 0.42, width: 0.1, height: 0.15), upright: true), DepthMaps.Face(box: CGRect(x: 0.2, y: 0.6, width: 0.2, height: 0.15), upright: true)]
        let jpeg = r.context.jpegRepresentation(of: stripes, colorSpace: space)!
        // the outline of the thing, closed
        let c = [CGPoint(x: 0.66, y: 0.38), .init(x: 0.84, y: 0.38), .init(x: 0.84, y: 0.62), .init(x: 0.66, y: 0.62)]
        var patch = AIPatch(id: try! AIPatchStore.save(jpeg), area: EditState.unit, strokes: [CleanStroke(points: c, width: 0.01, filled: true)])
        func sharp(_ i: CIImage, _ x: Double, _ y: Double) -> Double {
            let v = (0..<16).map { light(at(i, x + Double($0) / Double(i.extent.width), y, 1)) }; return v.max()! - v.min()!
        }
        var s = EditState(); s.aperture = 1.4; s.patches = [patch]
        let before = r.apply(stripes, s, disparity: maps)
        check(sharp(before, 0.75, 0.5) > 0.5 && sharp(before, 0.27, 0.5) > 0.5 && sharp(before, 0.55, 0.1) < 0.3, "edits of earlier versions stay as they were")
        patch.removed = true; s.patches = [patch]
        let after = r.apply(stripes, s, disparity: maps)
        check(sharp(after, 0.75, 0.5) < 0.3 && sharp(after, 0.27, 0.5) > 0.5, "what was taken away is background now \(sharp(after, 0.75, 0.5)) \(sharp(after, 0.27, 0.5))")
        check(r.depth(maps, s).faces.count == 1 && r.depth(maps, s).faces[0].box.minX == 0.2, "its face is gone, the other is not")
        s.light = .stage
        let stage = r.apply(stripes, s, disparity: maps)
        check(light(at(stage, 0.75, 0.5, 40)) < 0.03 && light(at(stage, 0.27, 0.5, 40)) > 0.1, "not on the stage any more \(light(at(stage, 0.75, 0.5, 40)))")
        s.light = .natural
        // on a larger canvas afterwards: still part of the blurred background
        var wide = EditState(); wide.crop = CGRect(x: -0.25, y: 0, width: 1.5, height: 1)
        s.patches = [patch, AIPatch(id: patch.id, area: EditState.unit, strokes: [], canvas: AICanvas(wide))]
        let more = r.apply(stripes, s, disparity: maps)
        check(more.extent.width == 1800 && sharp(more, (0.25 + 0.75) / 1.5, 0.5) < 0.3 && sharp(more, (0.25 + 0.27) / 1.5, 0.5) > 0.5, "the same after Extend")
        let back = try! JSONDecoder().decode(EditState.self, from: JSONEncoder().encode(s))
        check(back == s, "kept")
    }

    /// Auto on real pixels, with Apple's part in it: better where something is wrong, nothing lost where not
    static func auto() {
        let e = CGRect(x: 0, y: 0, width: 640, height: 480)
        func ramp(_ a: Double, _ b: Double, _ tint: (Double, Double, Double) = (1, 1, 1)) -> CIImage {
            (0..<16).map { i in
                let v = AutoTone.linear(a + (b - a) * Double(i) / 15)
                return fill((AutoTone.encoded(v * tint.0), AutoTone.encoded(v * tint.1), AutoTone.encoded(v * tint.2)), CGRect(x: i * 40, y: 0, width: 40, height: 480))
            }.reduce(fill((0, 0, 0), e)) { $1.composited(over: $0) }
        }
        func with(_ i: CIImage) -> (CIImage, [Adjust: Double]) {
            var s = EditState(); s.auto = true; s.autoValues = r.autoValues(for: i)
            return (r.apply(i, s), s.autoValues)
        }
        func mean(_ i: CIImage) -> Double { (0..<16).map { light(at(i, (Double($0) + 0.5) / 16, 0.5)) }.reduce(0, +) / 16 }
        func span(_ i: CIImage) -> Double { light(at(i, 0.97, 0.5)) - light(at(i, 0.03, 0.5)) }
        let dark = ramp(0, 0.4), (d, dv) = with(dark)
        print("Auto, dark:", mean(dark), "→", mean(d), dv)
        check(mean(d) > mean(dark) + 0.05, "a dark photo gets lighter")
        let haze = ramp(0.35, 0.65), (h, hv) = with(haze)
        print("Auto, haze:", span(haze), "→", span(h), hv)
        check(span(h) > span(haze) + 0.03, "haze gets clearer")
        for (name, t) in [("cold", (0.85, 1.0, 1.25)), ("warm", (1.2, 1.0, 0.85)), ("green", (0.88, 1.1, 0.88))] {
            let i = ramp(0.1, 0.85, t), (o, v) = with(i), a = colour(at(i, 0.5, 0.5)), b = colour(at(o, 0.5, 0.5))
            print("Auto, \(name):", a, "→", b, v)
            check(b < a * 0.8, "less of a cast: \(name)")
        }
        let fine = ramp(0.02, 0.98), (f, fv) = with(fine)
        print("Auto, fine:", mean(fine), "→", mean(f), fv)
        check(abs(mean(f) - mean(fine)) < 0.04 && span(f) > span(fine) - 0.08, "a good one stays")
    }

    /// Samples to look at: before, Apple's enhancement as it is, ours. First, so that they are there when a check fails.
    static func samples() {
        guard let dir = ProcessInfo.processInfo.environment["AUTO_SAMPLES"], let files = try? FileManager.default.contentsOfDirectory(at: URL(filePath: dir), includingPropertiesForKeys: nil) else { return }
        for url in files.sorted(by: { $0.path < $1.path }) where ["jpg", "png"].contains(url.pathExtension) && !url.lastPathComponent.hasPrefix("auto-") {
            guard let i = CIImage(contentsOf: url) else { continue }
            var apple = i
            for f in i.autoAdjustmentFilters(options: [.enhance: true, .redEye: false]) { f.setValue(apple, forKey: kCIInputImageKey); apple = f.outputImage ?? apple }
            var s = EditState(); s.auto = true; s.autoValues = r.autoValues(for: i)
            let o = r.apply(i, s), v = s.autoValues, w = i.extent.width
            print("Auto,", url.lastPathComponent, v.map { "\($0.key) \($0.value)" }.sorted())
            let sheet = o.transformed(by: CGAffineTransform(translationX: 2 * w, y: 0)).composited(over: apple.cropped(to: i.extent).transformed(by: CGAffineTransform(translationX: w, y: 0))).composited(over: i)
            let k = min(1, 1500 / (3 * w))
            try? r.context.writeJPEGRepresentation(of: sheet.transformed(by: CGAffineTransform(scaleX: k, y: k)), to: URL(filePath: dir).appending(path: "auto-" + url.deletingPathExtension().lastPathComponent + ".jpg"), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!)
        }
    }

    static func sliders() {
        let e = CGRect(x: 0, y: 0, width: 800, height: 600)
        // left dark, middle muted colour, right bright
        let img = fill((0.15, 0.15, 0.15), CGRect(x: 0, y: 0, width: 266, height: 600))
            .composited(over: fill((0.85, 0.85, 0.85), CGRect(x: 534, y: 0, width: 266, height: 600)))
            .composited(over: fill((0.55, 0.45, 0.4), e))
        func values(_ a: Adjust, _ v: Double) -> (dark: Double, mid: (r: Double, g: Double, b: Double), bright: Double, corner: Double, edge: Double) {
            var s = EditState(); s.values = [a: v]
            let o = r.apply(img, s)
            check(o.extent == e, "\(a) keeps the size")
            return (light(at(o, 0.16, 0.5)), at(o, 0.5, 0.5), light(at(o, 0.84, 0.5)), light(at(o, 0.99, 0.02)), light(at(o, 535.5 / 800, 0.5, 2)) - light(at(o, 532.5 / 800, 0.5, 2)))
        }
        for a in Adjust.allCases {
            let up = values(a, 0.8), no = values(a, 0), down = a.range.lowerBound < 0 ? values(a, -0.8) : no
            func rises(_ k: (Double, Double, Double), _ what: String) {
                check(k.2 > k.1 + 0.002 && (a.range.lowerBound == 0 || k.1 > k.0 + 0.002), "\(a): \(what) should rise from − to +, is \(k)")
            }
            switch a {
            case .exposure, .brightness: rises((light(down.mid), light(no.mid), light(up.mid)), "brightness")
            case .brilliance, .shadows: rises((down.dark, no.dark, up.dark), "the dark part")
            case .highlights: rises((down.bright, no.bright, up.bright), "the bright part")
            case .contrast: rises((down.bright - down.dark, no.bright - no.dark, up.bright - up.dark), "the difference")
            case .blackPoint: rises((-down.dark, -no.dark, -up.dark), "depth of the blacks")
            case .saturation, .vibrance: rises((colour(down.mid), colour(no.mid), colour(up.mid)), "colour")
            case .warmth: rises((down.mid.r - down.mid.b, no.mid.r - no.mid.b, up.mid.r - up.mid.b), "red against blue")
            case .tint: rises(((down.mid.r + down.mid.b) / 2 - down.mid.g, (no.mid.r + no.mid.b) / 2 - no.mid.g, (up.mid.r + up.mid.b) / 2 - up.mid.g), "magenta against green")
            case .sharpness, .definition: check(up.edge >= no.edge, "\(a): the edge gets clearer \(no.edge) \(up.edge)")
            case .vignette: rises((-down.corner, -no.corner, -up.corner), "dark corners")
            case .noiseReduction: break
            }
        }
    }

    static func filters() {
        let img = fill((0.55, 0.5, 0.45), CGRect(x: 0, y: 0, width: 200, height: 200))
        func with(_ f: PhotoFilter, _ amount: Double = 1) -> (r: Double, g: Double, b: Double) {
            var s = EditState(); s.filter = f; s.filterAmount = amount
            return at(r.apply(img, s), 0.5, 0.5)
        }
        func warm(_ f: PhotoFilter) -> Double { let c = with(f); return c.r - c.b }
        check(warm(.vividWarm) > warm(.vivid) && warm(.vivid) > warm(.vividCool), "vivid warm / cool")
        check(warm(.dramaticWarm) > warm(.dramatic) && warm(.dramatic) > warm(.dramaticCool), "dramatic warm / cool")
        for f in [PhotoFilter.mono, .silvertone, .noir] { check(colour(with(f)) < 0.02, "\(f) has no colour") }
        check(abs(light(with(.noir, 0)) - light(with(.original))) < 0.01 && colour(with(.mono, 0.5)) > colour(with(.mono)), "filter strength")
    }

    /// Red top left, green top right, blue bottom left, white bottom right
    static func quarters(_ w: CGFloat = 800, _ h: CGFloat = 600) -> CIImage {
        fill((1, 0, 0), CGRect(x: 0, y: h / 2, width: w / 2, height: h / 2))
            .composited(over: fill((0, 1, 0), CGRect(x: w / 2, y: h / 2, width: w / 2, height: h / 2)))
            .composited(over: fill((0, 0, 1), CGRect(x: 0, y: 0, width: w / 2, height: h / 2)))
            .composited(over: fill((1, 1, 1), CGRect(x: 0, y: 0, width: w, height: h)))
    }
    static func name(_ c: (r: Double, g: Double, b: Double)) -> String {
        c.r > 0.8 && c.g > 0.8 ? "W" : c.r > 0.8 ? "R" : c.g > 0.6 ? "G" : c.b > 0.8 ? "B" : "?"
    }
    static func corners(_ i: CIImage, _ d: Double = 0.15) -> String { name(at(i, d, d)) + name(at(i, 1 - d, d)) + name(at(i, d, 1 - d)) + name(at(i, 1 - d, 1 - d)) }

    static func geometry() {
        let img = quarters()
        var s = EditState()
        check(corners(r.apply(img, s)) == "RGBW", "as it is: \(corners(r.apply(img, s)))")
        s.rotateLeft()
        check(corners(r.apply(img, s)) == "GWRB" && r.apply(img, s).extent.width == 600, "rotate left: \(corners(r.apply(img, s)))")
        s.flip()
        check(corners(r.apply(img, s)) == "WGBR", "then mirrored: \(corners(r.apply(img, s)))")
        s.rotateLeft()
        check(corners(r.apply(img, s)) == "GRWB", "a mirrored photo also turns left: \(corners(r.apply(img, s)))")
        s = EditState(); s.crop = CGRect(x: 0.5, y: 0, width: 0.5, height: 0.5)
        check(corners(r.apply(img, s)) == "GGGG" && r.apply(img, s).extent == CGRect(x: 0, y: 0, width: 400, height: 300), "crop to the top right quarter")
        // + tilts clockwise: above the middle, slightly left, was red and becomes … red moves over to the right
        s = EditState(); s.straighten = 20; s.setCropFrame(s.cropSpace(img.extent.size).fit(s.cropFrame(img.extent.size)), img.extent.size)
        check(name(at(r.apply(img, s), 0.53, 0.1)) == "R", "straighten + turns clockwise")
        // no empty corners, whatever is set
        for (v, h, t) in [(1.0, 0.0, 0.0), (-0.7, 0.8, 30), (0, 0, -45), (0.4, -1, 12)] {
            s = EditState(); s.perspV = v; s.perspH = h; s.straighten = t
            s.setCropFrame(s.cropSpace(img.extent.size).fit(s.cropFrame(img.extent.size)), img.extent.size)
            let o = r.apply(fill((1, 1, 1), img.extent), s)
            for (x, y) in [(0.0, 0.0), (1, 0), (0, 1), (1, 1), (0.5, 0), (0, 0.5)] {
                let c = CGPoint(x: min(o.extent.width - 2, max(1, o.extent.width * x)), y: min(o.extent.height - 2, max(1, o.extent.height * y)))
                check(light(at(o, c.x / o.extent.width, c.y / o.extent.height, 1)) > 0.97, "no empty corner at \(x)/\(y) for \(v)/\(h)/\(t)")
            }
        }
        // the point where the colours meet is where CropSpace says
        s = EditState(); s.perspV = 0.8; s.crop = CGRect(x: 0.3, y: 0.35, width: 0.5, height: 0.4)
        let o = r.apply(img, s)
        check(name(at(o, 0.36, 0.33)) == "R" && name(at(o, 0.44, 0.33)) == "G" && name(at(o, 0.36, 0.42)) == "B", "crop on a warped photo: \(corners(o))")
        // a smaller preview shows the same picture
        let small = r.finish(r.prepare(img, s, edge: 200), s)
        check(max(small.extent.width, small.extent.height) <= 201 && name(at(small, 0.36, 0.33)) == "R" && name(at(small, 0.44, 0.33)) == "G", "preview size")
    }

    /// Edits saved by 2.0.11 look the same after their values were converted.
    static func older() {
        for (deg, angle) in [(10.0, 0), (-17, 0), (8, 90)] {
            var old = EditState(); old.geometryVersion = nil
            old.crop = CGRect(x: 0.2, y: 0.1, width: 0.6, height: 0.7); old.straighten = deg; old.angle = angle
            var new = old; new.upgradeGeometry(CGSize(width: 800, height: 600))
            let a = r.apply(quarters(), old), b = r.apply(quarters(), new)
            var same = 0
            for x in stride(from: 0.05, to: 1, by: 0.1) { for y in stride(from: 0.05, to: 1, by: 0.1) where name(at(a, x, y, 2)) == name(at(b, x, y, 2)) { same += 1 } }
            check(same >= 90, "old straighten \(deg)° at \(angle)°: \(same) of 100 points alike")
        }
    }

    static func drawing() {
        let line = PKStrokePath(controlPoints: stride(from: 60.0, through: 140, by: 4).map {
            PKStrokePoint(location: CGPoint(x: $0, y: 75), timeOffset: 0, size: CGSize(width: 24, height: 24), opacity: 1, force: 1, azimuth: 0, altitude: .pi / 2)
        }, creationDate: Date())
        let d = PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .black), path: line)])
        var s = EditState(); s.markup = d.dataRepresentation(); s.markupCanvas = CGSize(width: 200, height: 150); s.markupFrame = s.currentMarkupFrame
        let white = fill((1, 1, 1), CGRect(x: 0, y: 0, width: 800, height: 600))
        check(light(at(r.apply(white, s), 0.5, 0.5)) < 0.3 && light(at(r.apply(white, s), 0.5, 0.2)) > 0.9, "drawn in the middle")
        s.crop = CGRect(x: 0, y: 0, width: 1, height: 0.5)
        check(light(at(r.apply(white, s), 0.5, 0.98)) < 0.3 && light(at(r.apply(white, s), 0.5, 0.5)) > 0.9, "stays on its part of the photo after cropping")
    }
}
#endif
