import SwiftUI

/// Backup from the Library's status line: the same page as under the profile picture, in a sheet of its own.
struct BackupView: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            BackupPage(alone: true)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Fertig")) { dismiss() } } }
        }
    }
}

/// How the backup stands on top, then the few switches that matter. Space is on `StoragePage`.
/// Tasks and dialogs hang on the list, a page or a button, never on a `Section`: in a `List` those run once per row.
struct BackupPage: View {
    /// Opened from the Library: the other two subjects of its status line are one tap away
    var alone = false
    @State private var engine = BackupEngine.shared
    @State private var work = LongWork.shared
    @State private var indexer = VisionIndexer.shared
    @State private var drime = DrimeConnection.shared
    @State private var askBackup = false
    @State private var notify = Notices.enabled
    @State private var refused = false
    @State private var refresh = UIApplication.shared.backgroundRefreshStatus
    @State private var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    private var connected: Bool { drime.connected }

    var body: some View {
        List {
            BackupHeader(connected: connected)
            if !connected { connect }
            backup
            if connected || DrimeFolders.isSample { BackupFolderSection() }
            background
            if refresh != .available || lowPower || work.works == false { heldBack }
            if alone {
                Section {
                    NavigationLink("Storage") { StoragePage() }
                    NavigationLink { SearchAnalysisPage() } label: { LabeledContent("Search & People", value: indexer.shortState) }
                }
            }
        }
        .navigationTitle("Backup")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { drime.refresh(); ShareInboxSender.shared.count() }
        .task { await engine.refreshPending(); indexer.refreshCounts() }
        .sheet(isPresented: $askBackup) { BackupConsentView() }
        .onChange(of: engine.enabled) { engine.schedule(); if engine.enabled { engine.start() } }
        .onChange(of: engine.chargingOnly) { if !engine.chargingOnly { engine.runIfDue() } }
        .onChange(of: engine.wifiOnly) { if !engine.wifiOnly { engine.runIfDue() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            refresh = UIApplication.shared.backgroundRefreshStatus; lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        .onChange(of: notify) { _, on in
            guard on != Notices.enabled else { return }
            Task {
                let ok = await Notices.set(on)
                if on, !ok { notify = false; refused = true }
            }
        }
        .alert("Notifications Are Off", isPresented: $refused) {
            Button("Open Settings") { if let u = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(u) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Allow them for this app in Settings.") }
    }

    private var background: some View {
        @Bindable var work = work
        return Section {
            InfoToggle(title: "Continue in Background", topic: .continueInBackground, id: "background.continue", isOn: $work.enabled)
            InfoToggle(title: "Notifications", topic: .notifications, id: "background.notify", isOn: $notify)
            NavigationLink { BackgroundPage() } label: { InfoLabel(title: "Recent Activity", topic: .activity) }
                .accessibilityIdentifier("backup.background")
        }
    }

    /// Only what stands in the way
    private var heldBack: some View {
        Section("Held Back By") {
            if refresh != .available {
                Button { if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) } } label: {
                    LabeledContent("Background App Refresh", value: "Off")
                }
            }
            if lowPower { LabeledContent("Low Power Mode", value: "On") }
            if work.works == false { LabeledContent("Continuing After Leaving", value: "Not Allowed by iOS") }
        }
    }

    private var connect: some View {
        let again = drime.needsReconnect
        return Section {
            DrimeConnectForm {
                // signing in again keeps the switch as it was; "Not now" before: ask, never upload unasked
                if !again, !engine.enabled { askBackup = true } else if engine.enabled { engine.start() } else { engine.browse() }
            }
        }
    }

    private var backup: some View {
        @Bindable var engine = engine
        return Section {
            InfoToggle(title: "Back Up Photos", topic: .backup, id: "backup.enabled", isOn: $engine.enabled)
            if engine.enabled {
                Picker("When", selection: when) { ForEach(When.allCases) { Text($0.title).tag($0) } }
                    .accessibilityIdentifier("backup.when")
            }
        }
    }

    /// The two switches Wi-Fi and charger as one choice
    private enum When: Int, CaseIterable, Identifiable {
        case always, wifi, charging, both
        var id: Int { rawValue }
        var title: LocalizedStringKey {
            switch self {
            case .always: "Always"
            case .wifi: "On Wi-Fi"
            case .charging: "While Charging"
            case .both: "On Wi-Fi While Charging"
            }
        }
    }
    private var when: Binding<When> {
        Binding(get: { engine.wifiOnly ? (engine.chargingOnly ? .both : .wifi) : (engine.chargingOnly ? .charging : .always) }, set: { w in
            let wifi = w == .wifi || w == .both, charging = w == .charging || w == .both
            if engine.wifiOnly != wifi { engine.wifiOnly = wifi }
            if engine.chargingOnly != charging { engine.chargingOnly = charging }
        })
    }
}

/// Space, in Drime and on this iPhone, in one place.
struct StoragePage: View {
    @State private var optimize = OptimizeStorage.shared
    @State private var sync = OfflineSync.shared
    @State private var index = PhotoIndex.shared
    @State private var drime = DrimeConnection.shared
    @State private var askPreviews = false

    var body: some View {
        List {
            if drime.connected { inDrime }
            onPhone
        }
        .navigationTitle("Storage")
        .navigationBarTitleDisplayMode(.inline)
        .task { while !Task.isCancelled { sync.refreshStats(); try? await Task.sleep(for: .seconds(2)) } }
    }

    private var inDrime: some View {
        Section {
            DrimeStorageRow()
            if !index.clips.isEmpty {
                NavigationLink { ClipsPage() } label: {
                    HStack {
                        InfoLabel(title: "Live Photo Clips", topic: .clips)
                        Spacer(minLength: 8)
                        Text(index.clips.count.formatted()).foregroundStyle(.secondary)
                    }
                }
            }
        } header: {
            HStack(spacing: 2) { Text("Drime"); InfoButton(topic: .drimeStorage) }.textCase(nil)
        }
    }

    private var onPhone: some View {
        @Bindable var optimize = optimize
        return Section("This iPhone") {
            InfoToggle(title: "Optimize iPhone Storage", topic: .optimize, id: "optimize.auto", isOn: $optimize.auto)
            if optimize.auto, !optimize.ready.isEmpty {
                NavigationLink { OptimizeReviewPage() } label: {
                    LabeledContent("Review \(optimize.ready.count) Items",
                                   value: ByteCountFormatter.string(fromByteCount: optimize.readyBytes, countStyle: .file))
                }
                .accessibilityIdentifier("optimize.review")
            }
            NavigationLink { FreeUpPage() } label: { InfoLabel(title: "Free Up Space", topic: .freeUp) }
                .accessibilityIdentifier("storage.freeup")
            InfoToggle(title: "Offline Previews", topic: .previews, detail: previewState, id: "offline.enabled", isOn: previews)
                .confirmationDialog("Remove the saved previews, too?", isPresented: $askPreviews, titleVisibility: .visible) {
                    Button("Remove Previews", role: .destructive) { OfflineStore.shared.clear(); sync.refreshStats() }
                    Button("Keep Them") {}
                }
        }
    }

    /// Which photos need a preview, how big and for how long is the app's business: here is only how it stands.
    private var previews: Binding<Bool> {
        Binding(get: { sync.enabled }, set: { on in
            sync.enabled = on
            if !on, sync.thumbBytes + sync.previewBytes > 0 { askPreviews = true }
        })
    }
    private var previewState: String? {
        let bytes = sync.thumbBytes + sync.previewBytes, left = max(0, sync.total - sync.thumbs)
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        if !sync.enabled { return bytes > 0 ? "\(size) kept" : nil }
        if left > 0 {
            if sync.lowSpace { return "\(left.formatted()) left – this iPhone is almost full" }
            if let wait = Connectivity.shared.networkWait { return "\(left.formatted()) left – " + wait }
            return "\(left.formatted()) left"
        }
        return bytes > 0 ? "Up to date · \(size)" : "Up to date"
    }
}

extension BackupEngine {
    /// How the backup stands, in a word or two, for a row
    var shortState: String {
        if !DrimeConnection.shared.connected { return DrimeConnection.shared.needsReconnect ? "Reconnect" : "Not Connected" }
        if !enabled { return "Off" }
        if paused { return "Paused" }
        if case .failed = phase { return "Stopped" }
        guard let n = pending else { return "" }
        return n == 0 ? "Up to Date" : "\(n.formatted()) Left"
    }
}
extension VisionIndexer {
    var shortState: String {
        guard enabled else { return "Off" }
        guard total > 0 else { return "" }
        return analyzed >= total ? "Up to Date" : "\((total - analyzed).formatted()) Left"
    }
}

/// On-device search and people: how far they are, and the few things to do about it.
struct SearchAnalysisPage: View {
    @State private var rate = RateMeter()
    @State private var confirmStartOver = false
    @State private var confirmRegroup = false
    @State private var confirmRescan = false
    @State private var indexer = VisionIndexer.shared

    var body: some View {
        @Bindable var indexer = indexer
        List {
            Section {
                InfoToggle(title: "Search in Photos", topic: .search, id: "search.enabled", isOn: $indexer.enabled)
                if indexer.enabled {
                    ActivityStatusRow(title: "Photos Looked At", state: state, progress: progress)
                    if indexer.retryCount > 0 && !indexer.running {
                        Button("Retry Analysis (\(indexer.retryCount))") { indexer.retryFailed() }
                    }
                }
            }
            if indexer.enabled {
                Section {
                    HStack {
                        InfoLabel(title: "People Found", topic: .people)
                        Spacer(minLength: 8)
                        HStack(spacing: 8) {
                            if indexer.grouping || indexer.regrouping { ProgressView() }
                            Text(indexer.peopleShown.formatted()).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                    if FaceStore.usesApple { applePeople } else { ownPeople }
                }
            }
        }
        .navigationTitle("Search & People")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            while !Task.isCancelled {
                indexer.refreshCounts()
                rate.add(indexer.analyzed + (indexer.faceProgress?.done ?? 0))
                try? await Task.sleep(for: .seconds(3))
            }
        }
    }

    /// iOS 27: Apple's face grouping
    @ViewBuilder private var applePeople: some View {
        if let problem = indexer.peopleProblem { Text(problem).font(.footnote).foregroundStyle(.secondary) }
        if indexer.facesDue > 0 {
            Button("Group \(indexer.facesDue.formatted()) Photos Now") { indexer.findPeopleNow() }.disabled(indexer.running || indexer.regrouping)
        }
        HStack {
            Button("Start People Over…") { confirmStartOver = true }.buttonStyle(.borderless)
                .disabled(indexer.running || indexer.regrouping)
            InfoButton(topic: .startOver)
            Spacer(minLength: 0)
        }
            .confirmationDialog("Start people over?", isPresented: $confirmStartOver, titleVisibility: .visible) {
                Button("Start Over", role: .destructive) { Task { await indexer.startPeopleOver() } }
            } message: {
                Text("All faces are found and grouped again by iOS. Names, merged people and corrections are removed. Your photos stay as they are.")
            }
    }

    @ViewBuilder private var ownPeople: some View {
        if indexer.rescanning {
            Button("Stop Rescan") { indexer.stopRescan() }
        } else {
            Button("Rescan Faces and Regroup…") { confirmRescan = true }
                .disabled(indexer.running || indexer.regrouping)
                .confirmationDialog("Rescan faces with Apple Vision?", isPresented: $confirmRescan, titleVisibility: .visible) {
                    Button("Rescan and Regroup") { indexer.rescanPeople() }
                } message: {
                    Text("Keep the app open. Unnamed groups can change; names and manual choices are kept.")
                }
        }
        if let note = indexer.rescanNote { Text(note).font(.footnote).foregroundStyle(.secondary) }
        Button(indexer.regrouping && !indexer.rescanning ? "Regrouping…" : "Regroup Unnamed People") { confirmRegroup = true }
            .disabled(indexer.running || indexer.regrouping)
            .confirmationDialog("Regroup unnamed people?", isPresented: $confirmRegroup, titleVisibility: .visible) {
                Button("Regroup") { Task { await indexer.regroupPeople() } }
            } message: {
                Text("Automatic groups may split or combine. Names, favorites, hidden people, key photos and manual choices are kept.")
            }
    }

    private var progress: (Int, Int)? {
        if let p = indexer.faceProgress, p.total > 0 { return (p.done, p.total) }
        return indexer.analyzed < indexer.total ? (indexer.analyzed, indexer.total) : nil
    }

    private var state: ActivityState {
        if indexer.faceProgress != nil { return .working(String(localized: "Finding people")) }
        let left = max(0, indexer.total - indexer.analyzed)
        if indexer.running { return .working(rate.describe(remaining: left) ?? String(localized: "\(left.formatted()) left")) }
        if indexer.regrouping { return .working("Regrouping unnamed people…") }
        if indexer.retryCount > 0 { return .problem("Some items couldn’t be analysed.") }
        if left == 0, indexer.facesDue == 0 { return .done(String(localized: "All photos analysed")) }
        if let why = indexer.waitReason { return .waiting(why) }
        return .waiting(String(localized: "Continues when the app is open or at night on the charger"))
    }
}

/// The space in Drime like iPhone Storage in Settings: the photos in colour, everything else there in grey, out of the plan.
struct DrimeSpaceBar: View {
    let photos: Int64, used: Int64, total: Int64

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Storage")
                Spacer(minLength: 8)
                Text("\(PhotoStorage.size(max(used, photos))) of \(PhotoStorage.size(total)) used").foregroundStyle(.secondary).monospacedDigit()
            }
            GeometryReader { g in
                let w = CatalogRules.spaceBar(photos: photos, used: used, total: total, width: g.size.width)
                HStack(spacing: 0) {
                    Rectangle().fill(Color.accentColor).frame(width: w.photos)
                    Rectangle().fill(Color(.systemGray)).frame(width: w.other)
                        .overlay(alignment: .leading) { if w.photos > 0, w.other > 2 { Color(.secondarySystemGroupedBackground).frame(width: 1) } }
                    Spacer(minLength: 0)
                }
                .background(Color(.systemGray5))
            }
            .frame(height: 20).clipShape(.rect(cornerRadius: 5))
            HStack(spacing: 16) {
                part("Photos", photos, .accentColor)
                part("Other", max(0, used - photos), Color(.systemGray))
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("drime.storage")
    }
    private func part(_ name: String, _ bytes: Int64, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(verbatim: "\(name)  \(PhotoStorage.size(bytes))").font(.footnote).foregroundStyle(.secondary).monospacedDigit()
        }
    }
}

/// Without the size of the plan only what the photos take. An earlier sign-in lacks the permission: once more then.
private struct DrimeStorageRow: View {
    @State private var index = PhotoIndex.shared
    @State private var usage: DrimeAPI.Usage?
    @State private var allowed = DrimeAPI.shared.mayReadUsage
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Group {
            if let u = usage, u.total > 0 {
                DrimeSpaceBar(photos: index.counts.drimeBytes, used: u.used, total: u.total)
            } else {
                LabeledContent("Photos in Drime", value: PhotoStorage.text(index.counts))
                    .task(id: allowed) { if allowed { usage = try? await DrimeAPI.shared.usage() } }
                if !allowed {
                    Button { Task { await ask() } } label: {
                        HStack { Text("Show All Drime Storage"); Spacer(); if busy { LoadingIndicator() } }
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("drime.storage.allow")
                }
            }
            if let error { Text(error).font(.footnote).foregroundStyle(.red) }
        }
    }

    /// Signing in again to the same account changes nothing else.
    private func ask() async {
        busy = true; error = nil; defer { busy = false }
        do {
            _ = try await DrimeConnection.shared.signIn()
            allowed = DrimeAPI.shared.mayReadUsage
            if !allowed { error = String(localized: "Drime did not allow the app to see your storage.") }
        } catch DrimeSignIn.Failure.cancelled {
        } catch { self.error = error.localizedDescription }
    }
}

/// For who is connected with an access token: change to "Sign in with Drime". Everything stays as it is.
struct DrimeSignInSection: View {
    @State private var drime = DrimeConnection.shared
    @State private var busy = false
    @State private var error: String?
    @State private var replaced = false

    var body: some View {
        if replaced {
            Section {
                Label("Connected with Your Drime Account", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Link("Delete the Old Access Token in Drime", destination: DrimeConnectForm.tokenPage)
            } footer: { Text("Photos no longer uses the access token and has removed it from this iPhone. You can delete it in Drime under Settings → Developers.") }
        } else if DrimeOAuth.available, drime.connected, !drime.signedIn {
            Section {
                Button { Task { await change() } } label: {
                    HStack {
                        Text("Sign In with Drime Instead")
                        Spacer()
                        if busy { LoadingIndicator() }
                    }
                }
                .disabled(busy)
                .accessibilityIdentifier("drime.change")
                if let error { Text(error).font(.footnote).foregroundStyle(.red) }
            } footer: {
                Text("You are connected with an access token. Signing in to the same account replaces it. Your backup, previews and people stay as they are.")
            }
        }
    }

    private func change() async {
        busy = true; error = nil; defer { busy = false }
        do {
            replaced = try await drime.signIn()
            Haptics.success()
        } catch DrimeSignIn.Failure.cancelled {
        } catch {
            Haptics.error()
            self.error = error.localizedDescription
        }
    }
}

/// Top of Backup: one line that says how the backup stands (and what it waits for), a bar while it runs, and
/// the one button that fits.
private struct BackupHeader: View {
    let connected: Bool
    @State private var engine = BackupEngine.shared
    @State private var issues = BackupIssues.shared
    @State private var connectivity = Connectivity.shared
    @State private var rate = RateMeter()
    /// Battery and Low Power Mode are not observable: read again now and then.
    @State private var tick = 0

    var body: some View {
        let _ = tick
        let now = status
        Section {
            HStack(alignment: .center, spacing: 14) {
                BackupStateIcon(state: now.state)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: now.title).font(.headline)
                        .accessibilityIdentifier("backup.status")
                    if !now.detail.isEmpty {
                        Text(verbatim: now.detail).font(.subheadline).foregroundStyle(.secondary).monospacedDigit()
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if engine.phase == .uploading, engine.total > 0 {
                        ProgressView(value: Double(min(engine.finished, engine.total)), total: Double(engine.total))
                            .animation(.smooth, value: engine.finished)
                            .padding(.top, 6)
                    }
                }
            }
            .padding(.vertical, 6)
            .task {
                while !Task.isCancelled {
                    rate.add(engine.finished)
                    tick &+= 1
                    try? await Task.sleep(for: .seconds(engine.running ? 1 : 3))
                }
            }
            if connected, engine.enabled { action }
            if connected, let n = engine.pending, n > 0, !engine.running {
                NavigationLink { NotBackedUpPage() } label: { LabeledContent("Not Backed Up", value: n.formatted()) }
                    .accessibilityIdentifier("backup.pending")
            }
        }
    }

    @ViewBuilder private var action: some View {
        if engine.paused {
            Button(String(localized: "Fortsetzen")) { engine.resume() }
        } else if engine.running {
            Button(String(localized: "Für einen Tag pausieren")) { engine.pause() }
        } else {
            Button(String(localized: "Jetzt sichern")) { engine.startNow() }
        }
    }

    private struct Status { let state: ActivityState; let title: String; var detail = "" }

    /// What keeps a backup from running now, if anything
    private var obstacle: String? {
        if engine.waitingForPower { return "Waiting for power" }
        if connectivity.serverOffline { return "No network connection" }
        return engine.wifiOnly ? connectivity.networkWait : nil
    }

    private var status: Status {
        if DrimeConnection.shared.needsReconnect {
            return Status(state: .problem(""), title: "Reconnect Drime", detail: "Drime ended the sign-in. Sign in again below to go on with the backup. Nothing was lost.")
        }
        if !connected { return Status(state: .waiting(""), title: "Connect Drime", detail: "Your photos are not backed up yet.") }
        if !engine.enabled { return Status(state: .off, title: "Backup Is Off", detail: "You still see everything that is in your Drime.") }
        if engine.paused, let until = engine.pausedUntil {
            return Status(state: .paused(""), title: "Backup Paused", detail: "Until \(until.formatted(.dateTime.weekday(.wide).hour().minute()))")
        }
        switch engine.phase {
        case .scanning: return Status(state: .working(""), title: "Checking Your Library")
        case .uploading: return uploading
        default: break
        }
        if case .failed(let why) = engine.phase { return Status(state: .problem(""), title: "Backup Stopped", detail: why) }
        guard let pending = engine.pending else { return Status(state: .waiting(""), title: "Not Backed Up Yet", detail: obstacle ?? "") }
        guard pending > 0 else { return Status(state: .done(""), title: "Library Backed Up", detail: summary) }
        let title = pending == 1 ? "1 Item Not Backed Up" : "\(pending.formatted()) Items Not Backed Up"
        if let obstacle { return Status(state: .waiting(""), title: title, detail: obstacle) }
        let failed = issues.all.count
        if failed > 0 {
            return Status(state: .problem(""), title: title, detail: failed == 1 ? "1 item couldn’t be uploaded." : "\(failed.formatted()) items couldn’t be uploaded.")
        }
        if engine.background > 0 {
            return Status(state: .waiting(""), title: title, detail: "iOS is sending \(engine.background.formatted()) in the background.")
        }
        return Status(state: .waiting(""), title: title, detail: "Waiting for the next backup.")
    }

    private var uploading: Status {
        let left = max(0, engine.total - engine.finished)
        return Status(state: .working(""), title: left == 1 ? "Backing Up 1 Item" : "Backing Up \(left.formatted()) Items",
                      detail: rate.describe(remaining: left) ?? "\(engine.finished.formatted()) of \(engine.total.formatted())")
    }

    private var summary: String {
        guard let l = engine.lastRun else { return String(localized: "Noch nicht gelaufen") }
        let last = String(localized: "Zuletzt \(l.formatted(.relative(presentation: .named).locale(.autoupdatingCurrent)))")
        let new = engine.uploadedOriginals + engine.uploadedCompanions
        return new > 0 ? "\(new.formatted()) uploaded · \(last)" : last
    }
}

/// The state's symbol in its colour (turning while it works).
private struct BackupStateIcon: View {
    let state: ActivityState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 32)).symbolRenderingMode(.hierarchical)
            .foregroundStyle(state.color)
            .symbolEffect(.pulse, options: .repeat(.continuous), isActive: state.isWorking && !reduceMotion)
            .contentTransition(.symbolEffect(.replace))
            .frame(width: 44)
            .accessibilityHidden(true)
    }

    private var symbol: String {
        switch state {
        case .working: "arrow.triangle.2.circlepath.icloud.fill"
        case .waiting: "icloud.fill"
        case .paused: "pause.circle.fill"
        case .done: "checkmark.icloud.fill"
        case .problem: "exclamationmark.icloud.fill"
        case .off: "icloud.slash.fill"
        }
    }
}
