import Foundation
import Security
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A file or folder in Drime (`/drive/file-entries`, upload replies). Field names follow docs.drime.cloud.
struct DrimeEntry: Identifiable, Codable, Sendable, Hashable {
    let id: Int64
    let name: String
    let type: String
    /// Encoded identifier for downloads (`/file-entries/download/{hash}`), not a content hash.
    let hash: String
    let parentId: Int64?
    let fileSize: Int64?
    /// SHA-256 of the content, set when the uploader sent `fileHash` or after a verify-integrity call.
    let fileHash: String?
    let mime: String?
    let capturedAt: String?
    let clientLastModified: Int64?
    let createdAt: String?
    let thumbnailURL: String?
    /// nil or 0: the personal one
    var workspaceId: Int64?

    var isFolder: Bool { type == "folder" }

    enum CodingKeys: String, CodingKey {
        case id, name, type, hash, mime
        case parentId = "parent_id", fileSize = "file_size", fileHash = "file_hash"
        case capturedAt = "captured_at", clientLastModified = "client_last_modified"
        case createdAt = "created_at", thumbnailURL = "thumbnail_url", workspaceId = "workspace_id"
    }

    init(id: Int64, name: String, type: String, hash: String, parentId: Int64?, fileSize: Int64?, fileHash: String?,
         mime: String?, capturedAt: String?, clientLastModified: Int64?, createdAt: String?, thumbnailURL: String?, workspaceId: Int64? = nil) {
        self.id = id; self.name = name; self.type = type; self.hash = hash; self.parentId = parentId
        self.fileSize = fileSize; self.fileHash = fileHash; self.mime = mime; self.capturedAt = capturedAt
        self.clientLastModified = clientLastModified; self.createdAt = createdAt; self.thumbnailURL = thumbnailURL
        self.workspaceId = workspaceId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        guard let i = c.flexInt(.id) else { throw DrimeError.invalidResponse }
        id = i
        name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "file"
        hash = (try? c.decodeIfPresent(String.self, forKey: .hash)) ?? ""
        parentId = c.flexInt(.parentId)
        fileSize = c.flexInt(.fileSize)
        fileHash = (try? c.decodeIfPresent(String.self, forKey: .fileHash))?.lowercased()
        mime = try? c.decodeIfPresent(String.self, forKey: .mime)
        capturedAt = try? c.decodeIfPresent(String.self, forKey: .capturedAt)
        clientLastModified = c.flexInt(.clientLastModified)
        createdAt = try? c.decodeIfPresent(String.self, forKey: .createdAt)
        thumbnailURL = try? c.decodeIfPresent(String.self, forKey: .thumbnailURL)
        workspaceId = c.flexInt(.workspaceId)
    }
}

private extension KeyedDecodingContainer {
    /// Drime answers numbers, sometimes as strings; null and missing become nil.
    func flexInt(_ key: Key) -> Int64? {
        if let v = try? decodeIfPresent(Int64.self, forKey: key) { return v }
        if let v = try? decodeIfPresent(Double.self, forKey: key) { return Int64(v) }
        if let s = try? decodeIfPresent(String.self, forKey: key) { return Int64(s) }
        return nil
    }
}

/// A workspace this account is a member of
struct DrimeWorkspace: Codable, Hashable, Sendable, Identifiable {
    let id: Int64
    let name: String
}

struct DrimeAccount: Codable, Sendable, Equatable {
    let id: Int64
    let email: String
    let displayName: String?
}

enum DrimeError: LocalizedError, Equatable {
    case notConnected, invalidResponse, http(Int, String), integrity, storageFull, tooLarge

    var errorDescription: String? {
        switch self {
        case .notConnected: String(localized: "Connect Drime to back up.")
        case .invalidResponse: String(localized: "Drime sent an unexpected reply.")
        case .http(401, _): String(localized: "Drime rejected the access token.")
        // a sign-in where something was left out
        case .http(403, let m) where m.contains("missing the required scope"):
            String(localized: "Photos may not do this in your Drime. Sign in with Drime again and allow everything on the page.")
        case .http(429, _): String(localized: "Drime is busy – continuing shortly.")
        case .http(let c, let m): "Drime \(c)" + (m.isEmpty ? "" : ": \(m)")
        case .integrity: String(localized: "The copy in Drime does not match the original.")
        case .storageFull: String(localized: "Your Drime storage is full.")
        case .tooLarge: String(localized: "File too large for Drime.")
        }
    }
}

/// Personal access token in the Keychain. Readable after the first unlock so the night backup works while locked.
enum DrimeToken {
    private static let service = "org.homeroll.drime"
    private static let account = "personal-access-token"
    private static var base: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }

    static func read() -> String? {
        var q = base
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let s = String(data: d, encoding: .utf8), !s.isEmpty else { return nil }
        return s
    }

    @discardableResult static func save(_ token: String) -> Bool {
        let data = Data(token.utf8)
        let update: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(base as CFDictionary, update as CFDictionary) == errSecSuccess { return true }
        var add = base
        add.merge(update) { $1 }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func remove() { SecItemDelete(base as CFDictionary) }
}

/// The tokens of "Sign in with Drime" (`OAuthTokens`), one Keychain item of its own next to the access token's, with the
/// same accessibility.
enum DrimeOAuthStore {
    private static let service = "org.homeroll.drime"
    /// `tokens`: this iPhone's sign-in; `revocation`: one that was disconnected and still has to be ended at Drime
    enum Item: String { case tokens = "oauth-tokens", revocation = "oauth-revocation" }
    private static func base(_ i: Item) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: i.rawValue]
    }

    static func load(_ i: Item = .tokens) -> OAuthKeeper.Loaded {
        var q = base(i)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecSuccess {
            guard let d = out as? Data, let t = try? JSONDecoder().decode(OAuthTokens.self, from: d) else { return .none }
            return .tokens(t)
        }
        return status == errSecItemNotFound ? .none : .locked
    }

    /// Replaces the item in one step, so there is never a moment without a refresh token.
    static func save(_ t: OAuthTokens, _ i: Item = .tokens) -> Bool {
        guard let data = try? JSONEncoder().encode(t) else { return false }
        let update: [String: Any] = [kSecValueData as String: data,
                                     kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly]
        if SecItemUpdate(base(i) as CFDictionary, update as CFDictionary) == errSecSuccess { return true }
        var add = base(i)
        add.merge(update) { $1 }
        return SecItemAdd(add as CFDictionary, nil) == errSecSuccess
    }

    static func remove(_ i: Item = .tokens) { SecItemDelete(base(i) as CFDictionary) }
}

/// Drime Cloud REST API (https://docs.drime.cloud). The personal workspace (0) unless a call names another.
final class DrimeAPI: @unchecked Sendable {
    static let shared = DrimeAPI()
    static let base: URL = {
        #if DEBUG && targetEnvironment(simulator)
        if HiddenSelfTest.active { return FakeDrime.base }
        #endif
        return URL(string: "https://app.drime.cloud/api/v1/")!
    }()
    /// Files from 5 MB use multipart uploads (uploads guide); smaller ones a single request.
    static let multipartCutoff: Int64 = 5 * 1024 * 1024

    private let lock = NSLock()
    /// The personal access token (read from the Keychain once), or the one given to `useToken`
    private var cachedToken: String?
    private var processToken = false
    private var credentialGeneration = UUID()
    /// Which account and connection this is, without holding a token. Stays the same when a sign-in's token is renewed.
    var accountSession: UUID { lock.withLock { credentialGeneration } }
    /// "Sign in with Drime". Used before the access token when there is one.
    let oauth = OAuthKeeper(store: .init(load: { DrimeOAuthStore.load() }, save: { DrimeOAuthStore.save($0) },
                                         remove: { DrimeOAuthStore.remove() }),
                            post: { try await DrimeAPI.form($0, $1) })
    /// Mobile data allowed for uploads (Wi-Fi only by default, like Drime's own app).
    var allowsCellular = false
    /// Set at launch (`SharedAlbums.install`): does this file lie in a shared album?
    var isSharedCopy: (@Sendable (DrimeEntry) async throws -> Bool)?

    let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 24 * 3600
        c.waitsForConnectivity = true
        c.httpMaximumConnectionsPerHost = 6
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    /// The token to send now: of the sign-in, else the personal access token. A sign-in's token lasts an hour and may
    /// just have run out: `send` and the other helpers here renew it, so requests go through them.
    var token: String? {
        if let t = lock.withLock({ processToken ? cachedToken : nil }) { return t }
        switch oauth.state {
        case .usable(let t): return t
        case .ended: return nil
        case .none: break
        }
        return lock.withLock {
            if cachedToken == nil { cachedToken = DrimeToken.read() }
            return cachedToken
        }
    }
    var isConnected: Bool { token != nil }
    /// Connected with "Sign in with Drime" (its tokens change; an access token does not).
    var signedIn: Bool {
        guard !lock.withLock({ processToken }) else { return false }
        if case .usable = oauth.state { return true }
        return false
    }
    /// Drime ended the sign-in. Everything on this iPhone stays; only signing in again helps.
    var needsReconnect: Bool { !lock.withLock { processToken } && oauth.state == .ended }

    /// Token for this process only (tests, tools) – not stored.
    func useToken(_ token: String) {
        lock.withLock {
            if cachedToken != token { credentialGeneration = UUID() }
            cachedToken = token; processToken = true
        }
    }

    /// Connects with a personal access token, or disconnects (nil).
    func setToken(_ token: String?) {
        if let token { DrimeToken.save(token) } else { DrimeToken.remove() }
        lock.withLock {
            if cachedToken != token || token == nil { credentialGeneration = UUID() }
            cachedToken = token; processToken = false
        }
        let old = oauth.remove(disconnecting: token == nil)
        // Only Disconnect ends the sign-in at Drime: that ends it for all of the account's devices.
        if token == nil, let old { endSignIn(old) }
    }

    /// Connects with a finished sign-in whose account was checked. The access token is let go only after the sign-in is
    /// stored. false: the Keychain refused it and nothing changed.
    func connect(_ t: OAuthTokens) -> Bool {
        guard oauth.replace(t) else { return false }
        DrimeToken.remove()
        lock.withLock { cachedToken = nil; processToken = false; credentialGeneration = UUID() }
        return true
    }

    /// Tells Drime that a sign-in is over. Kept in the Keychain until Drime heard it (`finishEnding` at the next start).
    private func endSignIn(_ t: OAuthTokens) {
        _ = DrimeOAuthStore.save(t, .revocation)
        Task.detached { await self.finishEnding() }
    }
    func finishEnding() async {
        guard case .tokens(let t) = DrimeOAuthStore.load(.revocation) else { return }
        let r = try? await Self.form(DrimeOAuth.revokeURL, [("token", t.refresh), ("client_id", t.client)])
        // 200, or refused for good (the app is not known there any more)
        if let r, r.0 < 500, r.0 != 429, r.0 != 408 { DrimeOAuthStore.remove(.revocation) }
    }

    /// A form to Drime's sign-in endpoints, on a connection of its own: a reused one that broke could make iOS send a
    /// refresh twice, and Drime takes that for a stolen token. Never retried here for the same reason.
    static func form(_ url: URL, _ fields: [(String, String)]) async throws -> (Int, Data) {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = 30
        c.timeoutIntervalForResource = 60
        c.httpShouldSetCookies = false
        c.urlCache = nil
        let s = URLSession(configuration: c)
        defer { s.finishTasksAndInvalidate() }
        var r = URLRequest(url: url)
        r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        r.httpBody = Data(DrimeOAuth.encode(fields).utf8)
        let (d, resp) = try await s.data(for: r)
        return ((resp as? HTTPURLResponse)?.statusCode ?? 0, d)
    }

    /// In the terms of the callers here: a sign-in that ended is "not connected", never a failure of the item.
    private static func plain(_ e: Error) -> Error {
        guard let f = e as? OAuthFailure else { return e }
        switch f {
        case .ended, .client, .none: return DrimeError.notConnected
        case .temporary(let s): return DrimeError.http(s >= 400 ? s : 503, "")
        }
    }

    // MARK: Tokens that change

    /// A token to use right away, for the few requests that must not be renewed and sent again by themselves.
    func currentToken() async throws -> String {
        guard let t = token else { throw DrimeError.notConnected }
        guard signedIn else { return t }
        do { return try await oauth.valid() } catch { throw Self.plain(error) }
    }

    /// Uploads a prepared body on `session`, renewing a sign-in's token as `send` does. No other retries.
    func upload(_ request: URLRequest, body: URL, on session: URLSession) async throws -> (Data, URLResponse) {
        let r = try await authorized(request)
        let (d, resp) = try await session.upload(for: r, fromFile: body)
        guard let again = try await renewed(r, (resp as? HTTPURLResponse)?.statusCode ?? 0) else { return (d, resp) }
        return try await session.upload(for: again, fromFile: body)
    }

    /// Downloads to a temporary file the caller removes; renews a sign-in's token as `send` does. Any HTTP status.
    func fetch(_ request: URLRequest, progress: (@Sendable (Double) -> Void)? = nil) async throws -> (URL, HTTPURLResponse) {
        var r = try await authorized(request)
        var again = false
        while true {
            #if canImport(Darwin)
            let (tmp, resp) = try await session.download(for: r, delegate: progress.map(DownloadProgress.init))
            #else
            let (tmp, resp) = try await session.download(for: r)
            #endif
            guard let h = resp as? HTTPURLResponse else { try? FileManager.default.removeItem(at: tmp); throw DrimeError.invalidResponse }
            var next: URLRequest?
            if !again { do { next = try await renewed(r, h.statusCode) } catch { try? FileManager.default.removeItem(at: tmp); throw error } }
            guard let next else { return (tmp, h) }
            try? FileManager.default.removeItem(at: tmp)
            r = next; again = true
        }
    }

    /// The request with a token that lasts `life` seconds. Unchanged with an access token, and for addresses that need none.
    func authorized(_ r: URLRequest, for life: TimeInterval = OAuthKeeper.margin) async throws -> URLRequest {
        guard signedIn || needsReconnect, r.value(forHTTPHeaderField: "Authorization") != nil else { return r }
        var r = r
        do { r.setValue("Bearer \(try await oauth.valid(for: life))", forHTTPHeaderField: "Authorization") } catch { throw Self.plain(error) }
        return r
    }

    /// Drime answered `status` to `r`: the request to send once more with a renewed token, nil if that is no use.
    func renewed(_ r: URLRequest, _ status: Int) async throws -> URLRequest? {
        guard status == 401, signedIn, let h = r.value(forHTTPHeaderField: "Authorization"), h.hasPrefix("Bearer ") else { return nil }
        var again = r
        do { again.setValue("Bearer \(try await oauth.after(failed: String(h.dropFirst(7))))", forHTTPHeaderField: "Authorization") }
        catch { throw Self.plain(error) }
        return again
    }

    // MARK: Requests

    func request(_ path: String, query: [String: String] = [:], method: String = "GET", token: String? = nil) throws -> URLRequest {
        guard let t = token ?? self.token else { throw DrimeError.notConnected }
        var c = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        if !query.isEmpty { c.queryItems = query.sorted { $0.key < $1.key }.map { URLQueryItem(name: $0.key, value: $0.value) } }
        var r = URLRequest(url: c.url!)
        r.httpMethod = method
        r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Accept")
        return r
    }

    /// Sends with retries for 429, 5xx and dropped connections (exponential back-off, honours Retry-After).
    /// A sign-in's token is renewed before it runs out, and once more if Drime no longer takes it (`renew`).
    func send(_ request: URLRequest, retries: Int = 4, renew: Bool = true) async throws -> (Data, HTTPURLResponse) {
        var r = request
        var attempt = 0, renewedOnce = false
        while true {
            try Task.checkCancellation()
            var wait: Double?
            do {
                if renew { r = try await authorized(r) }
                let (d, resp) = try await session.data(for: r)
                guard let h = resp as? HTTPURLResponse else { throw DrimeError.invalidResponse }
                if (200..<300).contains(h.statusCode) { return (d, h) }
                if renew, !renewedOnce, let again = try await renewed(r, h.statusCode) { renewedOnce = true; r = again; continue }
                let retryable = h.statusCode == 429 || h.statusCode == 408 || (500..<600).contains(h.statusCode)
                guard retryable, attempt < retries else { Self.noteFailure(r, h.statusCode, attempt); throw Self.failure(h.statusCode, d) }
                wait = h.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            } catch let e as URLError where attempt < retries &&
                [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed].contains(e.code) {
            }
            let delay = min(60, max(wait ?? 0, pow(2, Double(attempt)) + Double.random(in: 0...0.5)))
            attempt += 1
            try await Task.sleep(for: .seconds(delay))
        }
    }

    /// Which kind of question Drime refused, without its numbers
    private static func noteFailure(_ r: URLRequest, _ status: Int, _ attempt: Int) {
        let path = (r.url?.path ?? "").split(separator: "/").map { $0.contains(where: \.isNumber) && $0 != "v1" ? "#" : String($0) }.joined(separator: "/")
        Log.note("drime: \(r.httpMethod ?? "GET") \(path) answered \(status)\(attempt > 0 ? " after \(attempt + 1) tries" : "")")
    }

    static func failure(_ status: Int, _ d: Data) -> DrimeError {
        let msg = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["message"] as? String ?? ""
        if status == 413 { return .tooLarge }
        if status == 422 || status == 403, msg.lowercased().contains("space") { return .storageFull }
        return .http(status, String(msg.prefix(160)))
    }

    func json<T: Decodable>(_ path: String, query: [String: String] = [:], method: String = "GET",
                            body: [String: Any]? = nil, token: String? = nil, retries: Int = 4, timeout: TimeInterval? = nil) async throws -> T {
        var r = try request(path, query: query, method: method, token: token)
        if let timeout { r.timeoutInterval = timeout }
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (d, _) = try await send(r, retries: retries, renew: token == nil)
        do { return try JSONDecoder().decode(T.self, from: d) } catch { throw DrimeError.invalidResponse }
    }

    // MARK: Account

    func me(token: String? = nil) async throws -> DrimeAccount {
        struct R: Decodable {
            struct U: Decodable {
                let id: Int64; let email: String; let display_name: String?
                enum K: String, CodingKey { case id, email, display_name }
                init(from d: Decoder) throws {
                    let c = try d.container(keyedBy: K.self)
                    if let i = try? c.decode(Int64.self, forKey: .id) { id = i }
                    else { id = Int64(try c.decode(String.self, forKey: .id)) ?? 0 }
                    email = (try? c.decode(String.self, forKey: .email)) ?? ""
                    display_name = try? c.decodeIfPresent(String.self, forKey: .display_name)
                }
            }
            let user: U
        }
        let r: R = try await json("users/me", token: token)
        return DrimeAccount(id: r.user.id, email: r.user.email, displayName: r.user.display_name)
    }

    /// What Drime calls "available" is the size of the plan (n × 1024⁴ for n TB, however full it is), not what is free.
    struct Usage: Decodable {
        let used: Int64, available: Int64
        var total: Int64 { available }
        var free: Int64 { max(0, available - used) }
    }
    /// Whether this sign-in may ask for the storage (sign-ins before 2.1.0 beta 5 and access tokens: see `usage`)
    var mayReadUsage: Bool { oauth.scope.map { DrimeOAuth.missing([DrimeOAuth.storage], in: $0).isEmpty } ?? true }
    /// Not asked without the permission: Drime counts every refusal in the application's statistics.
    func usage() async throws -> Usage {
        guard mayReadUsage else { throw DrimeError.http(403, "") }
        return try await json("user/space-usage", query: ["workspaceId": "0"])
    }

    // MARK: Workspaces

    /// Where files of the backup are looked for: the personal workspace and those with a backup folder (`BackupPlace`).
    /// The one that backups go to now comes first.
    var workspaces: [Int64] { get { lock.withLock { _workspaces } } set { lock.withLock { _workspaces = newValue.isEmpty ? [0] : newValue } } }
    private var _workspaces: [Int64] = [0]

    /// Whether this sign-in may list them: not asked for at every sign-in, only by who wants to choose one
    var mayReadWorkspaces: Bool { oauth.scope.map { DrimeOAuth.missing([DrimeOAuth.workspaces], in: $0).isEmpty } ?? true }
    /// Without the personal one
    func myWorkspaces() async throws -> [DrimeWorkspace] {
        guard mayReadWorkspaces else { throw DrimeError.http(403, "") }
        struct R: Decodable { let workspaces: [DrimeWorkspace] }
        let r: R = try await json("me/workspaces")
        return r.workspaces.filter { $0.id > 0 }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
    /// This account is no longer in the workspace, or the workspace is gone
    static func closed(_ e: Error) -> Bool {
        if case DrimeError.http(let c, _) = e { return c == 403 || c == 404 }
        return false
    }

    // MARK: Folders and listings

    private struct Page: Decodable {
        let data: [DrimeEntry]
        let lastPage: Int?
        enum CodingKeys: String, CodingKey { case data; case lastPage = "last_page" }
    }

    /// Direct children of a folder (nil = top of `workspace`), all pages, 1 000 per request.
    func children(of folder: DrimeEntry?, type: String? = nil, query: String? = nil, workspace: Int64? = nil) async throws -> [DrimeEntry] {
        let space = workspace ?? folder?.workspaceId ?? 0
        var out: [Int64: DrimeEntry] = [:]
        var page = 1
        while true {
            try Task.checkCancellation()
            var q = ["workspaceId": String(space), "perPage": "1000", "page": String(page)]
            if let folder { q["folderId"] = folder.hash }
            if let type { q["type"] = type }
            if let query { q["query"] = query }
            let p: Page = try await json("drive/file-entries", query: q)
            for var e in p.data where e.parentId == folder?.id { e.workspaceId = e.workspaceId ?? space; out[e.id] = e }
            if page >= (p.lastPage ?? 1) || p.data.isEmpty { break }
            page += 1
        }
        return out.values.sorted { $0.id < $1.id }
    }

    func createFolder(_ name: String, in parent: DrimeEntry?, workspace: Int64? = nil) async throws -> DrimeEntry {
        let space = workspace ?? parent?.workspaceId ?? 0
        struct R: Decodable { let folder: DrimeEntry }
        var body: [String: Any] = ["name": name, "workspaceId": space]
        body["parentId"] = parent.map { $0.id as Any } ?? NSNull()
        let r: R = try await json("folders", query: space == 0 ? [:] : ["workspaceId": String(space)], method: "POST", body: body)
        var f = r.folder
        f.workspaceId = f.workspaceId ?? space
        return f
    }

    /// Existing folder with this name, else a new one. Root lookups search by name (the root listing is the whole Drive).
    func folder(named name: String, in parent: DrimeEntry?, workspace: Int64? = nil) async throws -> DrimeEntry {
        let found = try await children(of: parent, type: "folder", query: parent == nil ? name : nil, workspace: workspace)
            .filter { $0.isFolder && $0.name == name }
        if let f = found.first { return f }
        return try await createFolder(name, in: parent, workspace: workspace)
    }

    // MARK: Dedupe and integrity

    /// File with this SHA-256 anywhere in `workspaces` (Drime's official clients send the hash on upload).
    func existing(sha256: String) async throws -> DrimeEntry? {
        for w in workspaces {
            do { if let e = try await existing(sha256: sha256, in: w) { return e } } catch where w != 0 && Self.closed(error) {}
        }
        return nil
    }
    private func existing(sha256: String, in workspace: Int64) async throws -> DrimeEntry? {
        struct R: Decodable { let exists: Bool; let entry: DrimeEntry? }
        let r: R = try await json("file-entries/hash/check", method: "POST", body: ["fileHash": sha256, "workspaceId": workspace])
        guard r.exists, var e = r.entry else { return nil }
        e.workspaceId = e.workspaceId ?? workspace
        // a copy in a shared album is no backup: it goes away with the album
        // (those lie in the personal workspace)
        if e.workspaceId == 0, let isSharedCopy, try await isSharedCopy(e) { return nil }
        return e
    }

    /// Drime hashes the stored object itself and stores the result as `file_hash`.
    /// It reads the whole file for that: a long video takes a while, so one patient request instead of many short ones.
    /// Drime reads the whole file for it. Its server gives up after two minutes (504), so a video of about 5 GB or more
    /// never gets an answer (`readBack`).
    func verify(_ entryID: Int64, sha256: String, retries: Int = 2) async throws -> Bool {
        struct R: Decodable { let verified: Bool; let serverHash: String? }
        let r: R = try await Self.within(Self.verifyLimit) {
            try await self.json("file-entries/\(entryID)/verify-integrity", method: "POST", body: ["sha256": sha256],
                                retries: retries, timeout: Self.verifyLimit)
        }
        return r.verified && r.serverHash?.lowercased() == sha256.lowercased()
    }
    /// (shorter in the self-test)
    nonisolated(unsafe) static var verifyLimit: TimeInterval = 240

    /// Drime could not read a file of this size in time
    static func gaveUp(_ e: Error) -> Bool {
        if case DrimeError.http(let c, _) = e { return [408, 502, 504, 524].contains(c) }
        return (e as? URLError)?.code == .timedOut
    }

    /// Gives up after `seconds`. The session waits for a connection for up to a day, and nothing may wait that long
    /// while other photos are behind it.
    static func within<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { g in
            g.addTask(operation: work)
            g.addTask { try await Task.sleep(for: .seconds(seconds)); throw URLError(.timedOut) }
            defer { g.cancelAll() }
            guard let first = try await g.next() else { throw URLError(.timedOut) }
            return first
        }
    }

    /// Original time, EXIF (drives Drime's photo timeline) and the Live Photo pairing.
    func setMetadata(_ entryID: Int64, lastModified: Int64?, exif: [String: Any]?, livePhotoCID: String?) async throws {
        var body: [String: Any] = [:]
        if let lastModified { body["lastModified"] = lastModified }
        if let exif, !exif.isEmpty { body["exifData"] = exif }
        if let livePhotoCID { body["livePhotoCID"] = livePhotoCID }
        guard body["lastModified"] != nil || body["exifData"] != nil else { return }
        let _: [String: AnyDecodable] = try await json("file-entries/\(entryID)/metadata", method: "POST", body: body)
    }

    func entry(_ id: Int64, workspace: Int64 = 0) async throws -> DrimeEntry {
        struct R: Decodable { let fileEntry: DrimeEntry }
        let r: R = try await json("file-entries/\(id)/model", query: workspace == 0 ? [:] : ["workspaceId": String(workspace)])
        var e = r.fileEntry
        e.workspaceId = e.workspaceId ?? workspace
        return e
    }

    /// Moves entries to the Drime trash (restorable there).
    func trash(_ ids: [Int64]) async throws {
        guard !ids.isEmpty else { return }
        struct Response: Decodable { let status: String }
        let response: Response = try await json("file-entries/delete", method: "POST",
                                                body: ["entryIds": ids, "deleteForever": false])
        guard response.status == "success" else { throw DrimeError.invalidResponse }
    }

    /// The app's own small files after it replaced them: to the trash like everything, then out of it for good. Only plain
    /// files that lie in `folder`, one of the app's own. What Drime does not delete stays in its trash; nothing is tried twice.
    func eraseReplaced(_ files: [DrimeEntry], in folder: DrimeEntry) async throws {
        try await trash(files.map(\.id))
        let sure = files.filter { !$0.isFolder && $0.id > 0 && $0.id != folder.id && $0.parentId == folder.id }.map(\.id)
        guard folder.isFolder, folder.id > 0, !sure.isEmpty else { return }
        struct Response: Decodable { let status: String }
        let _: Response? = try? await json("file-entries/delete", method: "POST", body: ["entryIds": sure, "deleteForever": true], retries: 0)
    }

    /// The trash of all `workspaces`. It spans an entire workspace, including files outside Camera uploads.
    /// `all`: every file, not only photos and videos.
    func trashedMedia(all: Bool = false) async throws -> [DrimeEntry] {
        var out: [DrimeEntry] = []
        for w in workspaces {
            do { out += try await trashedMedia(all: all, in: w) } catch where w != 0 && Self.closed(error) {}
        }
        return out
    }
    private func trashedMedia(all: Bool, in workspace: Int64) async throws -> [DrimeEntry] {
        var result: [DrimeEntry] = []
        var seen = Set<Int64>()
        var page = 1
        while true {
            try Task.checkCancellation()
            let p: Page = try await json("drive/file-entries", query: [
                "workspaceId": String(workspace), "deletedOnly": "true", "perPage": "250", "page": String(page)
            ])
            for e in p.data where !e.isFolder && seen.insert(e.id).inserted {
                if all || e.type == "image" || e.type == "video" || e.mime?.hasPrefix("image/") == true || e.mime?.hasPrefix("video/") == true {
                    result.append(e)
                }
            }
            if page >= (p.lastPage ?? 1) || p.data.isEmpty { break }
            page += 1
        }
        return result
    }

    func restoreFromTrash(_ entry: DrimeEntry) async throws {
        try await restoreFromTrash([entry])
    }

    func restoreFromTrash(_ entries: [DrimeEntry]) async throws {
        guard !entries.isEmpty else { return }
        struct Response: Decodable { let status: String }
        let response: Response = try await json("file-entries/restore", method: "POST", body: ["entryIds": entries.map(\.id)])
        guard response.status == "success" else { throw DrimeError.invalidResponse }
    }

    /// Only the exact media selected in this personal trash session. Never replay a
    /// destructive request after an ambiguous failure without a fresh confirmation.
    @MainActor
    func permanentlyDeleteFromTrash(_ items: [DrimeEntry], account: UUID,
                                    stillAuthorized: () -> Bool) async throws {
        let ids = items.map(\.id)
        guard !items.isEmpty, Set(ids).count == items.count,
              items.allSatisfy({ $0.id > 0 && !$0.hash.isEmpty && !$0.isFolder }),
              isConnected, account == accountSession, stillAuthorized() else {
            throw DrimeError.invalidResponse
        }
        let trash = try await trashedMedia()
        let hashes = Dictionary(trash.map { ($0.id, $0.hash) }, uniquingKeysWith: { a, _ in a })
        // renewing a sign-in's token does not change which account it is; that is checked right after
        let credential = try await currentToken()
        try Task.checkCancellation()
        guard items.allSatisfy({ hashes[$0.id] == $0.hash }),
              stillAuthorized(), account == accountSession, token == credential else {
            throw DrimeError.invalidResponse
        }
        struct Response: Decodable { let status: String }
        let response: Response = try await json("file-entries/delete", method: "POST",
            body: ["entryIds": ids, "deleteForever": true], token: credential, retries: 0)
        guard response.status == "success" else { throw DrimeError.invalidResponse }
    }

    // MARK: Downloads

    func downloadRequest(_ entryHash: String) throws -> URLRequest {
        guard !entryHash.isEmpty, !entryHash.contains("/") else { throw DrimeError.invalidResponse }
        return try request("file-entries/download/\(entryHash)")
    }

    /// Download URL plus headers for streaming with AVFoundation (Drime redirects to object storage with ranges).
    func streamURL(_ entryHash: String) -> (URL, [String: String])? {
        guard let t = token, !entryHash.isEmpty, !entryHash.contains("/") else { return nil }
        return (Self.base.appendingPathComponent("file-entries/download/\(entryHash)"), ["Authorization": "Bearer \(t)"])
    }

    func download(_ entryHash: String, to file: URL, progress: (@Sendable (Double) -> Void)? = nil) async throws {
        let r = try downloadRequest(entryHash)
        let (tmp, h) = try await fetch(r, progress: progress)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard h.statusCode == 200 else { throw DrimeError.http(h.statusCode, "") }
        try? FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: tmp, to: file)
    }

    func data(_ entryHash: String) async throws -> Data {
        let (d, _) = try await send(try downloadRequest(entryHash), retries: 2)
        return d
    }

    /// Drime's own preview image of a photo/video, if it made one.
    func thumbnail(_ path: String) async throws -> Data {
        let url: URL
        if path.hasPrefix("http") { guard let u = URL(string: path) else { throw DrimeError.invalidResponse }; url = u }
        else { url = URL(string: path.hasPrefix("/") ? String(path.dropFirst()) : path, relativeTo: URL(string: "https://app.drime.cloud/")!)!.absoluteURL }
        guard url.host == "app.drime.cloud" || url.host?.hasSuffix(".r2.cloudflarestorage.com") == true else { throw DrimeError.invalidResponse }
        var r = URLRequest(url: url)
        if url.host == "app.drime.cloud", let t = token { r.setValue("Bearer \(t)", forHTTPHeaderField: "Authorization") }
        let (d, _) = try await send(r, retries: 1)
        return d
    }

    // MARK: Uploads

    struct Upload: Sendable {
        let file: URL
        let name: String
        let size: Int64
        let mime: String
        let parentID: Int64
        let sha256: String
        let lastModified: Int64
        var workspace: Int64 = 0
    }

    /// Single-request upload (< 5 MB): the multipart/form-data body is written to `body` so iOS can send it from a
    /// background session while the app is suspended.
    func directUploadRequest(_ u: Upload, body: URL) throws -> URLRequest {
        let boundary = "fotos-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: body.path, contents: nil)
        let out = try FileHandle(forWritingTo: body)
        defer { try? out.close() }
        var head = ""
        for (k, v) in [("workspaceId", String(u.workspace)), ("parentId", String(u.parentID)), ("lastModified", String(u.lastModified)),
                       ("fileHash", u.sha256)] {
            head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n"
        }
        head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeFilename(u.name))\"\r\nContent-Type: \(u.mime)\r\n\r\n"
        try out.write(contentsOf: Data(head.utf8))
        let src = try FileHandle(forReadingFrom: u.file)
        defer { try? src.close() }
        while try autoreleasepool(invoking: {
            guard let chunk = try src.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            try out.write(contentsOf: chunk); return true
        }) {}
        try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
        var r = try request("uploads", method: "POST")
        r.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        r.timeoutInterval = 600
        r.allowsCellularAccess = allowsCellular
        r.allowsExpensiveNetworkAccess = allowsCellular
        r.allowsConstrainedNetworkAccess = false
        return r
    }

    /// Where a presigned upload has to be registered once the file is in Drime's storage. Travels with the task.
    struct StorageRef: Codable, Sendable {
        var key: String
        var name: String
        var mime: String
        var parentID: Int64
        var lastModified: Int64
        var workspace: Int64? = nil
    }

    /// Single file (< 5 MB) straight to Drime's storage: the request holds no token, only an address that is good for
    /// an hour, so it survives a renewed sign-in. The file counts as uploaded only once `register` returned its entry.
    func presignedUpload(_ u: Upload) async throws -> (URLRequest, StorageRef) {
        struct Signed: Decodable { let url: URL; let key: String }
        let s: Signed = try await json("s3/simple/presign", method: "POST", body: [
            "filename": u.name, "mime": u.mime, "size": u.size, "extension": Self.ext(u.name),
            "parentId": u.parentID, "workspaceId": u.workspace])
        guard s.url.scheme == "https", !s.key.isEmpty else { throw DrimeError.invalidResponse }
        var r = URLRequest(url: s.url)
        r.httpMethod = "PUT"
        r.setValue(u.mime, forHTTPHeaderField: "Content-Type")
        r.timeoutInterval = 600
        r.allowsCellularAccess = allowsCellular
        r.allowsExpensiveNetworkAccess = allowsCellular
        r.allowsConstrainedNetworkAccess = false
        return (r, StorageRef(key: s.key, name: u.name, mime: u.mime, parentID: u.parentID, lastModified: u.lastModified, workspace: u.workspace))
    }

    /// Makes the file in Drime's storage an entry in its folder.
    func register(_ s: StorageRef, size: Int64, sha256: String) async throws -> DrimeEntry {
        struct R: Decodable { let fileEntry: DrimeEntry }
        let r: R = try await json("s3/entries", method: "POST", body: [
            "filename": String(s.key.split(separator: "/").last ?? ""), "size": size,
            "clientName": s.name, "clientMime": s.mime, "clientExtension": Self.ext(s.name),
            "workspaceId": s.workspace ?? 0, "parentId": s.parentID, "lastModified": s.lastModified, "fileHash": sha256])
        return r.fileEntry
    }

    private static func ext(_ name: String) -> String {
        let e = (name as NSString).pathExtension.lowercased()
        return e.isEmpty ? "bin" : e
    }

    static func uploadResult(_ d: Data, _ resp: URLResponse?) throws -> DrimeEntry {
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw failure(status, d) }
        struct R: Decodable { let fileEntry: DrimeEntry }
        guard let r = try? JSONDecoder().decode(R.self, from: d) else { throw DrimeError.invalidResponse }
        return r.fileEntry
    }

    /// Large files: create → sign → PUT parts to object storage (no bearer token) → complete → register the entry.
    func multipartUpload(_ u: Upload, progress: @escaping @Sendable (Double) -> Void) async throws -> DrimeEntry {
        struct Created: Decodable { let key: String; let uploadId: String }
        struct Signed: Decodable { struct P: Decodable { let url: URL; let partNumber: Int }; let urls: [P] }
        let ext = (u.name as NSString).pathExtension.lowercased()
        let created: Created = try await json("s3/multipart/create", method: "POST", body: [
            "filename": u.name, "mime": u.mime, "size": u.size, "extension": ext.isEmpty ? "bin" : ext,
            "parentId": u.parentID, "relativePath": u.name, "workspaceId": u.workspace])
        let ref: [String: Any] = ["key": created.key, "uploadId": created.uploadId]
        do {
            // 8 MiB parts, at most 10 000; three in flight like Drime's own clients.
            let partSize = StoredSum.ownPart(u.size)
            let count = Int((u.size + partSize - 1) / partSize)
            var urls: [Int: URL] = [:]
            for batch in stride(from: 1, through: count, by: 100) {
                var body = ref
                body["partNumbers"] = Array(batch...min(count, batch + 99))
                let s: Signed = try await json("s3/multipart/batch-sign-part-urls", method: "POST", body: body)
                for p in s.urls where p.url.scheme == "https" { urls[p.partNumber] = p.url }
            }
            guard (1...count).allSatisfy({ urls[$0] != nil }) else { throw DrimeError.invalidResponse }
            let sent = Counter()
            let file = u.file, size = u.size, mime = u.mime, cellular = allowsCellular
            var etags: [Int: String] = [:]
            try await withThrowingTaskGroup(of: (Int, String).self) { g in
                var next = 1
                func add() {
                    let n = next; next += 1
                    let url = urls[n]!
                    g.addTask {
                        let offset = Int64(n - 1) * partSize
                        let length = Int(min(partSize, size - offset))
                        let h = try FileHandle(forReadingFrom: file)
                        defer { try? h.close() }
                        try h.seek(toOffset: UInt64(offset))
                        guard let bytes = try h.read(upToCount: length), bytes.count == length else { throw DrimeError.integrity }
                        var put = URLRequest(url: url)
                        put.httpMethod = "PUT"
                        put.httpBody = bytes
                        put.setValue(mime, forHTTPHeaderField: "Content-Type")
                        put.allowsCellularAccess = cellular
                        put.allowsExpensiveNetworkAccess = cellular
                        put.timeoutInterval = 300
                        let (_, resp) = try await self.send(put)
                        guard let tag = resp.value(forHTTPHeaderField: "ETag") else { throw DrimeError.invalidResponse }
                        progress(Double(sent.add(Int64(length))) / Double(size))
                        return (n, tag)
                    }
                }
                for _ in 0..<min(3, count) { add() }
                while let (n, tag) = try await g.next() {
                    etags[n] = tag
                    if next <= count { add() }
                }
            }
            var done = ref
            done["parts"] = (1...count).map { ["PartNumber": $0, "ETag": etags[$0]!] as [String: Any] }
            let _: [String: AnyDecodable] = try await json("s3/multipart/complete", method: "POST", body: done)
            struct R: Decodable { let fileEntry: DrimeEntry }
            let r: R = try await json("s3/entries", method: "POST", body: [
                "filename": String(created.key.split(separator: "/").last ?? ""), "size": u.size,
                "clientName": u.name, "clientMime": u.mime, "clientExtension": ext.isEmpty ? "bin" : ext,
                "workspaceId": u.workspace, "parentId": u.parentID, "lastModified": u.lastModified, "fileHash": u.sha256])
            return r.fileEntry
        } catch {
            let abort = ref
            Task.detached { let _: [String: AnyDecodable]? = try? await self.json("s3/multipart/abort", method: "POST", body: abort) }
            throw error
        }
    }
}

/// Thread-safe running total.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64 = 0
    func add(_ n: Int64) -> Int64 { lock.withLock { value += n; return value } }
}

/// Accepts any JSON value (for replies whose content does not matter).
struct AnyDecodable: Decodable {
    init(from decoder: Decoder) throws {
        if var a = try? decoder.unkeyedContainer() {
            while !a.isAtEnd { _ = try? a.decode(AnyDecodable.self) }
        } else if let o = try? decoder.container(keyedBy: AnyKey.self) {
            for k in o.allKeys { _ = try? o.decode(AnyDecodable.self, forKey: k) }
        }
    }
    struct AnyKey: CodingKey {
        var stringValue: String; var intValue: Int?
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { self.intValue = intValue; stringValue = String(intValue) }
    }
}

import os
/// Diagnostics in the system log (Console.app, subsystem org.homeroll.drime) – no personal data.
enum Log {
    static let logger = Logger(subsystem: "org.homeroll.drime", category: "library")
    /// The log on the iPhone keeps it as well (`PerfLog`)
    nonisolated(unsafe) static var also: ((String) -> Void)?
    static func note(_ s: String) { logger.notice("\(s, privacy: .public)"); also?(s) }
}

#if canImport(Darwin)
/// Observe only this request. The async URLSession API still owns redirects, cancellation and cleanup.
private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    private var observation: NSKeyValueObservation?

    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.fractionCompleted) { [report] progress, _ in
            if progress.totalUnitCount > 0 { report(progress.fractionCompleted) }
        }
    }
}
#endif

#if canImport(AVFoundation)
import AVFoundation
import CryptoKit

/// The checksum S3 storage keeps of a file: its MD5, or for one that came in parts the MD5 of all parts' MD5s and how many
/// there were ("…-128"). Made here from the file on the iPhone, it proves that the storage holds the same bytes without
/// loading them again.
struct StoredSum {
    /// 0: in one piece
    let part: Int64
    private var now = Insecure.MD5(), filled: Int64 = 0, all = Insecure.MD5(), count = 0
    init(part: Int64) { self.part = part }

    mutating func add(_ d: Data) {
        guard part > 0 else { now.update(data: d); return }
        var rest = d[...]
        while !rest.isEmpty {
            let n = Int(min(part - filled, Int64(rest.count)))
            now.update(data: rest.prefix(n)); rest = rest.dropFirst(n); filled += Int64(n)
            if filled == part { close() }
        }
    }
    private mutating func close() { now.finalize().withUnsafeBytes { all.update(bufferPointer: $0) }; now = Insecure.MD5(); filled = 0; count += 1 }
    /// Ends it.
    mutating func tag() -> String {
        guard part > 0 else { return Self.hex(now.finalize()) }
        if filled > 0 { close() }
        return Self.hex(all.finalize()) + "-\(count)"
    }
    private static func hex(_ d: Insecure.MD5Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }

    /// The size of the parts this app sends a file in (`multipartUpload`)
    static func ownPart(_ size: Int64) -> Int64 { max(Int64(8 << 20), (size + 9_999) / 10_000) }
    /// What the parts can have measured, for a file of `size` with this checksum: the likely ones first, a few at most.
    /// Empty: it is no such checksum.
    static func parts(_ tag: String, size: Int64) -> [Int64] {
        let halves = tag.split(separator: "-", omittingEmptySubsequences: false)
        guard size > 0, halves[0].count == 32, halves[0].allSatisfy(\.isHexDigit) else { return [] }
        if halves.count == 1 { return [0] }
        guard halves.count == 2, let n = Int64(halves[1]), n > 0 else { return [] }
        let mb: Int64 = 1 << 20
        let usual = [5, 8, 10, 16, 20, 25, 32, 50, 64, 100, 128, 256, 500, 512, 1024].flatMap { [$0 * mb, $0 * 1_000_000] }
        // (with n parts each measures at least size / n, and less than size / (n - 1))
        let least = (size + n - 1) / n, first = (least + mb - 1) / mb
        let whole = (first..<first + 4).map { $0 * mb }
        var out: [Int64] = []
        for p in [ownPart(size)] + usual + whole + [least] where (size + p - 1) / p == n && !out.contains(p) { out.append(p) }
        return Array(out.prefix(6))
    }
}

/// Several of them at once, over the same bytes
final class StoredSums: @unchecked Sendable {
    private let lock = NSLock()
    private var sums: [StoredSum]
    init(_ parts: [Int64]) { sums = parts.map { StoredSum(part: $0) } }
    func add(_ d: Data) { lock.withLock { for i in sums.indices { sums[i].add(d) } } }
    /// Ends it.
    func tags() -> [String] { lock.withLock { sums.indices.map { sums[$0].tag() } } }
}

/// A file being read back from Drime and what its content adds up to so far
final class ReadBack: @unchecked Sendable {
    static let piece: Int64 = 16 << 20
    let entryHash: String, size: Int64
    private let lock = NSLock()
    private var hash = SHA256(), read: Int64 = 0
    init(_ entryHash: String, size: Int64) { self.entryHash = entryHash; self.size = size }
    var done: Int64 { lock.withLock { read } }
    func add(_ d: Data) { lock.withLock { hash.update(data: d); read += Int64(d.count) } }
    func sha() -> String { lock.withLock { hash.finalize().map { String(format: "%02x", $0) }.joined() } }
}

private final class StopAtRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? { nil }
}

extension DrimeAPI {
    /// Drime serves downloads as application/octet-stream from an address without an extension, which
    /// AVFoundation cannot identify (live check: "format not recognized"). Name the container from the file name.
    func streamAsset(_ entryHash: String, filename: String?) -> AVURLAsset? {
        guard let (url, headers) = streamURL(entryHash) else { return nil }
        return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers,
                                              AVURLAssetOverrideMIMETypeKey: Self.videoMIME(filename)])
    }

    /// `streamAsset` for a player that may stay open for a long time. The player sends the header it was given with
    /// every range it asks for, and a sign-in's token dies with the next renewal: so it gets the address in Drime's
    /// storage instead, which needs no token.
    func lastingStream(_ entryHash: String, filename: String?) async -> AVURLAsset? {
        guard signedIn else { return streamAsset(entryHash, filename: filename) }
        guard var r = try? downloadRequest(entryHash) else { return nil }
        r.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        r.timeoutInterval = 20
        if let url = await storageAddress(r) {
            return AVURLAsset(url: url, options: [AVURLAssetOverrideMIMETypeKey: Self.videoMIME(filename)])
        }
        // Drime answered by itself: a token with a good while left
        _ = try? await authorized(r, for: 1800)
        return streamAsset(entryHash, filename: filename)
    }

    /// The request `RemoteFile` adds its ranges to: the address in the storage, which needs no token, for as long as it lasts.
    func pieceRequest(_ entryHash: String) async throws -> URLRequest {
        var r = try downloadRequest(entryHash)
        r.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        r.timeoutInterval = 20
        if let url = await storageAddress(r) { return URLRequest(url: url) }
        return try await authorized(try downloadRequest(entryHash), for: 1800)
    }

    /// What Drime's storage itself says about the content of a file (its ETag), and how many bytes it holds. nil: nothing.
    func storedTag(_ entryHash: String) async throws -> (tag: String, size: Int64)? {
        var r = try await pieceRequest(entryHash)
        r.setValue("bytes=0-1", forHTTPHeaderField: "Range")
        r.timeoutInterval = 30
        let (body, resp) = try await session.bytes(for: r)
        body.task.cancel()   // (the headers are all there is to know; the whole file, should the storage send it, is not loaded)
        guard let h = resp as? HTTPURLResponse, h.statusCode == 206, let tag = h.value(forHTTPHeaderField: "ETag"),
              let total = h.value(forHTTPHeaderField: "Content-Range")?.split(separator: "/").last.flatMap({ Int64($0) }) else { return nil }
        return (tag.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased(), total)
    }

    /// SHA-256 of what Drime stores, made on this device from the file itself, piece by piece. `b` keeps what was read, so
    /// the next call goes on there.
    func readBack(_ b: ReadBack, moved: @escaping @Sendable (Double) -> Void) async throws -> String {
        var request = try await pieceRequest(b.entryHash), failures = 0
        while b.done < b.size {
            try Task.checkCancellation()
            let from = b.done, base = request
            let pieces = (0..<3).map { from + Int64($0) * ReadBack.piece }.filter { $0 < b.size }.map { ($0, min(b.size, $0 + ReadBack.piece)) }
            let got = await withTaskGroup(of: (Int64, Data?).self) { g in
                for (a, z) in pieces { g.addTask { (a, try? await self.piece(base, a, z, of: b.size)) } }
                var all: [Int64: Data] = [:]
                for await (a, d) in g { if let d { all[a] = d } }
                return all
            }
            for (a, _) in pieces { guard let d = got[a] else { break }; b.add(d) }
            moved(Double(b.done) / Double(max(b.size, 1)))
            if b.done > from { failures = 0; continue }
            failures += 1
            guard failures < 5 else { throw URLError(.networkConnectionLost) }
            try await Task.sleep(for: .seconds(pow(2, Double(failures))))
            request = try await pieceRequest(b.entryHash)   // the address in the storage lasts for a while only
        }
        return b.sha()
    }
    private func piece(_ base: URLRequest, _ from: Int64, _ to: Int64, of size: Int64) async throws -> Data {
        var r = base
        r.setValue("bytes=\(from)-\(to - 1)", forHTTPHeaderField: "Range")
        r.timeoutInterval = 60
        let (d, resp) = try await session.data(for: r)
        let status = (resp as? HTTPURLResponse)?.statusCode
        // (200: the whole file, for one that is a single piece)
        guard status == 206 || status == 200 && from == 0 && to == size, Int64(d.count) == to - from else { throw DrimeError.invalidResponse }
        return d
    }

    private func storageAddress(_ request: URLRequest) async -> URL? {
        /// The address of the redirect, not followed; the body is never read.
        func ask(_ r: URLRequest) async throws -> HTTPURLResponse? {
            let (bytes, resp) = try await session.bytes(for: r, delegate: StopAtRedirect())
            bytes.task.cancel()
            return resp as? HTTPURLResponse
        }
        guard let r = try? await authorized(request), var h = try? await ask(r) else { return nil }
        if h.statusCode == 401, let again = try? await renewed(r, 401), let second = try? await ask(again) { h = second }
        guard (300..<400).contains(h.statusCode), let to = h.value(forHTTPHeaderField: "Location"),
              let url = URL(string: to), url.scheme == "https", url.host != Self.base.host else { return nil }
        return url
    }

    static func videoMIME(_ filename: String?) -> String {
        switch ((filename ?? "") as NSString).pathExtension.lowercased() {
        case "mp4", "m4v": "video/mp4"
        case "3gp": "video/3gpp"
        default: "video/quicktime"
        }
    }
}
#endif
