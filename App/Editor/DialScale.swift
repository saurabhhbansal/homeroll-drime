import Foundation

/// The ruler under the photo: one mark is 5 of 100, the value sits under the fixed line in the middle.
struct DialScale: Equatable {
    var range: ClosedRange<Double> = -1...1
    /// Points per mark
    var spacing: Double = 9
    /// Value per mark
    var step: Double = 0.05
    /// Smallest change of the value
    var unit: Double = 0.01

    var length: Double { (range.upperBound - range.lowerBound) / step * spacing }
    var marks: ClosedRange<Int> { Int((range.lowerBound / step).rounded())...Int((range.upperBound / step).rounded()) }

    /// Scrolled distance from the lower end for a value
    func offset(_ v: Double) -> Double { (clamp(v) - range.lowerBound) / step * spacing }
    func clamp(_ v: Double) -> Double { min(range.upperBound, max(range.lowerBound, v)) }
    /// Value at a scrolled distance: whole units, and 0 holds on for a moment.
    func value(_ offset: Double) -> Double {
        let v = clamp(range.lowerBound + offset / spacing * step)
        if abs(v) < step * 0.3 { return 0 }
        let r = (v / unit).rounded() * unit
        return (r * 10_000).rounded() / 10_000
    }
    /// Where a flick should come to rest
    func rest(_ offset: Double) -> Double { self.offset(value(offset)) }

    enum Tick { case none, mark, stop }
    /// What the finger should feel between two values: a tick per mark, a firm stop at 0 and at both ends.
    func tick(from a: Double, to b: Double) -> Tick {
        guard a != b else { return .none }
        if b == 0 || (a < 0 && b > 0) || (a > 0 && b < 0) || b == range.lowerBound || b == range.upperBound { return .stop }
        return (a / step + 1e-6).rounded(.down) != (b / step + 1e-6).rounded(.down) ? .mark : .none
    }
}

/// Undo and redo: one step per finished gesture, never one per moved point.
struct EditHistory<State: Equatable> {
    private(set) var undoSteps: [State] = []
    private(set) var redoSteps: [State] = []
    private(set) var committed: State
    init(_ s: State) { committed = s }

    var canUndo: Bool { !undoSteps.isEmpty }
    var canRedo: Bool { !redoSteps.isEmpty }

    /// A gesture or a tap is done; the same state again changes nothing (undo itself ends up here).
    mutating func commit(_ s: State) {
        guard s != committed else { return }
        undoSteps.append(committed); redoSteps = []; committed = s
    }
    /// Something that belongs to the last step and took a moment
    mutating func amend(_ s: State) { committed = s }
    mutating func undo(from current: State) -> State? {
        commit(current)
        guard let s = undoSteps.popLast() else { return nil }
        redoSteps.append(committed); committed = s
        return s
    }
    mutating func redo() -> State? {
        guard let s = redoSteps.popLast() else { return nil }
        undoSteps.append(committed); committed = s
        return s
    }
}

/// What Auto suggests: first what kind of light it is (night, sunset, snow, haze), then only what is wrong with it. A photo that is
/// fine gets next to nothing. Tried out on pictures with every kind of fault; the limits are what a look at them asked for.
enum AutoTone {
    /// How far one whole step of Warmth and Tint moves grey, in stops (red against blue, both against green). Measured by the renderer.
    struct Colour { var warmth = 1.28, tint = 0.6 }
    /// What Apple's enhancement would do: amounts of its filters, and how far it moves the colours for the sake of skin (stops)
    struct Apple { var vibrance: Double?; var shadows: Double?; var skin: (warm: Double, green: Double)? }

    static func linear(_ x: Double) -> Double { x <= 0.04045 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4) }
    static func encoded(_ x: Double) -> Double { x <= 0.0031308 ? max(0, x) * 12.92 : min(1, 1.055 * pow(x, 1 / 2.4) - 0.055) }
    /// 0 up to a, 1 from b on (or the other way round)
    static func smooth(_ a: Double, _ b: Double, _ x: Double) -> Double { let t = min(1, max(0, (x - a) / (b - a))); return t * t * (3 - 2 * t) }

    /// px: a tiny copy of the photo, RGBA, sRGB
    static func values(_ px: [UInt8], width w: Int, height h: Int, colour: Colour = Colour(), apple: Apple = Apple()) -> [Adjust: Double] {
        let n = w * h
        guard n > 16, px.count >= n * 4 else { return [:] }
        var lum = [Double](), mean = 0.0, weights = 0.0, dark = 0.0, bright = 0.0, warm = 0.0, skin = 0.0, chroma = 0.0, lit = 0.0
        var red = [Double](), blue = [Double](), cast = [Double](), greys: [(light: Double, warm: Double, green: Double)] = []
        lum.reserveCapacity(n)
        for y in 0..<h { for x in 0..<w {
            let i = (y * w + x) * 4, r = Double(px[i]) / 255, g = Double(px[i + 1]) / 255, b = Double(px[i + 2]) / 255
            let l = 0.2126 * r + 0.7152 * g + 0.0722 * b, mx = max(r, g, b), mn = min(r, g, b), d = mx - mn, s = mx > 0 ? d / mx : 0
            lum.append(l)
            // the middle counts more
            let dx = (Double(x) / Double(w) - 0.5) / 0.38, dy = (Double(y) / Double(h) - 0.5) / 0.38, k = exp(-(dx * dx + dy * dy) / 2) + 0.35
            mean += l * k; weights += k
            if l < 0.12 { dark += 1 } else { chroma += d; lit += 1 }
            if l > 0.75 { bright += 1 }
            var hue = 0.0
            if d > 0 { hue = (mx == r ? (g - b) / d : mx == g ? (b - r) / d + 2 : (r - g) / d + 4) * 60; if hue < 0 { hue += 360 } }
            if hue < 50 || hue > 330, s > 0.45, l > 0.25 { warm += 1 }
            if hue < 42 || hue > 350, s > 0.14, s < 0.62, l > 0.22, l < 0.92 { skin += 1 }
            if s < 0.42, l > 0.18, l < 0.92, mx < 0.97 {
                let a = log2(linear(r) / linear(g)), c = log2(linear(b) / linear(g))
                red.append(a); blue.append(c); cast.append(a - c); greys.append((l, a - c, (a + c) / 2))
            }
        } }
        let all = Double(n)
        lum.sort(); red.sort(); blue.sort(); cast.sort()
        mean /= weights; dark /= all; bright /= all; warm /= all; skin /= all
        chroma = lit > 0 ? chroma / lit : 0
        func pct(_ v: [Double], _ p: Double) -> Double { v.isEmpty ? 0 : v[min(v.count - 1, Int(Double(v.count) * p))] }
        func q(_ p: Double) -> Double { pct(lum, p) }
        func clamp(_ x: Double, _ a: Double, _ b: Double) -> Double { min(b, max(a, x)) }

        let night = smooth(0.42, 0.7, dark) * smooth(0.3, 0.18, q(0.5)) * smooth(0.35, 0.6, q(0.995))
        let high = smooth(0.45, 0.7, bright)                            // snow, paper, a white wall: meant to be bright
        let glow = smooth(0.12, 0.35, warm)                             // sunset, candles: meant to be warm
        let some = smooth(0.03, 0.15, q(0.99) - q(0.01))                // an even surface has nothing to correct
        var out: [Adjust: Double] = [:]

        // haze: nothing in the picture is dark
        let floor = q(0.005)
        let black = floor > 0.07 ? clamp((floor - 0.05) * 5, 0, 1) * (1 - high) * some : 0
        out[.blackPoint] = black
        func deep(_ v: Double) -> Double { max(0, (v - 0.1 * black) / (1 - 0.1 * black)) }

        // Exposure: into the range that is right for this light, not towards one number, and only as far as the bright parts allow
        let m = max(0.03, 0.6 * deep(mean) + 0.4 * deep(q(0.5)))
        let want = clamp(m, 0.4 - 0.22 * night - 0.14 * glow, 0.56 + 0.44 * high)
        var ev = log2(linear(want) / linear(m)) * (want > m ? 0.7 : 0.5)
        if ev > 0 { ev = min(ev, max(0, log2(linear(0.97) / max(0.001, linear(deep(q(0.985)))))) + 0.3 * (1 - night)) }
        ev = clamp(ev, -0.42, (1 - 0.65 * night) * (1 - 0.6 * glow)) * some
        out[.exposure] = ev / 1.2
        func up(_ v: Double) -> Double { encoded(linear(deep(v)) * exp2(ev)) }

        out[.highlights] = -0.5 * smooth(0.94, 1, up(q(0.97))) * (1 - 0.8 * high) * (1 - 0.6 * glow) * some
        var shadows = clamp((0.15 - up(q(0.1))) * 2.2, 0, 0.35)
        if let a = apple.shadows, a > 0 { shadows = (shadows + clamp(a / 0.75, 0, 0.35)) / 2 }
        out[.shadows] = shadows * some * (1 - 0.85 * night) * (1 - 0.5 * glow)
        out[.brilliance] = clamp((0.3 - up(q(0.25))) * 0.6, 0, 0.15) * (1 - night) * some
        out[.contrast] = clamp((0.72 - (up(q(0.99)) - up(q(0.01)))) * 1.1, 0, 0.5) * (1 - 0.5 * high) * (1 - night) * some

        // The colour of the light: Apple goes by faces. Without one only grey things tell, and only if they agree.
        func beyond(_ v: Double, _ d: Double) -> Double { abs(v) < d ? 0 : v - (v < 0 ? -d : d) }
        if let s = apple.skin {
            out[.warmth] = clamp(s.warm / max(0.3, colour.warmth), -0.2, 0.2) * (1 - 0.6 * glow) * (1 - 0.5 * night)
            out[.tint] = clamp(s.green / max(0.15, colour.tint), -0.15, 0.15) * (1 - 0.5 * night)
        } else if red.count > 30 {
            let sure = smooth(0.08, 0.3, Double(red.count) / all) * smooth(1.7, 0.7, pct(cast, 0.8) - pct(cast, 0.2)) * (1 - glow) * (1 - 0.7 * night)
            let a = pct(red, 0.5), c = pct(blue, 0.5)
            // Coloured light colours everything. A yellow wall under white or bluish clouds is a yellow wall: only as much counts
            // as nine in ten of the brighter greys show in that direction.
            let middle = pct(greys.map(\.light).sorted(), 0.5), upper = greys.filter { $0.light >= middle }
            func shared(_ v: [Double], _ typical: Double) -> Double {
                let way: Double = typical < 0 ? -1 : 1
                return way * min(abs(typical), max(0, pct(v.map { $0 * way }.sorted(), 0.1)))
            }
            let warmth = shared(upper.map(\.warm), a - c), green = shared(upper.map(\.green), (a + c) / 2)
            out[.warmth] = clamp(-beyond(warmth, 0.15) * 0.6 * sure / max(0.3, colour.warmth), -0.4, 0.4)
            out[.tint] = clamp(-beyond(green, 0.05) * 0.5 * sure / max(0.15, colour.tint), -0.4, 0.4)
        }
        var vibrance = clamp((0.22 - chroma) * 1.1, 0, 0.22)
        if vibrance > 0, let a = apple.vibrance, a > 0 { vibrance = (vibrance + clamp(a, 0, 0.3)) / 2 }
        // stronger colours would bring a cast back that was just taken out
        let taken = max(abs(out[.warmth] ?? 0), abs(out[.tint] ?? 0))
        out[.vibrance] = vibrance * (1 - smooth(0.03, 0.15, taken)) * (1 - 0.5 * smooth(0.1, 0.4, skin)) * (1 - 0.7 * night) * smooth(0.02, 0.06, chroma)      // black and white stays that
        return out.compactMapValues { v in let r = (v * 100).rounded() / 100; return abs(r) < 0.03 ? nil : r }
    }
}
