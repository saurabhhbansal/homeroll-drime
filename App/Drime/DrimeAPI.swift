import Foundation
import Security
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// A file or folder in Drime (`/drive/file-entries`, upload replies). Field names follow docs.drime.cloud.
struct DrimeEntry: Codable, Sendable, Hashable {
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

    var isFolder: Bool { type == "folder" }

    enum CodingKeys: String, CodingKey {
        case id, name, type, hash, mime
        case parentId = "parent_id", fileSize = "file_size", fileHash = "file_hash"
        case capturedAt = "captured_at", clientLastModified = "client_last_modified"
        case createdAt = "created_at", thumbnailURL = "thumbnail_url"
    }

    init(id: Int64, name: String, type: String, hash: String, parentId: Int64?, fileSize: Int64?, fileHash: String?,
         mime: String?, capturedAt: String?, clientLastModified: Int64?, createdAt: String?, thumbnailURL: String?) {
        self.id = id; self.name = name; self.type = type; self.hash = hash; self.parentId = parentId
        self.fileSize = fileSize; self.fileHash = fileHash; self.mime = mime; self.capturedAt = capturedAt
        self.clientLastModified = clientLastModified; self.createdAt = createdAt; self.thumbnailURL = thumbnailURL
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

/// Drime Cloud REST API (https://docs.drime.cloud). Personal workspace 0 only.
final class DrimeAPI: @unchecked Sendable {
    static let shared = DrimeAPI()
    static let base = URL(string: "https://app.drime.cloud/api/v1/")!
    /// Files from 5 MB use multipart uploads (uploads guide); smaller ones a single request.
    static let multipartCutoff: Int64 = 5 * 1024 * 1024

    private let lock = NSLock()
    private var cachedToken: String?
    /// Mobile data allowed for uploads (Wi-Fi only by default, like Drime's own app).
    var allowsCellular = false

    let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 24 * 3600
        c.waitsForConnectivity = true
        c.httpMaximumConnectionsPerHost = 6
        c.urlCache = nil
        return URLSession(configuration: c)
    }()

    var token: String? {
        lock.withLock {
            if cachedToken == nil { cachedToken = DrimeToken.read() }
            return cachedToken
        }
    }
    var isConnected: Bool { token != nil }

    /// Token for this process only (tests, tools) – not stored.
    func useToken(_ token: String) { lock.withLock { cachedToken = token } }

    func setToken(_ token: String?) {
        lock.withLock { cachedToken = token }
        if let token { DrimeToken.save(token) } else { DrimeToken.remove() }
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
    func send(_ r: URLRequest, retries: Int = 4) async throws -> (Data, HTTPURLResponse) {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var wait: Double?
            do {
                let (d, resp) = try await session.data(for: r)
                guard let h = resp as? HTTPURLResponse else { throw DrimeError.invalidResponse }
                if (200..<300).contains(h.statusCode) { return (d, h) }
                let retryable = h.statusCode == 429 || h.statusCode == 408 || (500..<600).contains(h.statusCode)
                guard retryable, attempt < retries else { throw Self.failure(h.statusCode, d) }
                wait = h.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
            } catch let e as URLError where attempt < retries &&
                [.timedOut, .networkConnectionLost, .cannotConnectToHost, .notConnectedToInternet, .dnsLookupFailed].contains(e.code) {
            }
            let delay = min(60, max(wait ?? 0, pow(2, Double(attempt)) + Double.random(in: 0...0.5)))
            attempt += 1
            try await Task.sleep(for: .seconds(delay))
        }
    }

    static func failure(_ status: Int, _ d: Data) -> DrimeError {
        let msg = (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["message"] as? String ?? ""
        if status == 413 { return .tooLarge }
        if status == 422 || status == 403, msg.lowercased().contains("space") { return .storageFull }
        return .http(status, String(msg.prefix(160)))
    }

    func json<T: Decodable>(_ path: String, query: [String: String] = [:], method: String = "GET",
                            body: [String: Any]? = nil, token: String? = nil) async throws -> T {
        var r = try request(path, query: query, method: method, token: token)
        if let body {
            r.httpBody = try JSONSerialization.data(withJSONObject: body)
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (d, _) = try await send(r)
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

    struct Usage: Decodable { let used: Int64; let available: Int64 }
    func usage() async throws -> Usage { try await json("user/space-usage", query: ["workspaceId": "0"]) }

    // MARK: Folders and listings

    private struct Page: Decodable {
        let data: [DrimeEntry]
        let lastPage: Int?
        enum CodingKeys: String, CodingKey { case data; case lastPage = "last_page" }
    }

    /// Direct children of a folder (nil = root), all pages, 1 000 per request.
    func children(of folder: DrimeEntry?, type: String? = nil, query: String? = nil) async throws -> [DrimeEntry] {
        var out: [Int64: DrimeEntry] = [:]
        var page = 1
        while true {
            try Task.checkCancellation()
            var q = ["workspaceId": "0", "perPage": "1000", "page": String(page)]
            if let folder { q["folderId"] = folder.hash }
            if let type { q["type"] = type }
            if let query { q["query"] = query }
            let p: Page = try await json("drive/file-entries", query: q)
            for e in p.data where e.parentId == folder?.id { out[e.id] = e }
            if page >= (p.lastPage ?? 1) || p.data.isEmpty { break }
            page += 1
        }
        return out.values.sorted { $0.id < $1.id }
    }

    func createFolder(_ name: String, in parent: DrimeEntry?) async throws -> DrimeEntry {
        struct R: Decodable { let folder: DrimeEntry }
        var body: [String: Any] = ["name": name, "workspaceId": 0]
        body["parentId"] = parent.map { $0.id as Any } ?? NSNull()
        let r: R = try await json("folders", method: "POST", body: body)
        return r.folder
    }

    /// Existing folder with this name, else a new one. Root lookups search by name (the root listing is the whole Drive).
    func folder(named name: String, in parent: DrimeEntry?) async throws -> DrimeEntry {
        let found = try await children(of: parent, type: "folder", query: parent == nil ? name : nil)
            .filter { $0.isFolder && $0.name == name }
        if let f = found.first { return f }
        return try await createFolder(name, in: parent)
    }

    // MARK: Dedupe and integrity

    /// File with this SHA-256 anywhere in the personal workspace (Drime's official clients send the hash on upload).
    func existing(sha256: String) async throws -> DrimeEntry? {
        struct R: Decodable { let exists: Bool; let entry: DrimeEntry? }
        let r: R = try await json("file-entries/hash/check", method: "POST", body: ["fileHash": sha256, "workspaceId": 0])
        return r.exists ? r.entry : nil
    }

    /// Drime hashes the stored object itself and stores the result as `file_hash`.
    func verify(_ entryID: Int64, sha256: String) async throws -> Bool {
        struct R: Decodable { let verified: Bool; let serverHash: String? }
        let r: R = try await json("file-entries/\(entryID)/verify-integrity", method: "POST", body: ["sha256": sha256])
        return r.verified && r.serverHash?.lowercased() == sha256.lowercased()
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

    func entry(_ id: Int64) async throws -> DrimeEntry {
        struct R: Decodable { let fileEntry: DrimeEntry }
        let r: R = try await json("file-entries/\(id)/model")
        return r.fileEntry
    }

    /// Moves entries to the Drime trash (restorable there).
    func trash(_ ids: [Int64]) async throws {
        guard !ids.isEmpty else { return }
        let _: [String: AnyDecodable] = try await json("file-entries/delete", method: "POST",
                                                        body: ["entryIds": ids, "deleteForever": false])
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

    func download(_ entryHash: String, to file: URL) async throws {
        let r = try downloadRequest(entryHash)
        let (tmp, resp) = try await session.download(for: r)
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let h = resp as? HTTPURLResponse, h.statusCode == 200 else {
            throw DrimeError.http((resp as? HTTPURLResponse)?.statusCode ?? 0, "")
        }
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
    }

    /// Single-request upload (< 5 MB): the multipart/form-data body is written to `body` so iOS can send it from a
    /// background session while the app is suspended.
    func directUploadRequest(_ u: Upload, body: URL) throws -> URLRequest {
        let boundary = "homeroll-\(UUID().uuidString)"
        FileManager.default.createFile(atPath: body.path, contents: nil)
        let out = try FileHandle(forWritingTo: body)
        defer { try? out.close() }
        var head = ""
        for (k, v) in [("workspaceId", "0"), ("parentId", String(u.parentID)), ("lastModified", String(u.lastModified)),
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
            "parentId": u.parentID, "relativePath": u.name, "workspaceId": 0])
        let ref: [String: Any] = ["key": created.key, "uploadId": created.uploadId]
        do {
            // 8 MiB parts, at most 10 000; three in flight like Drime's own clients.
            let partSize = max(Int64(8 << 20), (u.size + 9_999) / 10_000)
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
                "workspaceId": 0, "parentId": u.parentID, "lastModified": u.lastModified, "fileHash": u.sha256])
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
    static func note(_ s: String) { logger.notice("\(s, privacy: .public)") }
}
