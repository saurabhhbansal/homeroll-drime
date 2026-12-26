import SwiftUI
import Photos
import AVFoundation
import CryptoKit

/// "Free Up Space" – like iCloud's "Optimize iPhone Storage": the original stays in Drime, the iPhone keeps a
/// small and a screen-size preview so the library looks exactly the same; zooming, sharing or editing downloads the
/// original. Only items Drime proves it holds (it hashes the stored copy and compares with the bytes on this iPhone)
/// are removed. iOS asks before deleting and keeps them 30 days in "Recently Deleted".
@MainActor @Observable
final class FreeUp {
    static let shared = FreeUp()
    struct Plan: @unchecked Sendable { let assets: [PHAsset]; let bytes: Int64 }
    enum Phase: Equatable { case idle, checking, done(Int, Int64), failed(String) }
    var phase: Phase = .idle
    var progress = ""

    /// Candidates: older than `days` days (0 = all), favorites optionally kept, current version backed up.
    /// `quiet`: the background check, not shown as activity. The library is read off the main thread.
    func plan(olderThan days: Int, keepFavorites: Bool, quiet: Bool = false) async -> Plan? {
        if !quiet { phase = .checking }
        let ledger = Ledger.shared
        let records = ledger.records.filter { !$0.value.freed }
        guard !records.isEmpty else { if !quiet { phase = .done(0, 0) }; return Plan(assets: [], bytes: 0) }
        let hidden = Set(records.values.filter { ledger.isHidden($0) }.map(\.localID))
        let resting = Set(records.values.filter(SaveToDevice.isResting).map(\.localID))
        // compressed copies are what Free Up leaves behind: never removed for another one
        let copies = ledger.markedCopies.union(ledger.standIns.keys)
        let limit = Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date()
        let plan = await Task.detached(priority: .utility) { () -> Plan in
            var ok: [PHAsset] = [], bytes: Int64 = 0
            PHAsset.fetchAssets(withLocalIdentifiers: Array(records.keys), options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
                guard let r = records[a.localIdentifier], !copies.contains(a.localIdentifier) else { return }
                if days > 0, (a.creationDate ?? Date()) > limit { return }
                if keepFavorites, a.isFavorite { return }
                // hidden in this app: Hide removes it without a compressed copy (a copy would show it in Photos)
                if a.isHidden || hidden.contains(r.localID) { return }
                // Drime holds another form of it only (edited/converted by Drime's app): the original can't be proven
                if r.alternateOnly == true { return }
                if resting.contains(r.localID) { return }   // saved to the device or edited there only just now
                if (a.modificationDate?.timeIntervalSince1970 ?? 0) > r.modified + 1 { return }   // current version not in Drime
                let res = PHAssetResource.assetResources(for: a)
                guard Self.complete(a, res) else { return }   // a burst or RAW + JPEG: not everything is in Drime
                ok.append(a); bytes += Self.size(of: res)
            }
            return Plan(assets: ok, bytes: bytes)
        }.value
        if !quiet { phase = .idle }
        return plan
    }

    func delete(_ plan: Plan) async {
        phase = .checking
        let verified = await proven(plan.assets) { self.progress = String(localized: "Verifying in Drime … \($0) of \(plan.assets.count)") }
        progress = ""
        await remove(verified, estimate: plan.bytes * Int64(verified.count) / Int64(max(1, plan.assets.count)))
    }

    /// Before the deletion: Drime proves it holds the same bytes and – where nothing else will show the item
    /// afterwards (Hide) – its previews are stored. Free Up Space stores them itself, right before it removes.
    /// false: not provable now (offline, missing in Drime) → stays on the iPhone.
    /// `trashed` (Hide): Drime is asked again even when this was proven before. An earlier proof says nothing about a
    /// file that was deleted in Drime since (on the web, by another device), and Hide keeps no copy in Photos.
    func prepare(_ a: PHAsset, storePreviews: Bool = true, trashed: Set<Int64>? = nil) async -> Bool {
        await prove(a, storePreviews: storePreviews, trashed: trashed) == .proven
    }

    /// Those of them Drime proves it holds, in their order; four at a time (each mostly waits for Drime).
    func proven(_ assets: [PHAsset], _ step: @escaping @MainActor (Int) -> Void) async -> [PHAsset] {
        struct One: @unchecked Sendable { let a: PHAsset }
        var ok = Set<String>(), done = 0, next = 0
        await withTaskGroup(of: String?.self) { g in
            func start() {
                guard next < assets.count, !Task.isCancelled else { return }
                let one = One(a: assets[next]); next += 1
                g.addTask { await FreeUp.shared.prepare(one.a, storePreviews: false) ? one.a.localIdentifier : nil }
            }
            for _ in 0..<4 { start() }
            while let lid = await g.next() {
                done += 1; step(done)
                if let lid { ok.insert(lid) }
                start()
            }
        }
        return assets.filter { ok.contains($0.localIdentifier) }
    }

    /// `missing`: Drime does not have these bytes. `unknown`: it could not be asked now, or the file could not be read.
    enum Proof { case proven, missing, unknown }

    /// `listed`: what Drime has listed a moment ago (entry → SHA-256). Saves one request per photo proven before.
    /// Notes in `HideWatch` what it is doing and, if it fails, why.
    func prove(_ a: PHAsset, storePreviews: Bool = true, trashed: Set<Int64>? = nil, listed: [Int64: String] = [:]) async -> Proof {
        guard let r = Ledger.shared.record(local: a.localIdentifier), !r.freed, !Ledger.shared.isStandIn(a.localIdentifier) else {
            HideWatch.shared.failed(a.localIdentifier, .record); return .unknown
        }
        let lid = a.localIdentifier, watch = HideWatch.shared
        func shown() async -> Proof {
            guard storePreviews else { return .proven }
            watch.now(lid, .preview)
            guard let trouble = await keepPreviews(a) else { return .proven }
            watch.failed(lid, trouble)
            return .unknown
        }
        do {
            let files = [r.entryID, r.liveEntryID, r.editedEntryID]
            // Hide, and every file was proven before (the current version of the photo is backed up): Drime is asked once
            // more, but nothing is read again – or many photos would start over each time
            if let trashed, r.verified, BackupRules.proven(files, by: r.proven) {
                watch.now(lid, .drime)
                if try await Self.holds(r, trashed: trashed, listed: listed) { return await shown() }
            }
            if trashed != nil || !r.verified || !BackupRules.proven(files, by: r.proven) {
                guard BackupRules.stillInDrime(files, trashed: trashed ?? []), let proofs = try await Self.verify(a, r, hiding: trashed != nil) else {
                    Self.unproven(r)
                    watch.failed(lid, .missing)
                    return .missing
                }
                // The check takes a while: only the proof is noted, on the record as it is now
                guard var now = Ledger.shared.record(local: lid), !now.freed, [now.entryID, now.liveEntryID, now.editedEntryID] == files else {
                    watch.failed(lid, .record); return .unknown
                }
                now.verified = true; now.proven = proofs
                Ledger.shared.save(now)
            }
            return await shown()
        } catch {
            if case DrimeError.http(404, _) = error { Self.unproven(r); watch.failed(lid, .missing); return .missing }   // Drime does not know the file any more
            watch.failed(lid, error)
            return .unknown
        }
    }

    /// A batch is on its way out of Photos: its previews must not be tidied up now.
    private(set) var removing = false { didSet { BackupEngine.shared.keepAwake() } }      // iOS asks only while the app is in front

    /// Which of these Drime still holds. The proof can be days old (Optimize collects items in the background), so it is
    /// asked again right before the removal. nil: Drime can't be reached.
    private func stillInDrime(_ assets: [PHAsset]) async -> [PHAsset]? {
        progress = String(localized: "Verifying in Drime …")
        defer { progress = "" }
        guard let trash = try? await DrimeAPI.shared.trashedMedia() else { return nil }
        let trashed = Set(trash.map(\.id))
        var records: [BackupRecord] = [], held = Set<String>()
        for a in assets {
            guard let r = Ledger.shared.record(local: a.localIdentifier) else { continue }
            if BackupRules.proven([r.entryID, r.liveEntryID, r.editedEntryID], by: r.proven) { records.append(r) }
            // checked by an earlier version, which kept no proof of each file: all of it now
            else if await prepare(a, storePreviews: false, trashed: trashed) { held.insert(a.localIdentifier) }
        }
        await withTaskGroup(of: String?.self) { g in
            var next = 0
            func start() {
                guard next < records.count, !Task.isCancelled else { return }
                let r = records[next]; next += 1
                g.addTask { await Self.stillProven(r, trashed: trashed) ? r.localID : nil }
            }
            for _ in 0..<4 { start() }
            while let lid = await g.next() {
                if let lid { held.insert(lid) }
                start()
            }
        }
        return assets.filter { held.contains($0.localIdentifier) }
    }

    /// What the last removal did not get to ("Don't Allow", Drime out of reach): localIdentifiers
    @ObservationIgnored private(set) var left: [String] = []
    /// So many at a time. The compressed copies are made before iOS asks, so thousands at once would need much space on an
    /// iPhone that has none, and be lost when the app is closed before the end.
    static var part = 500

    /// iOS asks once for each part ("Allow … to delete N photos?"); then its items are marked as freed.
    @discardableResult
    func remove(_ chosen: [PHAsset], estimate: Int64 = 0) async -> Int {
        left = []
        guard !chosen.isEmpty else { phase = .done(0, 0); return 0 }
        guard !RestoreOriginals.shared.active else { phase = .failed(String(localized: "Originals are being restored.")); left = chosen.map(\.localIdentifier); return 0 }
        phase = .checking
        removing = true
        defer { removing = false; progress = "" }
        var rest = chosen, gone = 0, bytes: Int64 = 0, end = Ending.done
        while !rest.isEmpty, end == .done, !Task.isCancelled {
            let r = await removePart(Array(rest.prefix(Self.part)), before: chosen.count - rest.count, of: chosen.count)
            gone += r.gone; bytes += r.bytes; end = r.end
            if r.end == .done { rest.removeFirst(r.seen) }
            if r.seen == 0 { break }
        }
        left = rest.map(\.localIdentifier)
        if gone > 0 {
            PhotoIndex.shared.rebuild()
            phase = .done(gone, rest.isEmpty ? max(bytes, estimate) : bytes)
            Haptics.success()
        } else {
            switch end {
            case .done: phase = .done(0, 0); Haptics.warning()
            case .declined: phase = .idle   // "Don't Allow" in iOS' prompt ends here too
            case .offline: phase = .failed(String(localized: "Drime can’t be reached. Nothing was removed."))
            }
        }
        return gone
    }
    private enum Ending { case done, declined, offline }

    /// `seen`: how many of them were dealt with – fewer than given where the copies would have taken too much space.
    private func removePart(_ chosen: [PHAsset], before: Int, of total: Int) async -> (gone: Int, bytes: Int64, seen: Int, end: Ending) {
        guard let held = await stillInDrime(chosen) else { return (0, 0, 0, .offline) }
        let there = Set(held.map(\.localIdentifier))
        var snapshots: [String: ItemSnapshot] = [:]
        // The compressed copies that stay in Photos in the originals' place (made now, added after iOS' prompt).
        // Nothing is removed without one, nor without its previews in the app – a fallback for the moment between
        // the deletion and the copy's arrival in Photos, dropped right after.
        var copies: [StandIn.Prepared] = [], space: Int64 = 0, seen = 0
        let room = max(300_000_000, ShareService.freeSpace / 4)
        for a in chosen {
            guard !Task.isCancelled, space < room else { break }
            seen += 1
            guard there.contains(a.localIdentifier), !Ledger.shared.isStandIn(a.localIdentifier) else { continue }   // stays, like everything without a new copy
            progress = String(localized: "Making previews … \(before + seen) of \(total)")
            guard let r = Ledger.shared.record(local: a.localIdentifier), await keepPreviews(a) == nil else { continue }
            let s = Self.snapshot(a, r)
            snapshots[a.localIdentifier] = s
            if let p = await StandIn.prepare(a, name: s.filename, albums: s.albums) {
                copies.append(p)
                space += Int64((try? p.file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            }
        }
        progress = ""
        let made = Set(copies.map(\.localID))
        // hidden, edited or deleted while the copies were made: stays as it is
        var going: [PHAsset] = []
        PHAsset.fetchAssets(withLocalIdentifiers: Array(made), options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            guard let r = Ledger.shared.record(local: a.localIdentifier), !a.isHidden, !Ledger.shared.isHidden(r),
                  BackupEngine.shared.currentVersionBackedUp(a) else { return }
            going.append(a)
        }
        let leaving = Set(going.map(\.localIdentifier))
        for p in copies where !leaving.contains(p.localID) { try? FileManager.default.removeItem(at: p.file) }
        copies.removeAll { !leaving.contains($0.localID) }
        dropLeftovers(chosen.prefix(seen).filter { there.contains($0.localIdentifier) && !leaving.contains($0.localIdentifier) })
        guard !going.isEmpty else { return (0, 0, seen, .done) }
        do {
            try await Self.deleteFromLibrary(going)
        } catch {
            for p in copies { try? FileManager.default.removeItem(at: p.file) }
            dropLeftovers(going)
            return (0, 0, seen, .declined)
        }
        // First of all: they are gone from Photos and shown from Drime now. (Ended by iOS while the copies are added,
        // the app would otherwise know nothing of these items any more; the offline sync makes missing copies later.)
        var bytes: Int64 = 0
        Ledger.shared.together {
            for a in going {
                guard var r = Ledger.shared.record(local: a.localIdentifier) else { continue }
                // Once Photos no longer owns this item, its hidden flag must survive in our catalog.
                if a.isHidden || Ledger.shared.isHidden(r) { Ledger.shared.setHidden(r.assetID, true) }
                r.freed = true
                r.kept = nil
                r.snapshot = snapshots[a.localIdentifier]
                Ledger.shared.save(r)
                bytes += r.size
            }
        }
        // hidden while iOS was asking: a copy would show it in Photos
        for p in copies where Ledger.shared.record(local: p.localID).map({ Ledger.shared.isHidden($0) }) ?? true { try? FileManager.default.removeItem(at: p.file) }
        copies.removeAll { p in Ledger.shared.record(local: p.localID).map { Ledger.shared.isHidden($0) } ?? true }
        // In small batches, each recorded at once: an unknown copy would show as a second photo.
        for start in stride(from: 0, to: copies.count, by: 25) {
            let added = await StandIn.add(Array(copies[start..<min(copies.count, start + 25)]))
            for (lid, made) in added {
                guard var r = Ledger.shared.record(local: lid) else { continue }
                r.standIn = made.lid; r.standInSize = made.size
                Ledger.shared.save(r)
                OfflineStore.shared.remove(r.assetID)   // previews come from the copy in Photos: no second copy
                bytes -= made.size
            }
        }
        return (going.count, bytes, seen, .done)
    }

    /// Items that stay on the iPhone after all: iOS draws them from the original, a large preview would be a leftover.
    private func dropLeftovers(_ assets: [PHAsset]) {
        for a in assets {
            if let r = Ledger.shared.record(local: a.localIdentifier) { OfflineStore.shared.remove(.preview, r.assetID) }
        }
    }

    /// Drime hashes its stored copy; it must equal the SHA-256 of the file on this iPhone (photo, Live Photo motion and
    /// the edited version).
    /// nil: at least one of them is not there.
    /// `hiding`: the other files are proven by Hide (`PhotoParts.proven`).
    private static func verify(_ a: PHAsset, _ r: BackupRecord, hiding: Bool = false) async throws -> [FileProof]? {
        let res = await PhotoEdits.resources(a)
        let video = a.mediaType == .video
        guard hiding || complete(a, res), let main = res.first(where: { $0.type == (video ? .video : .photo) }) else { return nil }
        var files: [(PHAssetResource, Int64?)] = [(main, r.entryID)]
        if a.mediaSubtypes.contains(.photoLive) {
            guard let motion = res.first(where: { $0.type == .pairedVideo }) else { return nil }
            files.append((motion, r.liveEntryID))
        }
        if let edited = res.first(where: { $0.type == (video ? .fullSizeVideo : .fullSizePhoto) }) { files.append((edited, r.editedEntryID)) }
        var proofs: [FileProof] = []
        for (file, entry) in files {
            guard let entry else { return nil }
            // a burst that was hidden before has another ID in Photos than in Drime
            HideWatch.shared.now(a.localIdentifier, .photos)
            let key = entry == r.entryID ? r.entryHash : entry == r.liveEntryID ? r.liveEntryHash : r.editedEntryHash
            let known = r.sent?.first(where: { $0.entry == entry })?.sha, size = Self.size(of: [file])
            // (read when it was sent: then Drime's server is asked first, and nothing has to be read, or loaded from iCloud)
            let first = known == nil || size >= serverLimit || tooLarge.contains(entry)
            if first, let sha = try await compared(file, entry, key, of: a) { proofs.append(FileProof(entry: entry, sha: sha)); continue }
            let sha: String
            if let known { sha = known }
            else { sha = try await localHash(file, burst: a.burstIdentifier, as: r.burstIDs?.first) { HideWatch.shared.moved(a.localIdentifier, $0, part: $1) } }
            HideWatch.shared.now(a.localIdentifier, .drime)
            do {
                guard try await confirmed(entry, key, sha, size, of: a.localIdentifier, hiding: hiding, given: first) else { return nil }
            } catch is TooLarge {
                if let sha = try await compared(file, entry, key, of: a) { proofs.append(FileProof(entry: entry, sha: sha)); continue }
                guard try await confirmed(entry, key, sha, size, of: a.localIdentifier, hiding: hiding, given: true) else { return nil }
            }
            proofs.append(FileProof(entry: entry, sha: sha))
        }
        return proofs
    }

    /// From this size on a file is read back when Drime can't check it by itself.
    static var large: Int64 = 1_000_000_000
    /// From about here on its server gives up every time (measured: after 120 s).
    private static let serverLimit: Int64 = 4_500_000_000
    private struct TooLarge: Error {}
    private static var readBacks: [Int64: ReadBack] = [:], tooLarge = Set<Int64>()

    /// A large file: Drime's server needs minutes to read it, and gives up from about 5 GB on. Its storage keeps a checksum
    /// of what it has received, which is made here from the original in Photos: nothing is sent or loaded.
    /// The SHA-256 of the file if both are the same. nil: no such checksum, or another one – Drime's server is asked then.
    private static func compared(_ file: PHAssetResource, _ entry: Int64, _ hash: String?, of a: PHAsset) async throws -> String? {
        let size = Self.size(of: [file]), lid = a.localIdentifier
        guard size >= large, a.burstIdentifier == nil, let hash, !hash.isEmpty, let stored = try? await DrimeAPI.shared.storedTag(hash), stored.size == size else { return nil }
        let parts = StoredSum.parts(stored.tag, size: size)
        guard !parts.isEmpty else { return nil }
        // (the entry still has this file, and it is not another one by now)
        guard try await DrimeAPI.shared.entry(entry).hash == hash else { return nil }
        let sums = StoredSums(parts)
        let sha = try await localHash(file, also: { sums.add($0) }) { HideWatch.shared.moved(lid, $0, part: $1) }
        let same = await Task.detached(priority: .utility) { sums.tags().contains(stored.tag) }.value
        PerfLog.mark("hide: a large file compared by its checksum, \(same ? "the same" : "not the same")")
        return same ? sha : nil
    }

    /// Drime says that its file has this SHA-256. Several GB are too much for Drime's server: Hide reads such a file back
    /// from Drime (Wi-Fi) and compares it here, if its storage has no checksum to compare. `given`: that was tried
    /// (`compared`); else it throws `TooLarge` first.
    private static func confirmed(_ entry: Int64, _ hash: String?, _ sha: String, _ size: Int64, of lid: String, hiding: Bool, given: Bool) async throws -> Bool {
        let big = size >= large && hash?.isEmpty == false
        if !big || !tooLarge.contains(entry) {
            do { return try await DrimeAPI.shared.verify(entry, sha256: sha, retries: big ? 0 : 2) } catch {
                guard big, DrimeAPI.gaveUp(error) else { throw error }
                tooLarge.insert(entry)
                if !given { throw TooLarge() }
            }
        }
        guard hiding else { throw URLError(.timedOut) }   // Free Up Space loads nothing back: such a video stays
        guard !Connectivity.shared.expensive, !Connectivity.shared.constrained else { throw HideWatch.Reason(.wifi) }
        guard let hash, let there = try await DrimeAPI.shared.entry(entry).fileSize, there == size else { return false }
        HideWatch.shared.now(lid, .compare)
        let b = readBacks[entry] ?? ReadBack(hash, size: size)
        readBacks[entry] = b
        let got = try await DrimeAPI.shared.readBack(b) { HideWatch.shared.moved(lid, part: $0) }
        readBacks[entry] = nil
        return got.lowercased() == sha.lowercased()
    }

    /// Asks Drime once more for files proven before, without reading them on the iPhone again: they may have been
    /// deleted in Drime since. Only the answer "no" takes the proof away, not a lost connection (throws then).
    private static func holds(_ r: BackupRecord, trashed: Set<Int64>, listed: [Int64: String] = [:]) async throws -> Bool {
        let files = [r.entryID, r.liveEntryID, r.editedEntryID]
        guard BackupRules.proven(files, by: r.proven), let proofs = r.proven else { return false }
        guard BackupRules.stillInDrime(files, trashed: trashed) else { unproven(r); return false }
        do {
            for p in proofs where files.contains(p.entry) && listed[p.entry]?.lowercased() != p.sha.lowercased() {
                // Drime compared the content once: that the file is still there, the same one, is all there is to ask
                let there = try await DrimeAPI.shared.entry(p.entry)
                if let sha = there.fileHash {
                    guard sha == p.sha.lowercased() else { unproven(r); return false }
                } else {
                    guard try await DrimeAPI.shared.verify(p.entry, sha256: p.sha) else { unproven(r); return false }
                }
            }
            return true
        } catch DrimeError.http(404, _) {
            unproven(r); return false
        }
    }
    private static func stillProven(_ r: BackupRecord, trashed: Set<Int64>) async -> Bool {
        (try? await holds(r, trashed: trashed)) ?? false
    }

    /// Is the original of a freed item still in Drime, so that its compressed copy may leave Photos? nil: yes, else why not.
    /// (Records of earlier versions know the hash of the original only.)
    static func originalMissing(_ r: BackupRecord, trashed: Set<Int64>) async -> HideTrouble? {
        guard BackupRules.stillInDrime([r.entryID, r.liveEntryID, r.editedEntryID], trashed: trashed) else { return .missing }
        do {
            let there = try await DrimeAPI.shared.entry(r.entryID), same = there.hash == r.entryHash
            let proof = r.proven?.first { $0.entry == r.entryID }?.sha
            guard let sha = proof ?? r.sha256 else { return same ? nil : .missing }
            // compared once, before the original left: that it is still the same file is all there is to ask (see `holds`)
            if proof != nil, let now = there.fileHash { return now == sha.lowercased() ? nil : .missing }
            do { return try await DrimeAPI.shared.verify(r.entryID, sha256: sha) ? nil : .missing } catch {
                // a video of several GB: Drime can't read it in time
                guard proof != nil, same, DrimeAPI.gaveUp(error) else { throw error }
                return nil
            }
        } catch DrimeError.http(404, _) { return .missing } catch { return .drime }
    }

    private static func unproven(_ r: BackupRecord) {
        guard var now = Ledger.shared.record(local: r.localID), now.verified || now.proven != nil else { return }
        now.verified = false; now.proven = nil
        Ledger.shared.save(now)
    }

    /// Every file of the item is one the backup uploads. The other frames of a burst and the RAW beside a JPEG are not:
    /// removing the item would lose them.
    nonisolated static func complete(_ a: PHAsset, _ res: [PHAssetResource]) -> Bool {
        BackupRules.mayLeavePhotos(burst: a.representsBurst, hasAlternatePhoto: res.contains { $0.type == .alternatePhoto })
    }

    /// SHA-256 of a file in Photos, read as it comes: no copy on the disk, and PhotoKit really stops when this is
    /// cancelled or takes too long (a request that is only left alone goes on and keeps the next ones waiting).
    /// `as`: with this burst ID in place of its own (`BurstID`). `moved`: another piece has arrived, and how far that is.
    static func localHash(_ res: PHAssetResource, burst: String? = nil, as other: String? = nil, network: Bool = true,
                          also: (@Sendable (Data) -> Void)? = nil, moved: (@Sendable (HideTrouble, Double?) -> Void)? = nil) async throws -> String {
        let burst = burst != other && other != nil ? burst : nil
        let got = Hashing(whole: burst != nil)
        // (never without a limit: Photos does not always answer for an original in iCloud)
        let all = Self.size(of: [res]), read = Counter()
        try await BackupEngine.read(res, network: network, stall: 90, loading: { if read.add(0) == 0, $0 < 1 { moved?(.icloud, $0) } }) { d in
            got.add(d); also?(d)
            let n = read.add(Int64(d.count))
            moved?(.photos, all > 0 ? min(1, Double(n) / Double(all)) : nil)
        }
        return try await Task.detached(priority: .utility) {
            guard let burst, let other else { return got.sha() }
            return SHA256.hash(data: try BurstID.replaced(got.data, [burst], with: other)).map { String(format: "%02x", $0) }.joined()
        }.value
    }
    /// PhotoKit hands out the pieces one after the other, on a queue of its own.
    private final class Hashing: @unchecked Sendable {
        private let lock = NSLock(), whole: Bool
        private var hash = SHA256(), all = Data()
        init(whole: Bool) { self.whole = whole }
        func add(_ d: Data) { lock.withLock { if whole { all.append(d) } else { hash.update(data: d) } } }
        var data: Data { lock.withLock { all } }
        func sha() -> String { lock.withLock { hash.finalize().map { String(format: "%02x", $0) }.joined() } }
    }

    /// Thumbnail and screen-size preview in the app's store (from the compressed copy while it is still in Photos).
    /// nil when both are stored – without a thumbnail the item would show as an empty tile once Photos has it no more.
    nonisolated static func keepPreviews(_ id: String) async -> HideTrouble? {
        let store = OfflineStore.shared, source = MediaSource.shared
        for (kind, size) in [(OfflineStore.Kind.preview, ImmichClient.Size.preview), (.thumbnail, .thumbnail)] where !store.has(kind, id) {
            var img = await source.image(id, size)
            // (of an original in iCloud, Photos may hand out the large picture only)
            if img == nil, kind == .thumbnail, let d = store.data(.preview, id) { img = MediaSource.downscale(d, edge: MediaSource.pixels(size)) }
            guard let d = img?.jpegData(compressionQuality: kind == .thumbnail ? 0.8 : 0.85) else { return .preview }
            store.store(kind, id, d)
            guard store.has(kind, id) else { return .save }
        }
        store.touch(.preview, id)   // in use: not a leftover, however old
        return nil
    }
    private func keepPreviews(_ a: PHAsset) async -> HideTrouble? {
        guard let id = PhotoIndex.shared.id(forLocal: a.localIdentifier), let it = PhotoIndex.shared.item(id) else { return .held }
        ImageCache.shared.setHash(id, it.token, video: a.mediaType == .video)
        return await Self.keepPreviews(id)
    }

    static func snapshot(_ a: PHAsset, _ r: BackupRecord) -> ItemSnapshot {
        let taken = a.creationDate ?? a.modificationDate ?? Date()
        var albums: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in albums.append(c.localIdentifier) }
        let loc = a.location?.coordinate
        return ItemSnapshot(date: taken, offset: TimeZone.current.secondsFromGMT(for: taken), isVideo: a.mediaType == .video,
                            width: a.pixelWidth, height: a.pixelHeight,
                            durationMs: a.mediaType == .video ? Int(a.duration * 1000) : nil, favorite: a.isFavorite,
                            latitude: loc?.latitude, longitude: loc?.longitude, filename: r.name,
                            live: a.mediaSubtypes.contains(.photoLive), screenshot: a.mediaSubtypes.contains(.photoScreenshot),
                            screenRecording: a.mediaSubtypes.contains(.videoScreenRecording),
                            albums: albums)
    }

    /// Photos runs the change block on its own queue – hence without MainActor isolation.
    nonisolated static func deleteFromLibrary(_ assets: [PHAsset]) async throws {
        let list = assets as NSArray
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.deleteAssets(list) }
    }

    /// Size of the files on the iPhone (photo, motion, edit)
    nonisolated static func size(of a: PHAsset) -> Int64 { size(of: PHAssetResource.assetResources(for: a)) }
    nonisolated static func size(of res: [PHAssetResource]) -> Int64 {
        res.reduce(Int64(0)) { $0 + ($1.bytes ?? 0) }
    }
}

/// "Free Up Space" under Storage: which items may leave the iPhone, how Optimize asks, and a check by hand.
/// Dialogs hang on the button that opens them: a presentation on a `Section` of a `List` is made once per row.
struct FreeUpPage: View {
    @State private var free = FreeUp.shared
    @AppStorage("freeup.days") private var days = 30
    @AppStorage("freeup.keepFavorites") private var keepFavorites = true
    @State private var plan: FreeUp.Plan?
    @State private var optimize = OptimizeStorage.shared

    var body: some View {
        List {
            filters
            if optimize.auto { reminders }
            checkNow
        }
        .navigationTitle(String(localized: "Free Up Space"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private var filters: some View {
        Section {
            Picker(String(localized: "Fotos älter als"), selection: $days) {
                Text(String(localized: "7 Tage")).tag(7); Text(String(localized: "30 Tage")).tag(30)
                Text(String(localized: "1 Jahr")).tag(365); Text(String(localized: "Alle")).tag(0)
            }
            Toggle(String(localized: "Favoriten auf dem iPhone behalten"), isOn: $keepFavorites)
        }
    }

    private var reminders: some View {
        @Bindable var optimize = optimize
        return Section {
            Picker(String(localized: "Ask Me"), selection: $optimize.reminder) {
                ForEach(OptimizeStorage.Reminder.allCases) { Text($0.title).tag($0) }
            }
            Picker(String(localized: "When at Least"), selection: $optimize.minimumMB) {
                Text("100 MB").tag(100); Text("500 MB").tag(500); Text("2 GB").tag(2000); Text("10 GB").tag(10000)
            }
        } header: {
            Text("When Optimize iPhone Storage Is On")
        }
    }

    private var checkNow: some View {
        Section {
            Button {
                Task {
                    let p = await free.plan(olderThan: days, keepFavorites: keepFavorites)
                    if let p, !p.assets.isEmpty { plan = p } else { free.phase = .done(0, 0) }
                }
            } label: {
                HStack {
                    Label("Check All Eligible Items", systemImage: "externaldrive.badge.checkmark")
                    if free.phase == .checking { Spacer(); LoadingIndicator(diameter: 22) }
                }
            }
            .disabled(free.phase == .checking || optimize.preparing || RestoreOriginals.shared.active)
            .confirmationDialog(confirmTitle, isPresented: Binding(get: { plan != nil }, set: { if !$0 { plan = nil } }),
                                titleVisibility: .visible) {
                Button(String(localized: "Vom iPhone löschen"), role: .destructive) {
                    if let p = plan { Task { await free.delete(p) } }
                    plan = nil
                }
            } message: { Text(String(localized: "Originals stay in Drime. A compressed copy stays in your Photos library, so every app still sees it.")) }
            if !free.progress.isEmpty { Text(free.progress).font(.footnote).foregroundStyle(.secondary) }
            if case .done(let n, let b) = free.phase {
                Text(n == 0 ? String(localized: "Nothing to remove – no matching photos are in Drime yet.")
                            : String(localized: "\(n) Objekte vom iPhone gelöscht · \(ByteCountFormatter.string(fromByteCount: b, countStyle: .file)) frei"))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
    }

    private var confirmTitle: String {
        guard let p = plan else { return "" }
        let size = ByteCountFormatter.string(fromByteCount: p.bytes, countStyle: .file)
        return String(localized: "\(p.assets.count) Objekte vom iPhone löschen (\(size))?")
    }
}


/// Small copies of videos removed by Free Up Space (540p, a few MB per minute): they play without a connection;
/// with one, the original streams from Drime. Kept with the backup ledger (Application Support, not a cache).
enum VideoCopies {
    static let key = "freeup.videoCopies"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    static let dir: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Drime/video-copies", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        var u = d; var v = URLResourceValues(); v.isExcludedFromBackup = true; try? u.setResourceValues(v)
        return d
    }()

    static func url(_ id: String) -> URL { dir.appendingPathComponent("\(id).mp4") }

    /// Exports the small copy from the iPhone's video (never downloads from iCloud). true when it exists afterwards.
    static func make(_ a: PHAsset, id: String) async -> Bool {
        let out = url(id)
        if FileManager.default.fileExists(atPath: out.path) { return true }
        let o = PHVideoRequestOptions()
        o.version = .current
        o.deliveryMode = .mediumQualityFormat
        o.isNetworkAccessAllowed = false
        let video = await PhotosAnswer<AVAsset>.to(quiet: 10) { w in
            let id = PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in w.give(av) }
            return { PHImageManager.default().cancelImageRequest(id) }
        }
        guard let av = video, let session = AVAssetExportSession(asset: av, presetName: AVAssetExportPreset960x540) else { return false }
        let tmp = dir.appendingPathComponent("\(id)-\(UUID().uuidString).mp4")
        do {
            try await session.export(to: tmp, as: .mp4)
            try FileManager.default.moveItem(at: tmp, to: out)
            return true
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            return false
        }
    }
}
