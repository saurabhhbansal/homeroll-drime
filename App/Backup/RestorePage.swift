import SwiftUI

/// "Restore Originals" in the menu under the profile picture: what comes back, a few settings, and one question before it
/// starts. While it runs, how far it is; after it, how it went.
struct RestorePage: View {
    @State private var restore = RestoreOriginals.shared
    @State private var index = PhotoIndex.shared
    @State private var overview: RestoreOriginals.Overview?
    @State private var devices: Set<String> = []
    /// Albums that were unticked
    @State private var without: Set<String> = []
    @State private var asking = false
    @State private var ending = false

    private var count: Int { (overview?.count ?? 0) + chosenDevices.reduce(0) { $0 + $1.count } + chosenAlbums.reduce(0) { $0 + $1.count } }
    private var bytes: Int64 { (overview?.bytes ?? 0) + chosenDevices.reduce(0) { $0 + $1.bytes } + chosenAlbums.reduce(0) { $0 + $1.bytes } }
    private var chosenDevices: [RestoreOriginals.Device] { (overview?.devices ?? []).filter { devices.contains($0.name) } }
    private var chosenAlbums: [RestoreOriginals.Album] { (overview?.albums ?? []).filter { !without.contains($0.id) } }
    private var room: Int64 { max(0, ShareService.freeSpace - Int64(restore.keepGB) * RestoreRules.gigabyte) }

    var body: some View {
        List {
            if restore.active { progress } else {
                result
                if let overview { choice(overview) } else { Section { HStack { Text("Checking …"); Spacer(); LoadingIndicator(diameter: 22) } } }
            }
            if !restore.state.copies.isEmpty || restore.removedCopies > 0 { copies }
            settings
            if !restore.active, overview != nil { begin }
        }
        .navigationTitle("Restore Originals")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(index.version) \(restore.active)") { if !restore.active { overview = await restore.overview() } }
    }

    private func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .file) }
    private func items(_ n: Int) -> String { n == 1 ? "1 item" : "\(n.formatted()) items" }

    // MARK: Before

    @ViewBuilder private func choice(_ o: RestoreOriginals.Overview) -> some View {
        Section {
            LabeledContent("Removed from This iPhone", value: o.count == 0 ? "None" : "\(items(o.count)), \(size(o.bytes))")
                .accessibilityIdentifier("restore.own")
            ForEach(o.devices) { d in
                Toggle(isOn: tick(d.name, in: $devices)) {
                    row(restore.isOwn(d.name) ? "Other Photos from This iPhone" : d.name.isEmpty ? "No Device" : d.name, "\(items(d.count)), \(size(d.bytes))")
                }
            }
        } header: { InfoHeader(title: "What Comes Back", topic: .restore) } footer: {
            if !o.devices.isEmpty { Text("Turn on a device to also get its photos that are only in Drime.") }
        }
        if !o.albums.isEmpty {
            Section {
                ForEach(o.albums) { a in
                    Toggle(isOn: Binding(get: { !without.contains(a.id) }, set: { if $0 { without.remove(a.id) } else { without.insert(a.id) } })) {
                        row(a.title, "\(items(a.count)), \(size(a.bytes))")
                    }
                }
            } header: { Text("Albums to Create") } footer: { Text("Shared albums that are no longer in iCloud. Their photos are only in Drime.") }
        }
    }
    private func row(_ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: L(title))
            Text(verbatim: detail).font(.footnote).foregroundStyle(.secondary).monospacedDigit()
        }
    }
    private func tick(_ s: String, in set: Binding<Set<String>>) -> Binding<Bool> {
        Binding(get: { set.wrappedValue.contains(s) }, set: { if $0 { set.wrappedValue.insert(s) } else { set.wrappedValue.remove(s) } })
    }

    private var settings: some View {
        @Bindable var restore = self.restore
        return Section {
            Picker("When", selection: when) {
                Text("Always").tag(0); Text("On Wi-Fi").tag(1); Text("While Charging").tag(2); Text("On Wi-Fi While Charging").tag(3)
            }
            .accessibilityIdentifier("restore.when")
            Picker("Keep Free", selection: $restore.keepGB) {
                ForEach(RestoreRules.keepChoices, id: \.self) { Text(verbatim: "\($0) GB").tag($0) }
            }
            .accessibilityIdentifier("restore.keep")
        } header: { Text("Settings") } footer: { Text("The restore stops before less than this is free on your iPhone.") }
    }
    /// The two switches Wi-Fi and charger as one choice, as in Backup
    private var when: Binding<Int> {
        Binding(get: { (restore.wifiOnly ? 1 : 0) + (restore.chargingOnly ? 2 : 0) }, set: { w in
            if restore.wifiOnly != (w & 1 == 1) { restore.wifiOnly = w & 1 == 1 }
            if restore.chargingOnly != (w & 2 == 2) { restore.chargingOnly = w & 2 == 2 }
        })
    }

    private var begin: some View {
        Section {
            Button { asking = true } label: {
                Text(verbatim: count == 0 ? "Nothing to Restore" : "Restore \(items(count))").frame(maxWidth: .infinity)
            }
            .disabled(count == 0)
            .accessibilityIdentifier("restore.start")
            .alert("Restore Originals?", isPresented: $asking) {
                Button("Restore") { restore.start(devices: devices, albums: Set(chosenAlbums.map(\.id))) }
                Button("Cancel", role: .cancel) {}
            } message: { Text(verbatim: L(notice)) }
        } footer: {
            if count > 0, bytes > room {
                Text("Not everything fits: \(size(bytes)) to restore, room for about \(size(room)). The newest come first, and the rest stays safe in Drime.")
            }
        }
    }
    private var notice: String {
        var s = "The originals come back from Drime to Apple’s Photos, checked one by one. Their small copies are collected for you to remove with a button, whenever you want the space.\n\n"
        s += "Hidden photos go into Apple’s Hidden album. While that is locked, this app can’t show them.\n\n"
        s += "Backup and other work rest meanwhile, and Optimize Storage is turned off. Nothing is deleted in Drime.\n\n"
        s += "Names of people and the order inside albums can’t be restored. With iCloud Photos on, the originals also use your iCloud storage."
        return s
    }

    // MARK: Meanwhile

    private var progress: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(verbatim: L(title)).font(.headline).accessibilityIdentifier("restore.title")
                let whole = restore.state.doneBytes + restore.leftBytes
                ProgressView(value: whole > 0 ? min(1, Double(restore.state.doneBytes) / Double(whole)) : 0)
                Text(verbatim: "\(items(restore.state.done)) back, \(size(restore.state.doneBytes))" + (restore.left > 0 ? " · \(items(restore.left)) left, \(size(restore.leftBytes))" : ""))
                    .font(.footnote).foregroundStyle(.secondary).monospacedDigit()
            }
            .padding(.vertical, 4)
            if restore.state.paused { Button("Continue") { restore.resume() } } else { Button("Pause") { restore.pause() } }
            Button("Stop Restoring…", role: .destructive) { ending = true }
                .confirmationDialog("Stop restoring?", isPresented: $ending, titleVisibility: .visible) {
                    Button("Stop", role: .destructive) { restore.end() }
                    Button("Cancel", role: .cancel) {}
                } message: { Text("What is back stays in Photos. The rest stays in Drime, and you can start again at any time.") }
        } footer: {
            if restore.tooLarge > 0, !restore.running {
                Text("\(items(restore.tooLarge)) don’t fit. Remove the small copies and empty Recently Deleted in Apple’s Photos, or choose a smaller amount under Keep Free, then come back to the app.")
            } else {
                Text("Fastest with the app open and the iPhone charging. It goes on where it stopped.")
            }
        }
    }
    private var title: String {
        if restore.state.paused { return "Paused" }
        if let w = restore.waitsFor { return w }
        if restore.running { return "Restoring …" }
        if restore.unreachable { return "Drime can’t be reached" }
        return restore.tooLarge > 0 ? "Not Enough Space" : "Waiting"
    }

    /// Like the review under Storage: collected here until the owner takes them away, as often as they like
    private var copies: some View {
        Section {
            if !restore.state.copies.isEmpty {
                LabeledContent("Ready to Remove", value: "\(items(restore.state.copies.count)), \(size(restore.state.copyBytes ?? 0))")
                Button { Task { await restore.removeCopies() } } label: { Text("Remove Small Copies…") }
                    .disabled(restore.removingCopies)
                    .accessibilityIdentifier("restore.copies")
            }
            if restore.removedCopies > 0 {
                Label { Text("Now empty Recently Deleted in Apple’s Photos. Until then the removed copies still use space.") } icon: {
                    Image(systemName: "trash").foregroundStyle(.orange)
                }
                .accessibilityIdentifier("restore.recentlyDeleted")
            }
        } header: { Text("Small Copies") } footer: {
            Text("Their originals are back, so Apple’s Photos shows both until you remove the copies. iOS moves them to Recently Deleted for up to 30 days. Only you can empty it: that frees the space, and deletes everything else in there too.")
        }
    }

    // MARK: After

    @ViewBuilder private var result: some View {
        if restore.state.finished != nil {
            let failed = restore.state.problems.count
            Section {
                Label {
                    Text(verbatim: L(failed > 0 ? "\(items(failed)) could not be restored" : "Restored"))
                } icon: {
                    Image(systemName: failed > 0 ? "exclamationmark.triangle.fill" : "checkmark.circle.fill").foregroundStyle(failed > 0 ? .orange : .green)
                }
                .accessibilityIdentifier("restore.result")
            } footer: {
                Text(verbatim: L(failed > 0 ? "They are still in Drime, and their small copies stay. Restore again to try once more."
                                 : "\(items(restore.state.done)) came back. If you want to leave the app, you can disconnect Drime in the menu now."))
            }
        }
    }
}

/// A section's title with an ⓘ
private struct InfoHeader: View {
    let title: String
    let topic: InfoTopic
    var body: some View { HStack(spacing: 2) { Text(verbatim: L(title)); InfoButton(topic: topic) }.textCase(nil) }
}
