import SwiftUI

extension Notification.Name {
    /// Nach jeder Album-Änderung (anlegen, umbenennen, löschen, Fotos rein/raus) – Sammlungen laden neu.
    static let albumsChanged = Notification.Name("albumsChanged")
}

/// Albumnamen für angepinnte Alben (PinItem kennt nur die ID).
enum AlbumNames {
    nonisolated(unsafe) static var byID: [String: String] = [:]
    /// key photos, so that an album's page opens with its picture
    nonisolated(unsafe) static var covers: [String: String] = [:]
    /// the albums' order in Photos
    nonisolated(unsafe) static var position: [String: Int] = [:]
    static func update(_ albums: [AlbumDTO]) {
        byID = Dictionary(albums.map { ($0.id, $0.albumName) }, uniquingKeysWith: { x, _ in x })
        remember(albums)
    }
    static func remember(_ albums: [AlbumDTO]) {
        for a in albums { covers[a.id] = a.albumThumbnailAssetId }
    }
}

/// Order of the album list ("…" in Albums), as in Photos. `newest` and `oldest` are only read (chosen in older versions).
enum AlbumSort: String, Identifiable {
    case created, modified, name, custom, newest, oldest
    static let offered: [AlbumSort] = [.created, .modified, .name, .custom]
    var id: String { rawValue }
    var title: String {
        switch self {
        case .created: "Sort by Date Created"; case .modified: "Sort by Date Modified"
        case .name: "Sort by Name"; case .custom: "Sort by Custom Order"
        case .newest: "Newest First"; case .oldest: "Oldest First"
        }
    }
    func apply(_ l: [AlbumDTO]) -> [AlbumDTO] {
        switch self {
        case .created: return l.sorted { ($0.createdAt ?? "") > ($1.createdAt ?? "") }
        case .modified: return l.sorted { ($0.updatedAt ?? "") > ($1.updatedAt ?? "") }
        case .name: return l.sorted { $0.albumName.localizedStandardCompare($1.albumName) == .orderedAscending }
        case .custom:
            let p = AlbumNames.position
            return l.enumerated().sorted { (p[$0.element.id] ?? .max, $0.offset) < (p[$1.element.id] ?? .max, $1.offset) }.map(\.element)
        case .newest: return l.sorted { ($0.endDate ?? "") > ($1.endDate ?? "") }
        case .oldest: return l.sorted { ($0.endDate ?? "") < ($1.endDate ?? "") }
        }
    }
}

@MainActor
enum AlbumActions {
    static func changed() { NotificationCenter.default.post(name: .albumsChanged, object: nil) }

    static func rename(_ id: String, _ name: String) async {
        try? await ImmichClient.shared.updateAlbum(id, ["albumName": name]); changed()
    }
    static func delete(_ id: String) async {
        guard (try? await ImmichClient.shared.deleteAlbum(id)) != nil else { Haptics.error(); changed(); return }
        Haptics.success(); changed()
    }
    static func setCover(_ id: String, _ asset: String) async {
        try? await ImmichClient.shared.updateAlbum(id, ["albumThumbnailAssetId": asset]); changed()
    }
    static func add(_ id: String, _ ids: [String]) async {
        try? await ImmichClient.shared.addToAlbum(id, ids); changed()
    }
    static func remove(_ id: String, _ ids: [String]) async {
        try? await ImmichClient.shared.removeFromAlbum(id, ids); changed()
    }
    /// Asks first how: a link, people, or copies of everything.
    static func share(_ ref: AlbumRef, app: AppModel) async {
        let ids = ((try? await ImmichClient.shared.albumAssets(ref.id)) ?? []).map(\.id)
        guard !ids.isEmpty else { return }
        app.sheet = .shareAlbum(ref, ids)
    }
}

// MARK: - Album-Ansicht

/// Ein Album: the shared collection page (`AssetGridScreen`) plus the album's own menu, order, key photo and contents.
struct AlbumScreen: View {
    let ref: AlbumRef
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var assets: [Asset]?
    @State private var info: AlbumDTO?
    /// erstes Laden eines großen Albums läuft noch (Überschrift zeigt dann die Gesamtzahl)
    @State private var loadingRest = false
    @State private var picker = false
    /// sheets and questions of an album shared through Drime
    @State private var sharing: SharedAlbumStep?
    /// picking photos for an iCloud Shared Album
    @State private var posting = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false
    @State private var showMap = false
    @State private var markers: [MapMarkerDTO] = []

    private var name: String { info?.albumName ?? ref.name }
    /// iCloud Shared Album: PhotoKit can't change it – no removing, renaming or deleting; adding through Apple's sheet (`AlbumPosts`)
    private var readOnly: Bool { info?.shared == true || PhotoIndex.shared.sharedAlbum(ref.id) != nil }
    private var ascending: Bool { (info?.order ?? "asc") == "asc" }
    private var sorted: [Asset] { CollectionOrder.sorted(assets ?? [], newestFirst: !ascending) }
    /// The tile this page zooms out of shows the same photo, so it is there from the first frame.
    private var cover: String? { info?.albumThumbnailAssetId ?? AlbumNames.covers[ref.id] }

    private var actions: AlbumGridActions {
        var a = AlbumGridActions(newestFirst: newestFirst, setCover: { setCover($0) })
        if !readOnly {
            a.remove = { remove($0) }
            a.add = { picker = true }
        } else {
            // shared through Drime: what this person may take out or add (an iCloud Shared Album: only add)
            let id = ref.id
            a.remove = { sharing = .remove($0) }
            a.canRemove = { ids in !ids.isEmpty && SharedAlbums.shared.removable(ids, from: id).count == ids.count }
            if SharedAlbums.shared.canAdd(id) { a.add = { sharing = .add } }
            else if AlbumPosts.icloud(id) != nil { a.add = { posting = true } }
            a.status = AlbumPosts.shared.status(id)
        }
        return a
    }

    /// Each album keeps its own order.
    private var newestFirst: Binding<Bool> {
        Binding(get: { !ascending }, set: { newest in
            info?.order = newest ? "desc" : "asc"
            Task { try? await ImmichClient.shared.updateAlbum(ref.id, ["order": newest ? "desc" : "asc"]); await load() }
        })
    }

    var body: some View {
        AssetGridScreen(title: name, subtitle: AlbumSync.shared.status(ref.id) ?? "", assets: assets ?? [], loading: assets == nil, total: loadingRest ? info?.assetCount : nil,
                        cover: cover,
                        menu: AnyView(Menu { albumMenu } label: { Image(systemName: "ellipsis") }
                            .accessibilityLabel(String(localized: "More")).accessibilityIdentifier("album.more")),
                        onRemove: { id in assets?.removeAll { $0.id == id } }, album: actions)
        .task { await load() }
        .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in Task { await load() } }
        .onChange(of: app.selecting) { _, on in if !on { Task { await load() } } }
        .onChange(of: app.viewer == nil) { _, closed in if closed { Task { await load() } } }
        .sheet(isPresented: $picker) {
            PhotoPicker(exclude: Set((assets ?? []).map(\.id))) { ids in
                Task { await AlbumActions.add(ref.id, ids) }
                app.toast(ids.count == 1 ? String(localized: "1 Objekt hinzugefügt") : String(localized: "\(ids.count) Objekte hinzugefügt"))
            }
        }
        .alert(String(localized: "Album umbenennen"), isPresented: $renaming) {
            TextField(String(localized: "Titel"), text: $newName)
            Button(String(localized: "Sichern")) { let n = newName; Task { await AlbumActions.rename(ref.id, n) } }
            Button(String(localized: "Abbrechen"), role: .cancel) {}
        }
        .confirmationDialog(String(localized: "Möchtest du das Album „\(name)“ wirklich löschen?"), isPresented: $confirmDelete, titleVisibility: .visible) {
            Button(String(localized: "Album löschen"), role: .destructive) {
                Task { await AlbumActions.delete(ref.id) }
                app.toast(String(localized: "Album gelöscht")); dismiss()
            }
        } message: { Text(String(localized: "Die Fotos und Videos bleiben in deiner Mediathek.")) }
        .navigationDestination(isPresented: $showMap) { MapScreen(markers: markers) }
        .addsToSharedAlbum(ref.id, isPresented: $posting) { Task { await load() } }
        .sharedAlbumSteps(ref.id, step: $sharing) { dismiss() }
    }

    /// Seitenweise wie bei Personen (GitHub #70): große Alben zeigen die ersten Fotos sofort.
    private func load() async {
        Task {
            if let found = (try? await ImmichClient.shared.albums())?.first(where: { $0.id == ref.id }) { info = found }
            else if let found = try? await ImmichClient.shared.album(ref.id) { info = found }   // shared album
        }
        if assets == nil { loadingRest = true }
        defer { loadingRest = false }
        var fresh: [Asset] = [], shown = false
        do {
            try await ImmichClient.shared.searchStream(filter: ["albumIds": ["any": [ref.id]]], order: ascending ? "asc" : "desc") { page in
                fresh += page.map(\.asset)
                // beim ersten Öffnen sofort zeigen; beim Auffrischen erst die fertige Liste tauschen (kein Springen)
                if assets == nil || shown { assets = fresh; shown = true }
            }
            assets = fresh
        } catch { if assets == nil { assets = [] } }
    }

    private func setCover(_ a: Asset) {
        Haptics.light()
        Task { await AlbumActions.setCover(ref.id, a.id) }
        app.toast(String(localized: "Schlüsselfoto festgelegt"))
    }

    private func remove(_ ids: [String]) {
        let gone = Set(ids)
        withAnimation(.snappy) { assets?.removeAll { gone.contains($0.id) } }
        Task { await AlbumActions.remove(ref.id, ids) }
        app.toast(ids.count == 1 ? String(localized: "Aus Album entfernt") : String(localized: "\(ids.count) aus Album entfernt"))
    }

    // MARK: Menüs

    @ViewBuilder private var albumMenu: some View {
        // Photos' menu of an album: Share, Show Map, Slideshow | what changes the album | Delete
        Section {
            Button("Share", systemImage: "square.and.arrow.up") {
                app.sheet = .shareAlbum(AlbumRef(id: ref.id, name: name), sorted.map(\.id))
            }
            .disabled(sorted.isEmpty || loadingRest)
            .accessibilityIdentifier("album.share")
            Button("Show Map", systemImage: "map") {
                Task {
                    markers = (try? await ImmichClient.shared.albumMarkers(ref.id)) ?? []
                    if markers.isEmpty { app.toast(String(localized: "Keine Fotos mit Ort in diesem Album")) } else { showMap = true }
                }
            }
            Button("Start Slideshow", systemImage: "play.rectangle") { app.sheet = .slideshow(sorted) }.disabled(sorted.isEmpty)
            Button("Play as Memory", systemImage: "play.rectangle.on.rectangle") {
                let picked = MemoryEngine.curate(sorted, max: 60)
                if let key = info?.albumThumbnailAssetId.flatMap({ id in picked.first { $0.id == id } }) ?? MemoryEngine.keyPhoto(picked) {
                    app.memory = Memory(id: "album-\(ref.id)", title: name, subtitle: MemoryEngine.range(picked), assets: picked,
                                        key: key, date: picked.last?.date ?? Date())
                } else { app.toast(String(localized: "Zu wenige Fotos für einen Rückblick")) }
            }
            .disabled(sorted.filter(\.isImage).count < 3)
        }
        Section {
            if readOnly {
                if AlbumPosts.icloud(ref.id) != nil {
                    Button("Add Photos", systemImage: "plus") { posting = true }
                        .accessibilityIdentifier("album.post")
                }
                Button("Save All to Library", systemImage: "square.and.arrow.down") {
                    let ids = sorted.map(\.id)
                    Task { await SharedItems.save(ids, app: app) }
                }
                .disabled(sorted.isEmpty)
            } else {
                Button("Add Photos", systemImage: "plus") { picker = true }
                Button("Rename Album", systemImage: "pencil") { newName = name; renaming = true }
                ExcludeToggle(id: ref.id, app: app)
            }
        }
        SharedAlbumMenu(id: ref.id, step: $sharing)
        if !readOnly {
            Section { Button("Delete Album", systemImage: "trash", role: .destructive) { confirmDelete = true } }
        }
    }
}

/// In the menus of the own albums: its photos stay out of All Photos (`LeftOut`). Shared albums are never in it.
private struct ExcludeToggle: View {
    let id: String
    let app: AppModel
    var body: some View {
        Toggle("Exclude from All Photos", systemImage: "rectangle.stack.badge.minus", isOn: Binding(get: { ExcludedAlbums.shared.ids.contains(id) }, set: { on in
            Haptics.light()
            ExcludedAlbums.shared.set(id, on)
            app.toast(on ? "Excluded from All Photos" : "Back in All Photos")
        }))
        .accessibilityIdentifier("album.exclude")
    }
}

// MARK: - Album-Karten (Sammlungen, Albenliste)

extension View {
    /// Langes Drücken auf ein Album wie in Fotos: Fotos teilen, Fotos hinzufügen, Titel bearbeiten, löschen, anpinnen.
    func albumContextMenu(_ album: AlbumDTO) -> some View { modifier(AlbumContextMenu(album: album)).modifier(AlbumDropTarget(album: album)) }
}

/// Fotos auf ein Album ziehen (REA: PXPhotoKitAssetCollectionDropAssetsActionPerformer): aus dem Raster gezogene
/// Objekte tragen „fotos-asset:<id>“ (nur innerhalb der App) und landen im Album.
private struct AlbumDropTarget: ViewModifier {
    let album: AlbumDTO
    @Environment(AppModel.self) private var app
    @State private var over = false
    func body(content: Content) -> some View {
        content
            .overlay {
                if over { RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Color.accentColor, lineWidth: 3) }
            }
            // onDrop statt dropDestination: nimmt auch die NSString-Kennung der UIKit-Rasterzellen an
            .onDrop(of: [.plainText], isTargeted: $over) { providers in
                let name = album.albumName, id = album.id
                Task { @MainActor in
                    var ids: [String] = []
                    for p in providers {
                        let s: String? = await withCheckedContinuation { c in
                            _ = p.loadObject(ofClass: NSString.self) { obj, _ in c.resume(returning: (obj as? NSString) as String?) }
                        }
                        guard let s, s.hasPrefix("fotos-asset:") else { continue }
                        ids.append(String(s.dropFirst(15)))
                    }
                    guard !ids.isEmpty else { return }
                    await AlbumActions.add(id, ids)
                    app.toast(ids.count == 1 ? String(localized: "Zu „\(name)“ hinzugefügt") : String(localized: "\(ids.count) Objekte zu „\(name)“ hinzugefügt"))
                }
                return true
            }
    }
}

private struct AlbumContextMenu: ViewModifier {
    let album: AlbumDTO
    @Environment(AppModel.self) private var app
    @AppStorage("pinned") private var pinnedRaw = PinItem.defaults
    @State private var picker = false
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirmDelete = false

    private var pinned: Bool { PinItem.parse(pinnedRaw).contains(.album(album.id)) }

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button(String(localized: "Fotos teilen"), systemImage: "square.and.arrow.up") { Task { await AlbumActions.share(AlbumRef(id: album.id, name: album.albumName), app: app) } }
                    .disabled(album.assetCount == 0)
                Button(String(localized: "Fotos hinzufügen"), systemImage: "plus") { picker = true }
                Divider()
                Button(String(localized: "Titel bearbeiten"), systemImage: "pencil") { newName = album.albumName; renaming = true }
                let folders = AlbumFolders.shared
                let current = folders.folder(of: album.id)
                if !folders.folders.isEmpty {
                    Menu {
                        ForEach(folders.folders.filter { $0.id != current?.id }) { f in
                            Button(f.name, systemImage: "folder") { withAnimation(.snappy) { folders.move(album.id, to: f.id) } }
                        }
                    } label: { Label("In Ordner bewegen", systemImage: "folder") }
                }
                if let current {
                    Button("Aus „\(current.name)“ entfernen", systemImage: "folder.badge.minus") {
                        withAnimation(.snappy) { folders.move(album.id, to: nil) }
                    }
                }
                ExcludeToggle(id: album.id, app: app)
                Button(String(localized: "Album löschen"), systemImage: "trash", role: .destructive) { confirmDelete = true }
                Divider()
                Button(pinned ? String(localized: "Nicht mehr anpinnen") : String(localized: "Anpinnen"), systemImage: pinned ? "pin.slash" : "pin") {
                    var l = PinItem.parse(pinnedRaw)
                    if pinned { l.removeAll { $0 == .album(album.id) } } else { l.append(.album(album.id)) }
                    Haptics.light()
                    withAnimation(.snappy) { pinnedRaw = PinItem.join(l) }
                }
            }
            .sheet(isPresented: $picker) {
                PhotoPicker(exclude: []) { ids in
                    Task { await AlbumActions.add(album.id, ids) }
                    app.toast(String(localized: "Zu „\(album.albumName)“ hinzugefügt"))
                }
            }
            .alert(String(localized: "Album umbenennen"), isPresented: $renaming) {
                TextField(String(localized: "Titel"), text: $newName)
                Button(String(localized: "Sichern")) { let n = newName, id = album.id; Task { await AlbumActions.rename(id, n) } }
                Button(String(localized: "Abbrechen"), role: .cancel) {}
            }
            .confirmationDialog(String(localized: "Möchtest du das Album „\(album.albumName)“ wirklich löschen?"), isPresented: $confirmDelete,
                                titleVisibility: .visible) {
                Button(String(localized: "Album löschen"), role: .destructive) {
                    let id = album.id
                    Task { await AlbumActions.delete(id) }
                    pinnedRaw = PinItem.join(PinItem.parse(pinnedRaw).filter { $0 != .album(id) })
                }
            } message: { Text(String(localized: "Die Fotos und Videos bleiben in deiner Mediathek.")) }
    }
}

/// Tippen auf „Alben >“: alle Alben groß mit Anzahl, Sortierung und „Neues Album“.
/// Album-Ordner wie in Fotos (REA: PXPhotoKitCollectionListCreateCollection / Move / MoveOut / Rename / Delete).
/// Immich kennt keine Ordner (Alben haben kein Eltern-Feld) → die Einteilung lebt auf diesem Gerät, je Konto;
/// Alben auf dem Server bleiben unverändert, ein gelöschter Ordner gibt seine Alben wieder frei.
@MainActor @Observable
final class AlbumFolders {
    static let shared = AlbumFolders()
    struct Folder: Codable, Identifiable, Hashable { let id: String; var name: String; var albums: [String] }
    private(set) var folders: [Folder] = []
    private var account = ""

    private var key: String { "albumFolders.\(account)" }
    func use(_ account: String) {
        guard account != self.account else { return }
        self.account = account
        folders = UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode([Folder].self, from: $0) } ?? []
    }
    private func save() { UserDefaults.standard.set(try? JSONEncoder().encode(folders), forKey: key) }

    func folder(of album: String) -> Folder? { folders.first { $0.albums.contains(album) } }
    func create(_ name: String) -> Folder {
        let f = Folder(id: UUID().uuidString, name: name, albums: [])
        folders.append(f); save(); return f
    }
    func rename(_ id: String, _ name: String) {
        guard let i = folders.firstIndex(where: { $0.id == id }) else { return }
        folders[i].name = name; save()
    }
    func delete(_ id: String) { folders.removeAll { $0.id == id }; save() }
    /// nil = aus jedem Ordner nehmen (zurück nach „Alben“)
    func move(_ album: String, to folder: String?) {
        for i in folders.indices { folders[i].albums.removeAll { $0 == album } }
        if let folder, let i = folders.firstIndex(where: { $0.id == folder }) { folders[i].albums.append(album) }
        save()
    }
}

// MARK: - Neues Album / Fotos auswählen

/// „Neues Album“ wie in Fotos: Schlüsselfoto-Vorschau, „Fotos hinzufügen“, Albumname, „Erstellen“.
struct NewAlbumSheet: View {
    var initial: [String] = []
    var onCreated: (AlbumDTO) -> Void = { _ in }
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var name = ""
    @State private var ids: [String] = []
    @State private var picker = false
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Group {
                    if let first = ids.first { AssetThumb(id: first, size: .preview).scaledToFill() }
                    else { Color.appFill2.overlay { Image(systemName: "photo").font(.system(size: 40)).foregroundStyle(.secondary) } }
                }
                .frame(width: 230, height: 230)
                .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
                .overlay(alignment: .bottomTrailing) {
                    if ids.count > 1 {
                        Text("\(ids.count)").font(.system(size: 14, weight: .bold)).foregroundStyle(.white)
                            .padding(.horizontal, 9).frame(height: 26).background(Capsule().fill(.blue)).padding(10)
                    }
                }
                Button(String(localized: "Fotos hinzufügen")) { picker = true }
                    .font(.system(size: 16, weight: .semibold)).foregroundStyle(.blue)
                    .lineLimit(1).minimumScaleFactor(0.75)
                    .buttonStyle(.glass)
                TextField(String(localized: "Albumname"), text: $name)
                    .font(.system(size: 20))
                    .padding(.horizontal, 22).frame(height: 62)
                    .background(Capsule().fill(Color.appFill))
                    .focused($focused)
                    .submitLabel(.done)
                    .onSubmit(create)
                    .padding(.top, 30)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .navigationTitle(String(localized: "Neues Album"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Erstellen"), action: create).buttonStyle(.glassProminent)
                }
            }
        }
        .onAppear { if ids.isEmpty { ids = initial }; focused = true }
        .sheet(isPresented: $picker) {
            PhotoPicker(exclude: [], preselected: Set(ids)) { ids = $0 }
        }
    }

    private func create() {
        let n = name.trimmingCharacters(in: .whitespaces).isEmpty ? String(localized: "Neues Album") : name.trimmingCharacters(in: .whitespaces)
        let chosen = ids
        Task {
            if let a = try? await ImmichClient.shared.createAlbum(n, chosen) { onCreated(a) }
            AlbumActions.changed()
        }
        app.toast(String(localized: "Album „\(n)“ erstellt"))
        dismiss()
    }
}

/// Fotos aus der Mediathek auswählen (Neuestes unten wie in Fotos), blauer Haken übernimmt.
struct PhotoPicker: View {
    let exclude: Set<String>
    var preselected: Set<String> = []
    let onDone: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @State private var chosen: Set<String> = []
    @State private var order: [String] = []

    var body: some View {
        let list = timeline.allLoaded
        NavigationStack {
            ScrollView {
                FitGrid(columns: 3) {
                    ForEach(list) { a in
                        let already = exclude.contains(a.id)
                        Button { toggle(a.id) } label: {
                            GridCell(asset: a, selected: already || chosen.contains(a.id))
                                .opacity(already ? 0.4 : 1)
                        }
                        .buttonStyle(.plain)
                        .disabled(already)
                    }
                }
                .padding(.bottom, 20)
            }
            .defaultScrollAnchor(.bottom)
            .background(Color.appBackground)
            .navigationTitle(chosen.isEmpty ? String(localized: "Objekte auswählen") : chosen.count == 1 ? String(localized: "1 Objekt ausgewählt") : String(localized: "\(chosen.count) Objekte ausgewählt"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button { dismiss() } label: { Image(systemName: "xmark") } }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { onDone(order.filter(chosen.contains)); dismiss() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.glassProminent)
                        .disabled(chosen.isEmpty)
                }
            }
        }
        .onAppear { chosen = preselected; order = Array(preselected) }
        .task { await timeline.loadAll() }
    }

    private func toggle(_ id: String) {
        if chosen.contains(id) { chosen.remove(id); order.removeAll { $0 == id } }
        else { chosen.insert(id); order.append(id) }
    }
}
