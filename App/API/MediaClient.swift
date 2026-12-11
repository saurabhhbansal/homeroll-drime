import AVFoundation
import Foundation
import ImageIO
import Photos
import UniformTypeIdentifiers
import UIKit

enum APIError: LocalizedError {
    case notLoggedIn, http(Int, String), badURL, keychainUnavailable, drimeServer
    var errorDescription: String? {
        switch self {
        case .notLoggedIn: "Sign in to Drime."
        case .keychainUnavailable: "This installation cannot access the iOS Keychain. Check the app’s signing and reopen it while your iPhone is unlocked."
        case .drimeServer: "Enter https://app.drime.cloud in the server field."
        case .badURL: "This file is unavailable."
        case .http(let code, let message): "Request failed (\(code)). \(message)"
        }
    }
}

/// The original HomeRoll screens consume the catalog below. Network traffic goes
/// through LibraryStore and DrimeProvider; these catalog operation names are local.
final class MediaClient: @unchecked Sendable {
    static let shared = MediaClient()
    nonisolated(unsafe) static var freshAPI = false
    var baseURL: URL? { URL(string: "https://app.drime.cloud") }
    let authHeaders: [String: String] = [:]
    @MainActor var isLoggedIn: Bool {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["FOTOS_TEST_ASK_PHOTOS"] != nil { return true }
        #endif
        return (try? Secrets.read(Secrets.token)) != nil
    }

    // The upstream login view retains its original fields. The server field is
    // validated locally and the password field supplies a Drime personal token.
    struct LoginOptions: Sendable { let password: Bool; let sso: Bool; let ssoTitle: String? }
    struct SSOFlow { let url: URL }
    static let ssoScheme = "homeroll"
    func loginOptions(server: String) async throws -> LoginOptions {
        try Self.validateServer(server)
        return LoginOptions(password: true, sso: false, ssoTitle: nil)
    }
    func ssoStart(server: String) async throws -> SSOFlow { throw RollError.unsupported }
    func ssoFinish(_ flow: SSOFlow, callback: URL) async throws -> LoginResponse { throw RollError.unsupported }

    @MainActor func login(server: String, email: String, password: String) async throws -> LoginResponse {
        try Self.validateServer(server)
        let store = BackupEngine.library
        store.start()
        guard store.hasSecureStorage else { throw APIError.keychainUnavailable }
        let account: CloudAccount
        do { account = try await store.authenticateDrime(token: password, email: email) }
        catch RollError.http(401) {
            throw APIError.http(401, "Enter your Drime account email and a Drime personal API token in the Password field.")
        }
        return LoginResponse(accessToken: "", name: account.email, userId: String(account.id), userEmail: account.email)
    }

    private static func validateServer(_ input: String) throws {
        let entered = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = entered.contains("://") ? entered : "https://" + entered
        guard let url = URLComponents(string: address),
              url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              url.host?.lowercased() == "app.drime.cloud",
              url.path.isEmpty || ["/", "/api", "/api/v1"].contains(url.path),
              url.query == nil, url.fragment == nil else {
            throw APIError.drimeServer
        }
    }
    enum Size: String { case thumbnail, preview, fullsize, original }

    @MainActor func logout() {
        BackupEngine.library.disconnect()
        HomeRollCatalog.shared.reset()
    }

    func request<T: Decodable>(_ path: String, query: [String: String] = [:], method: String = "GET",
                               body: Data? = nil, auth: Bool = true) async throws -> T {
        try JSONDecoder().decode(T.self, from: await raw(path, query: query, method: method, body: body, auth: auth))
    }

    @discardableResult
    func raw(_ path: String, query: [String: String] = [:], method: String = "GET",
             body: Data? = nil, auth: Bool = true) async throws -> Data {
        try await HomeRollCatalog.shared.perform(path, query: query, method: method, body: body)
    }

    func json(_ obj: Any) -> Data { (try? JSONSerialization.data(withJSONObject: obj)) ?? Data() }

    func bucketsData() async throws -> Data {
        // withPartners: Fotos aus der Geteilten Mediathek (nur Partner mit „in Mediathek zeigen“)
        try await raw("timeline/buckets", query: ["visibility": "timeline", "withStacked": "true", "withPartners": "true"])
    }
    func bucketData(_ b: String) async throws -> Data {
        try await raw("timeline/bucket", query: ["timeBucket": b, "visibility": "timeline", "withStacked": "true", "withPartners": "true"])
    }
    /// Dekodieren außerhalb des Hauptthreads (2 000 Objekte ≈ 20 ms).
    nonisolated static func decodeBucket(_ d: Data) -> [Asset]? {
        (try? JSONDecoder().decode([Asset].self, from: d))?.sorted { $0.date < $1.date }
    }

    func asset(_ id: String) async throws -> AssetDTO { try await request("assets/\(id)") }

    func memories() async throws -> [MemoryDTO] {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; f.locale = Locale(identifier: "en_US_POSIX")
        return try await request("memories", query: ["for": f.string(from: Date())])
    }

    func albums() async throws -> [AlbumDTO] { try await request("albums") }
    /// Ordner, in denen der Server Fotos ablegt (externe Bibliotheken: echte Ordnerstruktur)
    func folderPaths() async throws -> [String] { try await request("view/folder/unique-paths") }
    /// Fotos direkt in einem Ordner (ohne Unterordner)
    func folderAssets(_ path: String) async throws -> [AssetDTO] { try await request("view/folder", query: ["path": path]) }
    func people() async throws -> [PersonDTO] {
        let p: PeopleDTO = try await request("people", query: ["withHidden": "false"])
        return p.people.filter { !($0.isHidden ?? false) }
    }
    func mapMarkers() async throws -> [MapMarkerDTO] { try await request("map/markers") }
    /// Freigabelink mit allen Optionen aus Immichs Dialog (Beschreibung, Passwort, Ablauf, Metadaten, Herunterladen,
    /// Hochladen, eigener Name). Mit Namen lautet die Adresse …/s/<name>, sonst …/share/<Schlüssel>.
    /// Mit `album` entsteht ein Album-Link (type ALBUM), sonst ein Link auf genau diese Objekte.
    func createShareLink(_ ids: [String], album: String? = nil, options: ShareLinkOptions) async throws -> URL {
        throw RollError.unsupported
    }
    func linkURL(key: String, slug: String?) async -> URL? { nil }
    func sharedLinks(containing ids: [String], album: String? = nil) async throws -> [SharedLinkDTO] { [] }
    func updateSharedLink(_ id: String, options: ShareLinkOptions, hadSlug: Bool) async throws { throw RollError.unsupported }
    func deleteSharedLink(_ id: String) async throws { throw RollError.unsupported }

    func suggestions(_ type: String) async throws -> [String] { try await request("search/suggestions", query: ["type": type]) }
    /// IDs geteilter Alben (die Liste „Alben mit Foto X“ liefert `shared` nicht zuverlässig)
    func sharedAlbumIDs() async -> Set<String> {
        let list: [AlbumDTO] = (try? await request("albums", query: ["shared": "true"])) ?? []
        return Set(list.filter { $0.shared == true }.map(\.id))
    }
    /// Kommentare und Likes zu einem Foto in einem geteilten Album
    func activities(album: String, asset: String) async throws -> [ActivityDTO] {
        try await request("activities", query: ["albumId": album, "assetId": asset])
    }
    func addActivity(album: String, asset: String, comment: String?) async throws -> ActivityDTO {
        var b: [String: Any] = ["albumId": album, "assetId": asset, "type": comment == nil ? "like" : "comment"]
        if let comment { b["comment"] = comment }
        return try JSONDecoder().decode(ActivityDTO.self, from: try await raw("activities", method: "POST", body: json(b)))
    }
    func deleteActivity(_ id: String) async throws { _ = try await raw("activities/\(id)", method: "DELETE") }

    /// Alben, in denen ein Objekt liegt (Info-Bereich „In Alben“)
    func albums(containing id: String) async throws -> [AlbumDTO] { try await request("albums", query: ["assetId": id]) }
    func allPeople(withHidden: Bool) async throws -> [PersonDTO] {
        let p: PeopleDTO = try await request("people", query: ["withHidden": withHidden ? "true" : "false", "size": "1000"])
        return p.people
    }
    func updatePerson(_ id: String, _ fields: [String: Any]) async throws {
        try await raw("people/\(id)", method: "PUT", body: json(fields))
    }
    /// `others` gehen in `id` auf (Immich: POST /people/{id}/merge)
    func mergePeople(into id: String, _ others: [String]) async throws {
        try await raw("people/\(id)/merge", method: "POST", body: json(["ids": others]))
    }
    func cities() async throws -> [AssetDTO] { try await request("search/cities") }
    func me() async throws -> UserDTO { try await request("users/me") }

    /// Anzahl Fotos und Videos in der Mediathek (für die Fußzeile wie in Apples Fotos-App).
    func statistics() async -> (images: Int, videos: Int)? {
        struct S: Decodable { let images: Int; let videos: Int }
        guard let s: S = try? await request("assets/statistics", query: ["visibility": "timeline"]) else { return nil }
        return (s.images, s.videos)
    }

    /// Metadaten-Suche mit dem neuen Filter-Objekt (v3.2+), blättert über `nextCursor` bis `size`.
    @MainActor func search(filter: [String: Any], size: Int = 250, order: String = "desc") async throws -> [AssetDTO] {
        try await searchPage(filter: filter, size: size, order: order).items
    }

    /// Wie `search`, gibt aber den Cursor für die nächste Seite zurück (nil = alles geholt) – für „Mehr laden“.
    @MainActor func searchPage(filter: [String: Any], size: Int, cursor start: String? = nil,
                               order: String = "desc") async throws -> (items: [AssetDTO], next: String?) {
        let filter = Self.visible(filter)
        var out: [AssetDTO] = []
        var cursor = start
        repeat {
            var body: [String: Any] = ["filter": filter, "size": min(1000, size - out.count), "withExif": true,
                                       "orderBy": ["field": "fileCreatedAt", "direction": order]]
            if let cursor { body["cursor"] = cursor }
            let r: SearchResponseDTO = try await request("search/metadata", method: "POST", body: json(body))
            out += r.assets.items
            cursor = r.assets.nextCursor
        } while cursor != nil && out.count < size
        return (out, cursor)
    }

    /// Wie `search`, liefert aber jede Seite sofort an `onPage` – die erste klein, damit die Ansicht gleich etwas
    /// zeigt, der Rest folgt im Hintergrund (GitHub #70: große Personen brauchten 10–12 s bis zum ersten Bild).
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

    /// Anzahl der Fotos einer Person (für die Überschrift, solange der Rest noch lädt)
    func personCount(_ id: String) async -> Int? {
        struct S: Decodable { let assets: Int }
        let s: S? = try? await request("people/\(id)/statistics")
        return s?.assets
    }

    /// Ohne eigene Sichtbarkeit nur die Mediathek: Immich liefert sonst auch die Videoteile der Live Photos
    /// („hidden“) und Ausgeblendetes („archive“) mit.
    static func visible(_ f: [String: Any]) -> [String: Any] {
        guard f["visibility"] == nil, f["trashedAt"] == nil else { return f }
        var f = f; f["visibility"] = ["eq": "timeline"]; return f
    }

    /// KI-Suche (mehrsprachiges Bild-Text-Modell auf dem Server); optional mit zusätzlichem Filter.
    @MainActor func smartSearch(_ query: String, filter: [String: Any] = [:], size: Int = 120) async throws -> [AssetDTO] {
        let body: [String: Any] = ["query": query, "size": size, "withExif": true, "filter": Self.visible(filter)]
        let r: SearchResponseDTO = try await request("search/smart", method: "POST", body: json(body))
        return r.assets.items
    }

    func relevant(_ query: String, ids: [String]) async -> Set<String>? { nil }
    func sensitive(_ ids: [String], queries: [String]) async -> Set<String>? { nil }

    struct FaceSuggestion: Decodable, Identifiable, Hashable {
        let faceId: String
        let assetId: String
        let distance: Double
        let box: [Int]       // x1, y1, x2, y2 in Pixeln von `size`
        let size: [Int]      // Breite, Höhe des Bildes, auf dem das Gesicht erkannt wurde
        var id: String { faceId }
    }
    func similarFaces(_ personId: String) async -> [FaceSuggestion]? { nil }
    func notThisPerson(asset: String, person: String) async throws { throw RollError.unsupported }
    func assignFace(_ faceId: String, to personId: String) async throws { throw RollError.unsupported }
    func cleanup(image: Data, mask: Data) async -> Data? { nil }

    func tags() async throws -> [TagDTO] { try await request("tags") }

    /// Legt Tags (Pfad „Kategorie/Bearbeitet“) an und hängt sie an Objekte.
    func tag(_ ids: [String], with path: String) async throws {
        let tags: [TagDTO] = try await request("tags", method: "PUT", body: json(["tags": [path]]))
        guard let t = tags.first(where: { $0.value == path }) else { return }
        try await raw("tags/assets", method: "PUT", body: json(["tagIds": [t.id], "assetIds": ids]))
    }

    // MARK: Mehrfach-Aktionen (Auswahl)

    // MARK: Gesperrter Ordner (PIN der Immich-Sitzung, GitHub #68)

    struct AuthStatus: Decodable { let pinCode: Bool; let isElevated: Bool }
    func authStatus() async throws -> AuthStatus { try await request("auth/status") }
    func setupPin(_ pin: String) async throws { try await raw("auth/pin-code", method: "POST", body: json(["pinCode": pin])) }
    func unlockSession(_ pin: String) async throws { try await raw("auth/session/unlock", method: "POST", body: json(["pinCode": pin])) }
    func lockSession() async { await MainActor.run { BackupEngine.library.lock() } }

    static let privatePrefix = "vault:"

    @MainActor func hiddenAssets() async throws -> [Asset] {
        let store = BackupEngine.library
        try await store.unlockForHomeRoll()
        return store.vaultItems.map { item in
            let info = item.info
            let image = info?.mediaType != PHAssetMediaType.video.rawValue
            let width = Double(info?.width ?? 0)
            let height = Double(info?.height ?? 0)
            return Asset(id: Self.privatePrefix + item.id.uuidString, isImage: image,
                         isFavorite: info?.favorite ?? false, date: info?.creation ?? .distantPast,
                         ratio: width > 0 && height > 0 ? width / height : 1,
                         durationMs: nil, livePhotoVideoId: nil, city: nil, country: nil,
                         isHidden: true)
        }.sorted { $0.date < $1.date }
    }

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

    /// Titel, Schlüsselfoto (`albumThumbnailAssetId`) oder Sortierung (`order`: asc/desc) ändern.
    func updateAlbum(_ id: String, _ fields: [String: Any]) async throws {
        try await raw("albums/\(id)", method: "PATCH", body: json(fields))
    }
    /// Löscht nur das Album – die Fotos bleiben in der Mediathek.
    func deleteAlbum(_ id: String) async throws { try await raw("albums/\(id)", method: "DELETE") }
    func removeFromAlbum(_ id: String, _ ids: [String]) async throws {
        try await raw("albums/\(id)/assets", method: "DELETE", body: json(["ids": ids]))
    }
    func albumAssets(_ id: String) async throws -> [AssetDTO] {
        try await search(filter: ["albumIds": ["any": [id]]], size: 20000, order: "asc")
    }
    func albumMarkers(_ id: String) async throws -> [MapMarkerDTO] { try await request("albums/\(id)/map-markers") }

    // MARK: Bearbeiten

    /// Zuschneiden/Drehen/Spiegeln macht der Server selbst (nicht-destruktiv, Original bleibt).
    func setEdits(_ id: String, _ edits: [[String: Any]]) async throws {
        try await raw("assets/\(id)/edits", method: "PUT", body: json(["edits": edits]))
    }
    func removeEdits(_ id: String) async throws { try await raw("assets/\(id)/edits", method: "DELETE") }

    func setMetadata(_ id: String, key: String, value: [String: Any]) async throws {
        try await raw("assets/\(id)/metadata", method: "PUT", body: json(["items": [["key": key, "value": value]]]))
    }
    func metadata(_ id: String, key: String) async -> [String: Any]? {
        guard let d = try? await raw("assets/\(id)/metadata/\(key)"),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return o["value"] as? [String: Any]
    }

    func createStack(_ ids: [String]) async throws {
        try await raw("stacks", method: "POST", body: json(["assetIds": ids]))
    }
    func deleteStack(_ id: String) async throws { try await raw("stacks/\(id)", method: "DELETE") }

    func upload(_ data: Data, filename: String, created: String, mime: String = "image/jpeg") async throws -> String {
        let directory = try Staging.directory(in: FileManager.default.temporaryDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("edit")
        try Staging.write(data, to: file)
        let type = UTType(mimeType: mime) ?? .jpeg
        return try await BackupEngine.library.saveEdit(file: file, filename: filename, uti: type.identifier,
                                                      creation: ISO8601DateFormatter().date(from: created) ?? DateParsing.wallClock(created),
                                                      video: type.conforms(to: .movie))
    }

    struct UploadResult: Decodable { let id: String; let status: String }

    func uploadAsset(file: URL, filename: String, uti: String, fields: [String: String],
                     checksum: String, expensive: Bool) async throws -> UploadResult {
        let creation = fields["fileCreatedAt"].flatMap { ISO8601DateFormatter().date(from: $0) ?? DateParsing.wallClock($0) }
        let id = try await BackupEngine.library.saveEdit(file: file, filename: filename, uti: uti,
                                                         creation: creation, video: UTType(uti)?.conforms(to: .movie) == true)
        return UploadResult(id: id, status: "created")
    }

    func duplicates() async throws -> [DuplicateGroupDTO] { try await request("duplicates") }

    /// Behält `keep`, verschiebt die übrigen der Gruppe in „Zuletzt gelöscht“.
    func resolveDuplicate(_ g: DuplicateGroupDTO, keep: [String]) async throws {
        let trash = g.assets.map(\.id).filter { !keep.contains($0) }
        try await raw("duplicates/resolve", method: "POST",
                      body: json(["groups": [["duplicateId": g.duplicateId, "keepAssetIds": keep, "trashAssetIds": trash]]]))
    }

    func random(size: Int = 12) async throws -> [AssetDTO] {
        try await request("search/random", method: "POST", body: json(["size": size, "withExif": true] as [String: Any]))
    }

    func setFavorite(_ id: String, _ fav: Bool) async throws {
        try await raw("assets/\(id)", method: "PUT", body: json(["isFavorite": fav]))
    }

    func trash(_ ids: [String]) async throws {
        try await raw("assets", method: "DELETE", body: json(["ids": ids, "force": false] as [String: Any]))
    }

    /// Aus „Zuletzt gelöscht“ zurückholen.
    func restore(_ ids: [String]) async throws {
        try await raw("trash/restore/assets", method: "POST", body: json(["ids": ids]))
    }

    /// Endgültig löschen (nur aus „Zuletzt gelöscht“ heraus anbieten).
    func deleteForever(_ ids: [String]) async throws {
        try await raw("assets", method: "DELETE", body: json(["ids": ids, "force": true] as [String: Any]))
    }

    func url(_ path: String, query: [String: String] = [:]) throws -> URL {
        guard path.hasPrefix("assets/") else { throw APIError.badURL }
        let value = String(path.dropFirst(7))
        if value.hasSuffix("/thumbnail"),
           let url = mediaURL(String(value.dropLast(10)), variant: query["size"] ?? "thumbnail") { return url }
        throw APIError.badURL
    }

    private func mediaURL(_ id: String, variant: String) -> URL? {
        var parts = URLComponents()
        parts.scheme = "cloudroll-media"
        parts.host = "library"
        parts.queryItems = [.init(name: "id", value: id), .init(name: "variant", value: variant)]
        return parts.url
    }

    func thumbnailURL(_ id: String, _ size: Size = .thumbnail) -> URL? { mediaURL(id, variant: size.rawValue) }
    func originalURL(_ id: String, edited: Bool = true) -> URL? { mediaURL(id, variant: Size.original.rawValue) }
    func personThumbURL(_ id: String) -> URL? { nil }

    func avAsset(_ url: URL) -> AVURLAsset { AVURLAsset(url: url) }
    func videoURL(_ id: String) -> URL? { nil }

    func playableFallback(for id: String) async -> AVURLAsset? {
        guard let file = try? await downloadMedia(id, video: true) else { return nil }
        return AVURLAsset(url: file)
    }

    func hlsVariant(_ id: String) async -> URL? { nil }
    func prepareVideo() async {}
    func serverRealtime() async -> Bool { false }
    func probe(_ url: URL) async -> String { "Drime original" }

    func data(_ url: URL) async throws -> Data {
        guard url.scheme == "cloudroll-media", url.host == "library",
              let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = query.first(where: { $0.name == "id" })?.value,
              let variant = query.first(where: { $0.name == "variant" })?.value else { throw APIError.badURL }
        guard !id.hasPrefix(Self.privatePrefix) else { throw RollError.locked }
        if variant == Size.original.rawValue, let item = await HomeRollCatalog.shared.item(id),
           item.record == nil, let asset = item.local {
            let directory = try Staging.directory(in: FileManager.default.temporaryDirectory)
            defer { try? FileManager.default.removeItem(at: directory) }
            let originals = try await PhotoLibrary.originals(asset, in: directory, network: false)
            let type = asset.mediaType == .video ? PHAssetResourceType.video : .photo
            guard let original = originals.first(where: { $0.descriptor.type == type.rawValue }),
                  original.digest.length <= 256 * 1024 * 1024 else { throw RollError.sizeLimit }
            guard await HomeRollCatalog.shared.item(id) != nil else { throw RollError.locked }
            return try Data(contentsOf: original.file)
        }
        if variant != Size.original.rawValue {
            let edge: CGFloat = variant == Size.thumbnail.rawValue ? 400 : 1440
            if let image = await LocalCopy.image(id, edge: edge), let bytes = image.jpegData(compressionQuality: 0.82) {
                return bytes
            }
        }
        let file = try await downloadMedia(id, video: false, anyPrimary: true)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let digest = try FileDigest.read(file)
        guard digest.length <= 256 * 1024 * 1024 else { throw RollError.sizeLimit }
        if variant == Size.original.rawValue || variant == Size.fullsize.rawValue { return try Data(contentsOf: file) }
        guard let image = CGImageSourceCreateWithURL(file as CFURL, nil),
              let bitmap = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: variant == Size.thumbnail.rawValue ? 400 : 1440
              ] as CFDictionary),
              let result = UIImage(cgImage: bitmap).jpegData(compressionQuality: 0.82) else { throw RollError.unsupported }
        return result
    }

    private func downloadMedia(_ id: String, video: Bool, anyPrimary: Bool = false) async throws -> URL {
        guard let (record, resource) = await HomeRollCatalog.shared.media(id, video: video, anyPrimary: anyPrimary) else {
            throw RollError.missing
        }
        let work = try Staging.directory(in: FileManager.default.temporaryDirectory)
        let ext = UTType(resource.descriptor.uti)?.preferredFilenameExtension ?? (video ? "mov" : "bin")
        let file = work.appendingPathComponent("Original." + ext)
        do {
            try await BackupEngine.library.archivedMedia(record, resource: resource, to: file)
            return file
        } catch {
            try? FileManager.default.removeItem(at: work)
            throw error
        }
    }
}

extension Notification.Name {
    static let sessionExpired = Notification.Name("sessionExpired")
}

// HomeRoll UI source continues to use its upstream type name.
typealias ImmichClient = MediaClient
