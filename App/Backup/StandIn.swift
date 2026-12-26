import Foundation
import Photos
import AVFoundation
import CoreLocation
import UIKit

/// The compressed copy ("large preview") that Free Up Space leaves in the iPhone's Photos library in place of the
/// original, like iCloud's optimized versions: the item keeps showing in Apple's Photos and in the system photo
/// picker (other apps can still pick it), and this app takes its small and large previews from it – so there is no
/// second copy inside the app. The original stays in Drime; opening, zooming, sharing and editing in this app load it.
///
/// Photos ≈ 2048 px HEIC (≈ 0.3–0.6 MB), videos 720p (Live Photos keep their still; the motion is in Drime).
/// The copy is never backed up (the ledger knows it) and goes with the item when it is deleted.
enum StandIn {
    static let edge: CGFloat = 2048

    /// Part of every copy's file name ("IMG_1234 (Drime preview).heic"): recognizable without the ledger, so the copy
    /// is never uploaded or matched as a photo of its own – also right after Photos adds it, and after a reinstall.
    static let marker = CatalogRules.marker
    static func isMarked(_ filename: String) -> Bool { CatalogRules.isCopy(filename) }
    static func name(_ stem: String, _ ext: String) -> String { "\(stem.isEmpty ? "IMG" : stem)\(marker).\(ext)" }

    /// Freed items whose copy could not be made in this session (not retried until the next launch)
    @MainActor private static var failed: Set<String> = []

    /// Files made before the originals are removed (iOS asks first), put into Photos after.
    static let folder: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("stand-ins")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    struct Prepared: @unchecked Sendable {
        let localID: String
        let file: URL
        let video: Bool
        let name: String
        let created: Date?
        let location: CLLocation?
        let favorite: Bool
        let hidden: Bool
        let albums: [String]
    }

    // MARK: Making the file

    /// Compressed file of an asset that is still on the iPhone (current version, with edits).
    static func prepare(_ a: PHAsset, name: String, albums: [String]) async -> Prepared? {
        let stem = ((name.isEmpty ? "IMG" : name) as NSString).deletingPathExtension
        let video = a.mediaType == .video
        let shown = Self.name(stem, video ? "mp4" : "heic")
        let file = folder.appendingPathComponent("\(UUID().uuidString)-\(shown)")
        let ok = video ? await exportVideo(a, to: file) : await exportPhoto(a, to: file)
        guard ok else { try? FileManager.default.removeItem(at: file); return nil }
        return Prepared(localID: a.localIdentifier, file: file, video: video, name: shown,
                        created: a.creationDate, location: a.location, favorite: a.isFavorite, hidden: a.isHidden, albums: albums)
    }

    private static func exportPhoto(_ a: PHAsset, to file: URL) async -> Bool {
        let o = PHImageRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .exact
        o.isNetworkAccessAllowed = true
        o.isSynchronous = false
        let picture = await PhotosAnswer<UIImage>.to(quiet: 60) { w in
            o.progressHandler = { _, _, _, _ in w.moved() }
            let id = PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: edge, height: edge), contentMode: .aspectFit,
                                                           options: o) { img, _ in w.give(img) }
            return { PHImageManager.default().cancelImageRequest(id) }
        }
        guard let img = picture, let d = img.heicData() ?? img.jpegData(compressionQuality: 0.8) else { return false }
        return (try? d.write(to: file, options: .atomic)) != nil
    }

    private static func exportVideo(_ a: PHAsset, to file: URL) async -> Bool {
        let o = PHVideoRequestOptions()
        o.version = .current
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        let session = await PhotosAnswer<AVAssetExportSession>.to(quiet: 60) { w in
            o.progressHandler = { _, _, _, _ in w.moved() }
            let id = PHImageManager.default().requestExportSession(forVideo: a, options: o, exportPreset: AVAssetExportPreset1280x720) { s, _ in w.give(s) }
            return { PHImageManager.default().cancelImageRequest(id) }
        }
        guard let s = session else { return false }
        try? FileManager.default.removeItem(at: file)
        do { try await s.export(to: file, as: .mp4); return true } catch { return false }
    }

    /// Compressed file from a preview that is already on the iPhone (items freed before stand-ins existed).
    static func prepare(previewData d: Data, record r: BackupRecord, hidden: Bool) -> Prepared? {
        guard let s = r.snapshot, !s.isVideo, let img = UIImage(data: d) else { return nil }
        let stem = (s.filename as NSString).deletingPathExtension
        let file = folder.appendingPathComponent("\(UUID().uuidString)-\(name(stem, "heic"))")
        guard let out = img.heicData() ?? img.jpegData(compressionQuality: 0.85), (try? out.write(to: file, options: .atomic)) != nil
        else { return nil }
        return Prepared(localID: r.localID, file: file, video: false, name: name(stem, "heic"), created: s.date,
                        location: s.latitude.flatMap { la in s.longitude.map { CLLocation(latitude: la, longitude: $0) } },
                        favorite: s.favorite, hidden: hidden, albums: s.albums)
    }

    /// Compressed video from a Drime original already downloaded (items freed before stand-ins existed).
    static func prepare(videoFile src: URL, record r: BackupRecord, hidden: Bool) async -> Prepared? {
        guard let s = r.snapshot, s.isVideo,
              let session = AVAssetExportSession(asset: AVURLAsset(url: src), presetName: AVAssetExportPreset1280x720) else { return nil }
        let stem = (s.filename as NSString).deletingPathExtension
        let file = folder.appendingPathComponent("\(UUID().uuidString)-\(name(stem.isEmpty ? "VID" : stem, "mp4"))")
        do { try await session.export(to: file, as: .mp4) } catch { return nil }
        return Prepared(localID: r.localID, file: file, video: true, name: name(stem.isEmpty ? "VID" : stem, "mp4"), created: s.date,
                        location: s.latitude.flatMap { la in s.longitude.map { CLLocation(latitude: la, longitude: $0) } },
                        favorite: s.favorite, hidden: hidden, albums: s.albums)
    }

    // MARK: Into Photos

    /// Adds the files to the Photos library (date, place, favorite, hidden and albums like the original) and
    /// returns localIdentifier and size of each copy by the original's localIdentifier. Files are moved into Photos.
    static func add(_ items: [Prepared]) async -> [String: (lid: String, size: Int64)] {
        var out: [String: (lid: String, size: Int64)] = [:]
        var groups = stride(from: 0, to: items.count, by: 25).map { Array(items[$0..<min(items.count, $0 + 25)]) }
        while !groups.isEmpty {
            let chunk = groups.removeFirst()
            let sizes = Dictionary(chunk.map { ($0.localID, Int64((try? $0.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)) },
                                   uniquingKeysWith: { a, _ in a })
            let box = Created()
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    for p in chunk {
                        let r = PHAssetCreationRequest.forAsset()
                        let o = PHAssetResourceCreationOptions()
                        o.originalFilename = p.name
                        o.shouldMoveFile = true
                        r.addResource(with: p.video ? .video : .photo, fileURL: p.file, options: o)
                        r.creationDate = p.created
                        r.location = p.location
                        r.isFavorite = p.favorite
                        r.isHidden = p.hidden
                        guard let ph = r.placeholderForCreatedAsset else { continue }
                        box.lids[p.localID] = ph.localIdentifier
                        if !p.albums.isEmpty {
                            PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: p.albums, options: nil).enumerateObjects { c, _, _ in
                                PHAssetCollectionChangeRequest(for: c)?.addAssets([ph] as NSArray)
                            }
                        }
                    }
                }
                for (k, lid) in box.lids { out[k] = (lid, sizes[k] ?? 0) }
                // known as copies from here on, even if the app ends before the caller saved the records
                let names = Dictionary(chunk.compactMap { p in box.lids[p.localID].map { ($0, p.name) } }, uniquingKeysWith: { a, _ in a })
                await MainActor.run { Ledger.shared.saveNames(names) }
            } catch {
                Log.note("stand-ins not added: \(error.localizedDescription)")
                // Photos refuses all of them for one it does not like: each on its own
                if chunk.count > 1 { groups = chunk.map { [$0] } + groups; continue }
            }
            for p in chunk { try? FileManager.default.removeItem(at: p.file) }   // left over when Photos refused
        }
        return out
    }

    private final class Created: @unchecked Sendable { var lids: [String: String] = [:] }

    // MARK: Items freed before stand-ins existed

    /// Moves the previews of items freed by an earlier version from the app's own store into Photos (as
    /// stand-ins) and drops the app's copies. Photos use the stored large preview; videos need their original from
    /// Drime once (only on Wi-Fi). Runs with the offline sync, a batch at a time.
    /// false: nothing was tried (all done, all failed this session, or no access).
    @MainActor @discardableResult
    static func migrate(limit: Int = 200, videos: Bool, only: Set<String>? = nil) async -> Bool {
        // one run at a time: two of them (a restarted offline sync, Unhide) each made a copy of the same items
        while migrating { try? await Task.sleep(for: .milliseconds(200)); if Task.isCancelled { return false } }
        guard !RestoreOriginals.shared.active else { return false }   // the originals are on their way back
        migrating = true
        defer { migrating = false }
        guard !waiting(only).isEmpty else { return false }
        // copies an earlier run added but did not get to record are linked first, not made again
        await PhotoIndex.shared.linkCopies()
        return await makeCopies(limit: limit, videos: videos, only: only)
    }
    @MainActor private static var migrating = false

    /// Freed items without a copy. Items that failed this session are skipped, so they cannot hold back the rest batch
    /// after batch; never items hidden in this app: a copy in Photos would show them there.
    @MainActor private static func waiting(_ only: Set<String>?) -> [BackupRecord] {
        Ledger.shared.records.values.filter { $0.freed && $0.standIn == nil && $0.snapshot != nil && !failed.contains($0.localID)
            && !Ledger.shared.isHidden($0) && (only?.contains($0.localID) ?? true) }
    }

    @MainActor private static func makeCopies(limit: Int, videos: Bool, only: Set<String>?) async -> Bool {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized else { return false }
        let todo = waiting(only)
        guard !todo.isEmpty else { return false }
        var prepared: [Prepared] = []
        var byLocal: [String: BackupRecord] = [:]
        for r in todo.prefix(limit) {
            guard !Task.isCancelled, let s = r.snapshot else { break }
            var p: Prepared?
            let hidden = Ledger.shared.isHidden(r)
            if s.isVideo {
                // the small video copy an earlier version kept in the app, else the original from Drime (Wi-Fi)
                let small = VideoCopies.url(r.assetID)
                if FileManager.default.fileExists(atPath: small.path) {
                    p = await prepare(videoFile: small, record: r, hidden: hidden)
                } else {
                    guard videos, let f = try? await MediaSource.shared.originalFile(r.assetID) else { continue }
                    p = await prepare(videoFile: f, record: r, hidden: hidden)
                }
            } else if let d = OfflineStore.shared.data(.preview, r.assetID) {
                p = await Task.detached(priority: .utility) { prepare(previewData: d, record: r, hidden: hidden) }.value   // encoding off the main thread
            } else if let it = PhotoIndex.shared.item(r.assetID), let d = await MediaSource.shared.remotePreview(it, edge: edge) {
                p = await Task.detached(priority: .utility) { prepare(previewData: d, record: r, hidden: hidden) }.value
            }
            if let p { prepared.append(p); byLocal[r.localID] = r } else { failed.insert(r.localID) }
        }
        // linked, unhidden or removed while the files were made
        let due = prepared.filter { p in
            guard let r = Ledger.shared.record(local: p.localID) else { return false }
            return r.freed && r.standIn == nil && !Ledger.shared.isHidden(r)
        }
        let dueIDs = Set(due.map(\.localID))
        for p in prepared where !dueIDs.contains(p.localID) { try? FileManager.default.removeItem(at: p.file) }
        prepared = due
        guard !prepared.isEmpty else { return true }   // this batch failed; the next one tries others
        let added = await add(prepared)
        for p in prepared where added[p.localID] == nil { failed.insert(p.localID) }
        for (local, made) in added {
            guard var r = Ledger.shared.record(local: local) ?? byLocal[local] else { continue }
            r.standIn = made.lid; r.standInSize = made.size
            Ledger.shared.save(r)
            OfflineStore.shared.remove(r.assetID)   // Photos has it now: no second copy
            try? FileManager.default.removeItem(at: VideoCopies.url(r.assetID))
        }
        if !added.isEmpty { PhotoIndex.shared.rebuildSoon(after: 0.5) }
        return true
    }
}
