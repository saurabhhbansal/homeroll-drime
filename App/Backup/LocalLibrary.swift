import UIKit
import Photos

extension Asset {
    /// Every item is a full library item (edit, favorite, share, delete); backup state is only a badge.
    var isLocalOnly: Bool { false }
    var localIdentifier: String? { MediaSource.shared.item(id)?.localID }
}

/// New photos and screenshots while the app is open, or still working after it was left → back them up right away.
final class LibraryWatcher: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = LibraryWatcher()
    private var registered = false
    private var pending: Task<Void, Never>?

    @MainActor func start() {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !registered, s == .authorized || s == .limited else { return }
        registered = true
        PHPhotoLibrary.shared().register(self)
        PhotoIndex.shared.start()
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            pending?.cancel()
            pending = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, LongWork.inFrontOrGranted || BackupEngine.shared.running else { return }
                BackupEngine.shared.libraryChanged()
            }
        }
    }
}

/// Badges on grid tiles: a ring while a photo uploads, a crossed-out cloud for recent photos not yet in Drime.
@MainActor @Observable
final class LocalPending {
    static let shared = LocalPending()
    nonisolated static let prefix = "local:"
    enum Badge: Equatable { case waiting, uploading(Double), processing }

    @ObservationIgnored weak var timeline: TimelineStore?
    private(set) var badges: [String: Badge] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    private let window: TimeInterval = 30 * 86400

    func refresh() {
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            apply(collect())
        }
    }

    private func collect() -> [String: Badge] {
        let engine = BackupEngine.shared
        guard engine.enabled, engine.connected, !engine.needsConsent else { return [:] }
        let since = Date().addingTimeInterval(-window)
        var out: [String: Badge] = [:]
        let ledger = Ledger.shared
        for it in PhotoIndex.shared.items.values where it.taken >= since {
            guard let lid = it.localID else { continue }
            if let p = engine.uploading[lid] { out[it.asset.id] = .uploading(p) }
            else if ledger.record(local: lid) == nil { out[it.asset.id] = .waiting }
        }
        for (lid, p) in engine.uploading {
            if let id = PhotoIndex.shared.id(forLocal: lid) { out[id] = .uploading(p) }
        }
        return out
    }

    private func apply(_ b: [String: Badge]) {
        guard b != badges else { return }
        badges = b
        NotificationCenter.default.post(name: .localBadgesChanged, object: nil)
    }

    /// Upload progress or finish: only this tile's ring changes, the library is not rebuilt.
    func progressChanged(_ lid: String) {
        guard let id = PhotoIndex.shared.id(forLocal: lid) else { return }
        let new: Badge? = BackupEngine.shared.uploading[lid].map { .uploading($0) }
            ?? (Ledger.shared.record(local: lid) == nil && badges[id] != nil ? .waiting : nil)
        guard badges[id] != new else { return }
        badges[id] = new
        NotificationCenter.default.post(name: .localBadgesChanged, object: nil)
    }

    func reloadSoon() { refresh() }
}

extension Notification.Name { static let localBadgesChanged = Notification.Name("localBadgesChanged") }
