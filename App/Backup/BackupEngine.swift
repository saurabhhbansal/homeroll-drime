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
    nonisolated static let cameraUploads = LocationRules.standard

    enum Phase: Equatable { case idle, scanning, uploading, done, failed(String) }

    var enabled = UserDefaults.standard.object(forKey: "backup.enabled") as? Bool ?? true { didSet { save() } }
    var wifiOnly = UserDefaults.standard.object(forKey: "backup.wifiOnly") as? Bool ?? true {
        didSet { save(); DrimeAPI.shared.allowsCellular = !wifiOnly }
    }
    var fullLibrary = UserDefaults.standard.bool(forKey: "backup.full") { didSet { save() } }
    var chargingOnly = UserDefaults.standard.bool(forKey: "backup.chargingOnly") { didSet { save(); schedule() } }
    /// Folder for this iPhone below "Camera uploads" (Drime's app names it after the phone), unless `BackupPlace` has another.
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
        if enabled { start() } else { browse() }
        schedule()
    }

    private(set) var pausedUntil = UserDefaults.standard.object(forKey: "backup.pausedUntil") as? Date
    var paused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    /// Items whose current version is not in Drime: exactly what `BackupPlan` lists, less what is done since
    /// (from the last run until this launch has looked itself).
    private(set) var pending = UserDefaults.standard.object(forKey: "backup.pending") as? Int
    /// The same items, newest first (for the list "Not Backed Up")
    private(set) var pendingItems: [String] = []
    @ObservationIgnored private var remaining: Set<String> = []
    @ObservationIgnored private var planned = false
    @ObservationIgnored private var plain: Set<String> = []

    var phase: Phase = .idle { didSet { keepAwake() } }
    /// This run's work: without items iOS is sending in the background or failed ones waiting for their next try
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
    var running: Bool { phase == .scanning || phase == .uploading }
    var background = 0
    /// Handed to iOS in this run (background): uploads on its own, recorded by `adopt`
    @ObservationIgnored var handedOff = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The next run was asked for by hand: it also tries items that failed lately
    @ObservationIgnored private var tryAll = false
    /// Someone waits for the result: a haptic tells it
    @ObservationIgnored private var asked = false
    @ObservationIgnored private var failuresInARow = 0
    /// Nothing more can be uploaded now (token rejected, Drime or iPhone full, no connection): why
    @ObservationIgnored private var stopReason: String?

    /// While backing up with the app open on the charger, the screen stays on (iOS stops uploads at auto-lock).
    func keepAwake() {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let plugged = UIDevice.current.batteryState == .charging || UIDevice.current.batteryState == .full
        // hiding many photos: iOS asks for them only while the app is in front
        let on = (running && plugged || PrivateHide.Progress.shared.running || FreeUp.shared.removing || RestoreOriginals.shared.running) && UIApplication.shared.applicationState == .active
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
        schedule()   // first: the next wake-up must not hang on this one ending well
        let end = TaskEnd(t)
        if connected, !paused { Task { await ShareInboxSender.shared.send() } }
        t.expirationHandler = { Task { @MainActor in
            if !LongWork.inFrontOrGranted { BackupEngine.shared.cancel(); AlbumSync.shared.stop() }
            end.now(false)
        } }
        let began = Date(), before = awayTotal
        Task {
            let agents = Task { await AgentCenter.refresh(seconds: 22) }   // changes AI assistants left in Drime
            let low = ProcessInfo.processInfo.isLowPowerModeEnabled
            let albums = Task { if !low { await AlbumSync.shared.wake(seconds: 22) } }   // new photos in synced shared albums
            if enabled, !paused, !running, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                hurried = true
                defer { hurried = false }
                start()
                let deadline = Date().addingTimeInterval(22)
                // `task`, not `running`: the run begins a moment after `start` (this cancelled it before it did anything)
                while task != nil || ShareInboxSender.shared.sending, Date() < deadline { try? await Task.sleep(for: .milliseconds(500)) }
                if !LongWork.inFrontOrGranted { cancel() }
            }
            await agents.value
            await albums.value
            BackgroundHistory.shared.add(.refresh, saved: awayTotal - before + handedOff, seconds: Int(Date().timeIntervalSince(began)))
            WorkStatus.publish()
            end.now(true)
        }
    }

    /// Tells iOS once that a background task is over.
    @MainActor private final class TaskEnd {
        private var task: BGTask?
        init(_ t: BGTask) { task = t }
        func now(_ ok: Bool) { task?.setTaskCompleted(success: ok); task = nil }
    }
    /// A wake-up of half a minute: long videos would only be started over and over
    @ObservationIgnored private var hurried = false

    /// Long run (minutes) when iOS decides: usually at night, on Wi-Fi, on the charger.
    private func handle(_ t: BGTask) {
        schedule()   // first: the next night must not hang on this one ending well
        let end = TaskEnd(t)
        LongWork.night = true
        let began = Date(), before = awayTotal
        let work = Task {
            if !ProcessInfo.processInfo.isLowPowerModeEnabled { await RestoreOriginals.shared.wake() }   // before anything else, if one is on its way
            // (with the backup off it only runs for the synced shared albums)
            if enabled, !paused, !ProcessInfo.processInfo.isLowPowerModeEnabled {
                // through `start`, so that `cancel` reaches it when iOS ends the time
                start()
                await task?.value
                await OptimizeStorage.shared.prepare(limit: 3000)
                if !Task.isCancelled { await PrivateHide.resume() }   // proven at night, removed when the app is opened
            }
            if !Task.isCancelled, !ProcessInfo.processInfo.isLowPowerModeEnabled { await AlbumSync.shared.wake(seconds: 20 * 60) }
            if enabled, !Task.isCancelled { await OfflineSync.shared.runAndWait() }
            BackgroundHistory.shared.add(.night, saved: awayTotal - before + handedOff, seconds: Int(Date().timeIntervalSince(began)))
            WorkStatus.publish()
            LongWork.night = false
            end.now(phase == .done || !enabled)
        }
        t.expirationHandler = { Task { @MainActor in
            LongWork.night = false
            if !LongWork.inFrontOrGranted {
                BackupEngine.shared.cancel(); OfflineSync.shared.stop(); PrivateHide.stop(); AlbumSync.shared.stop(); RestoreOriginals.shared.stop(); work.cancel()
            }
            end.now(false)
        } }
    }

    func schedule() {
        guard enabled || AlbumSync.shared.active || RestoreOriginals.shared.active, connected else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID); return }
        let r = BGProcessingTaskRequest(identifier: Self.taskID)
        r.requiresNetworkConnectivity = true
        r.requiresExternalPower = chargingOnly
        r.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(r)
        let q = BGAppRefreshTaskRequest(identifier: Self.refreshID)
        q.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        try? BGTaskScheduler.shared.submit(q)
    }

    var waitingForPower: Bool {
        guard chargingOnly else { return false }
        UIDevice.current.isBatteryMonitoringEnabled = true
        let state = UIDevice.current.batteryState
        return state != .charging && state != .full
    }

    var blocked: Bool {
        let network = Connectivity.shared
        return waitingForPower || (network.checked && (network.serverOffline || (wifiOnly && !network.previewNetworkOK)))
    }

    /// Backup off, as on an iPad that only shows what the iPhone backed up: Drime is still listed, nothing is uploaded.
    /// Every quarter of an hour at most, so new photos of the other device turn up (`now`: at once).
    func browse(now: Bool = false) {
        let net = Connectivity.shared
        guard !enabled, !RestoreOriginals.shared.running, Self.browses, connected, !needsConsent, task == nil, !running,
              !net.checked || (!net.serverOffline && (!wifiOnly || net.previewNetworkOK)),
              now || relist || HiddenSync.due || Date().timeIntervalSince(lastListing ?? .distantPast) > 15 * 60 else { return }
        task = Task {
            phase = .scanning
            do {
                try await prepareLayout()
                try await reconcileIfDue(force: true)
            } catch { Log.note("browse: Drime not listed – \((error as NSError).code)") }
            current = ""
            phase = .idle
            task = nil
            if enabled { start() }   // switched on meanwhile
        }
    }
    /// Never another device's folder: photos hidden here are still sent to Drime first
    private func prepareLayout() async throws {
        let layout = DrimeLayout.shared
        try await layout.prepare(device: !deviceFolder.isEmpty ? deviceFolder : layout.device.isEmpty ? DrimeLayout.defaultDeviceName : layout.device)
    }
    /// Another folder was chosen: from now on uploads go there. The old one stays part of the library.
    func locationChanged() async {
        invalidateListing(); relist = true
        try? await prepareLayout()
        WidgetFeeder.syncAccess()
        guard !needsConsent else { return }   // chosen before the first backup: nothing starts by itself
        if enabled {
            if running || task != nil { rerun = true } else { start() }
        } else { browse(now: true) }
    }
    /// Before the first run since the app was opened the folders in Drime are not known yet: hiding failed then.
    func openLayout() async {
        if DrimeLayout.shared.root == nil, connected, !needsConsent { try? await prepareLayout() }
    }
    /// The self-test lists Drime itself
    static var browses = true

    func runIfDue() {
        if !enabled { browse(); return }
        guard enabled, connected, !paused, !running, !needsConsent,
              Date().timeIntervalSince(lastRun ?? .distantPast) > 30 else { return }
        start()
    }

    func libraryChanged() {
        guard enabled, connected, !paused, !needsConsent else { return }
        if running { rerun = true } else { start() }
    }

    func start() {
        guard !running, !paused, connected, task == nil, !blocked, !RestoreOriginals.shared.running else { return }
        task = Task {
            defer {
                task = nil
                // Resume or Back Up Now was tapped while a stopped run was still ending
                if rerun, UIApplication.shared.applicationState == .active { rerun = false; start() }
            }
            guard !Task.isCancelled else { return }
            // Keep going for a while when the app goes to the background; what is not finished comes next time.
            var bg = UIBackgroundTaskIdentifier.invalid
            bg = UIApplication.shared.beginBackgroundTask(withName: "backup") {
                // iOS gave it more time than these seconds (`LongWork`)
                if LongWork.shared.granted || LongWork.night { UIApplication.shared.endBackgroundTask(bg); bg = .invalid; return }
                LongWork.shared.outOfTime()
                BackupEngine.shared.cancel()
            }
            // still at it after a moment (a short check needs no more than those seconds)
            let longer = Task { try await Task.sleep(for: .seconds(3)); LongWork.shared.carryOn() }
            defer { longer.cancel() }
            await run()
            while rerun, !Task.isCancelled { rerun = false; await run() }
            if asked, !Task.isCancelled, UIApplication.shared.applicationState == .active {
                if case .failed = phase { Haptics.warning() }
                else if phase == .done { if failed > 0 { Haptics.warning() } else { Haptics.success() } }
            }
            if !rerun { asked = false }
            if bg != .invalid { UIApplication.shared.endBackgroundTask(bg); bg = .invalid }
        }
    }

    /// "Back Up Now": everything not in Drime, also items that failed a moment ago.
    func startNow() {
        tryAll = true; asked = true
        if running || task != nil { rerun = true; return }
        guard enabled, connected, !paused, !blocked else { tryAll = false; asked = false; Haptics.warning(); return }
        start()
    }

    /// One failed item again (with whatever else is due).
    func retry(_ lid: String) {
        BackupIssues.shared.retrySoon(lid)
        asked = true
        if running || task != nil { rerun = true; return }
        guard enabled, connected, !paused, !blocked else { asked = false; Haptics.warning(); return }
        start()
    }

    func pause(for seconds: TimeInterval = 24 * 3600) {
        pausedUntil = Date(timeIntervalSinceNow: seconds)
        UserDefaults.standard.set(pausedUntil, forKey: "backup.pausedUntil")
        cancel()
        BackgroundUploader.shared.cancelAll()
        background = 0
    }

    #if DEBUG
    func demo(_ s: String) {
        total = 988; finished = 312; lastRun = Date(timeIntervalSinceNow: -300)
        switch s {
        case "uploading": phase = .uploading; LongWork.shared.begin(total)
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
        startNow()
    }

    func cancel() { task?.cancel() }

    // MARK: Run

    func run() async {
        guard !running, !paused, enabled, connected, !blocked else { return }
        let everything = tryAll
        tryAll = false
        total = 0; finished = 0; uploaded = 0; duplicates = 0; failed = 0; current = ""; handedOff = 0
        uploadedOriginals = 0; uploadedCompanions = 0; failuresInARow = 0; stopReason = nil
        phase = .scanning
        DrimeAPI.shared.allowsCellular = !wifiOnly
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard auth == .authorized || auth == .limited else {
            phase = .failed(String(localized: "Kein Zugriff auf Fotos – in den Einstellungen erlauben.")); return
        }
        do {
            try await DrimeLayout.shared.prepare(device: deviceFolder.isEmpty ? nil : deviceFolder)
            if deviceFolder.isEmpty {   // the first backup: go on the way the folder is sorted already
                deviceFolder = DrimeLayout.shared.device
                try await BackupPlace.shared.adoptFolders()
            }
            try await reconcileIfDue()
            if DrimeLayout.shared.missing { throw BackupError.folderGone }
        } catch is CancellationError {
            phase = .idle; return
        } catch let e as URLError where e.code == .cancelled {
            phase = .idle; return
        } catch {
            phase = .failed(error.localizedDescription); return
        }
        await Self.sweepLeftovers()

        let plan = await makePlan()
        guard !Task.isCancelled else { phase = .idle; return }
        await apply(plan)
        // App open: what iOS has not begun to send in the background is sent now instead (iOS may hold it for hours,
        // and those items stood there as "pending" however often a backup was started).
        let inFlight = LongWork.inFrontOrGranted
            ? await BackgroundUploader.shared.takeBack(due: remaining)
            : await BackgroundUploader.shared.activeLocalIDs()
        background = inFlight.count
        let issues = BackupIssues.shared.all, now = Date()
        let due = plan.items.filter { !inFlight.contains($0.lid) && (everything || issues[$0.lid]?.due(now) ?? true) }
        // In the background the time may end at any moment: photos first and short videos before long ones. One long video
        // at the front was started anew on every wake-up, and nothing behind it was ever sent.
        let list = LongWork.inFront ? due : BackupRules.forShortTime(due, hurried: hurried, seconds: \.seconds)
        total = list.count
        if total > 0 { phase = .uploading; LongWork.shared.begin(total) }
        var next = 0
        var heldVideos: [BackupPlan.Item] = []
        func take(videosRunning: Int) -> BackupPlan.Item? {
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
                while !stop, !Task.isCancelled, !blocked,
                      active < (LongWork.inFrontOrGranted ? Self.parallelUploads : 1),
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
        if !Task.isCancelled, !blocked {
            lastRun = Date(); UserDefaults.standard.set(lastRun, forKey: "backup.lastRun")
        }
        publishPending()
        if let stopReason { phase = .failed(stopReason) }
        else if Task.isCancelled || (blocked && finished < total) { phase = .idle }
        else { phase = .done }   // items that failed keep their reason (BackupIssues)
        LocalPending.shared.refresh()
        PhotoIndex.shared.ledgerChanged()
        WorkStatus.publish()
        toldIfDone()
        // a few more items ready for Free Up Space (the night run does the bulk)
        if UIApplication.shared.applicationState == .active, !Task.isCancelled { Task { await OptimizeStorage.shared.prepare(limit: 100) } }
    }

    // MARK: What is left

    private func makePlan() async -> BackupPlan {
        // Counted as backed up by an earlier version although only the picture of the Live Photo is in Drime
        let cloud = Ledger.shared.cloud
        var halves = Set<String>()
        for r in Ledger.shared.records.values where r.alternateOnly == true && !r.freed && r.liveEntryID == nil {
            if let v = r.alternates?.compactMap({ cloud[$0] }).first(where: \.isVideo) {
                guard cloud[r.entryID]?.isVideo == false else { continue }
                var x = r
                x.liveEntryID = v.entryID; x.liveEntryHash = v.hash; x.alternates = r.alternates?.filter { $0 != v.entryID }
                Ledger.shared.save(x)
            } else { halves.insert(r.localID) }
        }
        return await BackupPlan.make(records: Ledger.shared.records, standIns: Ledger.shared.markedCopies.union(Ledger.shared.standIns.keys),
                              halves: halves, cutoff: fullLibrary ? nil : importCutoff, plain: plain)
    }

    private func apply(_ plan: BackupPlan) async {
        plain = plan.plain
        remaining = Set(plan.items.map(\.lid))
        pendingItems = plan.items.map(\.lid)
        planned = true
        BackupIssues.shared.keep(only: remaining)
        publishPending()
        if plan.copies > 0 { Log.note("backup: \(plan.copies) compressed copies without a record left out") }
        // favorites, albums, reverted edits: nothing to upload, only to note
        for (i, n) in plan.noted.enumerated() {
            if var r = Ledger.shared.record(local: n.lid), !r.freed, r.modified < n.modified {
                r.modified = n.modified; r.editedEntryID = nil; r.editedEntryHash = nil; r.editedModified = nil
                Ledger.shared.save(r)
            }
            if i % 50 == 49 { await Task.yield() }
        }
    }

    /// Counts again without uploading (Backup opened): deleted or changed items since the last run.
    func refreshPending() async {
        let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !running, connected, auth == .authorized || auth == .limited else { return }
        let plan = await makePlan()
        guard !running else { return }
        await apply(plan)
    }

    private func publishPending() {
        guard planned else { return }
        if pending != remaining.count { pending = remaining.count }
        UserDefaults.standard.set(remaining.count, forKey: "backup.pending")
        if pendingItems.count != remaining.count { pendingItems = pendingItems.filter { remaining.contains($0) } }
    }

    /// In Drime now (or gone from the library, or never meant to go there)
    private func settled(_ lid: String) {
        BackupIssues.shared.clear(lid)
        if remaining.remove(lid) != nil { pending = remaining.count }
    }

    /// Backs these items up now, in the foreground (Hide needs them in Drime before they leave Photos).
    /// Waits for an upload of the same item that is already under way. Returns the ones whose current version is
    /// in Drime afterwards.
    func backUpNow(_ lids: [String]) async -> Set<String> {
        await openLayout()
        func fetch(_ lid: String) -> PHAsset? {
            PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        }
        /// Those whose current version is in Drime
        func done() async -> Set<String> {
            Set(await PhotoIndex.assets(lids).filter { currentVersionBackedUp($0) }.map(\.localIdentifier))
        }
        let before = await done()
        if before.count == Set(lids).count { return before }
        if connected, !needsConsent {
            for lid in lids where !before.contains(lid) {
                guard !Task.isCancelled, let a = fetch(lid), !currentVersionBackedUp(a) else { continue }
                var waited = 0
                while uploading[lid] != nil, waited < 1200, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(500)); waited += 1 }
                if currentVersionBackedUp(a) { continue }
                let res = PHAssetResource.assetResources(for: a)
                uploading[lid] = 0
                defer { uploading[lid] = nil }
                do {
                    if Ledger.shared.record(local: lid) != nil { _ = try await backupEdit(a, res) }
                    else { _ = try await backup(a, res, handOffAllowed: false) }
                    settled(lid); publishPending()
                } catch {
                    HideWatch.shared.failed(lid, error)
                    Log.note("backup now: not backed up – \(error.localizedDescription)")
                }
            }
        }
        return await done()
    }

    /// The record says "backed up", but Drime could not prove its file: sent again unless Drime still has these bytes.
    func backUpAgain(_ a: PHAsset) async -> Bool {
        await openLayout()
        if uploading[a.localIdentifier] == nil { uploading[a.localIdentifier] = 0 }
        defer { uploading[a.localIdentifier] = nil }
        do {
            _ = try await again(a, PHAssetResource.assetResources(for: a))
            return true
        } catch {
            HideWatch.shared.failed(a.localIdentifier, error)
            Log.note("backup again: not backed up – \(error.localizedDescription)")
            return false
        }
    }

    private func again(_ a: PHAsset, _ res: [PHAssetResource]) async throws -> Bool {
        let old = Ledger.shared.record(local: a.localIdentifier)
        let isNew = try await backup(a, res, handOffAllowed: false)
        if let old, var r = Ledger.shared.record(local: a.localIdentifier) {
            // the photo's other forms in Drime stay part of it (they would show as items of their own)
            r.files = old.files; r.frames = old.frames
            let others = Set(old.entries).subtracting(r.entries)
            if !others.isEmpty { r.alternates = others.sorted() }
            Ledger.shared.save(r)
        }
        return isNew
    }

    /// Hide: uploads the files of a photo that the backup leaves out, and all files of the other frames of its burst.
    /// What Drime has already is not sent again (what lies in its trash is: `trashed`). The record knows each file before it
    /// is sent, so none ever shows as a photo of its own.
    func backUpParts(_ a: PHAsset, others: [PHAsset], trashed: Set<Int64>) async throws {
        let lid = a.localIdentifier
        guard let first = Ledger.shared.record(local: lid) else { throw BackupError.noOriginal }
        let old = first.files ?? []
        var files: [PhotoFile] = []
        func save(_ list: [PhotoFile], _ frames: [PhotoFrame]?) throws {
            guard var r = Ledger.shared.record(local: lid) else { throw BackupError.noOriginal }
            r.files = list.isEmpty ? nil : list; r.frames = frames
            if r != Ledger.shared.record(local: lid) { Ledger.shared.save(r) }
        }
        var folder: DrimeLayout.Folder?
        for (n, asset) in ([a] + others).enumerated() {
            let res = PHAssetResource.assetResources(for: asset)
            // iOS is still making the final picture (right after it was taken)
            guard !res.isEmpty, !res.contains(where: { $0.type.rawValue == PhotoFile.Kind.proxy }) else { throw BackupError.noOriginal }
            let name = res.first { $0.type == .photo || $0.type == .video }?.originalFilename ?? first.name
            for x in res where n > 0 || !PhotoParts.inBackup(x.type.rawValue, first, video: a.mediaType == .video) {
                if folder == nil { folder = try await DrimeLayout.shared.folder(for: a) }
                guard let folder else { throw BackupError.noOriginal }
                let sent = try await send(x, of: asset, folder: folder, network: true, kind: "part", assetID: first.assetID, name: name, not: trashed) { sha in
                    try save(files + [PhotoFile(frame: n, type: x.type.rawValue, sha: sha, name: x.originalFilename)] + old, first.frames)
                }
                files.append(PhotoFile(frame: n, type: x.type.rawValue, entry: sent.entry.id, hash: sent.entry.hash, sha: sent.sha256, name: x.originalFilename,
                                       mine: sent.isNew || PhotoFile.isPart(sent.entry.name, sha: sent.sha256)))
                try save(files + old, first.frames)
            }
        }
        try save(files, others.isEmpty ? nil : others.map(PhotoParts.frame))
        // left by an earlier try, before the photo was edited: nobody needs them
        let now = Set(files.map(\.entry))
        await PhotoParts.trash(first.hideEntries.subtracting(now))
    }

    /// Not about this item: every other one would fail too
    nonisolated static func stops(_ e: Error) -> Bool {
        guard let d = e as? DrimeError else { return false }
        if case .http(401, _) = d { return true }
        return d == .storageFull || d == .notConnected
    }

    nonisolated static func reason(_ e: Error) -> (kind: BackupIssue.Kind, text: String) {
        if let b = e as? BackupError {
            switch b {
            case .noOriginal: return (.file, "Photos has no original file for this item")
            case .onlyInICloud, .stalled: return (.icloud, "The original is in iCloud and couldn’t be downloaded")
            case .folderGone: return (.server, b.localizedDescription)
            }
        }
        if let d = e as? DrimeError {
            switch d {
            case .http(let c, _) where c == 429 || c >= 500: return (.server, d.localizedDescription)
            case .http, .tooLarge, .integrity: return (.file, d.localizedDescription)
            case .notConnected, .storageFull, .invalidResponse: return (.server, d.localizedDescription)
            }
        }
        let ns = e as NSError
        return BackupRules.reason(domain: ns.domain, code: ns.code, text: ns.localizedDescription)
    }

    private func note(_ e: Error, _ lid: String, name: String) {
        let why = Self.reason(e)
        BackupIssues.shared.add(lid, name: name, kind: why.kind, reason: why.text)
        Log.note("backup: item failed – \(why.kind.rawValue)")
    }

    /// One item. true = stop the run (paused, cancelled, token rejected, Drime full, no connection).
    private func backupOne(_ p: BackupPlan.Item) async -> Bool {
        let a = PHAsset.fetchAssets(withLocalIdentifiers: [p.lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        // deleted since the plan was made, or recorded meanwhile (a background upload arrived)
        guard let a, p.half || !currentVersionBackedUp(a) else { settled(p.lid); finished += 1; return false }
        let res = PHAssetResource.assetResources(for: a)
        let name = res.first?.originalFilename ?? ""
        // a freed item's compressed copy (Photos may report it before the ledger knows it, or after a reinstall)
        if res.contains(where: { StandIn.isMarked($0.originalFilename) }) { settled(p.lid); finished += 1; return false }
        current = name
        uploading[p.lid] = 0
        LocalPending.shared.progressChanged(p.lid)
        defer { uploading[p.lid] = nil; LocalPending.shared.progressChanged(p.lid) }
        do {
            let isNew = try await (p.half ? again(a, res) : p.edited ? backupEdit(a, res) : backup(a, res))
            if isNew { uploaded += 1; countAway() } else { duplicates += 1 }
            failuresInARow = 0
            settled(p.lid)
        } catch is BackgroundUploader.HandedOff {
            handedOff += 1; background += 1   // iOS sends it; `adopt` records it when done
        } catch is BackgroundUploader.TakenBack {
            // nothing wrong with the item: the next run sends it
        } catch where Task.isCancelled {
            return true   // paused or out of time: the item simply stays due
        } catch {
            finished += 1
            if Self.stops(error) {
                stopReason = error.localizedDescription
                if error as? DrimeError == .storageFull { Notices.stopped(error.localizedDescription) }
                return true
            }
            failed += 1
            failuresInARow += 1
            note(error, p.lid, name: name)
            let why = Self.reason(error)
            if BackupRules.endsRun(why.kind, inARow: failuresInARow) { stopReason = why.text; return true }
            return false
        }
        finished += 1
        return false
    }

    /// iOS could not send an upload handed to it: the item stays due, with the reason.
    func handOffFailed(_ e: Error, meta: BackgroundUploader.Meta) {
        background = max(0, background - 1)
        guard Ledger.shared.record(local: meta.localID) == nil else { return }
        note(e, meta.localID, name: "")
    }

    /// An upload iOS held until its token or address had run out: no failure of the item, which stays due. The next run
    /// sends it (at once if the app is open).
    func takenBack() {
        background = max(0, background - 1)
        Log.note("backup: an upload iOS held for too long is due again")
        if UIApplication.shared.applicationState == .active { libraryChanged() }
    }

    /// New item: original (+ Live Photo motion, + rendition if edited). true = something was uploaded.
    private func backup(_ a: PHAsset, _ res: [PHAssetResource], handOffAllowed: Bool = true) async throws -> Bool {
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) ?? res.first(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo })
                ?? res.first(where: { r in UTType(r.uniformTypeIdentifier).map { $0.conforms(to: .image) || $0.conforms(to: .movie) } ?? false })
        else { throw BackupError.noOriginal }
        let network = importCutoff.map { (a.creationDate ?? .distantPast) >= $0 } ?? true
        let lid = a.localIdentifier, account = DrimeAccountStore.account?.id
        let before = PhotoParts.predecessor(of: a)
        let assetID = Ledger.shared.record(local: lid)?.assetID ?? before?.assetID ?? PhotoIndex.assetID(forLocal: lid)
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        let folder = try await DrimeLayout.shared.folder(for: a)

        // a plain photo or video (no motion, no edit) can go to iOS in the background without waiting for it
        let plain = handOffAllowed && !a.mediaSubtypes.contains(.photoLive) && !res.contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
        let photo = try await send(main, of: a, folder: folder, network: network, kind: "main", assetID: assetID, handOff: plain)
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
        // disconnected meanwhile, or another account: nothing about it may get into that one's ledger
        guard DrimeAccountStore.account?.id == account else { throw BackgroundUploader.TakenBack() }
        var r = BackupRecord(localID: lid, assetID: assetID, modified: (a.modificationDate ?? taken).timeIntervalSince1970,
                             entryID: photo.entry.id, entryHash: photo.entry.hash, sha256: photo.sha256, size: photo.size,
                             name: photo.entry.name)
        r.liveEntryID = live?.entry.id; r.liveEntryHash = live?.entry.hash
        r.editedEntryID = edited?.entry.id; r.editedEntryHash = edited?.entry.hash
        r.editedModified = edited != nil ? r.modified : nil
        r.verified = photo.verified
        r.sent = [photo, live, edited].compactMap { $0 }.map { FileProof(entry: $0.entry.id, sha: $0.sha256) }
        r.kept = (Ledger.shared.record(local: lid) ?? before)?.kept
        PhotoParts.take(over: before, &r)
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
        if folder == nil { folder = try await DrimeLayout.shared.folder(for: a) }
        guard let folder else { return false }
        let main = res.first { $0.type == (a.mediaType == .video ? .video : .photo) }
        let sent = try await send(full, of: a, folder: folder, network: true, kind: "edited", assetID: r.assetID,
                                  name: Self.editedName(main?.originalFilename ?? r.name, full.originalFilename))
        // (a duplicate made in Photos shares the file: then it stays)
        if let old = r.editedEntryID, old != sent.entry.id,
           !Ledger.shared.records.values.contains(where: { $0.localID != r.localID && $0.entries.contains(old) }) {
            try? await DrimeAPI.shared.trash([old])
        }
        r.editedEntryID = sent.entry.id; r.editedEntryHash = sent.entry.hash; r.editedModified = mod; r.modified = mod
        r.sent = (r.sent ?? []).filter { $0.entry == r.entryID || $0.entry == r.liveEntryID } + [FileProof(entry: sent.entry.id, sha: sent.sha256)]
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
                      assetID: String, name: String? = nil, handOff: Bool = false, not trashed: Set<Int64> = [],
                      sending: ((String) throws -> Void)? = nil) async throws -> Sent {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file) }
        let id = a.localIdentifier
        do { try await Self.export(res, to: file, network: network) { HideWatch.shared.moved(id) } }
        catch {
            if Task.isCancelled { throw CancellationError() }
            // some items' file can't be read as a resource, but Photos hands out the original's data
            guard kind == "main", a.mediaType == .image, !(error is BackupError),
                  await Self.exportData(a, to: file, network: network) else { throw network ? error : BackupError.onlyInICloud }
        }
        let (sha, size, cid) = try await Task.detached(priority: .utility) { () -> (String, Int64, String?) in
            let (h, s) = try BackupEngine.sha256(of: file)
            return (h, s, BackupEngine.contentIdentifier(file))
        }.value
        let api = DrimeAPI.shared
        if let e = try await api.existing(sha256: sha), !trashed.contains(e.id), try await !liesInTrash(e.id) {
            return Sent(entry: e, sha256: sha, size: size, isNew: false, verified: e.fileHash == sha, contentID: cid)
        }
        let type = UTType(res.uniformTypeIdentifier)
        let wanted = BackupRules.uploadName(name ?? res.originalFilename, ext: type?.preferredFilenameExtension,
                                            fallback: "IMG_\(assetID.prefix(8))")
        try sending?(sha)
        let part = kind == "part"
        let filename = part ? PhotoFile.nameInDrime(name ?? "", res.originalFilename, sha: sha)
            : DrimeLayout.shared.available(wanted, size: size, in: folder)
        let mime = type?.preferredMIMEType ?? "application/octet-stream"
        let taken = a.creationDate ?? Date()
        let up = DrimeAPI.Upload(file: file, name: filename, size: size, mime: mime, parentID: folder.entry.id, sha256: sha,
                                 lastModified: Int64(taken.timeIntervalSince1970 * 1000), workspace: folder.entry.workspaceId ?? 0)
        let lid = a.localIdentifier
        let entry: DrimeEntry
        if size >= DrimeAPI.multipartCutoff {
            entry = try await api.multipartUpload(up) { p in Task { @MainActor in BackupEngine.shared.setProgress(lid, p) } }
        } else {
            let body = BackgroundUploader.bodies.appendingPathComponent(UUID().uuidString)
            let meta = BackgroundUploader.Meta(localID: lid, assetID: assetID, kind: kind, body: body.path, sha256: sha, size: size,
                                               folder: folder.path, modified: (a.modificationDate ?? taken).timeIntervalSince1970,
                                               account: DrimeAccountStore.account?.id)
            entry = try await BackgroundUploader.shared.upload(up, meta: meta, handOff: handOff)
        }
        // (a part of a hidden photo is never listed)
        if !part {
            Ledger.shared.addCloud(CloudItem(entryID: entry.id, hash: entry.hash, name: entry.name, size: size, fileHash: sha,
                                             parentID: folder.entry.id, folder: folder.path, mime: mime, captured: taken,
                                             modified: taken, thumbnail: nil, workspace: folder.entry.workspaceId == 0 ? nil : folder.entry.workspaceId))
        }
        if part, type?.conforms(to: .image) != true, type?.conforms(to: .movie) != true {
            return Sent(entry: entry, sha256: sha, size: size, isNew: true, verified: false, contentID: cid)
        }
        // Capture date and place for Drime's photo timeline and map (Drime reads EXIF in the browser, not from API uploads).
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: taken)]
        if let l = a.location?.coordinate { exif["latitude"] = l.latitude; exif["longitude"] = l.longitude }
        if a.pixelWidth > 0 { exif["ImageWidth"] = a.pixelWidth; exif["ImageHeight"] = a.pixelHeight }
        try? await api.setMetadata(entry.id, lastModified: Int64(taken.timeIntervalSince1970 * 1000), exif: exif, livePhotoCID: nil)
        return Sent(entry: entry, sha256: sha, size: size, isNew: true, verified: false, contentID: cid)
    }

    /// Drime may name a file that lies in its trash (deleted here, then recovered in Photos): that is no backup, it goes away
    /// for good. What is in the listing is not in the trash; only for anything else the trash is read.
    private func liesInTrash(_ entry: Int64) async throws -> Bool {
        if Ledger.shared.cloud[entry] != nil { return false }
        if let t = trash, Date().timeIntervalSince(t.read) < 120 { return t.ids.contains(entry) }
        let ids = Set(try await DrimeAPI.shared.trashedMedia(all: true).map(\.id))
        trash = (Date(), ids)
        return ids.contains(entry)
    }
    @ObservationIgnored private var trash: (read: Date, ids: Set<Int64>)?

    /// Copies a file out of Photos. PhotoKit offers no time limit and sometimes never answers for originals in iCloud –
    /// one such item kept a run (and every run after it) waiting. Nothing arriving for 5 minutes counts as failed.
    nonisolated static func export(_ res: PHAssetResource, to file: URL, network: Bool, stall: TimeInterval = 300, moved: (@Sendable () -> Void)? = nil) async throws {
        try await MediaSource.write(res, to: file, network: network, stall: stall, progress: { _ in moved?() }, moved: moved)
    }

    /// The bytes of a file in Photos, piece by piece. Ends when nothing has come for `stall` seconds, and cancels the request then.
    nonisolated static func read(_ res: PHAssetResource, network: Bool, stall: TimeInterval, loading: (@Sendable (Double) -> Void)? = nil,
                                 _ piece: @escaping @Sendable (Data) -> Void) async throws {
        let wait = ExportWait(), request = ReadRequest()
        defer { request.cancel() }   // (nothing to cancel once it has ended by itself)
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                wait.begin(c)
                Task.detached(priority: .utility) {
                    guard !wait.ended else { return }
                    let o = PHAssetResourceRequestOptions()
                    o.isNetworkAccessAllowed = network
                    o.progressHandler = { p in wait.moved(); loading?(p) }
                    request.set(PHAssetResourceManager.default().requestData(for: res, options: o) { d in
                        wait.moved()
                        if !wait.ended { piece(d) }
                    } completionHandler: { wait.end($0) })
                }
                Task.detached(priority: .utility) {
                    while !wait.ended {
                        try? await Task.sleep(for: .seconds(min(2, stall)))
                        if wait.idle > stall { wait.end(BackupError.stalled) }
                    }
                }
            }
        } onCancel: { wait.end(CancellationError()) }
    }

    nonisolated private static func exportData(_ a: PHAsset, to file: URL, network: Bool) async -> Bool {
        let o = PHImageRequestOptions()
        o.version = .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = network
        // whoever comes first, Photos or the clock
        final class Box: @unchecked Sendable { var data: Data? }
        let box = Box(), wait = ExportWait()
        try? await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            wait.begin(c)
            PHImageManager.default().requestImageDataAndOrientation(for: a, options: o) { d, _, _, _ in
                if !wait.ended { box.data = d }
                wait.end(nil)
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + (network ? 180 : 20)) { wait.end(BackupError.stalled) }
        }
        guard let d = box.data, !d.isEmpty else { return false }
        return (try? d.write(to: file)) != nil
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
        await Task.detached(priority: .utility) { TempFiles.sweep(uploads: active) }.value
    }

    /// A background upload finished while the app was not running: record it (photos without motion/edit only;
    /// the rest is matched by hash on the next run, nothing is uploaded twice).
    func adopt(_ e: DrimeEntry, meta: BackgroundUploader.Meta) {
        background = max(0, background - 1)
        if meta.kind == "part" { PhotoParts.arrived([meta.sha256: (e.id, e.hash)]); return }   // of a photo being hidden: never listed
        Ledger.shared.addCloud(CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: meta.size, fileHash: meta.sha256,
                                         parentID: e.parentId, folder: meta.folder, mime: e.mime, captured: nil, modified: nil, thumbnail: nil,
                                         workspace: meta.storage?.workspace.flatMap { $0 == 0 ? nil : $0 } ?? e.workspaceId.flatMap { $0 == 0 ? nil : $0 }))
        guard meta.kind == "main", Ledger.shared.record(local: meta.localID) == nil,
              let a = PHAsset.fetchAssets(withLocalIdentifiers: [meta.localID], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
        else { return }
        let res = PHAssetResource.assetResources(for: a)
        guard !a.mediaSubtypes.contains(.photoLive), !res.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) else { return }
        var r = BackupRecord(localID: meta.localID, assetID: meta.assetID, modified: meta.modified, entryID: e.id,
                             entryHash: e.hash, sha256: meta.sha256, size: meta.size, name: e.name)
        r.sent = [FileProof(entry: e.id, sha: meta.sha256)]
        PhotoParts.take(over: PhotoParts.predecessor(of: a), &r)
        Ledger.shared.save(r)
        // what `send` does after an upload it waited for: capture date and place for Drime's timeline and map
        let taken = a.creationDate ?? Date()
        var exif: [String: Any] = ["DateTimeOriginal": ISO8601DateFormatter().string(from: taken)]
        if let l = a.location?.coordinate { exif["latitude"] = l.latitude; exif["longitude"] = l.longitude }
        if a.pixelWidth > 0 { exif["ImageWidth"] = a.pixelWidth; exif["ImageHeight"] = a.pixelHeight }
        nonisolated(unsafe) let fields = exif
        Task { try? await DrimeAPI.shared.setMetadata(e.id, lastModified: Int64(taken.timeIntervalSince1970 * 1000), exif: fields, livePhotoCID: nil) }
        PhotoIndex.shared.ledgerChanged()
        settled(meta.localID)
        if planned { publishPending() }
        else if let p = pending, p > 0 { pending = p - 1; UserDefaults.standard.set(p - 1, forKey: "backup.pending") }
        if UIApplication.shared.applicationState != .active { BackgroundHistory.shared.add(.delivered, saved: 1) }
        countAway(); toldIfDone()
        LongWork.shared.arrived()
        WorkStatus.publish()
    }

    /// Saved in Drime since the app was last in front
    @ObservationIgnored var savedAway = UserDefaults.standard.integer(forKey: "backup.savedAway") {
        didSet { UserDefaults.standard.set(savedAway, forKey: "backup.savedAway") }
    }
    private func countAway() { if UIApplication.shared.applicationState != .active { savedAway += 1; awayTotal += 1 } }
    /// The same since the app was started (`BackgroundHistory`)
    @ObservationIgnored private(set) var awayTotal = 0
    /// The last one arrived with the app closed
    private func toldIfDone() {
        guard pending == 0, background == 0, savedAway > 0, UIApplication.shared.applicationState != .active else { return }
        Notices.finished(savedAway); savedAway = 0
    }

    // MARK: Matching what is already in Drime

    @ObservationIgnored private var lastListing = UserDefaults.standard.object(forKey: "backup.lastListing") as? Date

    /// List again whatever the time: another folder belongs to the library
    @ObservationIgnored private var relist = false

    /// A recovered file may be back under Camera uploads. Include it at the next normal sync.
    func invalidateListing() {
        lastListing = nil
        UserDefaults.standard.removeObject(forKey: "backup.lastListing")
    }

    /// List "Camera uploads" (every phone's folder) and every other folder backups went to at most every 6 hours and link iPhone items to the files there.
    func reconcileIfDue(force: Bool = false) async throws {
        if !force, !relist, !HiddenSync.due, let l = lastListing, Date().timeIntervalSince(l) < 6 * 3600 { return }
        current = String(localized: "Checking what is already in Drime …")
        relist = false
        let items: [CloudItem]
        do { items = try await DrimeLayout.shared.listLibrary() } catch { relist = true; throw error }
        try await HiddenSync.beforeListing(items)   // hidden photos are known before anything of it is shown
        var listed: [String: (entry: Int64, hash: String)] = [:]
        for i in items { if let h = i.fileHash { listed[h] = (i.entryID, i.hash) } }
        PhotoParts.arrived(listed)
        Ledger.shared.replaceCloud(items)
        lastListing = Date(); UserDefaults.standard.set(lastListing, forKey: "backup.lastListing")
        await adoptStandIns()
        await matchByNameAndSize(items)
        await matchAlternates(items)
        await HiddenSync.sync()   // with the records matched above
        PhotoIndex.shared.ledgerChanged()
        current = ""
    }

    /// Name + exact byte size, like Drime's app recognises its own uploads – no file reads, no uploads.
    /// The hash is still checked against Drime before "Free Up Space" removes anything.
    private func matchByNameAndSize(_ items: [CloudItem]) async {
        let account = DrimeAccountStore.account?.id
        let known = Set(Ledger.shared.records.keys).union(Ledger.shared.standIns.keys).union(Ledger.shared.markedCopies)
        let found = await Task.detached(priority: .utility) { () -> [(record: BackupRecord, burst: Bool)] in
            var byKey: [String: CloudItem] = [:]
            // Drime's own app may have uploaded compressed copies: never a photo's original
            for c in items where !StandIn.isMarked(c.name) { byKey["\(c.name.lowercased())|\(c.size)"] = c }
            var out: [(record: BackupRecord, burst: Bool)] = []
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                guard !known.contains(a.localIdentifier) else { return }
                autoreleasepool {
                    let res = PHAssetResource.assetResources(for: a)
                    let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
                    guard let main = res.first(where: { $0.type == mainType }), !StandIn.isMarked(main.originalFilename),
                          let size = main.bytes,
                          let c = byKey["\(main.originalFilename.lowercased())|\(size)"] else { return }
                    var r = BackupRecord(localID: a.localIdentifier, assetID: PhotoIndex.assetID(forLocal: a.localIdentifier),
                                         modified: (a.modificationDate ?? a.creationDate ?? Date()).timeIntervalSince1970,
                                         entryID: c.entryID, entryHash: c.hash, sha256: c.fileHash, size: c.size, name: c.name)
                    if a.mediaSubtypes.contains(.photoLive) {
                        // motion not in Drime yet → back up normally (the still is then found by its hash)
                        guard let pv = res.first(where: { $0.type == .pairedVideo }),
                              let ps = pv.bytes,
                              let v = byKey["\(pv.originalFilename.lowercased())|\(ps)"] else { return }
                        r.liveEntryID = v.entryID; r.liveEntryHash = v.hash
                    }
                    if res.contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) {
                        r.modified = 0   // edited: the rendition is uploaded by the next run
                    }
                    out.append((r, a.burstIdentifier != nil))
                }
            }
            return out
        }.value
        // Reading the library took a while: what was recorded meanwhile (hidden, freed, uploaded) is newer than this
        await inPortions(found, of: account) { f in
            guard Ledger.shared.record(local: f.record.localID) == nil else { return }
            if f.burst { PhotoParts.save(new: f.record) } else { Ledger.shared.save(f.record) }
        }
    }

    /// Thousands of records: a few hundred at a time as one write, and the app stays usable in between.
    private func inPortions<T>(_ list: [T], of account: Int64?, _ save: (T) -> Void) async {
        for start in stride(from: 0, to: list.count, by: 200) {
            guard DrimeAccountStore.account?.id == account else { return }
            Ledger.shared.together { list[start..<min(list.count, start + 200)].forEach(save) }
            await Task.yield()
        }
    }

    /// The compressed copies Free Up Space left in Photos ("… (Drime preview)") that no record knows – after a
    /// reinstall (empty ledger), or when the app ended before it saved the record – belong to their originals again:
    /// the catalog build links them (`PhotoIndex.build`, `CatalogRules.fold`).
    private func adoptStandIns() async { await PhotoIndex.shared.linkCopies() }

    /// Drime files that are an iPhone photo in another form – same name stem (IMG_E1234 → IMG_1234, any extension)
    /// and taken at the same moment (time-zone offsets allowed: some uploaders store local time as UTC) – belong to
    /// that photo. Without this they showed as a second item, and the photo's original was uploaded again.
    private func matchAlternates(_ items: [CloudItem]) async {
        let claimed = Ledger.shared.claimedEntries
        let loose = items.filter { !claimed.contains($0.entryID) && $0.captured != nil }
        guard !loose.isEmpty else { return }
        let account = DrimeAccountStore.account?.id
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
                    guard let main = res.first(where: { $0.type == mainType }), !StandIn.isMarked(main.originalFilename),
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
        let byID = Dictionary(loose.map { ($0.entryID, $0) }, uniquingKeysWith: { a, _ in a })
        await inPortions(Array(found), of: account) { lid, ids in
            // the record as it is now: reading the library took a while
            if var r = Ledger.shared.record(local: lid) {
                r.alternates = Array(Set((r.alternates ?? []) + ids)); Ledger.shared.save(r); claimedNow += ids.count
            } else if let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject {
                let live = a.mediaSubtypes.contains(.photoLive) && a.mediaType == .image
                let forms = ids.compactMap { byID[$0] }
                // A Live Photo of which only one half is in Drime is not backed up: it is sent like a new one
                guard let c = forms.first(where: { $0.isVideo == (a.mediaType == .video) }),
                      let motion = live ? forms.first(where: \.isVideo) : c else { return }
                // Drime has this photo only in another form: count it as backed up, don't upload the original again
                var r = BackupRecord(localID: lid, assetID: PhotoIndex.assetID(forLocal: lid),
                                     modified: (a.modificationDate ?? a.creationDate ?? Date()).timeIntervalSince1970,
                                     entryID: c.entryID, entryHash: c.hash, sha256: nil, size: c.size, name: c.name)
                if live { r.liveEntryID = motion.entryID; r.liveEntryHash = motion.hash }
                r.alternates = ids.filter { $0 != r.entryID && $0 != r.liveEntryID }; r.alternateOnly = true
                PhotoParts.save(new: r); claimedNow += ids.count; alternateOnly += 1
            }
        }
        Log.note("reconcile: \(claimedNow) Drime files matched as another form of an iPhone photo (\(alternateOnly) without the original)")
    }

    nonisolated static func stem(_ name: String) -> String { CatalogRules.stem(name) }
    nonisolated static func sameMoment(_ a: Date, _ b: Date) -> Bool { CatalogRules.sameMoment(a, b) }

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
        case noOriginal, onlyInICloud, stalled, folderGone
        var errorDescription: String? {
            switch self {
            case .noOriginal: String(localized: "Kein Original gefunden")
            case .onlyInICloud, .stalled: String(localized: "Liegt nur in iCloud (nicht auf dem iPhone)")
            case .folderGone: String(localized: "The backup folder is no longer in Drime. Choose another one in Backup.")
            }
        }
    }
}

/// A request to PhotoKit that can be cancelled before it has its number
private final class ReadRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var id: PHAssetResourceDataRequestID?, over = false
    func set(_ n: PHAssetResourceDataRequestID) {
        let late = lock.withLock { () -> Bool in id = n; return over }
        if late { PHAssetResourceManager.default().cancelDataRequest(n) }
    }
    func cancel() {
        let n = lock.withLock { () -> PHAssetResourceDataRequestID? in over = true; return id }
        if let n { PHAssetResourceManager.default().cancelDataRequest(n) }
    }
}

/// The result of an export, whoever comes first: PhotoKit, the clock or a cancelled run.
private final class ExportWait: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Error>?
    private var result: Result<Void, Error>?
    private var last = Date()

    func begin(_ c: CheckedContinuation<Void, Error>) {
        let done: Result<Void, Error>? = lock.withLock { if result == nil { waiting = c }; return result }
        if let done { c.resume(with: done) }   // cancelled before it began
    }
    func end(_ error: Error?) {
        let (c, r): (CheckedContinuation<Void, Error>?, Result<Void, Error>) = lock.withLock {
            let r: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
            guard result == nil else { return (nil, r) }
            result = r
            let c = waiting; waiting = nil
            return (c, r)
        }
        c?.resume(with: r)
    }
    func moved() { lock.withLock { last = Date() } }
    var ended: Bool { lock.withLock { result != nil } }
    var idle: TimeInterval { lock.withLock { Date().timeIntervalSince(last) } }
}

/// Where backups go in Drime, the way the library is already laid out there: "Camera uploads/<iPhone>/", or the folder the owner
/// chose (`BackupPlace`), and in it one folder per album, one per month, or none.
@MainActor
final class DrimeLayout {
    static let shared = DrimeLayout()
    struct Folder: Sendable { let entry: DrimeEntry; let path: String }

    private(set) var root: DrimeEntry?
    private(set) var device = ""
    /// The folder the owner chose; nil: this device's in "Camera uploads"
    private(set) var base: Folder?
    /// The chosen folder was deleted in Drime. Nothing is uploaded then: another one would not be what they asked for.
    private(set) var missing = false
    private var checked: (id: Int64, at: Date)?
    /// "<ID of the folder it starts from>/<path below it>"
    private var folders: [String: DrimeEntry] = [:]
    private var making: [String: Task<DrimeEntry, Error>] = [:]
    private var byID: [Int64: Folder] = [:]
    /// Asset localIdentifier → folder name of the album it is filed under (rebuilt every run).
    private var albumOf: [String: String] = [:]

    /// Finds "Camera uploads", this iPhone's folder (an existing one from Drime's app if there is exactly one) and the chosen one.
    func prepare(device preferred: String?) async throws {
        let api = DrimeAPI.shared
        if root == nil { root = try await api.folder(named: BackupEngine.cameraUploads, in: nil) }
        guard let root else { throw DrimeError.invalidResponse }
        albumOf = await Task.detached(priority: .utility) { Self.albumFolders() }.value
        if let preferred, !preferred.isEmpty { device = preferred } else {
            device = LocationRules.device(try await api.children(of: root, type: "folder").map(\.name), otherwise: Self.defaultDeviceName)
        }
        try await openBase()
    }

    private func openBase() async throws {
        guard let l = BackupPlace.shared.chosen else { base = nil; missing = false; checked = nil; return }
        if let c = checked, c.id == l.id, Date().timeIntervalSince(c.at) < 600 { return }
        let found = try await locate(l.id, in: l)
        guard BackupPlace.shared.chosen?.id == l.id else { return }   // changed again meanwhile
        base = found?.folder; missing = found == nil
        if missing { checked = nil } else { checked = (id: l.id, at: Date()) }
        if let p = found?.names.joined(separator: "/"), p != l.path { BackupPlace.shared.moved(l.id, to: p) }
    }

    /// A folder by its ID, as it is in Drime now. nil: deleted, or in a folder that was (the trash still knows its ID).
    /// `place`: a folder in the same workspace
    func locate(_ id: Int64, in place: BackupLocation?) async throws -> (folder: Folder, names: [String])? {
        let api = DrimeAPI.shared, space = place?.workspace ?? 0
        func entry(_ id: Int64) async throws -> DrimeEntry? {
            do { return try await api.entry(id, workspace: space) } catch DrimeError.http(let c, _) where c == 404 || c == 403 { return nil }
        }
        guard let leaf = try await entry(id), leaf.isFolder else { return nil }
        var e = leaf, names = [leaf.name]
        while names.count <= 40 {
            var parent: DrimeEntry?
            if let p = e.parentId {
                guard let x = try await entry(p) else { return nil }
                parent = x
            }
            let there = try await api.children(of: parent, type: "folder", query: parent == nil ? e.name : nil, workspace: space)
            guard there.contains(where: { $0.id == e.id }) else { return nil }
            guard let parent else { return (Folder(entry: leaf, path: LocationRules.shown(names, workspace: place?.workspaceName)), names) }
            names.insert(parent.name, at: 0)
            e = parent
        }
        return nil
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

    /// Where a new file of this photo goes: the backup folder, and in it the album's or the month's.
    func folder(for a: PHAsset) async throws -> Folder {
        if missing { throw BackupEngine.BackupError.folderGone }
        let sub: [String] = switch BackupPlace.shared.folders {
        case .album: albumOf[a.localIdentifier].map { [$0] } ?? []
        case .month: LocationRules.month(a.creationDate ?? a.modificationDate ?? Date())
        case .none: []
        }
        if let base {
            return Folder(entry: try await folder(sub, below: base.entry), path: ([base.path] + sub).filter { !$0.isEmpty }.joined(separator: "/"))
        }
        guard let root else { throw DrimeError.notConnected }
        let parts = [device] + sub
        return Folder(entry: try await folder(parts, below: root), path: parts.joined(separator: "/"))
    }

    /// The folder a file already backed up lives in (nil when it isn't known yet or no longer there).
    func folder(beside entryID: Int64) async throws -> Folder? {
        guard let item = Ledger.shared.cloud[entryID] else { return nil }
        guard let p = item.parentID else {
            let parts = item.folder.split(separator: "/").map(String.init)
            guard !parts.isEmpty, let root else { return nil }
            return Folder(entry: try await folder(parts, below: root), path: item.folder)
        }
        if let f = byID[p] { return f }
        let f = try await locate(p, in: item.workspace.flatMap { w in BackupPlace.shared.known.first { $0.workspace == w } })?.folder
        byID[p] = f
        return f
    }

    private func folder(_ parts: [String], below start: DrimeEntry) async throws -> DrimeEntry {
        var parent = start, key = "\(start.id)"
        for p in parts {
            key += "/" + p
            if let f = folders[key] { parent = f; continue }
            // two uploads at once ask for the same new folder: it is made once
            let above = parent
            let work = making[key] ?? Task { try await DrimeAPI.shared.folder(named: p, in: above) }
            making[key] = work
            defer { making[key] = nil }
            let f = try await work.value
            folders[key] = f
            parent = f
        }
        return parent
    }

    /// A name not yet taken in the folder (Drime would otherwise store a new version of the other file).
    func available(_ name: String, size: Int64, in folder: Folder) -> String {
        let taken = Ledger.shared.names(in: folder.entry.id)
        guard taken.contains(name.lowercased()) else { return name }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        for i in 1...999 {
            let n = "\(stem) (\(i))" + (ext.isEmpty ? "" : ".\(ext)")
            if !taken.contains(n.lowercased()) { return n }
        }
        return "\(stem)-\(UUID().uuidString.prefix(6))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    /// Every photo and video below "Camera uploads" (all phones) and in every other folder backups ever went to, however
    /// they are sorted in there; folder by folder, 1 000 per request.
    func listLibrary() async throws -> [CloudItem] {
        guard let root else { throw DrimeError.notConnected }
        var out: [CloudItem] = [], seen = Set<Int64>(), lists: [DrimeEntry] = []
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let plain = ISO8601DateFormatter()
        func date(_ s: String?) -> Date? { s.flatMap { f.date(from: $0) ?? plain.date(from: $0) } }
        func walk(_ start: Folder) async throws {
            var queue: [(dir: Folder, below: String)] = [(start, "\(start.entry.id)")]
            while !queue.isEmpty {
                try Task.checkCancellation()
                let (dir, below) = queue.removeFirst()
                guard seen.insert(dir.entry.id).inserted else { continue }   // one chosen folder can lie in another
                byID[dir.entry.id] = dir
                for e in try await DrimeAPI.shared.children(of: dir.entry) {
                    if e.isFolder {
                        let key = "\(below)/\(e.name)"
                        queue.append((Folder(entry: e, path: dir.path.isEmpty ? e.name : "\(dir.path)/\(e.name)"), key))
                        folders[key] = e
                        continue
                    }
                    if dir.entry.id == root.id, LocationFile.matches(e.name) { lists.append(e); continue }
                    let media = e.type == "image" || e.type == "video" || (e.mime?.hasPrefix("image/") ?? false) || (e.mime?.hasPrefix("video/") ?? false)
                    guard media, !HiddenListFile.matches(e.name) else { continue }
                    let modified = e.clientLastModified.map { Date(timeIntervalSince1970: Double($0) / 1000) }
                    out.append(CloudItem(entryID: e.id, hash: e.hash, name: e.name, size: e.fileSize ?? 0, fileHash: e.fileHash,
                                         parentID: e.parentId, folder: dir.path, mime: e.mime,
                                         captured: date(e.capturedAt) ?? modified, modified: modified ?? date(e.createdAt),
                                         thumbnail: e.thumbnailURL, dated: date(e.capturedAt) != nil,
                                         workspace: e.workspaceId == 0 ? nil : e.workspaceId))
                }
            }
        }
        try await walk(Folder(entry: root, path: ""))
        // (if one can't be read now, the listing fails: with less than all folders photos would vanish from the app)
        for l in try await BackupPlace.shared.gather(lists, in: root) where !seen.contains(l.id) {
            if let there = try await locate(l.id, in: l) { try await walk(there.folder) }
        }
        return out
    }

    /// A folder of the backup, as of the last listing
    func knows(_ folder: Int64?) -> Bool { folder.map { byID[$0] != nil } ?? false }

    /// Another folder was chosen: what was found so far stays in use until `prepare` has found the new one.
    func placeChanged() { checked = nil }

    func reset() {
        root = nil; device = ""; base = nil; missing = false; checked = nil
        folders = [:]; making = [:]; byID = [:]; albumOf = [:]
    }
}
