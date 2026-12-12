import SwiftUI

/// Einstellungen und Fortschritt des iPhone-Backups (aus dem Konto-Menü in „Sammlungen“).
struct BackupView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var engine = BackupEngine.shared

    var body: some View {
        @Bindable var engine = engine
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        Image(systemName: icon).font(.system(size: 28, weight: .semibold)).foregroundStyle(tint)
                            .frame(width: 40)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title).font(.headline)
                            Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                    if engine.running, engine.total > 0 {
                        ProgressView(value: Double(engine.finished), total: Double(engine.total))
                        if !engine.current.isEmpty { Text(engine.current).font(.footnote).foregroundStyle(.secondary).lineLimit(1) }
                    }
                    if engine.paused, let until = engine.pausedUntil {
                        // wie iCloud-Fotos: Pausieren gilt einen Tag, auch für das Backup in der Nacht
                        Text(String(localized: "Pausiert bis \(until.formatted(date: .omitted, time: .shortened)) morgen"))
                            .font(.footnote).foregroundStyle(.secondary)
                        Button(String(localized: "Fortsetzen")) { engine.resume() }.disabled(!engine.enabled)
                    } else if engine.running {
                        Button(String(localized: "Für einen Tag pausieren")) { engine.pause() }
                    } else {
                        Button(String(localized: "Jetzt sichern")) { engine.start() }.disabled(!engine.enabled)
                    }
                }
                DrimeSection()
                Section {
                    Toggle(String(localized: "Fotos sichern"), isOn: $engine.enabled)
                    Toggle(String(localized: "Nur im WLAN"), isOn: $engine.wifiOnly)
                    Toggle(String(localized: "Only While Charging"), isOn: $engine.chargingOnly)
                } footer: {
                    Text(String(localized: "New photos and videos are backed up while the app is open, and by iOS in the background – best at night on Wi-Fi and power. Low Power Mode pauses background backup. Nothing is deleted from this iPhone unless you choose Free Up Space below."))
                }
                FreeUpSection()
                OfflineSection()
                AnalysisSection()
                Section {
                    ShareLink(item: PerfLog.url, preview: SharePreview("Leistungsprotokoll")) {
                        Label(String(localized: "Leistungsprotokoll teilen"), systemImage: "waveform.path.ecg")
                    }
                    Button(String(localized: "Protokoll leeren"), role: .destructive) { PerfLog.clear() }
                } header: { Text(String(localized: "Leistung")) } footer: {
                    Text(String(localized: "Die App merkt sich, wann sie hängt oder beim Scrollen ruckelt – ohne Fotos oder Namen. Schick das Protokoll, wenn etwas langsam ist."))
                }
                if !engine.problems.isEmpty {
                    Section(String(localized: "Nicht gesichert (\(engine.problems.count))")) {
                        ForEach(engine.problems.prefix(50), id: \.self) { Text($0).font(.footnote) }
                    }
                }
                // installierte Version, zum Vergleich mit dem neuesten Release (GitHub-Issue #12)
                Section {} footer: { Text(verbatim: "HomeRoll \(AppInfo.version)").frame(maxWidth: .infinity) }
            }
            .navigationTitle(String(localized: "Backup & Offline"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(String(localized: "Fertig")) { dismiss() } } }
            .onChange(of: engine.enabled) { engine.schedule(); if engine.enabled { engine.start() } }
        }
    }

    private var icon: String {
        if engine.paused { return "pause.circle" }
        return switch engine.phase {
        case .failed: "exclamationmark.icloud"
        case .scanning, .uploading: "arrow.triangle.2.circlepath.icloud"
        default: engine.enabled ? "checkmark.icloud" : "icloud.slash"
        }
    }
    private var tint: Color {
        if engine.paused { return .secondary }
        if case .failed = engine.phase { return .orange }
        return engine.enabled ? .blue : .secondary
    }
    private var title: String {
        if engine.paused { return String(localized: "Backup pausiert") }
        return switch engine.phase {
        case .scanning: String(localized: "Mediathek wird geprüft …")
        case .uploading: String(localized: "\(engine.finished.formatted()) von \(engine.total.formatted()) gesichert")
        case .failed(let m): m
        default: engine.enabled ? String(localized: "Backup ist aktiv") : String(localized: "Backup ist aus")
        }
    }
    private var subtitle: String {
        var parts: [String] = []
        // originals Drime did not have vs. only a Live Photo's motion / an edit of a photo already there
        if engine.uploadedOriginals > 0 { parts.append(String(localized: "\(engine.uploadedOriginals) new originals")) }
        if engine.uploadedCompanions > 0 { parts.append(String(localized: "\(engine.uploadedCompanions) Live Photo videos or edits")) }
        if engine.duplicates > 0 { parts.append(String(localized: "\(engine.duplicates) schon da")) }
        if engine.failed > 0 { parts.append(String(localized: "\(engine.failed) fehlgeschlagen")) }
        if parts.isEmpty, let l = engine.lastRun { parts.append(String(localized: "Zuletzt \(l.formatted(.relative(presentation: .named).locale(.autoupdatingCurrent)))")) }
        if parts.isEmpty { parts.append(String(localized: "Noch nicht gelaufen")) }
        return parts.joined(separator: " · ")
    }
}


/// Vorschauen dauerhaft auf dem iPhone (Mediathek ohne Internet durchblättern).
private struct OfflineSection: View {
    @State private var sync = OfflineSync.shared
    @State private var confirmClear = false

    var body: some View {
        @Bindable var sync = sync
        Section {
            Toggle(String(localized: "Vorschauen auf dem iPhone speichern"), isOn: $sync.enabled)
            row(String(localized: "Kleine Vorschauen"), sync.thumbs, sync.thumbBytes)
            row(String(localized: "Große Vorschauen"), sync.previews, sync.previewBytes)
            Picker(String(localized: "Große Vorschauen höchstens"), selection: $sync.previewLimitGB) {
                Text(String(localized: "Keine")).tag(-1)
                Text("2 GB").tag(2); Text("10 GB").tag(10); Text("30 GB").tag(30); Text(String(localized: "Alle")).tag(0)
            }
            if sync.running {
                HStack { ProgressView(); Text(String(localized: "\(sync.note) werden geladen …")).foregroundStyle(.secondary) }
            } else if !sync.note.isEmpty {
                Text(sync.note).foregroundStyle(.orange)
            }
            Button(String(localized: "Offline-Speicher leeren"), role: .destructive) { confirmClear = true }
        } header: { Text(String(localized: "Ohne Internet")) } footer: {
            Text(String(localized: "Counted among the items that are not in this iPhone’s Photos library – removed by Free Up Space or only in Drime. Photos on the iPhone need no stored preview. Small previews are for the grid, large ones for the single view; each item counts once per size. Loaded on Wi-Fi only, and the iPhone keeps at least 10 GB free."))
        }
        .confirmationDialog(String(localized: "Gespeicherte Vorschauen löschen?"), isPresented: $confirmClear, titleVisibility: .visible) {
            Button(String(localized: "Löschen"), role: .destructive) { sync.stop(); OfflineStore.shared.clear(); sync.refreshStats() }
        } message: { Text(String(localized: "Auf dem Server bleibt alles. Die Vorschauen werden danach im WLAN neu geladen.")) }
        .task {
            while !Task.isCancelled { sync.refreshStats(); try? await Task.sleep(for: .seconds(2)) }
        }
    }

    private func row(_ title: String, _ n: Int, _ bytes: Int) -> some View {
        LabeledContent(title) {
            Text(String(localized: "\(n.formatted()) von \(sync.total.formatted()) · \(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))"))
                .monospacedDigit()
        }
    }
}


/// On-device search: how far the analysis is (it runs on the charger, like Photos).
private struct AnalysisSection: View {
    @State private var indexer = VisionIndexer.shared

    var body: some View {
        @Bindable var indexer = indexer
        Section {
            Toggle(String(localized: "Analyse Photos on iPhone"), isOn: $indexer.enabled)
            if indexer.enabled {
                LabeledContent(String(localized: "Analysed")) {
                    HStack(spacing: 6) {
                        if indexer.running { ProgressView().controlSize(.mini) }
                        Text(String(localized: "\(indexer.analyzed.formatted()) of \(indexer.total.formatted())")).monospacedDigit()
                    }
                }
                // what the total is made of: the whole library = this iPhone + what only Drime has
                LabeledContent(String(localized: "On This iPhone")) {
                    Text(String(localized: "\(indexer.localAnalyzed.formatted()) of \(indexer.localTotal.formatted())")).monospacedDigit()
                }
                // People at a glance (to tell whether faces are found and recognised on this iPhone)
                LabeledContent(String(localized: "Faces")) {
                    let faces = FaceStore.shared.allFaces()
                    Text(String(localized: "\(faces.count.formatted()) found · \(faces.filter { $0.face.usable }.count.formatted()) recognisable · \(indexer.peopleShown.formatted()) people"))
                        .monospacedDigit()
                }
                // faces found before that are being recognised again (faces-only pass, also on battery)
                if let p = indexer.faceProgress {
                    LabeledContent(String(localized: "Recognising Faces")) {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(String(localized: "\(p.done.formatted()) of \(p.total.formatted())")).monospacedDigit()
                        }
                    }
                } else if indexer.facesDue > 0 {
                    LabeledContent(String(localized: "Faces Waiting")) {
                        Text(String(localized: "\(indexer.facesDue.formatted()) photos")).monospacedDigit()
                    }
                }
                LabeledContent(String(localized: "Only in Drime")) {
                    Text(String(localized: "\((indexer.analyzed - indexer.localAnalyzed).formatted()) of \((indexer.total - indexer.localTotal).formatted())"))
                        .monospacedDigit()
                }
            }
        } header: { Text(String(localized: "On-Device Search")) } footer: {
            Text(String(localized: "Search finds what is in your photos – things, places, text, receipts, documents, pets – using the iPhone’s Neural Engine. Nothing leaves the iPhone except a copy of the results in your Drime, so your other devices skip the work. The full library is analysed while the iPhone is charging; on battery only recent photos are. Faces found before are recognised again while the app is open, up to 600 photos at a time."))
        }
        .task { while !Task.isCancelled { indexer.refreshCounts(); try? await Task.sleep(for: .seconds(3)) } }
    }
}

/// The Drime connection: account, the folder this iPhone backs up to, re-check, disconnect.
private struct DrimeSection: View {
    @State private var engine = BackupEngine.shared
    @State private var connected = DrimeAPI.shared.isConnected
    @State private var folders: [String] = []
    @State private var confirmDisconnect = false
    @State private var usage: String?
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline

    var body: some View {
        @Bindable var engine = engine
        Section {
            if connected {
                LabeledContent("Drime", value: DrimeAccountStore.account?.email ?? "")
                if let usage { LabeledContent(String(localized: "Storage"), value: usage) }
                Picker(String(localized: "Folder"), selection: $engine.deviceFolder) {
                    let current = engine.deviceFolder.isEmpty ? DrimeLayout.defaultDeviceName : engine.deviceFolder
                    ForEach(Array(Set(folders + [current])).sorted(), id: \.self) { Text(verbatim: "\(BackupEngine.cameraUploads)/\($0)").tag($0) }
                }
                Button(String(localized: "Check Drime Again")) {
                    Task { try? await engine.reconcileIfDue(force: true); engine.start() }
                }
                .disabled(engine.running)
                Button(String(localized: "Disconnect Drime"), role: .destructive) { confirmDisconnect = true }
            } else {
                DrimeConnectForm {
                    connected = true
                    if !engine.enabled { engine.enabled = true }
                    engine.start()
                }
            }
        } header: { Text("Drime") } footer: {
            Text(String(localized: "Photos in an album go to Camera uploads › iPhone › album, everything else to Camera uploads › iPhone. Photos already in Drime are recognised by name, size and content hash and are not uploaded again."))
        }
        .task(id: connected) {
            guard connected else { return }
            folders = (try? await DrimeLayout.shared.deviceFolders()) ?? []
            if let u = try? await DrimeAPI.shared.usage() {
                usage = "\(ByteCountFormatter.string(fromByteCount: u.used, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: u.used + u.available, countStyle: .file))"
            }
        }
        .confirmationDialog(String(localized: "Disconnect Drime?"), isPresented: $confirmDisconnect, titleVisibility: .visible) {
            Button(String(localized: "Disconnect"), role: .destructive) {
                engine.cancel()
                ImmichClient.shared.logout()
                DrimeLayout.shared.reset()
                connected = false
            }
        } message: { Text(String(localized: "Your files stay in Drime. Photos that are only in Drime disappear from this app until you connect again.")) }
    }
}
