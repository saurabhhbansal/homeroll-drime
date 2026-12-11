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

    /// Proven in Drime and previews stored, still on the iPhone (localIdentifiers).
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

    private init() {}

    var due: Bool {
        auto && !ready.isEmpty && readyBytes >= Int64(minimumMB) * 1_000_000 && (snoozedUntil ?? .distantPast) < Date()
    }
    /// The card in the library.
    var showsCard: Bool { due && reminder != .notification && FreeUp.shared.phase != .checking }

    // MARK: Preparing (background)

    /// Verifies the next candidates in Drime and stores their previews. `limit` keeps a run short on battery.
    func prepare(limit: Int) async {
        guard auto, !preparing, DrimeAPI.shared.token != nil else { return }
        preparing = true
        defer { preparing = false }
        guard let plan = await FreeUp.shared.plan(olderThan: days, keepFavorites: keepFavorites) else { return }
        let have = Set(ready)
        // drop what no longer qualifies (deleted, edited since, made a favorite …)
        let qualifying = Set(plan.assets.map(\.localIdentifier))
        var list = ready.filter { qualifying.contains($0) }
        var done = 0
        for a in plan.assets where !have.contains(a.localIdentifier) {
            if done >= limit || Task.isCancelled { break }
            if await FreeUp.shared.prepare(a) { list.append(a.localIdentifier) }
            done += 1
        }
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
        PHAsset.fetchAssets(withLocalIdentifiers: ids, options: PhotoIndex.fetchOptions(hidden: true)).enumerateObjects { a, _, _ in
            if BackupEngine.shared.currentVersionBackedUp(a), Ledger.shared.record(local: a.localIdentifier)?.verified == true {
                assets.append(a)
            }
        }
        let removed = await FreeUp.shared.remove(assets, estimate: readyBytes)
        if removed > 0 {
            clear()
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["optimize-ready"])
        }
    }

    private func clear() {
        ready = []; readyBytes = 0
        UserDefaults.standard.set(0, forKey: "optimize.notifiedBytes")
    }

    /// Asset IDs for the review grid.
    var readyIDs: [String] { ready.compactMap { PhotoIndex.shared.id(forLocal: $0) } }
}

/// Opens the review when the "ready to free up" notification is tapped.
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        if response.notification.request.content.userInfo["optimize"] != nil {
            await MainActor.run { OptimizeStorage.shared.reviewing = true }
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

/// What will be removed, then iOS' prompt.
struct OptimizeReview: View {
    @State private var store = OptimizeStorage.shared
    @Environment(\.dismiss) private var dismiss
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 2), count: 5)

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    Image(systemName: "externaldrive.badge.checkmark").font(.system(size: 44)).foregroundStyle(.tint).padding(.top, 8)
                    Text(ByteCountFormatter.string(fromByteCount: store.readyBytes, countStyle: .file))
                        .font(.system(size: 34, weight: .bold)).monospacedDigit()
                    Text(String(localized: "\(store.ready.count.formatted()) photos and videos are stored in Drime, checked byte for byte. They stay in your library as previews; opening, zooming, sharing or editing loads the original from Drime. iOS asks once more, and Recently Deleted keeps them for 30 days."))
                        .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal, 24)
                    LazyVGrid(columns: columns, spacing: 2) {
                        ForEach(store.readyIDs.prefix(60), id: \.self) { id in
                            AssetThumb(id: id).aspectRatio(1, contentMode: .fill).clipped()
                        }
                    }
                    if store.ready.count > 60 {
                        Text(String(localized: "and \((store.ready.count - 60).formatted()) more")).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding(.bottom, 110)
            }
            .safeAreaInset(edge: .bottom) {
                VStack(spacing: 8) {
                    Button {
                        Task { await store.freeUp() }
                    } label: {
                        Text(String(localized: "Remove from iPhone")).font(.headline).frame(maxWidth: .infinity).padding(.vertical, 6)
                    }
                    .buttonStyle(.glassProminent)
                    Button(String(localized: "Not Now")) { store.later(days: 1); dismiss() }
                        .font(.subheadline)
                }
                .padding(.horizontal, 20).padding(.bottom, 8)
            }
            .navigationTitle(String(localized: "Free Up Space"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } } }
        }
    }
}
