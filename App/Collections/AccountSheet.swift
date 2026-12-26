import SwiftUI
import PhotosUI

/// The account picture, like Apple's: a chosen photo, else a monogram – the first letter of the Drime e-mail on the
/// system's grey monogram gradient (as Contacts draws people without a photo).
struct AccountAvatar: View {
    let name: String
    var size: CGFloat = 44
    @AppStorage(AccountPhoto.key) private var photo: Data = Data()

    private var initial: String {
        let source = DrimeAccountStore.account?.email ?? name
        return String(source.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
    }

    var body: some View {
        Group {
            if !photo.isEmpty, let img = UIImage(data: photo) {
                Image(uiImage: img).resizable().scaledToFill()
            } else {
                LinearGradient(colors: [Color(white: 0.64), Color(white: 0.44)], startPoint: .top, endPoint: .bottom)
                    .overlay {
                        Text(initial).font(.system(size: size * 0.42, weight: .medium, design: .rounded)).foregroundStyle(.white)
                    }
            }
        }
        .frame(width: size, height: size)
        .clipShape(.circle)
        .accessibilityHidden(true)
    }
}

/// A newer version is there: a small mark on the profile picture, like the count on an app
struct UpdateMark: View {
    @State private var update = UpdateCheck.shared
    var body: some View {
        if update.newer != nil {
            Image(systemName: "arrow.down.circle.fill").font(.system(size: 18, weight: .bold))
                .symbolRenderingMode(.palette).foregroundStyle(.white, .red)
                .background(Circle().fill(Color(.systemBackground)).padding(-1.5))
                .offset(x: 3, y: -3)
                .accessibilityHidden(true)
        }
    }
}

/// The picture chosen in the account sheet (small JPEG; only on this iPhone).
enum AccountPhoto {
    static let key = "account.photo"
}

/// The space the library's photos and videos take in Drime (originals, Live Photo motion and edits in "Camera uploads",
/// as of the last listing) – not the whole Drime account.
enum PhotoStorage {
    static func text(_ c: LibraryCounts) -> String {
        c.drimeFiles > 0 ? size(c.drimeBytes) : "–"
    }
    /// Counted like Drime does (1 TB = 1024 GB), so that a plan has the size it was sold with
    static func size(_ b: Int64) -> String { ByteCountFormatter.string(fromByteCount: b, countStyle: .binary) }
}

/// Like the account sheet in Photos (tap on the avatar): large detent only, no title, a floating glass ✕, a header with
/// the avatar, the name and "N Photos, M Videos". The Drime account stands under the name. Below it one row per subject, each with
/// how it stands; every setting has exactly one place, and an ⓘ where its name doesn't say enough. What is about the app itself
/// is on a page of its own; Disconnect comes last.
struct AccountSheet: View {
    let name: String
    /// Reloads Collections and the timeline
    let refresh: () async -> Void
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.dismiss) private var dismiss
    @State private var index = PhotoIndex.shared
    @State private var engine = BackupEngine.shared
    @State private var drime = DrimeConnection.shared
    @State private var indexer = VisionIndexer.shared
    @State private var optimize = OptimizeStorage.shared
    @State private var inbox = ShareInboxSender.shared
    @State private var photoItem: PhotosPickerItem?
    @State private var refreshing = false

    /// The signed-in Drime account
    private var email: String? {
        #if DEBUG && targetEnvironment(simulator)
        if let e = ProcessInfo.processInfo.environment["HR_ACCOUNT_SAMPLE"] { return e }
        #endif
        return drime.connected || drime.needsReconnect ? DrimeAccountStore.account?.email : nil
    }

    private var displayName: String { name.isEmpty ? app.userName : name }

    var body: some View {
        NavigationStack {
            List {
                Section { header }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                UpdateBanner()
                Section {
                    NavigationLink { BackupPage() } label: { LabeledContent("Backup", value: engine.shortState) }
                        .accessibilityIdentifier("account.backup")
                    NavigationLink { StoragePage() } label: { LabeledContent("Storage", value: storage) }
                        .accessibilityIdentifier("account.storage")
                    NavigationLink { SearchAnalysisPage() } label: { LabeledContent("Search & People", value: indexer.shortState) }
                        .accessibilityIdentifier("account.search")
                    AgentRow()
                }
                ViewOptionsSection()
                Section {
                    NavigationLink("About Fotos") { AboutPage() }.accessibilityIdentifier("account.about")
                }
                if inbox.waiting > 0 { Section { LabeledContent("Shared Items Waiting", value: inbox.waiting.formatted()) } }
                if drime.connected || RestoreOriginals.shared.active || RestoreOriginals.isSample {
                    Section {
                        NavigationLink { RestorePage() } label: { LabeledContent("Restore Originals", value: RestoreOriginals.shared.active ? "In Progress" : "") }
                            .accessibilityIdentifier("account.restore")
                    }
                }
                DrimeSignInSection()
                if drime.connected || drime.needsReconnect || email != nil { DisconnectSection { dismiss() } }
            }
            .listStyle(.insetGrouped)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
        }
        .presentationDetents([.large])
        .task { inbox.count(); await engine.refreshPending(); indexer.refreshCounts() }
    }

    private var storage: String {
        optimize.auto && !optimize.ready.isEmpty ? "\(ByteCountFormatter.string(fromByteCount: optimize.readyBytes, countStyle: .file)) to Free Up" : ""
    }

    /// Avatar ≈ 90 pt, name 28 pt bold, counts 15 pt semibold, centred.
    private var header: some View {
        VStack(spacing: 0) {
            // tap the picture to choose one from Photos, like the Apple ID picture
            PhotosPicker(selection: $photoItem, matching: .images) { AccountAvatar(name: displayName, size: 90) }
                .buttonStyle(.plain)
                .accessibilityLabel(String(localized: "Choose Photo"))
                .onChange(of: photoItem) { _, item in
                    Task {
                        guard let item, let d = try? await item.loadTransferable(type: Data.self),
                              let src = CGImageSourceCreateWithData(d as CFData, nil),
                              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                                                                    kCGImageSourceCreateThumbnailWithTransform: true,
                                                                                    kCGImageSourceThumbnailMaxPixelSize: 360] as CFDictionary),
                              let jpg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.85) else { return }
                        UserDefaults.standard.set(jpg, forKey: AccountPhoto.key)
                    }
                }
            if !(UserDefaults.standard.data(forKey: AccountPhoto.key) ?? Data()).isEmpty {
                Button(String(localized: "Remove Photo"), role: .destructive) { UserDefaults.standard.removeObject(forKey: AccountPhoto.key) }
                    .font(.footnote).padding(.top, 6)
            }
            Text(displayName).font(.system(size: 28, weight: .bold)).lineLimit(1).minimumScaleFactor(0.6)
                .padding(.top, 14)
            if let email { account(email) }
            Group {
                if index.ready {
                    let photos = index.counts.photos, videos = index.counts.videos
                    Text(verbatim: (photos == 1 ? String(localized: "1 Photo") : String(localized: "\(photos.formatted()) Photos")) + ", "
                         + (videos == 1 ? String(localized: "1 Video") : String(localized: "\(videos.formatted()) Videos")))
                } else {
                    Text(String(localized: "\(timeline.totalCount.formatted()) Objekte auf deinem Server"))
                }
            }
            .font(.system(size: 15, weight: .semibold))
            .contentTransition(.opacity)
            .padding(.top, 12)
        }
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity)
        .padding(.bottom, 8)
    }

    /// The Drime account, and beside it the button that looks for what is new there. The address stays in the middle.
    private func account(_ email: String) -> some View {
        HStack(spacing: 2) {
            Color.clear.frame(width: 32, height: 1)
            Text(verbatim: email).font(.subheadline).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            Button {
                guard !refreshing else { return }
                Haptics.selection()
                refreshing = true
                Task { await refresh(); refreshing = false }
            } label: {
                Image(systemName: "arrow.clockwise").font(.system(size: 14, weight: .semibold))
                    .symbolEffect(.rotate, options: .repeat(.continuous), isActive: refreshing)
                    .frame(width: 32, height: 32).contentShape(.circle)
            }
            .buttonStyle(.borderless)
            .padding(.vertical, -6)
            .accessibilityLabel("Refresh Library").accessibilityIdentifier("account.refresh")
        }
        .padding(.top, 5).padding(.horizontal, 20)
    }
}

/// The last thing in the menu
private struct DisconnectSection: View {
    let done: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var confirm = false
    /// Originals that are not in Photos
    @State private var missing = 0

    private var text: String {
        var text = "Your files stay in Drime. Photos that are only in Drime disappear from this app until you connect again."
        if missing > 0 { text = "The originals of \(missing.formatted()) photos and videos are only in Drime. Use Restore Originals first if you want them back on this device.\n\n" + text }
        guard DrimeConnection.shared.signedIn else { return text }
        return text + " This also ends the sign-in of this app on your other devices."
    }

    var body: some View {
        Section {
            Button("Disconnect Drime…", role: .destructive) { missing = RestoreOriginals.shared.missing; confirm = true }
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("drime.disconnect")
                .confirmationDialog("Disconnect Drime?", isPresented: $confirm, titleVisibility: .visible) {
                    Button("Disconnect", role: .destructive) {
                        BackupEngine.shared.cancel()
                        ImmichClient.shared.logout()
                        DrimeLayout.shared.reset()
                        done()
                        DrimeConnection.shared.refresh()
                    }
                    Button("Disconnect and Erase Previews", role: .destructive) { BackupEngine.shared.cancel(); app.signOut(timeline) }
                    Button("Cancel", role: .cancel) {}
                } message: { Text(verbatim: text) }
        }
    }
}
