import SwiftUI
import Photos
import UserNotifications

/// "Optimize iPhone Storage", the way a third-party app can do it. iOS lets an app delete photos only after its own
/// confirmation ("Allow … to delete N photos?") while the app is open – it never happens silently. So the slow part
/// runs ahead of time in the background (Drime proves it holds each original, the previews are stored), and once
/// enough is ready the app offers it – a card in the app, a notification, or both. Free Up → a short review →
/// iOS' prompt, once for the whole batch. Later snoozes it.
@MainActor @Observable
final class OptimizeStorage {
    static let shared = OptimizeStorage()

    enum Reminder: String, CaseIterable, Identifiable {
        case inApp, notification, both
        var id: String { rawValue }
        var title: String {
            switch self {
            case .inApp: String(localized: "In the App")
            case .notification: String(localized: "Notification")
            case .both: String(localized: "Both")
            }
        }
    }

    var auto = UserDefaults.standard.bool(forKey: "optimize.auto") {
        didSet {
            UserDefaults.standard.set(auto, forKey: "optimize.auto")
            if auto { Task { await prepare(limit: 100) } } else { clear() }
        }
    }
    var reminder = Reminder(rawValue: UserDefaults.standard.string(forKey: "optimize.reminder") ?? "") ?? .inApp {
        didSet {
            UserDefaults.standard.set(reminder.rawValue, forKey: "optimize.reminder")
            if reminder != .inApp { Task { _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) } }
        }
    }
    /// Offered from this much on (a handful of photos is not worth a prompt).
    var minimumMB = UserDefaults.standard.object(forKey: "optimize.minimumMB") as? Int ?? 500 {
        didSet { UserDefaults.standard.set(minimumMB, forKey: "optimize.minimumMB") }
    }

    /// Proven in Drime, still on the iPhone (localIdentifiers).
    private(set) var ready: [String] = UserDefaults.standard.stringArray(forKey: "optimize.ready") ?? [] {
        didSet { UserDefaults.standard.set(ready, forKey: "optimize.ready") }
    }
    private(set) var readyBytes = Int64(UserDefaults.standard.integer(forKey: "optimize.readyBytes")) {
        didSet { UserDefaults.standard.set(Int(readyBytes), forKey: "optimize.readyBytes") }
    }
    private(set) var snoozedUntil = UserDefaults.standard.object(forKey: "optimize.snoozed") as? Date {
        didSet { UserDefaults.standard.set(snoozedUntil, forKey: "optimize.snoozed") }
    }
    private(set) var preparing = false
    /// The review sheet (from the card or a tapped notification).
    var reviewing = false

    private var days: Int { UserDefaults.standard.object(forKey: "freeup.days") as? Int ?? 30 }
    private var keepFavorites: Bool { UserDefaults.standard.object(forKey: "freeup.keepFavorites") as? Bool ?? true }

    private init() {
        #if DEBUG && targetEnvironment(simulator)
        // Smoke test: a batch to review without a Drime account (nothing is stored, nothing removed)
        if ProcessInfo.processInfo.environment["HR_REVIEW_SAMPLE"] != nil {
            var lids: [String] = []
            PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in lids.append(a.localIdentifier) }
            auto = true; ready = lids; readyBytes = Int64(lids.count) * 3_000_000
        }
        #endif
    }

    /// Would Optimize free this item (original in Drime, compressed copy in Photos)? Used for unhidden items, so
    /// they end up where any other photo of that age would be.
    func wouldFree(taken: Date, favorite: Bool) -> Bool {
        guard auto else { return false }
        if keepFavorites && favorite { return false }
        guard days > 0 else { return true }
        return taken < (Calendar.current.date(byAdding: .day, value: -days, to: Date()) ?? Date())
    }

    var due: Bool {
        auto && !RestoreOriginals.shared.active && !ready.isEmpty && readyBytes >= Int64(minimumMB) * 1_000_000 && (snoozedUntil ?? .distantPast) < Date()
    }
    /// The card in the library.
    var showsCard: Bool { due && reminder != .notification && FreeUp.shared.phase != .checking }

    // MARK: Preparing (background)

    /// Verifies the next candidates in Drime. Their previews are only made when they are removed (`FreeUp.remove`):
    /// until then the originals are here, and previews of thousands of waiting items would take the space to be freed.
    /// `limit` keeps a run short on battery.
    @ObservationIgnored private var failed: Set<String> = []
    func prepare(limit: Int) async {
        guard auto, !preparing, !RestoreOriginals.shared.active, DrimeAPI.shared.token != nil else { return }
        preparing = true
        defer { preparing = false }
        guard let plan = await FreeUp.shared.plan(olderThan: days, keepFavorites: keepFavorites, quiet: true) else { return }
        // drop what no longer qualifies (deleted, edited since, made a favorite …)
        let qualifying = Set(plan.assets.map(\.localIdentifier))
        var list = ready.filter { qualifying.contains($0) && Ledger.shared.record(local: $0)?.verified == true }
        let have = Set(list)
        // those that failed before come last, or they would use up the limit of every run
        let open = plan.assets.filter { !have.contains($0.localIdentifier) }
        let turn = Array((open.filter { !failed.contains($0.localIdentifier) } + open.filter { failed.contains($0.localIdentifier) }).prefix(limit))
        let ok = await FreeUp.shared.proven(turn) { _ in }
        list += ok.map(\.localIdentifier)
        if !Task.isCancelled { failed.formUnion(turn.map(\.localIdentifier)) }
        failed.subtract(ok.map(\.localIdentifier))
        let set = Set(list)
        let assets = plan.assets.filter { set.contains($0.localIdentifier) }
        ready = assets.map(\.localIdentifier)
        readyBytes = await Task.detached(priority: .utility) { assets.reduce(Int64(0)) { $0 + FreeUp.size(of: $1) } }.value
        if due, UIApplication.shared.applicationState != .active { notify() }
    }

    // MARK: Asking

    private func notify() {
        guard reminder != .inApp else { return }
        // once per batch: not again until it grew by half or the snooze ended
        let last = UserDefaults.standard.integer(forKey: "optimize.notifiedBytes")
        guard readyBytes > Int64(last) * 3 / 2 else { return }
        UserDefaults.standard.set(Int(readyBytes), forKey: "optimize.notifiedBytes")
        let c = UNMutableNotificationContent()
        c.title = String(localized: "Free Up \(ByteCountFormatter.string(fromByteCount: readyBytes, countStyle: .file)) on This iPhone")
        c.body = String(localized: "\(ready.count.formatted()) photos and videos are safe in Drime. Their previews stay on the iPhone.")
        c.userInfo = ["optimize": true]
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "optimize-ready", content: c, trigger: nil))
    }

    func later(days: Int) {
        snoozedUntil = Calendar.current.date(byAdding: .day, value: days, to: Date())
        UserDefaults.standard.set(0, forKey: "optimize.notifiedBytes")
    }

    /// Review → iOS' prompt. Everything is checked again right before (still unchanged, still in Drime).
    func freeUp() async {
        reviewing = false
        let ids = ready
        guard !ids.isEmpty else { return }
        var assets: [PHAsset] = []
        let age = days, protectFavorites = keepFavorites
        let cutoff = Calendar.current.date(byAdding: .day, value: -age, to: Date()) ?? Date()
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            guard !protectFavorites || !a.isFavorite, age == 0 || (a.creationDate ?? Date()) <= cutoff else { return }
            // hidden since: Hide removes it without a copy (which would show it in Photos)
            guard BackupEngine.shared.currentVersionBackedUp(a), let r = Ledger.shared.record(local: a.localIdentifier), r.verified,
                  !a.isHidden, !Ledger.shared.isHidden(r), r.alternateOnly != true, !SaveToDevice.isResting(r) else { return }
            assets.append(a)
        }
        let removed = await FreeUp.shared.remove(assets, estimate: readyBytes)
        if removed > 0 {
            // not all of them ("Don't Allow" at a later part): the rest stays ready
            let left = Set(FreeUp.shared.left), still = assets.filter { left.contains($0.localIdentifier) }
            clear()
            if !still.isEmpty {
                ready = still.map(\.localIdentifier)
                readyBytes = await Task.detached(priority: .utility) { still.reduce(Int64(0)) { $0 + FreeUp.size(of: $1) } }.value
            }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["optimize-ready"])
        }
    }

    private func clear() {
        ready = []; readyBytes = 0
        UserDefaults.standard.set(0, forKey: "optimize.notifiedBytes")
    }

    /// Asset IDs for the review grid. Not those hidden since they were checked (they are not freed either).
    var readyIDs: [String] {
        ready.compactMap { PhotoIndex.shared.id(forLocal: $0) }.filter { PhotoIndex.shared.item($0)?.asset.isHidden == false }
    }
}

/// Opens the review when the "ready to free up" notification is tapped.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.userInfo["optimize"] != nil {
            await MainActor.run { OptimizeStorage.shared.reviewing = true }
        } else if let id = response.notification.request.content.userInfo["albumSync"] as? String {
            await MainActor.run { AlbumSync.shared.reviewing = .init(id: id) }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async
        -> UNNotificationPresentationOptions {
        // in the app the card does the asking
        notification.request.content.userInfo["optimize"] != nil ? [] : [.banner, .list]
    }
}

// MARK: - Interface

/// The card above the tab bar: "2.1 GB can be freed".
struct OptimizeCard: View {
    @State private var store = OptimizeStorage.shared

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "externaldrive.badge.checkmark")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(String(localized: "Free Up \(ByteCountFormatter.string(fromByteCount: store.readyBytes, countStyle: .file))"))
                    .font(.system(size: 15, weight: .semibold))
                Text(String(localized: "\(store.ready.count.formatted()) items are safe in Drime"))
                    .font(.system(size: 13)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 4)
            Button(String(localized: "Review")) { store.reviewing = true }
                .buttonStyle(.glassProminent)
                .controlSize(.small)
            Menu {
                Button(String(localized: "Remind Me Tomorrow"), systemImage: "clock") { withAnimation(.snappy) { store.later(days: 1) } }
                Button(String(localized: "Remind Me Next Week"), systemImage: "calendar") { withAnimation(.snappy) { store.later(days: 7) } }
                Button(String(localized: "Turn Off"), systemImage: "xmark.circle") { withAnimation(.snappy) { store.auto = false } }
            } label: {
                Image(systemName: "xmark").font(.system(size: 13, weight: .bold)).foregroundStyle(.secondary)
                    .frame(width: 30, height: 30).contentShape(.circle)
            }
            .accessibilityLabel(String(localized: "Later"))
        }
        .padding(.leading, 16).padding(.trailing, 8).padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 24))
        .padding(.horizontal, 16)
    }
}

/// The review as a sheet (from the card in the library or a tapped notification).
struct OptimizeReview: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            OptimizeReviewPage()
                .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } } }
        }
    }
}

/// What will be removed, then iOS' prompt. Under Storage it is pushed like any other page.
struct OptimizeReviewPage: View {
    @State private var store = OptimizeStorage.shared
    /// Taken once when the page opens: the background check goes on replacing `ready`, and a lazy grid must not
    /// change under its own layout (nor get an ID twice).
    @State private var batch: Batch?
    @Environment(\.dismiss) private var dismiss
    private static let shown = 60

    private struct Batch { let ids: [String]; let count: Int; let bytes: Int64 }

    var body: some View {
        ScrollView {
            if let batch { summary(batch) }
        }
        .safeAreaInset(edge: .bottom) { buttons }
        .navigationTitle(String(localized: "Free Up Space"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard batch == nil else { return }
            var seen = Set<String>(), ids: [String] = []
            for id in store.readyIDs where ids.count < Self.shown && seen.insert(id).inserted { ids.append(id) }
            batch = Batch(ids: ids, count: store.ready.count, bytes: store.readyBytes)
        }
    }

    private func summary(_ batch: Batch) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "externaldrive.badge.checkmark").font(.system(size: 44)).foregroundStyle(.tint).padding(.top, 8)
            Text(ByteCountFormatter.string(fromByteCount: batch.bytes, countStyle: .file))
                .font(.system(size: 34, weight: .bold)).monospacedDigit()
            Text(String(localized: "\(batch.count.formatted()) photos and videos are stored in Drime, checked byte for byte. They stay in your library as previews; opening, zooming, sharing or editing loads the original from Drime. iOS asks once more, and Recently Deleted keeps them for 30 days."))
                .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
            FitGrid(columns: 5) {
                ForEach(batch.ids, id: \.self) { id in
                    Color.clear.aspectRatio(1, contentMode: .fit).overlay { AssetThumb(id: id) }.clipped()
                }
            }
            if batch.count > Self.shown {
                Text(String(localized: "and \((batch.count - Self.shown).formatted()) more")).font(.footnote).foregroundStyle(.secondary)
            }
        }
        .padding(.bottom, 24)
    }

    private var buttons: some View {
        VStack(spacing: 8) {
            Button {
                dismiss()
                Task { await store.freeUp() }
            } label: {
                Text(String(localized: "Remove from iPhone")).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.glassProminent)
            .disabled(store.ready.isEmpty)
            .accessibilityIdentifier("optimize.remove")
            Button(String(localized: "Not Now")) { store.later(days: 1); dismiss() }
                .font(.subheadline).buttonStyle(.glass)   // photos scroll below it
        }
        .padding(.horizontal, 20).padding(.bottom, 8)
    }
}
