import CoreLocation
import Foundation
import Photos

/// The files of a photo that the backup leaves out. The backup keeps what a photo shows: the original, a Live Photo's
/// motion and the edited version. Hide takes the whole photo out of Photos, so Drime has to hold the rest of it, too: all
/// frames of a burst, the RAW beside a JPEG, how an edit was made (Photos can revert it), the edited motion of a Live
/// Photo. They are uploaded when a photo is hidden (`BackupEngine.backUpParts`), belong to its record, and are never shown
/// as photos of their own. Unhide makes the photo from all its files again; once Photos holds the same bytes, these files
/// leave Drime and the photo is like one that was never hidden.
@MainActor
enum PhotoParts {
    /// The backup of the photo has this file.
    static func inBackup(_ type: Int, _ r: BackupRecord, video: Bool) -> Bool {
        switch type {
        case PhotoFile.Kind.photo: return !video
        case PhotoFile.Kind.video: return video
        case PhotoFile.Kind.editedPhoto: return !video && r.editedEntryID != nil
        case PhotoFile.Kind.editedVideo: return video && r.editedEntryID != nil
        case PhotoFile.Kind.motion: return r.liveEntryID != nil
        default: return false
        }
    }

    /// All frames of a burst in their order, also those Photos does not show.
    static func burst(_ identifier: String) -> [PHAsset] {
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.includeAllBurstAssets = true
        var out: [PHAsset] = []
        PHAsset.fetchAssets(withBurstIdentifier: identifier, options: o).enumerateObjects { a, _, _ in out.append(a) }
        return out.sorted { ($0.creationDate ?? .distantPast, $0.localIdentifier) < ($1.creationDate ?? .distantPast, $1.localIdentifier) }
    }

    /// The photo that stands for a burst, and its other frames. Removing it removes the whole burst.
    /// nil: not all of its frames can be seen (access to some photos only).
    static func whole(_ a: PHAsset) -> (photo: PHAsset, others: [PHAsset])? {
        guard let b = a.burstIdentifier else { return (a, []) }
        guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return nil }
        let all = burst(b)
        guard let first = all.first(where: \.representsBurst) ?? all.first(where: { $0.localIdentifier == a.localIdentifier }) else { return nil }
        return (first, all.filter { $0.localIdentifier != first.localIdentifier })
    }

    /// Photos may choose another frame to stand for a burst, at any time. To the app that is a new photo; it is the one it
    /// knew: its record, by the frame that was shown before.
    static func predecessor(of a: PHAsset) -> BackupRecord? {
        guard let b = a.burstIdentifier, Ledger.shared.record(local: a.localIdentifier) == nil else { return nil }
        let known = burst(b).filter { Ledger.shared.record(local: $0.localIdentifier)?.freed == false }
        guard !known.isEmpty else { return nil }
        let shown = PhotoIndex.visible(known.map(\.localIdentifier))
        return known.first { !shown.contains($0.localIdentifier) }.flatMap { Ledger.shared.record(local: $0.localIdentifier) }
    }

    /// The new record of the burst takes the place of the one before, with its files in Drime.
    static func take(over before: BackupRecord?, _ r: inout BackupRecord) {
        guard let before, before.localID != r.localID else { return }
        r.files = before.files; r.frames = before.frames
        let others = Set(before.entries).subtracting(before.partEntries).subtracting(r.entries)
        if !others.isEmpty { r.alternates = Array(Set(r.alternates ?? []).union(others)).sorted() }
        Ledger.shared.remove(local: before.localID)
    }

    /// A record for a photo that had none: of a burst, it may be the one the app knew by another frame.
    static func save(new record: BackupRecord) {
        var r = record
        if let before = photo(r.localID).flatMap(predecessor) { r.assetID = before.assetID; take(over: before, &r) }
        Ledger.shared.save(r)
    }

    /// Also a frame that Photos does not show
    static func photo(_ lid: String) -> PHAsset? {
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.includeAllBurstAssets = true
        return PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: o).firstObject
    }

    static func frame(_ a: PHAsset) -> PhotoFrame {
        var albums: [String] = []
        PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in albums.append(c.localIdentifier) }
        let l = a.location?.coordinate
        return PhotoFrame(date: a.creationDate, latitude: l?.latitude, longitude: l?.longitude, favorite: a.isFavorite, albums: albums)
    }

    /// Files that were on their way when the app ended have arrived in Drime (by SHA-256).
    static func arrived(_ listed: [String: (entry: Int64, hash: String)]) {
        for r in Ledger.shared.records.values where r.files?.contains(where: { $0.entry == 0 }) == true {
            var x = r
            x.files = PhotoFile.found(r.files ?? [], in: listed)
            if x != r { Ledger.shared.save(x) }
        }
    }

    /// The files of this photo that Drime can't prove to hold (by entry), out of its trash. nil: Drime can't say now.
    static func unproven(_ r: BackupRecord, trashed: Set<Int64>) async -> Set<Int64>? {
        let files = r.files ?? []
        var bad = Set(files.map(\.entry)).intersection(trashed.union([0]))
        let ask = files.filter { !bad.contains($0.entry) }
        var failed = false
        await withTaskGroup(of: (Int64, Bool?).self) { g in
            var next = 0
            func start() {
                guard next < ask.count else { return }
                let f = ask[next]; next += 1
                g.addTask {
                    do { return (f.entry, try await DrimeAPI.shared.verify(f.entry, sha256: f.sha)) }
                    catch DrimeError.http(404, _) { return (f.entry, false) } catch { return (f.entry, nil) }
                }
            }
            for _ in 0..<4 { start() }
            while let (e, ok) = await g.next() {
                if ok == nil { failed = true } else if ok == false { bad.insert(e) }
                start()
            }
        }
        return failed ? nil : bad
    }

    /// Files only Hide needed go to Drime's trash, unless another photo needs them. false: not possible now.
    @discardableResult
    static func trash(_ entries: Set<Int64>, of lid: String? = nil) async -> Bool {
        var going = entries.subtracting([0])
        for r in Ledger.shared.records.values where r.localID != lid { going.subtract(r.entries) }
        guard !going.isEmpty else { return true }
        do { try await DrimeAPI.shared.trash(going.sorted()) } catch { return false }
        Ledger.shared.removeCloud(going.sorted())
        left = Array((left + going.sorted()).suffix(5000))
        return true
    }

    /// Files Hide put into Drime's trash. They are nothing the person deleted: not listed in Recently Deleted.
    private(set) static var left: [Int64] {
        get { (UserDefaults.standard.array(forKey: "hidden.partsLeft") as? [NSNumber] ?? []).map(\.int64Value) }
        set { UserDefaults.standard.set(newValue.map { NSNumber(value: $0) }, forKey: "hidden.partsLeft") }
    }

    // MARK: Back in Photos

    /// Photos that are shown again and in Photos: what Hide uploaded for them leaves Drime. Only a file that Photos holds with
    /// the same bytes goes; any other one stays in Drime as part of the photo. Not possible now: with the next start.
    static func tidy() async {
        guard !tidying, DrimeAPI.shared.isConnected else { return }
        tidying = true
        defer { tidying = false }
        var changed = false
        for r in Ledger.shared.records.values where r.files != nil && !r.freed && !Ledger.shared.isHidden(r) {
            if await tidy(r) { changed = true }
        }
        if changed { HiddenSync.changed() }
    }
    private static var tidying = false

    private static func tidy(_ r: BackupRecord) async -> Bool {
        guard var files = r.files, let a = photo(r.localID),
              !a.isHidden, let (_, others) = whole(a) else { return false }
        // sent when the app ended: is it there?
        for (n, f) in files.enumerated() where f.entry == 0 {
            guard let e = try? await DrimeAPI.shared.existing(sha256: f.sha) else { continue }
            files[n].entry = e.id; files[n].hash = e.hash
            files[n].mine = PhotoFile.isPart(e.name, sha: f.sha)
        }
        var held = Set<String>(), edited = 0
        let wanted = Set(files.map(\.type))
        for x in ([a] + others).flatMap({ PHAssetResource.assetResources(for: $0) }) where wanted.contains(x.type.rawValue) {
            // (Photos writes this one anew for every photo)
            if x.type == .adjustmentData { edited += 1; continue }
            for id in r.burstIDs.map({ $0.map(Optional.some) }) ?? [nil] {
                if let sha = try? await FreeUp.localHash(x, burst: a.burstIdentifier, as: id) { held.insert("\(x.type.rawValue) \(sha)") }
            }
        }
        let edits = files.filter { $0.type == PhotoFile.Kind.edit }.count
        let done = files.filter { $0.type == PhotoFile.Kind.edit ? edited >= edits : held.contains("\($0.type) \($0.sha)") }
        let kept = files.filter { !done.contains($0) && $0.entry != 0 }.map(\.entry)
        // hidden again or changed while the files were read
        guard let now = Ledger.shared.record(local: r.localID), now == r, !Ledger.shared.isHidden(now) else { return false }
        var x = now
        x.files = files
        let going = x.hideEntries.subtracting(kept)
        if !going.isEmpty {
            guard await trash(going, of: r.localID), let after = Ledger.shared.record(local: r.localID), after == r else { return false }
            // the hidden list knows them by their content, too: it must not hide the same bytes in another place
            for e in going { Ledger.shared.setHidden(HiddenRules.cloudID(e), false) }
        }
        if !kept.isEmpty {
            Log.note("unhide: \(kept.count) files stay in Drime, Photos does not hold them")
            x.alternates = Array(Set((x.alternates ?? []) + kept)).sorted()
        }
        x.files = nil; x.frames = nil; x.nameInPhotos = nil
        if let first = x.burstIDs?.first { x.burstIDs = [first] }
        Ledger.shared.save(x)
        return !going.isEmpty
    }

    /// One photo to make: its files on this iPhone, by type
    struct Made: Sendable {
        var files: [(type: Int, file: URL, name: String)] = []
        var about: PhotoFrame
        /// Taken from the file by Photos: the app does not know better (photos that never were on this iPhone)
        var dateInFile = false, placeInFile = false
        /// Into Apple's Hidden album
        var hidden = false
    }

    /// Makes these photos in Photos, all in one change: a burst is a burst again. Photos that iOS does not take with all their
    /// files are tried without what it can do without. `edit`: the edit can't be added later, so not without it.
    /// Returns their localIdentifiers in the same order, and whether the first one has its edit.
    static func make(_ photos: [Made], edit: Bool) async -> (lids: [String], edited: Bool)? {
        func choice(_ m: Made, _ level: Int) -> [Int]? {
            var tries = PhotoFile.attempts(m.files.map(\.type))
            if edit { tries.removeAll { $0.allSatisfy { !PhotoFile.edits.contains($0) } && m.files.contains { PhotoFile.edits.contains($0.type) } } }
            tries.removeAll { !PHAssetCreationRequest.supportsAssetResourceTypes($0.map { NSNumber(value: $0) }) }
            return tries.isEmpty ? nil : tries[min(level, tries.count - 1)]
        }
        var last: [[Int]] = []
        for level in 0..<3 {
            var use: [[Int]] = []
            for m in photos { guard let c = choice(m, level) else { return nil }; use.append(c) }
            guard use != last else { break }
            last = use
            let plan = zip(photos, use).map { m, types in Made(files: m.files.filter { types.contains($0.type) }, about: m.about, dateInFile: m.dateInFile, placeInFile: m.placeInFile, hidden: m.hidden) }
            let box = Lids()
            do {
                try await PHPhotoLibrary.shared().performChanges {
                    var albums: [String: [PHObjectPlaceholder]] = [:]
                    for m in plan {
                        let req = PHAssetCreationRequest.forAsset()
                        for f in m.files {
                            let o = PHAssetResourceCreationOptions()
                            o.originalFilename = f.name
                            if let t = PHAssetResourceType(rawValue: f.type) { req.addResource(with: t, fileURL: f.file, options: o) }
                        }
                        if !m.dateInFile { req.creationDate = m.about.date }
                        if !m.placeInFile {
                            req.location = m.about.latitude.flatMap { la in m.about.longitude.map { CLLocation(latitude: la, longitude: $0) } }
                        }
                        req.isFavorite = m.about.favorite
                        if m.hidden { req.isHidden = true }
                        guard let ph = req.placeholderForCreatedAsset else { continue }
                        box.lids.append(ph.localIdentifier)
                        for a in m.about.albums { albums[a, default: []].append(ph) }
                    }
                    if !albums.isEmpty {
                        PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: Array(albums.keys), options: nil).enumerateObjects { c, _, _ in
                            PHAssetCollectionChangeRequest(for: c)?.addAssets((albums[c.localIdentifier] ?? []) as NSArray)
                        }
                    }
                }
                guard box.lids.count == photos.count else { return nil }
                return (box.lids, use[0].contains { PhotoFile.edits.contains($0) })
            } catch {
                Log.note("unhide: not made from files \(use.first ?? []) – \(error.localizedDescription)")
                box.lids = []
            }
        }
        return nil
    }
    private final class Lids: @unchecked Sendable { var lids: [String] = [] }

    /// Gives the files of a burst a new ID (`BurstID`). Returns false when they have none: they are made as they are.
    @discardableResult
    static func renew(_ photos: [Made], from olds: [String]) async -> Bool {
        let files = photos.flatMap(\.files).filter { $0.type != PhotoFile.Kind.edit }.map(\.file), new = UUID().uuidString
        return await Task.detached(priority: .userInitiated) {
            var changed = false
            for f in files {
                autoreleasepool {
                    guard let d = try? Data(contentsOf: f) else { return }
                    let x = BurstID.replaced(d, olds, with: new)
                    if x != d, (try? x.write(to: f)) != nil { changed = true }
                }
            }
            return changed
        }.value
    }

    enum Fetched { case file(URL), missing, notNow }
    /// A file from Drime, with the bytes it had when it was hidden.
    /// `size`: a large one goes on where an earlier try stopped (`RestoreOriginals.parts`).
    static func fetch(_ hash: String, sha: String?, name: String, in dir: URL, size: Int64? = nil) async -> Fetched {
        let ext = (name as NSString).pathExtension
        let f = dir.appendingPathComponent(UUID().uuidString + (ext.isEmpty ? "" : ".\(ext)"))
        do { if try await !inPieces(hash, to: f, size: size) { try await DrimeAPI.shared.download(hash, to: f) } }
        catch DrimeError.http(404, _) { return .missing } catch { return .notNow }
        guard let sha else { return .file(f) }
        let got = try? await Task.detached(priority: .userInitiated) { try BackupEngine.sha256(of: f).0 }.value
        return got == sha.lowercased() ? .file(f) : .notNow
    }
    /// false: not in pieces, or not possible that way
    private static func inPieces(_ hash: String, to f: URL, size: Int64?) async throws -> Bool {
        guard let size, size >= 64 << 20 else { return false }
        let folder = RestoreOriginals.parts, whole = folder.appendingPathComponent(hash + ".whole")
        try? FileManager.default.removeItem(at: whole)
        guard let file = RemoteFile.file("restore-" + hash, target: whole, folder: folder, source: { try await DrimeAPI.shared.pieceRequest(hash) }) else { return false }
        do { _ = try await file.complete() }
        catch DrimeError.http(200, _) { return false } catch DrimeError.http(416, _) { return false }
        try FileManager.default.moveItem(at: whole, to: f)
        return true
    }
}
