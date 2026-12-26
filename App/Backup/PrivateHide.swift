import AVFoundation
import Foundation
import Photos
import CoreLocation
import ImageIO
import UIKit
import UniformTypeIdentifiers

/// Hiding belongs to this app, not to Apple's Photos.
///
/// Apple's Hidden album is locked behind Face ID and other apps can no longer read what is in it, so a photo hidden
/// there would vanish from this app too. Instead a hidden photo leaves the Photos library: it is backed up first
/// (if it was not yet), Drime proves it holds the same bytes, its previews stay in the app, and only then is it
/// removed from Photos (iOS asks; "Recently Deleted" keeps it 30 days). From then on it is a Drime item with the
/// app's own hidden flag, shown only in the app's Hidden album (behind Face ID). No compressed copy is put back.
/// That goes for every kind of photo: of a burst, a RAW + JPEG or an edited photo Drime first gets all files (`PhotoParts`).
/// Unhiding makes it a photo like any other: the Optimize setting decides whether its original goes back onto the
/// iPhone (with all its files) or stays in Drime with a compressed copy in Photos. Nothing of having been hidden is left,
/// so it can be hidden and shown again any number of times. The hidden list is also kept in Drime (`HiddenSync`), so a
/// reinstall finds it hidden again.
///
/// Nothing is removed that is not proven in Drime: an item that cannot be backed up or proven now is hidden in this
/// app right away and stays in Photos until a later try (`finishPending`) succeeds.
///
/// Many photos take a while (each is proven on its own), so they leave Photos in parts of `batch`: iOS asks
/// once per part, and whatever was removed or proven by then is done, also when the app is closed. It goes on by itself
/// the next time the app is in front (`resume`), except after "Don't Allow".
@MainActor
enum PrivateHide {
    /// Hidden here, on the way out of Photos: what the Hidden album and the library say about it.
    @MainActor @Observable
    final class Progress {
        static let shared = Progress()
        fileprivate(set) var done = 0
        fileprivate(set) var total = 0
        /// Photos are on their way, and it is worth saying: many, or it takes longer than a moment, or somebody asked
        fileprivate(set) var running = false
        /// "Try Again" was tapped: something has to be seen from the first moment
        fileprivate(set) var asked = false
        /// Hidden here but still in Photos, after the last try
        fileprivate(set) var waiting = 0
        /// The others have left; these are the ones that take longer
        fileprivate(set) var last = false
        /// One that is being worked on: what is done with it, and how far that is
        struct Doing: Equatable, Identifiable { var id: String; var text: String; var part: Double? }
        /// The last few of them, once no more are left
        fileprivate(set) var now: [Doing] = []
        /// Of everything, with what is done of those being worked on. Never goes back.
        fileprivate(set) var fraction = 0.0
        /// How the last run that could be seen ended
        fileprivate(set) var result: (report: Report, at: Date)?
        fileprivate func start(_ n: Int) { done = 0; total = n; fraction = 0; result = nil; if n >= PrivateHide.large || asked { show() } }
        fileprivate func show() { guard total > 0, !running else { return }; running = true; BackupEngine.shared.keepAwake() }
        fileprivate func ask() { asked = true; result = nil; show() }
        fileprivate func answered(_ r: Report) { asked = false; if result == nil { result = (r, Date()) } }
        fileprivate func end(_ r: Report) {
            if running { result = (r, Date()) }
            done = 0; total = 0; last = false; now = []; fraction = 0; running = false
            BackupEngine.shared.keepAwake()
        }
        /// What `HideWatch` sees. Sets only what has changed: the page is drawn again each time.
        fileprivate func look() {
            let sending = BackupEngine.shared.uploading, work = HideWatch.shared.working
            func part(_ w: (id: String, step: HideTrouble, part: Double?)) -> Double? { w.step == .upload ? sending[w.id] : w.part }
            let f = min(0.99, (Double(done) + work.reduce(0) { $0 + $1.step.share(part($1) ?? 0) }) / Double(max(total, 1)))
            if f > fraction { fraction = f }
            let few = total - done > 3 ? [] : work.prefix(3).map { w in
                Doing(id: PhotoIndex.shared.id(forLocal: w.id) ?? w.id, text: w.step.doing, part: part(w).map { ($0 * 100).rounded() / 100 })
            }
            if few != now { now = few }
        }
    }
    struct Report {
        var removed = 0, waiting = 0
        var restored = 0, notRestored = 0
        /// Back in Photos, but iOS did not take the edit yet (`retryEdits`)
        var unedited = 0
        /// "Don't Allow": not asked again before somebody opens Hidden
        var declined = false
        /// Ready to leave Photos, but the app was not in front, where iOS can ask
        var postponed = false
        /// Of those: proven in Drime, only iOS' question is missing
        var ready = 0
        /// Drime can't be reached: the rest would fail, too
        var stopped = false
    }

    // MARK: Hide

    /// `flagged`: called once the photos are hidden in the app, with how many now have to leave Photos.
    static func hide(_ ids: [String], flagged: (Int) -> Void = { _ in }) async -> Report {
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.ownItem($0) }
        // hidden in this app at once, whatever happens to the Photos copy below
        let gone = Set(items.map(\.asset.id)).union(burstMates(of: items))
        Ledger.shared.together { for id in gone { Ledger.shared.setHidden(id, true) } }
        LaunchSnapshot.forget(gone)
        WidgetFeeder.remove(gone)
        index.rebuild()
        flagged(items.filter(inPhotos).count)
        if items.count >= large { HiddenSync.changed() }   // the list in Drime must not wait for all of them
        let report = await finish(items)
        HiddenSync.changed()
        index.rebuild()
        await index.settled()
        return report
    }

    /// Items hidden here that are still in Photos (not provable at the time, or hidden in Apple's Photos while it
    /// was unlocked): tries again. Called when the Hidden album opens.
    /// Goes on when the page is left: only ending the app stops it. One that is running already is enough.
    /// `auto`: nobody asked for it. Photos that could not leave a moment ago are left alone then (`retryAfter`).
    @discardableResult
    static func finishPending(auto: Bool = false) async -> Report {
        guard !RestoreOriginals.shared.active else { return Report() }   // photos are on their way back into Photos
        if !auto { Progress.shared.ask() }
        var answer = Report()
        defer { if !auto { Progress.shared.answered(answer) } }
        while let now = run {
            let everything = !runIsAuto, r = await now.value
            // the one that was running left out those that could not leave a while ago: that is what "Try Again" is for
            if auto || everything { answer = r; return r }
        }
        if auto, finishing { return Report() }
        let t = Task {
            defer { run = nil }
            // (a hide is on its way: what it leaves behind is tried after it)
            while finishing, !Task.isCancelled { try? await Task.sleep(for: .milliseconds(200)) }
            return await finishAllPending(auto)
        }
        run = t; runIsAuto = auto
        answer = await t.value
        return answer
    }
    private static var run: Task<Report, Never>?, runIsAuto = false
    /// iOS ends the time it gave at night
    static func stop() { run?.cancel() }

    /// The app is in front (or iOS gives it time at night): what an earlier run did not get to. Large numbers need more
    /// time than somebody keeps the app open. Not after "Don't Allow", and not over and over for photos that can't leave.
    /// `tell`: many are about to leave, how many.
    static func resume(tell: @escaping (Int) -> Void = { _ in }) async {
        let net = Connectivity.shared, d = UserDefaults.standard
        // right after a start the library is still being read
        for _ in 0..<120 where !PhotoIndex.shared.ready || !net.checked { try? await Task.sleep(for: .milliseconds(500)); if Task.isCancelled { return } }
        guard !RestoreOriginals.shared.active, DrimeAPI.shared.isConnected, PhotoIndex.shared.ready, !finishing, run == nil, net.checked, !net.serverOffline,
              net.onWiFi && !net.expensive && !net.constrained || (!BackupEngine.shared.wifiOnly && !net.constrained),
              d.object(forKey: "hidden.unfinished") as? Bool ?? true,   // unknown: from a version that did not go on
              postponed || lastRun.map({ Date().timeIntervalSince($0) > 600 }) ?? true else { return }
        await PhotoIndex.shared.settled()
        let n = due(pending, auto: true).count
        if n >= large, UIApplication.shared.applicationState == .active { tell(n) }
        await finishPending(auto: true)
    }
    static var lastRun: Date?
    private static var postponed = false

    /// (Not those Restore Originals put into Apple's Hidden album: there they are meant to be.)
    private static var pending: [CatalogItem] {
        PhotoIndex.shared.hiddenIDs.compactMap { PhotoIndex.shared.item($0) }.filter { inPhotos($0) && !($0.isLocal && RestoreOriginals.shared.concealed($0.entryID)) }
    }
    private static func inPhotos(_ it: CatalogItem) -> Bool { it.isLocal || it.standIn != nil }
    private static func due(_ list: [CatalogItem], auto: Bool) -> [CatalogItem] {
        guard auto, let tried = UserDefaults.standard.object(forKey: "hidden.slowAt") as? Date, Date().timeIntervalSince(tried) < retryAfter else { return list }
        return list.filter { !slow.contains(key($0)) }
    }
    /// Photos that could not leave are tried again by themselves after this time, and whenever somebody taps Try Again.
    static var retryAfter: TimeInterval = 6 * 3600
    static func key(_ it: CatalogItem) -> String { it.localID ?? it.asset.id }

    /// Still in Photos, by reason: the most frequent first. For the Hidden album.
    static func leftovers() -> [(reason: String, ids: [String])] {
        Dictionary(grouping: pending) { HideWatch.shared.reason([key($0), $0.asset.id]) }
            .map { ($0.key, $0.value.map(\.asset.id)) }.sorted { ($1.1.count, $0.0) < ($0.1.count, $1.0) }
    }
    /// From this many on the app shows how far it is
    static var large = 20
    /// Photos that leave Photos with one question of iOS
    static var batch = 200
    /// Seconds one photo may take before the others leave without it. It gets more time after them.
    static var quickLimit = 45
    /// Seconds without anything moving after which one that takes longer is left for another time
    static var idleLimit = 300

    private static func finishAllPending(_ auto: Bool) async -> Report {
        let index = PhotoIndex.shared
        await index.settled()
        let pending = Self.pending
        guard !pending.isEmpty else {
            Progress.shared.waiting = 0
            UserDefaults.standard.set(false, forKey: "hidden.unfinished")
            return Report()
        }
        let all = Set(pending.map(\.asset.id)).union(burstMates(of: pending))
        Ledger.shared.together { for id in all { Ledger.shared.setHidden(id, true) } }
        let due = due(pending, auto: auto), rest = pending.count - due.count
        guard !due.isEmpty else { Progress.shared.waiting = rest; return Report(waiting: rest) }
        var report = await finish(due)
        report.waiting += rest; Progress.shared.waiting += rest
        HiddenSync.changed()   // items backed up just now can be listed in Drime's hidden list
        if report.removed > 0 { index.rebuild(); await index.settled() }
        return report
    }

    /// Photos can show several frames of one burst (the ones picked by hand), and other ones later. A burst is hidden, shown
    /// and removed as one: these are the IDs any of its frames has or would have.
    private static func burstMates(of items: [CatalogItem]) -> Set<String> {
        let bursts = Set(photos(items.compactMap(\.localID)).compactMap(\.burstIdentifier))
        return Set(bursts.flatMap(PhotoParts.burst).map { PhotoIndex.shared.id(forLocal: $0.localIdentifier) ?? PhotoIndex.assetID(forLocal: $0.localIdentifier) })
    }

    private static func finish(_ items: [CatalogItem]) async -> Report {
        // (hidden in the app at once; what is in Photos goes into Apple's Hidden album with the restore)
        guard !RestoreOriginals.shared.active else { return Report(waiting: items.filter(inPhotos).count) }
        // one at a time: Hidden opened while a hide is still uploading would ask iOS for the same photos twice
        while finishing { try? await Task.sleep(for: .milliseconds(200)); if Task.isCancelled { return Report(waiting: items.count) } }
        finishing = true
        let time = BackgroundTime.begin("hide"), progress = Progress.shared
        var report = Report()
        defer { finishing = false; lastRun = Date(); progress.end(report); time.end() }
        // The quick ones first: freed already, then proven in Drime already, then those Drime is said to have. What takes
        // longer – to be uploaded, or not provable the last time – comes after them and never keeps them waiting.
        let known = Ledger.shared, many = items.count >= large
        func rank(_ it: CatalogItem) -> Int {
            if slow.contains(key(it)) { return 4 }
            guard it.isLocal else { return 0 }
            let mine = it.localID.flatMap { known.record(local: $0) }
            if mine?.verified == true { return 1 }
            if let mine, mine.size >= FreeUp.large { return 4 }   // comparing takes minutes: not begun twice
            return known.record(asset: it.asset.id) != nil ? 2 : 3
        }
        // (the slow ones in another order each time: a few that never work must not hide the others behind them)
        let ranked = items.filter(inPhotos).shuffled().map { (rank($0), $0) }.sorted { $0.0 < $1.0 }, list = ranked.map(\.1)
        let first = ranked.filter { $0.0 < (many ? 3 : 4) }, quick = first.prefix { $0.0 <= 1 }.count
        var later = ranked.dropFirst(first.count).map(\.1)
        if !list.isEmpty { UserDefaults.standard.set(true, forKey: "hidden.unfinished") }
        progress.start(list.count)
        if list.count >= large { LongWork.shared.begin(list.count) }
        let began = Date(), log = Task { await tellLog() }
        defer { log.cancel() }
        var settled = 0, asked = false, ended = false, trashed: Set<Int64>?
        /// false: no use going on
        func go(_ list: [CatalogItem], patient: Bool) async {
            var at = 0
            while at < list.count {
                // the question for the part before is closing: until then uploads would be handed to iOS
                if asked { _ = await inFront() }
                asked = true
                // those proven before are ready in a moment: more of them with one question
                let size = patient ? batch : max(batch, min(quick - at, batch * 5))
                let part = Array(list[at..<min(list.count, at + size)])
                let base = settled
                let (r, late) = await finish(part, of: items, patient: patient, many: many, trashed: &trashed) { n in progress.done = max(progress.done, min(progress.total, base + n)) }
                at += part.count; settled += part.count - late.count
                later += late
                progress.done = settled
                report.removed += r.removed; report.waiting += r.waiting; report.ready += r.ready
                report.postponed = report.postponed || r.postponed
                if r.declined || r.stopped || Task.isCancelled {
                    report.declined = r.declined; report.stopped = r.stopped
                    report.waiting += list.count - at
                    ended = true
                    return
                }
                if r.removed > 0, at < list.count || !later.isEmpty { PhotoIndex.shared.rebuild() }
            }
        }
        await go(first.map(\.1), patient: false)
        let slower = later; later = []
        if ended { report.waiting += slower.count } else if !slower.isEmpty {
            if !first.isEmpty { progress.last = true; PerfLog.mark("hide: \(first.count) looked at, \(report.removed) removed after \(Int(Date().timeIntervalSince(began))) s, \(slower.count) take longer") }
            // iOS may end the app in the middle of it: then the next start goes on with them at once
            UserDefaults.standard.removeObject(forKey: "hidden.slowAt")
            await go(slower, patient: true)
        }
        if !list.isEmpty {
            postponed = report.postponed || Task.isCancelled
            progress.waiting = report.waiting
            if report.postponed { Notices.hiddenReady(report.ready) }
            UserDefaults.standard.set(report.waiting > 0 && !report.declined, forKey: "hidden.unfinished")
            let mine = list.map(key), still = Set(pending.map(key) + mine)
            slow.formIntersection(still)
            UserDefaults.standard.set(Array(slow), forKey: "hidden.slow")
            if mine.contains(where: slow.contains), !Task.isCancelled { UserDefaults.standard.set(Date(), forKey: "hidden.slowAt") }
            HideWatch.shared.save(still)
            let text = "hide: \(list.count) items, \(report.removed) removed, \(report.waiting) waiting\(report.declined ? ", declined" : "")\(report.stopped ? ", stopped: Drime out of reach" : "")\(report.postponed ? ", postponed" : "")"
            Log.note(text)
            PerfLog.mark(text + " after \(Int(Date().timeIntervalSince(began))) s\(report.waiting > 0 ? " – \(HideWatch.shared.reasons(mine.filter(slow.contains)))" : "")")
        }
        await PhotoParts.tidy()   // shown again while its files were on their way
        return report
    }

    /// While it runs: how far it is, every second, and for the log what is being waited for, every half minute that
    /// nothing was finished. A few items show nothing as long as they are quick; what takes longer may go on after the
    /// app has been left.
    private static func tellLog() async {
        let p = Progress.shared
        var last = -1, seconds = 0
        while !Task.isCancelled {
            if seconds % 30 == 0, p.total > 0 {
                if p.done == last { PerfLog.mark("hide: \(p.done) of \(p.total), waiting for \(HideWatch.shared.doing)") }
                last = p.done
            }
            seconds += 1
            p.look()
            if seconds == 3 { p.show() }
            if seconds % 8 == 0 { LongWork.shared.begin(max(LongWork.enough, p.total)) }   // (does nothing when it runs already)
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// The answer of `work`, or nil once it has taken `total` seconds, or nothing about this photo has moved for `idle` –
    /// also when the work itself does not listen. Seconds in which iOS had stopped the app don't count.
    private static func limited(_ id: String, total: Int? = nil, idle: Int, _ work: @escaping @MainActor () async -> Bool) async -> Bool? {
        let watch = HideWatch.shared
        watch.begin(id)
        let t = Task { await work() }, answer = FirstAnswer()
        let r: Bool? = await withTaskCancellationHandler {
            await withCheckedContinuation { c in
                answer.waiting = c
                Task { let ok = await t.value; answer.give(ok ? true : t.isCancelled ? nil : false) }
                Task {
                    var all = 0, quiet = 0, over = 0, moves = -1, sent: Double?
                    while !answer.given {
                        try? await Task.sleep(for: .seconds(1))
                        let m = watch.moves(id), u = BackupEngine.shared.uploading[id]
                        all += 1; quiet = m == moves && u == sent ? quiet + 1 : 0
                        moves = m; sent = u
                        if t.isCancelled { over += 1; if over > 3 { answer.give(nil) } }
                        else if quiet >= idle || total.map({ all >= $0 }) ?? false { watch.late(id); t.cancel() }
                    }
                }
            }
        } onCancel: { t.cancel() }
        watch.end(id, ok: r == true)
        return r
    }
    @MainActor private final class FirstAnswer {
        var waiting: CheckedContinuation<Bool?, Never>?
        private(set) var given = false
        func give(_ r: Bool?) { guard !given else { return }; given = true; waiting?.resume(returning: r); waiting = nil }
    }

    /// Runs `work` for all of `list`, a few at a time (most of it is waiting for Drime).
    private static func each<T: Sendable>(_ list: [T], atOnce: Int = 5, _ work: @escaping @MainActor (T) async -> Void) async {
        await withTaskGroup(of: Void.self) { g in
            var next = 0
            func start() {
                guard next < list.count, !Task.isCancelled else { return }
                let x = list[next]; next += 1
                g.addTask { await work(x) }
            }
            for _ in 0..<atOnce { start() }
            while await g.next() != nil { start() }
        }
    }

    /// iOS asks only over an app that is in front. true: it is.
    private static func inFront() async -> Bool {
        for _ in 0..<300 where UIApplication.shared.applicationState == .inactive { try? await Task.sleep(for: .milliseconds(200)) }
        return UIApplication.shared.applicationState == .active
    }

    /// What a burst was made of when its files went to Drime
    private struct Whole {
        var others: [PHAsset] = []
        var state: [String: Date?] { Dictionary(uniqueKeysWithValues: others.map { ($0.localIdentifier, $0.modificationDate) }) }
    }

    /// One part. `all`: everything that is being hidden (for further copies of the same photos).
    /// Not `patient`: whatever takes longer is handed back (second result) and the others leave. `many`: so is everything
    /// that has to be uploaded first. `trashed`: what lay in Drime's trash a moment ago.
    private static func finish(_ items: [CatalogItem], of all: [CatalogItem], patient: Bool, many: Bool, trashed before: inout Set<Int64>?,
                               step: @escaping @MainActor (Int) -> Void) async -> (Report, [CatalogItem]) {
        var report = Report()
        let ledger = Ledger.shared, watch = HideWatch.shared
        // a burst is one photo, whichever of its frames were chosen
        var wholes: [String: Whole] = [:], owners: [String: [CatalogItem]] = [:]
        let chosen = Dictionary(items.compactMap { i in i.localID.map { ($0, i) } }, uniquingKeysWith: { a, _ in a })
        for a in photos(items.compactMap(\.localID)) {
            guard let w = PhotoParts.whole(a) else { report.waiting += 1; slow.insert(a.localIdentifier); watch.note(a.localIdentifier, .burst); continue }
            wholes[w.photo.localIdentifier] = Whole(others: w.others)
            if let i = chosen[a.localIdentifier] { owners[w.photo.localIdentifier, default: []].append(i) }
        }
        let local = Array(wholes.keys)
        if local.contains(where: { PhotoIndex.shared.id(forLocal: $0) == nil }) { PhotoIndex.shared.rebuild(); await PhotoIndex.shared.settled() }
        let freed = items.filter { !$0.isLocal && $0.standIn != nil }
        guard !local.isEmpty || !freed.isEmpty else { return (report, []) }
        // what lies in Drime's trash is no backup: it is deleted there after a while (asked again right before the removal)
        if before == nil { before = await inTrash() }
        guard let trashed = before else {
            report.waiting += local.count + freed.count
            report.stopped = true
            return (report, [])
        }
        let count = Count()
        /// How it went; nil: it takes longer
        func settled(_ id: String, _ ok: Bool?, _ mine: [CatalogItem]) async {
            if ok != true, Task.isCancelled { return }   // iOS wants its time back: nothing wrong with this one
            if ok == true { count.proven.insert(id); count.missed = 0 } else { count.missed += 1 }
            for k in Set([id] + mine.map(key)) { if ok == true { slow.remove(k) } else { slow.insert(k) } }
            if ok != true { watch.copy(id, to: mine.map(key)) }
            if ok == nil, !patient { count.late += mine } else { count.done += 1; step(count.done) }
            // several in a row: is it them, or is Drime out of reach?
            if ok != true, count.missed % 5 == 0, await inTrash() == nil { count.stopped = true }
        }
        /// Many in a row that lead nowhere: the rest would only take as long
        func skipped(_ id: String, _ mine: [CatalogItem]) -> Bool {
            guard count.missed >= 10 else { return false }
            if patient { watch.note(id, .held); watch.copy(id, to: mine.map(key)); count.done += 1; step(count.done) } else { count.late += mine }
            return true
        }

        // 1. originals in Photos: in Drime (now, if needed) and proven there with every file, previews kept.
        // Each on its own: one that can't be read or proven now is left for later and holds up nobody.
        var originals: [PHAsset] = []
        let going = photos(local)
        await each(going, atOnce: 6) { a in
            let lid = a.localIdentifier, mine = owners[lid] ?? []
            guard !count.stopped, !skipped(lid, mine) else { return }
            guard BackupEngine.shared.currentVersionBackedUp(a) else { count.send.append(a); return }
            // proven a moment ago (iOS' question was declined, or the app was not in front): not asked about once more
            let sure = fresh[lid].map { Date().timeIntervalSince($0) < 600 } == true ? ledger.record(local: lid)?.proven ?? [] : []
            let listed = Dictionary(sure.map { ($0.entry, $0.sha) }, uniquingKeysWith: { a, _ in a })
            let missing = Flag()
            let ok = await limited(lid, total: patient ? nil : quickLimit, idle: patient ? idleLimit : quickLimit) {
                switch await FreeUp.shared.prove(a, trashed: trashed, listed: listed) {
                case .proven: return await sendParts(a, wholes[lid]?.others ?? [], trashed)
                case .unknown: return false
                case .missing: missing.on = true; return false
                }
            }
            if ok == false, missing.on { count.send.append(a); return }
            if ok == true { fresh[lid] = Date() }
            await settled(lid, ok, mine)
        }
        if many, !patient {
            count.late += count.send.flatMap { owners[$0.localIdentifier] ?? [] }
            count.send = []
        }
        await each(count.send, atOnce: BackupEngine.parallelUploads) { a in
            let lid = a.localIdentifier, engine = BackupEngine.shared, mine = owners[lid] ?? []
            guard !count.stopped, !skipped(lid, mine) else { return }
            let ok = await limited(lid, idle: patient ? idleLimit : quickLimit) {
                var proof = FreeUp.Proof.missing
                watch.now(lid, .upload)
                if !engine.currentVersionBackedUp(a) {
                    guard await engine.backUpNow([lid]).contains(lid) else { return false }
                    proof = await FreeUp.shared.prove(a, trashed: trashed)
                }
                // the file is gone from Drime although it was backed up once, or Drime has it in another form only:
                // upload the original, then prove it
                if proof == .missing {
                    watch.now(lid, .upload)
                    if await engine.backUpAgain(a) { proof = await FreeUp.shared.prove(a, trashed: trashed) }
                }
                guard proof == .proven else { return false }
                return await sendParts(a, wholes[lid]?.others ?? [], trashed)
            }
            if ok == true { fresh[lid] = Date() }
            await settled(lid, ok, mine)
        }
        UserDefaults.standard.set(Array(slow), forKey: "hidden.slow")
        if count.stopped {
            report.waiting = items.count; report.stopped = true
            return (report, [])
        }
        originals = going.filter { count.proven.contains($0.localIdentifier) }
        let lateOnes = Set(count.late.map(key))
        report.waiting += going.count(where: { a in !count.proven.contains(a.localIdentifier) && !(owners[a.localIdentifier] ?? []).contains { lateOnes.contains(key($0)) } })
        // 2. freed items' compressed copies: Drime still holds the original, and the previews move back into the app
        var copies: [(record: BackupRecord, copy: PHAsset)] = []
        let there = Dictionary(photos(freed.compactMap(\.standIn)).map { ($0.localIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        await each(freed, atOnce: 6) { it in
            guard let r = ledger.record(asset: it.asset.id), it.standIn.flatMap({ there[$0] }) != nil else { count.done += 1; step(count.done); return }
            let ok = await limited(it.asset.id, total: patient ? nil : quickLimit, idle: patient ? idleLimit : quickLimit) {
                if let trouble = await FreeUp.originalMissing(r, trashed: trashed) { watch.failed(it.asset.id, trouble); return false }
                watch.now(it.asset.id, .preview)
                guard let trouble = await FreeUp.keepPreviews(it.asset.id) else { return true }
                watch.failed(it.asset.id, trouble)
                return false
            }
            if ok == true { count.held[it.asset.id] = r }
            await settled(it.asset.id, ok, [it])
        }
        let after = Set(count.late.map(key))
        UserDefaults.standard.set(Array(slow), forKey: "hidden.slow")
        for it in freed {
            guard let copy = it.standIn.flatMap({ there[$0] }) else { continue }
            if let r = count.held[it.asset.id] { copies.append((r, copy)) } else if !after.contains(key(it)) { report.waiting += 1 }
        }
        step(items.count - count.late.count)
        guard !originals.isEmpty || !copies.isEmpty else { return (report, count.late) }
        // proven, and that is noted: the next run only asks Drime once more
        guard await inFront() else {
            report.waiting += originals.count + copies.count; report.postponed = true; report.ready = originals.count + copies.count
            return (report, count.late)
        }
        // deleted in Drime while the others were on their way?
        before = await inTrash()
        guard let now = before else {
            report.waiting += originals.count + copies.count; report.stopped = true
            return (report, count.late)
        }
        func held(_ r: BackupRecord?) -> Bool {
            r.map { BackupRules.stillInDrime([$0.entryID, $0.liveEntryID, $0.editedEntryID] + ($0.files ?? []).map(\.entry), trashed: now) } ?? false
        }
        let sure = originals.count + copies.count
        originals.removeAll { !held(ledger.record(local: $0.localIdentifier)) }
        copies.removeAll { !held(ledger.record(local: $0.record.localID)) }
        report.waiting += sure - originals.count - copies.count

        // All this can take minutes: shown again, or edited, meanwhile → it stays.
        let checked = Set(originals.map(\.localIdentifier))
        let names = await Task.detached(priority: .userInitiated) { PhotoIndex.originalNames(Array(checked)) }.value
        originals = photos(Array(checked)).filter { a in
            guard let r = ledger.record(local: a.localIdentifier), ledger.isHidden(r) || a.isHidden else { return false }
            guard BackupEngine.shared.currentVersionBackedUp(a), let was = wholes[a.localIdentifier], let w = PhotoParts.whole(a),
                  w.photo.localIdentifier == a.localIdentifier, Whole(others: w.others).state == was.state else { report.waiting += 1; return false }
            return true
        }
        copies.removeAll { !(ledger.isHidden($0.record) || $0.copy.isHidden) }
        guard !originals.isEmpty || !copies.isEmpty else { return (report, count.late) }

        for (n, a) in originals.enumerated() {
            if n % 8 == 7 { await Task.yield() }   // Photos is asked about each: the screen goes on in between
            guard var r = ledger.record(local: a.localIdentifier) else { continue }
            // noted before the removal: if iOS ends the app right after it, the next start still knows the photo
            // (`HiddenRules.leftUnnoted`); as long as it is in Photos this changes nothing
            r.snapshot = FreeUp.snapshot(a, r)
            r.nameInPhotos = names[a.localIdentifier] ?? PhotoIndex.originalName(a)
            if let b = a.burstIdentifier { r.burstIDs = [r.burstIDs?.first ?? b] + (r.burstIDs?.first ?? b == b ? [] : [b]) }
            ledger.save(r)
            // while it was in Photos, Photos had the say; from here on the app keeps it
            if ledger.extra(r.assetID).favorite != nil { ledger.updateExtra(r.assetID) { $0.favorite = nil } }
        }
        // shown again in that moment
        originals.removeAll { a in !a.isHidden && ledger.record(local: a.localIdentifier).map { !ledger.isHidden($0) } ?? true }
        guard !originals.isEmpty || !copies.isEmpty else { return (report, count.late) }

        // 3. further compressed copies of these photos (left by an earlier run): they go with the original or the first
        // copy, never on their own – whatever could not be proven above keeps them
        let leaving = Set(originals.map(\.localIdentifier) + copies.map(\.record.localID))
        let extra = photos(all.filter { it in
            leaving.contains(it.localID ?? ledger.record(asset: it.asset.id)?.localID ?? "")
        }.flatMap(\.copies)).filter { ledger.isStandIn($0.localIdentifier) }
        let frames = originals.flatMap { wholes[$0.localIdentifier]?.others ?? [] }
        // other iPhones must not take the frames and the RAW for photos of their own
        if originals.contains(where: { ledger.record(local: $0.localIdentifier)?.files != nil }) { HiddenSync.changed() }
        // one prompt from iOS for all of them
        do {
            try await FreeUp.deleteFromLibrary(originals + frames + copies.map(\.copy) + extra)
        } catch {
            report.waiting += originals.count + copies.count   // "Don't Allow": hidden here, still in Photos
            report.declined = true
            return (report, count.late)
        }
        ledger.together {
            for a in originals {
                guard var r = ledger.record(local: a.localIdentifier) else { continue }
                r.freed = true
                r.standIn = nil; r.standInSize = nil
                // frames that Photos showed as photos of their own were backed up, too: part of this one now
                for f in wholes[a.localIdentifier]?.others ?? [] {
                    let own = ledger.record(local: f.localIdentifier), id = own?.assetID ?? PhotoIndex.assetID(forLocal: f.localIdentifier)
                    if id != r.assetID, ledger.extras[id] != nil { ledger.updateExtra(id) { $0 = ItemExtra() } }
                    guard let own else { continue }
                    r.alternates = Array(Set((r.alternates ?? []) + own.entries).subtracting([r.entryID])).sorted()
                    OfflineStore.shared.remove(own.assetID)
                    ledger.remove(local: own.localID)
                }
                ledger.save(r)
                report.removed += 1
            }
            for (old, _) in copies {
                guard var r = ledger.record(local: old.localID) else { continue }
                r.standIn = nil; r.standInSize = nil
                ledger.save(r)
                report.removed += 1
            }
        }
        return (report, count.late)
    }
    private static var finishing = false
    @MainActor private final class Count {
        var done = 0, missed = 0, stopped = false, late: [CatalogItem] = []
        var proven = Set<String>(), send: [PHAsset] = [], held: [String: BackupRecord] = [:]
    }
    @MainActor private final class Flag { var on = false }
    /// When Drime last confirmed a photo, in this run of the app
    private static var fresh: [String: Date] = [:]
    /// Could not be proven the last time: these come last, so they never keep the others waiting (localIdentifiers)
    private static var slow: Set<String> = {
        let d = UserDefaults.standard
        var s = Set(d.stringArray(forKey: "hidden.slow") ?? [])
        // Up to 2.1.0 (5) no preview of a hidden photo could be stored after a restart. Those photos are not slow: they
        // go right after the update, and first.
        if !d.bool(forKey: "hidden.previewsFixed") {
            s.subtract(HideWatch.shared.ids(.preview))
            d.set(Array(s), forKey: "hidden.slow"); d.set(true, forKey: "hidden.previewsFixed")
        }
        return s
    }()

    /// Everything in Drime's trash. nil: Drime can't be reached.
    private static func inTrash() async -> Set<Int64>? {
        (try? await DrimeAPI.within(120) { try await DrimeAPI.shared.trashedMedia(all: true) }).map { Set($0.map(\.id)) }
    }

    /// The files of this photo that the backup leaves out go to Drime. true: Drime has proven to hold every one of them.
    private static func sendParts(_ a: PHAsset, _ others: [PHAsset], _ trashed: Set<Int64>) async -> Bool {
        var bad = Set<Int64>()
        HideWatch.shared.now(a.localIdentifier, .files)
        for _ in 0..<2 {
            do { try await BackupEngine.shared.backUpParts(a, others: others, trashed: trashed.union(bad)) } catch {
                Log.note("hide: not all files in Drime – \(error.localizedDescription)")
                HideWatch.shared.failed(a.localIdentifier, .files)
                return false
            }
            guard let r = Ledger.shared.record(local: a.localIdentifier) else { return false }
            guard r.files != nil else { return true }   // the backup has everything
            guard let missing = await PhotoParts.unproven(r, trashed: trashed) else { HideWatch.shared.failed(a.localIdentifier, .drime); return false }
            if missing.isEmpty { return true }
            bad = missing   // gone from Drime, though it said it has them: sent again
        }
        return false
    }

    private static func photos(_ lids: [String]) -> [PHAsset] {
        guard !lids.isEmpty else { return [] }
        var out: [PHAsset] = []
        let o = PhotoIndex.fetchOptions(hidden: true)
        o.includeAllBurstAssets = true   // Photos may show another frame of the burst by now
        PHAsset.fetchAssets(withLocalIdentifiers: lids, options: o).enumerateObjects { a, _, _ in out.append(a) }
        return out
    }

    /// A copy, frame, clip or edit made from a hidden photo is hidden, too.
    static func inherit(from source: String, to id: String) async {
        guard PhotoIndex.shared.item(source)?.asset.isHidden == true || Ledger.shared.isHidden(source, entries: []) else { return }
        // made a moment ago: the flag first, so the catalog never lists it as a photo of the library
        Ledger.shared.setHidden(id, true)
        PhotoIndex.shared.rebuild()
        await PhotoIndex.shared.settled()
        _ = await hide([id])
    }

    /// Every ID this photo is or was known by.
    static func knownIDs(of it: CatalogItem) -> Set<String> {
        let known = (it.twins.compactMap { Ledger.shared.record(local: $0) } + [Ledger.shared.record(asset: it.asset.id)].compactMap { $0 })
        return HiddenRules.ids(it.asset.id, entries: known.flatMap(\.entries) + it.copyEntries + [it.entryID].compactMap { $0 })
            .union(known.map(\.assetID))
    }

    // MARK: Unhide

    /// The flag goes and the item behaves like any other photo again. Items hidden in Apple's Photos are shown there
    /// again. Originals that left Photos when hidden: where Optimize would free them, the original stays in Drime and
    /// a compressed copy (edits included) goes into Photos now; otherwise the photo goes back onto the iPhone with all
    /// its files. Bursts and RAW + JPEG always do (Optimize leaves them alone). Edited videos and Live Photos hidden by an
    /// earlier version keep the compressed copy (Drime does not have what their edit is made of).
    /// What Drime can't deliver now gets its compressed copy with the next offline sync, as for Free Up Space.
    static func unhide(_ ids: [String]) async -> Report {
        var report = Report()
        let index = PhotoIndex.shared
        let items = ids.compactMap { index.item($0) }
        let mates = burstMates(of: items)
        RestoreOriginals.shared.unhidden(items.flatMap { [$0.entryID].compactMap { $0 } + (Ledger.shared.record(asset: $0.asset.id)?.entries ?? []) })
        Ledger.shared.together {
            for id in mates where Ledger.shared.extra(id).hidden == true { Ledger.shared.setHidden(id, false) }
            for it in items {
                // also under the photo's other IDs (it came back to the iPhone under a new identifier, or was listed as a
                // file in Drime before); only where there is a flag, so the ledger does not fill with rows
                Ledger.shared.setHidden(it.asset.id, false)
                for id in knownIDs(of: it) where Ledger.shared.extra(id).hidden == true { Ledger.shared.setHidden(id, false) }
            }
        }
        // hidden in Apple's Photos (from an earlier version, or by hand while it was unlocked)
        let lids = items.compactMap(\.localID) + items.compactMap(\.standIn) + items.flatMap(\.copies)
        if !lids.isEmpty {
            let assets = PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: true))
            try? await PHPhotoLibrary.shared().performChanges {
                assets.enumerateObjects { a, _, _ in if a.isHidden { PHAssetChangeRequest(for: a).isHidden = false } }
            }
        }
        var copies: Set<String> = []   // record localIDs that get a compressed copy in Photos
        for it in items where !it.isLocal {
            // (asked for twice in a row: it is on its way)
            guard var r = Ledger.shared.record(asset: it.asset.id), r.freed, r.standIn == nil, r.snapshot != nil,
                  returning.insert(r.localID).inserted else { continue }
            defer { returning.remove(r.localID) }
            // it may have been made a favorite, or none, while it was hidden
            r.snapshot?.favorite = it.asset.isFavorite
            Ledger.shared.save(r)
            Ledger.shared.updateExtra(r.assetID) { $0.favorite = nil }
            guard let s = r.snapshot else { continue }
            let types = Set((r.files ?? []).map(\.type))
            let editKeepsCopy = r.editedEntryHash != nil && (s.live || s.isVideo) && !types.contains(PhotoFile.Kind.edit)
            let always = r.frames != nil || types.contains(PhotoFile.Kind.rawPhoto)
            if editKeepsCopy || (!always && OptimizeStorage.shared.wouldFree(taken: s.date, favorite: s.favorite)) {
                copies.insert(r.localID)
            } else if let edited = await putBack(r) {
                report.restored += 1
                if !edited { report.unedited += 1 }
            } else {
                copies.insert(r.localID)
            }
        }
        // never left Photos ("Don't Allow", Drime out of reach): what was noted for the removal goes, too
        for it in items {
            guard it.isLocal, var r = Ledger.shared.record(asset: it.asset.id), !r.freed, r.snapshot != nil || r.nameInPhotos != nil else { continue }
            r.snapshot = nil; r.nameInPhotos = nil
            Ledger.shared.save(r)
        }
        if !finishing { await PhotoParts.tidy() }
        if !copies.isEmpty {
            await StandIn.migrate(limit: copies.count, videos: true, only: copies)
            report.notRestored = copies.filter { Ledger.shared.record(local: $0)?.standIn == nil }.count
        }
        HiddenSync.changed()
        index.rebuild()
        await index.settled()
        return report
    }

    private static var returning: Set<String> = []

    /// "Save to Device": the original of a freed photo, or of one that is in Drime only, into Photos, where it stays.
    /// nil: not possible now, nothing has changed. false: without its edit for the moment.
    /// `unknown`: it never was on this iPhone, so its files know better when and where it was taken.
    /// `conceal` (Restore Originals): into Apple's Hidden album, in the same step in which it is made.
    static func bring(back r: BackupRecord, unknown: Bool, conceal: Bool = false) async -> Bool? {
        guard returning.insert(r.localID).inserted else { return nil }
        defer { returning.remove(r.localID) }
        return await putBack(r, keep: true, unknown: unknown, conceal: conceal)
    }

    /// The photo back into Photos, made from all its files, with date, place, favorite and albums as before; a burst with
    /// all its frames. An edit that Drime only has the result of is applied on top (revertible in Photos). The record then
    /// points at the new Photos item; it keeps its ID, so analysis, people, caption and albums stay.
    /// nil: not put back. false: put back, but iOS did not take the edit; it is tried again (`retryEdits`).
    /// `keep` (Save to Device): Free Up Space leaves it alone for a while. An edited video or Live Photo comes back also
    /// where Drime has only the result of the edit; a Live Photo then shows the edited still, and Revert brings the motion back.
    /// `conceal`: a locked Hidden album can't be read, so nothing may be left to do on the photo afterwards. An edit Photos does
    /// not take with the photo becomes a hidden photo of its own beside it.
    private static func putBack(_ r: BackupRecord, keep: Bool = false, unknown: Bool = false, conceal: Bool = false) async -> Bool? {
        guard let s = r.snapshot else { return nil }
        let wasHidden = Ledger.shared.isHidden(r)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func sha(_ e: Int64?) -> String? { r.proven?.first { $0.entry == e }?.sha ?? (e == r.entryID && r.alternateOnly != true ? r.sha256 : nil) }
        let name = r.nameInPhotos.flatMap { $0.isEmpty ? nil : $0 } ?? r.name
        let files = r.files ?? []

        // everything from Drime first: nothing is made of half a photo
        guard case .file(let main) = await PhotoParts.fetch(r.entryHash, sha: sha(r.entryID), name: name, in: dir, size: keep ? r.size : nil) else { return nil }
        var photo = PhotoParts.Made(files: [(s.isVideo ? PhotoFile.Kind.video : PhotoFile.Kind.photo, main, name)],
                                    about: PhotoFrame(date: s.date, latitude: s.latitude, longitude: s.longitude, favorite: s.favorite, albums: s.albums))
        if unknown {
            photo.placeInFile = true
            photo.dateInFile = await hasDate(main, video: s.isVideo) || s.date.timeIntervalSince1970 <= 0
        }
        if s.live, let hash = r.liveEntryHash {
            let n = (name as NSString).deletingPathExtension + ".MOV"
            guard case .file(let f) = await PhotoParts.fetch(hash, sha: sha(r.liveEntryID), name: n, in: dir) else { return nil }
            photo.files.append((PhotoFile.Kind.motion, f, n))
        } else if s.live { return nil }
        var rendition: URL?
        if let hash = r.editedEntryHash {
            let n = s.isVideo ? "FullSizeRender.mov" : "FullSizeRender." + (Ledger.shared.cloud[r.editedEntryID ?? 0]?.ext ?? "jpg")
            guard case .file(let f) = await PhotoParts.fetch(hash, sha: sha(r.editedEntryID), name: n, in: dir) else { return nil }
            rendition = f
        }
        var made = [photo] + (r.frames ?? []).map { PhotoParts.Made(about: $0) }
        for f in files where f.entry != 0 && made.indices.contains(f.frame) {
            switch await PhotoParts.fetch(f.hash, sha: f.sha, name: f.name, in: dir) {
            case .file(let u): made[f.frame].files.append((f.type, u, f.name))
            case .missing: Log.note("unhide: a file of type \(f.type) is gone from Drime")   // deleted there for good: without it
            case .notNow: return nil
            }
        }
        // how the edit was made, and its result: as it was. Else the result is applied to the photo below.
        if let rendition {
            if made[0].files.contains(where: { $0.type == PhotoFile.Kind.edit }) {
                made[0].files.append((s.isVideo ? PhotoFile.Kind.editedVideo : PhotoFile.Kind.editedPhoto, rendition, rendition.lastPathComponent))
            } else if (s.isVideo || s.live) && !keep { return nil }
            else { made[0].files.removeAll { PhotoFile.edits.contains($0.type) } }
        }
        if let ids = r.burstIDs { await PhotoParts.renew(made, from: ids) }
        if conceal { for n in made.indices { made[n].hidden = true } }
        let numbers = made.indices.filter { n in made[n].files.contains { $0.type == PhotoFile.Kind.photo || $0.type == PhotoFile.Kind.video } }
        // A large video takes minutes to arrive. Hidden (again), back already or deleted meanwhile: it must not appear in Photos.
        // (One that was in Drime only has no record yet.)
        let now = Ledger.shared.record(local: r.localID)
        guard now?.freed ?? r.localID.hasPrefix("drime/"), wasHidden || !Ledger.shared.isHidden(now ?? r) else {
            Log.note("not put back: changed while it was loading"); return nil
        }
        guard numbers.first == 0, let (lids, withEdit) = await PhotoParts.make(numbers.map { made[$0] }, edit: !keep && rendition != nil && (s.isVideo || s.live))
        else { return nil }

        // Photos may need a moment before it lists the new item. Without it here no record would know the photo, and the
        // caller would add a compressed copy beside it.
        var frame = 0, lid = lids[0]
        var found = PhotoParts.photo(lid)
        for _ in 0..<10 where !conceal && (found == nil || (lids.count > 1 && !lids.contains { PhotoParts.photo($0)?.representsBurst == true })) {
            await Task { try? await Task.sleep(for: .milliseconds(300)) }.value   // also when cancelled: it is made already
            found = PhotoParts.photo(lid)
        }
        // Photos chose another frame to stand for the burst: that is the photo it shows
        if lids.count > 1, let n = lids.firstIndex(where: { PhotoParts.photo($0)?.representsBurst == true }), n > 0 {
            frame = numbers[n]; lid = lids[n]; found = PhotoParts.photo(lid)
        }
        var editDone = true
        if let rendition, !withEdit, conceal {
            var second = made[0]
            second.files = [(s.isVideo ? PhotoFile.Kind.video : PhotoFile.Kind.photo, rendition, "IMG_E" + rendition.lastPathComponent)]
            editDone = await PhotoParts.make([second], edit: false) != nil
        } else if let rendition, !withEdit {
            editDone = false
            for attempt in 0..<3 where !editDone {
                if attempt > 0 { try? await Task.sleep(for: .seconds(1)) }
                if let a = photos([lids[0]]).first ?? found { editDone = await applyEdit(rendition, to: a) }
            }
            found = PhotoParts.photo(lid) ?? found
            if !editDone, let hash = r.editedEntryHash {
                Log.note("unhide: edit not applied, tried again later")
                var list = missingEdits; list[lids[0]] = hash; missingEdits = list
            }
        }
        // the same bytes as in Drime: backed up and proven, nothing to upload again
        var back = r.shown(frame)
        back.localID = lid
        if frame > 0, let found, let x = PHAssetResource.assetResources(for: found).first(where: { $0.type == .photo }) { back.size = FreeUp.size(of: [x]) }
        back.freed = false
        back.snapshot = nil
        back.standIn = nil; back.standInSize = nil
        if keep { back.kept = Date().timeIntervalSince1970 }
        if back.files == nil { back.nameInPhotos = nil }
        back.modified = (found?.modificationDate ?? Date()).timeIntervalSince1970
        if back.editedEntryHash != nil { back.editedModified = back.modified }   // the edit in Photos is the one in Drime
        Ledger.shared.remove(local: r.localID)
        Ledger.shared.save(back)
        OfflineStore.shared.remove(r.assetID)   // Photos has the item again: no second copy of its previews
        return editDone
    }

    private static func hasDate(_ file: URL, video: Bool) async -> Bool {
        if video { return (try? await AVURLAsset(url: file).load(.creationDate)) != nil }
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return false }
        return (p[kCGImagePropertyExifDictionary] as? [CFString: Any])?[kCGImagePropertyExifDateTimeOriginal] != nil
            || (p[kCGImagePropertyTIFFDictionary] as? [CFString: Any])?[kCGImagePropertyTIFFDateTime] != nil
    }

    // MARK: Edits iOS did not take

    private static let editsKey = "hidden.missingEdits"
    /// Photos that came back without their edit: localIdentifier → Drime hash of the edited version
    private static var missingEdits: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: editsKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue.isEmpty ? nil : newValue, forKey: editsKey) }
    }
    private static var retrying = false

    /// The app is in front again: the edited versions, which are safe in Drime, go onto their photos. A photo that was
    /// edited again in the meantime keeps that edit.
    static func retryEdits() async {
        guard !retrying, !missingEdits.isEmpty, DrimeAPI.shared.isConnected else { return }
        retrying = true
        defer { retrying = false }
        for (lid, hash) in missingEdits {
            guard let a = photos([lid]).first,
                  !PHAssetResource.assetResources(for: a).contains(where: { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo }) else {
                missingEdits[lid] = nil; continue
            }
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("original-\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: file) }
            guard (try? await DrimeAPI.shared.download(hash, to: file)) != nil, await applyEdit(file, to: a) else { continue }
            missingEdits[lid] = nil
            if var r = Ledger.shared.record(local: lid), r.editedEntryHash == hash, let now = photos([lid]).first {
                r.modified = (now.modificationDate ?? Date()).timeIntervalSince1970   // the edit in Photos is the one in Drime
                r.editedModified = r.modified
                Ledger.shared.save(r)
            }
            ImageCache.shared.bump(PhotoIndex.shared.id(forLocal: lid) ?? lid)
        }
    }

    /// The rendered edit from Drime as the photo's edit in Photos (Photos keeps the original for Revert).
    private static func applyEdit(_ rendition: URL, to a: PHAsset) async -> Bool {
        let opts = PHContentEditingInputRequestOptions()
        opts.isNetworkAccessAllowed = true
        let answer = await PhotosAnswer<PHContentEditingInput>.to(quiet: 90) { w in
            opts.progressHandler = { _, _ in w.moved() }
            let id = a.requestContentEditingInput(with: opts) { input, _ in w.give(input) }
            return { a.cancelContentEditingInputRequest(id) }
        }
        guard let input = answer else { return false }
        let out = PHContentEditingOutput(contentEditingInput: input)
        out.adjustmentData = PHAdjustmentData(formatIdentifier: "org.homeroll.drime.edit", formatVersion: "1",
                                              data: Data("Edit restored from Drime".utf8))
        if a.mediaType == .video {
            // Photos takes QuickTime only; the edited version is one already, unless another app made it
            guard let to = try? out.renderedContentURL(for: .quickTimeMovie) else { return false }
            try? FileManager.default.removeItem(at: to)
            if rendition.pathExtension.lowercased() == "mov" || rendition.pathExtension.isEmpty {
                guard (try? FileManager.default.copyItem(at: rendition, to: to)) != nil else { return false }
            } else {
                guard let s = AVAssetExportSession(asset: AVURLAsset(url: rendition), presetName: AVAssetExportPresetPassthrough),
                      (try? await s.export(to: to, as: .mov)) != nil else { return false }
            }
            return (try? await PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest(for: a).contentEditingOutput = out })) != nil
        }
        // the very file, if Photos takes its format: encoded anew, it would lose a little each time
        let type = CGImageSourceCreateWithURL(rendition as CFURL, nil).flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
        if let type, out.supportedRenderedContentTypes.contains(type), let to = try? out.renderedContentURL(for: type),
           (try? Data(contentsOf: rendition).write(to: to)) != nil,
           (try? await PHPhotoLibrary.shared().performChanges({ PHAssetChangeRequest(for: a).contentEditingOutput = out })) != nil { return true }
        guard let src = CGImageSourceCreateWithURL(rendition as CFURL, nil),
              let dst = CGImageDestinationCreateWithURL(out.renderedContentURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)
        else { return false }
        CGImageDestinationAddImageFromSource(dst, src, 0, [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary)
        guard CGImageDestinationFinalize(dst) else { return false }
        do {
            try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = out }
            return true
        } catch {
            return false
        }
    }

}
