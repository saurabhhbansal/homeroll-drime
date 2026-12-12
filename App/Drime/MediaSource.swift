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
    private let manager = PHCachingImageManager()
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
        lock.withLock { self.items = all; self.sharedIDs = ids; self.sharedAssets = sharedAssets }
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

    private func request(_ a: PHAsset, edge: CGFloat, network: Bool) async -> UIImage? {
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = network
        o.isSynchronous = false
        let holder = RequestHolder()
        let manager = self.manager
        let box: UIImage? = await withTaskCancellationHandler {
            await withCheckedContinuation { (c: CheckedContinuation<UIImage?, Never>) in
                // highQualityFormat: exactly one callback, also when cancelled (image nil)
                let rid = manager.requestImage(for: a, targetSize: CGSize(width: edge, height: edge), contentMode: .aspectFill,
                                               options: o) { img, _ in c.resume(returning: img) }
                holder.set(rid, manager)
            }
        } onCancel: {
            holder.cancel(manager)
        }
        // decode now, off the main thread, so the grid only has to draw
        return await box?.byPreparingForDisplay() ?? box
    }

    /// Keeps the next screens of grid tiles ready (Apple's own prefetch for PhotoKit).
    func startCaching(_ ids: [String]) {
        let (lids, shared) = lock.withLock { () -> ([String], [PHAsset]) in
            var lids: [String] = [], shared: [PHAsset] = []
            for id in ids {
                guard case .local(let l) = items[id]?.source else { continue }
                if let a = sharedAssets.map[l] { shared.append(a) } else { lids.append(l) }
            }
            return (lids, shared)
        }
        guard !lids.isEmpty || !shared.isEmpty else { return }
        var assets: [PHAsset] = shared
        if !lids.isEmpty {
            PHAsset.fetchAssets(withLocalIdentifiers: lids, options: nil).enumerateObjects { a, _, _ in assets.append(a) }
        }
        let o = PHImageRequestOptions(); o.deliveryMode = .highQualityFormat; o.resizeMode = .fast
        manager.startCachingImages(for: assets, targetSize: CGSize(width: 400, height: 400), contentMode: .aspectFill, options: o)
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
            let kind: OfflineStore.Kind = size == .thumbnail ? .thumbnail : .preview
            // ImageIO, decoded now at the size asked for (never a full-size decode for a screen-size image)
            if let d = OfflineStore.shared.data(kind, id), let img = Self.downscale(d, edge: edge) { return img }
            if size == .thumbnail, let d = OfflineStore.shared.data(.preview, id), let img = Self.downscale(d, edge: edge) {
                return img
            }
            guard let d = await remotePreview(it, edge: edge) else { return nil }
            if OfflineSync.enabledFlag || { if case .freed = it.source { return true }; return false }() {
                OfflineStore.shared.store(kind, id, d)
            }
            return Self.downscale(d, edge: edge)
        }
    }

    /// JPEG of a Drime item: Drime's own thumbnail when it is big enough, else the original scaled down.
    func remotePreview(_ it: CatalogItem, edge: CGFloat) async -> Data? {
        if edge <= 400, case .cloud(let e) = it.source, let path = Ledger.cloudThumbnail(e),
           let d = try? await DrimeAPI.shared.thumbnail(path), UIImage(data: d) != nil { return d }
        if it.asset.isVideo {
            guard let av = await avAsset(it.asset.id) else { return nil }
            let gen = AVAssetImageGenerator(asset: av)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: edge, height: edge)
            guard let cg = try? await gen.image(at: CMTime(seconds: 0.3, preferredTimescale: 600)).image else { return nil }
            return UIImage(cgImage: cg).jpegData(compressionQuality: 0.8)
        }
        guard let file = try? await originalFile(it.asset.id) else { return nil }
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
    func namedOriginal(_ id: String, edited: Bool) async throws -> (url: URL, name: String, temporary: Bool) {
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
            try await Self.write(r, to: f, network: true)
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
                let file = try await cachedOriginal(hash, name: record.name, size: rendition?.size)
                // Keep the capture name, with the actual format of the edited resource (e.g. HEIC → JPEG).
                var ext = ((rendition?.name ?? "") as NSString).pathExtension
                if ext.isEmpty, it.asset.isImage, let src = CGImageSourceCreateWithURL(file as CFURL, nil),
                   let type = CGImageSourceGetType(src) {
                    ext = UTType(type as String)?.preferredFilenameExtension ?? ""
                }
                let stem = (record.name as NSString).deletingPathExtension
                return (file, ext.isEmpty ? record.name : "\(stem).\(ext)", false)
            }
            return (try await cachedOriginal(record.entryHash, name: record.name, size: record.size), record.name, false)
        case .cloud:
            guard let hash = it.entryHash else { throw DrimeError.invalidResponse }
            let name = it.filename ?? ""
            return (try await cachedOriginal(hash, name: name, size: it.size), name, false)
        }
    }

    /// A Drime entry hash identifies the file. Keep the existing cache paths used by video playback.
    private func cachedOriginal(_ hash: String, name: String, size: Int64?) async throws -> URL {
        guard !hash.isEmpty, !hash.contains("/") else { throw DrimeError.invalidResponse }
        let fm = FileManager.default
        let ext = (name as NSString).pathExtension
        let file = originals.appendingPathComponent("\(hash).\(ext.isEmpty ? "bin" : ext)")
        func complete(_ url: URL) -> Bool {
            guard let bytes = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, bytes > 0 else { return false }
            return (size ?? 0) <= 0 || size == Int64(bytes)
        }
        if complete(file) {
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: file.path)
            return file
        }
        // Publish only a complete file. Concurrent preview, share and edit requests can use the same entry.
        let tmp = fm.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try await DrimeAPI.shared.download(hash, to: tmp)
        guard complete(tmp) else { throw DrimeError.integrity }
        try fm.createDirectory(at: originals, withIntermediateDirectories: true)
        if rename(tmp.path, file.path) != 0 { throw CocoaError(.fileWriteUnknown) }
        trimOriginals()
        return file
    }

    func originalData(_ id: String, edited: Bool = true) async throws -> Data {
        guard let it = item(id) else { throw DrimeError.invalidResponse }
        if case .local = it.source, !it.asset.isVideo, edited, let a = phAsset(id) {
            // current rendition (with edits) straight from Photos
            let o = PHImageRequestOptions(); o.version = .current; o.isNetworkAccessAllowed = true; o.deliveryMode = .highQualityFormat
            let d: Data? = await withCheckedContinuation { c in
                PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in c.resume(returning: d) }
            }
            if let d { return d }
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

    static func write(_ r: PHAssetResource, to url: URL, network: Bool) async throws {
        let o = PHAssetResourceRequestOptions()
        o.isNetworkAccessAllowed = network
        try? FileManager.default.removeItem(at: url)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            PHAssetResourceManager.default().writeData(for: r, toFile: url, options: o) { err in
                if let err { c.resume(throwing: err) } else { c.resume() }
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
            final class Box: @unchecked Sendable { let av: AVURLAsset?; init(_ av: AVAsset?) { self.av = av as? AVURLAsset } }
            let box: Box = await withCheckedContinuation { c in
                PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in c.resume(returning: Box(av)) }
            }
            return box.av
        case .freed, .cloud:
            guard let hash = it.entryHash else { return nil }
            let ext = ((it.filename ?? "") as NSString).pathExtension
            let cached = originals.appendingPathComponent("\(hash).\(ext.isEmpty ? "mov" : ext)")
            if FileManager.default.fileExists(atPath: cached.path) { return AVURLAsset(url: cached) }
            // the original streams from Drime when there is a connection; offline the small copy kept by Free Up plays
            let small = VideoCopies.url(id)
            let offline = await MainActor.run { Connectivity.shared.serverOffline }
            if offline, FileManager.default.fileExists(atPath: small.path) { return AVURLAsset(url: small) }
            return stream(hash) ?? (FileManager.default.fileExists(atPath: small.path) ? AVURLAsset(url: small) : nil)
        }
    }

    func stream(_ hash: String) -> AVURLAsset? {
        guard let (url, headers) = DrimeAPI.shared.streamURL(hash) else { return nil }
        return AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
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
        switch it.source {
        case .local:
            guard let a = phAsset(id) else { return nil }
            let res = PHAssetResource.assetResources(for: a)
            guard let r = res.first(where: { $0.type == .fullSizePairedVideo }) ?? res.first(where: { $0.type == .pairedVideo }) else { return nil }
            do { try await Self.write(r, to: f, network: true) } catch { return nil }
        case .freed, .cloud:
            guard let hash = it.liveHash else { return nil }
            do { try await DrimeAPI.shared.download(hash, to: f) } catch { return nil }
        }
        return f
    }
}

extension Ledger {
    /// Drime's thumbnail path for a cloud item (read off the main actor from the cloud snapshot).
    nonisolated static func cloudThumbnail(_ entry: Int64) -> String? {
        CloudThumbs.shared.get(entry)
    }
}

/// Lets a cancelled grid tile cancel its PhotoKit request (no decoding for tiles already scrolled past).
final class RequestHolder: @unchecked Sendable {
    private let lock = NSLock()
    private var id: PHImageRequestID?
    private var cancelled = false
    func set(_ r: PHImageRequestID, _ m: PHImageManager) {
        let c = lock.withLock { id = r; return cancelled }
        if c { m.cancelImageRequest(r) }
    }
    func cancel(_ m: PHImageManager) {
        let r = lock.withLock { cancelled = true; return id }
        if let r { m.cancelImageRequest(r) }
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
