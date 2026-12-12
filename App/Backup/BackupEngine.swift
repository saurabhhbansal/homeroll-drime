import Foundation
import UIKit
import Photos
import ImageIO
import CryptoKit
import BackgroundTasks
import UniformTypeIdentifiers

/// Backs up the iPhone's photos and videos to Drime like iCloud Photos: originals, same folder layout as Drime's
/// own app ("Camera uploads/<iPhone>/2026/09/IMG_1234.HEIC"), Live Photos linked, edits as IMG_E1234.
/// - Nothing is uploaded twice: files Drime's app (or any client sending a SHA-256) already uploaded are matched by
///   name and size in "Camera uploads" first (no file reads), then by content hash before any upload.
/// - Battery: two items at a time while the app is open, one in the background; small files go through an iOS
///   background session (the system sends them when it suits it, also after the app is suspended); the big night
///   run waits for power if "Only While Charging" is on and is skipped in Low Power Mode.
@MainActor @Observable
final class BackupEngine {
    static let shared = BackupEngine()
    nonisolated static let taskID = "org.homeroll.drime.backup"
    nonisolated static let refreshID = "org.homeroll.drime.refresh"
    /// Top folder Drime's mobile app uses for camera backups (same English name in every language).
    nonisolated static let cameraUploads = "Camera uploads"

    enum Phase: Equatable { case idle, scanning, uploading, done, failed(String) }

    var enabled = UserDefaults.standard.object(forKey: "backup.enabled") as? Bool ?? true { didSet { save() } }
    var wifiOnly = UserDefaults.standard.object(forKey: "backup.wifiOnly") as? Bool ?? true {
        didSet { save(); DrimeAPI.shared.allowsCellular = !wifiOnly }
    }
    var fullLibrary = UserDefaults.standard.bool(forKey: "backup.full") { didSet { save() } }
    var chargingOnly = UserDefaults.standard.bool(forKey: "backup.chargingOnly") { didSet { save(); schedule() } }
    /// Folder for this iPhone below "Camera uploads" (Drime's app names it after the phone).
    var deviceFolder = UserDefaults.standard.string(forKey: "backup.deviceFolder") ?? "" { didSet { save() } }
    var importCutoff = UserDefaults.standard.object(forKey: "backup.importCutoff") as? Date { didSet { save() } }
    var lastRun = UserDefaults.standard.object(forKey: "backup.lastRun") as? Date
    private(set) var uploading: [String: Double] = [:]
    func setProgress(_ lid: String, _ p: Double) {
        guard uploading[lid] != nil else { return }
        uploading[lid] = p
        LocalPending.shared.progressChanged(lid)
    }
    nonisolated static let parallelUploads = 2
    @ObservationIgnored private var rerun = false

    private(set) var consented = UserDefaults.standard.bool(forKey: "backup.consented")
    /// First launch: ask once (connect Drime, back up or not) instead of uploading unasked.
    var needsConsent: Bool { !consented }
    var connected: Bool { DrimeAPI.shared.isConnected }
    func consent(_ yes: Bool) {
        consented = true
        UserDefaults.standard.set(true, forKey: "backup.consented")
        enabled = yes && connected
        if enabled { start() }
        schedule()
    }

    private(set) var pausedUntil = UserDefaults.standard.object(forKey: "backup.pausedUntil") as? Date
    var paused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    var pending: Int? { total > 0 ? max(0, total - uploaded - duplicates) : storedPending }
    private var storedPending = UserDefaults.standard.object(forKey: "backup.pending") as? Int

    var phase: Phase = .idle { didSet { keepAwake() } }
    var total = 0
    var finished = 0
    var uploaded = 0
    var duplicates = 0
    /// What "uploaded" was made of in the last run: originals Drime did not have vs. only a Live Photo's motion
    /// or an edited version of a photo whose original was already there.
    var uploadedOriginals = 0
    var uploadedCompanions = 0
    var failed = 0
    var current = ""
    var problems: [String] = []
    var running: Bool { phase == .scanning || phase == .uploading }
    var background = 0
    @ObservationIgnored private var task: Task<Void, Never>?

    /// While backing up with the app open on the charger, the screen stays on (iOS stops uploads at auto-lock).
    private func keepAwake() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let plugged = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        let on = running && plugged && UIApplication.shared.applicationState == .active
        if UIApplication.shared.isIdleTimerDisabled != on { UIApplication.shared.isIdleTimerDisabled = on }
    }

    private func save() {
        let d = UserDefaults.standard
        d.set(enabled, forKey: "backup.enabled"); d.set(wifiOnly, forKey: "backup.wifiOnly"); d.set(fullLibrary, forKey: "backup.full")
        d.set(importCutoff, forKey: "backup.importCutoff"); d.set(chargingOnly, forKey: "backup.chargingOnly")
        d.set(deviceFolder, forKey: "backup.deviceFolder")
    }

    // MARK: Background

    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { t in
            nonisolated(unsafe) let task = t
            MainActor.assumeIsolated { BackupEngine.shared.handle(task) }
        }
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshID, using: .main) { t in
            nonisolated(unsafe) let task = t
            MainActor.assumeIsolated { BackupEngine.shared.handleRefresh(task) }
        }
    }

    /// Short wake-up (~30 s): hand new small photos to the background session; they finish without the app.
    private func handleRefresh(_ t: BGTask) {
        t.expirationHandler = { Task { @MainActor in if UIApplication.shared.applicationState != .active { BackupEngine.shared.cancel() } } }
        Task {
            if !paused, !running, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                start()
                let deadline = Date().addingTimeInterval(22)
                while running, Date() < deadline { try? await Task.sleep(for: .milliseconds(500)) }
                if UIApplication.shared.applicationState != .active { cancel() }
            }
            t.setTaskCompleted(success: true)
            schedule()
        }
    }

    /// Long run (minutes) when iOS decides: usually at night, on Wi-Fi, on the charger.
    private func handle(_ t: BGTask) {
        t.expirationHandler = { Task { @MainActor in
            if UIApplication.shared.applicationState != .active { BackupEngine.shared.cancel(); OfflineSync.shared.stop() }
        } }
        Task {
            if !paused, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                await run()
                await OptimizeStorage.shared.prepare(limit: 3000)
            }
            await OfflineSync.shared.runAndWait()
            t.setTaskCompleted(success: phase == .done)
            schedule()
        }
    }

    func schedule() {
        guard enabled, connected else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID); return }
        let r = BGProcessingTaskRequest(identifier: Self.taskID)
        r.requiresNetworkConnectivity = true
        r.requiresExternalPower = chargingOnly
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
        let q = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        q.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(q)
    }

    func runIfDue() {
        guard enabled, connected, !paused, !running, !needsConsent,
              Date().timeIntervalSince(lastRun ?? .distantPast) > 30 else { return }
        start()
    }

    func libraryChanged() {
        guard enabled, connected, !paused, !needsConsent else { return }
        if running { rerun = true } else { start() }
    }

    func start() {
        guard !running, !paused, connected else { return }
        task = Task {
            // Keep going for a while when the app goes to the background; what is not finished comes next time.
            let bg = UIApplication.shared.beginBackgroundTask(withName: "backup") { BackupEngine.shared.cancel() }
            await run()
            while rerun, !Task.isCancelled { rerun = false; await run() }
            UIApplication.shared.endBackgroundTask(bg)
        }
    }

    func pause(for seconds: TimeInterval = 24 * 3600) {
        pausedUntil = Date(timeIntervalSinceNow: seconds)
        UserDefaults.standard.set(pausedUntil, forKey: "backup.pausedUntil")
        cancel()
        BackgroundUploader.shared.cancelAll()
    }

    #if DEBUG
    func demo(_ s: String) {
        total = 988; finished = 312; lastRun = Date(timeIntervalSinceNow: -300)
        switch s {
        case "uploading": phase = .uploading
        case "paused": pausedUntil = Date(timeIntervalSinceNow: 3600)
        case "failed": phase = .failed("Drime")
        default: total = 0; finished = 0; phase = .done
        }
    }
    #endif

    func resume() {
        pausedUntil = nil
        UserDefaults.standard.removeObject(forKey: "backup.pausedUntil")
        if case .failed = phase { phase = .idle }
        start()
    }

    func cancel() { task?.cancel(); task = nil }

    // MARK: Run

    func run() async {
        guard !running, !paused, enabled, connected else { return }
        problems = []; total = 0; finished = 0; uploaded = 0; duplicates = 0; failed = 0; current = ""
        uploadedOriginals = 0; uploadedCompanions = 0
        phase = .scanning
        DrimeAPI.shared.allowsCellular = !wifiOnly
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            phase = .failed(String(localized: "Kein Zugriff auf Fotos – in den Einstellungen erlauben.")); return
        }
        do {
            try await DrimeLayout.shared.prepare(device: deviceFolder.isEmpty ? nil : deviceFolder)
            if deviceFolder.isEmpty { deviceFolder = DrimeLayout.shared.device }
            try await reconcileIfDue()
        } catch is CancellationError {
            phase = .idle; return
        } catch {
            phase = .failed(error.localizedDescription); return
        }
        await Self.sweepLeftovers()

        let todo = pendingAssets()
        total = todo.count
        let inFlight = await BackgroundUploader.shared.activeLocalIDs()
        background = inFlight.count
        phase = .uploading
        let list = todo.filter { !inFlight.contains($0.lid) }
        var next = 0
        var heldVideos: [Pending] = []
        func take(videosRunning: Int) -> Pending? {
            if videosRunning < 1, !heldVideos.isEmpty { return heldVideos.removeFirst() }
            while next < list.count {
                let a = list[next]; next += 1
                if a.video, videosRunning >= 1 { heldVideos.append(a); continue }
                return a
            }
            return nil
        }
        await withTaskGroup(of: (video: Bool, stop: Bool).self) { g in
            var active = 0, videos = 0, stop = false
            while true {
                while !stop, !Task.isCancelled,
                      active < (UIApplication.shared.applicationState == .active ? Self.parallelUploads : 1),
                      let a = take(videosRunning: videos) {
                    active += 1; if a.video { videos += 1 }
                    g.addTask { (a.video, await BackupEngine.shared.backupOne(a)) }
                }
                guard let r = await g.next() else { break }
                active -= 1; if r.video { videos -= 1 }
                if r.stop { stop = true }
            }
        }
        current = ""
        lastRun = Date(); UserDefaults.standard.set(lastRun, forKey: "backup.lastRun")
        storedPending = max(0, total - uploaded - duplicates); UserDefaults.standard.set(storedPending, forKey: "backup.pending")
        if Task.isCancelled { phase = .idle }
        else if failed > 0, uploaded + duplicates == 0 { phase = .failed(problems.first ?? "") }
        else { phase = .done }
        LocalPending.shared.refresh()
        PhotoIndex.shared.ledgerChanged()
        // a few more items ready for Free Up Space (the night run does the bulk)
        if UIApplication.shared.applicationState == .active, !Task.isCancelled { Task { await OptimizeStorage.shared.prepare(limit: 100) } }
    }

    struct Pending: Sendable { let lid: String; let video: Bool; let edited: Bool }

    /// Not backed up yet, or edited in Photos since (only the new rendition is uploaded then). Newest first.
    private func pendingAssets() -> [Pending] {
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        if !fullLibrary, let cutoff = importCutoff {
            o.predicate = NSPredicate(format: "(mediaType == %d OR mediaType == %d) AND creationDate >= %@",
                                      PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue, cutoff as NSDate)
        }
        var out: [Pending] = []
        let ledger = Ledger.shared
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
            // iCloud Shared Albums are other people's photos, never backed up (a library fetch has none; belt and braces)
            if a.sourceType.contains(.typeCloudShared) { return }
            let lid = a.localIdentifier
            let video = a.mediaType == .video
            guard let r = ledger.record(local: lid) else { out.append(Pending(lid: lid, video: video, edited: false)); return }
            if !r.freed, let m = a.modificationDate?.timeIntervalSince1970, m > r.modified + 1 {
                out.append(Pending(lid: lid, video: video, edited: true))
            }
        }
        return out
    }

    nonisolated static func stops(_ e: Error) -> Bool {
        guard let d = e as? DrimeError else { return false }
        if case .http(401, _) = d { return true }
        return d == .storageFull
    }

    /// One item. true = stop the run (paused, cancelled, token rejected, Drime full).
    private func backupOne(_ p: Pending) async -> Bool {
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [p.lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        else { return false }
        let res = PHAssetResource.assetResources(for: a)
        let name = res.first?.originalFilename ?? ""
        current = name
        uploading[p.lid] = 0
        LocalPending.shared.progressChanged(p.lid)
        defer { uploading[p.lid] = nil; LocalPending.shared.progressChanged(p.lid) }
        do {
            let isNew = try await (p.edited ? backupEdit(a, res) : backup(a, res))
            if isNew { uploaded += 1 } else { duplicates += 1 }
        } catch is CancellationError {
            return true
        } catch let e as URLError where e.code == .cancelled {
            return true
        } catch {
            failed += 1
            problems.append("\(name): \(error.localizedDescription)")
            if Self.stops(error) { finished += 1; return true }
        }
        finished += 1
        return false
    }

    /// New item: original (+ Live Photo motion, + rendition if edited). true = something was uploaded.
    private func backup(_ a: PHAsset, _ res: [PHAssetResource]) async throws -> Bool {
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) ?? res.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo })
        else { throw BackupError.noOriginal }
        let network = importCutoff.map { (a.creationDate ?? .distantPast) >= $0 } ?? true
        let lid = a.localIdentifier
        let assetID = Ledger.shared.record(local: lid)?.assetID ?? PhotoIndex.assetID(forLocal: lid)
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        let folder = try await DrimeLayout.shared.folder(for: lid)

        let photo = try await send(main, of: a, folder: folder, network: network, kind: "main", assetID: assetID)
        var live: Sent?
        if a.mediaSubtypes.contains(.photoLive), let pv = res.first(where: { $0.type == .pairedVideo }) {
            live = try await send(pv, of: a, folder: folder, network: network, kind: "live", assetID: assetID)
            if let cid = photo.contentID ?? live?.contentID {
                try? await DrimeAPI.shared.setMetadata(photo.entry.id, lastModified: nil, exif: ["ContentIdentifier": cid], livePhotoCID: cid)
                if let l = live { try? await DrimeAPI.shared.setMetadata(l.entry.id, lastModified: nil, exif: ["ContentIdentifier": cid], livePhotoCID: cid) }
            }
        }
        var edited: Sent?
        if network, let full = res.first(where: { $0.type == (a.mediaType == .video ? .fullSizeVideo : .fullSizePhoto) }) {
            edited = try await send(full, of: a, folder: folder, network: true, kind: "edited", assetID: assetID,
                                    name: Self.editedName(main.originalFilename, full.originalFilename))
        }
        var r = BackupRecord(localID: lid, assetID: assetID, modified: (a.modificationDate ?? taken).timeIntervalSince1970,
                             entryID: photo.entry.id, entryHash: photo.entry.hash, sha256: photo.sha256, size: photo.size,
                             name: photo.entry.name)
        r.liveEntryID = live?.entry.id; r.liveEntryHash = live?.entry.hash
        r.editedEntryID = edited?.entry.id; r.editedEntryHash = edited?.entry.hash
        r.editedModified = edited != nil ? r.modified : nil
        r.verified = photo.verified
        Ledger.shared.save(r)
        if photo.isNew { uploadedOriginals += 1 } else if live?.isNew == true || edited?.isNew == true { uploadedCompanions += 1 }
        if photo.isNew || live?.isNew == true || edited?.isNew == true {
            Log.note("backup: sent \(photo.isNew ? "original" : "") \(live?.isNew == true ? "live-motion" : "") \(edited?.isNew == true ? "edit" : "")")
        }
        return photo.isNew || live?.isNew == true || edited?.isNew == true
    }

    /// Edited in Photos after the backup: upload the new rendition (the original is already safe).
    private func backupEdit(_ a: PHAsset, _ res: [PHAssetResource]) async throws -> Bool {
        guard var r = Ledger.shared.record(local: a.localIdentifier) else { return false }
        let mod = (a.modificationDate ?? Date()).timeIntervalSince1970
        guard let full = res.first(where: { $0.type == (a.mediaType == .video ? .fullSizeVideo : .fullSizePhoto) }) else {
            // favorite, album, reverted edit … nothing new to upload
            r.modified = mod; r.editedEntryID = nil; r.editedEntryHash = nil; r.editedModified = nil
            Ledger.shared.save(r)
            return false
        }
        // Next to the original, wherever that is (it may have been found in an older layout).
        var folder = try await DrimeLayout.shared.folder(beside: r.entryID)
        if folder == nil { folder = try await DrimeLayout.shared.folder(for: a.localIdentifier) }
        guard let folder else { return false }
        let main = res.first { $0.type == (a.mediaType == .video ? .video : .photo) }
        let sent = try await send(full, of: a, folder: folder, network: true, kind: "edited", assetID: r.assetID,
                                  name: Self.editedName(main?.originalFilename ?? r.name, full.originalFilename))
        if let old = r.editedEntryID, old != sent.entry.id { try? await DrimeAPI.shared.trash([old]) }
        r.editedEntryID = sent.entry.id; r.editedEntryHash = sent.entry.hash; r.editedModified = mod; r.modified = mod
        Ledger.shared.save(r)
        if sent.isNew { uploadedCompanions += 1 }
        return sent.isNew
    }

    /// Apple's own naming for an edited rendition: IMG_1234.HEIC → IMG_E1234.JPG.
    nonisolated static func editedName(_ original: String, _ rendered: String) -> String {
        let stem = (original as NSString).deletingPathExtension
        var ext = (rendered as NSString).pathExtension
        if ext.isEmpty { ext = "JPG" }
        if stem.hasPrefix("IMG_") { return "IMG_E" + stem.dropFirst(4) + "." + ext }
        return stem + "_edited." + ext
    }

    struct Sent { let entry: DrimeEntry; let sha256: String; let size: Int64; let isNew: Bool; let verified: Bool; let contentID: String? }

    /// Copy out of Photos, hash, ask Drime whether it has these bytes, upload if not.
    private func send(_ res: PHAssetResource, of a: PHAsset, folder: DrimeLayout.Folder, network: Bool, kind: String,
                      assetID: String, name: String? = nil) async throws -> Sent {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        do { try await MediaSource.write(res, to: file, network: network) }
        catch { throw network ? error : BackupError.onlyInICloud }
        let (sha, size, cid) = try await Task.detached(priority: .utility) { () -> (String, Int64, String?) in
            let (h, s) = try BackupEngine.sha256(of: file)
            return (h, s, BackupEngine.contentIdentifier(file))
        }.value
        let api = DrimeAPI.shared
        if let e = try await api.existing(sha256: sha) {
            return Sent(entry: e, sha256: sha, size: size, isNew: false, verified: e.fileHash == sha, contentID: cid)
        }
        let filename = DrimeLayout.shared.available(name ?? res.originalFilename, size: size, in: folder)
        let mime = UTType(res.uniformTypeIdentifier)?.preferredMIMEType ?? "application/octet-stream"
        let taken = a.creationDate ?? Date()
        let up = DrimeAPI.Upload(file: file, name: filename, size: size, mime: mime, parentID: folder.entry.id, sha256: sha,
                                 lastModified: Int64(taken.timeIntervalSince1970 * 1000))
        let lid = a.localIdentifier
        let entry: DrimeEntry
        if size >= DrimeAPI.multipartCutoff {
            entry = try await api.multipartUpload(up) { p in Task { @MainActor in BackupEngine.shared.setProgress(lid, p) } }
        } else {
            let body = BackgroundUploader.bodies.appendingPathComponent(UUID().uuidString)
            let req: URLRequest
            do { req = try api.directUploadRequest(up, body: body) } catch { try? FileManager.default.removeItem(at: body); throw error }
            let meta = BackgroundUploader.Meta(localID: lid, assetID: assetID, kind: kind, body: body.path, sha256: sha, size: size,
                                               folder: folder.path, modified: (a.modificationDate ?? taken).timeIntervalSince1970)
            entry = try await BackgroundUploader.shared.upload(req, body: body, meta: meta)
        }
        Ledger.shared.addCloud(CloudItem(entryID: entry.id, hash: entry.hash, name: entry.name, size: size, fileHash: sha,
                                         parentID: folder.entry.id, folder: folder.path, mime: mime, captured: taken,
                                         modified: taken, thumbnail: nil))
        // Capture date and place for Drime's photo timeline and map (Drime reads EXIF in the browser, not from API uploads).
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: taken)]
        if let l = a.location?.coordinate { exif["latitude"] = l.latitude; exif["longitude"] = l.longitude }
        if a.pixelWidth > 0 { exif["ImageWidth"] = a.pixelWidth; exif["ImageHeight"] = a.pixelHeight }
        try? await api.setMetadata(entry.id, lastModified: Int64(taken.timeIntervalSince1970 * 1000), exif: exif, livePhotoCID: nil)
        return Sent(entry: entry, sha256: sha, size: size, isNew: true, verified: false, contentID: cid)
    }

    nonisolated static func sha256(of url: URL) throws -> (String, Int64) {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var sha = SHA256()
        var n: Int64 = 0
        while try autoreleasepool(invoking: { () throws -> Bool in
            guard let d = try h.read(upToCount: 4 << 20), !d.isEmpty else { return false }
            sha.update(data: d); n += Int64(d.count); return true
        }) {}
        return (sha.finalize().map { String(format: "%02x", $0) }.joined(), n)
    }

    /// Apple's Live Photo content identifier (pairs still and motion), read from the photo's maker note.
    nonisolated static func contentIdentifier(_ url: URL) -> String? {
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
           let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let apple = p[kCGImagePropertyMakerAppleDictionary] as? [String: Any], let cid = apple["17"] as? String { return cid }
        return nil
    }

    /// Temporary copies a killed app could not delete (iOS ends apps without running `defer`).
    nonisolated static func sweepLeftovers() async {
        let active = await BackgroundUploader.shared.activeBodies()
        await Task.detached(priority: .utility) {
            let fm = FileManager.default
            for f in (try? fm.contentsOfDirectory(at: fm.temporaryDirectory, includingPropertiesForKeys: nil)) ?? []
            where f.lastPathComponent.hasPrefix("backup-") || f.lastPathComponent.hasPrefix("original-") {
                try? fm.removeItem(at: f)
            }
            for f in (try? fm.contentsOfDirectory(at: BackgroundUploader.bodies, includingPropertiesForKeys: nil)) ?? []
            where !active.contains(f.lastPathComponent) { try? fm.removeItem(at: f) }
        }.value
    }

    /// A background upload finished while the app was not running: record it (photos without motion/edit only;
    /// the rest is matched by hash on the next run, nothing is uploaded twice).
    func adopt(_ e: DrimeEntry, meta: BackgroundUploader.Meta) {
        background = max(0, background - 1)
        Ledger.shared.addCloud(CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: meta.size, fileHash: meta.sha256,
                                         parentID: e.parentId, folder: meta.folder, mime: e.mime, captured: nil, modified: nil, thumbnail: nil))
        guard meta.kind == "main", Ledger.shared.record(local: meta.localID) == nil,
              let a = PHAsset.fetchAssets(withLocalIdentifiers: [meta.localID], options: nil).firstObject else { return }
        let res = PHAssetResource.assetResources(for: a)
        guard !a.mediaSubtypes.contains(.photoLive), !res.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) else { return }
        Ledger.shared.save(BackupRecord(localID: meta.localID, assetID: meta.assetID, modified: meta.modified, entryID: e.id,
                                        entryHash: e.hash, sha256: meta.sha256, size: meta.size, name: e.name))
        if let p = storedPending, p > 0 { storedPending = p - 1; UserDefaults.standard.set(p - 1, forKey: "backup.pending") }
    }

    // MARK: Matching what is already in Drime

    @ObservationIgnored private var lastListing = UserDefaults.standard.object(forKey: "backup.lastListing") as? Date

    /// List "Camera uploads" (every phone's folder) at most every 6 hours and link iPhone items to the files there.
    func reconcileIfDue(force: Bool = false) async throws {
        if !force, let l = lastListing, Date().timeIntervalSince(l) < 6 * 3600 { return }
        current = String(localized: "Checking what is already in Drime …")
        let items = try await DrimeLayout.shared.listLibrary()
        Ledger.shared.replaceCloud(items)
        lastListing = Date(); UserDefaults.standard.set(lastListing, forKey: "backup.lastListing")
        await matchByNameAndSize(items)
        await matchAlternates(items)
        PhotoIndex.shared.ledgerChanged()
        current = ""
    }

    /// Name + exact byte size, like Drime's app recognises its own uploads – no file reads, no uploads.
    /// The hash is still checked against Drime before "Free Up Space" removes anything.
    private func matchByNameAndSize(_ items: [CloudItem]) async {
        let known = Set(Ledger.shared.records.keys)
        let found = await Task.detached(priority: .utility) { () -> [BackupRecord] in
            var byKey: [String: CloudItem] = [:]
            for c in items { byKey["\(c.name.lowercased())|\(c.size)"] = c }
            var out: [BackupRecord] = []
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                guard !known.contains(a.localIdentifier) else { return }
                autoreleasepool {
                    let res = PHAssetResource.assetResources(for: a)
                    let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
                    guard let main = res.first(where: { $0.type == mainType }),
                          let size = (main.value(forKey: "fileSize") as? NSNumber)?.int64Value,
                          let c = byKey["\(main.originalFilename.lowercased())|\(size)"] else { return }
                    var r = BackupRecord(localID: a.localIdentifier, assetID: PhotoIndex.assetID(forLocal: a.localIdentifier),
                                         modified: (a.modificationDate ?? a.creationDate ?? Date()).timeIntervalSince1970,
                                         entryID: c.entryID, entryHash: c.hash, sha256: c.fileHash, size: c.size, name: c.name)
                    if a.mediaSubtypes.contains(.photoLive) {
                        // motion not in Drime yet → back up normally (the still is then found by its hash)
                        guard let pv = res.first(where: { $0.type == .pairedVideo }),
                              let ps = (pv.value(forKey: "fileSize") as? NSNumber)?.int64Value,
                              let v = byKey["\(pv.originalFilename.lowercased())|\(ps)"] else { return }
                        r.liveEntryID = v.entryID; r.liveEntryHash = v.hash
                    }
                    if res.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) {
                        r.modified = 0   // edited: the rendition is uploaded by the next run
                    }
                    out.append(r)
                }
            }
            return out
        }.value
        for r in found { Ledger.shared.save(r) }
    }

    /// Drime files that are an iPhone photo in another form – same name stem (IMG_E1234 → IMG_1234, any extension)
    /// and taken at the same moment (whole-hour offsets allowed: some uploaders store local time as UTC) – belong to
    /// that photo. Without this they showed as a second item, and the photo's original was uploaded again.
    private func matchAlternates(_ items: [CloudItem]) async {
        let claimed = Ledger.shared.claimedEntries
        let loose = items.filter { !claimed.contains($0.entryID) && $0.captured != nil }
        guard !loose.isEmpty else { return }
        let records = Ledger.shared.records
        let found = await Task.detached(priority: .utility) { () -> [String: [Int64]] in
            var byStem: [String: [CloudItem]] = [:]
            for c in loose { byStem[Self.stem(c.name), default: []].append(c) }
            var out: [String: [Int64]] = [:]
            var used = Set<Int64>()
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                guard let taken = a.creationDate else { return }
                autoreleasepool {
                    let res = PHAssetResource.assetResources(for: a)
                    let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
                    guard let main = res.first(where: { $0.type == mainType }),
                          let candidates = byStem[Self.stem(main.originalFilename)] else { return }
                    for c in candidates where !used.contains(c.entryID) && Self.sameMoment(taken, c.captured!) {
                        // a photo's alternates are pictures, a video's are videos (a Live Photo's motion is matched separately)
                        let isLiveMotion = c.isVideo && a.mediaType == .image && a.mediaSubtypes.contains(.photoLive)
                        guard c.isVideo == (a.mediaType == .video) || isLiveMotion else { continue }
                        out[a.localIdentifier, default: []].append(c.entryID); used.insert(c.entryID)
                    }
                }
            }
            return out
        }.value
        guard !found.isEmpty else { return }
        var claimedNow = 0, alternateOnly = 0
        for (lid, ids) in found {
            if var r = records[lid] ?? Ledger.shared.record(local: lid) {
                r.alternates = Array(Set((r.alternates ?? []) + ids)); Ledger.shared.save(r); claimedNow += ids.count
            } else if let c = items.first(where: { $0.entryID == ids[0] }),
                      let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject {
                // Drime has this photo only in another form: count it as backed up, don't upload the original again
                var r = BackupRecord(localID: lid, assetID: PhotoIndex.assetID(forLocal: lid),
                                     modified: (a.modificationDate ?? a.creationDate ?? Date()).timeIntervalSince1970,
                                     entryID: c.entryID, entryHash: c.hash, sha256: nil, size: c.size, name: c.name)
                r.alternates = Array(ids.dropFirst()); r.alternateOnly = true
                Ledger.shared.save(r); claimedNow += ids.count; alternateOnly += 1
            }
        }
        Log.note("reconcile: \(claimedNow) Drime files matched as another form of an iPhone photo (\(alternateOnly) without the original)")
    }

    /// "IMG_E1234.JPG" / "img_1234 (1).heic" → "img_1234"
    nonisolated static func stem(_ name: String) -> String {
        var s = (name as NSString).deletingPathExtension.lowercased()
        if let r = s.range(of: #" \(\d+\)$"#, options: .regularExpression) { s.removeSubrange(r) }
        if s.hasPrefix("img_e"), s.dropFirst(5).allSatisfy(\.isNumber) { s = "img_" + s.dropFirst(5) }
        return s
    }

    /// Same capture moment within 2 s, allowing a whole-hour time-zone shift of up to 14 h.
    nonisolated static func sameMoment(_ a: Date, _ b: Date) -> Bool {
        let d = abs(a.timeIntervalSince(b))
        guard d <= 14 * 3600 + 2 else { return false }
        let r = d.truncatingRemainder(dividingBy: 3600)
        return r <= 2 || r >= 3598
    }

    // MARK: For the screens

    var backedUpCount: Int { Ledger.shared.records.count }
    func useAccount(_ user: String) {}
    func remoteID(forLocal lid: String) -> String? { Ledger.shared.record(local: lid)?.assetID }
    func editedID(forLocal lid: String) -> String? { nil }
    func localID(forRemote id: String) -> String? { Ledger.shared.record(asset: id)?.localID }
    func currentVersionBackedUp(_ a: PHAsset) -> Bool {
        guard let r = Ledger.shared.record(local: a.localIdentifier) else { return false }
        return (a.modificationDate?.timeIntervalSince1970 ?? 0) <= r.modified + 1
    }

    enum BackupError: LocalizedError {
        case noOriginal, onlyInICloud
        var errorDescription: String? {
            switch self {
            case .noOriginal: String(localized: "Kein Original gefunden")
            case .onlyInICloud: String(localized: "Liegt nur in iCloud (nicht auf dem iPhone)")
            }
        }
    }
}

/// Where backups go in Drime, the way the library is already laid out there:
/// a photo in one of the iPhone's albums goes to "Camera uploads/<iPhone>/<Album>/", everything else to "Camera uploads/<iPhone>/".
@MainActor
final class DrimeLayout {
    static let shared = DrimeLayout()
    struct Folder: Sendable { let entry: DrimeEntry; let path: String }

    private(set) var root: DrimeEntry?
    private(set) var device = ""
    private var folders: [String: DrimeEntry] = [:]
    /// Asset localIdentifier → folder name of the album it is filed under (rebuilt every run).
    private var albumOf: [String: String] = [:]

    /// Finds "Camera uploads" and this iPhone's folder (an existing one from Drime's app if there is exactly one).
    func prepare(device preferred: String?) async throws {
        let api = DrimeAPI.shared
        if root == nil { root = try await api.folder(named: BackupEngine.cameraUploads, in: nil) }
        guard let root else { throw DrimeError.invalidResponse }
        albumOf = await Task.detached(priority: .utility) { Self.albumFolders() }.value
        if let preferred, !preferred.isEmpty { device = preferred; return }
        let existing = try await api.children(of: root, type: "folder")
        device = existing.count == 1 ? existing[0].name : Self.defaultDeviceName
    }

    /// Which album folder each photo is filed under. A photo in several albums goes to the smallest
    /// (the most specific one, e.g. "Paris 2024" rather than "Travel"); ties go alphabetically.
    nonisolated static func albumFolders() -> [String: String] {
        var albums: [(name: String, members: [String])] = []
        let o = PHFetchOptions()
        o.includeHiddenAssets = true
        for sub in [PHAssetCollectionSubtype.albumRegular, .albumSyncedAlbum, .albumImported] {
            PHAssetCollection.fetchAssetCollections(with: .album, subtype: sub, options: nil).enumerateObjects { c, _, _ in
                let name = folderName(c.localizedTitle ?? "")
                guard !name.isEmpty else { return }
                var ids: [String] = []
                PHAsset.fetchAssets(in: c, options: o).enumerateObjects { a, _, _ in ids.append(a.localIdentifier) }
                if !ids.isEmpty { albums.append((name, ids)) }
            }
        }
        albums.sort { $0.members.count != $1.members.count ? $0.members.count < $1.members.count
                                                           : $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        var out: [String: String] = [:]
        for a in albums { for id in a.members where out[id] == nil { out[id] = a.name } }
        return out
    }

    /// An album title as a Drime folder name.
    nonisolated static func folderName(_ title: String) -> String {
        var n = title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: "\\", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while n.hasPrefix(".") { n.removeFirst() }
        return String(n.prefix(120))
    }

    static var defaultDeviceName: String {
        let n = UIDevice.current.name.trimmingCharacters(in: .whitespaces)
        return n.isEmpty ? "iPhone" : n.replacingOccurrences(of: "/", with: "-")
    }

    /// Existing device folders in "Camera uploads" (for the picker in Backup).
    func deviceFolders() async throws -> [String] {
        let api = DrimeAPI.shared
        if root == nil { root = try await api.folder(named: BackupEngine.cameraUploads, in: nil) }
        guard let root else { return [] }
        return try await api.children(of: root, type: "folder").map(\.name).sorted()
    }

    /// "<iPhone>/<Album>" for a photo in an album, "<iPhone>" otherwise.
    func folder(for localID: String) async throws -> Folder {
        let parts = [device] + (albumOf[localID].map { [$0] } ?? [])
        return Folder(entry: try await folder(parts), path: parts.joined(separator: "/"))
    }

    /// The folder a file already backed up lives in (nil when it isn't known yet).
    func folder(beside entryID: Int64) async throws -> Folder? {
        guard let item = Ledger.shared.cloud[entryID] else { return nil }
        let parts = item.folder.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        return Folder(entry: try await folder(parts), path: item.folder)
    }

    private func folder(_ parts: [String]) async throws -> DrimeEntry {
        let key = parts.joined(separator: "/")
        if let f = folders[key] { return f }
        guard var parent = root else { throw DrimeError.notConnected }
        var path: [String] = []
        for p in parts {
            path.append(p)
            let k = path.joined(separator: "/")
            if let f = folders[k] { parent = f; continue }
            let f = try await DrimeAPI.shared.folder(named: p, in: parent)
            folders[k] = f
            parent = f
        }
        return parent
    }

    /// A name not yet taken in the folder (Drime would otherwise store a new version of the other file).
    func available(_ name: String, size: Int64, in folder: Folder) -> String {
        let taken = Set(Ledger.shared.cloud.values.filter { $0.parentID == folder.entry.id }.map { $0.name.lowercased() })
        guard taken.contains(name.lowercased()) else { return name }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for i in 1...999 {
            let n = "\(stem) (\(i))" + (ext.isEmpty ? "" : ".\(ext)")
            if !taken.contains(n.lowercased()) { return n }
        }
        return "\(stem)-\(UUID().uuidString.prefix(6))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    /// Every photo and video below "Camera uploads" (all phones), folder by folder, 1 000 per request.
    func listLibrary() async throws -> [CloudItem] {
        guard let root else { throw DrimeError.notConnected }
        var out: [CloudItem] = []
        var queue: [(DrimeEntry, String)] = [(root, "")]
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func date(_ s: String?) -> Date? { s.flatMap { f.date(from: $0) ?? plain.date(from: $0) } }
        while !queue.isEmpty {
            try Task.checkCancellation()
            let (dir, path) = queue.removeFirst()
            for e in try await DrimeAPI.shared.children(of: dir) {
                let sub = path.isEmpty ? e.name : "\(path)/\(e.name)"
                if e.isFolder { queue.append((e, sub)); folders[sub] = e; continue }
                let media = e.type == "image" || e.type == "video" || (e.mime?.hasPrefix("image/") ?? false) || (e.mime?.hasPrefix("video/") ?? false)
                guard media else { continue }
                let modified = e.clientLastModified.map { Date(timeIntervalSince1970: Double($0) / 1000) }
                out.append(CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: e.fileSize ?? 0, fileHash: e.fileHash,
                                     parentID: e.parentId, folder: path, mime: e.mime,
                                     captured: date(e.capturedAt) ?? modified, modified: modified ?? date(e.createdAt),
                                     thumbnail: e.thumbnailURL))
            }
        }
        return out
    }

    func reset() { root = nil; device = ""; folders = [:]; albumOf = [:] }
}
