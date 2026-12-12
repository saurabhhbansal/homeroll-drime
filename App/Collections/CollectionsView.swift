import SwiftUI
import MapKit

enum CollectionRoute: Hashable {
    case assets(title: String, ids: [String])
    case category(Category)
    case album(AlbumRef), person(PersonRef)
    case allAlbums, allSharedAlbums, allPeople, allTrips, allMemories, allMediaTypes, allOthers, allPinned
    case albumFolder(String)
    /// Server-Ordner (GitHub #42): Übersicht eines Ordners bzw. nur seine Fotos
    case folder(String), folderPhotos(String)
    /// intelligentes Album (ID)
    case smart(String)
}
struct AlbumRef: Hashable { let id: String; let name: String }
struct PersonRef: Hashable { let id: String; let name: String }

struct Trip: Identifiable, Hashable {
    let title: String
    let start: Date
    let end: Date
    let assets: [Asset]
    var id: String { title + start.description }
}

@MainActor @Observable
final class CollectionsModel {
    var memories: [MemoryDTO] = []
    var albums: [AlbumDTO] = []
    /// iCloud Shared Albums (view-only, own section like in Photos)
    var sharedAlbums: [AlbumDTO] = []
    var people: [PersonDTO] = []
    var featured: [Asset] = []
    var markers: [MapMarkerDTO] = []
    var userName = ""
    var loaded = false

    /// „Aus Empfohlenen entfernen“ (REA: PXPhotoKitRemoveFromFeaturedPhotosActionPerformer) – gemerkt auf dem Gerät.
    func removeFromFeatured(_ id: String) {
        var l = UserDefaults.standard.stringArray(forKey: "featured.removed") ?? []
        if !l.contains(id) { l.append(id) }
        UserDefaults.standard.set(Array(l.suffix(2000)), forKey: "featured.removed")
        featured.removeAll { $0.id == id }
    }

    /// Empfohlene Fotos vom letzten Mal sofort zeigen (GitHub #69); `load()` ersetzt sie.
    func restore(account: String) {
        guard featured.isEmpty, !account.isEmpty,
              let d = UserDefaults.standard.data(forKey: "featured.cache.\(account)"),
              let saved = try? JSONDecoder().decode([Asset].self, from: d) else { return }
        let removed = Set(UserDefaults.standard.stringArray(forKey: "featured.removed") ?? [])
        featured = saved.filter { !removed.contains($0.id) }
    }

    func reloadAlbums() async {
        guard let a = try? await ImmichClient.shared.albums() else { return }
        albums = a
        AlbumNames.byID = Dictionary(a.map { ($0.id, $0.albumName) }, uniquingKeysWith: { x, _ in x })
        if let s = try? await ImmichClient.shared.sharedAlbums() { sharedAlbums = s }
    }

    func load() async {
        let c = ImmichClient.shared
        async let m = try? c.memories()
        async let a = try? c.albums()
        async let sa = try? c.sharedAlbums()
        async let p = try? c.people()
        async let r = try? c.random(size: 12)
        async let mk = try? c.mapMarkers()
        async let me = try? c.me()
        async let folders: Void = FolderStore.shared.load()
        memories = (await m ?? []).filter { !$0.assets.isEmpty }
        if let a = await a { albums = a; AlbumNames.byID = Dictionary(a.map { ($0.id, $0.albumName) }, uniquingKeysWith: { x, _ in x }) }
        if let s = await sa { sharedAlbums = s }
        people = (await p ?? []).filter { !$0.name.isEmpty } + (await p ?? []).filter { $0.name.isEmpty }
        let account = (await me)?.id ?? ""
        let random = (await r ?? []).map(\.asset)
        var sensitive = await SensitiveFilter.ids()
        sensitive.formUnion(await NotFeatured.assetIDs())   // „Diese Person nicht vorschlagen“
        sensitive.formUnion(SensitiveFilter.known(random.map(\.id), account: account))
        var picks: [Asset] = []
        let removed = Set(UserDefaults.standard.stringArray(forKey: "featured.removed") ?? [])
        for a in random where a.isImage && !sensitive.contains(a.id) && !removed.contains(a.id) {
            if await !TextHeavy.check(a) { picks.append(a) }
        }
        featured = picks
        markers = await mk ?? []
        await folders
        userName = (await me)?.name ?? ""
        loaded = true
        // danach einzeln prüfen (Fotos ohne KI-Merkmale fängt die Suche oben nicht)
        let bad = await SensitiveFilter.flagged(picks, account: account)
        if !bad.isEmpty { featured.removeAll { bad.contains($0.id) } }
        if !account.isEmpty, let d = try? JSONEncoder().encode(featured) {
            UserDefaults.standard.set(d, forKey: "featured.cache.\(account)")
        }
    }
}

struct CollectionsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("folderSort") private var folderSortRaw = FolderSort.nameAsc.rawValue
    @State private var folderOrder: [String] = []
    @Environment(TimelineStore.self) private var timeline
    @State private var model = CollectionsModel()
    @State private var memories = MemoryCenter.shared
    @State private var path = NavigationPath()
    /// Like Photos: tile width from the screen width so the next tile peeks in – 3 across (≈ 118 pt) or 2 across
    /// (≈ 181 pt); 16 pt margins and 8 pt gaps. cardSize: 2 = big Memories + 3 across, 1 = 3 across, 0 = 2 across.
    private var side: CGFloat { Self.side(cardSize) }
    static func side(_ size: Int) -> CGFloat {
        let w = min(UIScreen.main.bounds.width, 500), n: CGFloat = size == 0 ? 2 : 3
        return ((w - 32 - (n - 1) * 8) / n).rounded(.down)
    }
    private var memorySide: CGFloat { cardSize == 2 ? side * 2 + 8 : side }
    @AppStorage("collapsedSections") private var collapsedRaw = ""
    @AppStorage("sectionOrder") private var orderRaw = ""
    @AppStorage("pinned") private var pinnedRaw = PinItem.defaults
    @AppStorage("cardSize") private var cardSize = 1
    @AppStorage("albumSort") private var albumSortRaw = AlbumSort.modified.rawValue
    @State private var editPinned = false
    @State private var reordering = false
    @State private var newAlbum = false
    @State private var showAccount = false
    @State private var createMemory = false
    @State private var recentDays: [DayGroup] = []
    /// Titelbild je Tag ohne Bildschirmfotos/Dokumente (wie Apple), sonst das erste Foto des Tages
    @State private var dayCovers: [Date: String] = [:]
    @State private var trips: [Trip] = []
    @State private var albumName = ""

    private var order: [Sec] {
        var out = orderRaw.split(separator: ",").compactMap { Sec(rawValue: String($0)) }
        // a section added in an update goes after its neighbour in the default order, not to the end
        for (i, sec) in Sec.allCases.enumerated() where !out.contains(sec) {
            if i > 0, let j = out.firstIndex(of: Sec.allCases[i - 1]) { out.insert(sec, at: j + 1) } else { out.append(sec) }
        }
        return out
    }

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                // Photos reorders in place: the page turns into a list of the section names
                if reordering { reorderList.transition(.opacity) } else { sectionsScroll.transition(.opacity) }
            }
            .background(Color.appBackground)
            // the system's large title and toolbar buttons (Liquid Glass, scroll edge effect) – no hand-made header
            .navigationTitle(String(localized: "Sammlungen"))
            .navigationBarTitleDisplayMode(.large)
            .toolbar { headerItems }
            .navigationDestination(for: CollectionRoute.self) { r in
                if r == .allPinned { PinnedScreen(items: PinItem.parse(pinnedRaw), model: model) }
                else { CollectionDetail(route: r, model: model) }
            }
            .navigationDestination(for: Trip.self) { t in AssetGridScreen(title: t.title, subtitle: tripRange(t), assets: t.assets) }
            .navigationDestination(for: DayGroup.self) { d in AssetGridScreen(title: d.title, subtitle: Fmt.weekdayDay.string(from: d.day), assets: d.assets) }
        }
        .environment(\.cardSide, Self.side(cardSize))
        .task {
            model.restore(account: timeline.account)
            memories.restore(account: timeline.account)
            if !model.loaded { await model.load() }
            await timeline.loadAll()
            await memories.rebuild(timeline: timeline, server: model.memories)
            SpotlightIndex.update(albums: model.albums, people: model.people, memories: memories.items, account: app.userID)
            AlbumFolders.shared.use(app.userID)
            SmartAlbums.shared.use(app.userID)
        }
        // Spotlight / Deep-Link: Album oder Person direkt öffnen
        .onChange(of: app.pendingRoute) { _, r in
            guard let r else { return }
            app.pendingRoute = nil
            if reordering { endReorder() }
            path = NavigationPath(); path.append(r)
        }
        .onChange(of: timeline.totalCount) { Task { await memories.rebuild(timeline: timeline, server: model.memories) } }
        .task(id: timeline.version) { await rebuildDerived() }
        .sheet(isPresented: $editPinned) { PinnedEditor(raw: $pinnedRaw) }
        .sheet(isPresented: $newAlbum) { NewAlbumSheet() }
        .sheet(isPresented: $createMemory) { CreateMemorySheet() }
        .sheet(isPresented: $showAccount) {
            AccountSheet(name: model.userName) { await model.load(); await timeline.reload(); await timeline.loadAll() }
        }
        .onDisappear { if reordering { endReorder() } }
        .onReceive(NotificationCenter.default.publisher(for: .albumsChanged)) { _ in Task { await model.reloadAlbums() } }
        // people found by the on-device analysis show up while the app is open
        .onReceive(NotificationCenter.default.publisher(for: .peopleChanged)) { _ in Task { await model.reloadPeople() } }
        .onReceive(NotificationCenter.default.publisher(for: .notFeaturedChanged)) { _ in
            Task { await model.load(); await memories.rebuild(timeline: timeline, server: model.memories, force: true) }
        }
    }

    private var sectionsScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 30) {
                ForEach(order, id: \.self) { sec in sectionView(sec) }
                // like Photos: a blue "Reorder" at the end of the page
                Button(String(localized: "Neu anordnen")) { startReorder() }
                    .font(.system(size: 17)).foregroundStyle(.blue)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16).padding(.top, -8)
            }
            .padding(.bottom, 120)
        }
        .scrollIndicators(.hidden)
    }

    // MARK: Neu anordnen (in place, like Photos)

    /// The section names (≈ 21 pt bold, 55 pt rows) with drag handles; "…" and the avatar become one blue ✓,
    /// the tab bar hides (RootView honours `AppModel.hideTabBar`).
    private var reorderList: some View {
        List {
            ForEach(order, id: \.self) { s in
                Text(s.title).font(.system(size: 21, weight: .bold))
                    .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16))
                    .listRowBackground(Color.appBackground)
            }
            .onMove { from, to in
                var l = order; l.move(fromOffsets: from, toOffset: to)
                orderRaw = l.map(\.rawValue).joined(separator: ",")
            }
        }
        .listStyle(.plain)
        .environment(\.editMode, .constant(.active))
        .environment(\.defaultMinListRowHeight, 55)
        .scrollContentBackground(.hidden)
        .contentMargins(.top, 72, for: .scrollContent)
        .contentMargins(.bottom, 40, for: .scrollContent)
    }

    private func startReorder() {
        app.hideTabBar = true
        withAnimation(.snappy(duration: 0.3)) { reordering = true }
    }

    private func endReorder() {
        app.hideTabBar = false
        withAnimation(.snappy(duration: 0.3)) { reordering = false }
    }

    @ViewBuilder private func sectionView(_ sec: Sec) -> some View {
        switch sec {
        case .memories: section(String(localized: "Rückblicke"), route: .allMemories) { memoriesRow }
        case .pinned: section(String(localized: "Angepinnt"), route: .allPinned, edit: true) { pinnedRow }
        case .albums: section(String(localized: "Alben"), route: model.albums.isEmpty ? nil : .allAlbums) { albumsRow }
        case .sharedAlbums:
            if !model.sharedAlbums.isEmpty {
                section(String(localized: "Shared Albums"), route: .allSharedAlbums) { sharedAlbumsRow }
            }
        case .folders:
            if !FolderStore.shared.paths.isEmpty {
                section(String(localized: "Ordner"), route: .folder(FolderStore.shared.root)) { foldersRow }
            }
        case .people: section(String(localized: "Personen"), route: model.people.isEmpty ? nil : .allPeople) { peopleRow }
        case .featured: if !model.featured.isEmpty { section(String(localized: "Empfohlene Fotos")) { featuredRow } }
        case .recentDays: section(String(localized: "Letzte Tage")) { recentDaysRow }
        case .trips: if !trips.isEmpty { section(String(localized: "Reisen"), route: .allTrips) { tripsRow } }
        case .mediaTypes: section(String(localized: "Medienarten"), route: .allMediaTypes) { CategoryRows(items: Category.mediaTypes) }
        case .others: section(String(localized: "Sonstige"), route: .allOthers) { CategoryRows(items: Category.others) }
        }
    }

    // MARK: Kopf

    @ToolbarContentBuilder private var headerItems: some ToolbarContent {
        if reordering {
            // "…" and the avatar give way to one ✓ that ends reordering, like Photos
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .confirm) { endReorder() }
            }
        } else {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                        Section {
                            // like Photos: a palette that shows the current layout and keeps the menu open
                            Picker(String(localized: "Layout"), selection: Binding(get: { cardSize },
                                                                                   set: { v in withAnimation(.spring(duration: 0.4, bounce: 0.1)) { cardSize = v } })) {
                                Label(String(localized: "Memories Large"), systemImage: "rectangle.grid.1x2.fill").tag(2)
                                Label(String(localized: "Compact"), systemImage: "square.grid.3x3.fill").tag(1)
                                Label(String(localized: "Large"), systemImage: "square.grid.2x2.fill").tag(0)
                            }
                            .pickerStyle(.palette)
                            .menuActionDismissBehavior(.disabled)
                        }
                        Button(String(localized: "Alle einblenden")) { withAnimation(.snappy) { collapsedRaw = "" } }
                        Button(String(localized: "Alle reduzieren")) {
                            withAnimation(.snappy) { collapsedRaw = Sec.allCases.map(\.title).joined(separator: "|") }
                        }
                        Divider()
                        Button(String(localized: "Neu anordnen")) { startReorder() }
                } label: {
                    Label(String(localized: "More"), systemImage: "ellipsis")
                }
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            // like Photos: the avatar opens an account sheet (counts, settings, sign out), not a menu
            ToolbarItem(placement: .topBarTrailing) {
                // the picture sits in the toolbar's own glass, like the account button in Photos
                Button { showAccount = true } label: { AccountAvatar(name: model.userName, size: 30) }
                    .accessibilityLabel(String(localized: "Account"))
            }
        }
    }

    // MARK: Abschnitts-Gerüst (einklappbar wie in Fotos)

    private func section<C: View>(_ title: String, route: CollectionRoute? = nil, edit: Bool = false,
                                  @ViewBuilder content: () -> C) -> some View {
        let collapsed = collapsedRaw.split(separator: "|").contains(Substring(title))
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    if let route { path.append(route) }
                } label: {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 22, weight: .bold))
                        // Photos shows the chevron only while the section is open
                        if route != nil && !collapsed {
                            Image(systemName: "chevron.right").font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary)
                                .transition(.opacity)
                        }
                    }
                    .foregroundStyle(.primary)
                }
                .buttonStyle(.plain)
                Spacer()
                if edit {
                    Button { editPinned = true } label: {
                        Text(String(localized: "Bearbeiten")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.blue)
                            .padding(.horizontal, 12).frame(height: 28)
                            .background(Capsule().fill(Color.appFill2))
                    }
                    .buttonStyle(.plain)
                }
                Button {
                    withAnimation(.snappy) { toggle(title) }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .bold))
                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                        .foregroundStyle(.blue)
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(Color.appFill2))
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 16)
            if collapsed {
                // Photos closes a collapsed section with a hairline
                Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / UIScreen.main.scale)
                    .padding(.horizontal, 16).padding(.top, 2)
                    .transition(.opacity)
            } else {
                content()
            }
        }
    }

    private func toggle(_ t: String) {
        var s = Set(collapsedRaw.split(separator: "|").map(String.init))
        if s.contains(t) { s.remove(t) } else { s.insert(t) }
        collapsedRaw = s.sorted().joined(separator: "|")
    }

    private func row<C: View>(@ViewBuilder _ c: () -> C) -> some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 8) { c() }
                .scrollTargetLayout()
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)   // rows snap to a tile edge, like Photos
        .scrollIndicators(.hidden)
    }

    // MARK: Rückblicke

    /// Like Photos: the first tile creates a memory; "Memories Large" shows hero cards (2 tiles + gap wide), the other
    /// layouts plain title-only tiles like the other rows.
    @ViewBuilder private var memoriesRow: some View {
        if memories.items.isEmpty && memories.settled {
            EmptyCard(icon: "clock.arrow.circlepath", title: String(localized: "Keine Rückblicke verfügbar"),
                      text: String(localized: "Rückblicke erscheinen hier, wenn mehr Fotos und Videos zur Mediathek hinzugefügt werden."),
                      action: (String(localized: "Erstellen"), { createMemory = true }))
        } else {
            row {
                Button { createMemory = true } label: {
                    CreateMemoryTile(assetID: model.featured.first?.id ?? memories.items.last?.key.id, size: memorySide,
                                     label: cardSize == 1 ? String(localized: "Erstellen") : String(localized: "Type to Create"))
                }
                .buttonStyle(.plain)
                if memories.items.isEmpty {
                    // wie Fotos: graue Karten, solange die Rückblicke noch berechnet werden
                    ForEach(0..<2, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: cardSize == 2 ? 16 : 14, style: .continuous).fill(Color.appFill)
                            .frame(width: memorySide, height: memorySide)
                    }
                }
                ForEach(memories.items.prefix(12)) { m in
                    Button { app.memory = m } label: { memoryTile(m) }
                        .buttonStyle(.plain)
                        .contextMenu { MemoryMenuItems(memory: m) }
                }
            }
        }
    }

    @ViewBuilder private func memoryTile(_ m: Memory) -> some View {
        if cardSize == 2 {
            BigCard(assetID: m.key.id, title: m.title, subtitle: m.subtitle)
                .frame(width: memorySide, height: memorySide)
        } else {
            SmallCard(assetID: m.key.id, title: m.title)
        }
    }

    // MARK: Angepinnt

    private var pinnedRow: some View {
        row {
            ForEach(PinItem.parse(pinnedRaw), id: \.self) { p in PinCard(item: p, model: model) }
        }
        .buttonStyle(.plain)
    }

    // MARK: Alben / Personen / Empfohlen

    @ViewBuilder private var albumsRow: some View {
        if model.albums.isEmpty {
            EmptyCard(icon: "rectangle.stack", title: String(localized: "Keine Alben verfügbar"),
                      text: String(localized: "Hier werden Alben angezeigt, sobald du eines erstellst oder Fotos hinzufügst."),
                      action: (String(localized: "Erstellen"), { albumName = ""; newAlbum = true }))
        } else { albumsList }
    }

    private var albumsList: some View {
        row {
            Button { albumName = ""; newAlbum = true } label: { NewAlbumCard() }.buttonStyle(.plain)
            ForEach((AlbumSort(rawValue: albumSortRaw) ?? .modified).apply(model.albums)) { a in
                NavigationLink(value: CollectionRoute.album(AlbumRef(id: a.id, name: a.albumName))) {
                    SmallCard(assetID: a.albumThumbnailAssetId, title: a.albumName)
                }
                .buttonStyle(.plain)
                .albumContextMenu(a)
            }
        }
    }

    /// Like Photos: shared albums in a row of their own, newest activity first; view-only.
    private var sharedAlbumsRow: some View {
        row {
            ForEach(AlbumSort.modified.apply(model.sharedAlbums)) { a in
                NavigationLink(value: CollectionRoute.album(AlbumRef(id: a.id, name: a.albumName))) {
                    SmallCard(assetID: a.albumThumbnailAssetId, title: a.albumName, badge: "person.2.fill")
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var foldersRow: some View {
        let top = FolderStore.shared.children(of: FolderStore.shared.root)
        return row {
            ForEach((folderOrder.isEmpty ? top : folderOrder).prefix(30), id: \.self) { f in
                NavigationLink(value: CollectionRoute.folder(f)) { FolderCard(path: f) }.buttonStyle(.plain)
            }
        }
        // gleiche Reihenfolge wie die in der Ordneransicht gewählte Sortierung (GitHub #57)
        .task(id: "\(folderSortRaw)\(top.count)\(FolderStore.shared.root)") {
            folderOrder = await FolderStore.shared.sorted(top, by: FolderSort(rawValue: folderSortRaw) ?? .nameAsc)
        }
    }

    @ViewBuilder private var peopleRow: some View {
        if model.people.isEmpty {
            EmptyCard(icon: "person.crop.circle", title: String(localized: "Noch keine Personen"),
                      text: String(localized: "People appear here once this iPhone has recognised faces in your photos – mostly while it is charging."))
        } else { peopleList }
    }

    private var peopleList: some View {
        row {
            ForEach(model.people.prefix(20)) { p in
                NavigationLink(value: CollectionRoute.person(PersonRef(id: p.id, name: p.name))) {
                    PersonThumb(id: p.id)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(alignment: .bottomLeading) {
                            Text(p.name.isEmpty ? String(localized: "Unbenannt") : p.name).font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.white).shadow(radius: 6).padding(12)
                        }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var featuredRow: some View {
        row {
            ForEach(Array(model.featured.enumerated()), id: \.element.id) { i, a in
                Button { app.open(model.featured, at: i) } label: {
                    AssetThumb(id: a.id, size: .preview)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
                .buttonStyle(.plain)
                // wie Fotos: von überall ziehen – auf ein Album (AlbumDropTarget) oder in andere Apps
                .draggable("homeroll-asset:\(a.id)") {
                    AssetThumb(id: a.id).frame(width: 90, height: 90).clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .contextMenu {
                    AssetMenu(assets: [a], style: .context, present: { app.sheet = $0 }) { model.featured.removeAll { $0.id == a.id } }
                    Section {
                        Button("Aus Empfohlenen entfernen", systemImage: "hand.thumbsdown") {
                            withAnimation(.snappy) { model.removeFromFeatured(a.id) }
                            app.toast(String(localized: "Wird nicht mehr empfohlen"))
                        }
                    }
                }
            }
        }
    }

    // MARK: Letzte Tage / Reisen

    /// Letzte Tage und Reisen kosten bei 80 000 Objekten spürbar → nur bei neuer Zeitleisten-Version, im Hintergrund.
    /// Kommt eine neuere Version, bricht die Rechnung ab und überschreibt deren Ergebnis nicht (Idee aus dem Fork vands2013).
    private func rebuildDerived() async {
        let all = timeline.allLoaded
        // wie Apple auch Aufnahmen, die erst auf dem iPhone liegen (noch nicht gesichert) – GitHub #69
        let local = timeline.localAssets
        let worker = Task.detached(priority: .userInitiated) { () -> ([DayGroup], [Trip]) in
            // die neuesten Objekte nach Aufnahmedatum (nicht nach Ladereihenfolge der Monate – sonst zeigte „Letzte Tage“
            // Monate alte Tage, solange die neuesten Monate noch nicht geladen waren, GitHub #69); Zukunftsdaten raus
            let limit = Date().addingTimeInterval(2 * 86_400)
            let tail = (all + local).filter { $0.date < limit && $0.trashedAt == nil }.sorted { $0.date > $1.date }.prefix(5000)
            let g = Dictionary(grouping: tail) { Calendar.wall.startOfDay(for: $0.date) }
            let days = g.keys.sorted(by: >).prefix(10).map { DayGroup(day: $0, assets: g[$0]!) }
            return (days, CollectionsView.trips(from: all))
        }
        let (days, t) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        recentDays = days; trips = t
        for d in days where dayCovers[d.day] == nil {
            let pool = [d.keyAsset] + d.assets.filter { $0.isImage && $0.id != d.keyAsset.id && !MemoryEngine.looksLikeScreenshot($0) }
            for c in pool.prefix(8) where !MemoryEngine.looksLikeScreenshot(c) {
                if await !TextHeavy.check(c) { dayCovers[d.day] = c.id; break }
            }
        }
    }

    private var recentDaysRow: some View {
        row {
            ForEach(recentDays) { d in
                NavigationLink(value: d) {
                    SmallCard(assetID: dayCovers[d.day] ?? d.keyAsset.id, title: dayLabel(d.day))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func dayLabel(_ d: Date) -> String { Fmt.relativeDay(d, fallback: Fmt.dayMonthYear) }


    /// Reisen = zusammenhängende Tage außerhalb des Heimatlandes (häufigstes Land).
    nonisolated static func trips(from input: [Asset]) -> [Trip] {
        let all = input.filter { $0.country != nil }
        guard !all.isEmpty else { return [] }
        let home = Dictionary(grouping: all, by: { $0.country! }).max { $0.value.count < $1.value.count }?.key
        var out: [Trip] = []
        var cur: [Asset] = []
        func flush() {
            guard cur.count >= 3, let f = cur.first, let l = cur.last else { cur = []; return }
            let place = Dictionary(grouping: cur.compactMap(\.city), by: { $0 }).max { $0.value.count < $1.value.count }?.key
            let country = Dictionary(grouping: cur.compactMap(\.country), by: { $0 }).max { $0.value.count < $1.value.count }?.key
            out.append(Trip(title: Self.countryDE(country) ?? place ?? String(localized: "Reise"), start: f.date, end: l.date, assets: cur))
            cur = []
        }
        for (i, a) in all.sorted(by: { $0.date < $1.date }).enumerated() {
            if i & 1023 == 0, Task.isCancelled { return [] }
            if a.country == home { flush(); continue }
            if let last = cur.last, a.date.timeIntervalSince(last.date) > 4 * 86400 || a.country != last.country { flush() }
            cur.append(a)
        }
        flush()
        return out.reversed()
    }

    private func tripRange(_ t: Trip) -> String {
        Fmt.dayMonthYear.string(from: t.start) + (Calendar.wall.isDate(t.start, inSameDayAs: t.end) ? "" : " – " + Fmt.dayMonthYear.string(from: t.end))
    }

    private var tripsRow: some View {
        row {
            ForEach(trips) { t in
                NavigationLink(value: t) {
                    SmallCard(assetID: t.assets.first(where: \.isImage)?.id, title: t.title)
                }
                .buttonStyle(.plain)
            }
        }
    }

    nonisolated static func countryDE(_ c: String?) -> String? {
        guard let c else { return nil }
        guard CountryName.german else { return c }
        let map = ["Germany": "Deutschland", "United Arab Emirates": "Dubai", "Thailand": "Thailand", "Indonesia": "Indonesien",
                   "Turkey": "Türkei", "Türkiye": "Türkei", "Saudi Arabia": "Saudi-Arabien", "United States": "USA"]
        return map[c] ?? c
    }
}

// MARK: - Karten-Bausteine

/// Memory hero card ("Memories Large"): title ≈ 19 pt heavy and a small uppercase subtitle, no play button (like Photos).
struct BigCard: View {
    let assetID: String?
    let title: String
    let subtitle: String
    var body: some View {
        ZStack {
            if let assetID { AssetThumb(id: assetID, size: .preview) } else { Color.appFill }
        }
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            LinearGradient(colors: [.clear, .clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 19, weight: .heavy)).lineLimit(2)
                if !subtitle.isEmpty {
                    Text(subtitle.uppercased()).font(.system(size: 11, weight: .semibold)).lineLimit(1).opacity(0.9)
                }
            }
            .foregroundStyle(.white).shadow(color: .black.opacity(0.3), radius: 4).padding(14)
        }
    }
}

/// First tile of the Memories row: a photo with a glass capsule – "Create" in the 3-up layout, "Type to Create" in the
/// 2-up and hero layouts. Opens the memory creation sheet.
struct CreateMemoryTile: View {
    let assetID: String?
    let size: CGFloat
    let label: String
    private var hero: Bool { size > 200 }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: hero ? 16 : 14, style: .continuous)
        ZStack {
            if let assetID { AssetThumb(id: assetID, size: .preview) } else { Color.appFill }
        }
        .frame(width: size, height: size)
        .overlay { Color.black.opacity(0.12) }
        .clipShape(shape)
        .overlay(alignment: .bottom) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles").font(.system(size: hero ? 17 : 14, weight: .semibold))
                Text(label).font(.system(size: hero ? 17 : 15, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity, alignment: size < 150 ? .center : .leading)
            .frame(height: hero ? 34 : 30)
            .glassEffect(.regular, in: .capsule)
            .padding(8)
        }
        .contentShape(shape)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
    }
}

struct SmallCard: View {
    let assetID: String?
    let title: String
    var badge: String? = nil
    @Environment(\.cardSide) private var side
    var body: some View {
        ZStack {
            if let assetID { AssetThumb(id: assetID, size: .preview) } else { Color.appFill }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .overlay(alignment: .bottomLeading) {
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white)
                .lineLimit(2).shadow(radius: 4).padding(12)
        }
        .overlay(alignment: .topTrailing) {
            if let badge { Image(systemName: badge).font(.system(size: 16)).foregroundStyle(.white).shadow(radius: 3).padding(12) }
        }
    }
}

struct MosaicCard: View {
    let ids: [String]
    let title: String
    @Environment(\.cardSide) private var side
    var body: some View {
        let g = [GridItem(.flexible(), spacing: 2), GridItem(.flexible(), spacing: 2)]
        LazyVGrid(columns: g, spacing: 2) {
            ForEach(0..<4, id: \.self) { i in
                Group { if i < ids.count { AssetThumb(id: ids[i]) } else { Color.appFill } }
                    .frame(height: side / 2 - 1)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            LinearGradient(colors: [.clear, .black.opacity(0.5)], startPoint: .center, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .overlay(alignment: .bottomLeading) {
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white).lineLimit(2).padding(12)
        }
    }
}

/// Statisches Kartenbild (MKMapSnapshotter) – ohne „Legal“-Hinweis, wie die Karten-Kachel in Fotos.
struct MapCard: View {
    let markers: [MapMarkerDTO]
    @State private var image: UIImage?
    @Environment(\.cardSide) private var side

    var body: some View {
        ZStack(alignment: .top) {
            // Bild ist höher als die Kachel: Karten-Logo unten links liegt außerhalb und wird abgeschnitten
            if let image { Image(uiImage: image).resizable().frame(width: side, height: side * 1.375) } else { Color.appFill }
        }
        .frame(width: side, height: side, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            Text(String(localized: "Karte")).font(.system(size: 17, weight: .semibold)).foregroundStyle(.white).shadow(radius: 4).padding(12)
        }
        .task(id: markers.count) { image = await snapshot() }
    }

    private func snapshot() async -> UIImage? {
        // Mittelpunkt = Ort mit den meisten Fotos (meist Zuhause), kleiner Ausschnitt wie bei Apple
        let home = Dictionary(grouping: markers) { "\(Int($0.lat))/\(Int($0.lon))" }.max { $0.value.count < $1.value.count }?.value.first
        // ohne Orte: Weltkarte statt eines festen Ortes
        let center = CLLocationCoordinate2D(latitude: home?.lat ?? 20, longitude: home?.lon ?? 0)
        let o = MKMapSnapshotter.Options()
        let d = home == nil ? 120.0 : 1.2
        o.region = MKCoordinateRegion(center: center, span: .init(latitudeDelta: d, longitudeDelta: d))
        o.size = CGSize(width: 128, height: 176)
        o.traitCollection = UITraitCollection(userInterfaceStyle: .dark)
        o.pointOfInterestFilter = .excludingAll
        return try? await MKMapSnapshotter(options: o).start().image
    }
}
