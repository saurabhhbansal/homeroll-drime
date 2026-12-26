import Foundation
import Photos
import CoreLocation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Answers the requests the screens make to their photo server, from the iPhone's Photos library and Drime.
/// The interface stays exactly as upstream wrote it; only what is behind `ImmichClient` changed.
@MainActor
final class LocalServer {
    static let shared = LocalServer()
    private var index: PhotoIndex { .shared }
    private var details: [String: [String: Any]] = [:]

    enum Failure: LocalizedError {
        case unsupported, notFound, readOnly
        var errorDescription: String? {
            switch self {
            case .unsupported: String(localized: "Not available with Drime")
            case .notFound: String(localized: "Not found")
            case .readOnly: String(localized: "Items in shared albums can't be changed.")
            }
        }
    }

    /// `atOnce`: a screen that has nothing to show yet takes the last finished list instead of waiting for the next one.
    func handle(_ path: String, query: [String: String], method: String, body: Data?, atOnce: Bool = false) async throws -> Data {
        if !atOnce || !index.answersNow { await index.settled() }
        if path.hasPrefix("timeline") || path == "users/me" { Log.note("\(method) \(path) \(query) months=\(index.months.count)") }
        let f = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        let p = path.split(separator: "/").map(String.init)
        switch method {
        case "GET": return try await get(p, query)
        case "POST": return try await post(p, f)
        case "PUT": return try await put(p, f)
        case "PATCH": return try await patch(p, f)
        case "DELETE": return try await delete(p, f)
        default: throw Failure.unsupported
        }
    }

    private func json(_ v: Any) throws -> Data { try JSONSerialization.data(withJSONObject: v) }
    private let ok = Data("{}".utf8)

    // MARK: GET

    private func get(_ p: [String], _ q: [String: String]) async throws -> Data {
        switch p.first ?? "" {
        case "users":
            if p.count > 1 && p[1] == "me" { return try json(me) }
            return try json([])
        case "server":
            switch p.last {
            case "version": return try json(["major": 1, "minor": 0, "patch": 0])
            case "features": return try json(["realtimeTranscoding": false, "oauth": false, "passwordLogin": true])
            default: return try json([:])
            }
        case "timeline":
            if p.last == "buckets" {
                return try json(index.months.keys.sorted().map { ["timeBucket": $0, "count": index.months[$0]!.count] as [String: Any] })
            }
            return try json(columns(index.months[q["timeBucket"] ?? ""] ?? []))
        case "assets":
            guard p.count >= 2 else { throw Failure.notFound }
            if p[1] == "statistics" {
                let c = index.counts   // counted once per build, for every screen
                return try json(["images": c.photos, "videos": c.videos, "total": c.photos + c.videos])
            }
            let id = p[1]
            if p.count == 2 { return try json(await detail(id)) }
            if p[2] == "edits" { return try json(["edits": []]) }
            if p[2] == "metadata", p.count > 3 {
                guard let s = Ledger.shared.extra(id).metadata[p[3]], let v = try? JSONSerialization.jsonObject(with: Data(s.utf8))
                else { return try json([:]) }
                return try json(["key": p[3], "value": v])
            }
            throw Failure.notFound
        case "albums":
            if p.count == 1 {
                // iCloud Shared Albums (view-only, listed apart from the own albums like in Photos)
                if q["shared"] == "true" { return try json(index.sharedAlbums.map { Albums.sharedJSON($0) }) }
                if let a = q["assetId"] {
                    if index.isShared(a) { return try json(index.sharedAlbums.filter { $0.members.contains(a) }.map { Albums.sharedJSON($0) }) }
                    return try json(Albums.list(containing: a).map { $0.json })
                }
                return try json(Albums.list().map { $0.json })
            }
            if let shared = index.sharedAlbum(p[1]) {
                if p.count > 2, p[2] == "map-markers" { return try json(markers(shared.members)) }
                return try json(Albums.sharedJSON(shared))
            }
            guard let album = Albums.album(p[1]) else { throw Failure.notFound }
            if p.count > 2, p[2] == "map-markers" { return try json(markers(Albums.members(album))) }
            return try json(album.json)
        case "map": return try json(markers(index.months.values.flatMap { $0 }))
        case "people":
            let faces = FaceStore.shared
            // photos deleted from the library or hidden do not count towards a person
            let counts = personCounts
            if p.count == 1 {
                let withHidden = q["withHidden"] == "true"
                let all = faces.shown(withHidden: true, counts: counts)
                let list = all.filter { withHidden || !$0.hidden }.sorted { personOrder($0, $1, counts) }
                return try json(["people": list.map(personJSON), "total": list.count, "hidden": all.filter(\.hidden).count])
            }
            guard let person = faces.person(p[1]) else { throw Failure.notFound }
            if p.count == 2 { return try json(personJSON(person)) }
            switch p[2] {
            case "statistics": return try json(["assets": counts[person.id] ?? 0])
            case "thumbnail":
                guard let d = await PersonThumbs.jpeg(person.id, visible: visibleIDs) else { throw Failure.notFound }
                return d
            default: throw Failure.notFound
            }
        case "faces":
            // the faces of one photo, boxes in a 10 000 × 10 000 frame (the screens scale them to their picture)
            guard let asset = q["id"] else { return try json([]) }
            return try json(FaceStore.shared.faces(of: asset).map { f -> [String: Any] in
                var d: [String: Any] = ["id": f.id, "imageWidth": 10_000, "imageHeight": 10_000,
                                        "boundingBoxX1": Int(f.face.x * 10_000), "boundingBoxY1": Int(f.face.y * 10_000),
                                        "boundingBoxX2": Int((f.face.x + f.face.w) * 10_000), "boundingBoxY2": Int((f.face.y + f.face.h) * 10_000)]
                if let pid = f.person, let person = FaceStore.shared.person(pid) { d["person"] = personJSON(person) }
                return d
            })
        case "tags": return try json(tags())
        case "view":
            if p.last == "unique-paths" { return try json(folders()) }
            return try json(folderItems(q["path"] ?? "").map { dto($0) })
        case "memories": return try json(memories())
        case "search":
            // places of the library, the ones with the most photos first; hidden photos are not in `months`
            let shown = index.months.values.flatMap { $0 }.compactMap { index.items[$0] }
            func groups(_ name: (CatalogItem) -> String?) -> [(name: String, items: [CatalogItem])] {
                Dictionary(grouping: shown.filter { name($0) != nil }) { name($0)! }.map { (name: $0.key, items: $0.value) }
                    .sorted { ($1.items.count, $0.name) < ($0.items.count, $1.name) }
            }
            if p.last == "cities" {
                // one photo stands for each: the newest
                return try json(groups(\.asset.city).compactMap { $0.items.max { $0.taken < $1.taken } }.map { dto($0) })
            }
            if p.last == "suggestions", q["type"] == "country" { return try json(groups(\.asset.country).map { $0.name }) }
            return try json([])
        case "duplicates":
            return try json(await Duplicates.find().map { g -> [String: Any] in
                ["duplicateId": g.keep, "suggestedKeepAssetIds": [g.keep], "assets": ([g.keep] + g.go).compactMap { index.item($0) }.map { dto($0) }]
            })
        default:
            // shared-links, partners, activities, faces …
            return try json([])
        }
    }

    private var cachedOwner: String { (me["id"] as? String) ?? "" }
    private var me: [String: Any] {
        if let a = DrimeAccountStore.account { return ["id": "drime-\(a.id)", "name": a.displayName ?? a.email, "email": a.email] }
        return ["id": "iphone", "name": UIDevice.current.name, "email": ""]
    }

    // MARK: POST

    private func post(_ p: [String], _ f: [String: Any]) async throws -> Data {
        switch p.joined(separator: "/") {
        case "search/metadata", "search/smart":
            let filter = f["filter"] as? [String: Any] ?? [:]
            let text = (f["query"] as? String ?? "").trimmingCharacters(in: .whitespaces)
            let size = max(1, min(100_000, f["size"] as? Int ?? 250))
            let offset = Int(f["cursor"] as? String ?? "") ?? 0
            let asc = ((f["orderBy"] as? [String: Any])?["direction"] as? String) == "asc"
            let smart = p == ["search", "smart"] && !text.isEmpty
            // natural language (MobileCLIP): photos that look like the sentence
            let clip = smart ? await ClipSearch.matches(text) : [:]
            var hits = search(filter, text: text, also: Set(clip.keys))
            if smart {
                // best matches first, like a similarity search
                let words = SearchText.words(text), scores = Dictionary(uniqueKeysWithValues: hits.map { it -> (String, Float) in
                    let v = VisionStore.shared.analysis(it.asset.id).map { VisionAnalyzer.score($0, words: words) } ?? 0
                    return (it.asset.id, max(v, clip[it.asset.id] ?? 0))
                })
                hits.sort { let a = scores[$0.asset.id] ?? 0, b = scores[$1.asset.id] ?? 0; return a != b ? a > b : $0.taken > $1.taken }
            } else {
                hits.sort { asc ? $0.taken < $1.taken : $0.taken > $1.taken }
            }
            let page = hits.dropFirst(offset).prefix(size)
            var a: [String: Any] = ["items": page.map { dto($0) }, "total": hits.count, "count": page.count]
            if offset + page.count < hits.count { a["nextCursor"] = String(offset + page.count) }
            return try json(["assets": a])
        case "search/random":
            let n = f["size"] as? Int ?? 12
            // only what the app picks by itself is asked for here (featured, widgets)
            return try json(index.leftOut.without(search([:], text: ""), id: \.asset.id).shuffled().prefix(n).map { dto($0) })
        case "albums":
            let name = f["albumName"] as? String ?? String(localized: "Neues Album")
            let album = try await Albums.create(name, assets: (f["assetIds"] as? [String]) ?? [])
            return try json(album.json)
        case "duplicates/resolve":
            for g in f["groups"] as? [[String: Any]] ?? [] {
                guard let keep = (g["keepAssetIds"] as? [String])?.first else { throw Failure.notFound }
                try await Duplicates.merge(keep, g["trashAssetIds"] as? [String] ?? [])
            }
            return ok
        case "trash/restore/assets", "trash/restore", "trash/empty": throw Failure.unsupported
        case "people":
            let person = FaceStore.shared.createPerson(f["name"] as? String ?? "")
            return try json(personJSON(person))
        default:
            if p.count == 3, p[0] == "people", p[2] == "merge" {
                FaceStore.shared.merge(into: p[1], (f["ids"] as? [String] ?? []).filter { $0 != p[1] })
                PersonThumbs.forget(p[1])
                VisionSync.exportSoon()
                return try json([])
            }
            throw Failure.unsupported
        }
    }

    // MARK: PUT / PATCH

    private func put(_ p: [String], _ f: [String: Any]) async throws -> Data {
        // shared albums and their items are view-only (PhotoKit can't change them)
        if p.count >= 2, p[0] == "albums", index.sharedAlbum(p[1]) != nil { throw Failure.readOnly }
        if p.count >= 2, p[0] == "assets", index.isShared(p[1]) { throw Failure.readOnly }
        if p == ["tags", "assets"], (f["assetIds"] as? [String] ?? []).contains(where: { index.isShared($0) }) { throw Failure.readOnly }
        if p == ["assets"] { try await Actions.update(f["ids"] as? [String] ?? [], f); return ok }
        if p.count == 2, p[0] == "assets" { try await Actions.update([p[1]], f); return ok }
        if p.count == 3, p[0] == "assets", p[2] == "metadata" {
            for item in f["items"] as? [[String: Any]] ?? [] {
                guard let k = item["key"] as? String, let v = item["value"],
                      let d = try? JSONSerialization.data(withJSONObject: v), let s = String(data: d, encoding: .utf8) else { continue }
                Ledger.shared.updateExtra(p[1]) { $0.metadata[k] = s }
            }
            return ok
        }
        if p.count == 3, p[0] == "albums", p[2] == "assets" {
            guard let a = Albums.album(p[1]) else { throw Failure.notFound }
            try await Albums.add(f["ids"] as? [String] ?? [], to: a)
            return try json([])
        }
        if p.count == 2, p[0] == "people" {
            guard FaceStore.shared.person(p[1]) != nil else { throw Failure.notFound }
            FaceStore.shared.updatePerson(p[1]) { r in
                if let n = f["name"] as? String { r.name = n.trimmingCharacters(in: .whitespaces) }
                if let h = f["isHidden"] as? Bool { r.hidden = h }
                if let v = f["isFavorite"] as? Bool { r.favorite = v }
                if f.keys.contains("birthDate") { r.birthDate = f["birthDate"] as? String }
                if let a = f["featureFaceAssetId"] as? String { r.coverAsset = a }
            }
            if f["featureFaceAssetId"] != nil { PersonThumbs.forget(p[1]) }
            VisionSync.exportSoon()
            return try json(personJSON(FaceStore.shared.person(p[1])!))
        }
        if p.count == 2, p[0] == "faces", let face = f["id"] as? String {
            FaceStore.shared.assign(face, to: p[1])
            VisionSync.exportSoon()
            return ok
        }
        if p == ["tags"] {
            return try json((f["tags"] as? [String] ?? []).map { ["id": $0, "value": $0] })
        }
        if p == ["tags", "assets"] {
            for tag in f["tagIds"] as? [String] ?? [] {
                for id in f["assetIds"] as? [String] ?? [] {
                    Ledger.shared.updateExtra(id) { e in
                        var t = Set((e.metadata["tags"] ?? "").split(separator: "\n").map(String.init)); t.insert(tag)
                        e.metadata["tags"] = t.sorted().joined(separator: "\n")
                    }
                }
            }
            return try json([])
        }
        throw Failure.unsupported
    }

    private func patch(_ p: [String], _ f: [String: Any]) async throws -> Data {
        if p.count == 2, p[0] == "albums", let shared = index.sharedAlbum(p[1]) {
            // only what this app keeps itself (sort order, key photo) – the album belongs to iCloud
            guard f["albumName"] == nil else { throw Failure.readOnly }
            if let cover = f["albumThumbnailAssetId"] as? String, shared.members.contains(cover) { Albums.setCover(shared.id, cover) }
            if let order = f["order"] as? String { Albums.setOrder(shared.id, order) }
            return ok
        }
        guard p.count == 2, p[0] == "albums", let a = Albums.album(p[1]) else { throw Failure.unsupported }
        if let name = f["albumName"] as? String { try await Albums.rename(a, to: name) }
        if let cover = f["albumThumbnailAssetId"] as? String { Albums.setCover(a.id, cover) }
        if let order = f["order"] as? String { Albums.setOrder(a.id, order) }
        return ok
    }

    // MARK: DELETE

    private func delete(_ p: [String], _ f: [String: Any]) async throws -> Data {
        if p.count >= 2, p[0] == "albums", index.sharedAlbum(p[1]) != nil { throw Failure.readOnly }
        if p.count >= 2, p[0] == "assets", index.isShared(p[1]) { throw Failure.readOnly }
        if p == ["assets"] {
            guard f["force"] as? Bool != true else { throw Failure.unsupported }
            try await Actions.delete(f["ids"] as? [String] ?? [])
            return ok
        }
        if p.count == 3, p[0] == "assets", p[2] == "edits" { try await Actions.revert(p[1]); return ok }
        if p.count >= 2, p[0] == "albums", let a = Albums.album(p[1]) {
            if p.count == 3 { try await Albums.remove(f["ids"] as? [String] ?? [], from: a) } else { try await Albums.delete(a) }
            return ok
        }
        if p.first == "stacks" { return ok }
        throw Failure.unsupported
    }

    // MARK: Rows

    /// GET /timeline/bucket: column layout (Immich v3) – every field an array, index i = item i.
    private func columns(_ ids: [String]) -> [String: Any] {
        let list = ids.compactMap { index.items[$0] }
        let f = Self.utc
        let owner = me["id"] ?? ""
        return [
            "id": list.map(\.asset.id),
            "isImage": list.map(\.asset.isImage),
            "isFavorite": list.map(\.asset.isFavorite),
            "fileCreatedAt": list.map { f.string(from: $0.taken) },
            "localOffsetHours": list.map { Double($0.offset) / 3600 },
            "ratio": list.map(\.asset.ratio),
            "duration": list.map { $0.asset.durationMs as Any? ?? NSNull() },
            "livePhotoVideoId": list.map { $0.asset.livePhotoVideoId as Any? ?? NSNull() },
            "city": list.map { $0.asset.city as Any? ?? NSNull() },
            "country": list.map { $0.asset.country as Any? ?? NSNull() },
            "latitude": list.map { Self.located($0) ? $0.latitude! as Any : NSNull() },
            "longitude": list.map { Self.located($0) ? $0.longitude! as Any : NSNull() },
            "thumbhash": list.map(\.token),
            "createdAt": list.map { f.string(from: $0.taken) },
            "ownerId": list.map { _ in owner }
        ]
    }

    /// 0, 0 is how some cameras write "unknown"
    static func located(_ it: CatalogItem) -> Bool {
        guard let la = it.latitude, let lo = it.longitude else { return false }
        return la != 0 || lo != 0
    }

    static let utc: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = DateParsing.utc
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    /// Asset in the server's JSON shape (lists: no file access).
    func dto(_ it: CatalogItem) -> [String: Any] {
        let f = Self.utc
        let owner = cachedOwner
        var exif: [String: Any] = [:]
        if it.width > 0 { exif["exifImageWidth"] = it.width; exif["exifImageHeight"] = it.height }
        if let la = it.latitude, let lo = it.longitude { exif["latitude"] = la; exif["longitude"] = lo }
        if let c = it.asset.city { exif["city"] = c }
        if let c = it.asset.country { exif["country"] = c }
        if let s = it.size { exif["fileSizeInByte"] = s }
        let extra = Ledger.shared.extra(it.asset.id)
        if let c = extra.caption { exif["description"] = c }
        var d: [String: Any] = [
            "id": it.asset.id, "type": it.asset.isImage ? "IMAGE" : "VIDEO", "isFavorite": it.asset.isFavorite,
            "localDateTime": f.string(from: it.asset.date) + ".000Z", "fileCreatedAt": f.string(from: it.taken) + ".000Z",
            "createdAt": f.string(from: it.taken) + ".000Z", "updatedAt": f.string(from: it.taken) + ".000Z",
            "thumbhash": it.token, "visibility": it.asset.isHidden ? "archive" : "timeline", "isTrashed": false,
            "exifInfo": exif, "ownerId": owner,
            "people": FaceStore.shared.people(in: it.asset.id, counts: personCounts).filter { !$0.hidden }.map(personJSON)
        ]
        if it.width > 0 { d["width"] = it.width; d["height"] = it.height }
        if let ms = it.asset.durationMs { d["duration"] = ms }
        if let v = it.asset.livePhotoVideoId { d["livePhotoVideoId"] = v }
        if let n = it.filename ?? filename(it) { d["originalFileName"] = n }
        if let m = it.mime { d["originalMimeType"] = m }
        if let c = extra.caption { d["description"] = c }
        return d
    }

    /// File names of the iPhone's items (one PhotoKit pass, kept until the library changes).
    private var names: (version: Int, map: [String: String]) = (-1, [:])
    private func filename(_ it: CatalogItem) -> String? {
        guard case .local = it.source else { return nil }
        if names.version != index.version {
            var map: [String: String] = [:]
            let byLocal = index.byLocal
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                if let id = byLocal[a.localIdentifier], let n = a.value(forKey: "filename") as? String { map[id] = n }
            }
            names = (index.version, map)
        }
        return names.map[it.asset.id]
    }

    /// GET /assets/{id}: list fields plus EXIF (camera, lens, exposure) read from the file header, cached.
    private func detail(_ id: String) async -> [String: Any] {
        guard let it = index.anyItem(id) else { return ["id": id, "type": "IMAGE", "isFavorite": false, "fileCreatedAt": "1970-01-01T00:00:00.000Z"] }
        var d = dto(it)
        if let cached = details[id + it.token] { d["exifInfo"] = cached; return d }
        var exif = d["exifInfo"] as? [String: Any] ?? [:]
        if case .local = it.source, let a = MediaSource.shared.phAsset(id) {
            let res = await PhotoEdits.resources(a)
            if let r = res.first(where: { $0.type == .photo || $0.type == .video }) {
                d["originalFileName"] = r.originalFilename
                if let s = r.bytes { exif["fileSizeInByte"] = s }
                d["originalMimeType"] = UTType(r.uniformTypeIdentifier)?.preferredMIMEType
            }
            if a.mediaType == .image { exif.merge(await Self.cameraInfo(a)) { _, new in new } }
        }
        details[id + it.token] = exif
        d["exifInfo"] = exif
        return d
    }

    private static func cameraInfo(_ a: PHAsset) async -> [String: Any] {
        let o = PHContentEditingInputRequestOptions()
        o.isNetworkAccessAllowed = false
        let url: URL? = await withCheckedContinuation { c in
            a.requestContentEditingInput(with: o) { input, _ in c.resume(returning: input?.fullSizeImageURL) }
        }
        guard let url, let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return [:] }
        var out: [String: Any] = [:]
        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] ?? [:]
        let ex = props[kCGImagePropertyExifDictionary] as? [CFString: Any] ?? [:]
        if let v = tiff[kCGImagePropertyTIFFMake] as? String { out["make"] = v }
        if let v = tiff[kCGImagePropertyTIFFModel] as? String { out["model"] = v }
        if let v = ex[kCGImagePropertyExifLensModel] as? String { out["lensModel"] = v }
        if let v = ex[kCGImagePropertyExifFNumber] as? Double { out["fNumber"] = v }
        if let v = ex[kCGImagePropertyExifFocalLength] as? Double { out["focalLength"] = v }
        if let v = (ex[kCGImagePropertyExifISOSpeedRatings] as? [Double])?.first { out["iso"] = v }
        if let v = ex[kCGImagePropertyExifExposureTime] as? Double, v > 0 {
            out["exposureTime"] = v >= 1 ? String(format: "%g", v) : "1/\(Int((1 / v).rounded()))"
        }
        if let date = ex[kCGImagePropertyExifDateTimeOriginal] as? String {
            let parts = date.split(separator: " ")
            if parts.count == 2 {
                var iso = parts[0].replacingOccurrences(of: ":", with: "-") + "T" + parts[1]
                if let off = ex[kCGImagePropertyExifOffsetTimeOriginal] as? String { iso += off; out["timeZone"] = "UTC" + off }
                out["dateTimeOriginal"] = iso
            }
        }
        return out
    }

    // MARK: People

    func personJSON(_ p: PersonRecord) -> [String: Any] {
        var d: [String: Any] = ["id": p.id, "name": p.name, "isHidden": p.hidden, "isFavorite": p.favorite,
                                "thumbnailPath": "/people/\(p.id)/thumbnail",
                                "updatedAt": Self.utc.string(from: p.created) + ".000Z"]
        if let b = p.birthDate { d["birthDate"] = b }
        return d
    }

    /// Favorites, then named people, then by number of photos (like Photos); stable for equal ones.
    private func personOrder(_ a: PersonRecord, _ b: PersonRecord, _ counts: [String: Int]) -> Bool {
        if a.favorite != b.favorite { return a.favorite }
        if a.name.isEmpty != b.name.isEmpty { return !a.name.isEmpty }
        let na = counts[a.id] ?? 0, nb = counts[b.id] ?? 0
        if na != nb { return na > nb }
        let byName = a.name.localizedStandardCompare(b.name)
        return byName != .orderedSame ? byName == .orderedAscending : a.id < b.id
    }

    /// The photos People counts: in the library and not hidden (kept until the library changes).
    private var visibleCache: (version: Int, ids: Set<String>) = (-1, [])
    var visibleIDs: Set<String> {
        if visibleCache.version != index.version { visibleCache = (index.version, VisionIndexer.library()) }
        return visibleCache.ids
    }

    /// Photos per person among them (one pass over the faces), kept until the library or the faces change –
    /// the asset lists ask for every photo's people.
    private var countsCache: (key: String, counts: [String: Int]) = ("", [:])
    private var personCounts: [String: Int] {
        let key = "\(index.version)-\(FaceStore.shared.revision)"
        if countsCache.key != key { countsCache = (key, FaceStore.shared.photoCounts(visible: visibleIDs)) }
        return countsCache.counts
    }

    private func markers(_ ids: [String]) -> [[String: Any]] {
        ids.compactMap { id -> [String: Any]? in
            guard let it = index.anyItem(id), let la = it.latitude, let lo = it.longitude, la != 0 || lo != 0 else { return nil }
            var m: [String: Any] = ["id": id, "lat": la, "lon": lo]
            if let c = it.asset.city { m["city"] = c }
            if let c = it.asset.country { m["country"] = c }
            return m
        }
    }

    private func tags() -> [[String: Any]] {
        var names = Set(index.tagged.keys)
        names.insert(PhotoIndex.tagPrefix + "Bearbeitet")
        for c in VisionStore.shared.categories { names.insert(PhotoIndex.tagPrefix + c) }
        return names.sorted().map { ["id": $0, "value": $0] }
    }

    // MARK: Search

    /// `also`: matched by the natural-language search, kept even when no label or text has the words.
    private func search(_ filter: [String: Any], text: String, also: Set<String> = []) -> [CatalogItem] {
        func eq(_ k: String) -> Any? { (filter[k] as? [String: Any])?["eq"] }
        // Things Drime and Photos do not know (state, camera) find nothing rather than everything.
        for k in ["state", "make", "model", "lensModel"] where filter[k] != nil { return [] }
        if filter["trashedAt"] as? [String: Any] != nil, (filter["trashedAt"] as? [String: Any])?["ne"] != nil { return [] }
        let visibility = eq("visibility") as? String ?? "timeline"
        // Hidden is read directly from the catalog behind LockGate, never via search or smart albums.
        guard visibility == "timeline" else { return [] }
        var ids = index.months.values.flatMap { $0 }
        if let tag = ((filter["tagIds"] as? [String: Any])?["any"] as? [String])?.first {
            var set = Set(index.tagged[tag] ?? []).union(edited(tag))
            if tag.hasPrefix(PhotoIndex.tagPrefix) { set.formUnion(VisionStore.shared.members(String(tag.dropFirst(PhotoIndex.tagPrefix.count)))) }
            ids = ids.filter { set.contains($0) }
        }
        if let albums = (filter["albumIds"] as? [String: Any]).flatMap({ ($0["any"] ?? $0["all"]) as? [String] }) {
            var set = Set<String>()
            for a in albums.compactMap(Albums.album) { set.formUnion(Albums.members(a)) }
            ids = ids.filter { set.contains($0) }
            // the items of a shared album are not in the library: only an album's own grid lists them
            var seen = Set(ids)
            for a in albums.compactMap({ index.sharedAlbum($0) }) { ids += a.members.filter { seen.insert($0).inserted } }
        }
        if let has = eq("hasAlbums") as? Bool {
            let set = Albums.allMembers()
            ids = ids.filter { set.contains($0) == has }
        }
        if let people = filter["personIds"] as? [String: Any] {
            // "any": a photo with at least one of them; "all": with every one of them
            if let any = people["any"] as? [String] {
                let set = any.reduce(into: Set<String>()) { $0.formUnion(FaceStore.shared.assets(of: $1)) }
                ids = ids.filter { set.contains($0) }
            }
            if let all = people["all"] as? [String] {
                for person in all { let set = FaceStore.shared.assets(of: person); ids = ids.filter { set.contains($0) } }
            }
        }
        var items = ids.compactMap { index.anyItem($0) }
        if let c = eq("city") as? String { items = items.filter { $0.asset.city?.caseInsensitiveCompare(c) == .orderedSame } }
        if let c = eq("country") as? String { items = items.filter { $0.asset.country?.caseInsensitiveCompare(c) == .orderedSame } }
        if let t = eq("type") as? String { items = items.filter { ($0.asset.isImage ? "IMAGE" : "VIDEO") == t } }
        if let fav = eq("isFavorite") as? Bool { items = items.filter { $0.asset.isFavorite == fav } }
        if let m = eq("isMotion") as? Bool { items = items.filter { ($0.asset.livePhotoVideoId != nil) == m } }
        let iso = ISO8601DateFormatter()
        for key in ["takenAt", "createdAt", "fileCreatedAt"] {
            guard let r = filter[key] as? [String: Any] else { continue }
            if let s = r["gte"] as? String, let d = iso.date(from: s) { items = items.filter { $0.taken >= d } }
            if let s = r["lt"] as? String, let d = iso.date(from: s) { items = items.filter { $0.taken < d } }
            if let s = r["lte"] as? String, let d = iso.date(from: s) { items = items.filter { $0.taken <= d } }
        }
        if let s = filter["takenAfter"] as? String, let d = iso.date(from: s) { items = items.filter { $0.taken >= d } }
        if let s = filter["takenBefore"] as? String, let d = iso.date(from: s) { items = items.filter { $0.taken < d } }
        if let like = (filter["originalFileName"] as? [String: Any])?["like"] as? String {
            let needle = like.replacingOccurrences(of: "%", with: "")
            items = items.filter { (($0.filename ?? filename($0)) ?? "").localizedCaseInsensitiveContains(needle) }
        }
        // Live Text: the words appear in the picture
        if let ocr = (filter["ocr"] as? [String: Any])?["matches"] as? String {
            let needle = SearchText.fold(ocr).trimmingCharacters(in: .whitespaces)
            guard !needle.isEmpty else { return [] }
            items = items.filter { VisionStore.shared.analysis($0.asset.id).map { SearchText.fold($0.text).contains(needle) } ?? false }
        }
        if !text.isEmpty {
            let words = SearchText.words(text)
            let albums = Albums.list().filter { $0.title.localizedCaseInsensitiveContains(text) }
            var inAlbums = Set<String>()
            for a in albums { inAlbums.formUnion(Albums.members(a)) }
            let tagHits = Set(index.tagged.filter { $0.key.localizedCaseInsensitiveContains(text) }.values.flatMap { $0 })
            items = items.filter { it -> Bool in
                let id = it.asset.id
                if inAlbums.contains(id) || tagHits.contains(id) || also.contains(id) { return true }
                if let a = VisionStore.shared.analysis(id), VisionAnalyzer.score(a, words: words) > 0 { return true }
                if Ledger.shared.extra(id).caption?.localizedCaseInsensitiveContains(text) == true { return true }
                let name: String = it.filename ?? filename(it) ?? ""
                return name.localizedCaseInsensitiveContains(text)
            }
        }
        return items
    }

    /// Edited in this app (tag set by the editor) or in Photos.
    private func edited(_ tag: String) -> [String] {
        Ledger.shared.extras.filter { ($0.value.metadata["tags"] ?? "").split(separator: "\n").contains(Substring(tag)) }.map(\.key)
    }

    // MARK: Folders (the real structure in Drime)

    private func folders() -> [String] {
        Array(Set(Ledger.shared.cloud.values.map(\.folder))).sorted()
    }

    private func folderItems(_ path: String) -> [CatalogItem] {
        let entries = Set(Ledger.shared.cloud.values.filter { $0.folder == path }.map(\.entryID))
        var out: [CatalogItem] = []
        for it in index.items.values where !it.asset.isHidden {
            if let e = it.entryID, entries.contains(e) { out.append(it) }
        }
        return out.sorted { $0.taken < $1.taken }
    }

    // MARK: Memories (on this day)

    private func memories() -> [[String: Any]] {
        let now = Date()
        let cal = Calendar.wall
        let today = cal.dateComponents([.month, .day, .year], from: now.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT())))
        var byYear: [Int: [CatalogItem]] = [:]
        for ids in index.months.values {
            for id in ids where !index.leftOut.ids.contains(id) {
                guard let it = index.items[id] else { continue }
                let c = cal.dateComponents([.month, .day, .year], from: it.asset.date)
                if c.month == today.month, c.day == today.day, let y = c.year, y != today.year { byYear[y, default: []].append(it) }
            }
        }
        return byYear.keys.sorted(by: >).compactMap { y in
            let list = byYear[y]!.sorted { $0.taken < $1.taken }
            guard list.count >= 2 else { return nil }
            return ["id": "on-this-day-\(y)", "type": "on_this_day", "memoryAt": Self.utc.string(from: now) + ".000Z",
                    "data": ["year": y], "assets": list.prefix(60).map { dto($0) }]
        }
    }
}

/// Last Drime account (for the account menu, offline).
enum DrimeAccountStore {
    nonisolated(unsafe) private static var cached: DrimeAccount??
    static var account: DrimeAccount? {
        get {
            if let c = cached { return c }
            let a = UserDefaults.standard.data(forKey: "drime.account").flatMap { try? JSONDecoder().decode(DrimeAccount.self, from: $0) }
            cached = .some(a)
            return a
        }
        set {
            cached = .some(newValue)
            UserDefaults.standard.set(newValue.flatMap { try? JSONEncoder().encode($0) }, forKey: "drime.account")
        }
    }
}

/// Natural-language search over the MobileCLIP picture vectors.
enum ClipSearch {
    static func warm() async {
        guard let encoder = CLIPEncoder.shared else { return }
        await Task.detached(priority: .userInitiated) { _ = encoder.embed(text: "a photo") }.value
    }

    /// Shortest query (letters and digits) the sentence model is asked about: while one or two letters are typed
    /// it would only return noise (and cost a model run per keystroke).
    static let minimumLetters = 3

    static func wanted(_ text: String) -> Bool {
        text.filter { $0.isLetter || $0.isNumber }.count >= minimumLetters && !SearchText.words(text).isEmpty
    }

    /// Photo ID → relevance for the photos that match the sentence, comparable with the label score:
    /// 0.5 just above the threshold, rising with the similarity towards (never reaching) 1 – no two different
    /// similarities end up equal, so photos found only by the sentence come most similar first.
    static func matches(_ text: String) async -> [String: Float] {
        guard let encoder = CLIPEncoder.shared, wanted(text) else { return [:] }
        return await Task.detached(priority: .userInitiated) { () -> [String: Float] in
            guard let q = encoder.embed(text: "a photo of " + text) else { return [:] }
            let scores = VisionStore.shared.clipScores(q)
            guard let best = scores.map(\.score).max(), best >= CLIPEncoder.minimum else { return [:] }
            let cut = max(CLIPEncoder.minimum, best - CLIPEncoder.window)
            var out: [String: Float] = [:]
            for (id, s) in scores where s >= cut { out[id] = ClipSearch.relevance(s) }
            return out
        }.value
    }

    static func relevance(_ similarity: Float) -> Float {
        let d = max(0, similarity - CLIPEncoder.minimum)
        return 0.5 + 0.5 * d / (d + 0.1)
    }
}
