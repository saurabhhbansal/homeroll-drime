import SwiftUI

/// "Sync to Drime": which photos of an iCloud Shared Album are to be in Drime. All of them are selected the first time;
/// what is left out is remembered.
struct AlbumSyncPage: View {
    let id: String
    @Environment(\.dismiss) private var dismiss
    @State private var index = PhotoIndex.shared
    @State private var rows: [AlbumSync.Row] = []
    @State private var selected: Set<String> = []
    @State private var title = ""
    @State private var loaded = false
    @State private var asking = false

    private var sync: AlbumSync { .shared }
    /// In Drime now, and not wanted there any more
    private var leaving: [AlbumSync.Row] {
        let kept = Set(sync.album(id)?.kept.map(\.lid) ?? [])
        return rows.filter { kept.contains($0.id) && !selected.contains($0.id) }
    }
    private var new: [String] { rows.filter { $0.new && !selected.contains($0.id) }.map(\.id) }
    private var all: Bool { selected.count == rows.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                FitGrid(columns: 3) {
                    ForEach(rows) { r in
                        Button { toggle(r.id) } label: {
                            GridCell(asset: r.asset, selected: selected.contains(r.id))
                                .overlay(alignment: .topLeading) { badge(r) }
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected.contains(r.id) ? .isSelected : [])
                        .accessibilityIdentifier("albumSync.photo")
                    }
                }
            }
            .background(Color.appBackground)
            .overlay { if loaded, rows.isEmpty { ContentUnavailableView(String(localized: "No Photos"), systemImage: "photo.on.rectangle") } }
            .safeAreaBar(edge: .bottom) { if !rows.isEmpty { bottom } }
            .navigationTitle(selected.count == 1 ? String(localized: "1 Selected") : String(localized: "\(selected.count) Selected"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }.accessibilityLabel(String(localized: "Close"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Sync")) { if leaving.isEmpty { confirm() } else { asking = true } }
                        .buttonStyle(.glassProminent)
                        // (nothing selected of an album that is not synced yet)
                        .disabled(rows.isEmpty || selected.isEmpty && sync.album(id) == nil)
                        .accessibilityIdentifier("albumSync.go")
                }
            }
            .alert(leaving.count == 1 ? String(localized: "Remove 1 photo from Drime?") : String(localized: "Remove \(leaving.count) photos from Drime?"), isPresented: $asking) {
                Button("Cancel", role: .cancel) {}
                Button("Remove", role: .destructive) { confirm() }
            } message: {
                let last = leaving.filter(\.onlyInDrime).count
                Text(last > 0 ? String(localized: "They move to your Drime trash. \(last) of them are no longer in the shared album, so this is your last copy.")
                     : String(localized: "They move to your Drime trash and stay in the shared album."))
            }
        }
        .task { load() }
        .onChange(of: index.version) { load() }
    }

    @ViewBuilder private func badge(_ r: AlbumSync.Row) -> some View {
        if r.new || r.onlyInDrime {
            Text(r.new ? String(localized: "New") : String(localized: "Only in Drime"))
                .font(.system(size: 11, weight: .semibold)).foregroundStyle(.white)
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Capsule().fill(r.new ? Color.blue : Color.black.opacity(0.55)))
                .padding(5)
        }
    }

    private var bottom: some View {
        VStack(spacing: 10) {
            Text(all ? String(localized: "New photos in this album will be synced automatically.")
                 : String(localized: "Photos you leave out stay out. You’ll be notified when new ones are added."))
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
            HStack(spacing: 12) {
                Button(all ? "Deselect All" : "Select All") { selected = all ? [] : Set(rows.map(\.id)) }
                    .accessibilityIdentifier("albumSync.all")
                if !new.isEmpty, !all {
                    Button(String(localized: "Select \(new.count) New")) { selected.formUnion(new) }
                }
            }
            .buttonStyle(.glass)
        }
        .padding(.horizontal, 24).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
    }

    private func toggle(_ id: String) {
        Haptics.light()
        if selected.contains(id) { selected.remove(id) } else { selected.insert(id) }
    }

    private func load() {
        guard index.ready else { return }
        // (right after the start the album can still be on its way: an empty page is no choice of the owner)
        let fresh = sync.rows(id), first = rows.isEmpty
        title = index.sharedAlbum(id)?.title ?? sync.album(id)?.title ?? title
        if first { selected = sync.selected(id, fresh) }
        else {
            // photos that arrived while the page is open: selected if everything was
            let known = Set(rows.map(\.id)), here = Set(fresh.map(\.id)), every = all
            selected.formIntersection(here)
            if every { selected.formUnion(here.subtracting(known)) }
        }
        rows = fresh; loaded = true
    }

    private func confirm() {
        Haptics.success()
        sync.confirm(id, title: title, selected: selected)
        dismiss()
    }
}
