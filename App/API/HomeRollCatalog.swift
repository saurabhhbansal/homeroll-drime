import Foundation
import Photos
import UniformTypeIdentifiers

/// Data model consumed by the upstream HomeRoll screens. A gallery revision replaces
/// the index atomically. Normal Drime records and local PhotoKit assets share one row.
@MainActor
final class HomeRollCatalog {
    static let shared = HomeRollCatalog()
    private var library: LibraryStore { BackupEngine.library }
    private var revision: UUID?
    private var rows: [String: CatalogRow] = [:]
    private var months: [String: [CatalogRow]] = [:]
    private var indexTask: (revision: UUID, task: Task<CatalogIndex, Never>)?
    private let albumLoader = GalleryLoader()
    private var localAlbums: [String: Set<String>] = [:]
    private var albumRevision: UUID?
    private var metadata: [String: [String: [String: Any]]] = [:]
    private var favoriteOverrides: [String: Bool] = [:]
    private var captions: [String: String] = [:]
    private var dates: [String: String] = [:]
    private var tags: [String: Set<String>] = [:]
    private var editedAlbums: [String: CatalogAlbum] = [:]
    private var removedAlbums: Set<String> = []

    func reset() {
        indexTask?.task.cancel()
        indexTask = nil
        revision = nil
        rows = [:]
        months = [:]
        localAlbums = [:]
        albumRevision = nil
        metadata = [:]
        favoriteOverrides = [:]
        captions = [:]
        dates = [:]
        tags = [:]
        editedAlbums = [:]
        removedAlbums = []
    }

    private func index() async {
        while revision != library.galleryRevision {
            let requested = library.galleryRevision
            let snapshot = library.items
            if indexTask?.revision != requested {
                indexTask?.task.cancel()
                let worker = Task.detached(priority: .userInitiated) { CatalogIndex(snapshot) }
                indexTask = (requested, worker)
            }
            guard let job = indexTask else { return }
            let indexed = await job.task.value
            if revision == requested { return }
            guard requested == library.galleryRevision, indexTask?.revision == requested else { continue }
            indexTask = nil
            rows = indexed.rows
            months = indexed.months
            revision = requested
        }
    }

    func media(_ id: String, video: Bool, anyPrimary: Bool) async -> (NormalRecord, NormalResource)? {
        await index()
        if id.hasPrefix("live:"), let record = rows[String(id.dropFirst(5))]?.item.record,
           let movie = record.manifest.resources.first(where: { $0.descriptor.type == PHAssetResourceType.pairedVideo.rawValue }) {
            return (record, movie)
        }
        guard let record = rows[id]?.item.record else { return nil }
        let type = record.manifest.info.mediaType
        let videoType = PHAssetMediaType.video.rawValue
        let kind = (video || (anyPrimary && type == videoType)) ? PHAssetResourceType.video : PHAssetResourceType.photo
        guard let resource = record.manifest.resources.first(where: { $0.descriptor.type == kind.rawValue }) else { return nil }
        return (record, resource)
    }

    func localAsset(_ id: String) async -> PHAsset? {
        await index()
        return rows[id]?.item.local
    }

    func item(_ id: String) async -> GalleryItem? {
        await index()
        return rows[id]?.item
    }

    func timelineAssets() async -> [Asset] {
        await index()
        return rows.values.map { row in
            var asset = row.asset
            asset.isFavorite = favoriteOverrides[row.id] ?? row.asset.isFavorite
            return asset
        }
    }

    func perform(_ path: String, query: [String: String], method: String, body: Data?) async throws -> Data {
        await index()
        let fields = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]

        if method == "GET" {
            switch path {
            case "users/me":
                if let account = library.connectedAccount {
                    return try json(["id": String(account.id), "name": account.email, "email": account.email])
                }
                return try json(["id": "local", "name": "On This iPhone", "email": ""])
            case "timeline/buckets":
                return try json(months.map { ["timeBucket": $0.key, "count": $0.value.count] })
            case "timeline/bucket":
                // Included for the few original callers that prefetch individual months.
                let entries = (months[query["timeBucket"] ?? ""] ?? []).map { row -> Asset in
                    var value = row.asset
                    value.isFavorite = favoriteOverrides[row.id] ?? value.isFavorite
                    return value
                }
                return try JSONEncoder().encode(entries)
            case "assets/statistics":
                let photos = rows.values.filter(\.asset.isImage).count
                return try json(["images": photos, "videos": rows.count - photos])
            case "albums": return try await json(albums(containing: query["assetId"]).map(\.json))
            case "map/markers": return try json(mapMarkers(rows.values))
            case "people": return try json(["people": [], "total": 0])
            case "tags": return try json(tags.keys.sorted().map { ["id": $0, "value": $0] })
            case "search/suggestions", "search/cities", "view/folder/unique-paths", "view/folder",
                 "memories", "duplicates", "shared-links", "partners", "users", "activities":
                return try json([])
            default:
                if path.hasPrefix("assets/") {
                    let id = String(path.dropFirst(7))
                    if let row = rows[id] { return try json(detail(row)) }
                    if id.hasSuffix("/edits") { return try json([]) }
                    if let range = id.range(of: "/metadata/", options: .backwards) {
                        let stored = metadata[String(id[..<range.lowerBound])]?[String(id[range.upperBound...])]
                        return try json(stored.map { ["value": $0] } ?? [:])
                    }
                }
                if path.hasPrefix("albums/") {
                    let value = String(path.dropFirst(7))
                    let map = try await albums(containing: nil)
                    if value.hasSuffix("/map-markers"),
                       let a = map.first(where: { $0.id == String(value.dropLast(12)) }) {
                        return try json(mapMarkers(a.members.compactMap { rows[$0] }))
                    }
                    if let a = map.first(where: { $0.id == value }) {
                        var object = a.json
                        object["assets"] = a.members.compactMap { rows[$0] }.map(detail)
                        return try json(object)
                    }
                }
            }
        }

        if path == "search/metadata" || path == "search/smart" || path == "search/random" {
            let filter = fields["filter"] as? [String: Any] ?? [:]
            let text = fields["query"] as? String ?? ""
            let size = max(1, min(1000, fields["size"] as? Int ?? 100))
            let offset = max(0, Int(fields["cursor"] as? String ?? "") ?? 0)
            let ascending = (fields["orderBy"] as? [String: String])?["direction"] == "asc"
            let albumMap = (try? await albums(containing: nil)) ?? []
            let hits = rows.values.filter { matches($0, filter: filter, text: text, albums: albumMap) }
                .sorted { ascending ? ($0.asset.date, $0.id) < ($1.asset.date, $1.id)
                                    : ($0.asset.date, $0.id) > ($1.asset.date, $1.id) }
            let page = Array(hits.dropFirst(offset).prefix(size)).map(detail)
            if path == "search/random" { return try json(Array(hits.shuffled().prefix(size)).map(detail)) }
            var result: [String: Any] = ["items": page]
            if offset + page.count < hits.count { result["nextCursor"] = String(offset + page.count) }
            return try json(["assets": result])
        }

        if path == "assets", method == "PUT", let ids = fields["ids"] as? [String] {
            try await update(ids, fields: fields)
            return Data()
        }
        if path.hasPrefix("assets/"), method == "PUT" {
            let suffix = String(path.dropFirst(7))
            if suffix.hasSuffix("/metadata"), let entries = fields["items"] as? [[String: Any]] {
                let id = String(suffix.dropLast(9))
                guard rows[id] != nil else { throw RollError.missing }
                for entry in entries {
                    guard let key = entry["key"] as? String, let value = entry["value"] as? [String: Any] else {
                        throw RollError.invalidResponse
                    }
                    metadata[id, default: [:]][key] = value
                }
            } else if let part = suffix.range(of: "/metadata/", options: .backwards) {
                let id = String(suffix[..<part.lowerBound])
                guard rows[id] != nil else { throw RollError.missing }
                metadata[id, default: [:]][String(suffix[part.upperBound...])] = fields
            } else {
                try await update([suffix], fields: fields)
            }
            return Data()
        }
        if path == "assets/copy" { throw RollError.unsupported }
        if path == "tags", method == "PUT", let newTags = fields["tags"] as? [String] {
            for tag in newTags where tags[tag] == nil { tags[tag] = [] }
            return try json(newTags.map { ["id": $0, "value": $0] })
        }
        if path == "tags/assets", let names = fields["tagIds"] as? [String], let ids = fields["assetIds"] as? [String] {
            for name in names { tags[name, default: []].formUnion(ids.filter { rows[$0] != nil }) }
            return Data()
        }
        if path == "albums" || path.hasPrefix("albums/") {
            return try await editAlbum(path, method: method, fields: fields)
        }
        throw RollError.unsupported
    }

    private func update(_ ids: [String], fields: [String: Any]) async throws {
        if let visibility = fields["visibility"] as? String {
            guard visibility == "archive", ids.count == 1, let id = ids.first, let row = rows[id]?.item else {
                throw RollError.unsupported
            }
            guard library.unlocked else { throw RollError.locked }
            library.hide(row)
            return
        }
        let selection = try ids.map { id -> CatalogRow in
            guard let row = rows[id] else { throw RollError.missing }
            return row
        }
        if let favorite = fields["isFavorite"] as? Bool {
            let local = selection.compactMap(\.item.local)
            if !local.isEmpty {
                try await PHPhotoLibrary.shared().performChanges {
                    for asset in local { PHAssetChangeRequest(for: asset).isFavorite = favorite }
                }
            }
            for row in selection { favoriteOverrides[row.id] = favorite }
            library.refreshLibrary()
        }
        if let caption = fields["description"] as? String {
            for row in selection { captions[row.id] = caption }
        }
        if let date = fields["dateTimeOriginal"] as? String,
           ISO8601DateFormatter().date(from: date) != nil || DateParsing.wallClock(date) != nil {
            for row in selection { dates[row.id] = date }
        }
        guard fields["isFavorite"] != nil || fields["description"] != nil || fields["dateTimeOriginal"] != nil else {
            throw RollError.unsupported
        }
    }

    private func detail(_ row: CatalogRow) -> [String: Any] {
        var result = row.detail
        if let favorite = favoriteOverrides[row.id] { result["isFavorite"] = favorite }
        if let caption = captions[row.id] { result["description"] = caption }
        if let date = dates[row.id] { result["fileCreatedAt"] = date; result["localDateTime"] = date }
        return result
    }

    private func matches(_ row: CatalogRow, filter: [String: Any], text: String, albums: [CatalogAlbum]) -> Bool {
        func eq<T>(_ key: String) -> T? { (filter[key] as? [String: Any])?["eq"] as? T }
        if let value: String = eq("visibility"), value != "timeline" { return false }
        if let trash = filter["trashedAt"] as? [String: Any], trash["ne"] != nil { return false }
        if let type: String = eq("type"), type != row.detail["type"] as? String { return false }
        if let favorite: Bool = eq("isFavorite"), favorite != (favoriteOverrides[row.id] ?? row.asset.isFavorite) { return false }
        if let motion: Bool = eq("isMotion"), motion != row.asset.isLivePhoto { return false }
        if filter["personIds"] != nil || filter["city"] != nil || filter["country"] != nil || filter["ocr"] != nil { return false }
        if let path = (filter["tagIds"] as? [String: Any])?["any"] as? [String],
           !path.contains(where: { tags[$0]?.contains(row.id) == true }) { return false }
        if let ids = (filter["albumIds"] as? [String: Any])?["any"] as? [String],
           !albums.contains(where: { ids.contains($0.id) && $0.members.contains(row.id) }) { return false }
        if let has: Bool = eq("hasAlbums"), has != albums.contains(where: { $0.members.contains(row.id) }) { return false }
        if let recent = (filter["createdAt"] as? [String: Any])?["gte"] as? String,
           let since = ISO8601DateFormatter().date(from: recent), (row.asset.addedAt ?? row.asset.date) < since { return false }
        return text.isEmpty || row.filename.localizedCaseInsensitiveContains(text) ||
            captions[row.id]?.localizedCaseInsensitiveContains(text) == true
    }

    private func albums(containing id: String?) async throws -> [CatalogAlbum] {
        if albumRevision != revision {
            let requested = revision
            let ids = Set(rows.values.compactMap(\.item.local?.localIdentifier))
            let values = try await albumLoader.albumMembership(visible: ids)
            if requested == revision { localAlbums = values; albumRevision = requested }
        }
        var lookup: [String: CatalogAlbum] = [:]
        for row in rows.values {
            for a in row.item.record?.manifest.info.albums ?? [] {
                lookup[a.id, default: CatalogAlbum(id: a.id, title: a.title)].members.insert(row.id)
            }
        }
        let local = Dictionary(rows.values.compactMap { row in row.item.local.map { ($0.localIdentifier, row.id) } },
                               uniquingKeysWith: { a, _ in a })
        for (title, ids) in localAlbums {
            let existing = lookup.values.first { $0.title == title }?.id ?? ("photos:" + title)
            lookup[existing, default: CatalogAlbum(id: existing, title: title)].members.formUnion(ids.compactMap { local[$0] })
        }
        for (key, value) in editedAlbums { lookup[key] = value }
        let visible = Set(rows.keys)
        return lookup.values.filter { !removedAlbums.contains($0.id) && (id == nil || $0.members.contains(id!)) }
            .map { entry in
                var e = entry
                e.members.formIntersection(visible)
                if let cover = e.cover, !e.members.contains(cover) { e.cover = nil }
                return e
            }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    private func editAlbum(_ path: String, method: String, fields: [String: Any]) async throws -> Data {
        if path == "albums", method == "POST", let title = fields["albumName"] as? String {
            let entry = CatalogAlbum(id: UUID().uuidString, title: title,
                                     members: Set((fields["assetIds"] as? [String] ?? []).filter { rows[$0] != nil }))
            editedAlbums[entry.id] = entry
            return try json(entry.json)
        }
        let suffix = String(path.dropFirst(7))
        let changingMembers = suffix.hasSuffix("/assets")
        let id = changingMembers ? String(suffix.dropLast(7)) : suffix
        guard var album = try await albums(containing: nil).first(where: { $0.id == id }) else { throw RollError.missing }
        if changingMembers {
            let ids = (fields["ids"] as? [String] ?? []).filter { rows[$0] != nil }
            if method == "PUT" { album.members.formUnion(ids) }
            else if method == "DELETE" { album.members.subtract(ids) }
            else { throw RollError.unsupported }
        } else if method == "PATCH" {
            if let title = fields["albumName"] as? String { album.title = title }
            if let cover = fields["albumThumbnailAssetId"] as? String, album.members.contains(cover) { album.cover = cover }
            if let order = fields["order"] as? String { album.order = order }
        } else if method == "DELETE" {
            removedAlbums.insert(id)
            return Data()
        } else { throw RollError.unsupported }
        editedAlbums[id] = album
        return Data()
    }

    private func mapMarkers(_ values: some Sequence<CatalogRow>) -> [[String: Any]] {
        values.compactMap { row in
            guard let location = row.coordinates else { return nil }
            return ["id": row.id, "lat": location.0, "lon": location.1]
        }
    }

    private func json(_ value: Any) throws -> Data { try JSONSerialization.data(withJSONObject: value) }
}

private struct CatalogAlbum {
    let id: String
    var title: String
    var members: Set<String> = []
    var cover: String?
    var order: String?

    var json: [String: Any] {
        var result: [String: Any] = ["id": id, "albumName": title, "assetCount": members.count, "shared": false]
        result["albumThumbnailAssetId"] = cover ?? members.sorted().first
        result["order"] = order
        return result
    }
}

private struct CatalogIndex: @unchecked Sendable {
    let rows: [String: CatalogRow]
    let months: [String: [CatalogRow]]

    init(_ items: [GalleryItem]) {
        var rows: [String: CatalogRow] = [:]
        for item in items where item.mediaType == .image || item.mediaType == .video {
            let row = CatalogRow(item)
            rows[row.id] = row
        }
        self.rows = rows
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = DateParsing.utc
        formatter.dateFormat = "yyyy-MM'-01'"
        months = Dictionary(grouping: rows.values) { formatter.string(from: $0.asset.date) }
    }
}

private struct CatalogRow {
    let id: String
    let item: GalleryItem
    let asset: Asset
    let filename: String
    let detail: [String: Any]
    let coordinates: (Double, Double)?

    init(_ item: GalleryItem) {
        self.item = item
        id = item.record?.manifest.asset.uuidString ?? LocalPending.prefix + (item.local?.localIdentifier ?? item.id)
        let record = item.record?.manifest
        let saved = record?.info
        let resource = record?.resources.first
        let width = item.local?.pixelWidth ?? saved?.width ?? 1
        let height = item.local?.pixelHeight ?? saved?.height ?? 1
        let originalDate = item.date == .distantPast ? Date(timeIntervalSince1970: 0) : item.date
        let wall = originalDate.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT(for: originalDate)))
        let video = item.mediaType == .video
        let motion = item.local?.mediaSubtypes.contains(.photoLive) == true ||
            record?.resources.contains(where: { $0.descriptor.type == PHAssetResourceType.pairedVideo.rawValue }) == true
        let live = motion ? "live:" + id : nil
        let duration = item.local?.duration ?? saved?.duration ?? 0
        let durationMs = duration.isFinite && duration > 0 ? Int(min(duration * 1000, 315_360_000_000)) : nil
        let location = item.local?.location?.coordinate
        if let lat = location?.latitude ?? saved?.latitude, let lon = location?.longitude ?? saved?.longitude {
            self.coordinates = (lat, lon)
        } else { coordinates = nil }
        filename = resource?.descriptor.filename ?? item.local.flatMap {
            PHAssetResource.assetResources(for: $0).first?.originalFilename
        } ?? (video ? "Video.mov" : "Photo.jpg")
        let formatter = ISO8601DateFormatter()
        asset = Asset(id: id, isImage: !video, isFavorite: item.favorite, date: wall,
                      ratio: Double(width) / Double(max(height, 1)), durationMs: durationMs,
                      livePhotoVideoId: live, city: nil, country: nil, addedAt: record?.recorded)
        var info: [String: Any] = ["exifImageWidth": width, "exifImageHeight": height]
        if let coordinates { info["latitude"] = coordinates.0; info["longitude"] = coordinates.1 }
        if let resource { info["fileSizeInByte"] = resource.digest.length }
        var data: [String: Any] = [
            "id": id, "type": video ? "VIDEO" : "IMAGE", "isFavorite": item.favorite,
            "fileCreatedAt": formatter.string(from: originalDate), "localDateTime": formatter.string(from: wall),
            "originalFileName": filename, "width": width, "height": height, "visibility": "timeline",
            "isTrashed": false, "exifInfo": info
        ]
        data["livePhotoVideoId"] = live
        data["duration"] = durationMs
        if let recorded = record?.recorded { data["createdAt"] = formatter.string(from: recorded) }
        if let uti = resource?.descriptor.uti, let mime = UTType(uti)?.preferredMIMEType { data["originalMimeType"] = mime }
        detail = data
    }
}
