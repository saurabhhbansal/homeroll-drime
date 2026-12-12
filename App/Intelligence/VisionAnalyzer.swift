import Foundation
import CoreGraphics
import ImageIO
import Vision
import CoreImage

/// What the iPhone learned about one photo, all on device (Apple's Vision framework, Neural Engine).
/// Small on purpose: it is kept for every photo, searched in memory and synced to Drime by content hash.
struct ContentAnalysis: Codable, Sendable, Equatable {
    /// Scene and object labels from Vision's built-in taxonomy (identifier → confidence, only confident ones).
    var labels: [String: Float] = [:]
    /// Text in the picture (Live Text), lines joined with newlines.
    var text: String = ""
    /// Category tags without prefix ("Belege", "Dokumente", "Haustiere" …), the names HomeRoll's categories use.
    var categories: [String] = []
    /// Number of faces (People builds on this).
    var faces: Int = 0
    /// Analyzer version that produced this (older ones are analyzed again).
    var version: Int = VisionAnalyzer.version
}

enum VisionAnalyzer {
    static let version = 1

    /// Long edge of the image handed to Vision. Big enough for Live Text in a receipt photo, small enough to be quick.
    static let edge: CGFloat = 1280

    /// Runs every request on the same decoded image in one pass (Vision shares the scaled buffers between them).
    /// Faces come back separately (People keeps them in their own store).
    struct Output: Sendable {
        var analysis: ContentAnalysis
        var faces: [DetectedFace]
        /// MobileCLIP picture vector (natural-language search), when the model is there
        var clip: [Float]?
    }

    static func analyze(_ source: CGImage, orientation: CGImagePropertyOrientation = .up,
                        embedder: FaceEmbedder? = FaceEmbedder.shared, clip: CLIPEncoder? = CLIPEncoder.shared) throws -> Output {
        let image = upright(source, orientation)
        let classify = VNClassifyImageRequest()
        let text = VNRecognizeTextRequest()
        text.recognitionLevel = .accurate
        text.usesLanguageCorrection = true
        text.automaticallyDetectsLanguage = true
        text.minimumTextHeight = 0.012
        let codes = VNDetectBarcodesRequest()
        codes.symbologies = [.qr, .aztec, .dataMatrix, .microQR]
        let animals = VNRecognizeAnimalsRequest()
        let faces = VNDetectFaceLandmarksRequest()

        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([classify, text, codes, animals, faces])

        var a = ContentAnalysis()
        for o in classify.results ?? [] where keep(o) { a.labels[o.identifier] = (o.confidence * 1000).rounded() / 1000 }
        let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first }.filter { $0.confidence >= 0.3 }.map(\.string)
        a.text = lines.joined(separator: "\n")
        let found = FaceEmbedder.faces(faces.results ?? [], in: image, embedder: embedder)
        a.faces = found.filter { $0.w >= 0.04 }.count
        let pets = (animals.results ?? []).filter { $0.confidence >= 0.6 }.flatMap { $0.labels.prefix(1).map(\.identifier) }
        let qr = !(codes.results ?? []).isEmpty
        a.categories = categories(labels: a.labels, lines: lines, qr: qr, pets: !pets.isEmpty)
        return Output(analysis: a, faces: found, clip: clip?.embed(image: image))
    }

    /// Faces only (detection, landmarks, identity vector) – for photos whose labels, text and picture vector are
    /// already there and only the faces need their vectors again (a new face model or alignment). A fraction of
    /// the full analysis: no classification, Live Text, codes, animals or picture vector.
    static func faces(_ source: CGImage, orientation: CGImagePropertyOrientation = .up,
                      embedder: FaceEmbedder? = FaceEmbedder.shared) throws -> [DetectedFace] {
        let image = upright(source, orientation)
        let faces = VNDetectFaceLandmarksRequest()
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([faces])
        return FaceEmbedder.faces(faces.results ?? [], in: image, embedder: embedder)
    }

    /// The picture as it is seen (EXIF orientation applied), so face boxes and crops need no further turning.
    static func upright(_ cg: CGImage, _ o: CGImagePropertyOrientation) -> CGImage {
        guard o != .up else { return cg }
        let ci = CIImage(cgImage: cg).oriented(o)
        return FaceEmbedder.ci.createCGImage(ci, from: ci.extent) ?? cg
    }

    /// Confident labels only: either Vision's own curve says the label is right 9 times in 10 at this confidence
    /// (Apple's "high precision" filter for search), or the confidence is high on its own.
    private static func keep(_ o: VNClassificationObservation) -> Bool {
        guard o.confidence >= 0.05 else { return false }
        if o.hasPrecisionRecallCurve, o.hasMinimumRecall(0.01, forPrecision: 0.9) { return true }
        return o.confidence >= 0.25
    }

    // MARK: Categories (Apple's Utilities: Receipts, Handwriting, Illustrations, QR Codes, Documents; Pets)

    static func categories(labels: [String: Float], lines: [String], qr: Bool, pets: Bool) -> [String] {
        var out: [String] = []
        func has(_ names: [String], _ min: Float = 0.3) -> Bool { names.contains { (labels[$0] ?? 0) >= min } }
        let words = lines.reduce(0) { $0 + $1.split(whereSeparator: \.isWhitespace).count }
        let joined = SearchText.fold(lines.joined(separator: " "))

        if qr { out.append("QR-Codes") }
        if pets || has(["dog", "cat", "puppy", "kitten"], 0.5) { out.append("Haustiere") }

        let receiptWords = ["total", "subtotal", "sub total", "grand total", "amount", "tax", "gst", "cgst", "sgst", "vat",
                            "invoice", "receipt", "bill", "cash", "change", "qty", "summe", "mwst", "betrag", "rechnung",
                            "quittung", "beleg", "paid", "payment", "card", "upi", "inr", "rs."]
        let money = lines.filter { $0.range(of: #"(?:[$€£₹¥]|rs\.?|inr)\s?\d|\d[.,]\d{2}\b"#, options: [.regularExpression, .caseInsensitive]) != nil }.count
        let receiptHits = receiptWords.filter { joined.range(of: "\\b\(NSRegularExpression.escapedPattern(for: $0))\\b", options: .regularExpression) != nil }.count
        if has(["receipt"], 0.3) || (money >= 3 && receiptHits >= 2) { out.append("Belege") }

        if has(["handwriting"], 0.3) { out.append("Handschrift") }
        if has(["illustrations", "painting"], 0.5) { out.append("Illustrationen") }
        if has(["document", "printed_page"], 0.3) || words >= 40 {
            if !out.contains("Belege") { out.append("Dokumente") }
        }
        return out
    }

    // MARK: Matching a search

    /// How well a photo matches the words typed (0 = not at all). Labels count by confidence, text and categories fully.
    static func score(_ a: ContentAnalysis, words: [String]) -> Float {
        guard !words.isEmpty else { return 0 }
        var total: Float = 0
        let text = SearchText.fold(a.text)
        for w in words {
            var best: Float = 0
            for (label, conf) in a.labels where SearchText.labelMatches(label, w) { best = max(best, 0.5 + conf / 2) }
            if SearchText.textContains(text, w) { best = max(best, 0.9) }
            for c in a.categories where SearchText.categoryMatches(c, w) { best = max(best, 1) }
            if best == 0 { return 0 }      // every word must match something
            total += best
        }
        return total / Float(words.count)
    }
}

/// Text normalisation for search: case, accents and width folded, so "Cafe" finds "CAFÉ".
enum SearchText {
    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
    }

    /// Live Text match: anywhere for a real word, only at the start of a word for one or two letters
    /// (typing "a" must not list every photo with text in it). `text` and `word` are folded.
    static func textContains(_ text: String, _ word: String) -> Bool {
        guard word.count < 3 else { return text.contains(word) }
        var from = text.startIndex
        while let r = text.range(of: word, range: from..<text.endIndex) {
            if r.lowerBound == text.startIndex { return true }
            let before = text[text.index(before: r.lowerBound)]
            if !before.isLetter && !before.isNumber { return true }
            from = text.index(after: r.lowerBound)
        }
        return false
    }

    static func words(_ q: String) -> [String] {
        fold(q).split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init).filter { !$0.isEmpty && !stopWords.contains($0) }
    }

    static let stopWords: Set<String> = ["a", "an", "the", "my", "our", "of", "in", "on", "at", "with", "and", "photo", "photos",
                                         "picture", "pictures", "pic", "pics", "image", "images", "ein", "eine", "der", "die", "das",
                                         "mein", "meine", "im", "am", "mit", "und", "von", "foto", "fotos", "bild", "bilder"]

    /// Singular of an English or German search word ("dogs" → "dog", "beaches" → "beach").
    static func stem(_ w: String) -> String {
        if w.count > 4, w.hasSuffix("ies") { return String(w.dropLast(3)) + "y" }
        if w.count > 4, w.hasSuffix("ches") || w.hasSuffix("shes") || w.hasSuffix("xes") { return String(w.dropLast(2)) }
        if w.count > 3, w.hasSuffix("s"), !w.hasSuffix("ss") { return String(w.dropLast()) }
        return w
    }

    /// Vision label identifiers are English with underscores ("sports_car", "sunset_sunrise").
    static func labelMatches(_ label: String, _ word: String) -> Bool {
        let parts = label.split(separator: "_").map(String.init)
        let w = stem(word)
        if parts.contains(where: { $0 == word || $0 == w }) { return true }
        return (synonyms[w] ?? synonyms[word])?.contains(label) == true
    }

    static func categoryMatches(_ category: String, _ word: String) -> Bool {
        let w = stem(word)
        return (categoryWords[category] ?? []).contains { $0 == word || $0 == w }
    }

    /// Words people type that are not in a label's name (English and German).
    static let synonyms: [String: Set<String>] = [
        "puppy": ["dog"], "doggy": ["dog"], "hund": ["dog"], "welpe": ["dog"],
        "kitty": ["cat", "kitten"], "kitten": ["cat", "kitten"], "katze": ["cat", "kitten"],
        "pet": ["dog", "cat"], "haustier": ["dog", "cat"],
        "auto": ["car", "automobile", "vehicle"], "wagen": ["car", "automobile"], "sportscar": ["sportscar"],
        "strand": ["beach", "shore"], "sea": ["ocean", "water_body", "shore"], "meer": ["ocean", "water_body"],
        "berg": ["mountain"], "hill": ["hill", "mountain"], "hugel": ["hill"],
        "sonnenuntergang": ["sunset_sunrise"], "sonnenaufgang": ["sunset_sunrise"], "sunset": ["sunset_sunrise"],
        "sunrise": ["sunset_sunrise"], "dusk": ["sunset_sunrise"], "dawn": ["sunset_sunrise"],
        "essen": ["food"], "meal": ["food"], "dinner": ["food"], "lunch": ["food"], "breakfast": ["food"],
        "schnee": ["snow"], "winter": ["snow"], "baum": ["tree"], "blume": ["flower"],
        "himmel": ["sky"], "wolken": ["cloudy"], "cloud": ["cloudy"],
        "kind": ["child", "baby"], "kinder": ["child"], "kid": ["child"], "toddler": ["child", "baby"],
        "geburtstag": ["birthday_cake", "cake"], "birthday": ["birthday_cake", "cake"], "kuchen": ["cake"],
        "hochzeit": ["wedding", "bride", "wedding_dress"], "marriage": ["wedding", "bride"],
        "party": ["celebration", "nightclub"], "fest": ["celebration"], "festival": ["celebration", "fireworks"],
        "diwali": ["fireworks", "sparkler", "celebration"], "konzert": ["concert"],
        "gebaude": ["building", "structure"], "house": ["house_single", "building"], "haus": ["house_single", "building"],
        "stadt": ["cityscape", "street"], "city": ["cityscape", "street"], "skyline": ["cityscape"],
        "wasser": ["water"], "see": ["lake"], "fluss": ["river"], "wald": ["forest"], "woods": ["forest"],
        "pferd": ["horse"], "vogel": ["bird"], "fisch": ["fish"], "boot": ["boat"], "ship": ["cruise_ship", "warship", "watercraft", "boat"],
        "schiff": ["cruise_ship", "watercraft", "boat"], "flugzeug": ["airplane", "aircraft"], "plane": ["airplane", "aircraft"],
        "flight": ["airplane", "aircraft"], "zug": ["train"], "fahrrad": ["bicycle"], "bike": ["bicycle", "motorcycle"],
        "motorrad": ["motorcycle"], "garten": ["garden"], "drink": ["drink", "juice", "tea_drink"], "getrank": ["drink"],
        "tea": ["tea_drink", "teapot", "bubble_tea"], "kaffee": ["coffee"], "bier": ["beer"], "wein": ["wine", "sparkling_wine"],
        "burger": ["hamburger"], "eis": ["ice_cream", "ice"], "cash": ["money"], "geld": ["money"],
        "tower": ["tower", "clock_tower", "belltower"], "turm": ["tower"], "strasse": ["street", "road"],
    ]

    /// Search words for the category tags.
    static let categoryWords: [String: [String]] = [
        "Belege": ["receipt", "receipts", "bill", "invoice", "beleg", "belege", "quittung", "rechnung"],
        "Dokumente": ["document", "documents", "dokument", "dokumente", "paper", "papers"],
        "Handschrift": ["handwriting", "handwritten", "handschrift", "notes", "note"],
        "Illustrationen": ["illustration", "illustrations", "drawing", "drawings", "cartoon", "illustrationen", "zeichnung"],
        "QR-Codes": ["qr", "qrcode", "barcode"],
        "Haustiere": ["pet", "pets", "haustier", "haustiere"],
    ]
}
