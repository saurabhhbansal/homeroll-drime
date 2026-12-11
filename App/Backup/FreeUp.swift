import SwiftUI
import Photos

/// "Free Up Space" – like iCloud's "Optimize iPhone Storage": the original stays in Drime, the iPhone keeps a
/// small and a screen-size preview so the library looks exactly the same; zooming, sharing or editing downloads the
/// original. Only items Drime proves it holds (it hashes the stored copy and compares with the bytes on this iPhone)
/// are removed. iOS asks before deleting and keeps them 30 days in "Recently Deleted".
@MainActor @Observable
final class FreeUp {
    static let shared = FreeUp()
    struct Plan { let assets: [PHAsset]; let bytes: Int64 }
    enum Phase: Equatable { case idle, checking, done(Int, Int64), failed(String) }
    var phase: Phase = .idle
    var progress = ""

    /// Candidates: older than `days` days (0 = all), favorites optionally kept, current version backed up.
    func plan(olderThan days: Int, keepFavorites: Bool) async -> Plan? {
        phase = .checking
        let records = Ledger.shared.records.values.filter { !$0.freed }
        guard !records.isEmpty else { phase = .done(0, 0); return Plan(assets: [], bytes: 0) }
        let limit = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: records.map(\.localID), options: PhotoIndex.fetchOptions(hidden: true))
        var ok: [PHAsset] = []
        fetched.enumerateObjects { a, _, _ in
            if days > 0, (a.creationDate ?? Date()) > limit { return }
            if keepFavorites, a.isFavorite { return }
            if !BackupEngine.shared.currentVersionBackedUp(a) { return }
            ok.append(a)
        }
        let bytes = await Task.detached(priority: .utility) { ok.reduce(Int64(0)) { $0 + Self.size(of: $1) } }.value
        phase = .idle
        return Plan(assets: ok, bytes: bytes)
    }

    func delete(_ plan: Plan) async {
        phase = .checking
        var verified: [PHAsset] = []
        var snapshots: [String: ItemSnapshot] = [:]
        for (i, a) in plan.assets.enumerated() {
            progress = String(localized: "Verifying in Drime … \(i + 1) of \(plan.assets.count)")
            guard !Task.isCancelled, var r = Ledger.shared.record(local: a.localIdentifier) else { continue }
            do {
                if !r.verified {
                    guard try await Self.verify(a, r) else { continue }
                    r.verified = true
                    Ledger.shared.save(r)
                }
                await keepPreviews(a, r)
                snapshots[a.localIdentifier] = Self.snapshot(a, r)
                verified.append(a)
            } catch {
                continue   // not provable now (offline, missing in Drime) → stays on the iPhone
            }
        }
        progress = ""
        guard !verified.isEmpty else { phase = .done(0, 0); return }
        do {
            try await Self.deleteFromLibrary(verified)
            var bytes: Int64 = 0
            for a in verified {
                guard var r = Ledger.shared.record(local: a.localIdentifier) else { continue }
                r.freed = true
                r.snapshot = snapshots[a.localIdentifier]
                Ledger.shared.save(r)
                bytes += r.size
            }
            PhotoIndex.shared.rebuild()
            phase = .done(verified.count, max(bytes, plan.bytes * Int64(verified.count) / Int64(max(1, plan.assets.count))))
        } catch {
            phase = .idle   // "Don't Allow" in iOS' prompt ends here too
        }
    }

    /// Drime hashes its stored copy; it must equal the SHA-256 of the file on this iPhone (photo and Live Photo motion).
    private static func verify(_ a: PHAsset, _ r: BackupRecord) async throws -> Bool {
        let res = PHAssetResource.assetResources(for: a)
        let mainType: PHAssetResourceType = a.mediaType == .video ? .video : .photo
        guard let main = res.first(where: { $0.type == mainType }) else { return false }
        let sha = try await localHash(main)
        guard try await DrimeAPI.shared.verify(r.entryID, sha256: sha) else { return false }
        if a.mediaSubtypes.contains(.photoLive) {
            guard let pv = res.first(where: { $0.type == .pairedVideo }), let live = r.liveEntryID else { return false }
            guard try await DrimeAPI.shared.verify(live, sha256: try await localHash(pv)) else { return false }
        }
        return true
    }

    private static func localHash(_ res: PHAssetResource) async throws -> String {
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("backup-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: f) }
        try await MediaSource.write(res, to: f, network: true)
        return try await Task.detached(priority: .utility) { try BackupEngine.sha256(of: f).0 }.value
    }

    /// Thumbnail and screen-size preview stay on the iPhone (like iCloud's optimized versions).
    private func keepPreviews(_ a: PHAsset, _ r: BackupRecord) async {
        guard let id = PhotoIndex.shared.id(forLocal: a.localIdentifier), let it = PhotoIndex.shared.item(id) else { return }
        ImageCache.shared.setHash(id, it.token, video: a.mediaType == .video)
        for (kind, size) in [(OfflineStore.Kind.thumbnail, ImmichClient.Size.thumbnail), (.preview, .preview)] where !OfflineStore.shared.has(kind, id) {
            if let img = await MediaSource.shared.image(id, size), let d = img.jpegData(compressionQuality: kind == .thumbnail ? 0.8 : 0.85) {
                OfflineStore.shared.store(kind, id, d)
            }
        }
    }

    private static func snapshot(_ a: PHAsset, _ r: BackupRecord) -> ItemSnapshot {
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        var albums: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in albums.append(c.localIdentifier) }
        let loc = a.location?.coordinate
        return ItemSnapshot(date: taken, offset: TimeZone.current.secondsFromGMT(for: taken), isVideo: a.mediaType == .video,
                            width: a.pixelWidth, height: a.pixelHeight,
                            durationMs: a.mediaType == .video ? Int(a.duration * 1000) : nil, favorite: a.isFavorite,
                            latitude: loc?.latitude, longitude: loc?.longitude, filename: r.name,
                            live: a.mediaSubtypes.contains(.photoLive), screenshot: a.mediaSubtypes.contains(.photoScreenshot),
                            albums: albums)
    }

    /// Photos runs the change block on its own queue – hence without MainActor isolation.
    nonisolated private static func deleteFromLibrary(_ assets: [PHAsset]) async throws {
        let list = assets as NSArray
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(list) }
    }

    /// Size of the files on the iPhone (photo, motion, edit)
    nonisolated static func size(of a: PHAsset) -> Int64 {
        PHAssetResource.assetResources(for: a).reduce(Int64(0)) { $0 + ((($1.value(forKey: "fileSize") as? NSNumber)?.int64Value) ?? 0) }
    }
}

struct FreeUpSection: View {
    @State private var free = FreeUp.shared
    @AppStorage("freeup.days") private var days = 30
    @AppStorage("freeup.keepFavorites") private var keepFavorites = true
    @State private var plan: FreeUp.Plan?

    var body: some View {
        Section {
            Picker(String(localized: "Fotos älter als"), selection: $days) {
                Text(String(localized: "7 Tage")).tag(7); Text(String(localized: "30 Tage")).tag(30)
                Text(String(localized: "1 Jahr")).tag(365); Text(String(localized: "Alle")).tag(0)
            }
            Toggle(String(localized: "Favoriten auf dem iPhone behalten"), isOn: $keepFavorites)
            Button {
                Task { plan = await free.plan(olderThan: days, keepFavorites: keepFavorites) }
            } label: {
                HStack {
                    Label(String(localized: "Speicher freigeben …"), systemImage: "externaldrive.badge.checkmark")
                    if free.phase == .checking { Spacer(); ProgressView() }
                }
            }
            .disabled(free.phase == .checking)
            if !free.progress.isEmpty { Text(free.progress).font(.footnote).foregroundStyle(.secondary) }
            if case .done(let n, let b) = free.phase {
                Text(n == 0 ? String(localized: "Nothing to remove – no matching photos are in Drime yet.")
                            : String(localized: "\(n) Objekte vom iPhone gelöscht · \(ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) frei"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } header: { Text(String(localized: "iPhone-Speicher")) } footer: {
            Text(String(localized: "Like “Optimize iPhone Storage”: originals stay in Drime and the iPhone keeps previews, so your library looks the same. Zooming in, sharing or editing downloads the original. Only items Drime proves it holds unchanged are removed. iOS asks first, and Recently Deleted keeps them for 30 days."))
        }
        .confirmationDialog(confirmTitle, isPresented: Binding(get: { (plan?.assets.count ?? 0) > 0 }, set: { if !$0 { plan = nil } }),
                            titleVisibility: .visible) {
            Button(String(localized: "Vom iPhone löschen"), role: .destructive) {
                if let p = plan { Task { await free.delete(p) } }
                plan = nil
            }
        } message: { Text(String(localized: "Originals stay in Drime; previews stay on this iPhone.")) }
        .onChange(of: plan?.assets.count) { _, n in if n == 0 { free.phase = .done(0, 0) } }
    }

    private var confirmTitle: String {
        guard let p = plan else { return "" }
        let size = ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file)
        return String(localized: "\(p.assets.count) Objekte vom iPhone löschen (\(size))?")
    }
}
