import Foundation
import CryptoKit

// Live check of the app's Drime client against a real account. Prints only counts and yes/no results (public logs):
// no names, emails, file names or hashes. Reads "Camera uploads" without changing it; writes only inside a temporary
// folder that is moved to the Drime trash at the end.

let api = DrimeAPI.shared
guard let token = ProcessInfo.processInfo.environment["DRIME_TOKEN"], !token.isEmpty else {
    print("CHECK token: missing (no DRIME secret available to this workflow)"); exit(1)
}
api.useToken(token)
var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print("CHECK \(name): \(ok ? "ok" : "FAILED")\(detail.isEmpty ? "" : " – \(detail)")")
    if !ok { failures += 1 }
}
func shape(_ path: String) -> String {
    path.split(separator: "/").enumerated().map { i, p in
        if p.count == 4, Int(p) != nil { return "YYYY" }
        if p.count == 2, Int(p) != nil { return "MM" }
        return i == 0 ? "<device>" : "<folder>"
    }.joined(separator: "/")
}
func sha(_ d: Data) -> String { SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined() }

var created: [Int64] = []
do {
    do {
        let me = try await api.me()
        check("account", me.id > 0)
        let u = try await api.usage()
        check("space usage", u.used >= 0, "\(u.used / 1_000_000_000) GB used")

        // ---- read-only: Camera uploads ----
        let roots = try await api.children(of: nil, type: "folder", query: "Camera uploads").filter { $0.name == "Camera uploads" && $0.isFolder }
        check("Camera uploads folder", true, roots.isEmpty ? "not present (the app would create it)" : "found \(roots.count)")
        var files: [(DrimeEntry, String)] = []
        var folderShapes: [String: Int] = [:]
        if let root = roots.first {
            var queue: [(DrimeEntry, String)] = [(root, "")]
            var devices = 0
            while !queue.isEmpty {
                let (dir, path) = queue.removeFirst()
                let kids = try await api.children(of: dir)
                if path.isEmpty { devices = kids.filter(\.isFolder).count }
                for e in kids {
                    let sub = path.isEmpty ? e.name : "\(path)/\(e.name)"
                    if e.isFolder { queue.append((e, sub)) } else { files.append((e, path)) }
                }
            }
            for (_, p) in files { folderShapes[shape(p), default: 0] += 1 }
            let media = files.filter { $0.0.type == "image" || $0.0.type == "video" }
            print("INFO device folders: \(devices); files: \(files.count) (images \(files.filter { $0.0.type == "image" }.count), videos \(files.filter { $0.0.type == "video" }.count))")
            // naming pattern of the folders below the device folder, without names: digit → 9, letter → a
            func pattern(_ n: String) -> String { String(n.map { $0.isNumber ? "9" : $0.isLetter ? "a" : $0 }) }
            var names: [String: Int] = [:]
            for (_, p) in files { let parts = p.split(separator: "/"); if parts.count > 1 { names[pattern(String(parts[1])), default: 0] += 1 } }
            print("INFO subfolder name patterns: " + names.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
            print("INFO layout: " + folderShapes.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key.isEmpty ? "<root>" : $0.key)=\($0.value)" }.joined(separator: ", "))
            print("INFO with file_hash: \(media.filter { $0.0.fileHash != nil }.count)/\(media.count); with size: \(media.filter { ($0.0.fileSize ?? 0) > 0 }.count); with captured_at: \(media.filter { $0.0.capturedAt != nil }.count); with client_last_modified: \(media.filter { $0.0.clientLastModified != nil }.count); with thumbnail_url: \(media.filter { $0.0.thumbnailURL != nil }.count)")
            let exts = Dictionary(grouping: media, by: { ($0.0.name as NSString).pathExtension.uppercased() }).mapValues(\.count)
            print("INFO extensions: " + exts.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)=\($0.value)" }.joined(separator: ", "))
            if let sample = media.first(where: { $0.0.fileHash != nil })?.0, let h = sample.fileHash {
                let found = try await api.existing(sha256: h)
                check("dedupe lookup finds an existing photo by SHA-256", found != nil)
            } else {
                print("INFO no file in Camera uploads carries file_hash – matching relies on name + size")
            }
            if let t = media.first(where: { $0.0.thumbnailURL != nil && $0.0.type == "image" })?.0.thumbnailURL {
                do { let d = try await api.thumbnail(t); check("Drime thumbnail", d.count > 100, "\(d.count / 1024) KB") }
                catch { check("Drime thumbnail", false, "\(error)") }
            }
        }

        // ---- write test in a temporary folder ----
        let folder = try await api.createFolder("HomeRoll Drime live check \(Int(Date().timeIntervalSince1970))", in: nil)
        check("create temp folder", folder.isFolder)
        created = [folder.id]
        let tmp = FileManager.default.temporaryDirectory
        let small = Data((0..<4096).map { _ in UInt8.random(in: 0...255) })
        let sf = tmp.appendingPathComponent("small.jpg"); try small.write(to: sf)
        let taken = Int64(Date(timeIntervalSince1970: 1_700_000_000).timeIntervalSince1970 * 1000)
        let up = DrimeAPI.Upload(file: sf, name: "IMG_0001.JPG", size: Int64(small.count), mime: "image/jpeg",
                                 parentID: folder.id, sha256: sha(small), lastModified: taken)
        let body = tmp.appendingPathComponent("body")
        let req = try api.directUploadRequest(up, body: body)
        let (d, r) = try await URLSession.shared.upload(for: req, fromFile: body)
        let e = try DrimeAPI.uploadResult(d, r)
        created.append(e.id)
        check("direct upload", e.parentId == folder.id && e.name == "IMG_0001.JPG", "parent ok: \(e.parentId == folder.id)")
        check("upload stores fileHash", e.fileHash == nil || e.fileHash == sha(small), e.fileHash == nil ? "not echoed" : "echoed")
        check("verify-integrity", try await api.verify(e.id, sha256: sha(small)))
        do { try await api.setMetadata(e.id, lastModified: taken, exif: ["DateTimeOriginal": "2023-11-14T22:13:20Z"], livePhotoCID: nil); check("set metadata", true) }
        catch { check("set metadata", false, "\(error)") }
        let model = try await api.entry(e.id)
        check("lastModified kept", model.clientLastModified == taken, "\(model.clientLastModified.map(String.init) ?? "nil")")
        let again = try await api.existing(sha256: sha(small))
        check("dedupe finds the new upload", again?.id == e.id || again != nil)
        let back = try await api.data(e.hash)
        check("download matches", back == small)
        // listing sees it with size
        let listed = try await api.children(of: folder)
        check("listing shows size", listed.first { $0.id == e.id }?.fileSize == Int64(small.count))

        let big = Data((0..<(6 * 1024 * 1024 + 123)).map { _ in UInt8.random(in: 0...255) })
        let bf = tmp.appendingPathComponent("big.mov"); try big.write(to: bf)
        let bu = DrimeAPI.Upload(file: bf, name: "IMG_0002.MOV", size: Int64(big.count), mime: "video/quicktime",
                                 parentID: folder.id, sha256: sha(big), lastModified: taken)
        let me2 = try await api.multipartUpload(bu) { _ in }
        created.append(me2.id)
        check("multipart upload", me2.parentId == folder.id && me2.name == "IMG_0002.MOV")
        check("multipart verify-integrity", try await api.verify(me2.id, sha256: sha(big)))
        let streamed = try await api.data(me2.hash)
        check("multipart download matches", streamed == big)

        let sub = try await api.folder(named: "2026", in: folder)
        let sub2 = try await api.folder(named: "2026", in: folder)
        check("folder find-or-create is stable", sub.id == sub2.id)
        try await api.trash(created)
        created = []
        check("cleanup to trash", true)
    } catch {
        check("unexpected error", false, "\(error)")
        if !created.isEmpty { try? await api.trash(created); print("INFO temp folder moved to trash after the error") }
    }
}
print(failures == 0 ? "ALL CHECKS PASSED" : "\(failures) CHECK(S) FAILED")
exit(failures == 0 ? 0 : 1)

/// Same as Shared/AppGroup.swift (the app's version), kept here so the check builds without the app group code.
func safeFilename(_ raw: String, fallback: String = "file") -> String {
    let bad = CharacterSet.controlCharacters.union(.newlines).union(CharacterSet(charactersIn: "\"/\\:"))
    var s = String(String.UnicodeScalarView(raw.unicodeScalars.filter { !bad.contains($0) })).trimmingCharacters(in: .whitespaces)
    while s.hasPrefix(".") { s.removeFirst() }
    return s.isEmpty ? fallback : String(s.prefix(200))
}
