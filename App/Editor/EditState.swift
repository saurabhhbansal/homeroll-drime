import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// The editor's settings without any UI or Core Image, so scripts/check-editor.swift can test them on their own.

/// Regler aus „Anpassen“ – Werte jeweils −1 … +1 (0 = unverändert).
/// Die 15 Regler von Fotos (iOS 26) in Apples Reihenfolge. Rohwerte nie umbenennen – stehen in gesicherten Bearbeitungen.
enum Adjust: String, CaseIterable, Identifiable, Codable {
    case exposure, brilliance, highlights, shadows, contrast, brightness, blackPoint,
         saturation, vibrance, warmth, tint, sharpness, definition, noiseReduction, vignette
    var id: String { rawValue }
    var title: String {
        switch self {
        case .exposure: String(localized: "Belichtung"); case .brilliance: String(localized: "Brillanz"); case .highlights: String(localized: "Glanzlichter"); case .shadows: String(localized: "Schatten")
        case .contrast: String(localized: "Kontrast"); case .brightness: String(localized: "Helligkeit"); case .blackPoint: String(localized: "Schwarzpunkt"); case .saturation: String(localized: "Sättigung")
        case .vibrance: String(localized: "Lebendigkeit"); case .warmth: String(localized: "Wärme"); case .tint: String(localized: "Farbton"); case .sharpness: String(localized: "Schärfe")
        case .definition: String(localized: "Auflösung"); case .noiseReduction: String(localized: "Rauschreduzierung"); case .vignette: String(localized: "Vignette")
        }
    }
    /// Schärfe und Rauschreduzierung gehen wie bei Apple nur von 0 bis 100.
    var range: ClosedRange<Double> { self == .sharpness || self == .noiseReduction ? 0...1 : -1...1 }
}

enum PhotoFilter: String, CaseIterable, Identifiable, Codable {
    case original, vivid, vividWarm, vividCool, dramatic, dramaticWarm, dramaticCool, mono, silvertone, noir
    var id: String { rawValue }
    var title: String {
        switch self {
        case .original: String(localized: "Original"); case .vivid: String(localized: "Lebendig"); case .vividWarm: String(localized: "Lebendig warm"); case .vividCool: String(localized: "Lebendig kühl")
        case .dramatic: String(localized: "Dramatisch"); case .dramaticWarm: String(localized: "Dramatisch warm"); case .dramaticCool: String(localized: "Dramatisch kühl")
        case .mono: "Mono"; case .silvertone: String(localized: "Silberton"); case .noir: "Noir"
        }
    }
}

/// Vollständiger Bearbeitungsstand. Geometrie in der Reihenfolge des Servers:
/// erst Zuschnitt (normiert, im Original, Ursprung oben links), dann Drehung im Uhrzeigersinn, dann Spiegeln.
/// Fotografische Stile wie in Apple Fotos (PISemanticStyle): Grundstimmung + Ton/Farbe (Steuerfeld) + Palette.
enum PhotoStyle: String, CaseIterable, Identifiable, Codable {
    /// As they stand in Photos, from left to right
    case coolRose, neutral, bright, roseGold, gold, amber, standard, vibrant, natural, luminous, dramatic, quiet, cozy, ethereal, mutedBW, starkBW
    var id: String { rawValue }
    var title: String {
        switch self {
        case .standard: String(localized: "Standard"); case .amber: String(localized: "Bernstein"); case .gold: String(localized: "Gold"); case .roseGold: String(localized: "Roségold")
        case .bright: "Bright"; case .neutral: String(localized: "Neutral"); case .coolRose: String(localized: "Kühles Rosé"); case .vibrant: "Vibrant"; case .natural: String(localized: "Natürlich")
        case .luminous: String(localized: "Leuchtend"); case .dramatic: String(localized: "Dramatisch"); case .quiet: String(localized: "Ruhig"); case .cozy: String(localized: "Gemütlich")
        case .ethereal: String(localized: "Ätherisch"); case .mutedBW: String(localized: "Gedämpftes S/W"); case .starkBW: String(localized: "Kontrastreiches S/W")
        }
    }
    /// Grundwerte: Wärme, Farbton (grün↔magenta), Sättigung, Kontrast, Schatten anheben, Schwarzweiß
    var base: (warm: Double, tint: Double, sat: Double, con: Double, lift: Double, mono: Bool) {
        switch self {
        case .standard: (0, 0, 0, 0, 0, false)
        case .amber: (0.35, 0.05, 0.05, 0.02, 0.05, false)
        case .gold: (0.28, -0.05, 0.12, 0.04, 0.03, false)
        case .roseGold: (0.18, 0.22, 0.05, 0, 0.05, false)
        case .bright: (0.04, 0.1, 0.03, -0.04, 0.2, false)
        case .neutral: (-0.12, 0, -0.08, -0.02, 0.04, false)
        case .coolRose: (-0.25, 0.18, 0, 0, 0.04, false)
        case .vibrant: (0.02, 0, 0.32, 0.08, 0, false)
        case .natural: (0, 0, -0.12, -0.06, 0.08, false)
        case .luminous: (0.04, 0.02, 0.1, -0.08, 0.2, false)
        case .dramatic: (-0.04, 0, -0.08, 0.28, -0.08, false)
        case .quiet: (0.06, 0.02, -0.3, -0.16, 0.14, false)
        case .cozy: (0.4, 0.06, -0.06, 0.06, -0.04, false)
        case .ethereal: (-0.06, 0.12, -0.22, -0.2, 0.25, false)
        case .mutedBW: (0, 0, 0, -0.12, 0.12, true)
        case .starkBW: (0, 0, 0, 0.35, -0.1, true)
        }
    }
}

/// Farbbereiche der selektiven Farbe (wie IPXSelectiveColorBrickController); Rohwerte stehen in gesicherten Bearbeitungen.
enum SelectiveHue: String, CaseIterable, Identifiable {
    case red, orange, yellow, green, cyan, blue, purple, magenta
    var id: String { rawValue }
    var title: String {
        switch self {
        case .red: String(localized: "Rot"); case .orange: String(localized: "Orange"); case .yellow: String(localized: "Gelb")
        case .green: String(localized: "Grün"); case .cyan: String(localized: "Cyan"); case .blue: String(localized: "Blau")
        case .purple: String(localized: "Lila"); case .magenta: String(localized: "Magenta")
        }
    }
    /// Mitte auf dem Farbkreis (0…1)
    var center: Double {
        switch self {
        case .red: 0; case .orange: 0.083; case .yellow: 0.166; case .green: 0.333
        case .cyan: 0.5; case .blue: 0.633; case .purple: 0.75; case .magenta: 0.875
        }
    }
}

struct CleanStroke: Equatable, Codable, Hashable {
    var points: [CGPoint]
    var width: Double
    /// Drawn around something: everything inside counts too (nil = only the line)
    var filled: Bool?
}

/// One finished edit by an AI service (`AIEdit`). Its picture is a file of its own (`AIPatchStore`): far too large for the
/// settings Photos keeps. Laid over the unedited photo before everything else.
struct AIPatch: Equatable, Codable, Hashable {
    var id: String
    /// The part of the unedited photo it shows (0…1, y runs down; may reach over the edge)
    var area: CGRect
    /// Only what was marked is taken from it. Empty = all of it
    var strokes: [CleanStroke]
    /// Extend and Reframe: it fills what the photo leaves free on a larger or tilted canvas; `area` is a part of that canvas,
    /// and everything that comes later sees the canvas as the photo (nil = lies on the photo)
    var canvas: AICanvas?
    /// Something was taken away and nothing put in its place: its depth and its face are gone too (nil = made before this was noted, or changed by a wish)
    var removed: Bool?
    /// Grain of the photo around it, for the made up part (strength for `AIPicture.grained`), and how wide the photo was, in pixels
    var grain: Double?
    var grainWidth: Double?
}

/// How the photo lies on its new canvas: the same numbers as a crop, but the frame may reach over the photo's edge.
struct AICanvas: Equatable, Codable, Hashable {
    var crop: CGRect
    var angle: Int
    var mirrored: Bool
    var straighten: Double
    var perspV: Double
    var perspH: Double

    init(_ s: EditState) {
        crop = s.crop; angle = s.angle; mirrored = s.mirrored; straighten = s.straighten; perspV = s.perspV; perspH = s.perspH
    }
    var state: EditState {
        var s = EditState()
        s.crop = crop; s.angle = angle; s.mirrored = mirrored; s.straighten = straighten; s.perspV = perspV; s.perspH = perspH
        return s
    }
}

/// What the Video tab changes: the kept part, sound, the slow part of a slo-mo clip. Seconds of the unedited video.
struct VideoTrim: Equatable, Codable {
    var start: Double = 0
    var end: Double?            // nil = to the end
    var muted: Bool?
    var slowStart: Double?
    var slowEnd: Double?
    /// Playback speed of the whole video (nil = 1)
    var speed: Double?
    var isMuted: Bool { muted ?? false }
}

/// Where markup was drawn: the drawing stays on that part of the photo when the crop changes later.
struct MarkupFrame: Equatable, Codable {
    var crop: CGRect
    var angle: Int
    var mirrored: Bool
    var straighten: Double
}

struct EditState: Equatable, Codable {
    var values: [Adjust: Double] = [:]      // vom Nutzer gesetzt (−1 … 1)
    var auto = false
    var autoValues: [Adjust: Double] = [:]  // was „Auto“ für dieses Bild vorschlägt
    var autoStrength: Double = 0            // Auto-Regler: −1 … 1 → 0- bis 2-fach
    var disabled: Set<Adjust> = []          // per Tippen ausgeschaltet, Wert bleibt erhalten
    var filter: PhotoFilter = .original
    var angle = 0              // 0, 90, 180, 270 (im Uhrzeigersinn)
    var mirrored = false
    var crop = CGRect(x: 0, y: 0, width: 1, height: 1)
    var straighten: Double = 0      // Grad, −45 … 45 (rechnet die App, Server kann nur 90°-Schritte)
    var perspV: Double = 0          // −1 … 1
    var perspH: Double = 0
    /// Filterstärke 0 … 1 (Apple: Lineal unter den Filtern)
    var filterAmount: Double = 1
    var style: PhotoStyle = .standard
    var styleTone: Double = 0       // −1 … 1 (Steuerfeld senkrecht)
    var styleColor: Double = 0      // −1 … 1 (Steuerfeld waagerecht)
    var stylePalette: Double = 1    // 0 … 1 (Palette)
    /// Fotografische Stile 3: Textur (−1 weich … 1 knackig) und Körnung (0 … 1, Filmkorn)
    var styleTexture: Double = 0
    var styleGrain: Double = 0
    /// Porträt: Blende (ƒ-Zahl) für die Tiefenunschärfe, nil = aus
    var aperture: Double?
    /// Schalter „PORTRÄT“ aus: Blende, Fokus und Licht bleiben gemerkt, wirken aber nicht
    var portraitOff = false
    /// Schärfepunkt per Tippen (0…1, oben links = 0/0, im unbearbeiteten Bild); nil = Person bzw. Gesicht
    var focus: CGPoint?
    /// Porträtlicht und Stärke je Effekt (0…1, Standard 0,5)
    var light: PortraitLight = .natural
    var lightStrength: [PortraitLight: Double] = [:]
    /// Markieren (PencilKit-Zeichnung) und die Größe der Zeichenfläche, auf die sie sich bezieht
    var markup: Data?
    var markupCanvas: CGSize?
    /// Live Photo: Schlüsselbild (Sekunde im Live-Video), nil = Originalfoto
    var keyFrame: Double?
    /// Live Photo switched off (saved as a still photo), and its sound (nil = as it was)
    var liveOff: Bool?
    var liveMuted: Bool?
    /// Bereinigen: gewischte Striche (Punkte 0…1 im unbearbeiteten Bild, Breite relativ zur Bildbreite)
    var cleanup: [CleanStroke] = []
    /// Profi-Werkzeuge der Mac-App (Apple macOS: Kurven, Tonwerte, Selektive Farbe); das iPhone rechnet sie mit.
    /// Kurven: Ausgabe (0…1) an den Eingaben 0, ¼, ½, ¾, 1 – nil = Diagonale.
    var curves: [Double]?
    /// Tonwerte: Schwarzpunkt, Mitteltöne (Gamma 0,25…4, 1 = neutral), Weißpunkt – nil = aus.
    var levels: [Double]?
    /// Selektive Farbe je Farbbereich (SelectiveHue.rawValue): Farbton −1…1, Sättigung −1…1, Helligkeit −1…1.
    var selective: [String: [Double]] = [:]
    var video: VideoTrim?
    var markupFrame: MarkupFrame?
    /// Meaning of the geometry: nil = saved up to 2.0.11 (straighten and perspective worked on the cropped picture),
    /// 2 = the crop is a frame over the turned photo (`CropSpace`). See `upgradeGeometry`.
    var geometryVersion: Int? = 2
    /// Meaning of warmth/tint: nil = saved up to 2.0.11, where both worked the wrong way round (fixed while decoding).
    var colorVersion: Int? = 2
    /// Red pupils of the flash are darkened (nil = never asked)
    var redEye: Bool?
    /// What an AI service changed, in the order it was made (nil = nothing)
    var patches: [AIPatch]?

    enum CodingKeys: String, CodingKey {
        case values, auto, autoValues, autoStrength, disabled, filter, angle, mirrored, crop, straighten, perspV, perspH
        case filterAmount, style, styleTone, styleColor, stylePalette, styleTexture, styleGrain, aperture, portraitOff, focus, light, lightStrength, markup, markupCanvas, keyFrame, cleanup
        case curves, levels, selective, video, markupFrame, geometryVersion, colorVersion, redEye, patches, liveOff, liveMuted
    }
    init() {}
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        values = try c.decodeIfPresent([Adjust: Double].self, forKey: .values) ?? [:]
        auto = try c.decodeIfPresent(Bool.self, forKey: .auto) ?? false
        autoValues = try c.decodeIfPresent([Adjust: Double].self, forKey: .autoValues) ?? [:]
        autoStrength = try c.decodeIfPresent(Double.self, forKey: .autoStrength) ?? 0
        disabled = try c.decodeIfPresent(Set<Adjust>.self, forKey: .disabled) ?? []
        filter = try c.decodeIfPresent(PhotoFilter.self, forKey: .filter) ?? .original
        angle = try c.decodeIfPresent(Int.self, forKey: .angle) ?? 0
        mirrored = try c.decodeIfPresent(Bool.self, forKey: .mirrored) ?? false
        crop = try c.decodeIfPresent(CGRect.self, forKey: .crop) ?? Self.unit
        straighten = try c.decodeIfPresent(Double.self, forKey: .straighten) ?? 0
        perspV = try c.decodeIfPresent(Double.self, forKey: .perspV) ?? 0
        perspH = try c.decodeIfPresent(Double.self, forKey: .perspH) ?? 0
        filterAmount = try c.decodeIfPresent(Double.self, forKey: .filterAmount) ?? 1
        style = try c.decodeIfPresent(PhotoStyle.self, forKey: .style) ?? .standard
        styleTone = try c.decodeIfPresent(Double.self, forKey: .styleTone) ?? 0
        styleColor = try c.decodeIfPresent(Double.self, forKey: .styleColor) ?? 0
        stylePalette = try c.decodeIfPresent(Double.self, forKey: .stylePalette) ?? 1
        styleTexture = try c.decodeIfPresent(Double.self, forKey: .styleTexture) ?? 0
        styleGrain = try c.decodeIfPresent(Double.self, forKey: .styleGrain) ?? 0
        aperture = try c.decodeIfPresent(Double.self, forKey: .aperture)
        portraitOff = try c.decodeIfPresent(Bool.self, forKey: .portraitOff) ?? false
        focus = try c.decodeIfPresent(CGPoint.self, forKey: .focus)
        light = (try? c.decodeIfPresent(PortraitLight.self, forKey: .light)) ?? .natural
        lightStrength = (try? c.decodeIfPresent([PortraitLight: Double].self, forKey: .lightStrength)) ?? [:]
        markup = try c.decodeIfPresent(Data.self, forKey: .markup)
        markupCanvas = try c.decodeIfPresent(CGSize.self, forKey: .markupCanvas)
        keyFrame = try c.decodeIfPresent(Double.self, forKey: .keyFrame)
        cleanup = try c.decodeIfPresent([CleanStroke].self, forKey: .cleanup) ?? []
        curves = try c.decodeIfPresent([Double].self, forKey: .curves)
        levels = try c.decodeIfPresent([Double].self, forKey: .levels)
        selective = try c.decodeIfPresent([String: [Double]].self, forKey: .selective) ?? [:]
        video = try c.decodeIfPresent(VideoTrim.self, forKey: .video)
        markupFrame = try c.decodeIfPresent(MarkupFrame.self, forKey: .markupFrame)
        geometryVersion = try c.decodeIfPresent(Int.self, forKey: .geometryVersion)
        colorVersion = try c.decodeIfPresent(Int.self, forKey: .colorVersion)
        redEye = try c.decodeIfPresent(Bool.self, forKey: .redEye)
        patches = try c.decodeIfPresent([AIPatch].self, forKey: .patches)
        liveOff = try c.decodeIfPresent(Bool.self, forKey: .liveOff)
        liveMuted = try c.decodeIfPresent(Bool.self, forKey: .liveMuted)
        if colorVersion == nil { upgradeColor() }
        if geometryVersion == nil, straighten == 0, perspV == 0, perspH == 0 { geometryVersion = 2 }   // same thing in both
    }

    /// Up to 2.0.11 “warmer” made the photo cooler and “magenta” greener. The saved look was chosen by eye, so the
    /// values change sign and the warm/cool filters swap: the photo keeps looking the way it was saved.
    private mutating func upgradeColor() {
        for a in [Adjust.warmth, .tint] { if let v = values[a], v != 0 { values[a] = -v } }
        switch filter {
        case .vividWarm: filter = .vividCool
        case .vividCool: filter = .vividWarm
        case .dramaticWarm: filter = .dramaticCool
        case .dramaticCool: filter = .dramaticWarm
        default: break
        }
        colorVersion = 2
    }

    /// „Änderungen einsetzen“ übernimmt nur Licht/Farbe/Filter, nicht den Zuschnitt (wie Apple).
    mutating func pasteColor(from o: EditState) {
        values = o.values; auto = o.auto; autoValues = o.autoValues; autoStrength = o.autoStrength
        disabled = o.disabled; filter = o.filter; filterAmount = o.filterAmount
        style = o.style; styleTone = o.styleTone; styleColor = o.styleColor; stylePalette = o.stylePalette
        styleTexture = o.styleTexture; styleGrain = o.styleGrain
        curves = o.curves; levels = o.levels; selective = o.selective
    }

    /// Only what decides the picture before its colours (see EditRenderer.prepare)
    var geometryOnly: EditState {
        var s = EditState()
        s.crop = crop; s.angle = angle; s.mirrored = mirrored; s.straighten = straighten; s.perspV = perspV; s.perspH = perspH
        s.geometryVersion = geometryVersion
        s.aperture = aperture; s.portraitOff = portraitOff; s.focus = focus; s.light = light; s.lightStrength = lightStrength; s.redEye = redEye
        s.patches = patches
        return s
    }
    /// Everything but crop, turns, drawing and cut: how the whole photo looks behind the crop frame
    var lookOnly: EditState {
        var s = self
        s.crop = Self.unit; s.angle = 0; s.mirrored = false; s.straighten = 0; s.perspV = 0; s.perspH = 0; s.geometryVersion = 2
        s.markup = nil; s.markupCanvas = nil; s.markupFrame = nil; s.video = nil; s.liveOff = nil; s.liveMuted = nil
        return s
    }

    /// Where a drawing made right now would sit
    var currentMarkupFrame: MarkupFrame { MarkupFrame(crop: crop, angle: angle, mirrored: mirrored, straighten: straighten) }

    static let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
    /// Alles, was die App selbst rechnen muss (Server kann nur Zuschnitt + 90°-Drehung + Spiegeln).
    var hasColor: Bool {
        filter != .original || Adjust.allCases.contains { abs(value($0)) > 0.005 } || straighten != 0 || perspV != 0 || perspH != 0
            || hasStyle || hasPortrait || markup != nil || keyFrame != nil || !cleanup.isEmpty || hasPro || redEye == true
    }
    var hasPro: Bool {
        (curves.map { c in zip(c, [0, 0.25, 0.5, 0.75, 1]).contains { abs($0 - $1) > 0.003 } } ?? false)
            || (levels.map { abs($0[0]) > 0.003 || abs($0[1] - 1) > 0.003 || abs($0[2] - 1) > 0.003 } ?? false)
            || selective.values.contains { $0.contains { abs($0) > 0.003 } }
    }
    /// Porträt wirkt gerade (Tiefenunschärfe oder Licht) – dafür braucht der Renderer die Tiefendaten
    var hasPortrait: Bool { !portraitOff && (aperture != nil || light != .natural) }
    func strength(_ l: PortraitLight) -> Double { lightStrength[l] ?? 0.5 }
    var hasStyle: Bool { style != .standard || styleTone != 0 || styleColor != 0 || abs(styleTexture) > 0.005 || styleGrain > 0.005 }
    /// Something Crop's “Reset” would undo
    var croppedOrTurned: Bool { hasGeometry || straighten != 0 || perspV != 0 || perspH != 0 }
    var hasGeometry: Bool { angle % 360 != 0 || mirrored || !crop.isApprox(Self.unit) }
    var isIdentity: Bool { !hasColor && !hasGeometry && video == nil && !hasPatches && liveOff != true && liveMuted != true }
    var hasPatches: Bool { patches?.isEmpty == false }
    /// The photo lies on a canvas made by Extend or Reframe: the depth map and the first photo's own places no longer fit it
    var isExtended: Bool { patches?.contains { $0.canvas != nil } == true }

    /// What Clean Up took away from the photo itself (not from a canvas around it): the depth map still shows it
    var removedStrokes: [CleanStroke] {
        (patches ?? []).prefix { $0.canvas == nil }.filter { $0.removed == true }.flatMap(\.strokes)
    }

    /// What changed between two steps, for "Undo Rotation" in the menu
    static func change(_ a: EditState, _ b: EditState) -> String? {
        if (a.patches ?? []) != (b.patches ?? []) {
            let more = (a.patches ?? []).count > (b.patches ?? []).count ? a.patches : b.patches
            guard let c = more?.last?.canvas else { return "Clean Up" }
            return c.perspV != 0 || c.perspH != 0 ? "Reframe" : "Extend"
        }
        if a.angle != b.angle { return "Rotation" }
        if a.mirrored != b.mirrored { return "Flip" }
        if a.straighten != b.straighten { return "Straighten" }
        if a.perspV != b.perspV || a.perspH != b.perspH { return "Perspective" }
        if a.crop != b.crop { return "Crop" }
        if a.filter != b.filter || a.filterAmount != b.filterAmount { return "Change Filter" }
        if a.auto != b.auto || a.autoStrength != b.autoStrength { return "Auto" }
        if let k = Adjust.allCases.first(where: { a.values[$0] != b.values[$0] || a.disabled.contains($0) != b.disabled.contains($0) }) { return k.title }
        if a.style != b.style || a.styleTone != b.styleTone || a.styleColor != b.styleColor || a.stylePalette != b.stylePalette
            || a.styleTexture != b.styleTexture || a.styleGrain != b.styleGrain { return "Style" }
        if a.aperture != b.aperture || a.light != b.light || a.portraitOff != b.portraitOff || a.focus != b.focus || a.lightStrength != b.lightStrength {
            return a.light != b.light || a.lightStrength != b.lightStrength ? "Lighting Effect" : "Portrait"
        }
        if a.markup != b.markup { return "Markup" }
        if a.redEye != b.redEye { return "Red-Eye" }
        if a.keyFrame != b.keyFrame { return "Key Photo" }
        if (a.liveOff ?? false) != (b.liveOff ?? false) { return "Live" }
        if (a.liveMuted ?? false) != (b.liveMuted ?? false) { return "Sound" }
        if a.video?.isMuted != b.video?.isMuted, a.video?.isMuted == true || b.video?.isMuted == true { return "Sound" }
        if a.video?.speed != b.video?.speed { return "Speed" }
        return a.video == b.video ? nil : "Trim"
    }

    /// Wirksamer Wert: ausgeschaltet → 0, sonst Nutzerwert, sonst Auto-Vorschlag.
    func value(_ a: Adjust) -> Double {
        if disabled.contains(a) { return 0 }
        return values[a] ?? autoValue(a)
    }
    /// Angezeigter Wert, auch wenn der Regler gerade ausgeschaltet ist.
    func storedValue(_ a: Adjust) -> Double { values[a] ?? autoValue(a) }
    func autoValue(_ a: Adjust) -> Double {
        guard auto, let v = autoValues[a] else { return 0 }
        return min(a.range.upperBound, max(a.range.lowerBound, (v * (1 + autoStrength) * 100).rounded() / 100))
    }
    /// true, wenn der Wert nur von „Auto“ kommt (Ring weiß statt gelb).
    func isAuto(_ a: Adjust) -> Bool { values[a] == nil && autoValue(a) != 0 }

    // Zuschnitt in Anzeige-Koordinaten (nach Drehen/Spiegeln) ↔ Original-Koordinaten
    var displayCrop: CGRect {
        get {
            var r = crop
            for _ in 0..<(angle / 90 % 4) { r = CGRect(x: 1 - r.maxY, y: r.minX, width: r.height, height: r.width) }
            if mirrored { r.origin.x = 1 - r.maxX }
            return r
        }
        set {
            var r = newValue
            if mirrored { r.origin.x = 1 - r.maxX }
            for _ in 0..<(angle / 90 % 4) { r = CGRect(x: r.minY, y: 1 - r.maxX, width: r.height, height: r.width) }
            crop = r
        }
    }
}

extension CGRect {
    func isApprox(_ o: CGRect) -> Bool {
        abs(minX - o.minX) < 0.002 && abs(minY - o.minY) < 0.002 && abs(width - o.width) < 0.002 && abs(height - o.height) < 0.002
    }
}

/// Porträtlicht wie in Fotos (Reihenfolge wie dort).
enum PortraitLight: String, CaseIterable, Identifiable, Codable {
    case natural, studio, contour, stage, stageMono, highKeyMono
    var id: String { rawValue }
    var title: String {
        switch self {
        case .natural: String(localized: "NATÜRLICHES LICHT"); case .studio: String(localized: "STUDIOLICHT")
        case .contour: String(localized: "KONTURENLICHT"); case .stage: String(localized: "BÜHNENLICHT")
        case .stageMono: String(localized: "BÜHNENLICHT MONO"); case .highKeyMono: String(localized: "HIGH-KEY-LICHT MONO")
        }
    }
    var symbol: String {
        switch self {
        case .natural: "sun.max"; case .studio: "light.max"; case .contour: "circle.lefthalf.filled"
        case .stage: "theatermasks"; case .stageMono: "theatermasks.fill"; case .highKeyMono: "circle.dotted"
        }
    }
}

enum EditError: LocalizedError {
    case render, keyFrame
    var errorDescription: String? {
        switch self {
        case .render: String(localized: "Bild konnte nicht berechnet werden")
        case .keyFrame: "The chosen key photo couldn’t be loaded. Nothing was changed."
        }
    }
}
