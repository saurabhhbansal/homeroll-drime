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

/// The picture chosen in the account sheet (small JPEG; only on this iPhone).
enum AccountPhoto {
    static let key = "account.photo"
}

/// Like the account sheet in Photos (tap on the avatar): large detent only, no title, a floating glass ✕, a header
/// with the avatar, the name and "N Photos, M Videos", then inset-grouped settings. Holds what the avatar menu
/// offered before (Backup, Shared Library, Refresh, Sign Out, version) and the app settings (appearance, view options).
struct AccountSheet: View {
    let name: String
    /// Reloads Collections and the timeline (formerly "Refresh" in the avatar menu).
    let refresh: () async -> Void
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.dismiss) private var dismiss
    @State private var stats: (images: Int, videos: Int)?
    @State private var showBackup = false
    @State private var showShared = false
    @State private var confirmSignOut = false
    @State private var refreshing = false
    @State private var photoItem: PhotosPickerItem?

    private var displayName: String { name.isEmpty ? app.userName : name }

    var body: some View {
        NavigationStack {
            List {
                Section { header }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                Section("Drime") {
                    row(String(localized: "Backup")) { showBackup = true }
                    row(String(localized: "Geteilte Mediathek")) { showShared = true }
                }
                AppearanceSection()
                ViewOptionsSection()
                Section {
                    Button {
                        guard !refreshing else { return }
                        refreshing = true
                        Task { await refresh(); stats = await ImmichClient.shared.statistics() ?? stats; refreshing = false }
                    } label: {
                        HStack {
                            Text(String(localized: "Aktualisieren")).foregroundStyle(.primary)
                            Spacer()
                            if refreshing { ProgressView() }
                        }
                        .contentShape(.rect)
                    }
                    // Abmelden löscht Offline-Vorschauen und Zwischenspeicher → vorher nachfragen
                    Button(String(localized: "Abmelden"), role: .destructive) { confirmSignOut = true }
                } footer: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(String(localized: "\(timeline.totalCount.formatted()) Objekte auf deinem Server"))
                        Text(verbatim: "HomeRoll \(AppInfo.version)")   // installierte Version (GitHub-Issue #12)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button(role: .close) { dismiss() } }
            }
            .confirmationDialog(String(localized: "Abmelden"), isPresented: $confirmSignOut, titleVisibility: .visible) {
                Button(String(localized: "Abmelden"), role: .destructive) { app.signOut(timeline) }
                Button(String(localized: "Abbrechen"), role: .cancel) {}
            }
        }
        .presentationDetents([.large])
        .sheet(isPresented: $showBackup) { BackupView() }
        .sheet(isPresented: $showShared) { SharedLibraryView() }
        .task { stats = await ImmichClient.shared.statistics() }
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
            Group {
                if let stats {
                    Text(String(localized: "\(stats.images.formatted()) Photos, \(stats.videos.formatted()) Videos"))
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

    /// A row that opens another screen (text and a grey chevron, like the rows in Photos' account sheet).
    private func row(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(.tertiary)
            }
            .contentShape(.rect)
        }
    }
}
