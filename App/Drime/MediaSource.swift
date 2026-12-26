import Foundation
import Darwin
import Photos
import AVFoundation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Pixels and files for any library item, wherever it lives: PhotoKit on the iPhone, the saved preview of a freed
/// item, or Drime. Thread-safe; the catalog hands over a snapshot after each build so lookups never wait on the UI.
final class MediaSource: @unchecked Sendable {
    static let shared = MediaSource()

    private let lock = NSLock()
    private var items: [String: CatalogItem] = [:]
    /// Downloaded Drime originals (sharing, editing, exporting, copying items not on this iPhone – viewing uses
    /// previews). A small, short-lived cache: at most `originalsLimit`, nothing older than `originalsMaxAge`.
    let originals: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("drime-originals")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    static let originalsLimit = 500 << 20
    static let originalsMaxAge: TimeInterval = 24 * 3600

    init() {
        // on launch and whenever the app goes to the background: drop old originals and leftover share files
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { [weak self] in self?.cleanUp(launch: true) }
        NotificationCenter.default.addObserver(forName: Notification.Name("UIApplicationDidEnterBackgroundNotification"),
                                               object: nil, queue: nil) { [weak self] _ in
            DispatchQueue.global(qos: .utility).async { self?.cleanUp(launch: false) }
        }
    }

    /// Temporary files of originals: the Drime originals cache, the files prepared for sharing (left by an earlier
    /// run: older than 10 min on launch, else an hour – an open share sheet keeps its files) and, on launch,
    /// copies of iPhone originals an earlier run wrote for the editor or an export.
    func cleanUp(launch: Bool) {
        trimOriginals()
        RemoteFile.trim()
        ShareService.removeStaleFiles(olderThan: launch ? 600 : 3600)
        guard launch else { return }
        let fm = FileManager.default, now = Date()
        for f in (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        where f.lastPathComponent.hasPrefix("original-") {
            let d = (try? f.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(d) > 600 { try? fm.removeItem(at: f) }
        }
    }

    /// IDs of items in iCloud Shared Albums (looked up like library items, but read-only and not in the library)
    private var sharedIDs = Set<String>()
    /// their PhotoKit objects by localIdentifier (a fetch by identifier only searches the library)
    private var sharedAssets = SharedAssets()

    func update(_ items: [String: CatalogItem], shared: [String: CatalogItem] = [:], sharedAssets: SharedAssets = SharedAssets()) {
        let all = shared.isEmpty ? items : items.merging(shared) { library, _ in library }
        let ids = Set(shared.keys.filter { items[$0] == nil })
        lock.withLock { self.items = all; self.sharedIDs = ids; self.sharedAssets = sharedAssets; self.early = [:] }
    }
    func item(_ id: String) -> CatalogItem? { lock.withLock { items[id] } }
    /// In an iCloud Shared Album: view-only, may need the network (Apple keeps only small copies on the iPhone).
    func isShared(_ id: String) -> Bool { lock.withLock { sharedIDs.contains(id) } }

    /// Size in pixels the screens ask for (thumbnail = grid tile, preview = full screen).
    static func pixels(_ size: ImmichClient.Size) -> CGFloat {
        switch size {
        case .thumbnail: 400
        case .preview: 1600
        case .fullsize, .original: 4096
        }
    }

    // MARK: PhotoKit

    func phAsset(_ id: String) -> PHAsset? {
        guard let item = item(id) else { return nil }
        if case .local(let lid) = item.source {
            if let a = lock.withLock({ sharedAssets.map[lid] }) { return a }
            return PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        }
        return nil
    }

    /// The compressed copy of a freed item in the Photos library (its small and large preview, offline video).
    func standInAsset(_ id: String) -> PHAsset? {
        guard let lid = item(id)?.standIn else { return nil }
        return PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
    }

    private func localVideo(_ a: PHAsset) async -> AVURLAsset? {
        let o = PHVideoRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = false
        return await PhotosAnswer<AVURLAsset>.to(quiet: 10) { w in
            let id = PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in w.give(av as? AVURLAsset) }
            return { PHImageManager.default().cancelImageRequest(id) }
        }
    }

    /// Always answers: with the picture, nil when the task is cancelled, or nil after a while. PhotoKit does not promise
    /// a callback for a cancelled request, nor for one that was under way when iOS suspended the app.
    private func request(_ a: PHAsset, edge: CGFloat, network: Bool) async -> UIImage? {
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = network
        o.isSynchronous = false
        let answer = OneAnswer()
        let manager = PHImageManager.default()
        let img: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
                guard answer.wait(c) else { return }
                let rid = manager.requestImage(for: a, targetSize: CGSize(width: edge, height: edge), contentMode: .aspectFill,
                                               options: o) { img, _ in answer.give(img) }
                answer.onCancel { manager.cancelImageRequest(rid) }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (network ? 60 : 10)) { answer.cancel() }
            }
        } onCancel: {
            answer.cancel()
        }
        // decode now, off the main thread, so the grid only has to draw
        return await img?.byPreparingForDisplay() ?? img
    }

    // MARK: Grid tiles (ImageLoader, MicroThumbs)

    /// PhotoKit objects of tiles seen lately. Looking one up is a round trip to the Photos database (milliseconds), so
    /// they are fetched many at a time and kept; the token tells when a photo changed since.
    private var known: [String: (asset: PHAsset, token: String)] = [:]
    /// Tiles shown at launch before the catalog is built: ID → localIdentifier (`LaunchSnapshot`)
    private var early: [String: String] = [:]
    func seed(_ lids: [String: String]) { lock.withLock { early = lids } }

    /// localIdentifier in Photos of the picture an item is drawn from: itself, or a freed item's compressed copy.
    private func photoID(_ id: String) -> (lid: String, token: String?)? {     // call with `lock` held
        guard let it = items[id] else { return early[id].map { ($0, nil) } }
        if case .local(let l) = it.source { return (l, it.token) }
        return it.standIn.map { ($0, nil) }
    }

    /// The PhotoKit objects behind these items, fetched together (items only in Drime are left out). Not on the main thread.
    func tileAssets(_ ids: [String]) -> [String: PHAsset] {
        var out: [String: PHAsset] = [:]
        var missing: [String: String] = [:]      // localIdentifier → ID
        lock.withLock {
            for id in ids {
                guard let p = photoID(id) else { continue }
                if let a = sharedAssets.map[p.lid] { out[id] = a }
                else if let k = known[p.lid], p.token == nil || p.token == k.token { out[id] = k.asset }
                else { missing[p.lid] = id }
            }
        }
        guard !missing.isEmpty else { return out }
        var fetched: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: Array(missing.keys), options: PhotoIndex.fetchOptions(hidden: true))
            .enumerateObjects { a, _, _ in fetched.append(a) }
        lock.withLock {
            if known.count > 12_000 { known.removeAll() }
            for a in fetched {
                let changed = a.modificationDate ?? a.creationDate ?? Date(timeIntervalSince1970: 0)
                known[a.localIdentifier] = (a, PhotoIndex.token(modified: changed.timeIntervalSince1970))
                if let id = missing[a.localIdentifier] { out[id] = a }
            }
        }
        return out
    }

    /// Edited a moment ago: look the photo up again.
    func forgetAsset(_ id: String) {
        lock.withLock { if let p = photoID(id) { known[p.lid] = nil } }
    }

    // MARK: Images

    func image(_ id: String, _ size: ImmichClient.Size) async -> UIImage? {
        var found = item(id)
        if found == nil { await PhotoIndex.shared.settled(); found = item(id) }   // tiles restored before the first build
        guard let it = found else { return nil }
        let edge = Self.pixels(size)
        switch it.source {
        case .local:
            guard let a = phAsset(id) else { return nil }
            // shared-album items: iOS keeps small copies only, the rest comes from iCloud
            return await request(a, edge: edge, network: size != .thumbnail || isShared(id))
        case .freed, .cloud:
            // freed: the compressed copy in Photos is the preview – no second copy in the app
            // (iCloud Photos may have offloaded it: then from iCloud when there is a connection)
            if let a = standInAsset(id) {
                if let img = await request(a, edge: edge, network: false) { return img }
                if await MainActor.run(body: { !Connectivity.shared.serverOffline }),
                   let img = await request(a, edge: edge, network: true) { return img }
            }
            let kind: OfflineStore.Kind = size == .thumbnail ? .thumbnail : .preview
            // ImageIO, decoded now at the size asked for (never a full-size decode for a screen-size image)
            if let d = OfflineStore.shared.data(kind, id), let img = Self.downscale(d, edge: edge) { return img }
            if size == .thumbnail, let d = OfflineStore.shared.data(.preview, id), let img = Self.downscale(d, edge: edge) {
                return img
            }
            guard let d = await remotePreview(it, edge: edge) else { return nil }
            if OfflineSync.enabledFlag || { if case .freed = it.source { return true }; return false }() {
                let optionalCopy: Bool
                if case .cloud = it.source { optionalCopy = true } else { optionalCopy = false }
                OfflineStore.shared.store(kind, id, d, optionalCopy: optionalCopy)
            }
            return Self.downscale(d, edge: edge)
        }
    }

    /// JPEG of a Drime item: Drime's own thumbnail when it is big enough, else the original scaled down.
    func remotePreview(_ it: CatalogItem, edge: CGFloat, batch: Bool = false) async -> Data? {
        if edge <= 400, case .cloud(let e) = it.source, let path = Ledger.cloudThumbnail(e),
           let d = try? await DrimeAPI.shared.thumbnail(path), UIImage(data: d) != nil { return d }
        if it.asset.isVideo {
            // Prefer the offline viewing copy. A short clip may have no frame at 0.3 s.
            guard let av = await playbackAsset(it.asset.id) else { return nil }
            let gen = AVAssetImageGenerator(asset: av)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: edge, height: edge)
            for time in [CMTime(seconds: 0.3, preferredTimescale: 600), .zero] {
                guard !Task.isCancelled else { return nil }
                if let cg = try? await gen.image(at: time).image,
                   let data = UIImage(cgImage: cg).jpegData(compressionQuality: 0.8) { return data }
            }
            return nil
        }
        // Bulk preview generation must not fill the separate originals cache or
        // repeatedly enumerate it. Each worker owns just one temporary download.
        var temporary: URL?
        defer { if let temporary { try? FileManager.default.removeItem(at: temporary) } }
        let file: URL
        if batch, case .cloud = it.source, let hash = it.entryHash, !hash.isEmpty, !hash.contains("/") {
            let ext = ((it.filename ?? "") as NSString).pathExtension
            let cached = originals.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")
            if Self.complete(cached, size: it.size) {
                file = cached
            } else {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)")
                temporary = tmp
                do { try await DrimeAPI.shared.download(hash, to: tmp) } catch { return nil }
                guard !Task.isCancelled, Self.complete(tmp, size: it.size) else { return nil }
                file = tmp
            }
        } else {
            guard let original = try? await originalFile(it.asset.id) else { return nil }
            file = original
        }
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary) else { return nil }
        if case .cloud = it.source, cg.height > 0 {
            let id = it.asset.id, r = Double(cg.width) / Double(cg.height)
            Task { @MainActor in Ledger.shared.updateExtra(id) { $0.ratio = r } }
        }
        return UIImage(cgImage: cg).jpegData(compressionQuality: 0.82)
    }

    static func downscale(_ d: Data, edge: CGFloat) -> UIImage? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }

    // MARK: Originals

    /// File with the original (or, `edited`, the current rendition) – for local items written from PhotoKit,
    /// for Drime items downloaded once and cached.
    func originalFile(_ id: String, edited: Bool = true) async throws -> URL {
        try await namedOriginal(id, edited: edited).url
    }

    /// Sharing needs the name and file from the same resource, without a separate EXIF lookup.
    func namedOriginal(_ id: String, edited: Bool, progress: (@Sendable (Double) -> Void)? = nil) async throws -> (url: URL, name: String, temporary: Bool) {
        guard let it = item(id) else { throw DrimeError.invalidResponse }
        switch it.source {
        case .local:
            guard let a = phAsset(id) else { throw DrimeError.invalidResponse }
            let res = PHAssetResource.assetResources(for: a)
            let video = a.mediaType == .video
            let want: [PHAssetResourceType] = edited
                ? (video ? [.fullSizeVideo, .video] : [.fullSizePhoto, .photo])
                : (video ? [.video] : [.photo])
            guard let r = want.lazy.compactMap({ t in res.first { $0.type == t } }).first else { throw DrimeError.invalidResponse }
            let ext = (r.originalFilename as NSString).pathExtension
            let f = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString).\(ext.isEmpty ? "bin" : ext)")
            try await Self.write(r, to: f, network: true, progress: progress)
            let name = res.first { $0.type == (video ? .video : .photo) }?.originalFilename ?? r.originalFilename
            return (f, name, true)
        case .freed(let localID):
            // The catalog's hash points to the current rendition, but its name and size describe the original.
            let (record, rendition) = await MainActor.run {
                let record = Ledger.shared.record(local: localID)
                return (record, record?.editedEntryID.flatMap { Ledger.shared.cloud[$0] })
            }
            guard let record, record.assetID == id else { throw DrimeError.invalidResponse }
            if edited, let hash = record.editedEntryHash {
                let file = try await cachedOriginal(hash, name: record.name, size: rendition?.size, progress: progress)
                // Keep the capture name, with the actual format of the edited resource (e.g. HEIC → JPEG).
                var ext = ((rendition?.name ?? "") as NSString).pathExtension
                if ext.isEmpty, it.asset.isImage, let src = CGImageSourceCreateWithURL(file as CFURL, nil),
                   let type = CGImageSourceGetType(src) {
                    ext = UTType(type as String)?.preferredFilenameExtension ?? ""
                }
                let stem = (record.name as NSString).deletingPathExtension
                return (file, ext.isEmpty ? record.name : "\(stem).\(ext)", false)
            }
            return (try await cachedOriginal(record.entryHash, name: record.name, size: record.size, progress: progress), record.name, false)
        case .cloud:
            guard let hash = it.entryHash else { throw DrimeError.invalidResponse }
            #if DEBUG && targetEnvironment(simulator)
            // Hold only the generated sample long enough to inspect and cancel its progress dialog.
            if let progress, id == PhotoIndex.cloudID(-1), ProcessInfo.processInfo.environment["HR_SLOW_SHARE"] == "1" {
                progress(0.45)
                try await Task.sleep(for: .seconds(30))
            }
            #endif
            let name = it.filename ?? ""
            return (try await cachedOriginal(hash, name: name, size: it.size, progress: progress), name, false)
        }
    }

    private static func complete(_ url: URL, size: Int64?) -> Bool {
        guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else { return false }
        return (size ?? 0) <= 0 || size == Int64(bytes)
    }

    /// A Drime entry hash identifies the file. Keep the existing cache paths used by video playback.
    private func cachedOriginal(_ hash: String, name: String, size: Int64?, progress: (@Sendable (Double) -> Void)?) async throws -> URL {
        guard !hash.isEmpty, !hash.contains("/") else { throw DrimeError.invalidResponse }
        let fm = FileManager.default
        let ext = (name as NSString).pathExtension
        let file = originals.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")
        if Self.complete(file, size: size) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return file
        }
        // Publish only a complete file. Concurrent preview, share and edit requests can use the same entry.
        // a big one in pieces: what arrived stays when the connection or the app goes away, and the next try goes on there
        if (size ?? 0) >= 16 << 20, let whole = try await inPieces(hash, to: file, size: size, progress: progress) { return whole }
        let tmp = fm.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try await DrimeAPI.shared.download(hash, to: tmp, progress: progress)
        guard Self.complete(tmp, size: size) else { throw DrimeError.integrity }
        try fm.createDirectory(at: originals, withIntermediateDirectories: true)
        if rename(tmp.path, file.path) != 0 { throw CocoaError(.fileWriteUnknown) }
        trimOriginals()
        return file
    }

    /// nil: not possible in pieces.
    private func inPieces(_ hash: String, to file: URL, size: Int64?, progress: (@Sendable (Double) -> Void)?) async throws -> URL? {
        guard let f = remoteFile(hash, to: file) else { return nil }
        let u: URL
        do { u = try await f.complete(progress: progress) } catch DrimeError.http(200, _) { return nil }
        guard Self.complete(u, size: size) else { try? FileManager.default.removeItem(at: u); throw DrimeError.integrity }
        trimOriginals()
        return u
    }

    func originalData(_ id: String, edited: Bool = true) async throws -> Data {
        guard let it = item(id) else { throw DrimeError.invalidResponse }
        if case .local = it.source, !it.asset.isVideo, edited, let a = phAsset(id) {
            // current rendition (with edits) straight from Photos
            let o = PHImageRequestOptions(); o.version = .current; o.isNetworkAccessAllowed = true; o.deliveryMode = .highQualityFormat
            let d = await PhotosAnswer<Data>.to(quiet: 60) { w in
                o.progressHandler = { _, _, _, _ in w.moved() }
                let id = PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in w.give(d) }
                return { PHImageManager.default().cancelImageRequest(id) }
            }
            if let d { return d }
            try Task.checkCancellation()
        }
        let (f, _, temporary) = try await namedOriginal(id, edited: edited)
        defer { if temporary { try? FileManager.default.removeItem(at: f) } }
        return try Data(contentsOf: f, options: .mappedIfSafe)
    }

    /// Removes originals not used for a day, then the least recently used beyond the size limit.
    func trimOriginals() {
        let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey]
        guard let files = try? FileManager.default.contentsOfDirectory(at: originals, includingPropertiesForKeys: keys) else { return }
        let now = Date()
        var list = files.compactMap { u -> (URL, Date, Int)? in
            let v = try? u.resourceValues(forKeys: Set(keys))
            let date = v?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(date) > Self.originalsMaxAge { try? FileManager.default.removeItem(at: u); return nil }
            return (u, date, v?.fileSize ?? 0)
        }.sorted { $0.1 < $1.1 }
        var total = list.reduce(0) { $0 + $1.2 }
        while total > Self.originalsLimit, let first = list.first {
            // files of the last minutes may be in use (just downloaded for a share, an edit or an export)
            if now.timeIntervalSince(first.1) < 600 { break }
            let (u, _, s) = list.removeFirst()
            try? FileManager.default.removeItem(at: u); total -= s
        }
    }

    /// Ends at once when it is cancelled, and when nothing has come for `stall` seconds; nothing half written stays behind.
    static func write(_ r: PHAssetResource, to url: URL, network: Bool, stall: TimeInterval = 300,
                      progress: (@Sendable (Double) -> Void)? = nil, moved: (@Sendable () -> Void)? = nil) async throws {
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let out = try FileWriter(url)
        do {
            try await BackupEngine.read(r, network: network, stall: stall, loading: progress) { d in out.add(d); moved?() }
            try out.close()
        } catch {
            try? out.close()
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }
    /// Takes the pieces as they come, whichever thread brings them. A full iPhone shows at `close`.
    private final class FileWriter: @unchecked Sendable {
        private let lock = NSLock(), handle: FileHandle
        private var open = true, trouble: Error?
        init(_ url: URL) throws { handle = try FileHandle(forWritingTo: url) }
        func add(_ d: Data) {
            lock.withLock {
                guard open, trouble == nil else { return }
                do { try handle.write(contentsOf: d) } catch { trouble = error }
            }
        }
        func close() throws {
            try lock.withLock {
                guard open else { return }
                open = false
                do { try handle.close() } catch { trouble = trouble ?? error }
                if let trouble { throw trouble }
            }
        }
    }

    // MARK: Video

    /// Playable video: from Photos (current version, local file) or streamed from Drime.
    func avAsset(_ id: String) async -> AVURLAsset? {
        guard let it = item(id) else { return nil }
        switch it.source {
        case .local:
            guard let a = phAsset(id), a.mediaType == .video else { return nil }
            let o = PHVideoRequestOptions()
            o.version = .current
            o.deliveryMode = .highQualityFormat
            o.isNetworkAccessAllowed = true
            return await PhotosAnswer<AVURLAsset>.to(quiet: 60) { w in
                o.progressHandler = { _, _, _, _ in w.moved() }
                let id = PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in w.give(av as? AVURLAsset) }
                return { PHImageManager.default().cancelImageRequest(id) }
            }
        case .freed, .cloud:
            guard let hash = it.entryHash else { return nil }
            let ext = ((it.filename ?? "") as NSString).pathExtension
            let cached = originals.appendingPathComponent("\(hash).\(ext.isEmpty ? "mov" : ext)")
            if FileManager.default.fileExists(atPath: cached.path) { return AVURLAsset(url: cached) }
            // the original streams from Drime when there is a connection; offline the small copy kept by Free Up plays
            let small = VideoCopies.url(id)
            let offline = await MainActor.run { Connectivity.shared.serverOffline }
            if offline, let a = standInAsset(id), let av = await localVideo(a) { return av }
            if offline, FileManager.default.fileExists(atPath: small.path) { return AVURLAsset(url: small) }
            return await stream(hash, filename: it.filename) ?? (FileManager.default.fileExists(atPath: small.path) ? AVURLAsset(url: small) : nil)
        }
    }

    /// For watching: the small copy Free Up kept on this iPhone plays at once and offline;
    /// editing, sharing and exporting still use the original (`avAsset`, `originalFile`).
    func playbackAsset(_ id: String) async -> AVURLAsset? {
        if let a = standInAsset(id), let av = await localVideo(a) { return av }   // compressed copy in Photos
        if let it = item(id), !it.isLocal, FileManager.default.fileExists(atPath: VideoCopies.url(id).path) {
            return AVURLAsset(url: VideoCopies.url(id))
        }
        return await avAsset(id)
    }

    /// `playbackAsset` for the viewer: a video that is only in Drime is loaded in pieces into the originals cache while
    /// it plays, well ahead of the picture. Not for stills: they need only a few bytes.
    func viewingAsset(_ id: String) async -> AVURLAsset? {
        guard standInAsset(id) == nil, !FileManager.default.fileExists(atPath: VideoCopies.url(id).path),
              let it = item(id), !it.isLocal, let hash = it.entryHash, !hash.isEmpty, !hash.contains("/") else { return await playbackAsset(id) }
        let file = originalPath(hash, name: it.filename, else: "mov")
        if FileManager.default.fileExists(atPath: file.path) || !Self.room(for: it.size) { return await playbackAsset(id) }
        if await MainActor.run(body: { Connectivity.shared.serverOffline }) { return await playbackAsset(id) }
        if let f = remoteFile(hash, to: file) { return f.asset(filename: it.filename) }
        return await stream(hash, filename: it.filename)
    }

    /// The same video straight from the storage, for a screen that plays it itself (AirPlay).
    func directAsset(_ id: String) async -> AVURLAsset? {
        guard let it = item(id), !it.isLocal, let hash = it.entryHash else { return nil }
        return await stream(hash, filename: it.filename)
    }

    private func originalPath(_ hash: String, name: String?, else ext: String) -> URL {
        let e = ((name ?? "") as NSString).pathExtension
        return originals.appendingPathComponent("\(hash).\(e.isEmpty ? ext : e)")
    }
    private func remoteFile(_ hash: String, to file: URL) -> RemoteFile? {
        RemoteFile.file(hash, target: file) { try await DrimeAPI.shared.pieceRequest(hash) }
    }
    /// Is there space to keep the file while it plays?
    private static func room(for size: Int64?) -> Bool {
        let u = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        guard let free = try? u.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage else { return true }
        return free > (size ?? 0) + 1_000_000_000
    }

    func stream(_ hash: String, filename: String?) async -> AVURLAsset? {
        await DrimeAPI.shared.lastingStream(hash, filename: filename)
    }

    /// Video or Live Photo motion ("live-<id>"), ready for AVPlayer.
    func playable(_ videoID: String) async -> AVURLAsset? {
        if videoID.hasPrefix("live-") { return await liveFile(videoID).map { AVURLAsset(url: $0) } }
        return await avAsset(videoID)
    }

    /// Motion part of a Live Photo ("live-<id>") as a local file.
    func liveFile(_ videoID: String) async -> URL? {
        guard videoID.hasPrefix("live-") else { return nil }
        let id = String(videoID.dropFirst(5))
        guard let it = item(id) else { return nil }
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("live")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let f = dir.appendingPathComponent("\(id)-\(it.token.dropFirst()).mov")
        if FileManager.default.fileExists(atPath: f.path) { return f }
        // under its name only when it is complete: half a file would be taken for the motion from then on
        let part = dir.appendingPathComponent("part-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: part) }
        switch it.source {
        case .local:
            guard let a = phAsset(id) else { return nil }
            let res = PHAssetResource.assetResources(for: a)
            guard let r = res.first(where: { $0.type == .fullSizePairedVideo }) ?? res.first(where: { $0.type == .pairedVideo }) else { return nil }
            do { try await Self.write(r, to: part, network: true) } catch { return nil }
        case .freed, .cloud:
            guard let hash = it.liveHash else { return nil }
            do { try await DrimeAPI.shared.download(hash, to: part) } catch { return nil }
        }
        try? FileManager.default.moveItem(at: part, to: f)       // (two at once: the first one's file is as good)
        return FileManager.default.fileExists(atPath: f.path) ? f : nil
    }
}

extension Ledger {
    /// Drime's thumbnail path for a cloud item (read off the main actor from the cloud snapshot).
    nonisolated static func cloudThumbnail(_ entry: Int64) -> String? {
        CloudThumbs.shared.get(entry)
    }
}

/// One answer for one waiting task, whoever comes first: the picture, a cancellation or a timeout.
final class OneAnswer: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<UIImage?, Never>?
    private var stop: (() -> Void)?
    private var done = false

    /// False when it is cancelled already (the continuation is answered then).
    func wait(_ c: CheckedContinuation<UIImage?, Never>) -> Bool {
        let late = lock.withLock { () -> Bool in
            if !done { waiting = c }
            return done
        }
        if late { c.resume(returning: nil) }
        return !late
    }
    /// How to stop the work when nobody waits any more; runs at once if that is the case already.
    func onCancel(_ f: @escaping () -> Void) {
        let late = lock.withLock { () -> Bool in
            if !done { stop = f }
            return done
        }
        if late { f() }
    }
    func give(_ img: UIImage?) {
        let c = lock.withLock { () -> CheckedContinuation<UIImage?, Never>? in
            done = true; stop = nil
            defer { waiting = nil }
            return waiting
        }
        c?.resume(returning: img)
    }
    func cancel() {
        let f = lock.withLock { () -> (() -> Void)? in defer { stop = nil }; return done ? nil : stop }
        give(nil)
        f?()
    }
}

/// A question to Photos that is answered in any case. PhotoKit promises no callback for a cancelled request, for one under
/// way when iOS suspended the app, or for some originals in iCloud: whoever waited for it bare waited for ever.
/// nil: cancelled, or nothing moved for `quiet` seconds (seconds in which iOS had stopped the app don't count).
final class PhotosAnswer<T>: @unchecked Sendable {
    private struct Box: @unchecked Sendable { let value: T? }
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Box, Never>?
    private var stop: (() -> Void)?
    private var done = false, still = 0

    /// `ask` starts the request and returns how to cancel it.
    static func to(quiet: Int, _ ask: @escaping (PhotosAnswer<T>) -> (() -> Void)?) async -> T? {
        let a = PhotosAnswer<T>()
        let box = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<Box, Never>) in
                guard a.begin(c) else { c.resume(returning: Box(value: nil)); return }
                a.keep(ask(a))
                Task.detached(priority: .utility) {
                    while !a.over {
                        try? await Task.sleep(for: .seconds(1))
                        if a.tick() > quiet { a.cancel() }
                    }
                }
            }
        } onCancel: { a.cancel() }
        return box.value
    }

    private func begin(_ c: CheckedContinuation<Box, Never>) -> Bool { lock.withLock { if !done { waiting = c }; return !done } }
    private func keep(_ f: (() -> Void)?) {
        let late = lock.withLock { () -> Bool in if !done { stop = f }; return done }
        if late { f?() }
    }
    private var over: Bool { lock.withLock { done } }
    /// Not a word for so many seconds, and still waiting
    func silent(for s: Int) -> Bool { lock.withLock { !done && still >= s } }
    private func tick() -> Int { lock.withLock { still += 1; return still } }
    /// Something arrived (a download from iCloud goes on)
    func moved() { lock.withLock { still = 0 } }
    func give(_ value: T?) {
        let c = lock.withLock { () -> CheckedContinuation<Box, Never>? in
            done = true; stop = nil
            defer { waiting = nil }
            return waiting
        }
        c?.resume(returning: Box(value: value))
    }
    private func cancel() {
        let f = lock.withLock { () -> (() -> Void)? in defer { stop = nil }; return done ? nil : stop }
        give(nil)
        f?()
    }
}

/// Thumbnail paths of Drime items, readable from any thread.
final class CloudThumbs: @unchecked Sendable {
    static let shared = CloudThumbs()
    private let lock = NSLock()
    private var paths: [Int64: String] = [:]
    func set(_ p: [Int64: String]) { lock.withLock { paths = p } }
    func get(_ e: Int64) -> String? { lock.withLock { paths[e] } }
}
