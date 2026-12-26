#if DEBUG && targetEnvironment(simulator)
import CryptoKit
import Foundation
import Network

/// A small Drime for tests: the calls the backup uses, answered by the app itself on this Mac's own address. No account,
/// no internet; everything is gone with the process.
final class FakeDrime: @unchecked Sendable {
    static let port: UInt16 = 47811
    static let base = URL(string: "http://localhost:\(port)/api/v1/")!

    struct File {
        var id: Int64, name: String, parent: Int64?, folder = false, data = Data(), mime = "", modified: Int64 = 0, trashed = false, workspace: Int64 = 0
        var sha: String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
        var key: String { "f\(id)" }
        var type: String { folder ? "folder" : mime.hasPrefix("image/") ? "image" : mime.hasPrefix("video/") ? "video" : "text" }
        var json: [String: Any] {
            var j: [String: Any] = ["id": id, "name": name, "type": type, "hash": key, "file_size": data.count, "workspace_id": workspace]
            if let parent { j["parent_id"] = parent }
            if !folder { j["file_hash"] = sha; j["mime"] = mime; j["client_last_modified"] = modified }
            return j
        }
    }

    private let lock = NSLock()
    private var all: [Int64: File] = [:]
    private var next: Int64 = 100
    private var _refuse: String?
    private var _findsTrashed = false
    private var _silent: String?
    private var _asked: [String: Int] = [:]
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "fake-drime", attributes: .concurrent)

    /// Every call whose path contains this is refused ("" = all)
    var refuse: String? { get { lock.withLock { _refuse } } set { lock.withLock { _refuse = newValue } } }
    /// A call whose path contains this never gets an answer
    var silent: String? { get { lock.withLock { _silent } } set { lock.withLock { _silent = newValue } } }
    /// Files Drime can't check in time (several GB): 504
    var tooLarge: Set<Int64> { get { lock.withLock { _tooLarge } } set { lock.withLock { _tooLarge = newValue } } }
    private var _tooLarge = Set<Int64>()
    /// The storage tells its checksum of a file, as of one that came in parts of this many bytes. nil: it tells none.
    var tagged: Int64? { get { lock.withLock { _tagged } } set { lock.withLock { _tagged = newValue } } }
    private var _tagged: Int64?
    /// How often a call whose path contains this came
    func asked(_ s: String) -> Int { lock.withLock { _asked.filter { $0.key.contains(s) }.values.reduce(0, +) } }
    /// The search by hash also finds what lies in the trash
    var findsTrashed: Bool { get { lock.withLock { _findsTrashed } } set { lock.withLock { _findsTrashed = newValue } } }

    func start() throws {
        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        let l = try NWListener(using: p, on: NWEndpoint.Port(rawValue: Self.port)!)
        l.newConnectionHandler = { [weak self] c in
            guard let self else { return }
            c.start(queue: self.queue)
            self.receive(c, Data())
        }
        l.start(queue: queue)
        listener = l
    }

    // MARK: What tests ask and change

    var files: [File] { lock.withLock { all.values.sorted { $0.id < $1.id } } }
    func file(_ id: Int64) -> File? { lock.withLock { all[id] } }
    func change(_ id: Int64, _ f: (inout File) -> Void) { lock.withLock { if var x = all[id] { f(&x); all[id] = x } } }
    /// Deleted for good, as after emptying the trash
    func purge(_ id: Int64) { lock.withLock { all[id] = nil } }
    @discardableResult
    func add(_ name: String, _ data: Data, mime: String, in parent: Int64?, folder: Bool = false, modified: Int64? = nil, workspace: Int64 = 0) -> File {
        lock.withLock {
            next += 1
            let f = File(id: next, name: name, parent: parent, folder: folder, data: data, mime: mime,
                         modified: modified ?? Int64(Date().timeIntervalSince1970 * 1000), workspace: workspace)
            all[f.id] = f
            return f
        }
    }

    // MARK: HTTP

    private func receive(_ c: NWConnection, _ so: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] d, _, end, error in
            guard let self else { return }
            var got = so
            if let d { got.append(d) }
            if let split = got.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: got[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
                var length = 0, type = "", range = ""
                for l in head.dropFirst() {
                    let kv = l.split(separator: ":", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                    guard kv.count == 2 else { continue }
                    if kv[0].lowercased() == "content-length" { length = Int(kv[1]) ?? 0 }
                    if kv[0].lowercased() == "content-type" { type = kv[1] }
                    if kv[0].lowercased() == "range" { range = kv[1] }
                }
                let body = got[split.upperBound...]
                if body.count >= length {
                    let first = head[0].split(separator: " ").map(String.init)
                    if first.count > 1 { self.lock.withLock { self._asked[first[1], default: 0] += 1 } }
                    if first.count > 1, !range.isEmpty, range != "bytes=0-1" { self.lock.withLock { self._asked["piece of \(first[1].split(separator: "/").last ?? "")", default: 0] += 1 } }
                    if let s = self.silent, first.count > 1, first[1].contains(s) { self.note("\(first[1]) → no answer"); self.drain(c); return }
                    var more = "", (status, data) = first.count > 1 ? self.answer(first[0], first[1], type, Data(body.prefix(length))) : (400, Data())
                    // the first bytes of a file, with its checksum
                    if let part = self.tagged, status == 200, range == "bytes=0-1", first[1].contains("file-entries/download/"), data.count > 1 {
                        var sum = StoredSum(part: part); sum.add(data)
                        more = "ETag: \"\(sum.tag())\"\r\nContent-Range: bytes 0-1/\(data.count)\r\n"
                        status = 206; data = data.prefix(2)
                    }
                    let h = "HTTP/1.1 \(status) X\r\n\(more)Content-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
                    self.note("\(first.prefix(2).joined(separator: " ")) \(length) → \(status)")
                    // the connection ends when the client has read the answer and closed its side
                    c.send(content: Data(h.utf8) + data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] e in
                        if let e { self?.note("not sent: \(e)") }
                        self?.drain(c)
                    })
                    return
                }
            }
            if end || error != nil { self.note("ended after \(got.count) bytes \(error.map { "\($0)" } ?? "")"); c.cancel() } else { self.receive(c, got) }
        }
    }

    private func drain(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] _, _, end, error in
            if end || error != nil { c.cancel() } else { self?.drain(c) }
        }
    }

    /// The last calls, for the log of a failed test
    private var _calls: [String] = []
    var calls: [String] { lock.withLock { _calls } }
    private func note(_ s: String) { lock.withLock { _calls = Array((_calls + [s]).suffix(12)) } }

    private func answer(_ method: String, _ target: String, _ type: String, _ body: Data) -> (Int, Data) {
        guard let u = URLComponents(string: target) else { return (400, Data()) }
        let path = u.path.replacingOccurrences(of: "/api/v1/", with: "")
        var q: [String: String] = [:]
        for i in u.queryItems ?? [] { q[i.name] = i.value ?? "" }
        let b = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] ?? [:]
        func ok(_ j: Any) -> (Int, Data) { (200, (try? JSONSerialization.data(withJSONObject: j)) ?? Data()) }
        let missing = (404, Data("{\"message\":\"not found\"}".utf8))
        if let r = refuse, r.isEmpty || path.contains(r) { return (403, Data("{\"message\":\"refused by the test\"}".utf8)) }
        let ids = (b["entryIds"] as? [Any] ?? []).compactMap { ($0 as? NSNumber)?.int64Value }
        let parts = path.split(separator: "/").map(String.init)

        if parts.last == "verify-integrity", let id = parts.dropLast().last.flatMap({ Int64($0) }), tooLarge.contains(id) { return (504, Data()) }

        switch (method, path) {
        case ("GET", "users/me"): return ok(["user": ["id": 1, "email": "test@example.invalid"]])
        case ("GET", "drive/file-entries"):
            let list = files.filter { f in
                if String(f.workspace) != q["workspaceId"] ?? "0" { return false }
                if q["deletedOnly"] == "true" { return f.trashed && !f.folder }
                if f.trashed { return false }
                if let k = q["folderId"] { guard let p = f.parent, "f\(p)" == k else { return false } } else if f.parent != nil { return false }
                if q["type"] == "folder", !f.folder { return false }
                if let n = q["query"], !f.name.contains(n) { return false }
                return true
            }
            return ok(["data": list.map(\.json), "last_page": 1])
        case ("POST", "folders"):
            let f = add(b["name"] as? String ?? "", Data(), mime: "", in: (b["parentId"] as? NSNumber)?.int64Value, folder: true, workspace: (b["workspaceId"] as? NSNumber)?.int64Value ?? 0)
            return ok(["folder": f.json])
        case ("POST", "file-entries/hash/check"):
            let sha = b["fileHash"] as? String, trash = findsTrashed, space = (b["workspaceId"] as? NSNumber)?.int64Value ?? 0
            guard let f = files.first(where: { !$0.folder && $0.sha == sha && $0.workspace == space && (trash || !$0.trashed) }) else { return ok(["exists": false]) }
            return ok(["exists": true, "entry": f.json])
        case ("POST", "file-entries/delete"):
            for id in ids { if b["deleteForever"] as? Bool == true { purge(id) } else { change(id) { $0.trashed = true } } }
            return ok(["status": "success"])
        case ("POST", "file-entries/restore"):
            for id in ids { change(id) { $0.trashed = false } }
            return ok(["status": "success"])
        case ("POST", "uploads"):
            guard let f = upload(type, body) else { return (422, Data("{\"message\":\"bad upload\"}".utf8)) }
            return ok(["fileEntry": f.json])
        default: break
        }
        if parts.count == 3, parts[0] == "file-entries", parts[1] == "download" {
            guard let f = files.first(where: { $0.key == parts[2] }) else { return missing }
            return (200, f.data)
        }
        if parts.count == 3, parts[0] == "file-entries", let id = Int64(parts[1]) {
            guard let f = file(id) else { return missing }
            switch parts[2] {
            case "model": return ok(["fileEntry": f.json])
            case "metadata": return ok(["status": "success"])
            case "verify-integrity": return ok(["verified": f.sha == b["sha256"] as? String, "serverHash": f.sha])
            default: break
            }
        }
        return missing
    }

    /// The parts of a multipart form: text fields and one file
    private func upload(_ type: String, _ body: Data) -> File? {
        guard let boundary = type.components(separatedBy: "boundary=").last, !boundary.isEmpty else { return nil }
        let mark = Data("--\(boundary)".utf8), gap = Data("\r\n\r\n".utf8)
        var fields: [String: String] = [:], file: (name: String, mime: String, data: Data)?
        var at = body.startIndex
        while let a = body.range(of: mark, in: at..<body.endIndex), let b = body.range(of: mark, in: a.upperBound..<body.endIndex) {
            at = b.lowerBound
            guard let g = body.range(of: gap, in: a.upperBound..<b.lowerBound), g.upperBound <= b.lowerBound - 2 else { continue }
            let head = String(decoding: body[a.upperBound..<g.lowerBound], as: UTF8.self)
            let content = Data(body[g.upperBound..<(b.lowerBound - 2)])
            func value(_ k: String) -> String? { head.components(separatedBy: "\(k)=\"").dropFirst().first?.components(separatedBy: "\"").first }
            if let name = value("filename") {
                file = (name, head.components(separatedBy: "Content-Type: ").last?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "", content)
            } else if let k = value("name") { fields[k] = String(decoding: content, as: UTF8.self) }
        }
        guard let file else { return nil }
        return add(file.name, file.data, mime: file.mime, in: fields["parentId"].flatMap { Int64($0) }, modified: fields["lastModified"].flatMap { Int64($0) },
                   workspace: fields["workspaceId"].flatMap { Int64($0) } ?? 0)
    }
}
#endif
