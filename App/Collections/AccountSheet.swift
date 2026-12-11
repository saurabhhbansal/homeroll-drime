import SwiftUI

/// Avatar in the Collections header and the account sheet: there is no account photo with Drime,
/// so a gradient circle with the first letter of the name.
struct AccountAvatar: View {
    let name: String
    var size: CGFloat = 44
    var body: some View {
        Circle().fill(LinearGradient(colors: [.blue, .purple], startPoint: .topLeading, endPoint: .bottomTrailing))
            .frame(width: size, height: size)
            .overlay {
                Text(String(name.prefix(1)).uppercased())
                    .font(.system(size: size * 0.43, weight: .semibold)).foregroundStyle(.white)
            }
            .accessibilityHidden(true)
    }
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
            AccountAvatar(name: displayName, size: 90)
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
