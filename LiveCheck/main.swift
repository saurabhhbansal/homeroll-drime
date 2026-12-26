import Foundation
import CryptoKit
import AppKit
import AVFoundation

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

final class TransferProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var seen = false
    func observe(_ value: Double) {
        if value > 0 && value <= 1 { lock.withLock { seen = true } }
    }
    var reported: Bool { lock.withLock { seen } }
}

var created: [Int64] = []
do {
    do {
        let me = try await api.me()
        check("account", me.id > 0)
        let u = try await api.usage()
        check("space usage", u.used >= 0 && u.total > 0)
        check("the available space is the size of the plan", u.available % (1 << 30) == 0)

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

        // ---- read-only: other workspaces (a backup folder can be in one) ----
        do {
            let spaces = try await api.myWorkspaces()
            print("INFO workspaces besides the personal one: \(spaces.count)")
            for (n, w) in spaces.prefix(3).enumerated() {
                let top = try await api.children(of: nil, workspace: w.id)
                check("workspace \(n + 1) lists its top", top.allSatisfy { $0.workspaceId == w.id }, "\(top.count) entries, \(top.filter(\.isFolder).count) folders")
                if let f = top.first(where: \.isFolder) {
                    let e = try await api.entry(f.id, workspace: w.id)
                    check("workspace \(n + 1) folder by ID", e.isFolder && e.workspaceId == w.id)
                    _ = try await api.children(of: f)
                    check("workspace \(n + 1) folder opened", true)
                }
                api.workspaces = [w.id, 0]
                let none = try await api.existing(sha256: sha(Data("no such file \(Date())".utf8)))
                check("workspace \(n + 1) search by content", none == nil)
                api.workspaces = [0]
            }
        } catch { check("workspaces", false, "\(error)".prefix(80).description) }

        // ---- write test in a temporary folder ----
        let folder = try await api.createFolder("HomeRoll Drime live check \(Int(Date().timeIntervalSince1970))", in: nil)
        check("create temp folder", folder.isFolder)
        created = [folder.id]
        let tmp = FileManager.default.temporaryDirectory
        // Use a decodable and unique photo so the test also exercises the private album preview.
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 240, pixelsHigh: 180,
                                           bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false,
                                           isPlanar: false, colorSpaceName: .deviceRGB,
                                           bytesPerRow: 0, bitsPerPixel: 0), let pixels = bitmap.bitmapData else {
            throw DrimeError.invalidResponse
        }
        arc4random_buf(pixels, bitmap.bytesPerRow * bitmap.pixelsHigh)
        guard let small = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.75]) else {
            throw DrimeError.invalidResponse
        }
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

        let big = Data((0..<(18 * 1024 * 1024 + 123)).map { _ in UInt8.random(in: 0...255) })
        let bf = tmp.appendingPathComponent("big.mov"); try big.write(to: bf)
        let bu = DrimeAPI.Upload(file: bf, name: "IMG_0002.MOV", size: Int64(big.count), mime: "video/quicktime",
                                 parentID: folder.id, sha256: sha(big), lastModified: taken)
        let me2 = try await api.multipartUpload(bu) { _ in }
        created.append(me2.id)
        check("multipart upload", me2.parentId == folder.id && me2.name == "IMG_0002.MOV")
        check("multipart verify-integrity", try await api.verify(me2.id, sha256: sha(big)))
        check("entry says its SHA-256", try await api.entry(me2.id).fileHash == sha(big))
        let readBack = ReadBack(me2.hash, size: Int64(big.count))
        let readSHA = try await api.readBack(readBack) { _ in }
        check("multipart read back in pieces", readSHA == sha(big) && readBack.done == Int64(big.count), "\(readBack.done / 1_000_000) MB")
        // the storage's own checksum, made here from the same bytes
        let stored = try await api.storedTag(me2.hash)
        check("the storage has a checksum of the parts", stored.map { $0.tag.contains("-") && $0.size == Int64(big.count) } ?? false)
        var parts = StoredSum(part: StoredSum.ownPart(Int64(big.count)))
        for a in stride(from: 0, to: big.count, by: 3_000_001) { parts.add(big[a..<min(big.count, a + 3_000_001)]) }
        check("it is the one made here", parts.tag() == stored?.tag)
        let single = try await api.storedTag(e.hash)
        print("INFO a small file: checksum present \(single != nil), of parts \(single?.tag.contains("-") ?? false), plain MD5 \(single?.tag == Insecure.MD5.hash(data: small).map { String(format: "%02x", $0) }.joined())")
        let small1 = StoredSums(StoredSum.parts(single?.tag ?? "", size: Int64(small.count)))
        small1.add(small)
        check("a small file's checksum is the one made here", small1.tags() == [single?.tag ?? "none"])
        var large = 0, tagged = 0, whole = 0, known = 0, forms: [String: Int] = [:]
        for v in files.map(\.0).filter({ ($0.fileSize ?? 0) >= 1_000_000_000 }).sorted(by: { ($0.fileSize ?? 0) > ($1.fileSize ?? 0) }).prefix(12) {
            large += 1
            guard let t = try? await api.storedTag(v.hash), let size = v.fileSize else { continue }
            tagged += 1; whole += t.size == size ? 1 : 0
            let p = StoredSum.parts(t.tag, size: size)
            known += p.isEmpty ? 0 : 1
            forms[p.isEmpty ? "unknown" : p == [0] ? "one piece" : "parts of " + p.map { $0 % (1 << 20) == 0 ? "\($0 >> 20) MiB" : "\($0 / 1_000_000) MB" }.joined(separator: "/"), default: 0] += 1
        }
        print("INFO files of 1 GB and more looked at: \(large), with a checksum \(tagged), size as listed \(whole), of a known form \(known): " + forms.map { "\($0.key) = \($0.value)" }.sorted().joined(separator: "; "))
        // one real video, all of it: read and compared like the original on an iPhone
        if let v = files.map(\.0).filter({ (1_000_000_000...2_000_000_000).contains($0.fileSize ?? 0) }).min(by: { ($0.fileSize ?? 0) < ($1.fileSize ?? 0) }),
           let size = v.fileSize, let t = try await api.storedTag(v.hash) {
            let sums = StoredSums(StoredSum.parts(t.tag, size: size)), began = Date()
            var at: Int64 = 0
            let request = try await api.pieceRequest(v.hash)
            while at < size {
                let starts = (0..<8).map { at + Int64($0) * (16 << 20) }.filter { $0 < size }
                let got = try await withThrowingTaskGroup(of: (Int64, Data).self) { g in
                    for a in starts {
                        g.addTask {
                            var r = request
                            r.setValue("bytes=\(a)-\(min(size, a + (16 << 20)) - 1)", forHTTPHeaderField: "Range")
                            return (a, try await URLSession.shared.data(for: r).0)
                        }
                    }
                    var all: [Int64: Data] = [:]
                    for try await (a, d) in g { all[a] = d }
                    return all
                }
                for a in starts { sums.add(got[a]!); at += Int64(got[a]!.count) }
            }
            check("a real video of more than 1 GB has the checksum made here", at == size && sums.tags().contains(t.tag), "\(Int(Date().timeIntervalSince(began))) s")
        }
        // what a background upload does with "Sign in with Drime": bare file to the storage, entry made afterwards
        let third = Data((0..<200_000).map { _ in UInt8.random(in: 0...255) })
        let tf = tmp.appendingPathComponent("third.jpg"); try third.write(to: tf)
        let (put, ref) = try await api.presignedUpload(DrimeAPI.Upload(file: tf, name: "IMG_0003.JPG", size: Int64(third.count), mime: "image/jpeg",
                                                                       parentID: folder.id, sha256: sha(third), lastModified: taken))
        check("storage address carries no token", put.value(forHTTPHeaderField: "Authorization") == nil)
        let (_, putAnswer) = try await URLSession.shared.upload(for: put, fromFile: tf)
        let putStatus = (putAnswer as? HTTPURLResponse)?.statusCode ?? 0
        check("upload to the storage", (200..<300).contains(putStatus), "HTTP \(putStatus)")
        let e3 = try await api.register(ref, size: Int64(third.count), sha256: sha(third))
        created.append(e3.id)
        check("registered in its folder", e3.parentId == folder.id && e3.name == "IMG_0003.JPG")
        check("registered file verify-integrity", try await api.verify(e3.id, sha256: sha(third)))
        let progress = TransferProbe()
        let download = tmp.appendingPathComponent("download.mov")
        try await api.download(me2.hash, to: download) { progress.observe($0) }
        check("multipart download matches", try Data(contentsOf: download) == big)
        check("share download reports progress", progress.reported)

        // A freed video plays by streaming the original from Drime, exactly as the viewer asks for it.
        let movie = URL(fileURLWithPath: "scripts/fixtures/portrait.mp4")
        if let clip = try? Data(contentsOf: movie) {
            let cu = DrimeAPI.Upload(file: movie, name: "IMG_0003.MP4", size: Int64(clip.count), mime: "video/mp4",
                                     parentID: folder.id, sha256: sha(clip), lastModified: taken)
            let (cd, cr) = try await URLSession.shared.upload(for: try api.directUploadRequest(cu, body: body), fromFile: body)
            let ce = try DrimeAPI.uploadResult(cd, cr)
            created.append(ce.id)
            guard let (url, headers) = api.streamURL(ce.hash) else { throw DrimeError.invalidResponse }
            var probe = URLRequest(url: url)
            for (k, v) in headers { probe.setValue(v, forHTTPHeaderField: k) }
            probe.setValue("bytes=0-1", forHTTPHeaderField: "Range")
            let (pd, pr) = try await URLSession.shared.data(for: probe)
            let h = pr as? HTTPURLResponse
            print("INFO stream range: status \(h?.statusCode ?? 0), bytes \(pd.count), accept-ranges \(h?.value(forHTTPHeaderField: "Accept-Ranges") ?? "none"), "
                  + "type \(h?.value(forHTTPHeaderField: "Content-Type") ?? "none"), redirected \(h?.url?.host != url.host)")
            check("stream honours byte ranges", h?.statusCode == 206 && pd.count == 2)
            func why(_ e: Error?) -> String {
                guard let ns = e as NSError? else { return "none" }
                let u = ns.userInfo[NSUnderlyingErrorKey] as? NSError
                return "\(ns.domain) \(ns.code)" + (u.map { ", under \($0.domain) \($0.code)" } ?? "")
            }
            let bare = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
            print("INFO stream without a named container playable: \((try? await bare.load(.isPlayable)) ?? false)")
            guard let av = api.streamAsset(ce.hash, filename: "IMG_0003.MP4") else { throw DrimeError.invalidResponse }
            let playable = (try? await av.load(.isPlayable)) ?? false
            let seconds = (try? await av.load(.duration).seconds) ?? 0
            check("streamed video is playable", playable, String(format: "%.1f s", seconds))
            let gen = AVAssetImageGenerator(asset: av)
            gen.appliesPreferredTrackTransform = true
            let frame = try? await gen.image(at: CMTime(seconds: 1, preferredTimescale: 600)).image
            check("streamed video decodes a frame", frame != nil)
            let item = AVPlayerItem(asset: av)
            let player = AVPlayer(playerItem: item)
            player.isMuted = true
            player.play()
            for _ in 0..<60 where player.currentTime().seconds < 1 && item.status != .failed {
                try await Task.sleep(for: .milliseconds(250))
            }
            check("streamed video advances in a player", player.currentTime().seconds >= 1,
                  "status \(item.status.rawValue), at \(String(format: "%.1f", player.currentTime().seconds)) s, error \(why(item.error))")
            player.pause()
        } else {
            check("video fixture present", false)
        }

        // Restore only the exact synthetic upload created in this run. No other trash entry is touched.
        guard e.parentId == folder.id, back == small else { throw DrimeError.invalidResponse }
        try await api.trash([e.id])
        let trash = try await api.trashedMedia()
        guard let deleted = trash.first(where: { $0.id == e.id }) else {
            check("temporary photo in Trash", false)
            throw DrimeError.invalidResponse
        }
        check("Trash excludes active video", !trash.contains { $0.id == me2.id })
        let preview = try? await api.data(deleted.hash)
        let image = preview.flatMap { NSBitmapImageRep(data: $0) }
        let thumbnail = if let path = deleted.thumbnailURL { try? await api.thumbnail(path) } else { nil as Data? }
        let thumbnailWorks = thumbnail.flatMap { NSBitmapImageRep(data: $0) } != nil
        print("INFO Trash image available: \(image != nil), thumbnail available: \(thumbnailWorks)")
        check("decodable Trash preview", (image != nil && preview == small) || thumbnailWorks)
        try await api.restoreFromTrash(deleted)
        let restored = try await api.children(of: folder)
        check("restored to original folder", restored.contains { $0.id == e.id })
        check("restored bytes match", try await api.data(e.hash) == small)

        let sub = try await api.folder(named: "2026", in: folder)
        let sub2 = try await api.folder(named: "2026", in: folder)
        check("folder find-or-create is stable", sub.id == sub2.id)
        // ---- shared albums: listing (read-only) and server-side copies (temporary folder). Nobody is invited here. ----
        do {
            let withMe = try await api.foldersSharedWithMe()
            check("folders shared with me can be listed", !withMe.contains { $0.entry.id == folder.id },
                  "\(withMe.count) folders; reply names people: \(withMe.contains { $0.users != nil }), permissions: \(withMe.contains { $0.permissions != nil })")
        } catch { check("folders shared with me can be listed", false, "\(error)") }
        let detail = try await api.sharedFolder(folder.id)
        print("INFO folder details name people: \(detail.users != nil), owner marked: \(detail.users?.contains { $0.owns == true } ?? false), permissions: \(detail.permissions != nil)")
        let copies = try await api.duplicate([e.id], into: sub.id)
        let inSub = try await api.children(of: sub)
        check("server-side copy lands in the chosen folder", copies.count == 1 && copies[0].id != e.id && inSub.map(\.id) == copies.map(\.id))
        check("original stays after the copy", try await api.children(of: folder).contains { $0.id == e.id && $0.name == "IMG_0001.JPG" })
        if let c = inSub.first {
            check("copy has the same bytes", try await api.data(c.hash) == small)
            print("INFO copy keeps file_hash: \(c.fileHash == sha(small)), captured_at: \(c.capturedAt != nil), modified time: \(c.clientLastModified == taken), thumbnail: \(c.thumbnailURL != nil)")
            try await api.rename(c.id, to: "IMG_0004.JPG")
            check("rename", try await api.entry(c.id).name == "IMG_0004.JPG")
        }
        // ---- an album of copies and its public link, with synthetic files; the link is gone again at the end ----
        let album = try await api.createFolder("Album", in: folder)
        created.append(album.id)
        let sources = [e, me2, e3]
        let many = try await api.duplicate(sources.map(\.id), into: album.id)
        let inAlbum = try await api.children(of: album)
        check("several copies at once, in the order asked", many.count == 3 && many.map(\.fileSize) == sources.map(\.fileSize)
              && many.allSatisfy { $0.parentId == album.id } && Set(inAlbum.map(\.id)) == Set(many.map(\.id)))
        check("no link before", try await api.link(of: album.id) == nil)
        let link = try await api.setLink(of: album.id, exists: false, password: nil, expires: nil, download: true)
        if let u = link.url {
            let (_, page) = try await URLSession.shared.data(from: u)
            check("the link opens without signing in", (page as? HTTPURLResponse)?.statusCode == 200)
        } else { check("the link opens without signing in", false) }
        let until = Date().addingTimeInterval(3 * 86_400)
        _ = try await api.setLink(of: album.id, exists: true, password: UUID().uuidString, expires: until, download: false)
        let strict = try await api.link(of: album.id)
        check("link changed, same address", strict?.hash == link.hash && strict?.download == false && abs((strict?.expires ?? .distantPast).timeIntervalSince(until)) < 120)
        print("INFO Drime says that a link has a password: \(strict?.locked.map { "\($0)" } ?? "not told")")
        _ = try await api.setLink(of: album.id, exists: true, password: nil, expires: nil, download: true)
        let open = try await api.link(of: album.id)
        check("link opened up again", open?.hash == link.hash && open?.download == true && open?.expires == nil && open?.locked != true)
        try await api.removeLink(of: album.id)
        check("link removed", try await api.link(of: album.id) == nil)
        // ---- pieces of a file, as the viewer loads a video ----
        do {
            var r = try await api.pieceRequest(me2.hash)
            r.setValue("bytes=1000-1999", forHTTPHeaderField: "Range")
            let (d, a) = try await URLSession.shared.data(for: r)
            check("a piece of a file", (a as? HTTPURLResponse)?.statusCode == 206 && d == big[1000..<2000])
        }

        // ---- the app's own replaced lists: only a file of this run, in the temporary folder ----
        do {
            func put(_ name: String, _ d: Data) async throws -> DrimeEntry {
                let f = tmp.appendingPathComponent("own-list"), b = tmp.appendingPathComponent("own-body"); try d.write(to: f)
                let u = DrimeAPI.Upload(file: f, name: name, size: Int64(d.count), mime: "application/octet-stream", parentID: folder.id, sha256: sha(d), lastModified: taken)
                let (a, r) = try await URLSession.shared.upload(for: try api.directUploadRequest(u, body: b), fromFile: b)
                return try DrimeAPI.uploadResult(a, r)
            }
            func status(_ e: DrimeEntry) async throws -> Int {
                (try await URLSession.shared.data(for: try api.downloadRequest(e.hash)).1 as? HTTPURLResponse)?.statusCode ?? 0
            }
            let old = try await put("agent-results-v1.json", Data(UUID().uuidString.utf8)), new = try await put("agent-results-v1.json", Data(UUID().uuidString.utf8))
            created += [old.id, new.id]
            print("INFO name on a clash: \(new.name == old.name ? "the same" : new.name.replacingOccurrences(of: "agent-results-v1", with: "…"))")
            try await api.eraseReplaced([old], in: folder)
            let left = try await api.children(of: folder).map(\.id)
            check("a replaced list is gone, the new one stays", !left.contains(old.id) && left.contains(new.id))
            let inTrash = try await api.trashedMedia(all: true).contains { $0.id == old.id }
            check("it is not in the trash either", !inTrash)
            var known = true
            do { _ = try await api.entry(old.id) } catch DrimeError.http(404, _) { known = false }
            check("Drime does not know it any more", !known)
            // Drime's own storage: the app can only say so (docs/mcp-format.md, 10.2)
            print("INFO the old address answers with \(try await status(old)) after deleting for good")
            let stays = try await status(new)
            check("the new one can", stays == 200)
            // a file that lies elsewhere only goes to the trash
            try await api.eraseReplaced([new], in: album)
            print("INFO in the trash a file answers with \(try await status(new))")
            created.removeAll { $0 == old.id || $0 == new.id }
        }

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
