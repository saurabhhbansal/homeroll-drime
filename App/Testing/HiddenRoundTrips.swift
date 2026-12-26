#if DEBUG && targetEnvironment(simulator)
import AVFoundation
import CoreImage
import CoreLocation
import ImageIO
import Photos
import UIKit
import UniformTypeIdentifiers

/// Part of `HiddenSelfTest`: photos of every kind are hidden and shown again several times. Each time everything about them
/// is compared with what it was before they were ever hidden.
extension HiddenSelfTest {
    // MARK: Photos of every kind

    typealias Resource = (type: PHAssetResourceType, data: Data, name: String)

    /// A JPEG with Apple's maker note, as the camera writes it (bursts and Live Photos are recognised by it)
    static func jpeg(_ n: Int, _ text: String = "", maker: [String: Any] = [:]) -> Data {
        guard let src = CGImageSourceCreateWithData(picture(n, text) as CFData, nil), let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return Data() }
        let d = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(d, UTType.jpeg.identifier as CFString, 1, nil) else { return Data() }
        CGImageDestinationAddImage(dst, img, [kCGImagePropertyMakerAppleDictionary: maker] as CFDictionary)
        CGImageDestinationFinalize(dst)
        return d as Data
    }

    /// New items in Photos, made in one change
    static func make(_ items: [[Resource]], date: Date, album: String? = nil) async -> [String] {
        await active()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var files: [[(PHAssetResourceType, URL, String)]] = []
        for (i, item) in items.enumerated() {
            files.append(item.enumerated().map { n, r in
                let u = dir.appendingPathComponent("\(i)-\(n)-\(r.name)")
                try? r.data.write(to: u)
                return (r.type, u, r.name)
            })
        }
        let list = files, box = Many()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                for (i, item) in list.enumerated() {
                    let r = PHAssetCreationRequest.forAsset()
                    for (t, u, n) in item {
                        let o = PHAssetResourceCreationOptions()
                        o.originalFilename = n
                        r.addResource(with: t, fileURL: u, options: o)
                    }
                    r.creationDate = date.addingTimeInterval(Double(i) / 10)
                    r.location = CLLocation(latitude: 30.7, longitude: 76.8)
                    if let ph = r.placeholderForCreatedAsset { box.lids.append(ph.localIdentifier) }
                }
            }
        } catch { expect(false, "test photo made: \(error)"); return [] }
        for _ in 0..<20 where !box.lids.allSatisfy({ PhotoParts.photo($0) != nil }) { try? await Task.sleep(for: .milliseconds(200)) }
        if let album, let c = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [album], options: nil).firstObject {
            let o = PhotoIndex.fetchOptions(hidden: true)
            o.includeAllBurstAssets = true
            let first = PHAsset.fetchAssets(withLocalIdentifiers: box.lids, options: o)
            try? await PHPhotoLibrary.shared().performChanges { PHAssetCollectionChangeRequest(for: c)?.addAssets(first) }
        }
        return box.lids
    }
    final class Many: @unchecked Sendable { var lids: [String] = [] }
    static func day() -> Date { count += 1; return Date(timeIntervalSince1970: 1_500_000_000 + Double(count) * 86_400) }

    static func burst(album: String? = nil) async -> [String] {
        let id = UUID().uuidString, d = day(), n = count
        let lids = await make((0..<4).map { [(.photo, jpeg(n, "frame \($0)", maker: ["11": id]), "BURST_\(n)_\($0).JPG")] }, date: d, album: album)
        await index.linkCopies()
        return lids
    }
    /// The burst's ID in the app. Photos takes a few seconds to choose the frame that stands for it.
    static func known(_ lids: [String]) -> String? { lids.compactMap { index.id(forLocal: $0) }.first }
    static func rawAndJPEG(album: String? = nil) async -> String {
        let d = day(), n = count
        let lid = await make([[(.photo, jpeg(n), "RAW_\(n).JPG"), (.alternatePhoto, dng(), "RAW_\(n).DNG")]], date: d, album: album).first ?? ""
        await index.linkCopies()
        return lid
    }

    static func output(_ a: PHAsset) async -> (PHContentEditingInput, PHContentEditingOutput)? {
        final class In: @unchecked Sendable { var i: PHContentEditingInput? }
        let box = In()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            a.requestContentEditingInput(with: nil) { i, _ in box.i = i; c.resume() }
        }
        guard let i = box.i else { return nil }
        let o = PHContentEditingOutput(contentEditingInput: i)
        o.adjustmentData = PHAdjustmentData(formatIdentifier: "org.homeroll.drime.test", formatVersion: "1", data: Data("test".utf8))
        return (i, o)
    }
    static func editVideo(_ a: PHAsset) async -> Bool {
        guard let (i, o) = await output(a), let v = i.audiovisualAsset, let e = AVAssetExportSession(asset: v, presetName: AVAssetExportPresetLowQuality) else { return false }
        do {
            try await e.export(to: o.renderedContentURL, as: .mov)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = o }
            return true
        } catch { return false }
    }
    static func editLive(_ a: PHAsset) async -> Bool {
        guard let (i, o) = await output(a), let c = PHLivePhotoEditingContext(livePhotoEditingInput: i) else { return false }
        c.frameProcessor = { f, _ in f.image.applyingFilter("CIPhotoEffectMono") }
        do {
            try await c.saveLivePhoto(to: o, options: nil)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = o }
            return true
        } catch { return false }
    }

    // MARK: Everything about a photo

    /// A burst comes back with a new ID in its files (`BurstID`): they are compared without it
    static let noBurst = "00000000-0000-0000-0000-000000000000"

    /// One item in Photos as anybody sees it, without what is new for every item (identifier, date added)
    static func looks(_ a: PHAsset) async -> [String: String] {
        var d: [String: String] = [:]
        d["taken"] = a.creationDate.map { String(format: "%.3f", $0.timeIntervalSince1970) }
        d["place"] = a.location.map { String(format: "%.5f %.5f", $0.coordinate.latitude, $0.coordinate.longitude) }
        d["favorite"] = "\(a.isFavorite)"; d["hidden in Photos"] = "\(a.isHidden)"
        d["size"] = "\(a.pixelWidth)×\(a.pixelHeight) \(a.duration)"
        d["kind"] = "\(a.mediaType.rawValue) \(a.mediaSubtypes.rawValue)"
        d["burst"] = "\(a.burstIdentifier != nil)"
        d["albums"] = PhotoParts.frame(a).albums.sorted().joined(separator: " ")
        for r in PHAssetResource.assetResources(for: a) {
            // Photos writes the description of an edit anew; the edit itself is compared below
            let sha = r.type == .adjustmentData ? "there" : (try? await FreeUp.localHash(r, burst: a.burstIdentifier, as: noBurst)) ?? "unreadable"
            let own = [.photo, .video, .alternatePhoto, .pairedVideo].contains(r.type)
            d["file \(r.type.rawValue)", default: ""] += sha + (own ? " " + r.originalFilename : "")
        }
        if a.mediaType == .image, PHAssetResource.assetResources(for: a).contains(where: { $0.type == .adjustmentData }) {
            final class In: @unchecked Sendable { var i: PHContentEditingInput? }
            let box = In(), o = PHContentEditingInputRequestOptions()
            o.canHandleAdjustmentData = { _ in true }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in a.requestContentEditingInput(with: o) { i, _ in box.i = i; c.resume() } }
            d["edit"] = box.i?.adjustmentData.map { "\($0.formatIdentifier) \($0.formatVersion) \($0.data.base64EncodedString())" }
        }
        return d
    }

    /// The photo in the app, in Photos and in Drime: the same before and after, or something of having been hidden is left.
    static func everything(_ i: String) async -> [String: String] {
        guard let it = index.item(i), let lid = it.localID, let a = asset(lid), let r = ledger.record(asset: i) else { return ["gone": i] }
        var d: [String: String] = [:]
        for (k, v) in await looks(a) { d["Photos: \(k)"] = v }
        if let b = a.burstIdentifier {
            let all = PhotoParts.burst(b)
            d["burst frames"] = "\(all.count), shown: \(photosShown(all.map(\.localIdentifier)))"
            for (n, f) in all.enumerated() { for (k, v) in await looks(f) { d["frame \(n): \(k)"] = v } }
        }
        let x = ledger.extra(i)
        d["app: hidden"] = "\(it.asset.isHidden) \(x.hidden == true) \(index.hiddenIDs.contains(i)) \(ledger.isHidden(r)) \(PrivateHide.knownIDs(of: it).contains { ledger.extra($0).hidden == true })"
        d["app: library"] = index.months.filter { $0.value.contains(i) }.keys.sorted().joined(separator: " ")
        // ("ProRes" and "Imports" come from looking into the files, whenever that is done)
        let later = Set([FileMarkRules.proRes, FileMarkRules.imported].map { PhotoIndex.tagPrefix + $0 })
        d["app: categories"] = it.tags.filter { !later.contains($0) }.sorted().joined(separator: " ") + " | " + index.tagged.filter { $0.value.contains(i) && !later.contains($0.key) }.keys.sorted().joined(separator: " ")
        d["app: people and search"] = "\(VisionIndexer.library().contains(i))"
        d["app: albums"] = Albums.list(containing: i).map { "\($0.title) \(Albums.members($0).filter { $0 == i }.count) \($0.count)" }.sorted().joined(separator: ", ")
        d["app: favorite, caption"] = "\(it.asset.isFavorite) \(x.favorite.map { "\($0)" } ?? "Photos") \(x.caption ?? "")"
        d["app: date"] = "\(it.asset.date) \(it.taken) \(it.offset)"
        d["app: look"] = "\(it.asset.ratio) \(it.asset.livePhotoVideoId ?? "") \(it.width)×\(it.height) \(it.copies.count) \(it.twins.count)"
        d["app: record"] = "\(r.freed) \(r.snapshot == nil) \(r.files == nil) \(r.frames == nil) \(r.nameInPhotos == nil) \(r.standIn == nil) \(r.alternates ?? [])"
        d["app: backed up"] = "\(BackupEngine.shared.currentVersionBackedUp(a)) \(r.entryID) \(r.liveEntryID ?? 0) \(r.editedEntryID ?? 0)"
        d["Drime"] = r.entries.map { "\($0) \(drime.file($0).map { "\($0.trashed) \($0.sha)" } ?? "gone")" }.joined(separator: ", ")
        if a.burstIdentifier != nil {
            // Photos chooses the frame that stands for a burst, and may choose another one at any time: compared are all
            // frames, and what the app shows whichever it is
            for k in d.keys where k.hasPrefix("Photos: ") || ["app: date", "app: backed up", "Drime"].contains(k) { d[k] = nil }
            d["app: record"] = "\(r.freed) \(r.snapshot == nil) \(r.files == nil) \(r.frames == nil) \(r.standIn == nil)"
        }
        return d
    }
    /// The frames of a burst as Photos and the app have them now, for the log of a failed test
    static func burstState(_ i: String) -> String {
        guard let b = ledger.record(asset: i).flatMap({ asset($0.localID) })?.burstIdentifier else { return "no burst" }
        let all = PhotoParts.burst(b), seen = PhotoIndex.visible(all.map(\.localIdentifier))
        return "\(all.count) frames, item \(index.item(i)?.localID?.prefix(4) ?? "none"), record \(ledger.record(asset: i)?.localID.prefix(4) ?? "none"): " + all.map { a in
            let lid = a.localIdentifier
            return "\(lid.prefix(4)) \(a.representsBurst ? "shown" : "") \(a.burstSelectionTypes.rawValue) \(seen.contains(lid)) \(ledger.record(local: lid)?.assetID == i) \(ledger.record(local: lid)?.assetID.prefix(4) ?? "-") \(index.id(forLocal: lid)?.prefix(4) ?? "-")"
        }.joined(separator: " | ")
    }
    static func photosShown(_ lids: [String]) -> Int {
        var n = 0
        PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in if lids.contains(a.localIdentifier) { n += 1 } }
        return n
    }
    static func same(_ a: [String: String], _ b: [String: String], _ what: String) {
        let wrong = Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.sorted()
        expect(wrong.isEmpty, wrong.isEmpty ? what : "\(what): \(wrong.map { "\($0): was \((a[$0] ?? "nothing").prefix(160)), is \((b[$0] ?? "nothing").prefix(160))" }.joined(separator: "; "))")
    }
    /// Photos and videos in Drime that nobody deleted
    static var kept: Set<Int64> { Set(drime.files.filter { !$0.folder && !$0.trashed && !HiddenListFile.matches($0.name) }.map(\.id)) }

    // MARK: Back and forth

    static func backAndForth() async throws {
        begin("Every kind of photo, before")
        guard let album = try? await Albums.create("Hidden test", assets: []).collection.localIdentifier else { expect(false, "album"); return }
        var kinds: [(name: String, lid: String)] = []
        func add(_ name: String, _ lid: String?) { if let lid, asset(lid) != nil { kinds.append((name, lid)) } else { expect(false, "\(name) made") } }
        do {
            let d = day(), n = count
            add("photo", await make([[(.photo, jpeg(n), "PLAIN_\(n).JPG")]], date: d, album: album).first)
        }
        let b = await burst(album: album)
        add("burst", b.first { PhotoParts.photo($0)?.representsBurst == true })
        add("RAW + JPEG", await rawAndJPEG(album: album))
        do {
            let lid = await rawAndJPEG(album: album)
            if let a = asset(lid) { let ok = await edit(a, picture(count, "edited RAW")); expect(ok, "RAW + JPEG edited") }
            add("edited RAW + JPEG", lid)
        }
        do {
            let d = day(), n = count, lid = await make([[(.photo, jpeg(n), "EDIT_\(n).JPG")]], date: d, album: album).first
            if let a = lid.flatMap(asset) { let ok = await edit(a, picture(n, "edited")); expect(ok, "photo edited") }
            add("edited photo", lid)
        }
        let movies = [UUID().uuidString, UUID().uuidString, UUID().uuidString, UUID().uuidString]
        var clips: [Data] = []
        for m in movies { clips.append(await movie(m) ?? Data()) }
        for (n, changed) in [false, true].enumerated() {
            let d = day(), lid = await make([[(.video, clips[n], "CLIP_\(count).MOV")]], date: d, album: album).first
            if changed, let a = lid.flatMap(asset) { let ok = await editVideo(a); expect(ok, "video edited") }
            add(changed ? "edited video" : "video", lid)
        }
        for (n, changed) in [false, true].enumerated() {
            let d = day(), k = count
            let lid = await make([[(.photo, jpeg(k, maker: ["17": movies[n + 2]]), "LIVE_\(k).JPG"), (.pairedVideo, clips[n + 2], "LIVE_\(k).MOV")]], date: d, album: album).first
            if changed, let a = lid.flatMap(asset) { let ok = await editLive(a); expect(ok, "Live Photo edited") }
            add(changed ? "edited Live Photo" : "Live Photo", lid)
        }
        // favorites, also in Photos; captions are the app's own
        let hearts = kinds.enumerated().filter { $0.offset % 2 == 1 }.compactMap { asset($0.element.lid) }.flatMap { a in a.burstIdentifier.map(PhotoParts.burst) ?? [a] }
        try await PHPhotoLibrary.shared().performChanges { for a in hearts { PHAssetChangeRequest(for: a).isFavorite = true } }
        try? await Task.sleep(for: .seconds(1))
        await index.linkCopies()
        kinds[1].lid = index.item(known(b) ?? "")?.localID ?? kinds[1].lid
        for k in kinds { ledger.updateExtra(id(k.lid)) { $0.caption = "About \(k.name)" } }
        await backUp(kinds.map(\.lid))
        // as every photo is listed after a while
        try await list()
        let ids = kinds.map { id($0.lid) }
        var before: [String: [String: String]] = [:]
        for (k, i) in zip(kinds, ids) {
            before[i] = await everything(i)
            expect(before[i]?["app: hidden"] == "false false false false false" && before[i]?["app: people and search"] == "true", "\(k.name): a normal photo")
        }
        expect(before[ids[1]]?["burst frames"] == "4, shown: 1", "Photos groups the burst: \(before[ids[1]]?["burst frames"] ?? "")")
        let files = kept, library = index.months.values.reduce(0) { $0 + $1.count }, hiddenBefore = index.hiddenIDs.count

        for round in 1...3 {
            begin("Every kind of photo, round \(round)")
            // the files of the last round lie in Drime's trash, and Drime says it still has them
            drime.findsTrashed = round == 3
            let lids = ids.compactMap { index.item($0)?.localID }, frames = lids.compactMap { asset($0)?.burstIdentifier }.flatMap(PhotoParts.burst).map(\.localIdentifier)
            let r = await hide(ids)
            expect(r.removed == ids.count && r.waiting == 0, "all removed from Photos: \(r) of \(ids.count)")
            for (k, i) in zip(kinds, ids) { expect(hidden(i) && !shown(i) && !VisionIndexer.library().contains(i), "\(k.name): only in Hidden") }
            expect(!lids.contains(where: inPhotos) && !frames.contains { PhotoParts.photo($0) != nil } && frames.count == 4, "nothing of them in Photos, no frame of the burst: \(frames.count)")
            expect(ids.allSatisfy { i in Albums.list(containing: i).allSatisfy { !Albums.members($0).contains(i) } }, "in no album")
            try await list()
            expect(index.hiddenIDs.count == hiddenBefore + ids.count, "Drime's files of them are no photos of their own: \(index.hiddenIDs.count - hiddenBefore) of \(ids.count) in Hidden")
            expect(index.months.values.reduce(0) { $0 + $1.count } == library - ids.count, "nor in the library")
            await HiddenSync.sync()
            let all = ids.compactMap { ledger.record(asset: $0) }.flatMap(\.entries)
            expect(Set(manifest()?.entries ?? []).isSuperset(of: all) && all.allSatisfy { drime.file($0)?.trashed == false }, "each of their \(all.count) files is in Drime and on its list")
            if round == 2 {
                try await Actions.update([ids[0]], ["isFavorite": true])
                await index.settled(); index.rebuild(); await index.settled()
                expect(index.item(ids[0])?.asset.isFavorite == true, "made a favorite while hidden")
            }

            await active()
            let u = await PrivateHide.unhide(ids)
            expect(u.restored == ids.count && u.unedited == 0 && u.notRestored == 0, "all back in Photos: \(u) of \(ids.count)")
            if round == 2, let a = index.item(ids[0])?.localID.flatMap(asset) {
                expect(a.isFavorite, "a favorite in Photos, too")
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).isFavorite = false }
                try? await Task.sleep(for: .seconds(1))
                await index.linkCopies()
                await backUp([a.localIdentifier])
                await index.linkCopies()
            }
            for (k, i) in zip(kinds, ids) { same(before[i] ?? [:], await everything(i), "\(k.name): as if it had never been hidden") }
            let more = kept.subtracting(files).subtracting(ledger.record(asset: ids[1])?.entries ?? [])
            expect(more.isEmpty && files.isSubset(of: kept), "Drime holds what it held before, more: \(more.compactMap { drime.file($0)?.name }), fewer: \(files.subtracting(kept).count)")
            passed.append("\(step): (burst: \(burstState(ids[1])))")
            await HiddenSync.sync()
            expect(Set(manifest()?.entries ?? []).isDisjoint(with: all), "every file of them is off Drime's hidden list")
            try await list()
            let now = index.months.values.reduce(0) { $0 + $1.count }
            expect(now == library && index.hiddenIDs.count == hiddenBefore, "the library shows each of them once: \(now) of \(library), \(index.hiddenIDs.count - hiddenBefore) more hidden, burst: \(burstState(ids[1]))")
        }
        drime.findsTrashed = false

        begin("Edit made while a photo was back")
        if let lid = index.item(ids[4])?.localID, let a = asset(lid) {
            try? await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).revertAssetContentToOriginal() }
            let types = asset(lid).map { PHAssetResource.assetResources(for: $0).map(\.type) } ?? []
            expect(!types.contains(.fullSizePhoto) && types.contains(.photo), "Revert in Photos still brings the original back")
        }
    }

    static func burstsAndRAWThatStay() async throws {
        begin("Burst, question declined")
        let b = await burst()
        guard let i = known(b) else { expect(false, "burst"); return }
        await backUp([index.item(i)?.localID ?? ""])
        try await list()
        let before = await everything(i), files = kept
        decline()
        let r = await hide([i])
        answer = "Delete"; write()
        expect(r.removed == 0 && r.waiting == 1 && b.allSatisfy { PhotoParts.photo($0) != nil }, "all frames stay in Photos: \(r)")
        expect(hidden(i) && !shown(i), "hidden here")
        try await list()
        expect(index.hiddenIDs.contains(i) && kept.count >= files.count + 3 && !kept.subtracting(files).contains { shown(HiddenRules.cloudID($0)) || index.item(HiddenRules.cloudID($0)) != nil },
               "its frames in Drime are not shown")
        await active()
        _ = await PrivateHide.unhide([i])
        same(before, await everything(i), "shown again: as if it had never been hidden")
        let more = kept.subtracting(files).subtracting(ledger.record(asset: i)?.entries ?? [])
        expect(more.isEmpty, "the frames left Drime: \(more.count)")

        begin("Photos shows another frame of the burst")
        // as if Photos had shown the third frame before, with its record and its place in the app
        if let rec = ledger.record(asset: i), let all = asset(rec.localID)?.burstIdentifier.map(PhotoParts.burst), all.count == 4 {
            var old = rec; old.localID = all[2].localIdentifier
            ledger.remove(local: rec.localID); ledger.save(old)
            ledger.updateExtra(i) { $0.caption = "Mine" }
            await index.linkCopies()
            expect(index.item(i)?.localID == rec.localID && shown(i), "the same photo in the app: \(burstState(i))")
            ledger.setHidden(i, true)
            await index.linkCopies()
            expect(hidden(i) && !index.months.values.contains { m in all.contains { m.contains(PhotoIndex.assetID(forLocal: $0.localIdentifier)) } }, "hidden: no other frame shows")
            let r = await hide([i])
            expect(r.removed == 1 && !all.contains { inPhotos($0.localIdentifier) }, "removed with all frames: \(r)")
            await active()
            let u = await PrivateHide.unhide([i])
            let back = ledger.record(asset: i)
            expect(u.restored == 1 && back.flatMap { asset($0.localID) }?.burstIdentifier.map { PhotoParts.burst($0).count } == 4, "and back: \(u), \(burstState(i))")
            expect(back?.files == nil && ledger.extra(i).caption == "Mine" && back.flatMap { asset($0.localID) }.map(BackupEngine.shared.currentVersionBackedUp) == true, "a normal photo again, with its caption")
        } else { expect(false, "burst in Photos: \(burstState(i))") }

        begin("RAW that Drime does not take")
        let raw = await rawAndJPEG(), j = id(raw)
        await backUp([raw])
        drime.refuse = "uploads"
        let s = await hide([j])
        expect(s.removed == 0 && s.waiting == 1 && inPhotos(raw) && hidden(j), "stays in Photos, hidden here: \(s)")
        drime.refuse = nil
        // the app ended when the RAW had arrived, but was not noted yet
        guard let dir = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id, var rec = ledger.record(local: raw) else { expect(false, "record"); return }
        let sent = drime.add("left.DNG", dng(), mime: "image/x-adobe-dng", in: dir)
        expect(rec.files?.contains { $0.entry == 0 && $0.sha == sent.sha } == true, "noted before it is sent")
        rec.files = rec.files ?? [PhotoFile(type: 4, sha: sent.sha, name: "RAW.DNG")]
        ledger.save(rec)
        try await list()
        expect(ledger.record(local: raw)?.partEntries == [sent.id] && index.item(HiddenRules.cloudID(sent.id)) == nil, "never shown as a photo of its own")
        let again = await finishPending()
        expect(again.removed == 1 && !inPhotos(raw), "removed later: \(again)")

        begin("RAW gone from Drime")
        let c = await rawAndJPEG(), k = id(c)
        _ = await hide([k])
        let part = ledger.record(asset: k)?.partEntries.first ?? 0
        expect(part > 0 && !inPhotos(c), "hidden with its RAW")
        // an unhide without a connection takes nothing apart
        drime.refuse = "download"
        await active()
        let off = await PrivateHide.unhide([k])
        expect(off.restored == 0 && ledger.record(asset: k)?.partEntries == [part] && drime.file(part)?.trashed == false, "no connection: Drime keeps every file: \(off)")
        drime.refuse = nil
        await index.linkCopies()
        let once = await hide([k])
        expect(once.removed <= 1 && hidden(k), "hidden once more")
        drime.purge(part)
        await active()
        let u = await PrivateHide.unhide([k])
        let types = index.item(k)?.localID.flatMap(asset).map { PHAssetResource.assetResources(for: $0).map(\.type) } ?? []
        expect(u.restored == 1 && types == [.photo], "deleted there for good: the photo comes back without it: \(u) \(types.map(\.rawValue))")

        begin("Hidden burst deleted")
        let d = await burst()
        guard let m = known(d) else { expect(false, "burst"); return }
        let w = await hide([m])
        let all = ledger.record(asset: m)?.entries ?? []
        expect(w.removed == 1 && all.count == 4 && !d.contains { PhotoParts.photo($0) != nil }, "removed with all frames: \(w), \(all.count) files")
        await active(); try await Actions.delete([m])
        expect(all.allSatisfy { drime.file($0)?.trashed == true }, "all its files are in Drime's trash")
        try await list()
        expect(index.item(m) == nil && !all.contains { shown(HiddenRules.cloudID($0)) }, "and nothing of it is shown")
    }

    // MARK: Files

    /// One second of video that can be the motion of a Live Photo
    static func movie(_ id: String) async -> Data? {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("m\(UUID().uuidString).mov")
        guard let w = try? AVAssetWriter(outputURL: url, fileType: .mov) else { return nil }
        let item = AVMutableMetadataItem(); item.key = "com.apple.quicktime.content.identifier" as NSString; item.keySpace = .quickTimeMetadata; item.value = id as NSString; item.dataType = "com.apple.metadata.datatype.UTF-8"
        w.metadata = [item]
        let vi = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 400, AVVideoHeightKey: 300])
        let ad = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: vi, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 400, kCVPixelBufferHeightKey as String: 300])
        w.add(vi)
        let spec = [kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier: "mdta/com.apple.quicktime.still-image-time", kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType: "com.apple.metadata.datatype.int8"] as [CFString: Any]
        var desc: CMFormatDescription?
        CMMetadataFormatDescriptionCreateWithMetadataSpecifications(allocator: nil, metadataType: kCMMetadataFormatType_Boxed, metadataSpecifications: [spec] as CFArray, formatDescriptionOut: &desc)
        let mi = AVAssetWriterInput(mediaType: .metadata, outputSettings: nil, sourceFormatHint: desc), ma = AVAssetWriterInputMetadataAdaptor(assetWriterInput: mi)
        w.add(mi)
        w.startWriting(); w.startSession(atSourceTime: .zero)
        let st = AVMutableMetadataItem(); st.key = "com.apple.quicktime.still-image-time" as NSString; st.keySpace = .quickTimeMetadata; st.value = 0 as NSNumber; st.dataType = "com.apple.metadata.datatype.int8"
        ma.append(AVTimedMetadataGroup(items: [st], timeRange: CMTimeRange(start: CMTime(value: 1, timescale: 3), duration: CMTime(value: 1, timescale: 30))))
        for n in 0..<30 {
            while !vi.isReadyForMoreMediaData { try? await Task.sleep(for: .milliseconds(5)) }
            var pb: CVPixelBuffer?; CVPixelBufferPoolCreatePixelBuffer(nil, ad.pixelBufferPool!, &pb)
            guard let pb else { return nil }
            CVPixelBufferLockBaseAddress(pb, []); memset(CVPixelBufferGetBaseAddress(pb)!, Int32(n * 8), CVPixelBufferGetDataSize(pb)); CVPixelBufferUnlockBaseAddress(pb, [])
            ad.append(pb, withPresentationTime: CMTime(value: Int64(n), timescale: 30))
        }
        vi.markAsFinished(); mi.markAsFinished(); await w.finishWriting()
        return try? Data(contentsOf: url)
    }

    /// A small Bayer picture as DNG
    static func dng() -> Data {
        let W = 640, H = 480
        var e: [(UInt16, UInt16, UInt32, Data)] = []
        func s(_ v: [UInt16]) -> Data { var d = Data(); for x in v { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }; return d }
        func l(_ v: [UInt32]) -> Data { var d = Data(); for x in v { withUnsafeBytes(of: x.littleEndian) { d.append(contentsOf: $0) } }; return d }
        func t(_ x: String) -> Data { Data(x.utf8) + Data([0]) }
        let model = t("Fotos Test"), make = t("Fotos")
        e += [(254, 4, 1, l([0])), (256, 4, 1, l([UInt32(W)])), (257, 4, 1, l([UInt32(H)])), (258, 3, 1, s([16])), (259, 3, 1, s([1])), (262, 3, 1, s([32803])),
              (271, 2, UInt32(make.count), make), (272, 2, UInt32(model.count), model), (273, 4, 1, l([0])), (274, 3, 1, s([1])), (277, 3, 1, s([1])),
              (278, 4, 1, l([UInt32(H)])), (279, 4, 1, l([UInt32(W * H * 2)])), (284, 3, 1, s([1])), (33421, 3, 2, s([2, 2])), (33422, 1, 4, Data([0, 1, 1, 2])),
              (50706, 1, 4, Data([1, 4, 0, 0])), (50707, 1, 4, Data([1, 1, 0, 0])), (50708, 2, UInt32(model.count), model), (50714, 3, 1, s([0])), (50717, 4, 1, l([65535])),
              (50721, 10, 9, l([1, 1, 0, 1, 0, 1, 0, 1, 1, 1, 0, 1, 0, 1, 0, 1, 1, 1])), (50728, 5, 3, l([1, 1, 1, 1, 1, 1])), (50778, 3, 1, s([21]))]
        let table = 8 + 2 + e.count * 12 + 4
        var extra = Data(), dir = Data()
        let big = e.reduce(0) { $0 + ($1.3.count > 4 ? ($1.3.count + 1) & ~1 : 0) }
        for i in e.indices where e[i].0 == 273 { e[i].3 = l([UInt32(table + big)]) }
        for (tag, type, n, v) in e {
            dir += s([tag, type]) + l([n])
            if v.count <= 4 { dir += v + Data(count: 4 - v.count) } else { dir += l([UInt32(table + extra.count)]); extra += v; if v.count % 2 == 1 { extra.append(0) } }
        }
        var d = Data("II".utf8) + s([42]) + l([8]) + s([UInt16(e.count)]) + dir + l([0]) + extra
        for y in 0..<H { d += s((0..<W).map { UInt16(($0 * 900 + y * 100) % 60000) }) }
        return d
    }
}
#endif
