import AVFoundation
import CoreLocation
import Foundation
import UIKit
import UniformTypeIdentifiers

enum APIError: LocalizedError {
    case notLoggedIn, http(Int, String), badURL
    var errorDescription: String? {
        switch self {
        case .notLoggedIn: String(localized: "Connect Drime")
        case .http(let c, let m): c == 0 ? m : "Error \(c): \(m)"
        case .badURL: String(localized: "Not available")
        }
    }
}

/// HomeRoll's screens were written against a photo server. Here that "server" is the iPhone's Photos library plus
/// Drime: requests are answered in-process by `LocalServer`, pixels come from `MediaSource`, backup goes to Drime.
/// The method names and shapes are upstream's, so the interface code stays unchanged.
final class ImmichClient: @unchecked Sendable {
    static let shared = ImmichClient()
    nonisolated(unsafe) static var freshAPI = false
    let decoder = JSONDecoder()

    /// The app works without a Drime connection (browse and edit the iPhone library); backup needs it.
    var isLoggedIn: Bool { true }
    var baseURL: URL? { DrimeAPI.base }
    var token: String? { DrimeAPI.shared.token }
    var authHeaders: [String: String] { token.map { ["Authorization": "Bearer \($0)"] } ?? [:] }

    func logout() {
        DrimeAPI.shared.setToken(nil)
        DrimeAccountStore.account = nil
        Task { @MainActor in Ledger.shared.reset(); PhotoIndex.shared.rebuild() }
    }

    // MARK: Requests (answered locally)

    func url(_ path: String, query: [String: String] = [:]) throws -> URL {
        var c = URLComponents()
        c.scheme = "homeroll"; c.host = "local"; c.path = "/" + path
        if !query.isEmpty { c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        guard let u = c.url else { throw APIError.badURL }
        return u
    }

    func request<T: Decodable>(_ path: String, query: [String: String] = [:], method: String = "GET",
                               body: Data? = nil, auth: Bool = true) async throws -> T {
        let data = try await raw(path, query: query, method: method, body: body, auth: auth)
        return try decoder.decode(T.self, from: data)
    }

    @discardableResult
    func raw(_ path: String, query: [String: String] = [:], method: String = "GET",
             body: Data? = nil, auth: Bool = true) async throws -> Data {
        do {
            return try await LocalServer.shared.handle(path, query: query, method: method, body: body)
        } catch let e as LocalServer.Failure {
            throw APIError.http(0, e.localizedDescription)
        }
    }

    func json(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data() }

    // MARK: Timeline

    func bucketsData() async throws -> Data { try await raw("timeline/buckets") }
    func bucketData(_ b: String) async throws -> Data { try await raw("timeline/bucket", query: ["timeBucket": b]) }
    /// Decode off the main thread (2 000 items ≈ 20 ms).
    nonisolated static func decodeBucket(_ d: Data) -> [Asset]? {
        (try? JSONDecoder().decode(BucketColumns.self, from: d))?.assets().sorted { $0.date < $1.date }
    }
    /// Content signature of a month: the timeline reloads it when this changes (edits, favorites, freed items).
    @MainActor func monthSignature(_ b: String) -> Int? { PhotoIndex.shared.signatures[b] }

    func asset(_ id: String) async throws -> AssetDTO { try await request("assets/\(id)") }

    func memories() async throws -> [MemoryDTO] { try await request("memories") }
    func albums() async throws -> [AlbumDTO] { try await request("albums") }
    /// iCloud Shared Albums (view-only; not part of the library or its backup).
    func sharedAlbums() async throws -> [AlbumDTO] { try await request("albums", query: ["shared": "true"]) }
    func album(_ id: String) async throws -> AlbumDTO { try await request("albums/\(id)") }
    func folderPaths() async throws -> [String] { try await request("view/folder/unique-paths") }
    func folderAssets(_ path: String) async throws -> [AssetDTO] { try await request("view/folder", query: ["path": path]) }
    /// People found by the on-device face analysis (People album).
    func people() async throws -> [PersonDTO] {
        let p: PeopleDTO = try await request("people", query: ["withHidden": "false"])
        return p.people.filter { !($0.isHidden ?? false) }
    }
    func mapMarkers() async throws -> [MapMarkerDTO] { try await request("map/markers") }

    // MARK: Sharing links (not available with Drime here – the file share sheet is)

    func createShareLink(_ ids: [String], album: String? = nil, options o: ShareLinkOptions) async throws -> URL {
        throw APIError.http(0, String(localized: "Share links are created in the Drime app."))
    }
    func linkURL(key: String, slug: String?) async -> URL? { nil }
    func sharedLinks(containing ids: [String], album: String? = nil) async throws -> [SharedLinkDTO] { [] }
    func updateSharedLink(_ id: String, options o: ShareLinkOptions, hadSlug: Bool) async throws { throw APIError.badURL }
    func deleteSharedLink(_ id: String) async throws { throw APIError.badURL }

    func suggestions(_ type: String) async throws -> [String] { [] }
    func sharedAlbumIDs() async -> Set<String> { [] }
    func activities(album: String, asset: String) async throws -> [ActivityDTO] { [] }
    func addActivity(album: String, asset: String, comment: String?) async throws -> ActivityDTO { throw APIError.badURL }
    func deleteActivity(_ id: String) async throws {}

    func albums(containing id: String) async throws -> [AlbumDTO] { try await request("albums", query: ["assetId": id]) }
    func allPeople(withHidden: Bool) async throws -> [PersonDTO] {
        let p: PeopleDTO = try await request("people", query: ["withHidden": withHidden ? "true" : "false"])
        return p.people
    }
    func updatePerson(_ id: String, _ fields: [String: Any]) async throws {
        try await raw("people/\(id)", method: "PUT", body: json(fields))
    }
    func mergePeople(into id: String, _ others: [String]) async throws {
        try await raw("people/\(id)/merge", method: "POST", body: json(["ids": others]))
    }
    func cities() async throws -> [AssetDTO] { [] }
    func me() async throws -> UserDTO { try await request("users/me") }

    func statistics() async -> (images: Int, videos: Int)? {
        struct S: Decodable { let images: Int; let videos: Int }
        guard let s: S = try? await request("assets/statistics") else { return nil }
        return (s.images, s.videos)
    }

    // MARK: Search

    @MainActor func search(filter: [String: Any], size: Int = 250, order: String = "desc") async throws -> [AssetDTO] {
        try await searchPage(filter: filter, size: size, order: order).items
    }

    @MainActor func searchPage(filter: [String: Any], size: Int, cursor start: String? = nil,
                               order: String = "desc") async throws -> (items: [AssetDTO], next: String?) {
        var body: [String: Any] = ["filter": Self.visible(filter), "size": size, "withExif": true,
                                   "orderBy": ["field": "fileCreatedAt", "direction": order]]
        if let start { body["cursor"] = start }
        let r: SearchResponseDTO = try await request("search/metadata", method: "POST", body: json(body))
        return (r.assets.items, r.assets.nextCursor)
    }

    @MainActor func searchStream(filter: [String: Any], order: String = "desc", first: Int = 300, page: Int = 1000,
                                 onPage: ([AssetDTO]) -> Void) async throws {
        var cursor: String?
        var size = first
        repeat {
            let r = try await searchPage(filter: filter, size: size, cursor: cursor, order: order)
            onPage(r.items)
            cursor = r.next
            size = page
        } while cursor != nil && !Task.isCancelled
    }

    func personCount(_ id: String) async -> Int? {
        struct S: Decodable { let assets: Int }
        let s: S? = try? await request("people/\(id)/statistics")
        return s?.assets
    }

    static func visible(_ f: [String: Any]) -> [String: Any] {
        guard f["visibility"] == nil, f["trashedAt"] == nil else { return f }
        var f = f; f["visibility"] = ["eq": "timeline"]; return f
    }

    /// Text search: album names, captions, file names and categories (no server-side image recognition).
    @MainActor func smartSearch(_ query: String, filter: [String: Any] = [:], size: Int = 120) async throws -> [AssetDTO] {
        let body: [String: Any] = ["query": query, "size": size, "filter": Self.visible(filter)]
        let r: SearchResponseDTO = try await request("search/smart", method: "POST", body: json(body))
        return r.assets.items
    }

    /// Smart search here only returns real matches (on-device analysis), so all of them are relevant.
    func relevant(_ query: String, ids: [String]) async -> Set<String>? { Set(ids) }
    func sensitive(_ ids: [String], queries: [String]) async -> Set<String>? { nil }

    struct FaceSuggestion: Decodable, Identifiable, Hashable {
        let faceId: String
        let assetId: String
        let distance: Double
        let box: [Int]
        let size: [Int]
        var id: String { faceId }
    }
    /// "Is this …?": faces not given to anyone that look like this person, most alike first.
    func similarFaces(_ personId: String) async -> [FaceSuggestion]? {
        let library = await LocalServer.shared.visibleIDs   // not from deleted or hidden photos
        return await Task.detached(priority: .userInitiated) {
            PeopleSuggestions.similar(to: personId, library: library).map {
                FaceSuggestion(faceId: $0.face.id, assetId: $0.face.asset, distance: Double(1 - $0.similarity),
                               box: [Int($0.face.face.x * 10_000), Int($0.face.face.y * 10_000),
                                     Int(($0.face.face.x + $0.face.face.w) * 10_000), Int(($0.face.face.y + $0.face.face.h) * 10_000)],
                               size: [10_000, 10_000])
            }
        }.value
    }
    func notThisPerson(asset: String, person: String) async throws {
        let wasCover = FaceStore.shared.coverFace(person)?.asset == asset
        FaceStore.shared.reject(asset: asset, person: person)
        if wasCover {   // the person's picture was this face: show another one
            await MainActor.run { PersonThumbs.forget(person); ImageCache.shared.bumpPerson(person) }
        }
        await VisionSync.exportSoon()
    }
    func assignFace(_ faceId: String, to personId: String) async throws {
        try await raw("faces/\(personId)", method: "PUT", body: json(["id": faceId]))
    }
    func cleanup(image: Data, mask: Data) async -> Data? { nil }

    func tags() async throws -> [TagDTO] { try await request("tags") }
    func tag(_ ids: [String], with path: String) async throws {
        try await raw("tags/assets", method: "PUT", body: json(["tagIds": [path], "assetIds": ids]))
    }

    // MARK: Locked folder (needs Immich's PIN session – not available)

    struct AuthStatus: Decodable { let pinCode: Bool; let isElevated: Bool }
    func authStatus() async throws -> AuthStatus { try await request("auth/status") }
    func setupPin(_ pin: String) async throws { throw APIError.badURL }
    func unlockSession(_ pin: String) async throws { throw APIError.badURL }
    func lockSession() async {}

    // MARK: Changes

    func update(_ ids: [String], _ fields: [String: Any]) async throws {
        var body = fields; body["ids"] = ids
        try await raw("assets", method: "PUT", body: json(body))
    }

    nonisolated func setCaptureTime(_ id: String, _ when: String) {
        Task { try? await self.update([id], ["dateTimeOriginal": when]) }
    }

    func addToAlbum(_ albumID: String, _ ids: [String]) async throws {
        try await raw("albums/\(albumID)/assets", method: "PUT", body: json(["ids": ids]))
    }
    @discardableResult
    func createAlbum(_ name: String, _ ids: [String]) async throws -> AlbumDTO {
        try await request("albums", method: "POST", body: json(["albumName": name, "assetIds": ids] as [String: Any]))
    }
    func updateAlbum(_ id: String, _ fields: [String: Any]) async throws {
        try await raw("albums/\(id)", method: "PATCH", body: json(fields))
    }
    func deleteAlbum(_ id: String) async throws { try await raw("albums/\(id)", method: "DELETE") }
    func removeFromAlbum(_ id: String, _ ids: [String]) async throws {
        try await raw("albums/\(id)/assets", method: "DELETE", body: json(["ids": ids]))
    }
    func albumAssets(_ id: String) async throws -> [AssetDTO] {
        try await search(filter: ["albumIds": ["any": [id]]], size: 20000, order: "asc")
    }
    func albumMarkers(_ id: String) async throws -> [MapMarkerDTO] { try await request("albums/\(id)/map-markers") }

    // MARK: Edits (saved into Photos by the editor; revert = Photos' "Revert to Original")

    func setEdits(_ id: String, _ edits: [[String: Any]]) async throws { throw APIError.badURL }
    func removeEdits(_ id: String) async throws { try await raw("assets/\(id)/edits", method: "DELETE") }

    func setMetadata(_ id: String, key: String, value: [String: Any]) async throws {
        try await raw("assets/\(id)/metadata", method: "PUT", body: json(["items": [["key": key, "value": value]]]))
    }
    func metadata(_ id: String, key: String) async -> [String: Any]? {
        guard let d = try? await raw("assets/\(id)/metadata/\(key)"),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["value"] as? [String: Any]
    }

    func createStack(_ ids: [String]) async throws {}
    func deleteStack(_ id: String) async throws {}

    /// New photo in the library (Photos), backed up to Drime like any other. Returns its ID.
    func upload(_ data: Data, filename: String, created: String, mime: String = "image/jpeg") async throws -> String {
        let ext = UTType(mimeType: mime)?.preferredFilenameExtension ?? (filename as NSString).pathExtension
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("new-\(UUID().uuidString).\(ext.isEmpty ? "jpg" : ext)")
        try data.write(to: f)
        defer { try? FileManager.default.removeItem(at: f) }
        let date = ISO8601DateFormatter().date(from: created) ?? DateParsing.wallClock(created)
        let id = try await Actions.add(file: f, video: UTType(mimeType: mime)?.conforms(to: .movie) == true, created: date, location: nil)
        await PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        return id
    }

    struct UploadResult: Decodable { let id: String; let status: String }

    func uploadAsset(file: URL, filename: String, uti: String, fields: [String: String],
                     checksum: String, expensive: Bool) async throws -> UploadResult {
        let date = fields["fileCreatedAt"].flatMap { ISO8601DateFormatter().date(from: $0) ?? DateParsing.wallClock($0) }
        let id = try await Actions.add(file: file, video: UTType(uti)?.conforms(to: .movie) == true, created: date, location: nil)
        await PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        return UploadResult(id: id, status: "created")
    }

    func duplicates() async throws -> [DuplicateGroupDTO] { [] }
    func resolveDuplicate(_ g: DuplicateGroupDTO, keep: [String]) async throws {
        let trash = g.assets.map(\.id).filter { !keep.contains($0) }
        try await raw("duplicates/resolve", method: "POST",
                      body: json(["groups": [["duplicateId": g.duplicateId, "keepAssetIds": keep, "trashAssetIds": trash]]]))
    }

    func random(size: Int = 12) async throws -> [AssetDTO] {
        try await request("search/random", method: "POST", body: json(["size": size] as [String: Any]))
    }

    func setFavorite(_ id: String, _ fav: Bool) async throws {
        try await raw("assets/\(id)", method: "PUT", body: json(["isFavorite": fav]))
    }
    func trash(_ ids: [String]) async throws {
        try await raw("assets", method: "DELETE", body: json(["ids": ids, "force": false] as [String: Any]))
    }
    func restore(_ ids: [String]) async throws {}
    func deleteForever(_ ids: [String]) async throws {
        try await raw("assets", method: "DELETE", body: json(["ids": ids, "force": true] as [String: Any]))
    }

    // MARK: Media

    enum Size: String { case thumbnail, preview, fullsize, original }

    /// Media addresses are resolved by `data(_:)` – iPhone library or Drime.
    func thumbnailURL(_ id: String, _ size: Size = .thumbnail) -> URL? {
        try? url("media/\(id)", query: ["size": size.rawValue])
    }
    func originalURL(_ id: String, edited: Bool = true) -> URL? {
        try? url("media/\(id)", query: ["size": "original", "edited": edited ? "true" : "false"])
    }
    func personThumbURL(_ id: String) -> URL? { try? url("people/\(id)/thumbnail") }
    /// Streamable Drime address of a video that is not on this iPhone (local videos play from Photos).
    func videoURL(_ id: String) -> URL? {
        if id.hasPrefix("live-") { return try? url("media/\(id)", query: ["size": "live"]) }
        guard let it = MediaSource.shared.item(id), !it.isLocal, let h = it.entryHash else { return nil }
        return DrimeAPI.shared.streamURL(h)?.0
    }

    func avAsset(_ url: URL) -> AVURLAsset {
        if url.scheme == "homeroll", url.path.hasPrefix("/media/live-"),
           let f = LiveFiles.cached(String(url.path.dropFirst(7))) { return AVURLAsset(url: f) }
        return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": authHeaders])
    }

    func playableFallback(for id: String) async -> AVURLAsset? {
        await MediaSource.shared.avAsset(id)
    }
    func hlsVariant(_ id: String) async -> URL? { nil }
    func prepareVideo() async {}
    func serverRealtime() async -> Bool { false }
    func probe(_ url: URL) async -> String { url.host == "app.drime.cloud" ? "Drime" : "iPhone" }

    func data(_ url: URL) async throws -> Data {
        guard url.scheme == "homeroll" else { throw APIError.badURL }
        guard url.path.hasPrefix("/media/") else {
            // other local addresses (person pictures, faces of a photo) are answered like requests
            let q = Dictionary((URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") },
                               uniquingKeysWith: { a, _ in a })
            return try await raw(String(url.path.dropFirst()), query: q.filter { $0.key != "v" })
        }
        let id = String(url.path.dropFirst(7))
        let q = Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        let size = q["size"] ?? "thumbnail"
        if size == "live" {
            guard let f = await MediaSource.shared.liveFile(id) else { throw APIError.badURL }
            return try Data(contentsOf: f, options: .mappedIfSafe)
        }
        if size == "original" || size == "fullsize" {
            return try await MediaSource.shared.originalData(id, edited: q["edited"] != "false")
        }
        guard let img = await MediaSource.shared.image(id, Size(rawValue: size) ?? .thumbnail),
              let d = img.jpegData(compressionQuality: 0.85) else { throw APIError.badURL }
        return d
    }
}

/// Live Photo motion files already on disk (for the synchronous `avAsset(_:)`).
enum LiveFiles {
    static func cached(_ videoID: String) -> URL? {
        guard videoID.hasPrefix("live-"), let it = MediaSource.shared.item(String(videoID.dropFirst(5))) else { return nil }
        let f = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("live").appendingPathComponent("\(it.asset.id)-\(it.token.dropFirst()).mov")
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }
}

extension Notification.Name {
    static let sessionExpired = Notification.Name("sessionExpired")
}
