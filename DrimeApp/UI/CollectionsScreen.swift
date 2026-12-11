import SwiftUI
import UIKit
import Photos
import PhotosUI

struct CollectionsScreen: View {
    let store: LibraryStore

    @State private var membership: [String: Set<String>] = [:]
    @State private var membershipRevision: UUID?
    private let albumLoader = GalleryLoader()

    private var albums: [String] {
        let local = membershipRevision == store.galleryRevision ? Set(membership.keys) : []
        let remote = store.items.filter { $0.local == nil }.flatMap { item in
            item.record?.manifest.info.albums.map(\.title) ?? []
        }
        return local.union(remote).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Library") {
                    NavigationLink {
                        LibraryScreen(store: store, favoriteOnly: true)
                    } label: { Label("Favorites", systemImage: "heart") }
                    NavigationLink {
                        LibraryScreen(store: store, mediaFilter: .image)
                    } label: { Label("Photos", systemImage: "photo") }
                    NavigationLink {
                        LibraryScreen(store: store, mediaFilter: .video)
                    } label: { Label("Videos", systemImage: "video") }
                }
                if !albums.isEmpty {
                    Section("Albums") {
                        ForEach(albums, id: \.self) { album in
                            NavigationLink {
                                LibraryScreen(store: store, album: album, albumMembers: membership[album] ?? [])
                            } label: { Label(album, systemImage: "rectangle.stack") }
                        }
                    }
                }
                Section {
                    NavigationLink {
                        HiddenScreen(store: store)
                    } label: { Label("Hidden", systemImage: "lock") }
                }
            }
            .navigationTitle("Collections")
        }
        .task(id: store.galleryRevision) {
            let revision = store.galleryRevision
            let visible = Set(store.items.compactMap { $0.local?.localIdentifier })
            guard let loaded = try? await albumLoader.albumMembership(visible: visible),
                  !Task.isCancelled, revision == store.galleryRevision else { return }
            membership = loaded
            membershipRevision = revision
        }
    }
}

struct BackupScreen: View {
    let store: LibraryStore
    @State private var token = ""
    @State private var root = ""
    @State private var showDisconnect = false
    @AppStorage("auto-backup") private var autoBackup = false
    @AppStorage("auto-videos") private var autoVideos = false
    @AppStorage("cellular") private var cellular = false
    @AppStorage("icloud-originals") private var icloud = false
    @AppStorage("proxy-edge") private var edge = 1440
    @AppStorage("proxy-quality") private var quality = 0.75
    @AppStorage("vault-timeout") private var timeout = 120.0
    @AppStorage("last-backup") private var lastBackup = 0.0

    var body: some View {
        NavigationStack {
            Form {
                Section("Drime") {
                    if let email = store.email {
                        LabeledContent("Account", value: email)
                        LabeledContent("Folder", value: store.rootName)
                        if let quota = store.quota {
                            LabeledContent("Used", value: quota.used.formatted(.byteCount(style: .file)))
                            LabeledContent("Available", value: quota.available.formatted(.byteCount(style: .file)))
                        }
                        Button("Refresh Cloud Library") { store.syncCloud() }
                        Button("Disconnect", role: .destructive) { showDisconnect = true }
                    } else {
                        SecureField("Personal API token", text: $token)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .accessibilityIdentifier("drimeToken")
                        TextField("Drime folder", text: $root)
                        Button("Test Connection and Connect") {
                            store.connect(token, root: root)
                            token = ""
                        }
                        .disabled(!store.hasSecureStorage || token.isEmpty || store.progress != nil)
                        if !store.hasSecureStorage {
                            Text("Drime and Hidden require access to the iOS Keychain. If you sideloaded CloudRoll, check the signing setup.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        Text("Create a personal token in Drime Settings › Developers with file and folder access for your own account.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Section("Original Backup") {
                    if let progress = store.progress, progress != "Working in Hidden" {
                        LabeledContent(progress) { ProgressView() }
                        Button("Pause") { store.pause() }
                    }
                    if let status = store.status { Text(status).font(.footnote) }
                    if lastBackup > 0 {
                        LabeledContent("Last verified batch", value: Date(timeIntervalSince1970: lastBackup).formatted())
                    }
                    Button("Back Up Accessible Originals") { store.backUp(store.items.filter { $0.local != nil && !$0.proxied }) }
                        .disabled(!store.connected || store.progress != nil || store.items.isEmpty)
                    Toggle("Back Up Automatically While Active", isOn: $autoBackup)
                        .onChange(of: autoBackup) { _, enabled in
                            if enabled { store.resumeAutoBackup() }
                            else { store.pause() }
                        }
                    Toggle("Include Videos in Automatic Backup", isOn: $autoVideos)
                    if autoBackup { Button("Resume Automatic Backup") { store.resumeAutoBackup() } }
                    Toggle("Allow Cellular for Drime", isOn: $cellular)
                        .disabled(store.connected)
                    Toggle("Allow iCloud Original Retrieval", isOn: $icloud)
                    Text("Backups run while CloudRoll is active. Choose cellular access before connecting. The app uses the original resource bytes from Photos.")
                        .font(.footnote).foregroundStyle(.secondary)
                    if store.authorization == .limited || store.authorization == .denied {
                        Button("Manage Photos Permissions") {
                            if let settings = URL(string: UIApplication.openSettingsURLString) {
                                UIApplication.shared.open(settings)
                            }
                        }
                    } else if store.authorization == .notDetermined {
                        Button("Allow Photos Access") { store.requestPhotos() }
                    }
                }
                Section("Optimize Storage") {
                    Picker("Maximum Long Edge", selection: $edge) {
                        Text("720 pixels").tag(720)
                        Text("1440 pixels").tag(1440)
                        Text("2048 pixels").tag(2048)
                    }
                    Slider(value: $quality, in: 0.35...0.95) { Text("HEIC Quality") }
                    LabeledContent("Quality", value: quality.formatted(.percent.precision(.fractionLength(0))))
                    Text("Open an archived still image and choose Create Optimized Copy. Review removal separately after CloudRoll verifies the copy.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                Section("Hidden") {
                    Picker("Lock After Inactivity", selection: $timeout) {
                        Text("30 seconds").tag(30.0)
                        Text("2 minutes").tag(120.0)
                        Text("5 minutes").tag(300.0)
                    }
                    NavigationLink("Open Hidden") { HiddenScreen(store: store) }
                }
            }
            .navigationTitle("Backup & Storage")
            .onAppear { root = store.rootName }
            .confirmationDialog("Disconnect Drime?", isPresented: $showDisconnect, titleVisibility: .visible) {
                Button("Remove Token From This Device", role: .destructive) { store.disconnect() }
            } message: { Text("CloudRoll leaves your backups and vault in Drime.") }
        }
    }
}

struct HiddenScreen: View {
    let store: LibraryStore
    @State private var confirmation = ""
    @State private var recovery = ""
    @State private var showRecovery = false
    @State private var selection: PhotosPickerItem?
    @State private var chosen: PrivateItem?

    var body: some View {
        Group {
            if store.unlocked {
                List {
                    if let status = store.privateStatus { Text(status).font(.footnote) }
                    if let progress = store.progress, progress == "Working in Hidden" {
                        LabeledContent("Working in Hidden") { ProgressView() }
                        Button("Pause") { store.pause() }
                    }
                    Section {
                        PhotosPicker(selection: $selection, matching: .images, preferredItemEncoding: .current) {
                            Label("Import From System Picker", systemImage: "photo.badge.plus")
                        }
                        Text("Use the system picker to select from Apple Hidden when available. CloudRoll archives the selected representation and asks you to keep the source when full original fidelity is unverified.")
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    let pending = store.pendingPrivateSources()
                    if !pending.isEmpty {
                        Section("Pending Archive") {
                            ForEach(pending, id: \.localIdentifier) { asset in
                                Button {
                                    store.retryPrivate(asset)
                                } label: {
                                    Label(asset.creationDate?.formatted() ?? "Retry Private Archive", systemImage: "arrow.clockwise")
                                }
                            }
                            Text("Retry interrupted archives while their original sources are accessible in Photos.")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    Section("Archived Items") {
                        if store.vaultItems.isEmpty { Text("No archived items").foregroundStyle(.secondary) }
                        ForEach(store.vaultItems) { item in
                            Button {
                                store.touchVault()
                                chosen = item
                            } label: {
                                VStack(alignment: .leading) {
                                    Text(item.resources.first?.descriptor.filename ?? "Archived Item")
                                    Text(item.fullSource ? "Verified resources" : "Picker rendition")
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        if store.vaultMore { Button("Load More") { store.moreVault() } }
                    }
                }
                .sheet(item: $chosen) { item in
                    if store.unlocked { HiddenDetail(store: store, item: item) }
                }
            } else {
                Form {
                    Section {
                        if let status = store.privateStatus { Text(status).font(.footnote) }
                        if store.progress == "Working in Hidden" { ProgressView() }
                        Button("Unlock With Biometrics", systemImage: "faceid") { store.unlock() }
                        Button("Recover Vault", systemImage: "key") { showRecovery = true }
                        Button("Set Up Recovery Code") { store.generateRecoveryCode() }
                            .disabled(!store.connected)
                    }
                    if let code = store.vaultSetupCode {
                        Section("Save Your Recovery Code") {
                            Text(code).monospaced().font(.body)
                                .lineLimit(nil)
                                .privacySensitive()
                            Text("Save this in your password manager or another secure place. You need it to recover after losing this device or changing biometrics. Drime receives only the encrypted recovery envelope.")
                                .font(.footnote)
                            SecureField("Enter the saved code", text: $confirmation)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                            Button("Confirm Code and Enable Hidden") {
                                store.enableVault(confirmation: confirmation)
                                confirmation = ""
                            }.disabled(confirmation.isEmpty || store.progress != nil)
                        }
                    }
                    if showRecovery {
                        Section("Recover Existing Vault") {
                            SecureField("Recovery code", text: $recovery)
                                .autocorrectionDisabled().textInputAutocapitalization(.never)
                            Button("Recover on This Device") {
                                store.recover(recovery)
                                recovery = ""
                                showRecovery = false
                            }.disabled(recovery.isEmpty || store.progress != nil)
                        }
                    }
                }
            }
        }
        .navigationTitle("Hidden")
        .toolbar {
            if store.unlocked {
                ToolbarItem(placement: .topBarTrailing) { Button("Lock", systemImage: "lock") { store.lock() } }
            }
        }
        .onChange(of: store.unlocked) { _, open in
            if !open { chosen = nil; selection = nil; recovery = ""; confirmation = "" }
        }
        .onChange(of: store.vaultSetupCode) { _, code in if code == nil { confirmation = "" } }
        .onChange(of: selection) { _, next in
            if let next, store.unlocked {
                store.importPicker(next)
                selection = nil
            }
        }
    }
}

private struct HiddenDetail: View {
    let store: LibraryStore
    let item: PrivateItem
    @State private var image: UIImage?
    @State private var failure: String?
    @State private var approveDeletion = false
    @State private var approveUnhide = false
    @State private var approveExport = false
    @State private var zoom: CGFloat = 1
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Group {
                        if let image {
                            ZoomScroll(ratio: image.size.width / max(1, image.size.height),
                                       pixelWidth: image.size.width, scale: $zoom, onTap: {}) {
                                Image(uiImage: image).resizable().scaledToFit().privacySensitive()
                            }.frame(height: 350)
                        } else if let failure {
                            ContentUnavailableView("Preview Unavailable", systemImage: "lock",
                                description: Text(failure))
                        } else {
                            ProgressView("Authenticating original")
                                .frame(maxWidth: .infinity, minHeight: 220)
                        }
                    }
                    if !item.fullSource {
                        Text("Picker rendition only. Keep the original in Apple Photos.")
                    } else if item.localSource != nil {
                        Text("Vault backed up. Review Photos and Recently Deleted for remaining copies.")
                    }
                    if item.priorNormalArchive {
                        Text("Earlier normal copies may still be readable in Drime, its trash or history, and on other devices. Cleanup is pending.")
                    }
                    if item.fullSource, item.localSource != nil {
                        Button("Request Removal From Photos", role: .destructive) { approveDeletion = true }
                    }
                    if item.fullSource {
                        Button("Create a Normal Archive Copy") { approveUnhide = true }
                    }
                    Button("Export Archived Files") { approveExport = true }
                    Text("Screenshots and screen recordings can capture displayed images.")
                        .font(.footnote).foregroundStyle(.secondary)
                }.padding()
            }
            .navigationTitle("Hidden Item")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            .task(id: item.id) {
                do {
                    let loaded = try await store.vaultImage(item, edge: 2800)
                    try Task.checkCancellation()
                    if store.unlocked { image = loaded }
                } catch {
                    if !Task.isCancelled {
                        failure = "The original could not be displayed. Vault video playback and still previews over 32 MiB are unavailable."
                    }
                }
            }
            .onDisappear { image = nil }
            .onChange(of: store.unlocked) { _, open in
                if !open { image = nil; dismiss() }
            }
            .alert("Request Photos removal?", isPresented: $approveDeletion) {
                Button("Keep Source", role: .cancel) {}
                Button("Verify and Request Removal", role: .destructive) {
                    dismiss()
                    store.requestVaultRemoval(item)
                }
            } message: {
                Text("CloudRoll authenticates the archive and checks the current source bytes first. iCloud Photos may sync the removal. Recently Deleted may retain the source for up to 30 days.")
            }
            .alert("Export outside Hidden?", isPresented: $approveExport) {
                Button("Cancel", role: .cancel) {}
                Button("Authenticate and Export") {
                    dismiss()
                    store.exportPrivate(item)
                }
            } message: {
                Text("Exported files leave vault protection. Apps and recipients that receive them may store or copy them.")
            }
            .alert("Leave vault protection?", isPresented: $approveUnhide) {
                Button("Cancel", role: .cancel) {}
                Button("Create Normal Copy") {
                    dismiss()
                    store.unhideCopy(item)
                }
            } message: {
                Text("The original resources and metadata will be readable in your normal Drime archive. The encrypted copy will remain in Hidden.")
            }
        }
    }
}
