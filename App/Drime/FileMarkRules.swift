import Foundation

/// What a file says about itself that Photos does not tell apps: whether a video is ProRes, and which camera a photo or
/// video comes from. Foundation only – scripts/check-file-marks.swift tests it on files made by Apple's own writers.
enum FileMarkRules {
    static let proRes = "ProRes", imported = "Importe"

    /// What a file says about the camera: its maker, that there was none, or nothing certain (part of a file, say)
    enum Camera: Equatable {
        case maker(String), none, unknown
        /// All of the file was read: no maker means no camera
        init(whole make: String?) {
            let m = (make ?? "").trimmingCharacters(in: CharacterSet(charactersIn: " \0\n\t"))
            self = m.isEmpty ? .none : .maker(m)
        }
    }

    /// Not shot with an iPhone or iPad (the owner's rule): another maker's camera or phone, or no camera at all (saved from
    /// a messenger or the web). Screenshots and screen recordings have categories of their own and are never asked about.
    static func isImport(_ c: Camera) -> Bool {
        switch c {
        case .maker(let m): !m.lowercased().hasPrefix("apple")
        case .none: true
        case .unknown: false
        }
    }

    /// Apple's codes: apch, apcn, apcs, apco (422 HQ, 422, LT, Proxy), ap4h, ap4x (4444), aprn, aprh (RAW)
    static func isProRes(codec: String) -> Bool { ["apch", "apcn", "apcs", "apco", "ap4h", "ap4x", "aprn", "aprh"].contains(codec) }

    static func marks(_ camera: Camera, codecs: [String] = []) -> [String] {
        (codecs.contains(where: isProRes) ? [proRes] : []) + (isImport(camera) ? [imported] : [])
    }

    /// Is the file worth opening? Most are not: the names the iPhone's own camera gives.
    /// (Not "IMG_1234.JPG": Canon counts like that, too.) `size`, `seconds`: nil or 0 when not known.
    static func worthLooking(name: String?, video: Bool, size: Int64?, seconds: Double?, pixels: Int, inPhotos: Bool = false) -> Bool {
        let n = (name ?? "").lowercased(), ext = (n as NSString).pathExtension
        let own = n.hasPrefix("img_")
        // (a PNG with such a name is most likely a screenshot; for those in Photos, Photos has told)
        guard video else { return !(own && (["heic", "heif"].contains(ext) || ext == "png" && !inPhotos)) }
        guard own, ext == "mov", let size, size > 0, let seconds, seconds > 0, pixels > 0 else { return true }
        // ProRes Proxy, the smallest, takes about 17 bits a second for each pixel; the iPhone's other formats mostly far less
        return Double(size) * 8 / seconds / Double(pixels) >= 10
    }

    // MARK: Photos

    /// The camera from the first part of a file. Where the format keeps its EXIF elsewhere, no maker means nothing.
    static func camera(photo d: Data) -> Camera {
        if let m = make(photo: d) { return Camera(whole: m) }
        let b = [UInt8](d.prefix(16))
        guard b.count == 16 else { return .unknown }
        if b.starts(with: [0xFF, 0xD8, 0xFF]) || b.starts(with: [0x89, 0x50, 0x4E, 0x47]) || b.starts(with: "GIF8".utf8)
            || (b.starts(with: "RIFF".utf8) && b[8...11].elementsEqual("WEBP".utf8)) { return .none }
        // HEIC, AVIF: the list of its parts comes first and would name the EXIF
        if b[4...7].elementsEqual("ftyp".utf8), ["heic", "heix", "mif1", "avif"].contains(String(decoding: b[8...11], as: UTF8.self)),
           d.range(of: Data("iinf".utf8)) != nil, d.range(of: Data("Exif".utf8)) == nil { return .none }
        return .unknown
    }

    /// The camera's maker (EXIF) from the first part of a file: JPEG, HEIC, TIFF and the RAW formats built like it, CR3.
    static func make(photo d: Data) -> String? {
        let b = [UInt8](d)
        if let m = make(tiff: b, at: 0) { return m }
        for (word, skip) in [("Exif\0\0", 6), ("CMT1", 4)] {
            var from = d.startIndex
            while let r = d.range(of: Data(word.utf8), in: from..<d.endIndex) {
                if let m = make(tiff: b, at: r.lowerBound - d.startIndex + skip) { return m }
                from = r.lowerBound + 1
            }
        }
        return nil
    }

    private static func make(tiff b: [UInt8], at start: Int) -> String? {
        guard start + 8 <= b.count else { return nil }
        let little: Bool
        switch (b[start], b[start + 1], b[start + 2], b[start + 3]) {
        case (0x49, 0x49, 0x2A, 0), (0x49, 0x49, 0x52, 0x4F), (0x49, 0x49, 0x52, 0x53), (0x49, 0x49, 0x55, 0): little = true   // also Olympus, Panasonic
        case (0x4D, 0x4D, 0, 0x2A): little = false
        default: return nil
        }
        func number(_ at: Int, _ n: Int) -> Int? {
            guard at >= start, at + n <= b.count else { return nil }
            let part = b[at..<(at + n)]
            return (little ? Array(part.reversed()) : Array(part)).reduce(0) { $0 << 8 | Int($1) }
        }
        guard let first = number(start + 4, 4), let count = number(start + first, 2) else { return nil }
        for i in 0..<count {
            let e = start + first + 2 + i * 12
            guard let tag = number(e, 2), let length = number(e + 4, 4) else { return nil }
            guard tag == 0x010F else { continue }
            guard length > 0, length < 200, let far = number(e + 8, 4) else { return nil }
            let at = length <= 4 ? e + 8 : start + far
            guard at + length <= b.count else { return nil }
            return String(decoding: b[at..<(at + length)].prefix { $0 != 0 }, as: UTF8.self)
        }
        return nil
    }

    // MARK: Videos

    enum Step: Equatable { case index(at: Int64, size: Int64), further(Int64), nothing }

    /// Where a movie keeps its index ("moov"), often behind the pictures: reads the boxes in this piece of the file, which
    /// begins with one at `base`. `further`: go on reading there.
    static func findIndex(_ d: Data, base: Int64) -> Step {
        let b = [UInt8](d)
        func number(_ at: Int, _ n: Int) -> UInt64 { b[at..<(at + n)].reduce(0) { $0 << 8 | UInt64($1) } }
        var at = 0
        while at + 16 <= b.count {
            let kind = b[(at + 4)..<(at + 8)]
            guard kind.allSatisfy({ (0x20...0x7E).contains($0) }) else { return .nothing }
            var size = number(at, 4)
            if size == 1 { size = number(at + 8, 8) }
            guard size >= 8, let whole = Int64(exactly: size), whole < 1 << 50 else { return .nothing }
            if kind.elementsEqual("moov".utf8) { return .index(at: base + Int64(at), size: whole) }
            guard Int64(at) + whole + 16 <= Int64(b.count) else { return .further(base + Int64(at) + whole) }
            at += Int(whole)
        }
        return .nothing
    }

    /// The codecs and the camera named in a movie's index; `whole`: that is all of it
    static func movie(index d: Data, whole: Bool) -> (codecs: [String], camera: Camera) {
        var codecs: [String] = [], from = d.startIndex
        // "stsd": version 4, count 4, then the first entry: its size 4, its codec 4
        while let r = d.range(of: Data("stsd".utf8), in: from..<d.endIndex) {
            from = r.upperBound
            if r.upperBound + 16 <= d.endIndex { codecs.append(String(decoding: d[(r.upperBound + 12)..<(r.upperBound + 16)], as: UTF8.self)) }
        }
        // "©mak": length 2, language 2, text
        if let r = d.range(of: Data([0xA9, 0x6D, 0x61, 0x6B])), r.upperBound + 4 <= d.endIndex {
            let n = Int(d[r.upperBound]) << 8 | Int(d[r.upperBound + 1])
            if n > 0, n < 200, r.upperBound + 4 + n <= d.endIndex {
                return (codecs, Camera(whole: String(decoding: d[(r.upperBound + 4)..<(r.upperBound + 4 + n)], as: UTF8.self)))
            }
        }
        // Apple's way: a list of keys, then the values
        if let key = d.range(of: Data("com.apple.quicktime.make".utf8)) {
            let apple = d.range(of: Data("Apple".utf8), in: key.upperBound..<d.endIndex) != nil
            return (codecs, apple ? .maker("Apple") : whole ? .maker("?") : .unknown)
        }
        return (codecs, whole ? .none : .unknown)
    }
}
