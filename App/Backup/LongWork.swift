import ActivityKit
import BackgroundTasks
import UIKit
import UserNotifications

/// Lets longer work go on after the app has been left.
///
/// iOS decides what runs in the background. What there is, best first:
/// 1. A continued processing task (iOS 26): begun with the app in front, it goes on as long as it makes progress; iOS
///    shows it as a Live Activity, where it can be stopped. A backup of many photos, hiding many, and a check for new
///    photos that is still under way when the app is left (`carryOn`).
/// 2. Uploads handed to iOS (`BackgroundUploader`): sent when it suits the system, also with the app suspended.
/// 3. Wake-ups at times iOS picks (`BackupEngine.registerBackgroundTask`): short ones by day, a long one at night.
/// Where 1 is not to be had (a sideloading tool changed the bundle ID, or iOS is short of resources), the app shows a
/// Live Activity of its own, which says so once iOS has stopped the app. Swiping the app away ends all of it.
@MainActor @Observable
final class LongWork {
    static let shared = LongWork()
    /// Must begin with the bundle ID, which SideStore and AltStore change when they install the app; the permitted
    /// identifiers in Info.plist therefore end in a wildcard.
    nonisolated static let taskID = (Bundle.main.bundleIdentifier ?? "org.homeroll.drime") + ".work"
    /// From this many items on it is worth it
    static let enough = 10

    /// "Continue in Background"
    var enabled = UserDefaults.standard.object(forKey: "backup.continue") as? Bool ?? true {
        didSet { UserDefaults.standard.set(enabled, forKey: "backup.continue"); if !enabled { finish(false) } }
    }
    /// iOS lets the work go on: uploads run as with the app open
    private(set) var granted = false
    /// Did iOS take it the last time? nil: not tried yet
    private(set) var works = UserDefaults.standard.object(forKey: "backup.continueWorks") as? Bool {
        didSet { UserDefaults.standard.set(works, forKey: "backup.continueWorks") }
    }
    private static var registered = false
    @ObservationIgnored private var task: BGContinuedProcessingTask?
    @ObservationIgnored private var activity: Activity<WorkAttributes>?
    /// What iOS is asked to show first, until it has answered
    @ObservationIgnored private var asking: Task<Void, Never>?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var submitted = false
    /// Only a check for new photos or a few uploads so far: not worth a Live Activity of the app's own
    @ObservationIgnored private var quiet = false
    @ObservationIgnored private var began = Date()
    @ObservationIgnored private var before = 0

    /// The app is in front, or iOS lets it work on as if it were.
    static var inFrontOrGranted: Bool { inFront || shared.granted || night }
    static var inFront: Bool { UIApplication.shared.applicationState == .active }
    /// iOS' long run at night (minutes): work goes on as in front, not through the slow background session
    static var night = false

    static func register() {
        // false: not among the permitted identifiers. Submitting it all the same would end the app.
        registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: .main) { t in
            nonisolated(unsafe) let task = t
            MainActor.assumeIsolated { shared.launched(task) }
        }
        if !registered { Log.note("long work: iOS does not know the identifier") }
        // from before iOS ended the app: one that says "Open the app to continue" stays until that happens
        Task { @MainActor in
            for a in Activity<WorkAttributes>.activities where a.id != shared.activity?.id {
                if shared.activity == nil, a.content.state.paused { shared.activity = a } else { await a.end(nil, dismissalPolicy: .immediate) }
            }
            if UIApplication.shared.applicationState == .active { shared.returned() }
        }
    }

    /// Something longer has begun (`items` of it) with the app in front.
    func begin(_ items: Int) {
        guard enabled, items >= Self.enough, UIApplication.shared.applicationState == .active, watch == nil || quiet else { return }
        quiet = false
        ask()
        if watch == nil { watch = Task { await follow() } }
    }

    /// The backup looks for new photos or sends a few, and the app is being left or that takes longer than a moment: without
    /// this it ended after the half minute iOS gives any app. iOS takes such work only before the app is in the background.
    func carryOn() {
        guard enabled, BackupEngine.shared.enabled, BackupEngine.shared.running, task == nil,
              UIApplication.shared.applicationState != .background else { return }
        ask()
        if watch == nil { quiet = true; watch = Task { await follow() } }
    }

    private func ask() {
        guard Self.registered, !submitted, task == nil else { return }
        let line = WorkStatus.current
        let r = BGContinuedProcessingTaskRequest(identifier: Self.taskID, title: line.map { $0.lockTitle ?? $0.title } ?? String(localized: "Backing Up"),
                                                 subtitle: line?.detail ?? "")
        r.strategy = .fail
        do { try BGTaskScheduler.shared.submit(r); submitted = true }
        catch {
            // while the app is being left it may simply have been too late
            if UIApplication.shared.applicationState == .active { works = false }
            Log.note("long work: not taken by iOS (\((error as NSError).code))")
        }
    }

    /// What this follows: long work, and the check for new photos that comes before a backup
    private func goesOn(_ l: WorkStatus.Line) -> Bool {
        l.long || l.kind == .checking && BackupEngine.shared.enabled && BackupEngine.shared.phase == .scanning
    }

    private func launched(_ t: BGTask) {
        submitted = false
        guard let t = t as? BGContinuedProcessingTask, WorkStatus.current != nil || watch != nil else { t.setTaskCompleted(success: true); return }
        task = t; granted = true; works = true; began = Date(); before = BackupEngine.shared.awayTotal
        t.progress.totalUnitCount = 100_000
        // out of time, or "Stop" in the Live Activity
        t.expirationHandler = { Task { @MainActor in LongWork.shared.ended() } }
        endActivity(nil)
        if watch == nil { watch = Task { await follow() } }
    }

    /// Keeps title and progress up to date until nothing is left to do.
    private func follow() async {
        var idle = 0, shown: WorkStatus.Line?, kind: WorkStatus.Line.Kind?
        // (iOS may need a moment to answer)
        for n in 0... {
            guard !Task.isCancelled else { return }
            if let l = WorkStatus.current, goesOn(l) {
                idle = 0
                if let task {
                    let done = Int64((l.fraction ?? 0) * 100_000)
                    // never back within one job: iOS takes that for a task that is stuck
                    // And never still: iOS ends one whose progress stands for a while, with an error in the Live Activity, although
                    // Drime may need two minutes to check a large video. Each job gives up by itself when nothing moves.
                    let was = task.progress.completedUnitCount
                    task.progress.completedUnitCount = min(l.kind != kind || done > was ? done : was + 1, 99_999)
                    if l != shown { task.updateTitle(l.lockTitle ?? l.title, subtitle: l.detail) }
                } else if !quiet, n >= 3, l != shown || activity == nil { show(l) }
                shown = l; kind = l.kind
            } else {
                // between two jobs (a second run, the next part) there is a moment without any
                idle += 1
                // (after a check that found nothing, no longer than that: a bar that stands still looks stuck)
                if idle > (WorkStatus.current == nil || kind == .checking ? 5 : 45) { break }
            }
            WorkStatus.publish()
            try? await Task.sleep(for: .seconds(1))
        }
        finish(true)
    }

    private func finish(_ success: Bool) {
        watch?.cancel(); watch = nil
        if submitted { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskID); submitted = false }
        if let t = task {
            if success { t.progress.completedUnitCount = t.progress.totalUnitCount }
            task = nil; granted = false
            note(.continued)
            t.setTaskCompleted(success: success)
        }
        let left = BackupEngine.shared.pending ?? 0, sending = BackupEngine.shared.background
        endActivity(left > 0 && !success ? nil : WorkAttributes.ContentState(title: String(localized: "Done"), detail: sending > 0 ? String(localized: "iOS is sending \(sending) more.") : "",
                                                       symbol: "checkmark.circle", fraction: 1))
        WorkStatus.publish()
    }

    /// iOS takes the time back. With the app in front everything simply goes on.
    private func ended() {
        guard let t = task else { return }
        Log.note("long work: ended by iOS")
        watch?.cancel(); watch = nil
        task = nil; granted = false
        // iOS closes its Live Activity now. Nothing has failed: what is left goes on later, and that is what it says.
        t.updateTitle(String(localized: "Paused"), subtitle: String(localized: "Goes on when you open the app"))
        if UIApplication.shared.applicationState != .active {
            note(.stopped)
            BackupEngine.shared.cancel(); PrivateHide.stop(); AlbumSync.shared.stop(); RestoreOriginals.shared.stop()
            Notices.remind()
        } else if WorkStatus.current?.long == true {
            watch = Task { await follow() }   // on with the app's own Live Activity
        }
        BackupEngine.shared.schedule()
        WorkStatus.publish()
        t.setTaskCompleted(success: true)
    }

    private func note(_ kind: BackgroundHistory.Kind) {
        guard UIApplication.shared.applicationState != .active else { return }
        BackgroundHistory.shared.add(kind, saved: BackupEngine.shared.awayTotal - before, seconds: Int(Date().timeIntervalSince(began)))
    }

    /// iOS delivered an upload while the app was asleep: the Live Activity left on the Lock Screen says how many are left.
    func arrived() {
        guard watch == nil, let a = activity else { return }
        let left = BackupEngine.shared.pending ?? 0
        if left == 0 { endActivity(WorkAttributes.ContentState(title: String(localized: "Up to Date"), detail: "", symbol: "checkmark.circle", fraction: 1)); return }
        let state = WorkAttributes.ContentState(title: String(localized: "\(left) to Back Up"), detail: String(localized: "Open the app to continue"),
                                                symbol: "pause.circle", fraction: nil, paused: true)
        Task { await a.update(ActivityContent(state: state, staleDate: nil)) }
    }

    /// The seconds iOS gives any app that is left are over (`BackupEngine.start`).
    func outOfTime() {
        guard !granted, let a = activity else { return }
        let left = BackupEngine.shared.pending ?? 0
        watch?.cancel(); watch = nil
        let state = WorkAttributes.ContentState(title: RestoreOriginals.shared.active ? String(localized: "Restore Paused") : left > 0 ? String(localized: "\(left) to Back Up") : String(localized: "Paused"),
                                                detail: String(localized: "Open the app to continue"), symbol: "pause.circle", fraction: nil, paused: true)
        Task { await a.update(ActivityContent(state: state, staleDate: nil)) }
    }

    // MARK: The app's own Live Activity

    private func show(_ l: WorkStatus.Line) {
        let content = ActivityContent(state: WorkAttributes.ContentState(title: l.lockTitle ?? l.title, detail: l.detail, symbol: l.symbol, fraction: l.fraction),
                                      staleDate: Date().addingTimeInterval(90))
        if let activity {
            if activity.activityState == .active || activity.activityState == .stale { Task { await activity.update(content) } }
            return
        }
        guard asking == nil, UIApplication.shared.applicationState == .active else { return }
        // Not on the main thread: iOS answers from another process, which took up to ten seconds in the stress test.
        asking = Task {
            let a = await Task.detached { () -> Activity<WorkAttributes>? in
                guard ActivityAuthorizationInfo().areActivitiesEnabled else { return nil }
                return try? Activity.request(attributes: WorkAttributes(), content: content, pushType: nil)
            }.value
            // over meanwhile (`endActivity`): nobody would take it away again
            if Task.isCancelled { await a?.end(nil, dismissalPolicy: .immediate); return }
            asking = nil; activity = a
        }
    }

    private func endActivity(_ last: WorkAttributes.ContentState?) {
        asking?.cancel(); asking = nil
        guard let a = activity else { return }
        activity = nil
        let inFront = UIApplication.shared.applicationState == .active
        Task {
            await a.end(last.map { ActivityContent(state: $0, staleDate: nil) },
                        dismissalPolicy: last == nil || inFront ? .immediate : .after(Date().addingTimeInterval(600)))
        }
    }

    /// Back in the app: a Live Activity that said "paused" has done its job.
    func returned() {
        if watch == nil { endActivity(nil) }
        BackupEngine.shared.savedAway = 0
        Notices.clear()
    }
}

// MARK: - Notifications

/// Few, and only when there is something to do or something long is finished while the app is closed.
@MainActor
enum Notices {
    private static let key = "backup.notify"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    /// iOS asks the first time.
    static func set(_ on: Bool) async -> Bool {
        let ok = on ? (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false : false
        UserDefaults.standard.set(ok, forKey: key)
        if !ok { clear() }
        return ok
    }

    enum Kind: String, CaseIterable { case done = "work-done", needed = "work-needed", problem = "work-problem", later = "work-later" }

    private static func post(_ kind: Kind, _ title: String, _ body: String, after: TimeInterval? = nil) {
        guard enabled else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.userInfo = ["work": kind.rawValue]
        if kind == .needed { c.sound = .default }
        UNUserNotificationCenter.current().add(UNNotificationRequest(
            identifier: kind.rawValue, content: c, trigger: after.map { UNTimeIntervalNotificationTrigger(timeInterval: $0, repeats: false) }))
    }

    /// Many photos went to Drime with the app closed.
    static func finished(_ n: Int) {
        guard n >= LongWork.enough, UIApplication.shared.applicationState != .active else { return }
        post(.done, String(localized: "Backup Finished"), String(localized: "\(n.formatted()) photos and videos were saved in Drime."))
    }
    /// iOS lets photos leave Photos only while somebody looks.
    static func hiddenReady(_ n: Int) {
        guard n > 0, UIApplication.shared.applicationState != .active else { return }
        post(.needed, String(localized: "\(n.formatted()) Photos Need Your OK"),
             String(localized: "They are safe in Drime. Open the app and tap Delete when iOS asks, so they leave iPhone Photos."))
    }
    static func stopped(_ why: String) {
        let key = "backup.notifiedProblem", last = UserDefaults.standard.object(forKey: key) as? Date ?? .distantPast
        guard UIApplication.shared.applicationState != .active, Date().timeIntervalSince(last) > 24 * 3600 else { return }
        UserDefaults.standard.set(Date(), forKey: key)
        post(.problem, String(localized: "Backup Stopped"), why)
    }
    /// Left with photos still to be sent: iOS wakes an app seldom that is seldom opened, so a word after a while.
    static func remind() {
        let left = BackupEngine.shared.pending ?? 0
        guard BackupEngine.shared.enabled, !BackupEngine.shared.paused, left >= LongWork.enough else {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [Kind.later.rawValue]); return
        }
        post(.later, String(localized: "\(left.formatted()) Photos Are Waiting"),
             String(localized: "Open the app for a moment, so the backup can go on."), after: 2 * 24 * 3600)
    }
    /// The app is open: nothing of it is news any more.
    static func clear() {
        let c = UNUserNotificationCenter.current(), ids = Kind.allCases.map(\.rawValue)
        c.removeDeliveredNotifications(withIdentifiers: ids); c.removePendingNotificationRequests(withIdentifiers: ids)
    }
}

// MARK: - What really ran

/// When iOS let the app work in the background and what came of it, so nobody has to guess whether it does.
@MainActor @Observable
final class BackgroundHistory {
    static let shared = BackgroundHistory()
    enum Kind: String, Codable { case refresh, night, continued, delivered, stopped }
    struct Entry: Codable, Identifiable {
        var id = UUID()
        var date = Date()
        var kind: String
        var saved: Int?
        var seconds: Int?
    }
    private static let key = "backup.history"
    private(set) var entries: [Entry]
    private init() { entries = UserDefaults.standard.data(forKey: Self.key).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? [] }

    func add(_ kind: Kind, saved: Int? = nil, seconds: Int? = nil) {
        // uploads iOS sent arrive one by one
        if kind == .delivered, let e = entries.first, e.kind == kind.rawValue, Date().timeIntervalSince(e.date) < 3600 {
            entries[0].saved = (e.saved ?? 0) + (saved ?? 0)
        } else { entries.insert(Entry(kind: kind.rawValue, saved: saved, seconds: seconds), at: 0) }
        if entries.count > 40 { entries.removeLast(entries.count - 40) }
        if let d = try? JSONEncoder().encode(entries) { UserDefaults.standard.set(d, forKey: Self.key) }
    }
}
