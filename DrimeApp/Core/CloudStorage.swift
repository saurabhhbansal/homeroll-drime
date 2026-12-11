import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct CloudEntry: Codable, Equatable, Sendable {
    let id: Int64
    let name: String
    let type: String
    let hash: String
    let parentId: Int64?

    enum CodingKeys: String, CodingKey {
        case id, name, type, hash
        case parentId = "parent_id"
    }
}

struct CloudAccount: Decodable, Sendable {
    let id: Int64
    let email: String
}

struct CloudQuota: Decodable, Sendable {
    let used: Int64
    let available: Int64
}

enum RollError: LocalizedError, Equatable {
    case http(Int), invalidResponse, integrity, conflict, unsupported, missing, permissions
    case locked, changed, noSavings, connectionRequired, sizeLimit, busy

    var errorDescription: String? {
        switch self {
        case .http(401), .http(403): "Drime denied access. Check the token and its permissions."
        case .http(429): "Drime is rate limiting requests. Try again later."
        case .http(let status): "Drime returned HTTP \(status)."
        case .invalidResponse: "Drime returned an unexpected response."
        case .integrity: "The archived bytes could not be verified."
        case .conflict: "Conflicting cloud entries require review in Drime."
        case .unsupported: "This media type or operation is unsupported."
        case .missing: "The source is no longer accessible."
        case .permissions: "Allow Photos access in Settings to continue."
        case .locked: "Unlock Hidden to continue."
        case .changed: "The source changed. Back it up again before continuing."
        case .noSavings: "The optimized image would use at least as much space."
        case .connectionRequired: "Connect to Drime in Backup & Storage."
        case .sizeLimit: "This item exceeds the current size limit."
        case .busy: "Another library operation is running."
        }
    }

    static func message(_ error: any Error) -> String {
        if let known = error as? RollError { return known.localizedDescription }
        if error is CancellationError { return "Operation paused." }
        if error is URLError { return "The network request failed. Check the connection and try again." }
        return "The operation could not be completed. Original removal requires a verified archive."
    }
}

protocol CloudStorageProvider: Sendable {
    func account() async throws -> CloudAccount
    func quota() async throws -> CloudQuota
    func entries(in folder: CloudEntry?, page: Int) async throws -> (entries: [CloudEntry], lastPage: Int)
    func createFolder(_ name: String, in folder: CloudEntry?) async throws -> CloudEntry
    func metadata(_ id: Int64) async throws -> CloudEntry
    func upload(_ file: URL, name: String, in folder: CloudEntry) async throws -> CloudEntry
    func download(_ entry: CloudEntry, to destination: URL) async throws
    func verify(_ entry: CloudEntry, sha256: String) async throws
    func rename(_ entry: CloudEntry, to name: String, ownedBy folder: CloudEntry) async throws
    func move(_ entry: CloudEntry, from folder: CloudEntry, to destination: CloudEntry) async throws
    func trash(_ entry: CloudEntry, ownedBy folder: CloudEntry) async throws
}

extension CloudStorageProvider {
    func children(of folder: CloudEntry?) async throws -> [CloudEntry] {
        var result: [Int64: CloudEntry] = [:]
        var page = 1
        while true {
            try Task.checkCancellation()
            let response = try await entries(in: folder, page: page)
            for entry in response.entries where entry.parentId == folder?.id {
                result[entry.id] = entry
            }
            if page >= response.lastPage { return result.values.sorted { $0.id < $1.id } }
            page += 1
        }
    }

    func folder(named name: String, in parent: CloudEntry?) async throws -> CloudEntry {
        let matches = try await children(of: parent).filter { $0.name == name }
        if matches.isEmpty { return try await createFolder(name, in: parent) }
        guard matches.count == 1, let folder = matches.first, folder.type == "folder" else {
            throw RollError.conflict
        }
        return folder
    }
}

protocol HTTPTransport: Sendable {
    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
    func download(_ request: URLRequest, to file: URL) async throws -> HTTPURLResponse
    func stream(_ request: URLRequest, length: Int64, consume: (Data) throws -> Void) async throws -> HTTPURLResponse
}

extension HTTPTransport {
    func stream(_ request: URLRequest, length: Int64,
                consume: (Data) throws -> Void) async throws -> HTTPURLResponse {
        throw RollError.unsupported
    }
}

final class RedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        guard task.originalRequest?.httpMethod == "GET", request.httpMethod == "GET",
              request.url?.scheme == "https", request.url?.user == nil,
              request.url?.password == nil else {
            completionHandler(nil)
            return
        }
        var safe = request
        if response.url?.host != request.url?.host || response.url?.port != request.url?.port {
            safe.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(safe)
    }
}

final class SessionTransport: HTTPTransport, Sendable {
    private let session: URLSession

    init(cellular: Bool) {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.allowsCellularAccess = cellular
        config.timeoutIntervalForRequest = 60
        config.timeoutIntervalForResource = 1800
        config.httpMaximumConnectionsPerHost = 3
        session = URLSession(configuration: config, delegate: RedirectPolicy(), delegateQueue: nil)
    }

    deinit { session.invalidateAndCancel() }

    func data(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (bytes, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw RollError.invalidResponse }
        return (bytes, http)
    }

    #if os(iOS)
    func stream(_ request: URLRequest, length: Int64,
                consume: (Data) throws -> Void) async throws -> HTTPURLResponse {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw RollError.invalidResponse }
        guard http.statusCode == 200 else { return http }
        var remaining = length
        var chunk = Data()
        chunk.reserveCapacity(256 * 1024)
        for try await byte in bytes {
            guard remaining > 0 else { throw RollError.integrity }
            remaining -= 1
            chunk.append(byte)
            if chunk.count == 256 * 1024 {
                try Task.checkCancellation()
                try consume(chunk)
                chunk.removeAll(keepingCapacity: true)
            }
        }
        guard remaining == 0 else { throw RollError.integrity }
        if !chunk.isEmpty { try consume(chunk) }
        return http
    }
    #endif

    func download(_ request: URLRequest, to file: URL) async throws -> HTTPURLResponse {
        let (temp, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard let http = response as? HTTPURLResponse else { throw RollError.invalidResponse }
        if http.statusCode == 200 {
            try FileManager.default.moveItem(at: temp, to: file)
            #if os(iOS)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete],
                                                  ofItemAtPath: file.path)
            #endif
        }
        return http
    }
}

struct DrimeProvider: CloudStorageProvider {
    private static let base = URL(string: "https://app.drime.cloud/api/v1/")!
    private let token: String
    private let transport: any HTTPTransport

    init(token: String, cellular: Bool = false) {
        self.init(token: token, transport: SessionTransport(cellular: cellular))
    }

    init(token: String, transport: any HTTPTransport) {
        self.token = token
        self.transport = transport
    }

    private struct UserReply: Decodable { let user: CloudAccount }
    private struct EntryReply: Decodable { let fileEntry: CloudEntry }
    private struct FolderReply: Decodable { let folder: CloudEntry }
    private struct Page: Decodable {
        let data: [CloudEntry]
        let lastPage: Int
        enum CodingKeys: String, CodingKey {
            case data
            case lastPage = "last_page"
        }
    }
    private struct Status: Decodable { let status: String }
    private struct IntegrityReply: Decodable { let verified: Bool; let serverHash: String? }
    private struct Multipart: Decodable { let key: String; let uploadId: String; let acl: String? }
    private struct SignedPart: Decodable { let url: URL; let partNumber: Int }
    private struct SignedParts: Decodable { let urls: [SignedPart] }

    private func request(_ path: String, method: String = "GET",
                         query: [URLQueryItem] = []) -> URLRequest {
        var url = URLComponents(url: Self.base.appendingPathComponent(path), resolvingAgainstBaseURL: false)!
        url.queryItems = query.isEmpty ? nil : query
        var req = URLRequest(url: url.url!)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        return req
    }

    private func issuing<T: Sendable>(_ retry: Bool,
                                       operation: () async throws -> (T, HTTPURLResponse)) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            var retryAfter: Double?
            do {
                let (value, reply) = try await operation()
                if (200..<300).contains(reply.statusCode) { return value }
                let retryable = reply.statusCode == 408 || reply.statusCode == 429
                    || (500..<600).contains(reply.statusCode)
                guard retry, retryable, attempt < 3 else { throw RollError.http(reply.statusCode) }
                retryAfter = reply.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init)
                if let retryAfter, retryAfter > 120 { throw RollError.http(reply.statusCode) }
            } catch let error as URLError where retry && attempt < 3 &&
                [.timedOut, .networkConnectionLost, .cannotConnectToHost].contains(error.code) {
                try Task.checkCancellation()
            }
            let delay = max(retryAfter ?? 0, pow(2, Double(attempt)) + Double.random(in: 0...0.5))
            attempt += 1
            try await Task.sleep(for: .seconds(delay))
        }
    }

    private func decode<T: Decodable>(_ request: URLRequest, retry: Bool = false) async throws -> T {
        let bytes = try await issuing(retry) { try await transport.data(request) }
        guard let value = try? JSONDecoder().decode(T.self, from: bytes) else { throw RollError.invalidResponse }
        return value
    }

    private func json<T: Decodable>(_ path: String, _ payload: [String: Any],
                                     method: String = "POST", retry: Bool = false) async throws -> T {
        var req = request(path, method: method)
        req.httpBody = try JSONSerialization.data(withJSONObject: payload)
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return try await decode(req, retry: retry)
    }

    func account() async throws -> CloudAccount {
        let reply: UserReply = try await decode(request("users/me"), retry: true)
        return reply.user
    }

    func quota() async throws -> CloudQuota {
        try await decode(request("user/space-usage", query: [.init(name: "workspaceId", value: "0")]), retry: true)
    }

    func entries(in folder: CloudEntry?, page: Int) async throws -> (entries: [CloudEntry], lastPage: Int) {
        var query = [URLQueryItem(name: "workspaceId", value: "0"),
                     .init(name: "page", value: String(page)), .init(name: "perPage", value: "100")]
        if let folder { query.append(.init(name: "folderId", value: folder.hash)) }
        let response: Page = try await decode(request("drive/file-entries", query: query), retry: true)
        return (response.data, response.lastPage)
    }

    func createFolder(_ name: String, in folder: CloudEntry?) async throws -> CloudEntry {
        let reply: FolderReply = try await json("folders", [
            "name": name, "parentId": folder.map { $0.id as Any } ?? NSNull(), "workspaceId": 0
        ])
        guard reply.folder.parentId == folder?.id, reply.folder.name == name,
              reply.folder.type == "folder" else { throw RollError.conflict }
        return reply.folder
    }

    func metadata(_ id: Int64) async throws -> CloudEntry {
        let reply: EntryReply = try await decode(request("file-entries/\(id)/model"), retry: true)
        return reply.fileEntry
    }

    private func downloadRequest(_ entry: CloudEntry) throws -> URLRequest {
        guard !entry.hash.isEmpty, entry.hash.utf8.allSatisfy({
            (45...46).contains($0) || (48...57).contains($0) || (65...90).contains($0)
                || $0 == 95 || (97...122).contains($0) || $0 == 61
        }), entry.hash != ".", entry.hash != ".." else { throw RollError.invalidResponse }
        return request("file-entries/download/\(entry.hash)")
    }

    func stream(_ entry: CloudEntry, length: Int64, consume: (Data) throws -> Void) async throws {
        let response = try await transport.stream(downloadRequest(entry), length: length, consume: consume)
        guard response.statusCode == 200 else { throw RollError.http(response.statusCode) }
    }

    func download(_ entry: CloudEntry, to destination: URL) async throws {
        let req = try downloadRequest(entry)
        let status = try await issuing(true) {
            let reply = try await transport.download(req, to: destination)
            return (reply.statusCode, reply)
        }
        guard status == 200 else { throw RollError.invalidResponse }
    }

    func verify(_ entry: CloudEntry, sha256: String) async throws {
        let reply: IntegrityReply = try await json("file-entries/\(entry.id)/verify-integrity",
                                                   ["sha256": sha256], retry: true)
        guard reply.verified, reply.serverHash?.lowercased() == sha256 else { throw RollError.integrity }
    }

    func upload(_ file: URL, name: String, in folder: CloudEntry) async throws -> CloudEntry {
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, !name.isEmpty, name.utf8.allSatisfy({
            (45...46).contains($0) || (48...57).contains($0) || (65...90).contains($0)
                || $0 == 95 || (97...122).contains($0)
        }), name != ".", name != ".." else { throw RollError.unsupported }
        let reply = try await (size < 5 * 1024 * 1024
            ? direct(file, name: name, folder: folder)
            : multipart(file, name: name, size: size, folder: folder))
        guard reply.fileEntry.parentId == folder.id, reply.fileEntry.name == name,
              reply.fileEntry.type != "folder" else { throw RollError.conflict }
        return reply.fileEntry
    }

    private func direct(_ file: URL, name: String, folder: CloudEntry) async throws -> EntryReply {
        let boundary = UUID().uuidString
        let fields = ["workspaceId": "0", "parentId": String(folder.id)]
        var body = Data()
        for (name, value) in fields.sorted(by: { $0.key < $1.key }) {
            body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
        body += try Data(contentsOf: file)
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        var req = request("uploads", method: "POST")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body
        return try await decode(req)
    }

    private func multipart(_ file: URL, name: String, size: Int, folder: CloudEntry) async throws -> EntryReply {
        let ext = URL(fileURLWithPath: name).pathExtension
        let mime = "application/octet-stream"
        let upload: Multipart = try await json("s3/multipart/create", [
            "filename": name, "mime": mime, "size": size, "extension": ext,
            "workspaceId": 0, "parentId": folder.id
        ])
        let reference = ["key": upload.key, "uploadId": upload.uploadId]
        do {
            // The live API can return null when the storage backend uses its bucket ACL.
            // Explicit public ACLs are rejected and the object still needs end-to-end verification.
            guard !upload.key.isEmpty, !upload.uploadId.isEmpty,
                  upload.acl == nil || upload.acl == "private" else { throw RollError.invalidResponse }
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            let partSize = max(8 * 1024 * 1024, (size + 9999) / 10000)
            var parts: [[String: Any]] = []
            var remaining = size
            while remaining > 0 {
                try Task.checkCancellation()
                let count = min(remaining, partSize)
                guard let bytes = try input.read(upToCount: count), bytes.count == count else {
                    throw RollError.integrity
                }
                let number = parts.count + 1
                var payload: [String: Any] = reference
                payload["partNumbers"] = [number]
                let reply: SignedParts = try await json("s3/multipart/batch-sign-part-urls", payload, retry: true)
                guard reply.urls.count == 1, let part = reply.urls.first, part.partNumber == number,
                      part.url.scheme == "https", part.url.host != nil, part.url.user == nil,
                      part.url.password == nil else { throw RollError.invalidResponse }
                var put = URLRequest(url: part.url)
                put.httpMethod = "PUT"
                put.httpBody = bytes
                put.setValue(mime, forHTTPHeaderField: "Content-Type")
                let etag = try await issuing(true) {
                    let (_, response) = try await transport.data(put)
                    return (response.value(forHTTPHeaderField: "ETag"), response)
                }
                guard let etag, etag.first == "\"", etag.last == "\"" else { throw RollError.invalidResponse }
                parts.append(["PartNumber": number, "ETag": etag])
                remaining -= count
            }
            var payload: [String: Any] = reference
            payload["parts"] = parts
            let completed: Status = try await json("s3/multipart/complete", payload)
            guard completed.status == "success", let filename = upload.key.split(separator: "/").last else {
                throw RollError.invalidResponse
            }
            return try await json("s3/entries", [
                "filename": String(filename), "size": size, "clientName": name,
                "clientMime": mime, "clientExtension": ext, "workspaceId": 0, "parentId": folder.id
            ])
        } catch {
            let provider = self
            await Task.detached {
                let _: Status? = try? await provider.json("s3/multipart/abort", reference)
            }.value
            throw error
        }
    }

    private func assertChild(_ entry: CloudEntry, of folder: CloudEntry) async throws {
        let current = try await metadata(entry.id)
        guard current == entry, current.parentId == folder.id, current.type != "folder" else {
            throw RollError.conflict
        }
    }

    func rename(_ entry: CloudEntry, to name: String, ownedBy folder: CloudEntry) async throws {
        try await assertChild(entry, of: folder)
        let _: EntryReply = try await json("file-entries/\(entry.id)", ["name": name], method: "PUT")
    }

    func move(_ entry: CloudEntry, from folder: CloudEntry, to destination: CloudEntry) async throws {
        try await assertChild(entry, of: folder)
        let reply: Status = try await json("file-entries/move", ["entryIds": [entry.id], "destinationId": destination.id])
        guard reply.status == "success" else { throw RollError.invalidResponse }
    }

    func trash(_ entry: CloudEntry, ownedBy folder: CloudEntry) async throws {
        try await assertChild(entry, of: folder)
        let reply: Status = try await json("file-entries/delete", ["entryIds": [entry.id], "deleteForever": false])
        guard reply.status == "success" else { throw RollError.invalidResponse }
    }
}
