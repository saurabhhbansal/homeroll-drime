import Foundation
import WidgetKit

/// What the app is doing right now in the background, in one line: under "Library" in place of the item count, in the
/// Live Activity and on the status widget. Read from the jobs themselves, so it can't disagree with them.
@MainActor
enum WorkStatus {
    struct Line: Equatable {
        enum Kind: Int { case restoring, hiding, uploading, freeing, albums, sending, checking, previews, analysis }
        var kind: Kind
        var title: String
        var symbol: String
        /// Where others can read it (Lock Screen, widget): not that photos are being hidden
        var lockTitle: String?
        var detail = ""
        var fraction: Double?
        /// Somebody is waiting for it: also shown in place of the dates while scrolling
        var important: Bool { kind.rawValue <= Kind.freeing.rawValue }
        /// What may go on after the app has been left, with a Live Activity
        var long: Bool { kind == .restoring || kind == .hiding || kind == .uploading || kind == .albums }
    }

    static var current: Line? {
        let b = BackupEngine.shared, hide = PrivateHide.Progress.shared, sync = OfflineSync.shared, vision = VisionIndexer.shared
        let restore = RestoreOriginals.shared
        if restore.running, restore.left > 0 {
            let bytes = restore.state.doneBytes + restore.leftBytes
            return Line(kind: .restoring, title: restore.left == 1 ? String(localized: "Restoring 1 Original …") : String(localized: "Restoring \(restore.left) Originals …"), symbol: "arrow.down.circle",
                        detail: String(localized: "\(restore.state.done.formatted()) of \((restore.state.done + restore.left).formatted()) done"),
                        fraction: bytes > 0 ? Double(restore.state.doneBytes) / Double(bytes) : 0)
        }
        if hide.running {
            let left = max(1, hide.total - hide.done), first = hide.now.first
            // the last few: what is being done with them says more than a number that stands still
            let detail = first.map { d in d.part.map { String(localized: "\(d.text): \($0.formatted(.percent.precision(.fractionLength(0))))") } ?? d.text }
            return Line(kind: .hiding, title: left == 1 ? String(localized: "Moving 1 Hidden Item …")
                            : hide.last ? String(localized: "\(left) Hidden Photos Take Longer …") : String(localized: "Moving \(left) Hidden Photos …"), symbol: "arrow.up.circle",
                        lockTitle: left == 1 ? String(localized: "Moving 1 Item to Drime …") : String(localized: "Moving \(left) Photos to Drime …"),
                        detail: detail ?? String(localized: "\(hide.done.formatted()) of \(hide.total.formatted()) done"), fraction: hide.fraction)
        }
        if b.phase == .uploading, b.total > 0 {
            let part = b.uploading.values.reduce(0, +), left = b.total - b.finished
            return Line(kind: .uploading, title: String(localized: "\(left) Objekte werden gesichert …"), symbol: "arrow.up.circle",
                        detail: String(localized: "\(b.finished.formatted()) of \(b.total.formatted()) done"),
                        fraction: min(1, (Double(b.finished) + part) / Double(b.total)))
        }
        if FreeUp.shared.removing || FreeUp.shared.phase == .checking {
            return Line(kind: .freeing, title: String(localized: "Freeing Up Space …"), symbol: "externaldrive.badge.checkmark")
        }
        if let p = AlbumSync.shared.progress, p.total > 0 {
            let left = max(1, p.total - p.done)
            return Line(kind: .albums, title: left == 1 ? String(localized: "Syncing 1 Shared Photo …") : String(localized: "Syncing \(left) Shared Photos …"), symbol: "arrow.up.circle",
                        detail: String(localized: "\(p.done.formatted()) of \(p.total.formatted()) done"), fraction: Double(p.done) / Double(p.total))
        }
        if b.background > 0 || ShareInboxSender.shared.sending {
            let title = b.background > 0 ? String(localized: "\(b.background) Uploads in the Background …") : String(localized: "Sending Shared Items …")
            return Line(kind: .sending, title: title, symbol: "arrow.up.circle")
        }
        if b.phase == .scanning { return Line(kind: .checking, title: String(localized: "Checking for New Photos …"), symbol: "magnifyingglass") }
        if sync.running, !sync.yielding, !sync.lowSpace {
            let left = max(0, sync.total - sync.thumbs)
            return Line(kind: .previews, title: left > 0 ? String(localized: "Downloading \(left) Previews …") : String(localized: "Downloading Previews …"), symbol: "arrow.down.circle")
        }
        if OptimizeStorage.shared.preparing { return Line(kind: .checking, title: String(localized: "Verifying in Drime …"), symbol: "checkmark.icloud") }
        if vision.running {
            if let p = vision.faceProgress, p.total > p.done { return Line(kind: .analysis, title: String(localized: "Finding People in \(p.total - p.done) Photos …"), symbol: "person.crop.circle") }
            if vision.total > vision.analyzed { return Line(kind: .analysis, title: String(localized: "Analyzing \(vision.total - vision.analyzed) Photos …"), symbol: "sparkle.magnifyingglass") }
        }
        return nil
    }

    // MARK: Status widget

    static func glance() -> BackupGlance {
        let b = BackupEngine.shared, left = b.pending
        var g = BackupGlance(left: left, lastRun: b.lastRun, saved: Ledger.shared.records.count)
        if !b.connected || !b.enabled {
            g.state = .off; g.title = String(localized: "Backup Is Off")
            g.detail = b.connected ? "" : String(localized: "Connect Drime in the app")
        } else if b.paused { g.state = .paused; g.title = String(localized: "Backup Paused") }
        else if case .failed(let why) = b.phase { g.state = .problem; g.title = String(localized: "Backup Stopped"); g.detail = why }
        else if let l = current, l.kind == .restoring || l.kind == .hiding || l.kind == .uploading { g.state = .working; g.title = l.lockTitle ?? l.title }
        else if let n = left, n > 0 {
            g.state = .waiting; g.title = String(localized: "\(n) to Back Up")
            g.detail = b.background > 0 ? String(localized: "iOS is sending them") : b.waitingForPower ? String(localized: "Waiting for the charger")
                : b.blocked ? String(localized: "Waiting for Wi-Fi") : String(localized: "Open the app to continue")
        } else { g.state = .upToDate; g.title = String(localized: "Up to Date") }
        return g
    }

    private static var shown: BackupGlance?
    private static var last = Date.distantPast
    private static let writer = DispatchQueue(label: "backup.glance", qos: .utility)
    /// Writes it for the widget. iOS counts reloads: only when something else is to be seen, while working not often.
    static func publish() {
        var g = glance()
        guard g != shown else { return }
        if g.state == .working, shown?.state == .working, Date().timeIntervalSince(last) < 300 { return }
        g.detail = String(g.detail.prefix(120))
        shown = g; last = Date()
        // not on the main thread: the folder belongs to another process, and so do the widgets
        writer.async { [g] in
            g.save()
            WidgetCenter.shared.reloadTimelines(ofKind: "backup")
        }
    }
}
