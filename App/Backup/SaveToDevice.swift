import Photos
import SwiftUI
import UIKit

/// "Save to Device": the full original of a photo that is only in Drime goes back into Photos – with its motion, edit,
/// date, place and albums – so that Apple's Photos and every other app can work with it. It stays the same item in this app
/// (people, caption and favorite are kept), nothing is uploaded again, and what is edited elsewhere is backed up like any
/// other edit. "Remove from Device" takes it away again at once; Free Up Space offers it like any other photo once it has
/// been left alone for `rest`.
@MainActor
enum SaveToDevice {
    struct Report {
        var saved = 0, failed = 0, unedited = 0
        /// Compressed copies that are still in Photos ("Don't Allow")
        var copies = 0
        var cancelled = false
    }

    // MARK: What the menus offer

    /// Seconds after saving or the last edit before Free Up Space offers the original again
    static var rest: Double = 7 * 86_400
    static func isResting(_ r: BackupRecord) -> Bool {
        guard let kept = r.kept else { return false }
        return Date().timeIntervalSince1970 < max(kept, r.modified) + rest
    }

    enum Offer { case save, remove }
    static func offer(_ ids: [String]) -> Offer? {
        if ids.contains(where: isAway) { return .save }
        if ids.contains(where: isKept) { return .remove }
        return nil
    }
    /// The original is in Drime only. Not hidden ones: in Photos everybody would see them.
    static func isAway(_ id: String) -> Bool {
        guard let it = PhotoIndex.shared.ownItem(id), !it.asset.isHidden, it.asset.trashedAt == nil else { return false }
        switch it.source {
        case .local: return false
        case .freed(let k): return Ledger.shared.record(local: k)?.snapshot != nil
        case .cloud: return true
        }
    }
    static func isKept(_ id: String) -> Bool {
        PhotoIndex.shared.ownItem(id)?.localID.flatMap { Ledger.shared.record(local: $0) }?.kept != nil
    }

    // MARK: Save

    private static var running = false

    /// At once a few: most of it is waiting for Drime
    private static let parallel = 3

    static func save(_ ids: [String], step: (Int) -> Void = { _ in }) async -> Report {
        var report = Report()
        let items = ids.filter(isAway).compactMap { PhotoIndex.shared.ownItem($0) }
        let away = items.compactMap { it in record(of: it).map { (it, $0) } }
        report.failed = items.count - away.count
        var saved: [CatalogItem] = [], copies: Set<String> = [], done = 0
        await withTaskGroup(of: (Int, Bool?).self) { g in
            var next = 0
            func start() {
                guard next < away.count, !Task.isCancelled else { return }
                let i = next, r = away[i].1, unknown = away[i].0.source == .cloud(r.entryID)
                next += 1
                g.addTask { (i, await PrivateHide.bring(back: r, unknown: unknown)) }
            }
            for _ in 0..<parallel { start() }
            while let (i, edited) = await g.next() {
                done += 1
                step(done)
                if let edited {
                    let it = away[i].0
                    saved.append(it)
                    copies.formUnion([it.standIn, away[i].1.standIn].compactMap { $0 } + it.copies)
                    if !edited { report.unedited += 1 }
                } else { report.failed += 1 }
                start()
            }
            report.failed += away.count - next
        }
        report.cancelled = Task.isCancelled
        report.saved = saved.count
        PhotoIndex.shared.rebuild()
        // The compressed copies make way for the originals, with one question of iOS. (Not one for each photo, and never
        // before the original is there.) Declined, they stay what they are: copies, not photos of their own.
        if !copies.isEmpty {
            var there: [PHAsset] = []
            PHAsset.fetchAssets(withLocalIdentifiers: Array(copies), options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in there.append(a) }
            if !there.isEmpty {
                do { try await FreeUp.deleteFromLibrary(there) } catch { report.copies = there.count }
            }
        }
        PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        return report
    }

    /// The record the photo is made from. A photo that never was on this iPhone gets one now.
    static func record(of it: CatalogItem) -> BackupRecord? {
        let ledger = Ledger.shared
        switch it.source {
        case .local: return nil
        case .freed(let k):
            guard var r = ledger.record(local: k), r.freed, var s = r.snapshot else { return nil }
            s.favorite = it.asset.isFavorite
            if r.liveEntryHash == nil { s.live = false }
            // the copy may have been put into other albums since
            if let copy = it.standIn, let a = PhotoParts.photo(copy) {
                var albums: [String] = []
                PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in albums.append(c.localIdentifier) }
                s.albums = albums
            }
            r.snapshot = s
            return r
        case .cloud(let e):
            guard let c = ledger.cloud[e] else { return nil }
            var r = BackupRecord(localID: "drime/\(e)", assetID: it.asset.id, modified: it.taken.timeIntervalSince1970,
                                 entryID: e, entryHash: c.hash, sha256: c.fileHash, size: c.size, name: c.name)
            let motion = it.liveHash.flatMap { h in ledger.cloud.values.first { $0.hash == h } }
            r.liveEntryID = motion?.entryID; r.liveEntryHash = motion?.hash
            r.freed = true
            r.snapshot = ItemSnapshot(date: it.taken, offset: it.offset, isVideo: it.asset.isVideo, width: 0, height: 0, durationMs: nil,
                                      favorite: it.asset.isFavorite, latitude: nil, longitude: nil, filename: c.name,
                                      live: motion != nil, screenshot: false, albums: [])
            return r
        }
    }

    // MARK: Remove

    /// The original leaves this device again, with a compressed copy in its place (Free Up Space for these photos only).
    /// An edit made meanwhile goes to Drime first. Returns how many stayed.
    static func remove(_ ids: [String]) async -> (removed: Int, stayed: Int) {
        let lids = ids.filter(isKept).compactMap { PhotoIndex.shared.ownItem($0)?.localID }
        guard !lids.isEmpty else { return (0, 0) }
        let safe = await BackupEngine.shared.backUpNow(lids)
        var assets: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: Array(safe), options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in assets.append(a) }
        let n = await FreeUp.shared.remove(assets)
        await PhotoIndex.shared.settled()
        return (n, lids.count - n)
    }

    // MARK: With a progress sheet and a word at the end

    static func save(_ ids: [String], app: AppModel) async {
        guard !running else { return }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else {
            Haptics.error(); app.toast("Allow access to all photos in Settings first."); return
        }
        let chosen = ids.filter(isAway)
        guard !chosen.isEmpty else { return }
        let need = AlbumShare.bytes(chosen), free = ShareService.freeSpace
        guard need + 500_000_000 < free else {
            Haptics.error()
            app.toast("These photos need \(need.formatted(.byteCount(style: .file))), and only \(free.formatted(.byteCount(style: .file))) are free.")
            return
        }
        running = true
        let awake = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer { UIApplication.shared.isIdleTimerDisabled = awake; running = false }
        let progress = ShareProgress(total: chosen.count)
        progress.title = "Saving…"
        let work = Task { await save(chosen) { progress.finished($0 - 1); if $0 == chosen.count { ShareService.close() } } }
        progress.cancel = { work.cancel() }
        let sheet = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { ShareService.showProgress(progress) }
        }
        let r = await work.value
        sheet.cancel()
        await ShareService.hideProgress()
        NotificationCenter.default.post(name: .albumsChanged, object: nil)
        if r.saved > 0 { Haptics.success() } else if !r.cancelled { Haptics.error() }
        app.toast(text(r))
    }

    static func text(_ r: Report) -> String {
        func n(_ i: Int) -> String { i == 1 ? "1 item" : "\(i) items" }
        if r.saved == 0 { return r.cancelled ? "Nothing was saved." : "Couldn’t load the original from Drime. Try again later." }
        if r.cancelled { return "Stopped. \(n(r.saved)) saved to Photos." }
        if r.failed > 0 { return "\(n(r.saved)) saved to Photos. \(n(r.failed)) couldn’t be loaded from Drime." }
        if r.unedited > 0 { return "Saved to Photos. \(n(r.unedited)) came back without the edit, which is added later." }
        if r.copies > 0 { return "Saved to Photos. The small copy is still there, too." }
        return r.saved == 1 ? "Saved to Photos" : "\(n(r.saved)) saved to Photos"
    }

    static func remove(_ ids: [String], app: AppModel) async {
        guard !running else { return }
        running = true
        defer { running = false }
        let r = await remove(ids)
        FreeUp.shared.phase = .idle
        NotificationCenter.default.post(name: .albumsChanged, object: nil)
        if r.removed == 0 { app.toast("Still on this device. The original must be safe in Drime first.") }
        else if r.stayed > 0 { app.toast("\(r.removed) removed, \(r.stayed) still on this device.") }
        else { app.toast(r.removed == 1 ? "Original removed. It is safe in Drime." : "\(r.removed) originals removed. They are safe in Drime.") }
    }
}

/// What the share button and the "Share" row of the menus open: three rows at the most.
struct ShareChoices: View {
    let ids: [String]
    let options: () -> Void
    @Environment(AppModel.self) private var app

    var body: some View {
        Button("Share…", systemImage: "square.and.arrow.up") { Task { await ShareService.share(ids, app: app) } }
            .accessibilityIdentifier("share.files")
        switch SaveToDevice.offer(ids) {
        case .save:
            Button("Save to Device", systemImage: "square.and.arrow.down") { Task { await SaveToDevice.save(ids, app: app) } }
                .accessibilityIdentifier("share.saveToDevice")
        case .remove:
            Button("Remove from Device", systemImage: "iphone.slash") { Task { await SaveToDevice.remove(ids, app: app) } }
                .accessibilityIdentifier("share.removeFromDevice")
        case nil: EmptyView()
        }
        Button("Share Options…", systemImage: "slider.horizontal.3", action: options)
            .accessibilityIdentifier("share.options")
    }
}

/// The share button of a bar. With something to choose from it opens the menu; else a tap shares at once and holding it
/// shows the menu.
struct ShareButton<L: View>: View {
    let ids: [String]
    let options: () -> Void
    @ViewBuilder let label: () -> L
    @Environment(AppModel.self) private var app

    var body: some View {
        if SaveToDevice.offer(ids) != nil {
            Menu { ShareChoices(ids: ids, options: options) } label: { label() }
        } else {
            Menu { ShareChoices(ids: ids, options: options) } label: { label() } primaryAction: { Task { await ShareService.share(ids, app: app) } }
        }
    }
}
