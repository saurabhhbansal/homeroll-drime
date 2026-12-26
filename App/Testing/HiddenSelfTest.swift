#if DEBUG && targetEnvironment(simulator)
import Photos
import SwiftUI
import UIKit

/// Hiding, unhiding, freeing and the shared hidden list with the real photo library of a simulator and a Drime of its own
/// (`FakeDrime`). Started by `SyncedHiddenTests`, which also answers the questions of iOS ("Delete", "Don't Allow").
@MainActor
enum HiddenSelfTest {
    nonisolated static let active = ProcessInfo.processInfo.environment["HR_TEST_HIDDEN"] == "1"
    nonisolated static let result = "/tmp/hr-hidden.json"
    nonisolated static let drime = FakeDrime()
    static var passed: [String] = [], failed: [String] = []
    static var step = ""
    /// What the UI test should answer to iOS now
    static var answer = "Delete"

    /// Before anything else of the app runs
    nonisolated static func begin() {
        guard active else { return }
        try? FileManager.default.removeItem(atPath: result)
        do { try drime.start() } catch { Log.note("fake drime: \(error)") }
        DrimeAPI.shared.useToken("test")
        DrimeAPI.shared.isSharedCopy = nil
    }

    struct Page: View {
        var body: some View { Text(verbatim: "Self-test").accessibilityIdentifier("selftest").task { await HiddenSelfTest.run() } }
    }

    static func write(done: Bool = false) {
        let j: [String: Any] = ["done": done, "step": step, "answer": answer, "passed": passed, "failed": failed]
        if let d = try? JSONSerialization.data(withJSONObject: j) { try? d.write(to: URL(fileURLWithPath: result), options: .atomic) }
    }
    static func expect(_ ok: Bool, _ what: String) {
        if ok { passed.append("\(step): \(what)") } else { failed.append("\(step): \(what)"); Log.note("self-test failed: \(step): \(what) – last calls: \(drime.calls.joined(separator: " | "))") }
        write()
    }
    static func begin(_ s: String) { step = s; answer = "Delete"; Log.note("self-test: \(s)"); write() }
    /// Answers the next question of iOS with "Don't Allow"
    static func decline() { answer = "Don’t Allow"; write() }

    // MARK: Helpers

    /// The question of iOS is gone and the app is in front again. Before that, uploads go through iOS' background
    /// transfer, which an unsigned app in a simulator does not have.
    static func active() async {
        for _ in 0..<50 where UIApplication.shared.applicationState != .active { try? await Task.sleep(for: .milliseconds(100)) }
    }
    static func hide(_ ids: [String]) async -> PrivateHide.Report { await active(); return await PrivateHide.hide(ids) }
    static func finishPending() async -> PrivateHide.Report { await active(); return await PrivateHide.finishPending() }

    static var index: PhotoIndex { .shared }
    static var ledger: Ledger { .shared }
    static var count = 0

    static func picture(_ n: Int, _ text: String = "") -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900)).image { c in
            UIColor(hue: CGFloat(n % 24) / 24, saturation: 0.8, brightness: 0.8, alpha: 1).setFill()
            c.fill(CGRect(x: 0, y: 0, width: 1200, height: 900))
            ("Test \(n) \(text)" as NSString).draw(at: CGPoint(x: 80, y: 80), withAttributes: [.font: UIFont.boldSystemFont(ofSize: 160)])
        }.jpegData(compressionQuality: 0.9)!
    }

    static func asset(_ lid: String) -> PHAsset? {
        PhotoParts.photo(lid)
    }
    static func inPhotos(_ lid: String) -> Bool { asset(lid) != nil }

    /// A new photo in the simulator's library, known to the app. Returns its localIdentifier.
    static func photo() async -> String {
        await active()
        count += 1
        let data = picture(count), n = count
        let box = Box()
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let r = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.originalFilename = "HIDE_\(n).JPG"
                r.addResource(with: .photo, data: data, options: o)
                r.creationDate = Date(timeIntervalSince1970: 1_500_000_000 + Double(n) * 86_400)
                box.lid = r.placeholderForCreatedAsset?.localIdentifier
            }
        } catch { expect(false, "test photo made: \(error.localizedDescription)") }
        let lid = box.lid ?? ""
        for _ in 0..<20 where !inPhotos(lid) { try? await Task.sleep(for: .milliseconds(200)) }
        await index.linkCopies()
        return lid
    }
    /// The bytes Photos holds for the original
    static func bytes(_ lid: String) async -> Data {
        guard let a = asset(lid), let res = PHAssetResource.assetResources(for: a).first(where: { $0.type == .photo }) else { return Data() }
        let box = Received()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            PHAssetResourceManager.default().requestData(for: res, options: nil) { box.data.append($0) } completionHandler: { _ in c.resume() }
        }
        return box.data
    }
    private final class Received: @unchecked Sendable { var data = Data() }
    static func backUp(_ lids: [String]) async {
        await active()
        let done = await BackupEngine.shared.backUpNow(lids)
        expect(done.count == lids.count, "backed up: \(done.count) of \(lids.count)")
    }
    final class Box: @unchecked Sendable { var lid: String? }

    static func id(_ lid: String) -> String { index.id(forLocal: lid) ?? ledger.record(local: lid)?.assetID ?? "?" }
    static func hidden(_ id: String) -> Bool { index.item(id)?.asset.isHidden == true }
    /// In the library, where everybody sees it
    static func shown(_ id: String) -> Bool { index.months.values.contains { $0.contains(id) } }

    static func list() async throws {
        try await DrimeLayout.shared.prepare(device: "Test iPhone")
        try await BackupEngine.shared.reconcileIfDue(force: true)
        await index.linkCopies()
    }
    /// As after a reinstall: the app knows nothing, Photos and Drime are as they were.
    static func reinstall() async {
        ledger.reset()
        for id in ledger.extras.keys { ledger.updateExtra(id) { $0 = ItemExtra() } }
        BackupEngine.shared.invalidateListing()
        DrimeLayout.shared.reset()
        await index.linkCopies()
    }

    static var lists: [FakeDrime.File] { drime.files.filter { HiddenListFile.matches($0.name) && !$0.trashed } }
    static func manifest() -> HiddenManifest? { lists.last.flatMap { HiddenManifest.read($0.data) } }
    static func camera() -> Int64? { drime.files.first { $0.folder && $0.name == BackupEngine.cameraUploads }?.id }
    static func writeList(_ m: HiddenManifest, at: Double = Date().timeIntervalSince1970) {
        drime.add(HiddenListFile.name, (try? JSONEncoder().encode(m)) ?? Data(), mime: "application/json", in: camera(), modified: Int64(at * 1000))
    }
    /// What the other iPhone on the same account does: reads the list, changes one photo, writes a copy of its own.
    static func otherPhone(_ entry: Int64, hidden on: Bool, at: Double = Date().timeIntervalSince1970) {
        var m = manifest() ?? HiddenManifest()
        var marks = (m.marks ?? []).filter { $0.e != entry }
        marks.append(HiddenMark(e: entry, s: drime.file(entry)?.sha, h: on, t: at))
        m.marks = marks
        m.entries = marks.filter(\.h).map(\.e).sorted()
        m.hashes = marks.filter(\.h).compactMap(\.s).sorted()
        writeList(m)
    }

    // MARK: The test

    static func run() async {
        guard passed.isEmpty, failed.isEmpty else { return }
        _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        BackupEngine.browses = false
        BackupEngine.shared.consent(false)   // nothing is sent but what the test asks for
        BackupEngine.shared.wifiOnly = false
        OptimizeStorage.shared.auto = false
        await reinstall()
        do {
            try await list()
            if let n = ProcessInfo.processInfo.environment["HR_TEST_HIDDEN_MANY"].flatMap(Int.init) {
                await crowd(n)
                return write(done: true)
            }
            await browseOnly()
            await hideAndBack()
            await declined()
            await many()
            await noAnswer()
            hdr()
            await hdrLive()
            await autoThenDone()
            await missingInDrime()
            await unreachable()
            await interrupted()
            await unhideWithEdit()
            await copiesOfHidden()
            await freeUp()
            try await saveToDevice()
            try await otherForms()
            await outOfSight()
            await missingEdit()
            try await backAndForth()
            try await burstsAndRAWThatStay()
            try await deleteAndRecover()
            try await twoPhones()
            try await afterReinstall()
            try await restoreOriginals()
            try await otherFolder()
        } catch { expect(false, "stopped: \(error.localizedDescription)") }
        write(done: true)
    }

    /// Backup off, as on an iPad: the photos of the iPhone show, nothing of this device is sent
    static func browseOnly() async {
        begin("Browse only")
        let a = await photo(), before = drime.files.count
        count += 1
        let e = drime.add("FROM_IPHONE.JPG", picture(count), mime: "image/jpeg", in: camera()).id
        BackupEngine.browses = true
        BackupEngine.shared.browse()
        try? await Task.sleep(for: .seconds(2))
        expect(!shown(PhotoIndex.cloudID(e)), "not asked again a moment later")
        BackupEngine.shared.browse(now: true)
        for _ in 0..<60 where !shown(PhotoIndex.cloudID(e)) { try? await Task.sleep(for: .milliseconds(250)) }
        BackupEngine.browses = false
        expect(shown(PhotoIndex.cloudID(e)), "the other device's photo is in the library")
        expect(shown(id(a)) && inPhotos(a), "next to this device's own")
        expect(drime.files.count == before + 1 && ledger.record(local: a) == nil, "nothing was uploaded")
    }

    static func hideAndBack() async {
        begin("Hide")
        let a = await photo(), i = id(a)
        expect(shown(i), "a new photo is in the library")
        let original = await bytes(a)
        let r = await hide([i])
        expect(r.removed == 1 && r.waiting == 0, "removed from Photos: \(r)")
        expect(!inPhotos(a), "no longer in Photos")
        expect(hidden(i) && !shown(i), "in Hidden, not in the library")
        guard let rec = ledger.record(asset: i) else { expect(false, "still known"); return }
        expect(rec.freed && rec.standIn == nil, "noted, no compressed copy")
        ImageCache.shared.forgetShown()
        expect(OfflineStore.shared.has(.thumbnail, i) && OfflineStore.shared.has(.preview, i), "its pictures are on the iPhone, also after the next start")
        expect(!original.isEmpty && drime.file(rec.entryID)?.data == original, "Drime holds the same bytes")
        await HiddenSync.sync()
        expect(manifest()?.entries.contains(rec.entryID) == true, "in Drime's list")
        expect(lists.count == 1, "one list file: \(lists.count)")
        // and back
        let u = await PrivateHide.unhide([i])
        expect(u.restored == 1, "back in Photos: \(u)")
        expect(shown(i) && !hidden(i), "in the library again")
        let back = index.item(i)?.localID ?? ""
        expect(inPhotos(back), "a photo in Photos")
        await HiddenSync.sync()
        expect(manifest()?.entries.contains(rec.entryID) == false, "off the list")
        expect(manifest()?.marks?.first { $0.e == rec.entryID }?.h == false, "the list says it was shown again")
    }

    static func declined() async {
        begin("Question declined")
        let a = await photo(), i = id(a)
        decline()
        let r = await hide([i])
        expect(r.removed == 0 && r.waiting == 1, "waiting: \(r)")
        expect(inPhotos(a) && hidden(i) && !shown(i), "stays in Photos, hidden here")
        await index.linkCopies()
        expect(ledger.record(local: a)?.freed == false, "not taken for removed: \(String(describing: ledger.record(local: a)?.freed))")
        answer = "Delete"; write()
        let again = await finishPending()
        expect(again.removed == 1 && !inPhotos(a), "removed the next time Hidden opens: \(again)")
        expect(hidden(i), "still in Hidden")
    }

    private static var busy = false
    /// A lot at once leaves in parts; what was not removed goes on by itself, unless iOS was told "Don't Allow"
    static func many() async {
        begin("Many at once")
        let batch = PrivateHide.batch, large = PrivateHide.large
        PrivateHide.batch = 4; PrivateHide.large = 5
        defer { PrivateHide.batch = batch; PrivateHide.large = large }
        var lids: [String] = []
        for _ in 0..<9 { lids.append(await photo()) }
        let ids = lids.map(id)
        await backUp(Array(lids.prefix(6)))
        func there() -> Int { lids.filter(inPhotos).count }
        var flagged = 0
        busy = false
        await active()
        let r = await PrivateHide.hide(ids) { flagged = $0; Task { busy = PrivateHide.Progress.shared.total == 9 } }
        expect(flagged == 9 && busy, "all hidden at once, then shows how far it is: \(flagged) \(busy)")
        expect(r.removed == 9 && r.waiting == 0 && there() == 0, "all left Photos: \(r), \(there()) there")
        expect(ids.allSatisfy { hidden($0) && !shown($0) }, "all in Hidden")
        expect(!PrivateHide.Progress.shared.running && PrivateHide.Progress.shared.waiting == 0, "nothing left to do")

        lids = []
        for _ in 0..<6 { lids.append(await photo()) }
        await backUp(lids)
        drime.refuse = "verify-integrity"
        let w = await hide(lids.map(id))
        expect(w.removed == 0 && w.waiting == 6 && there() == 6, "no proof, nothing removed: \(w)")
        expect(PrivateHide.Progress.shared.waiting == 6, "Hidden says so")
        drime.refuse = nil
        await PrivateHide.resume()
        expect(there() == 6, "not over and over")
        let left = PrivateHide.leftovers()
        expect(left.count == 1 && left.first?.ids.count == 6 && left.first?.reason != HideTrouble.held.text, "and why: \(left.map { "\($0.ids.count) \($0.reason)" })")
        PrivateHide.lastRun = nil
        let asked = drime.asked("verify-integrity")
        await active(); await PrivateHide.resume()
        expect(there() == 6 && drime.asked("verify-integrity") == asked && PrivateHide.Progress.shared.waiting == 6, "nor at the next start, when they just failed")
        let again = PrivateHide.retryAfter
        PrivateHide.retryAfter = 0
        defer { PrivateHide.retryAfter = again }
        PrivateHide.lastRun = nil
        decline()
        await active(); await PrivateHide.resume()
        expect(there() == 6, "asked by itself, declined")
        answer = "Delete"; write()
        PrivateHide.lastRun = nil
        await active(); await PrivateHide.resume()
        expect(there() == 6, "not asked again by itself")
        let s = await finishPending()
        expect(s.removed == 6 && there() == 0, "removed when Hidden opens: \(s)")
    }

    /// The original of an HDR photo is read for the viewer, also a large one
    static func hdr() {
        begin("HDR")
        guard let space = CGColorSpace(name: CGColorSpace.extendedLinearSRGB), let bright = CIColor(red: 4, green: 4, blue: 4, colorSpace: space),
              let p3 = CGColorSpace(name: CGColorSpace.displayP3) else { expect(false, "colours"); return }
        for width in [600, 5_000] {
            let frame = CGRect(x: 0, y: 0, width: width, height: 400), half = CGRect(x: 0, y: 0, width: width / 2, height: 400)
            let sdr = CIImage(color: CIColor(red: 1, green: 1, blue: 1)).cropped(to: half).composited(over: CIImage(color: .gray).cropped(to: frame))
            let hdr = CIImage(color: bright).cropped(to: half).composited(over: CIImage(color: .gray).cropped(to: frame))
            guard let d = CIContext().jpegRepresentation(of: sdr, colorSpace: p3, options: [.hdrImage: hdr]) else { expect(false, "an HDR photo is made"); continue }
            // the simulator never applies a gain map: that the photo is bright is checked on macOS (scripts/check-hdr.swift)
            let img = OriginalImages.decode(d, hdr: true)?.cgImage
            expect(img?.width == min(width, 4096), "\(width) px: read in the size of the screen (\(img?.width ?? 0))")
            expect(OriginalImages.decode(d, hdr: false)?.isHighDynamicRange == false, "\(width) px: not when it isn't wanted")
        }
    }

    /// An edited Live Photo keeps the brightness of its still picture and its motion. The simulator cannot read a gain map, so the shine is given.
    static func hdrLive() async {
        begin("HDR Live Photo")
        let motion = UUID().uuidString, d = day(), k = count
        let clip = await movie(motion) ?? Data(), data = jpeg(k, maker: ["17": motion])
        guard let lid = await make([[(.photo, data, "HDR_\(k).JPG"), (.pairedVideo, clip, "HDR_\(k).MOV")]], date: d).first, let a = asset(lid),
              let input = await PhotoEdits.input(a), let base = CIImage(data: data, options: [.applyOrientationProperty: true]) else { expect(false, "a Live Photo is made"); return }
        var s = EditState(); s.values[.exposure] = 0.2
        let r = EditRenderer(), look = s, shine = HDRShine(map: HDRShine.picture([1, 0, 1, 0], 2, 2), peak: 3)
        do {
            try await PhotoEdits.saveLive(a, input, state: s, still: { r.liveStill($0, base, look, disparity: nil, original: data, shine: shine) }) { r.apply($0, look) }
        } catch { expect(false, "saved: \((error as NSError).domain) \((error as NSError).code)"); return }
        guard let now = asset(lid) else { expect(false, "still there"); return }
        let res = PHAssetResource.assetResources(for: now)
        expect(now.mediaSubtypes.contains(.photoLive) && res.contains { $0.type == .fullSizePairedVideo }, "still a Live Photo, with edited motion")
        guard let f = res.first(where: { $0.type == .fullSizePhoto }) else { expect(false, "the edited still picture"); return }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("hdr-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: url) }
        try? await PHAssetResourceManager.default().writeData(for: f, toFile: url, options: nil)
        expect(CGImageSourceCreateWithURL(url as CFURL, nil).map(HDRPhoto.hasGainMap) == true, "it is an HDR photo")
        let again = await PhotoEdits.input(now)
        expect(again?.state == s, "opens with its settings")
    }

    /// Done touched right after Auto: the photo is saved with the correction, which is still being worked out then.
    static func autoThenDone() async {
        begin("Auto, then Done at once")
        let d = day(), k = count
        let dull = UIGraphicsImageRenderer(size: CGSize(width: 1200, height: 900)).image { c in
            for i in 0..<12 {
                UIColor(white: 0.16 + 0.02 * CGFloat(i), alpha: 1).setFill()
                c.fill(CGRect(x: i * 100, y: 0, width: 100, height: 900))
            }
        }.jpegData(compressionQuality: 0.95)!
        guard let lid = await make([[(.photo, dull, "AUTO_\(k).JPG")]], date: d).first else { expect(false, "a photo is made"); return }
        await index.linkCopies()
        guard let item = index.item(id(lid)) else { expect(false, "the app knows the photo"); return }
        let session = EditSession(asset: item.asset)
        await session.load(show: false)
        expect(session.error == nil && !session.savesCopy, "opened in the editor")
        session.toggleAuto()
        expect(session.state.auto && session.state.autoValues.isEmpty, "the correction is not there yet")
        do { _ = try await session.save() } catch { expect(false, "saved: \((error as NSError).domain) \((error as NSError).code)"); return }
        guard let now = asset(lid), let again = await PhotoEdits.input(now) else { expect(false, "still there"); return }
        expect(again.state?.auto == true && again.state?.autoValues.isEmpty == false, "saved with the correction")
    }

    /// One check that never ends holds up nobody, and what was proven once is not asked about one by one again
    static func noAnswer() async {
        begin("A check without an answer")
        let large = PrivateHide.large, limit = DrimeAPI.verifyLimit
        PrivateHide.large = 5; DrimeAPI.verifyLimit = 3
        defer { PrivateHide.large = large; DrimeAPI.verifyLimit = limit; drime.silent = nil }
        var lids: [String] = []
        for _ in 0..<7 { lids.append(await photo()) }
        await backUp(lids)
        guard let stuck = ledger.record(local: lids[0]) else { expect(false, "backed up"); return }
        drime.silent = "file-entries/\(stuck.entryID)/verify-integrity"
        decline()
        let r = await hide(lids.map(id))
        expect(r.removed == 0 && r.waiting == 7 && r.declined, "iOS asks although one has no answer: \(r)")
        answer = "Delete"; write()
        let before = drime.asked("verify-integrity")
        let s = await finishPending()
        expect(s.removed == 6 && s.waiting == 1 && lids.filter(inPhotos).count == 1, "the others leave: \(s)")
        expect(drime.asked("verify-integrity") - before <= 3, "proven once: not asked about each again (\(drime.asked("verify-integrity") - before))")
        drime.silent = nil
        let t = await finishPending()
        expect(t.removed == 1 && !inPhotos(lids[0]), "the last one later: \(t)")

        begin("One that takes too long")
        DrimeAPI.verifyLimit = limit
        let quick = PrivateHide.quickLimit, idle = PrivateHide.idleLimit
        PrivateHide.quickLimit = 4; PrivateHide.idleLimit = 8
        defer { PrivateHide.quickLimit = quick; PrivateHide.idleLimit = idle }
        lids = []
        for _ in 0..<7 { lids.append(await photo()) }
        await backUp(lids)
        guard let late = ledger.record(local: lids[3]) else { expect(false, "backed up"); return }
        drime.silent = "file-entries/\(late.entryID)/verify-integrity"
        var whenOthersLeft = 0, last = false
        let watch = Task {
            while !Task.isCancelled {
                if PrivateHide.Progress.shared.last { last = true; if whenOthersLeft == 0 { whenOthersLeft = lids.filter(inPhotos).count } }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        let u = await hide(lids.map(id))
        watch.cancel()
        expect(u.removed == 6 && u.waiting == 1 && !u.declined, "the others leave: \(u)")
        expect(last && whenOthersLeft == 1, "before it is tried again: \(whenOthersLeft) there")
        expect(PrivateHide.leftovers().map(\.reason) == [HideTrouble.drime.text], "it says why: \(PrivateHide.leftovers().map(\.reason))")
        expect(!PrivateHide.Progress.shared.running && PrivateHide.Progress.shared.waiting == 1, "and it ends")
        drime.silent = nil
        let v = await finishPending()
        expect(v.removed == 1 && PrivateHide.leftovers().isEmpty, "left later: \(v)")

        begin("Too large for Drime to check")
        let size = FreeUp.large
        FreeUp.large = 1
        defer { FreeUp.large = size; drime.tooLarge = [] }
        PrivateHide.quickLimit = quick; PrivateHide.idleLimit = idle
        let big = await photo(), other = await photo()
        await backUp([big, other])
        guard let one = ledger.record(local: big), let two = ledger.record(local: other) else { expect(false, "backed up"); return }
        drime.tooLarge = [one.entryID, two.entryID]
        let right = drime.file(two.entryID)?.data ?? Data()
        drime.change(two.entryID) { $0.data = Data(right.reversed()) }   // same size, other content
        drime.refuse = "uploads"
        let x = await hide([id(big), id(other)])
        drime.refuse = nil
        expect(!inPhotos(big), "read back, compared, removed: \(x)")
        expect(inPhotos(other) && x.waiting == 1, "not when Drime holds something else")
        expect(ledger.record(local: big)?.proven?.first?.sha == one.sha256, "the proof is kept")
        expect(one.sent?.first == one.sha256.map { FileProof(entry: one.entryID, sha: $0) }, "what was sent is known without reading it again")
        drime.tooLarge = []
        let y = await finishPending()
        expect(y.removed == 1 && !inPhotos(other), "sent again, then removed: \(y)")

        begin("A large file, compared by the storage's checksum")
        let c1 = await photo(), c2 = await photo()
        await backUp([c1, c2])
        guard let r1 = ledger.record(local: c1), let r2 = ledger.record(local: c2) else { expect(false, "backed up"); return }
        drime.tooLarge = [r1.entryID, r2.entryID]; drime.tagged = 8 << 20
        defer { drime.tagged = nil }
        let bytes2 = drime.file(r2.entryID)?.data ?? Data()
        drime.change(r2.entryID) { $0.data = Data(bytes2.reversed()) }
        drime.refuse = "uploads"
        let z = await hide([id(c1), id(c2)])
        drime.refuse = nil
        expect(!inPhotos(c1), "the same checksum: removed: \(z)")
        expect(inPhotos(c2) && z.waiting == 1, "another one: stays")
        expect(ledger.record(local: c1)?.proven?.first?.sha == r1.sha256, "the proof is the file's SHA-256")
        expect(drime.asked("piece of \(r1.entryHash)") == 0 && drime.asked("piece of \(r2.entryHash)") > 0, "only the other one is read back")

        begin("Try Again shows that it works, and how it ended")
        let p = PrivateHide.Progress.shared
        var seen = false, fraction = 0.0, back = false
        let look = Task {
            while !Task.isCancelled {
                if p.running || p.asked { seen = true }
                if p.running { if p.fraction < fraction { back = true }; fraction = p.fraction } else { fraction = 0 }
                try? await Task.sleep(for: .milliseconds(20))
            }
        }
        drime.refuse = "uploads"
        let again = await finishPending()
        expect(again.waiting == 1 && seen && !back, "one item, and it can be seen: \(again)")
        expect(!p.running && !p.asked && p.result?.report.waiting == 1, "still there: said, too")
        drime.refuse = nil; drime.tooLarge = []; drime.tagged = nil
        // an automatic run that leaves out what failed a moment ago must not swallow the tap
        PrivateHide.lastRun = nil
        async let auto = PrivateHide.finishPending(auto: true)
        let tapped = await finishPending(); _ = await auto
        look.cancel()
        expect(tapped.removed == 1 && !inPhotos(c2) && p.result?.report.removed == 1, "the tap counts: \(tapped)")
    }

    static func missingInDrime() async {
        begin("Gone from Drime since the backup")
        let a = await photo(), i = id(a), one = await bytes(a)
        await backUp([a])
        guard let first = ledger.record(local: a) else { expect(false, "backed up"); return }
        if let x = asset(a) { let ok = await FreeUp.shared.prepare(x, storePreviews: false); expect(ok, "proven in Drime") }
        drime.purge(first.entryID)
        let r = await hide([i])
        let now = ledger.record(asset: i)
        expect(r.removed == 1, "sent again, then removed: \(r)")
        expect(now.flatMap { drime.file($0.entryID)?.data } == one, "Drime holds the photo again")

        begin("In Drime's trash since the backup")
        let b = await photo(), j = id(b), two = await bytes(b)
        await backUp([b])
        guard let old = ledger.record(local: b) else { expect(false, "backed up"); return }
        drime.change(old.entryID) { $0.trashed = true }
        drime.findsTrashed = true
        let w = await hide([j])
        expect(w.removed == 0 && w.waiting == 1 && inPhotos(b), "not removed while Drime only has it in the trash: \(w)")
        expect(hidden(j), "hidden here")
        drime.findsTrashed = false
        let s = await finishPending()
        let file = ledger.record(asset: j).flatMap { drime.file($0.entryID) }
        expect(s.removed == 1 && file?.trashed == false && file?.data == two, "sent again, then removed: \(s)")
    }

    static func unreachable() async {
        begin("Drime can't be reached")
        let a = await photo(), i = id(a)
        drime.refuse = ""
        let r = await hide([i])
        expect(r.removed == 0 && r.waiting == 1 && inPhotos(a), "stays in Photos: \(r)")
        expect(hidden(i) && !shown(i), "hidden here")
        drime.refuse = nil
        let s = await finishPending()
        expect(s.removed == 1 && !inPhotos(a), "removed later: \(s)")
        // backed up before, but the proof can't be asked now
        let b = await photo(), j = id(b)
        await backUp([b])
        drime.refuse = "verify-integrity"
        let w = await hide([j])
        expect(w.removed == 0 && w.waiting == 1 && inPhotos(b), "no proof, no removal: \(w)")
        drime.refuse = nil
        _ = await finishPending()
        expect(!inPhotos(b) && hidden(j), "removed later")
    }

    static func interrupted() async {
        begin("Ended right after the removal")
        let a = await photo(), i = id(a)
        await backUp([a])
        guard let x = asset(a), var r = ledger.record(local: a) else { expect(false, "backed up"); return }
        ledger.setHidden(i, true)
        r.snapshot = FreeUp.snapshot(x, r); ledger.save(r)
        try? await FreeUp.deleteFromLibrary([x])
        await index.linkCopies()
        expect(ledger.record(local: a)?.freed == true, "found out with the next start")
        expect(hidden(i) && !shown(i), "in Hidden")
    }

    static func unhideWithEdit() async {
        begin("Edited photo")
        let a = await photo(), i = id(a)
        guard let x = asset(a) else { return }
        let ok = await edit(x, picture(count, "edited"))
        expect(ok, "edited in Photos")
        await index.linkCopies()
        let r = await hide([i])
        guard let rec = ledger.record(asset: i) else { expect(false, "still known"); return }
        expect(r.removed == 1 && rec.editedEntryID != nil && rec.proven?.count == 2, "original and edit proven: \(r)")
        let u = await PrivateHide.unhide([i])
        expect(u.restored == 1 && u.unedited == 0, "back with its edit: \(u)")
        let back = index.item(i)?.localID.flatMap(asset)
        let types = back.map { PHAssetResource.assetResources(for: $0).map(\.type) } ?? []
        expect(types.contains(.fullSizePhoto) && types.contains(.photo), "Photos has the original and the edit")
        // the edit goes missing in Drime: nothing is removed without it
        guard let lid = back?.localIdentifier, let edited = ledger.record(local: lid)?.editedEntryID else { return }
        drime.purge(edited)
        let again = await hide([i])
        let now = ledger.record(asset: i)
        expect(again.removed == 1 && now?.editedEntryID.flatMap { drime.file($0) } != nil, "the edit is sent again first: \(again)")
    }

    static func edit(_ a: PHAsset, _ data: Data) async -> Bool {
        let box = Input()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            a.requestContentEditingInput(with: nil) { i, _ in box.input = i; c.resume() }
        }
        guard let input = box.input else { return false }
        let out = PHContentEditingOutput(contentEditingInput: input)
        out.adjustmentData = PHAdjustmentData(formatIdentifier: "org.homeroll.drime.test", formatVersion: "1", data: Data("test".utf8))
        do {
            try data.write(to: out.renderedContentURL)
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = out }
            return true
        } catch { return false }
    }
    private final class Input: @unchecked Sendable { var input: PHContentEditingInput? }

    static func copiesOfHidden() async {
        begin("Copy made from a hidden photo")
        let a = await photo(), i = id(a)
        _ = await hide([i])
        let b = await photo(), j = id(b)
        await active(); await PrivateHide.inherit(from: i, to: j)
        expect(hidden(j) && !shown(j) && !inPhotos(b), "hidden like its original")
        // as saved by the editor: the catalog does not know it yet
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("copy.jpg")
        try? picture(count, "copy").write(to: file)
        if let new = try? await Actions.add(file: file, video: false, created: Date(), location: nil) {
            await PrivateHide.inherit(from: i, to: new)
            expect(hidden(new) && !shown(new), "one saved a moment ago, too")
        } else { expect(false, "a copy saved") }
        let c = await photo(), k = id(c)
        await active(); await PrivateHide.inherit(from: k, to: k)
        expect(shown(k) && inPhotos(c), "a copy of any other photo is not")
    }

    static func freeUp() async {
        begin("Free Up Space")
        let a = await photo(), b = await photo(), c = await photo(), d = await photo()
        await backUp([a, b, c, d])
        let i = id(a), h = id(d)
        for lid in [a, b, c, d] { if let x = asset(lid) { let ok = await FreeUp.shared.prepare(x, storePreviews: false); expect(ok, "proven") } }
        if let r = ledger.record(local: b) { drime.purge(r.entryID) }
        if let r = ledger.record(local: c) { drime.change(r.entryID) { $0.trashed = true } }
        ledger.setHidden(h, true)
        // checked by an earlier version of the app, which kept no proof of each file
        if var r = ledger.record(local: a) { r.proven = nil; ledger.save(r) }
        let n = await FreeUp.shared.remove([a, b, c, d].compactMap(asset))
        expect(n == 1, "only what Drime still holds: \(n)")
        expect(!inPhotos(a), "the original left")
        expect(inPhotos(b) && inPhotos(c), "the ones gone from Drime stay")
        expect(inPhotos(d), "a hidden one gets no compressed copy in Photos")
        expect(ledger.record(local: b)?.verified == false, "no longer taken for proven")
        ledger.setHidden(h, false)
        await index.linkCopies()
        guard let copy = ledger.record(asset: i)?.standIn else { expect(false, "compressed copy in Photos"); return }
        expect(shown(i) && inPhotos(copy), "shown once, with its copy")
        let r = await hide([i])
        expect(r.removed == 1 && !inPhotos(copy) && hidden(i), "hidden later: its copy leaves Photos, too: \(r)")

        // more than one part: iOS asks for each, and every one of them is freed
        let many = [await photo(), await photo(), await photo()], part = FreeUp.part
        await backUp(many)
        for lid in many { if let x = asset(lid) { _ = await FreeUp.shared.prepare(x, storePreviews: false) } }
        FreeUp.part = 2
        let all = await FreeUp.shared.remove(many.compactMap(asset))
        FreeUp.part = part
        expect(all == 3 && FreeUp.shared.left.isEmpty && many.allSatisfy { !inPhotos($0) }, "in two parts: \(all)")
        expect(many.allSatisfy { ledger.record(local: $0)?.standIn != nil }, "each with its compressed copy")
        await freedBefore()
    }

    /// Originals of freed photos back in Photos, to work with them there: every kind, nothing twice, nothing lost
    static func saveToDevice() async throws {
        begin("Save to Device")
        guard let album = try? await Albums.create("Saved test", assets: []).collection.localIdentifier else { expect(false, "album"); return }
        let m = [UUID().uuidString, UUID().uuidString, UUID().uuidString]
        var kinds: [(name: String, lid: String, edited: Bool)] = []
        func add(_ name: String, _ lid: String?, edited: Bool = false) {
            if let lid, inPhotos(lid) { kinds.append((name, lid, edited)) } else { expect(false, "\(name) made") }
        }
        do { let d = day(), n = count; add("photo", await make([[(.photo, jpeg(n), "SAVE_\(n).JPG")]], date: d, album: album).first) }
        do {
            let d = day(), n = count, lid = await make([[(.photo, jpeg(n), "SAVE_\(n).JPG")]], date: d, album: album).first
            if let a = lid.flatMap(asset) { let ok = await edit(a, picture(n, "edited")); expect(ok, "photo edited") }
            add("edited photo", lid, edited: true)
        }
        do {
            let clip = await movie(m[0]) ?? Data(), d = day(), lid = await make([[(.video, clip, "SAVE_\(count).MOV")]], date: d, album: album).first
            if let a = lid.flatMap(asset) { let ok = await editVideo(a); expect(ok, "video edited") }
            add("edited video", lid, edited: true)
        }
        for changed in [false, true] {
            let id = m[changed ? 2 : 1], clip = await movie(id) ?? Data(), d = day(), k = count
            let lid = await make([[(.photo, jpeg(k, maker: ["17": id]), "SAVE_\(k).JPG"), (.pairedVideo, clip, "SAVE_\(k).MOV")]], date: d, album: album).first
            if changed, let a = lid.flatMap(asset) { let ok = await editLive(a); expect(ok, "Live Photo edited") }
            add(changed ? "edited Live Photo" : "Live Photo", lid, edited: changed)
        }
        await index.linkCopies()
        let lids = kinds.map(\.lid), ids = lids.map(id)
        await backUp(lids)
        expect(SaveToDevice.offer(ids) == nil, "nothing to offer while the originals are here")
        var before: [Data] = []
        for l in lids { before.append(await original(l)) }
        for x in lids.compactMap(asset) { _ = await FreeUp.shared.prepare(x, storePreviews: false) }
        let n = await FreeUp.shared.remove(lids.compactMap(asset))
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        expect(n == lids.count && copies.count == n, "freed first: \(n), \(copies.count) copies")
        expect(SaveToDevice.offer(ids) == .save, "offered")
        let files = kept
        var steps = 0
        let r = await SaveToDevice.save(ids) { _ in steps += 1 }
        await active(); await index.linkCopies()
        expect(r.saved == n && r.failed == 0 && r.copies == 0 && r.unedited == 0 && steps == n, "saved: \(r), \(steps) steps")
        expect(!copies.contains(where: inPhotos), "the compressed copies left Photos")
        for (k, i) in ids.enumerated() {
            let name = kinds[k].name
            guard let lid = index.item(i)?.localID, let a = asset(lid) else { expect(false, "\(name): in Photos under the same ID"); continue }
            expect(shown(i), "\(name): shown in the library")
            let same = await original(lid) == before[k]
            expect(same && !before[k].isEmpty, "\(name): the very same original")
            let res = PHAssetResource.assetResources(for: a)
            expect(res.contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo } == kinds[k].edited, "\(name): edit \(kinds[k].edited): \(res.map(\.type.rawValue))")
            if name.hasSuffix("Live Photo") { expect(res.contains { $0.type == .pairedVideo }, "\(name): with its motion") }
            var there = false
            PHAssetCollection.fetchAssetCollectionsContaining(a, with: .album, options: nil).enumerateObjects { c, _, _ in there = there || c.localIdentifier == album }
            expect(there, "\(name): in its album")
            expect(BackupEngine.shared.currentVersionBackedUp(a) && ledger.record(local: lid)?.kept != nil, "\(name): backed up, and stays")
        }
        try await list()
        expect(kept == files, "nothing was uploaded again: \(files.count) before, \(kept.count) now")
        let mine = Set(ids.compactMap { index.item($0)?.localID })
        let plan = await FreeUp.shared.plan(olderThan: 0, keepFavorites: false)
        expect(plan?.assets.contains { mine.contains($0.localIdentifier) } == false, "Free Up Space leaves them alone for a while")
        let rest = SaveToDevice.rest
        SaveToDevice.rest = 0
        let later = await FreeUp.shared.plan(olderThan: 0, keepFavorites: false)
        let due = Set((later?.assets ?? []).map(\.localIdentifier))
        expect(mine.isSubset(of: due), "later it offers them again: \(mine.intersection(due).count) of \(mine.count)")
        SaveToDevice.rest = rest
        expect(SaveToDevice.offer(ids) == .remove, "can be removed again")

        begin("Save to Device, edited in Photos, then removed")
        if let a = index.item(ids[0])?.localID.flatMap(asset) { let ok = await edit(a, picture(count, "in Photos")); expect(ok, "edited in Photos") }
        await active(); await index.linkCopies()
        SaveToDevice.rest = 0
        let early = await FreeUp.shared.plan(olderThan: 0, keepFavorites: false)
        SaveToDevice.rest = rest
        let first = index.item(ids[0])?.localID
        expect(first != nil && early?.assets.contains { $0.localIdentifier == first } == false, "not offered before the edit is in Drime")
        let out = await SaveToDevice.remove([ids[0]])
        await active(); await index.linkCopies()
        let rec = ledger.record(asset: ids[0])
        expect(out.removed == 1 && out.stayed == 0 && rec?.freed == true && rec?.kept == nil, "removed: \(out)")
        expect(rec?.editedEntryID.flatMap(drime.file) != nil, "the edit went to Drime first")
        expect(rec?.standIn.map(inPhotos) == true && shown(ids[0]), "a compressed copy in its place")

        begin("Save to Device, question declined")
        decline()
        let d = await SaveToDevice.save([ids[0]])
        answer = "Delete"; write()
        await active(); await index.linkCopies()
        expect(d.saved == 1 && d.copies == 1, "saved, the copy stays: \(d)")
        expect(index.months.values.flatMap { $0 }.filter { $0 == ids[0] }.count == 1 && index.item(ids[0])?.copies.count == 1, "still one photo in the library")

        begin("Save to Device, Drime out of reach")
        _ = await SaveToDevice.remove([ids[1]])
        await active(); await index.linkCopies()
        let copy = ledger.record(asset: ids[1])?.standIn
        if let e = ledger.record(asset: ids[1])?.entryID { drime.change(e) { $0.data = Data("something else".utf8) } }
        let f = await SaveToDevice.save([ids[1]])
        expect(f.saved == 0 && f.failed == 1 && copy.map(inPhotos) == true && shown(ids[1]), "other bytes are not taken, everything stays: \(f)")

        begin("Save to Device, only in Drime")
        count += 1
        let data = jpeg(count), e = drime.add("ELSEWHERE_\(count).JPG", data, mime: "image/jpeg", in: camera()).id, c = PhotoIndex.cloudID(e)
        try await list()
        expect(shown(c) && SaveToDevice.offer([c]) == .save, "offered for a photo from another device")
        let all = kept
        let s = await SaveToDevice.save([c])
        await active(); try await list()
        guard let lid = index.item(c)?.localID else { expect(false, "in Photos under the same ID: \(s)"); return }
        let bytes = await original(lid)
        expect(s.saved == 1 && bytes == data && shown(c), "in Photos: \(s)")
        expect(kept == all && index.months.values.flatMap { $0 }.filter { $0 == c }.count == 1, "once, not uploaded again")
        let h = await hide([c])
        expect(h.removed == 1 && SaveToDevice.offer([c]) == nil, "not offered for a hidden photo")
    }
    /// The untouched original of a photo or video
    private static func original(_ lid: String) async -> Data {
        guard let a = asset(lid), let res = PHAssetResource.assetResources(for: a).first(where: { $0.type == (a.mediaType == .video ? .video : .photo) }) else { return Data() }
        let box = Received()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            PHAssetResourceManager.default().requestData(for: res, options: nil) { box.data.append($0) } completionHandler: { _ in c.resume() }
        }
        return box.data
    }

    /// Everything back into Photos: freed and hidden photos of this iPhone, other devices only when chosen, and nothing twice
    static func restoreOriginals() async throws {
        begin("Restore Originals")
        let restore = RestoreOriginals.shared
        restore.wifiOnly = false; restore.chargingOnly = false; restore.keepGB = RestoreRules.keepChoices[0]
        let old = drime.add("Old iPhone", Data(), mime: "", in: camera(), folder: true).id
        count += 1
        let other = PhotoIndex.cloudID(drime.add("OLD_1.JPG", picture(count), mime: "image/jpeg", in: old).id)
        let a = await photo(), b = await photo(), h = await photo()
        try await list()
        let ids = [a, b].map(id), hid = id(h)
        await backUp([a, b])
        var before: [Data] = []
        for l in [a, b] { before.append(await original(l)); if let x = asset(l) { _ = await FreeUp.shared.prepare(x, storePreviews: false) } }
        let freed = await FreeUp.shared.remove([a, b].compactMap(asset))
        _ = await hide([hid])
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        expect(freed == 2 && copies.count == 2 && !inPhotos(h), "two freed, one hidden")
        let page = await restore.overview()
        expect(page.count >= 3 && page.count == restore.missing && page.hidden >= 1, "what comes back: \(page.count), \(page.hidden) hidden")
        expect(page.devices.contains { $0.name == "Old iPhone" && $0.count == 1 }, "the other device can be chosen: \(page.devices.count)")
        let files = kept
        /// Until it has come to an end, one way or another
        func wait(_ seconds: Int = 90) async {
            for _ in 0..<(seconds * 4) where restore.running || (restore.active && !restore.state.paused && restore.tooLarge == 0) { try? await Task.sleep(for: .milliseconds(250)) }
            await active(); await index.linkCopies()
        }

        restore.start(devices: [], albums: [])
        expect(restore.active && !OptimizeStorage.shared.auto, "started: \(restore.waitsFor ?? "runs")")
        restore.pause()
        for _ in 0..<80 where restore.running { try? await Task.sleep(for: .milliseconds(250)) }
        expect(restore.active && !restore.running, "paused")
        let more = await photo()
        let none = await PrivateHide.finishPending()
        expect(none.removed == 0 && inPhotos(more), "nothing leaves Photos while it is paused")
        restore.resume()
        await wait()
        expect(restore.state.finished != nil && !restore.active, "came to its end: \(restore.state.done) back, \(restore.state.problems.count) problems, \(restore.tooLarge) too large, \(restore.waitsFor ?? "-")")
        for (k, i) in ids.enumerated() {
            let lid = index.item(i)?.localID ?? ""
            let same = await original(lid) == before[k]
            expect(inPhotos(lid) && shown(i) && same && !before[k].isEmpty, "the very same original")
        }
        expect(copies.allSatisfy { inPhotos($0) && restore.state.copies.contains($0) } && (restore.state.copyBytes ?? 0) > 0, "the small copies are collected, nobody was asked")
        decline()
        await restore.removeCopies()
        await active()
        expect(copies.allSatisfy(restore.state.copies.contains), "not allowed: they stay on the list")
        answer = "Delete"; write()
        await restore.removeCopies()
        await active(); await index.linkCopies()
        expect(!copies.contains(where: inPhotos) && restore.state.copies.isEmpty && restore.state.copyBytes == 0, "removed with the button")
        expect(ids.allSatisfy { shown($0) && index.item($0)?.localID.map(inPhotos) == true }, "the originals stay")
        // While Apple's Hidden album is locked no app can see into it: the photo is not in this app either then
        expect(!shown(hid) && index.item(hid)?.asset.isHidden != false, "the hidden one is not in the library")
        expect(ledger.extra(hid).hidden == true && ledger.record(asset: hid)?.freed == false, "known as hidden, and as back")
        // (steps above put text in place of a photo in Drime: Photos rightly refuses that)
        let broken = restore.state.problems.filter { i in
            guard let e = index.item(i)?.entryID ?? ledger.record(asset: i)?.entryID, let f = drime.file(e), !f.trashed else { return true }
            return f.mime.hasPrefix("image/") && UIImage(data: f.data) == nil
        }
        expect(broken.count == restore.state.problems.count, "only what Drime has no photo of is missing: \(broken.count) of \(restore.state.problems.count)")
        expect(files == kept, "nothing was deleted or uploaded in Drime")
        let again = await finishPending()
        expect(again.removed == 0, "Hide does not take it out again: \(again)")
        let rest = await restore.overview()
        expect(rest.count == restore.state.problems.count, "nothing comes twice: \(rest.count) left, \(restore.state.problems.count) problems")

        begin("Restore Originals, another device")
        restore.start(devices: ["Old iPhone"], albums: [])
        await wait()
        expect(index.item(other)?.isLocal == true, "its photo is in Photos")
        expect(files == kept, "nothing was deleted or uploaded in Drime")
    }

    /// The owner's case: photos freed long ago, hidden, and the app started again before they had left Photos. More than
    /// ten, because so many failures in a row are treated differently.
    static func freedBefore() async {
        begin("Freed before, hidden after a restart")
        var lids: [String] = []
        for _ in 0..<12 { lids.append(await photo()) }
        await backUp(lids)
        for x in lids.compactMap(asset) { _ = await FreeUp.shared.prepare(x, storePreviews: false) }
        let ids = lids.map(id)
        let n = await FreeUp.shared.remove(lids.compactMap(asset))
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        expect(n == 12 && copies.count == 12 && copies.allSatisfy(inPhotos), "freed, with compressed copies in Photos: \(n), \(copies.count)")
        ledger.together { for i in ids { ledger.setHidden(i, true) } }
        index.rebuild(); await index.settled()
        ImageCache.shared.forgetShown()
        expect(ids.allSatisfy { ImageCache.shared.hash($0) == nil }, "no picture was shown since the start")
        await active()
        let r = await PrivateHide.finishPending()
        let left = copies.filter(inPhotos).count
        expect(r.removed >= 12 && left == 0, "all copies left Photos: \(r), \(left) there – \(HideWatch.shared.reasons(ids))")
        expect(ids.allSatisfy(hidden), "all in Hidden")
        ImageCache.shared.forgetShown()
        let store = OfflineStore.shared
        expect(ids.allSatisfy { store.has(.thumbnail, $0) && store.has(.preview, $0) }, "their pictures are on the iPhone, also after the next start")
    }

    /// Stress: hundreds freed long ago and hidden at once, the app started again in between, and Drime away for a while.
    /// How many of these are in Photos, asked off the main thread: the stress test measures the app, not its questions
    static func there(_ lids: [String]) async -> Int { await PhotoIndex.assets(lids).count }

    static func crowd(_ n: Int) async {
        begin("Making \(n) photos")
        PrivateHide.batch = 100
        var lids: [String] = []
        for i in 0..<n { lids.append(await photo()); if i % 25 == 24 { begin("Making \(n) photos, \(i + 1)") } }
        begin("Backing up \(n)")
        await backUp(lids)
        begin("Freeing \(n)")
        let ids = lids.map(id)
        let made = await PhotoIndex.assets(lids)
        for x in made { _ = await FreeUp.shared.prepare(x, storePreviews: false) }
        let freed = await FreeUp.shared.remove(made)
        await active(); await index.linkCopies()
        let copies = ids.compactMap { ledger.record(asset: $0)?.standIn }
        let all = await there(copies)
        expect(freed == n && all == n, "freed: \(freed), copies \(copies.count)")
        begin("Hiding \(n)")
        ledger.together { for i in ids { ledger.setHidden(i, true) } }
        index.rebuild(); await index.settled()
        ImageCache.shared.forgetShown()
        // Drime stops answering once the first hundred are gone, and comes back later
        let away = Task {
            while !Task.isCancelled, await there(copies) == n { try? await Task.sleep(for: .milliseconds(300)) }
            drime.refuse = "verify-integrity"
        }
        await active()
        let start = Date()
        let first = await PrivateHide.finishPending()
        away.cancel(); await away.value
        let between = await there(copies)
        expect(between < n && first.removed + between >= n, "the first ones left: \(first), \(between) there")
        drime.refuse = nil
        ImageCache.shared.forgetShown()      // the app was started again
        var rounds = 0
        while rounds < 6, await there(copies) > 0 {
            rounds += 1
            PrivateHide.lastRun = nil
            await active(); _ = await PrivateHide.finishPending()
        }
        let left = await there(copies)
        expect(left == 0, "all left Photos after \(rounds) more rounds, \(Int(Date().timeIntervalSince(start))) s: \(left) there – \(HideWatch.shared.reasons(ids))")
        expect(ids.allSatisfy(hidden) && !ids.contains(where: shown), "all in Hidden, none in the library")
        let store = OfflineStore.shared
        expect(ids.allSatisfy { store.has(.thumbnail, $0) && store.has(.preview, $0) }, "every picture is still on the iPhone")
        expect(ids.allSatisfy { ledger.record(asset: $0).flatMap { drime.file($0.entryID) } != nil }, "every original is still in Drime")
        expect(PrivateHide.Progress.shared.waiting == 0 && !PrivateHide.Progress.shared.running, "nothing left to do")
    }

    static func otherForms() async throws {
        begin("Other forms of the photo in Drime")
        guard let folder = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id else { expect(false, "folder"); return }
        let a = await photo(), i = id(a)
        await backUp([a])
        let form = drime.add("HIDE_\(count).HEIC", picture(count, "converted"), mime: "image/heic", in: folder)
        if var r = ledger.record(local: a) { r.alternates = [form.id]; ledger.save(r) }
        await index.linkCopies()
        let r = await hide([i])
        expect(r.removed == 1, "removed: \(r)")
        await HiddenSync.sync()
        expect(manifest()?.entries.contains(form.id) == true, "the other form is on the list, too")
        await active(); try await Actions.delete([i])
        try await list()
        let left = HiddenRules.cloudID(form.id)
        expect(!shown(left) && (index.item(left) == nil || hidden(left)), "left behind by a deletion: hidden")

        // Drime holds the photo in another form only
        let b = await photo(), j = id(b), original = await bytes(b)
        await backUp([b])
        guard var only = ledger.record(local: b) else { return }
        drime.change(only.entryID) { $0.data = Data("another form".utf8) }
        only.alternateOnly = true; only.verified = false; only.proven = nil; only.sha256 = nil
        ledger.save(only)
        let s = await hide([j])
        expect(s.removed == 1 && ledger.record(asset: j).flatMap { drime.file($0.entryID)?.data } == original, "the original is sent, then removed: \(s)")

        // reading the library took a while: what was noted meanwhile stays
        let d = await photo()
        await backUp([d])
        if var x = ledger.record(local: d) { x.verified = true; x.kept = 1; ledger.save(x) }
        let was = ledger.record(local: d)
        try await list()
        expect(was != nil && ledger.record(local: d)?.kept == was?.kept && ledger.record(local: d)?.entryID == was?.entryID, "a listing leaves newer records alone")

        // deleted in Drime, still in Photos: its file in the trash is no backup
        if let r = ledger.record(local: d) {
            drime.change(r.entryID) { $0.trashed = true }
            drime.findsTrashed = true
            ledger.remove(local: d); ledger.removeCloud([r.entryID])
            await backUp([d])
            let now = ledger.record(local: d).flatMap { drime.file($0.entryID) }
            expect(now != nil && now?.trashed == false, "sent again, not found in the trash")
            drime.findsTrashed = false
        }

        // two compressed copies in Photos
        let c = await photo(), k = id(c)
        await backUp([c])
        if let x = asset(c) { _ = await FreeUp.shared.prepare(x, storePreviews: false); _ = await FreeUp.shared.remove([x]) }
        await active(); await index.linkCopies()
        guard let first = ledger.record(asset: k)?.standIn, let copy = asset(first) else { expect(false, "compressed copy"); return }
        if let p = await StandIn.prepare(copy, name: "HIDE_\(count).JPG", albums: []) { _ = await StandIn.add([p]) }
        await index.linkCopies(); await index.linkCopies()
        let more = index.item(k)?.copies ?? []
        expect(more.count == 1, "a second copy: \(more.count)")
        _ = await hide([k])
        expect(!inPhotos(first) && !more.contains(where: inPhotos) && hidden(k), "both copies leave Photos")
    }

    static func outOfSight() async {
        begin("First picture and widget")
        let a = await photo(), b = await photo(), i = id(a), j = id(b)
        guard let x = index.item(i)?.asset, let y = index.item(j)?.asset else { return }
        func tile(_ a: Asset) -> LaunchSnapshot.Tile { .init(asset: a, month: "2017-07-01", token: nil, local: nil, picture: nil) }
        LaunchSnapshot(user: "test", months: [.init(key: "2017-07-01", count: 2)], tiles: [tile(x), tile(y)]).save(pictures: [:], edge: 100)
        for _ in 0..<50 where LaunchSnapshot.load(user: "test") == nil { try? await Task.sleep(for: .milliseconds(100)) }
        expect(LaunchSnapshot.load(user: "test")?.tiles.count == 2, "both in the first picture")
        var old: WidgetSnapshot?
        if let dir = WidgetSnapshot.folder {
            old = WidgetSnapshot.load()
            var w = WidgetSnapshot()
            for id in [i, j] {
                w.photos.append(.init(id: id, title: "", subtitle: "", file: "\(id)-t.jpg", memory: false))
                w.memories.append(.init(id: "m\(id)", title: "", subtitle: "", file: "\(id)-m.jpg", memory: true))
            }
            w.save()
            for f in w.photos + w.memories { try? Data("x".utf8).write(to: dir.appendingPathComponent(f.file)) }
        }
        // declined: hidden all the same, and at once
        decline()
        _ = await hide([i])
        answer = "Delete"; write()
        for _ in 0..<30 where LaunchSnapshot.load(user: "test")?.tiles.count == 2 { try? await Task.sleep(for: .milliseconds(100)) }
        expect(LaunchSnapshot.load(user: "test")?.tiles.map(\.asset.id) == [j], "off the first picture")
        LaunchSnapshot.remove()
        if let dir = WidgetSnapshot.folder {
            let w = WidgetSnapshot.load()
            expect(w?.photos.map(\.id) == [j] && w?.memories.map(\.id) == ["m\(j)"], "off the widget, also as the cover of a memory")
            expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("\(i)-t.jpg").path), "its picture is gone")
            (old ?? WidgetSnapshot()).save()
        } else { passed.append("\(step): (no app group here: the widget's file is not checked)") }

        begin("Review of Free Up Space, reinstall with the photo still in Photos")
        await HiddenSync.sync()
        do {
            await reinstall()
            expect(shown(id(a)), "after a reinstall the app knows nothing at first")
            try await list()
            expect(hidden(id(a)) && !shown(id(a)) && inPhotos(a), "hidden again under its iPhone photo")
        } catch { expect(false, "listed: \(error)") }
        _ = await finishPending()
        expect(!inPhotos(a), "and removed when Hidden opens")
    }

    static func missingEdit() async {
        begin("Edit that iOS did not take")
        let a = await photo()
        guard let folder = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id else { return }
        let edited = drime.add("HIDE_E\(count).JPG", picture(count, "edited"), mime: "image/jpeg", in: folder)
        UserDefaults.standard.set([a: edited.key], forKey: "hidden.missingEdits")
        await active(); await PrivateHide.retryEdits()
        let types = asset(a).map { PHAssetResource.assetResources(for: $0).map(\.type) } ?? []
        expect(types.contains(.fullSizePhoto) && types.contains(.photo), "added later, the original is kept")
        expect(UserDefaults.standard.dictionary(forKey: "hidden.missingEdits") == nil, "done once")
    }

    static func deleteAndRecover() async throws {
        begin("Deleted and recovered")
        let a = await photo(), i = id(a)
        _ = await hide([i])
        guard let e = ledger.record(asset: i)?.entryID else { expect(false, "still known"); return }
        try await Actions.delete([i])
        expect(drime.file(e)?.trashed == true, "in Drime's trash")
        drime.change(e) { $0.trashed = false }
        try await list()
        let cloud = HiddenRules.cloudID(e)
        expect(index.item(cloud) != nil && hidden(cloud) && !shown(cloud), "recovered in Drime: still hidden")
    }

    static func twoPhones() async throws {
        begin("Two iPhones")
        guard let folder = drime.files.first(where: { $0.folder && $0.name == "Test iPhone" })?.id else { expect(false, "folder"); return }
        let x = drime.add("OTHER_1.JPG", picture(201), mime: "image/jpeg", in: folder), y = drime.add("OTHER_2.JPG", picture(202), mime: "image/jpeg", in: folder)
        try await list()
        let xi = HiddenRules.cloudID(x.id), yi = HiddenRules.cloudID(y.id)
        expect(shown(xi) && shown(yi), "two photos of the other iPhone")
        await HiddenSync.sync()
        let before = Set(manifest()?.entries ?? [])
        expect(!before.isEmpty, "this iPhone's hidden photos are on the list")
        otherPhone(x.id, hidden: true)
        await HiddenSync.sync(); await index.settled()
        expect(hidden(xi) && !shown(xi), "hidden there: hidden here")
        expect(shown(yi), "the other one is not")
        expect(Set(manifest()?.entries ?? []) == before.union([x.id]), "no photo of this iPhone fell off the list")
        // both at once: neither saw the other's change
        otherPhone(x.id, hidden: false)
        ledger.setHidden(yi, true)
        await HiddenSync.sync(); await index.settled()
        expect(shown(xi) && !hidden(xi), "shown again there: shown here")
        expect(hidden(yi) && manifest()?.entries.contains(y.id) == true, "hidden here at the same time: kept")
        expect(lists.count == 1, "one list file again: \(lists.count)")
        // a list that was written before this iPhone's last change does not undo it
        _ = await PrivateHide.unhide([yi])
        otherPhone(y.id, hidden: true, at: Date().timeIntervalSince1970 - 3600)
        await HiddenSync.sync(); await index.settled()
        expect(shown(yi), "an older change of the other iPhone does not count")
    }

    /// The backup goes to another folder, sorted by month: old and new files are in the library, also after a reinstall
    static func otherFolder() async throws {
        begin("Another backup folder")
        let place = BackupPlace.shared
        let a = await photo()
        await backUp([a])
        guard let old = ledger.record(local: a)?.entryID else { expect(false, "backed up"); return }
        let top = drime.add("My Photos", Data(), mime: "", in: nil, folder: true), mine = drime.add("Phone", Data(), mime: "", in: top.id, folder: true)
        let month = drime.add("07", Data(), mime: "", in: drime.add("2016", Data(), mime: "", in: mine.id, folder: true).id, folder: true)
        let there = drime.add("ELSEWHERE.JPG", picture(301), mime: "image/jpeg", in: month.id)
        place.choose(.folder(BackupLocation(id: mine.id, path: "My Photos/Phone")), sorted: true)
        try await list()
        expect(ledger.cloud[there.id]?.folder == "My Photos/Phone/2016/07", "photos in it belong to the library: \(ledger.cloud[there.id]?.folder ?? "-")")
        expect(ledger.cloud[old] != nil, "those in the old folder still do")
        let b = await photo()
        await backUp([b])
        let e = ledger.record(local: b).flatMap { drime.file($0.entryID) }
        let m = e?.parent.flatMap { drime.file($0) }, y = m?.parent.flatMap { drime.file($0) }
        expect(y?.parent == mine.id && [y?.name ?? "", m?.name ?? ""] == LocationRules.month(asset(b)?.creationDate ?? .distantPast), "a new one goes to its month")
        expect(drime.files.filter { LocationFile.matches($0.name) && !$0.trashed }.count == 1, "one list of folders in Drime")

        drime.change(mine.id) { $0.name = "Renamed" }
        DrimeLayout.shared.placeChanged()
        try await list()
        expect(place.chosen?.path == "My Photos/Renamed", "renamed in Drime: the same folder")

        place.forget()
        await reinstall()
        try await list()
        expect(place.chosen == nil && [old, there.id, e?.id ?? 0].allSatisfy { ledger.cloud[$0] != nil }, "after a reinstall all of them are found")

        place.choose(.folder(BackupLocation(id: mine.id, path: "My Photos/Renamed")))
        drime.change(top.id) { $0.trashed = true }
        DrimeLayout.shared.placeChanged()
        try await list()
        expect(DrimeLayout.shared.missing && ledger.cloud[old] != nil, "deleted in Drime: noticed, the rest stays")
        let c = await photo(), n = drime.files.filter { $0.type == "image" }.count
        _ = await BackupEngine.shared.backUpNow([c])
        expect(ledger.record(local: c) == nil && drime.files.filter { $0.type == "image" }.count == n, "and nothing goes anywhere else")

        begin("Backup folder in another workspace")
        let team = drime.add("Team Photos", Data(), mime: "", in: nil, folder: true, workspace: 7)
        let theirs = drime.add("THEIRS.JPG", picture(302), mime: "image/jpeg", in: team.id, workspace: 7)
        place.sort(.month)
        place.choose(.folder(BackupLocation(id: team.id, path: "Team Photos", workspace: 7, workspaceName: "Family")))
        try await list()
        expect(ledger.cloud[theirs.id]?.folder == "Family/Team Photos" && ledger.cloud[old] != nil, "both workspaces are in the library")
        await backUp([c])
        let f = ledger.record(local: c).flatMap { drime.file($0.entryID) }, dir = f?.parent.flatMap { drime.file($0) }
        expect(f?.workspace == 7 && dir?.workspace == 7 && dir?.name.count == 2, "file and month folders are made in it")
        if let f {
            expect(try await DrimeAPI.shared.existing(sha256: f.sha)?.id == f.id, "found there by its content")
            drime.change(f.id) { $0.trashed = true }
            expect(try await DrimeAPI.shared.trashedMedia().contains { $0.id == f.id }, "and in its trash, so nothing is freed")
            drime.change(f.id) { $0.trashed = false }
        }
        place.choose(.device("Test iPhone")); place.sort(.album)
        try await list()
        expect(f.map { ledger.cloud[$0.id] != nil } == true, "back to the first folder: still in the library")
    }

    static func afterReinstall() async throws {
        begin("Reinstall")
        await HiddenSync.sync()
        let all = manifest()?.entries ?? []
        expect(all.count >= 8, "hidden photos so far: \(all.count)")
        func check(_ what: String) {
            let seen = all.filter { e in index.items.values.contains { !$0.asset.isHidden && ($0.entryID == e || $0.asset.id == HiddenRules.cloudID(e)) } }
            expect(seen.isEmpty, "\(what): \(seen.count) of \(all.count) shown")
            expect(index.hiddenIDs.count > 0, "\(what): in Hidden")
        }
        await reinstall()
        drime.refuse = "download"   // the library can be listed, but not the hidden list
        do { try await list(); expect(false, "the listing has to wait for the hidden list") } catch { expect(ledger.cloud.isEmpty, "nothing shown before the hidden list was read") }
        drime.refuse = nil
        try await list()
        check("first listing")

        begin("List of version 2.0.11")
        var v1 = HiddenManifest(); v1.version = 1; v1.entries = all; v1.marks = nil
        for f in lists { drime.purge(f.id) }
        var older = v1; older.entries = Array(all.prefix(1))
        writeList(older, at: Date().timeIntervalSince1970 - 100)   // every change left another copy
        writeList(v1, at: Date().timeIntervalSince1970 - 50)
        await reinstall()
        try await list()
        check("first listing")
        expect(lists.count == 1 && manifest()?.marks?.count == manifest()?.entries.count, "one list, with the time of each change")
        expect(Set(manifest()?.entries ?? []).isSuperset(of: all), "nothing fell off")

        begin("List that can't be read")
        for f in lists { drime.purge(f.id) }
        let bad = drime.add(HiddenListFile.name, Data("{\"version\":2,\"ent".utf8), mime: "application/json", in: camera())
        await HiddenSync.sync()
        expect(drime.file(bad.id)?.trashed == false, "left where it is")
        expect(Set(lists.compactMap { HiddenManifest.read($0.data) }.last?.entries ?? []).isSuperset(of: all), "a new one beside it")
        // the same after a reinstall: said, and what is hidden from now on is kept in a list of its own
        for f in lists where f.id != bad.id { drime.purge(f.id) }
        await reinstall()
        try await list()
        expect(HiddenSync.unreadable, "said in Hidden")
        guard let e = all.first(where: { index.item(HiddenRules.cloudID($0)) != nil }) else { expect(false, "a photo in Drime"); return }
        _ = await hide([HiddenRules.cloudID(e)])
        await HiddenSync.sync()
        expect(drime.file(bad.id)?.trashed == false && manifest()?.entries == [e], "a list of its own beside it")
        expect(!HiddenSync.unreadable, "and no longer said")
    }
}
#endif
