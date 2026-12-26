import Foundation
import Photos
import UIKit

/// "Restore Originals": everything this app moved out of Photos goes back, for somebody who stops using the app or changes
/// phones. The way back of one photo is that of Save to Device (`PrivateHide.bring`).
///
/// - Nothing is deleted in Drime.
/// - An original counts once the file from Drime had the right bytes, Photos took it, and Photos hands out the same bytes.
///   Only then its small copy may go. iOS asks before that, so they are collected (`state.copies`) and the owner removes
///   them together with a button, as often as they like.
/// - Hidden photos go into Apple's Hidden album in the same step in which they are made: they are never seen in the library.
///   Apps can't read in there, so for them iOS' word that they were saved has to do.
/// - What is left to do is read from the library each time, so a restore can stop at any moment. While it runs the backup
///   and everything else rests; until it is finished nothing leaves Photos (`active`).
@MainActor @Observable
final class RestoreOriginals {
    static let shared = RestoreOriginals()
    private typealias Rules = RestoreRules

    struct Item: Identifiable, Sendable { let id: String; let taken: Date; let size: Int64; let place: RestoreRules.Place; let hidden: Bool }
    struct Device: Identifiable, Equatable, Sendable { var name: String; var count = 0; var bytes: Int64 = 0; var id: String { name } }
    struct Album: Identifiable, Equatable, Sendable { let id: String; let title: String; let count: Int; let bytes: Int64 }
    /// What the page shows before the start
    struct Overview: Equatable, Sendable {
        var count = 0, bytes: Int64 = 0, hidden = 0
        var devices: [Device] = []
        var albums: [Album] = []
    }

    private(set) var state = RestoreState()
    /// This run
    private(set) var left = 0
    private(set) var leftBytes: Int64 = 0
    /// So many don't fit, with the space that is to stay free
    private(set) var tooLarge = 0
    private(set) var unreachable = false
    private(set) var removingCopies = false
    /// Small copies removed since the start of the app: until Recently Deleted is emptied they use their space
    private(set) var removedCopies = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var again: Task<Void, Never>?
    private(set) var running = false

    /// Free space to leave, in GB
    var keepGB = RestoreRules.keep(UserDefaults.standard.object(forKey: "restore.keepGB") as? Int) {
        didSet { UserDefaults.standard.set(keepGB, forKey: "restore.keepGB"); kick() }
    }
    var wifiOnly = UserDefaults.standard.object(forKey: "restore.wifiOnly") as? Bool ?? true {
        didSet { UserDefaults.standard.set(wifiOnly, forKey: "restore.wifiOnly"); kick() }
    }
    var chargingOnly = UserDefaults.standard.bool(forKey: "restore.chargingOnly") {
        didSet { UserDefaults.standard.set(chargingOnly, forKey: "restore.chargingOnly"); kick() }
    }

    /// Accepted and not finished: nothing may leave Photos
    var active: Bool { state.active }

    private static var store: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime", isDirectory: true).appendingPathComponent("restore.json")
    }
    /// Large files that are not complete yet: they go on where they stopped
    nonisolated static var parts: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("restore", isDirectory: true)
    }

    private init() {
        if let d = try? Data(contentsOf: Self.store), let s = try? JSONDecoder().decode(RestoreState.self, from: d) { state = s }
    }
    private func save() {
        guard let d = try? JSONEncoder().encode(state) else { return }
        try? FileManager.default.createDirectory(at: Self.store.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: Self.store, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
    /// Disconnect: it belongs to the account
    func forget() {
        stop(); again?.cancel()
        state = RestoreState(); left = 0; leftBytes = 0; tooLarge = 0
        try? FileManager.default.removeItem(at: Self.store)
        try? FileManager.default.removeItem(at: Self.parts)
    }

    // MARK: What comes back

    private var own: String {
        let e = BackupEngine.shared, l = DrimeLayout.shared
        return !e.deviceFolder.isEmpty ? e.deviceFolder : l.device.isEmpty ? DrimeLayout.defaultDeviceName : l.device
    }

    /// Every photo whose original is not in Photos, newest first
    private func away() -> [Item] {
        let ledger = Ledger.shared, known = Set(state.hidden)
        let motion = Dictionary(ledger.cloud.values.filter(\.isVideo).map { ($0.hash, $0.size) }, uniquingKeysWith: { a, _ in a })
        let own = own, mine = BackupPlace.shared.chosen?.listed, places = BackupPlace.shared.known.map(\.listed)
        var out: [Item] = []
        for it in PhotoIndex.shared.items.values where !it.isLocal && it.asset.trashedAt == nil {
            var size: Int64, place: Rules.Place, entry: Int64?
            switch it.source {
            case .local: continue
            case .freed(let k):
                guard let r = ledger.record(local: k) else { continue }
                let more = [r.liveEntryID, r.editedEntryID].compactMap { $0 } + r.partEntries
                size = r.size + more.reduce(0) { $0 + (ledger.cloud[$1]?.size ?? 0) }
                place = .freed; entry = r.entryID
            case .cloud(let e):
                guard let c = ledger.cloud[e] else { continue }
                size = c.size + (it.liveHash.flatMap { motion[$0] } ?? 0)
                place = .cloud(device: Rules.device(c.folder, own: own, mine: mine, places: places)); entry = e
            }
            if it.asset.isHidden, let entry, known.contains(entry) { continue }
            out.append(Item(id: it.asset.id, taken: it.taken, size: size, place: place, hidden: it.asset.isHidden))
        }
        return out.sorted { ($0.taken, $0.id) > ($1.taken, $1.id) }
    }
    private func wanted(_ devices: Set<String>) -> [Item] {
        let own = own
        return away().filter { Rules.wanted($0.place, hidden: $0.hidden, own: own, devices: devices) }
    }
    /// Originals this app removed from this iPhone that are not back (for the question before Disconnect)
    var missing: Int { wanted([]).count }

    #if DEBUG && targetEnvironment(simulator)
    /// The page without an account, for the walkthrough
    static let isSample = ProcessInfo.processInfo.environment["HR_TEST_RESTORE"] == "1"
    #else
    static let isSample = false
    #endif

    func overview() async -> Overview {
        if Self.isSample {
            return Overview(count: 1_204, bytes: 6_400_000_000, hidden: 12, devices: [Device(name: "Old iPhone", count: 310, bytes: 1_900_000_000)],
                            albums: [Album(id: "sample", title: "Summer Trip", count: 48, bytes: 210_000_000)])
        }
        await BackupEngine.shared.openLayout()   // which folder in Drime is this iPhone's
        await PhotoIndex.shared.settled()
        let own = own
        var o = Overview(), devices: [String: Device] = [:]
        for i in away() {
            if Rules.wanted(i.place, hidden: i.hidden, own: own, devices: []) {
                o.count += 1; o.bytes += i.size
                if i.hidden { o.hidden += 1 }
            } else if case .cloud(let d) = i.place {
                devices[d, default: Device(name: d)].count += 1
                devices[d]?.bytes += i.size
            }
        }
        o.devices = devices.values.sorted { ($0.name == own ? 0 : 1, $0.name) < ($1.name == own ? 0 : 1, $1.name) }
        o.albums = AlbumSync.shared.gone.compactMap { a in
            let done = Set(state.made[a.id]?.done ?? []), open = a.kept.filter { !done.contains($0.entry ?? 0) }
            guard !open.isEmpty else { return nil }
            return Album(id: a.id, title: a.title, count: open.count, bytes: open.reduce(0) { $0 + ($1.size ?? 0) })
        }
        return o
    }
    func isOwn(_ device: String) -> Bool { device == own }

    // MARK: Start and stop

    func start(devices: Set<String>, albums: Set<String>) {
        guard !running else { return }
        let before = state
        state = RestoreState(active: true, devices: devices.sorted(), albums: albums.sorted(), copies: before.copies, copyBytes: before.copyBytes, hidden: before.hidden, made: before.made)
        tooLarge = 0
        save()
        // else it would take the originals away again a few days later
        OptimizeStorage.shared.auto = false
        kick()
        BackupEngine.shared.schedule()
    }
    func pause() { state.paused = true; save(); stop() }
    func resume() { state.paused = false; save(); kick() }
    /// Ends it for good. What is back stays.
    func end() {
        stop()
        state.active = false; state.paused = false
        save()
        try? FileManager.default.removeItem(at: Self.parts)
        rest()
    }
    func stop() { task?.cancel() }

    /// Why it can't go on at the moment
    var waitsFor: String? {
        let net = Connectivity.shared
        if !DrimeAPI.shared.isConnected { return "Drime isn’t connected" }
        if PHPhotoLibrary.authorizationStatus(for: .readWrite) != .authorized { return "Allow access to all photos in Settings" }
        if chargingOnly {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let s = UIDevice.current.batteryState
            if s != .charging, s != .full { return "Waiting for the charger" }
        }
        guard net.checked else { return nil }
        if net.serverOffline { return "No network connection" }
        return wifiOnly ? net.networkWait : nil
    }

    /// Goes on if there is something to go on with. Called whenever that may have changed.
    func kick() {
        guard state.active, !state.paused, task == nil, waitsFor == nil, PhotoIndex.shared.ready else { return }
        again?.cancel()
        running = true; unreachable = false
        // (each goes on by itself once `running` is over)
        BackupEngine.shared.cancel(); AlbumSync.shared.stop(); OfflineSync.shared.stop(); VisionIndexer.shared.stop(); PrivateHide.stop()
        task = Task {
            let time = BackgroundTime.begin("restore") {
                guard !LongWork.shared.granted, !LongWork.night else { return }
                LongWork.shared.outOfTime()
                RestoreOriginals.shared.stop()
            }
            let watch = Task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    if RestoreOriginals.shared.waitsFor != nil { RestoreOriginals.shared.stop() }   // Wi-Fi gone, unplugged
                    LongWork.shared.begin(LongWork.enough)   // (does nothing when it runs already)
                }
            }
            await run()
            watch.cancel()
            running = false
            task = nil
            save()
            rest()
            time.end()
        }
        BackupEngine.shared.keepAwake()
    }
    /// The others may work again
    private func rest() {
        BackupEngine.shared.keepAwake()
        WorkStatus.publish()
        PhotoIndex.shared.rebuild()
        guard UIApplication.shared.applicationState == .active else { return }
        BackupEngine.shared.runIfDue(); AlbumSync.shared.kick(); OfflineSync.shared.kick(); VisionIndexer.shared.kick()
    }
    /// iOS gives time at night
    func wake() async {
        PhotoIndex.shared.start()
        await PhotoIndex.shared.settled()
        kick()
        await task?.value
    }
    /// The app is in front again
    func appeared() {
        kick()
    }

    // MARK: The run

    /// At once a few: most of it is waiting for Drime
    private static let parallel = 3

    private func run() async {
        await PhotoIndex.shared.settled()
        await concealLocal()
        let list = wanted(Set(state.devices))
        left = list.count; leftBytes = list.reduce(0) { $0 + $1.size }
        LongWork.shared.begin(max(LongWork.enough, left))
        var failed: [String] = [], skipped = 0, inRow = 0
        await withTaskGroup(of: (Item, Bool).self) { g in
            var next = 0, underway = 0, busy: Int64 = 0
            while true {
                while underway < Self.parallel, next < list.count, !Task.isCancelled, !unreachable {
                    let i = list[next]; next += 1
                    // one that is too large does not hold up the smaller ones behind it
                    guard Rules.fits(i.size, free: ShareService.freeSpace, onTheWay: busy, keep: keepGB) else { skipped += 1; continue }
                    busy += i.size; underway += 1
                    g.addTask { (i, await RestoreOriginals.shared.restore(i)) }
                }
                guard let (i, ok) = await g.next() else { break }
                underway -= 1
                busy -= i.size
                if ok {
                    inRow = 0
                    left -= 1; leftBytes -= i.size
                    state.done += 1; state.doneBytes += i.size
                    save()
                } else if !Task.isCancelled {
                    failed.append(i.id); inRow += 1
                    // several in a row: is it them, or is Drime out of reach?
                    if inRow % 5 == 0, (try? await DrimeAPI.shared.me()) == nil { unreachable = true }
                }
            }
        }
        for id in state.albums where !Task.isCancelled && !unreachable {
            let r = await remake(id)
            failed += r.failed; skipped += r.skipped
        }
        await PhotoIndex.shared.settled()
        tooLarge = skipped
        Log.note("restore: \(state.done) back, \(failed.count) failed, \(skipped) without space\(Task.isCancelled ? ", stopped" : "")\(unreachable ? ", Drime out of reach" : "")")
        guard !Task.isCancelled else { return }
        if unreachable {
            again = Task { try? await Task.sleep(for: .seconds(300)); if !Task.isCancelled { kick() } }
            return
        }
        state.problems = failed
        if skipped == 0 {
            state.active = false; state.finished = Date()
            try? FileManager.default.removeItem(at: Self.parts)
        }
        save()
    }

    /// One original back into Photos. true: it is there, and its bytes are those Drime has.
    private func restore(_ i: Item) async -> Bool {
        guard let it = PhotoIndex.shared.ownItem(i.id), !it.isLocal, let r = SaveToDevice.record(of: it) else { return false }
        let unknown = it.source == .cloud(r.entryID)
        // (it may have been hidden since the list was made)
        let hidden = it.asset.isHidden || Ledger.shared.isHidden(r)
        guard let edited = await PrivateHide.bring(back: r, unknown: unknown, conceal: hidden) else { return false }
        if !edited { Log.note("restore: one without its edit for now") }
        if hidden {
            state.hidden = Array(Set(state.hidden).union(r.entries)).sorted()
            save()
        } else if await !compared(i.id) {
            Log.note("restore: Photos does not have the same bytes")
            return false
        }
        let copies = Set([it.standIn, r.standIn].compactMap { $0 } + it.copies).subtracting(state.copies)
        if !copies.isEmpty {
            state.copies += copies.sorted()
            state.copyBytes = (state.copyBytes ?? 0) + copies.compactMap(PhotoParts.photo).reduce(0) { $0 + FreeUp.size(of: $1) }
        }
        return true
    }

    /// (Photos may need a moment before it hands out a new photo's file)
    private func compared(_ id: String) async -> Bool {
        for attempt in 0..<3 {
            if attempt > 0 { await Task { try? await Task.sleep(for: .seconds(1)) }.value }
            if await holds(id) { return true }
        }
        return false
    }

    /// Photos has the original with the bytes Drime has.
    private func holds(_ id: String) async -> Bool {
        guard let r = Ledger.shared.record(asset: id), !r.freed, let a = PhotoParts.photo(r.localID) else { return false }
        // a burst gets a new ID in its files (`BurstID`): the bytes differ on purpose
        if a.burstIdentifier != nil || r.alternateOnly == true { return true }
        guard let x = PHAssetResource.assetResources(for: a).first(where: { $0.type == (a.mediaType == .video ? .video : .photo) }) else { return false }
        guard let sha = r.sha256 else { return x.bytes.map { $0 == r.size } ?? true }
        return (try? await FreeUp.localHash(x)) == sha.lowercased()
    }

    /// Hidden in this app, but the photo never left Photos: there everybody would see it. Into Apple's Hidden album.
    private func concealLocal() async {
        let index = PhotoIndex.shared
        let lids = index.hiddenIDs.compactMap { index.item($0)?.localID }
        guard !lids.isEmpty else { return }
        var list: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            if !a.isHidden { list.append(a) }
        }
        let all = list.flatMap { a in [a] + (a.burstIdentifier.map(PhotoParts.burst) ?? []) }
        guard !all.isEmpty else { return }
        do {
            nonisolated(unsafe) let assets = all
            try await PHPhotoLibrary.shared().performChanges { for a in assets { PHAssetChangeRequest(for: a).isHidden = true } }
            let entries = list.compactMap { Ledger.shared.record(local: $0.localIdentifier) }.flatMap(\.entries)
            state.hidden = Array(Set(state.hidden).union(entries)).sorted()
            save()
        } catch { Log.note("restore: \(list.count) not hidden in Photos (\((error as NSError).code))") }
    }

    /// Is this photo in Apple's Hidden album because of a restore? Hide leaves it there.
    func concealed(_ entry: Int64?) -> Bool { entry.map(state.hidden.contains) ?? false }
    func unhidden(_ entries: [Int64]) {
        guard !state.hidden.isEmpty, !Set(state.hidden).isDisjoint(with: entries) else { return }
        state.hidden.removeAll(where: entries.contains)
        save()
    }

    // MARK: Small copies

    /// Those whose original is back, all that are ready now, with one question of iOS. By a tap; the run goes on meanwhile.
    /// They go to Apple's Recently Deleted, which only the owner can empty: until then their space is not free.
    func removeCopies() async {
        let lids = state.copies, size = state.copyBytes ?? 0
        guard !removingCopies, !lids.isEmpty else { return }
        removingCopies = true
        defer { removingCopies = false }
        // the original left again since then (Free Up Space): the copy stands for it once more
        let needed = Set(Ledger.shared.records.values.filter(\.freed).compactMap(\.standIn))
        var going: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: lids.filter { !needed.contains($0) }, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            // edited in Photos since: that is somebody's work, and only there
            let edited = PHAssetResource.assetResources(for: a).contains { $0.type == .adjustmentData || $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }
            if !edited { going.append(a) }
        }
        do { if !going.isEmpty { try await FreeUp.deleteFromLibrary(going) } } catch { return }   // "Don't Allow": they stay on the list
        state.copies.removeAll(where: Set(lids).contains)
        state.copyBytes = state.copies.isEmpty ? 0 : max(0, (state.copyBytes ?? 0) - size)
        removedCopies += going.count
        save()
        PhotoIndex.shared.rebuild()
        kick()
    }

    // MARK: Shared albums that are gone from iCloud

    /// The album again, as one of the owner's own, with the photos that were synced to Drime.
    private func remake(_ id: String) async -> (failed: [String], skipped: Int) {
        guard let a = AlbumSync.shared.gone.first(where: { $0.id == id }) else { return ([], 0) }
        var failed: [String] = [], skipped = 0
        let open = a.kept.filter { x in x.entry.map { !(state.made[id]?.done.contains($0) ?? false) } ?? false }
        guard !open.isEmpty else { return ([], 0) }
        left += open.count; leftBytes += open.reduce(0) { $0 + ($1.size ?? 0) }
        let known = state.made[id].map { PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [$0.lid], options: nil).count > 0 } ?? false
        if !known {
            guard let new = try? await Albums.create(a.title, assets: []) else { return (open.compactMap(\.entry).map(AlbumSync.itemID), 0) }
            state.made[id] = .init(lid: new.collection.localIdentifier, done: state.made[id]?.done ?? [])
            save()
        }
        guard let album = state.made[id]?.lid else { return (failed, skipped) }
        for x in open {
            guard !Task.isCancelled, let e = x.entry, let hash = x.hash else { break }
            guard Rules.fits(x.size ?? 0, free: ShareService.freeSpace, onTheWay: 0, keep: keepGB) else { skipped += 1; continue }
            guard await add(x, hash, to: album) else { if !Task.isCancelled { failed.append(AlbumSync.itemID(e)) }; continue }
            state.made[id]?.done.append(e)
            left -= 1; leftBytes -= x.size ?? 0
            state.done += 1; state.doneBytes += x.size ?? 0
            save()
        }
        return (failed, skipped)
    }

    /// No record in the ledger: the copy in "Synced Albums" is never a backup (`AlbumSync.holds`). As a photo of the owner's
    /// own it is backed up like any other from now on.
    private func add(_ x: SyncedItem, _ hash: String, to album: String) async -> Bool {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let name = x.name ?? x.file ?? (x.video ? "VIDEO.MOV" : "PHOTO.JPG")
        guard case .file(let main) = await PhotoParts.fetch(hash, sha: x.sha, name: x.file ?? name, in: dir, size: x.size) else { return false }
        var m = PhotoParts.Made(files: [(x.video ? PhotoFile.Kind.video : PhotoFile.Kind.photo, main, name)],
                                about: PhotoFrame(date: Date(timeIntervalSince1970: x.taken), latitude: nil, longitude: nil, favorite: false, albums: [album]))
        m.placeInFile = true
        if let live = x.liveHash {
            let n = (name as NSString).deletingPathExtension + ".MOV"
            guard case .file(let f) = await PhotoParts.fetch(live, sha: nil, name: n, in: dir) else { return false }
            m.files.append((PhotoFile.Kind.motion, f, n))
        }
        guard !Task.isCancelled else { return false }
        return await PhotoParts.make([m], edit: false) != nil
    }
}
