import UIKit
import Photos
import AVFoundation
import ImageIO

/// Fills ProRes and Imports: Apple gives apps no way to ask Photos for them, so the files themselves are looked into, each
/// once (`FileMarkRules`). On the iPhone only what is there without a download; the others from Drime, a few kilobytes each,
/// on Wi-Fi, one after the other. No answer is not a "no": such a file is asked again at a later start.
@MainActor
final class FileMarks {
    static let shared = FileMarks()
    /// Item → its categories, separated by spaces; empty: looked into, none
    private(set) var all: [String: String] = [:]
    private var job: Task<Void, Never>?
    private var failed: Set<String> = []
    private var notBefore = Date.distantPast
    private var unsaved = 0

    /// Can be made again from the files, hence apart from the ledger
    private nonisolated static let file = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Drime/file-marks.json")

    private init() {
        if let d = try? Data(contentsOf: Self.file), let m = try? JSONDecoder().decode([String: String].self, from: d) { all = m }
    }

    nonisolated static func tags(_ mark: String?) -> [String] {
        (mark ?? "").split(separator: " ").map { PhotoIndex.tagPrefix + $0 }
    }

    private var awake: Bool { UIApplication.shared.applicationState == .active }

    func kick() {
        guard job == nil, awake else { return }
        job = Task {
            let found = await run()
            job = nil
            if found { PhotoIndex.shared.rebuildSoon(after: 0.2) }
        }
    }

    private func run() async -> Bool {
        let items = PhotoIndex.shared.items, known = all, skip = failed
        let list = await Task.detached(priority: .utility) { Self.open(items, known: known, skip: skip) }.value
        guard !list.isEmpty else { return false }
        var found = 0, asked = 0
        func note(_ id: String, _ m: [String]) {
            all[id] = m.joined(separator: " ")
            asked += 1; unsaved += 1
            if !m.isEmpty { found += 1 }
            if unsaved >= 500 { save() }
        }

        // 1. on the iPhone
        var rest = list.filter { !$0.isLocal }
        let here = list.filter(\.isLocal)
        for start in stride(from: 0, to: here.count, by: 40) {
            guard awake else { break }
            let part = Array(here[start..<min(here.count, start + 40)])
            let lids = part.compactMap(\.localID)
            let answers = await Task.detached(priority: .utility) { await Self.look(lids) }.value
            for it in part {
                if let l = it.localID, let m = answers[l] { note(it.asset.id, m) }
                else if it.entryHash != nil { rest.append(it) }        // only in iCloud, but backed up
                else { failed.insert(it.asset.id) }
            }
            try? await Task.sleep(for: .milliseconds(50))
        }

        // 2. in Drime
        var misses = 0
        for it in rest where Date() >= notBefore {
            guard awake, DrimeAPI.shared.isConnected, Connectivity.shared.previewNetworkOK else { break }
            // the original: an edited version may have lost what it said
            var original = it.entryHash
            if case .freed(let l) = it.source { original = Ledger.shared.record(local: l)?.entryHash }
            guard let hash = original else { continue }
            if let m = await DrimeAPI.shared.fileMarks(hash, video: it.asset.isVideo, size: it.size) { misses = 0; note(it.asset.id, m) }
            else {
                failed.insert(it.asset.id); misses += 1
                // Drime has enough for now
                if misses >= 3 { failed.subtract(rest.map(\.asset.id)); notBefore = Date().addingTimeInterval(600); break }
            }
            try? await Task.sleep(for: .seconds(1))
        }
        if unsaved > 0 { save() }
        Log.note("file marks: \(found) of \(asked) files are ProRes or imported, \(list.count - asked) left")
        return found > 0
    }

    private func save() {
        unsaved = 0
        let m = all
        Task.detached(priority: .utility) {
            guard let d = try? JSONEncoder().encode(m) else { return }
            try? FileManager.default.createDirectory(at: Self.file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: Self.file, options: .atomic)
        }
    }

    /// What is still to be looked into, newest first
    private nonisolated static func open(_ items: [String: CatalogItem], known: [String: String], skip: Set<String>) -> [CatalogItem] {
        // Apple's camera made these, or they have a category of their own
        let sure = Set(["Bildschirmfotos", "Bildschirmaufnahmen", "Live Photos", "Panoramen", "Selfies"].map { PhotoIndex.tagPrefix + $0 })
        return items.values.filter { it in
            guard known[it.asset.id] == nil, !skip.contains(it.asset.id), !it.asset.isHidden, sure.isDisjoint(with: it.tags) else { return false }
            return FileMarkRules.worthLooking(name: it.filename, video: it.asset.isVideo, size: it.size,
                                              seconds: it.asset.durationMs.map { Double($0) / 1000 }, pixels: it.width * it.height, inPhotos: it.isLocal)
        }.sorted { ($0.taken, $0.asset.id) > ($1.taken, $1.asset.id) }
    }

    /// Files on this iPhone (localIdentifier → categories). Left out: those that would have to be loaded from iCloud.
    private nonisolated static func look(_ lids: [String]) async -> [String: [String]] {
        var out: [String: [String]] = [:]
        for a in await PhotoIndex.assets(lids) { if let m = await look(a) { out[a.localIdentifier] = m } }
        return out
    }

    private nonisolated static func look(_ a: PHAsset) async -> [String]? {
        guard a.mediaType == .video else {
            let o = PHContentEditingInputRequestOptions()
            o.isNetworkAccessAllowed = false
            o.canHandleAdjustmentData = { _ in true }     // the picture before any edit
            let input = await PhotosAnswer<PHContentEditingInput>.to(quiet: 10) { w in
                let id = a.requestContentEditingInput(with: o) { input, _ in w.give(input) }
                return { a.cancelContentEditingInputRequest(id) }
            }
            guard let url = input?.fullSizeImageURL, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
            let tiff = p[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
            return FileMarkRules.marks(.init(whole: tiff?[kCGImagePropertyTIFFMake] as? String))
        }
        let o = PHVideoRequestOptions()
        o.version = .original
        o.isNetworkAccessAllowed = false
        let video = await PhotosAnswer<AVAsset>.to(quiet: 10) { w in
            let id = PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in w.give(av) }
            return { PHImageManager.default().cancelImageRequest(id) }
        }
        guard let video, let tracks = try? await video.loadTracks(withMediaType: .video) else { return nil }
        var codecs: [String] = []
        for t in tracks {
            for d in (try? await t.load(.formatDescriptions)) ?? [] {
                let c = CMFormatDescriptionGetMediaSubType(d)
                codecs.append(String(decoding: [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: c >> $0) }, as: UTF8.self))
            }
        }
        // (a composition, as for some slow-motion videos, has lost what the file said)
        guard video is AVURLAsset, let about = try? await video.load(.commonMetadata) else { return FileMarkRules.marks(.unknown, codecs: codecs) }
        var make: String?
        if let m = about.first(where: { $0.commonKey == .commonKeyMake }) { make = try? await m.load(.stringValue) }
        return FileMarkRules.marks(.init(whole: make), codecs: codecs)
    }
}

extension DrimeAPI {
    /// The categories a file in Drime names itself, from its first bytes or a movie's index. nil: Drime didn't say.
    /// Asks the storage only, so no token goes along.
    func fileMarks(_ entryHash: String, video: Bool, size: Int64?) async -> [String]? {
        guard let r = try? await pieceRequest(entryHash), r.url?.host != DrimeAPI.base.host else { return nil }
        func piece(_ at: Int64, _ count: Int64) async -> Data? {
            var q = r
            q.setValue("bytes=\(at)-\(at + count - 1)", forHTTPHeaderField: "Range")
            q.timeoutInterval = 20
            guard let (d, a) = try? await session.data(for: q), let h = a as? HTTPURLResponse, h.statusCode == 206 else { return nil }
            return d
        }
        guard video else {
            guard let d = await piece(0, 131_072) else { return nil }
            return FileMarkRules.marks(FileMarkRules.camera(photo: d))
        }
        var at: Int64 = 0
        for _ in 0..<12 {
            guard let d = await piece(at, 4096) else { return nil }
            switch FileMarkRules.findIndex(d, base: at) {
            case .nothing: return []
            case .further(let next):
                if let size, size > 0, next + 16 > size { return [] }
                at = next
            case .index(let start, let length):
                guard let index = await piece(start, min(length, 1 << 20)) else { return nil }
                var m = FileMarkRules.movie(index: index, whole: length <= 1 << 20)
                // a long movie: what it says about the camera stands at the end of its index
                if m.camera == .unknown, let end = await piece(start + length - 65_536, 65_536) { m.camera = FileMarkRules.movie(index: end, whole: true).camera }
                return FileMarkRules.marks(m.camera, codecs: m.codecs)
            }
        }
        return []
    }
}
