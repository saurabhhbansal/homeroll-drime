import Foundation
import Photos
import UIKit
import BackgroundTasks
import CryptoKit

/// Analyzes the library on the iPhone, like Photos does: the whole backlog overnight on the charger
/// (BGProcessingTask), and only the newest photos while the app is open on battery.
@MainActor @Observable
final class VisionIndexer {
    static let shared = VisionIndexer()
    static let taskID = "org.homeroll.drime.analyze"

    /// Analyzed / analyzable items in the current library (for Settings).
    private(set) var analyzed = 0
    /// Of those, the photos in this iPhone's Photos library (the rest only live in Drime)
    private(set) var localTotal = 0
    private(set) var localAnalyzed = 0
    private(set) var total = 0
    private(set) var running = false
    /// Bumped while a run makes progress so open search results can refresh.
    private(set) var revision = 0
    /// Photos whose faces still need their identity vectors (People waits for them).
    private(set) var facesDue = 0
    /// The faces-only pass while it runs: photos done / photos in this pass.
    private(set) var faceProgress: (done: Int, total: Int)?
    /// People shown in Collections (enough photos, or named).
    private(set) var peopleShown = 0

    var enabled = UserDefaults.standard.object(forKey: "analysis.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "analysis.enabled"); enabled ? kick() : stop() }
    }

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var failed = Set<String>()
    @ObservationIgnored private var sinceExport = 0
    @ObservationIgnored private var clusteredOnce = false
    @ObservationIgnored private var observers: [NSObjectProtocol] = []

    private init() {}

    // MARK: Scheduling

    nonisolated static func registerBackgroundTask() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { t in
            nonisolated(unsafe) let task = t
            MainActor.assumeIsolated { VisionIndexer.shared.handle(task) }
        }
    }

    /// Long run on the charger, when iOS picks the time (usually at night).
    private func handle(_ t: BGTask) {
        t.expirationHandler = { Task { @MainActor in VisionIndexer.shared.stop() } }
        Task {
            await PhotoIndex.shared.settled()
            await VisionSync.importIfDue()
            await run(background: true)
            t.setTaskCompleted(success: true)
            schedule()
        }
    }

    func schedule() {
        guard enabled else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID); return }
        let r = BGProcessingTaskRequest(identifier: Self.taskID)
        r.requiresExternalPower = true
        r.requiresNetworkConnectivity = false
        r.earliestBeginDate = Date(timeIntervalSinceNow: 10 * 60)
        try? BGTaskScheduler.shared.submit(r)
    }

    /// App became active, the library changed, or the charger was plugged in.

    func kick() {
        if UserDefaults.standard.integer(forKey: "analysis.faceAlignment") < AnalysisFile.faceAlignment {
            UserDefaults.standard.set(AnalysisFile.faceAlignment, forKey: "analysis.faceAlignment")
            if FaceStore.shared.faceCount > 0 {
                FaceStore.shared.resetAutomaticGrouping()
                Log.note("people: faces from the old alignment reset, analysed again")
            }
        }
        if observers.isEmpty {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let nc = NotificationCenter.default
            for n in [UIDevice.batteryStateDidChangeNotification, Notification.Name.NSProcessInfoPowerStateDidChange,
                      ProcessInfo.thermalStateDidChangeNotification] {
                observers.append(nc.addObserver(forName: n, object: nil, queue: .main) { _ in
                    Task { @MainActor in VisionIndexer.shared.kick() }
                })
            }
        }
        refreshCounts()
        guard enabled, task == nil, UIApplication.shared.applicationState == .active, PhotoIndex.shared.ready else { return }
        task = Task {
            await VisionSync.importIfDue()
            if !clusteredOnce, FaceStore.shared.faceCount > 0 { await cluster() }
            await run(background: false)
            task = nil
        }
    }

    func stop() { task?.cancel(); task = nil }

    private var charging: Bool {
        let s = UIDevice.current.batteryState
        // the simulator reports .unknown; a real iPhone never does once monitoring is on
        return s == .charging || s == .full || s == .unknown
    }

    /// Never in Low Power Mode or when the iPhone is hot.
    private var conditionsOK: Bool {
        !ProcessInfo.processInfo.isLowPowerModeEnabled && ProcessInfo.processInfo.thermalState.rawValue < ProcessInfo.ThermalState.serious.rawValue
    }

    // MARK: Run

    /// Photos analysed on battery with the app open that only need their faces again (faces-only pass, about
    /// 0.1–0.3 s each on the Neural Engine). The full analysis on battery stays at the recent 200.
    static let facesOnlyBudget = 600

    private func run(background: Bool) async {
        guard enabled, !running, conditionsOK else { return }
        running = true
        defer { running = false; faceProgress = nil; refreshCounts() }
        let everything = background || charging
        let due = candidates()
        // Photos analysed before that only need their face vectors again (new alignment, face model added later):
        // a quick faces-only pass, first and also on battery, so People fills again without waiting for a night.
        var quick = due.filter { Self.facesOnly($0.asset.id) }
        let quickIDs = Set(quick.map(\.asset.id))
        var todo = due.filter { !quickIDs.contains($0.asset.id) }
        Log.note("analysis: \(due.count) due, \(quick.count) faces only, \(everything ? "all" : "recent only")")
        if !everything {
            // On battery with the app open: only what was taken lately (it is what people search for first).
            let recent = Date().addingTimeInterval(-30 * 86_400)
            todo = Array(todo.filter { $0.taken >= recent }.prefix(200))
            quick = Array(quick.prefix(Self.facesOnlyBudget))
        }
        var done = 0, newFaces = 0

        // 1. faces only
        if !quick.isEmpty { faceProgress = (0, quick.count) }
        var quickDone = 0, quickNew = 0
        for it in quick {
            if Task.isCancelled || !conditionsOK { break }
            if !background, UIApplication.shared.applicationState != .active { break }
            let id = it.asset.id
            guard let picture = await Self.picture(it) else { failed.insert(id); continue }
            let (image, orientation) = picture
            let found = await Task.detached(priority: .utility) { try? VisionAnalyzer.faces(image, orientation: orientation) }.value
            guard let found else { failed.insert(id); continue }
            if found.isEmpty {
                // no face this time (a smaller picture than before?): keep the faces and who they are, not again
                FaceStore.shared.update(FaceStore.shared.faces(of: id).map { r -> FaceRecord in var r = r; r.face.tried = true; return r })
            } else {
                FaceStore.shared.put(asset: id, found)
            }
            // still without a vector (the model could not load): not again in this session
            if FaceStore.shared.needsEmbedding(id) { failed.insert(id) }
            if found.contains(where: \.usable) { quickNew += 1 }
            quickDone += 1; done += 1; sinceExport += 1
            faceProgress = (quickDone, quick.count)
            // group as it goes, so the first people show up within a minute or two
            if quickDone % 150 == 0, quickNew > 0 { await cluster(); quickNew = 0 }
        }
        if quickDone > 0 { Log.note("analysis: faces again for \(quickDone) of \(quick.count) photos") }
        faceProgress = nil
        if !(background && Task.isCancelled), quickNew > 0 || (quickDone > 0 && !clusteredOnce) { await cluster() }

        // 2. the full analysis
        var fullDone = 0
        for it in todo {
            if Task.isCancelled || !conditionsOK { break }
            if !background, UIApplication.shared.applicationState != .active { break }
            let id = it.asset.id
            guard let picture = await Self.picture(it) else { failed.insert(id); continue }
            let (image, orientation) = picture
            let priority: TaskPriority = everything ? .utility : .background
            let started = Date()
            let result = await Task.detached(priority: priority) { try? VisionAnalyzer.analyze(image, orientation: orientation) }.value
            guard let result else { failed.insert(id); continue }
            // the picture model gave no vector for this one: not again in this session (it would stay due)
            if result.clip == nil, CLIPEncoder.shared != nil { failed.insert(id) }
            let faces = result.faces
            VisionStore.shared.put(id, sha: Self.sha(it), result.analysis)
            if let v = result.clip { VisionStore.shared.putCLIP(id, CLIPEncoder.pack(v)) }
            FaceStore.shared.put(asset: id, faces)
            if faces.contains(where: \.usable) { newFaces += 1 }
            done += 1; fullDone += 1; sinceExport += 1
            if fullDone <= 3 || !faces.isEmpty {
                Log.note("analysis: photo \(fullDone) of \(todo.count) took \(Int(Date().timeIntervalSince(started) * 1000)) ms, \(image.width)×\(image.height) px, \(faces.count) faces")
            }
            if fullDone % 25 == 0 { refreshCounts(); revision += 1; Log.note("analysis: \(fullDone) of \(todo.count)") }
            if fullDone % 500 == 0 { await cluster(); if await VisionSync.export() { sinceExport = 0 } }
        }
        // after an expired night run the rest waits for the next start (iOS wants the task to end quickly)
        if !(background && Task.isCancelled), newFaces > 0 || (done > 0 && !clusteredOnce) { await cluster() }
        if done > 0 { revision += 1 }
        if sinceExport >= 100 || (done > 0 && todo.count + quick.count == done) {
            if await VisionSync.export() { sinceExport = 0 }
        }
        Log.note("analysis: \(done) new, \(VisionStore.shared.count) total")
    }

    /// Not analyzed yet, newest first. Hidden items are left alone.
    private func candidates() -> [CatalogItem] {
        let hidden = Set(PhotoIndex.shared.hiddenIDs)
        return PhotoIndex.shared.items.values
            .filter { !hidden.contains($0.asset.id) && !failed.contains($0.asset.id) && Self.due($0.asset.id) }
            .sorted { $0.taken > $1.taken }
    }

    /// Group new faces into people (off the main thread). Faces of deleted or hidden photos take no part.
    /// Collections and People reload their list afterwards (`peopleChanged`).
    private func cluster() async {
        clusteredOnce = true
        let library = Self.library()
        let (r, removed) = await Task.detached(priority: .utility) { () -> (PeopleClusterer.Result, Int) in
            let r = PeopleClusterer.run(library: library)
            return (r, FaceStore.shared.removeEmptyUnnamedPeople())
        }.value
        Log.note("people: \(r.joined) joined, \(r.created) new, \(r.merged) merged, \(removed) empty removed")
        refreshPeople()
        writeStatus()
        NotificationCenter.default.post(name: .peopleChanged, object: nil)
    }

    /// The photos People counts: in the library and not hidden.
    static func library() -> Set<String> {
        Set(PhotoIndex.shared.items.keys).subtracting(PhotoIndex.shared.hiddenIDs)
    }

    /// Analysed already (labels, text, picture vector): only the faces need their identity vectors again, which the
    /// faces-only pass does in a fraction of the time.
    static func facesOnly(_ id: String) -> Bool {
        guard FaceEmbedder.shared?.works ?? false, VisionStore.shared.isDone(id), FaceStore.shared.needsEmbedding(id) else { return false }
        return VisionStore.shared.hasCLIP(id) || !(CLIPEncoder.shared?.imageWorks ?? false)
    }

    /// Not analyzed with the current analyzer, or analyzed before the face model (or the picture model) was there.
    /// Only the model files are checked here: the models load on the first picture, off the main thread.
    static func due(_ id: String) -> Bool {
        !VisionStore.shared.isDone(id) || ((FaceEmbedder.shared?.works ?? false) && FaceStore.shared.needsEmbedding(id))
            || ((CLIPEncoder.shared?.imageWorks ?? false) && !VisionStore.shared.hasCLIP(id))
    }

    func refreshCounts() {
        let hidden = Set(PhotoIndex.shared.hiddenIDs)
        let ids = PhotoIndex.shared.items.keys.filter { !hidden.contains($0) }
        total = ids.count
        analyzed = ids.filter { VisionStore.shared.isDone($0) }.count
        let local = ids.filter { PhotoIndex.shared.items[$0]?.isLocal == true }
        localTotal = local.count
        localAnalyzed = local.filter { VisionStore.shared.isDone($0) }.count
        if FaceEmbedder.shared?.works ?? false {
            let waiting = FaceStore.shared.assetsNeedingEmbedding()
            facesDue = waiting.isEmpty ? 0 : ids.filter { waiting.contains($0) && !failed.contains($0) }.count
        } else {
            facesDue = 0
        }
        refreshPeople()
        writeStatus()
    }

    private func refreshPeople() {
        peopleShown = FaceStore.shared.shown(withHidden: false, visible: Self.library()).count
    }

    /// Simulator smoke test: progress where the UI test can read it (it waits for the analysis instead of sleeping).
    private func writeStatus() {
        #if DEBUG && targetEnvironment(simulator)
        let people = FaceStore.shared.shown(withHidden: false, visible: Self.library()).count
        let all = FaceStore.shared.allFaces()
        let s: [String: Any] = ["analyzed": analyzed, "total": total, "due": candidates().count, "running": running,
                                "faces": FaceStore.shared.faceCount, "people": people,
                                // why People may stay empty: faces with an identity vector / usable for grouping
                                "facesWithVectors": all.filter { $0.face.embedding != nil }.count,
                                "facesUsable": all.filter { $0.face.usable }.count,
                                "faceQualities": all.map { "\($0.face.quality)/\($0.face.w)" }.joined(separator: " "),
                                "faceModel": FaceEmbedder.shared == nil ? "missing" : (FaceEmbedder.shared!.works ? "ok" : "failed"),
                                "faceSims": Self.pairwise(all.compactMap(\.face.embedding)),
                                "facesInLibrary": all.filter { Self.library().contains($0.asset) }.count,
                                "lastCluster": PeopleClusterer.lastNote]
        if let d = try? JSONSerialization.data(withJSONObject: s) {
            try? d.write(to: URL(fileURLWithPath: "/tmp/hr-analysis.json"), options: .atomic)
        }
        #endif
    }

    /// Cosine similarity of every pair (simulator diagnostics only).
    static func pairwise(_ v: [[Float]]) -> String {
        var out: [String] = []
        for i in v.indices { for j in v.indices where j > i { out.append(String(format: "%.2f", FaceEmbedder.cosine(v[i], v[j]))) } }
        return out.joined(separator: " ")
    }

    /// Content hash of the item's original (the key of the copy in Drime).
    static func sha(_ it: CatalogItem) -> String? {
        switch it.source {
        case .local(let lid), .freed(let lid): return Ledger.shared.record(local: lid)?.sha256
        case .cloud(let e): return Ledger.shared.cloud[e]?.fileHash
        }
    }

    // MARK: Pictures

    /// The picture to analyze: from Photos (never downloading from iCloud), or the preview kept on the iPhone,
    /// or Drime's thumbnail for items that only live in Drime.
    nonisolated static func picture(_ it: CatalogItem) async -> (CGImage, CGImagePropertyOrientation)? {
        switch it.source {
        case .local(let lid):
            guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: PhotoIndex.fetchOptions(hidden: true)).firstObject
            else { return nil }
            for mode in [PHImageRequestOptionsDeliveryMode.highQualityFormat, .fastFormat] {
                if let img = await request(a, mode: mode), let cg = img.cgImage { return (cg, orientation(img.imageOrientation)) }
            }
            return nil
        case .freed, .cloud:
            if let d = OfflineStore.shared.data(.preview, it.asset.id), let cg = decode(d) { return (cg, .up) }
            if let img = await MediaSource.shared.image(it.asset.id, .thumbnail), let cg = img.cgImage {
                return (cg, orientation(img.imageOrientation))
            }
            return nil
        }
    }

    private nonisolated static func request(_ a: PHAsset, mode: PHImageRequestOptionsDeliveryMode) async -> UIImage? {
        let o = PHImageRequestOptions()
        o.deliveryMode = mode
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = false
        o.isSynchronous = false
        let size = CGSize(width: VisionAnalyzer.edge, height: VisionAnalyzer.edge)
        return await withCheckedContinuation { c in
            let once = Once()
            // synchronous = false with these modes calls back once; `once` guards against a second call anyway
            PHImageManager.default().requestImage(for: a, targetSize: size, contentMode: .aspectFit, options: o) { img, _ in
                if once.take() { c.resume(returning: img) }
            }
        }
    }

    private nonisolated static func decode(_ d: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(d as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                                            kCGImageSourceThumbnailMaxPixelSize: VisionAnalyzer.edge] as CFDictionary)
    }

    nonisolated static func orientation(_ o: UIImage.Orientation) -> CGImagePropertyOrientation {
        switch o {
        case .up: .up; case .down: .down; case .left: .left; case .right: .right
        case .upMirrored: .upMirrored; case .downMirrored: .downMirrored
        case .leftMirrored: .leftMirrored; case .rightMirrored: .rightMirrored
        @unknown default: .up
        }
    }
}

extension Notification.Name {
    /// People were grouped again (new people, faces joined): lists of people reload.
    static let peopleChanged = Notification.Name("peopleChanged")
}

/// Resumes a continuation once, whatever PhotoKit calls back.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func take() -> Bool { lock.withLock { if done { return false }; done = true; return true } }
}

/// The analysis is also kept in Drime ("HomeRoll Drime/analysis-v1.lzfse"): labels, text and faces keyed by the
/// files' SHA-256, plus the people and their names. A new iPhone (or a reinstall) searches the whole library and
/// knows everyone at once instead of analyzing again for nights.
@MainActor
enum VisionSync {
    typealias File = AnalysisFile.File
    typealias SyncFace = AnalysisFile.SyncFace
    static let folderName = AnalysisFile.folderName
    static func pack(_ v: [Float]) -> String { AnalysisFile.pack(v) }
    nonisolated static func unpack(_ s: String) -> [Float]? { AnalysisFile.unpack(s) }

    private static var exportTask: Task<Void, Never>?

    /// After a change by hand (name, merge …): upload in a little while, once the person is done.
    static func exportSoon() {
        exportTask?.cancel()
        exportTask = Task { try? await Task.sleep(for: .seconds(45)); if !Task.isCancelled { await export() } }
    }

    /// Pull the copy from Drime about once a day and adopt what this iPhone has not analyzed itself.
    static func importIfDue() async {
        guard DrimeAPI.shared.token != nil else { return }
        let last = UserDefaults.standard.object(forKey: "analysis.imported") as? Date ?? .distantPast
        guard Date().timeIntervalSince(last) > 86_400 else { return }
        do {
            let folder = try await DrimeAPI.shared.folder(named: folderName, in: nil)
            guard let entry = try await copies(in: folder).first else {
                UserDefaults.standard.set(Date(), forKey: "analysis.imported"); return
            }
            let packed = try await DrimeAPI.shared.data(entry.hash)
            let file = try await Task.detached(priority: .utility) { try decode(packed) }.value
            await PhotoIndex.shared.settled()
            var bySHA: [String: [String]] = [:]
            for it in PhotoIndex.shared.items.values { if let s = VisionIndexer.sha(it) { bySHA[s, default: []].append(it.asset.id) } }
            let n = await Task.detached(priority: .utility) { adopt(file, bySHA: bySHA) }.value
            UserDefaults.standard.set(Date(), forKey: "analysis.imported")
            Log.note("analysis import: \(n) adopted of \(file.items.count)")
            if n > 0 { VisionIndexer.shared.refreshCounts() }
        } catch {
            Log.note("analysis import failed: \(error.localizedDescription)")
        }
    }

    nonisolated static func decode(_ packed: Data) throws -> File { try AnalysisFile.decode(packed) }

    /// Takes over analysis, faces and people for the items this iPhone has (matched by content hash).
    nonisolated static func adopt(_ file: File, bySHA: [String: [String]]) -> Int {
        var take: [(id: String, sha: String, analysis: ContentAnalysis)] = []
        for (sha, a) in file.items where a.version >= VisionAnalyzer.version {
            for id in bySHA[sha] ?? [] { take.append((id, sha, a)) }
        }
        let n = VisionStore.shared.merge(take)
        let faces = FaceStore.shared
        // faces from an older alignment are not taken over, nor the unnamed people only they made up
        let remoteFaces = (file.faceAlignment ?? 1) >= AnalysisFile.faceAlignment ? (file.faces ?? [:]) : [:]
        let remoteUsed = Set(remoteFaces.values.flatMap { $0.compactMap(\.p) })
        for p in file.people ?? [] {
            if let mine = faces.person(p.id) {
                if mine.name.isEmpty, !p.name.isEmpty { faces.updatePerson(p.id) { $0.name = p.name; $0.birthDate = $0.birthDate ?? p.birthDate } }
            } else if !p.name.isEmpty || remoteUsed.contains(p.id) {
                faces.save(p)
            }
        }
        var adopted = 0
        for (sha, list) in remoteFaces {
            for id in bySHA[sha] ?? [] where faces.faces(of: id).allSatisfy({ $0.face.embedding == nil }) {
                let records = list.enumerated().map { i, f in
                    FaceRecord(id: "\(id)#\(i)", asset: id,
                               face: DetectedFace(x: f.x, y: f.y, w: f.w, h: f.h, quality: f.q, embedding: f.e.flatMap(unpack)),
                               person: f.p, manual: f.m ?? false, rejected: f.r ?? [])
                }
                faces.replace(asset: id, records)
                adopted += 1
            }
        }
        if adopted > 0 { PeopleClusterer.run() }
        var vectors = 0
        for (sha, b64) in file.clip ?? [:] {
            guard let d = Data(base64Encoded: b64) else { continue }
            for id in bySHA[sha] ?? [] where !VisionStore.shared.hasCLIP(id) { VisionStore.shared.putCLIP(id, d); vectors += 1 }
        }
        return n + adopted + vectors
    }

    private static func copies(in folder: DrimeEntry) async throws -> [DrimeEntry] { try await AnalysisFile.copies(in: folder) }

    /// Upload this iPhone's analysis merged with what is already in Drime (other devices' work is kept).
    @discardableResult
    static func export() async -> Bool {
        guard DrimeAPI.shared.token != nil else { return false }
        // Hashes learned after the analysis (backed up since) are filled in first.
        var shaOf: [String: String] = [:]
        for it in PhotoIndex.shared.items.values {
            guard let s = VisionIndexer.sha(it) else { continue }
            shaOf[it.asset.id] = s
            if VisionStore.shared.analysis(it.asset.id) != nil { VisionStore.shared.setSHA(it.asset.id, s) }
        }
        let mine = VisionStore.shared.exportable()
        guard !mine.isEmpty else { return false }
        let ids = shaOf
        do {
            let api = DrimeAPI.shared
            let folder = try await api.folder(named: folderName, in: nil)
            let old = try await copies(in: folder)
            var remote = File(version: 1, items: [:], faces: [:], people: [])
            if let o = old.first, let packed = try? await api.data(o.hash), let f = try? decode(packed) { remote = f }
            let fromDrime = remote
            let (packed, count) = try await Task.detached(priority: .utility) { () -> (Data, Int) in
                var out = fromDrime
                for (k, v) in mine { out.items[k] = v }
                // faces from the old alignment are dropped from the copy, this iPhone's new ones written
                var faces = (out.faceAlignment ?? 1) >= AnalysisFile.faceAlignment ? (out.faces ?? [:]) : [:]
                out.faceAlignment = AnalysisFile.faceAlignment
                let store = FaceStore.shared
                for (id, s) in ids {
                    let list = store.faces(of: id)
                    guard !list.isEmpty else { continue }
                    faces[s] = list.sorted { $0.id < $1.id }.map {
                        SyncFace(x: $0.face.x, y: $0.face.y, w: $0.face.w, h: $0.face.h, q: $0.face.quality,
                                 e: $0.face.embedding.map(pack), p: $0.person, m: $0.manual ? true : nil,
                                 r: $0.rejected.isEmpty ? nil : $0.rejected)
                    }
                }
                out.faces = faces
                var clip = out.clip ?? [:]
                for (id, s) in ids { if let d = VisionStore.shared.clipData(id) { clip[s] = d.base64EncodedString() } }
                out.clip = clip
                // this iPhone's people, plus those only other devices know (still used by faces kept above)
                var people = Dictionary(store.allPeople().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
                let used = Set(faces.values.flatMap { $0.compactMap(\.p) })
                for p in fromDrime.people ?? [] where people[p.id] == nil && used.contains(p.id) { people[p.id] = p }
                out.people = Array(people.values)
                return (try AnalysisFile.encode(out), out.items.count)
            }.value
            try await AnalysisFile.upload(packed, to: folder, replacing: old)
            Log.note("analysis export: \(count) items, \(packed.count) bytes")
            return true
        } catch {
            Log.note("analysis export failed: \(error.localizedDescription)")
            return false
        }
    }
}
