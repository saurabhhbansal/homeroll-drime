import SwiftUI
import MapKit

enum CollectionRoute: Hashable {
    case assets(title: String, ids: [String])
    case category(Category)
    /// Featured Photos: the row's and many more (`FeaturedPage`)
    case featured
    case album(AlbumRef), person(PersonRef)
    case allAlbums, allSharedAlbums, sharedActivity, allPeople, allGroups, allTrips, allDays, allMemories, allMediaTypes, allOthers, allPinned
    case group(PeopleGroup)
    case albumFolder(String)
    /// Server-Ordner (GitHub #42): Übersicht eines Ordners bzw. nur seine Fotos
    case folder(String), folderPhotos(String)
    /// intelligentes Album (ID)
    case smart(String)
    case trip(Trip), day(DayGroup)
}
struct AlbumRef: Hashable { let id: String; let name: String }
struct PersonRef: Hashable { let id: String; let name: String }

struct Trip: Identifiable, Hashable {
    let title: String
    let start: Date
    let end: Date
    let assets: [Asset]
    var id: String { title + start.description }
    var cover: String? { assets.first(where: \.isImage)?.id ?? assets.first?.id }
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
    /// the last days with photos and their covers, and the trips
    var days: [DayGroup] = []
    var dayCovers: [Date: String] = [:]
    var trips: [Trip] = []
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
        featured = saved.filter { !removed.contains($0.id) && PhotoIndex.shared.item($0.id)?.asset.isHidden == false }
    }

    func reloadAlbums() async {
        guard let a = try? await ImmichClient.shared.albums() else { return }
        albums = a
        AlbumNames.update(a); AlbumNames.position = Albums.positions()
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
        if let a = await a { albums = a; AlbumNames.update(a); AlbumNames.position = Albums.positions() }
        if let s = await sa { sharedAlbums = s; AlbumNames.remember(s) }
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
        featured = picks.filter { PhotoIndex.shared.item($0.id)?.asset.isHidden == false }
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

    /// The last days and the trips
    func rebuildDerived(_ timeline: TimelineStore) async {
        let all = timeline.allLoaded
        // wie Apple auch Aufnahmen, die erst auf dem iPhone liegen (noch nicht gesichert) – GitHub #69
        let local = timeline.localAssets
        let worker = Task.detached(priority: .userInitiated) { () -> ([DayGroup], [Trip]) in
            // die neuesten Objekte nach Aufnahmedatum (nicht nach Ladereihenfolge der Monate – sonst zeigte „Letzte Tage“
            // Monate alte Tage, solange die neuesten Monate noch nicht geladen waren, GitHub #69); Zukunftsdaten raus
            let limit = Date().addingTimeInterval(2 * 86_400)
            let tail = (all + local).filter { $0.date < limit && $0.trashedAt == nil }.sorted { $0.date > $1.date }.prefix(5000)
            let g = Dictionary(grouping: tail) { Calendar.wall.startOfDay(for: $0.date) }
            let days = g.keys.sorted(by: >).prefix(60).map { DayGroup(day: $0, assets: g[$0]!) }
            return (days, CollectionsView.trips(from: all))
        }
        let (days, t) = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled else { return }
        if self.days != days { self.days = days }
        if trips != t { trips = t }
        for d in days.prefix(12) where dayCovers[d.day] == nil {
            let pool = [d.keyAsset] + d.assets.filter { $0.isImage && $0.id != d.keyAsset.id && !MemoryEngine.looksLikeScreenshot($0) }
            for c in pool.prefix(8) where !MemoryEngine.looksLikeScreenshot(c) {
                if await !TextHeavy.check(c) { dayCovers[d.day] = c.id; break }
            }
        }
    }
}

struct CollectionsView: View {
    @Environment(AppModel.self) private var app
    @AppStorage("folderSort") private var folderSortRaw = FolderSort.nameAsc.rawValue
    @State private var folderOrder: [String] = []
    @Environment(TimelineStore.self) private var timeline
    let model: CollectionsModel
    @State private var memories = MemoryCenter.shared
    @State private var path = NavigationPath()
    @State private var position = ScrollPosition(edge: .top)
    @Namespace private var space
    @Environment(\.displayScale) private var displayScale
    @Environment(\.zoomNamespace) private var memorySpace
    @State private var tiles = PhotoTiles()
    @State private var groups = PeopleGroups.shared
    /// Like Photos: tile width from the screen width so the next tile peeks in – 3 across (≈ 118 pt) or 2 across
    /// (≈ 181 pt); 16 pt margins and 8 pt gaps. cardSize: 2 = big Memories + 3 across, 1 = 3 across, 0 = 2 across.
    private var side: CGFloat {
        let w = min(width, 500), n: CGFloat = cardSize == 0 ? 2 : 3
        return max(60, ((w - 32 - (n - 1) * 8) / n).rounded(.down))
    }
    /// The window's width, not the screen's
    @State private var width = AppWindow.bounds.width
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
    @State private var update = UpdateCheck.shared
    @State private var createMemory = false
    @State private var albumName = ""

    /// The sections of the page, in order – the page and "Reorder" show exactly these.
    private var order: [Sec] {
        SectionOrder.all(orderRaw, known: Sec.allCases.map(\.rawValue)).compactMap { Sec(rawValue: $0) }.filter { isShown($0) }
    }

    private func isShown(_ s: Sec) -> Bool {
        switch s {
        case .folders: false     // no section of Photos: Drime's folders are found under Albums, or pinned
        case .sharedAlbums: !model.sharedAlbums.isEmpty || DrimeAPI.shared.isConnected
        case .featured: !model.featured.isEmpty
        case .trips: !model.trips.isEmpty
        default: true
        }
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
            .toolbarTitleDisplayMode(.inline)           // the bar shows `bigTitle` instead
            .toolbar { headerItems }
            .navigationDestination(for: CollectionRoute.self) { r in CollectionPage(route: r, model: model).surelySwipesBack() }
            // from a tile: the page grows out of it
            .navigationDestination(for: CollectionLink.self) { l in CollectionPage(route: l.route, model: model).grown(from: l.source, in: space).surelySwipesBack() }
        }
        .environment(\.collectionSpace, space)
        .environment(\.cardSide, side)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // (with a sidebar the root view does this: the sidebar shows the same model)
        .modifier(CollectionsFeed(model: model, on: !app.sidebar))
        .onChange(of: path.count) { _, n in Log.note("collections: depth \(n)") }
        // Spotlight / Deep-Link: Album oder Person direkt öffnen
        .onChange(of: app.pendingRoute, initial: true) { _, r in
            guard let r else { return }
            app.pendingRoute = nil
            if reordering { endReorder() }
            path = NavigationPath(); path.append(r)
        }
        .onReceive(NotificationCenter.default.publisher(for: .collectionsReselected)) { n in
            guard n.object == nil else { return }   // a page of the sidebar
            // the tab tapped again: back to the page, there to its top
            if !path.isEmpty { path = NavigationPath() }
            else if !reordering { withAnimation(.smooth(duration: 0.45)) { position.scrollTo(edge: .top) } }
        }
        .sheet(isPresented: $editPinned) { PinnedEditor(raw: $pinnedRaw) }
        .sheet(isPresented: $newAlbum) { NewAlbumSheet() }
        .sheet(isPresented: $createMemory) { CreateMemorySheet() }
        .sheet(isPresented: $showAccount) {
            AccountSheet(name: model.userName) { await model.load(); await timeline.reload(); await timeline.loadAll() }
        }
        .onDisappear { if reordering { endReorder() } }
        // Recently Deleted opens with its list ready (metadata only, shown after the unlock)
        .onAppear { TrashStore.shared.prefetch() }
        .onChange(of: app.privateUnlocked) { _, open in if !open { TrashStore.shared.forgetPictures() } }
    }

    private var sectionsScroll: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 29) {
                ForEach(order, id: \.self) { sec in sectionView(sec) }
                // like Photos: a blue "Reorder" at the end of the page
                Button("Reorder") { startReorder() }
                    .font(.system(size: 20, weight: .semibold)).foregroundStyle(.blue)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 16).padding(.top, -4)
            }
            .padding(.top, 11).padding(.bottom, 120)
        }
        .scrollPosition($position)
        .scrollIndicators(.hidden)
        .photoTilePage(tiles)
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
                let all = SectionOrder.all(orderRaw, known: Sec.allCases.map(\.rawValue))
                Haptics.light()
                orderRaw = SectionOrder.merge(all, shown: l.map(\.rawValue)).joined(separator: ",")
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
        Haptics.medium()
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
        case .pinned: section(String(localized: "Angepinnt"), route: .allPinned, pill: ("Edit", { editPinned = true })) { pinnedRow }
        case .albums: section(String(localized: "Alben"), route: .allAlbums) { albumsRow }
        case .sharedAlbums:
            section(String(localized: "Shared Albums"), route: .allSharedAlbums, pill: ("Activity", { path.append(CollectionRoute.sharedActivity) })) { sharedAlbumsRow }
                .task { await SharedAlbums.shared.refresh() }
        case .folders:
            section(String(localized: "Ordner"), route: .folder(FolderStore.shared.root)) { foldersRow }
        case .people: section(String(localized: "Personen"), route: model.people.isEmpty ? nil : .allPeople) { peopleRow }
        case .featured: section(String(localized: "Empfohlene Fotos"), route: .featured) { featuredRow }
        case .recentDays: section(String(localized: "Letzte Tage"), route: model.days.isEmpty ? nil : .allDays) { recentDaysRow }
        case .trips: section(String(localized: "Reisen"), route: .allTrips) { tripsRow }
        case .mediaTypes: section(String(localized: "Medienarten"), route: .allMediaTypes) { CategoryRows(items: Category.mediaTypes) }
        case .others: section(String(localized: "Sonstige"), route: .allOthers) { CategoryRows(items: Category.others) }
        }
    }

    // MARK: Kopf

    @ToolbarContentBuilder private var headerItems: some ToolbarContent {
        // Photos keeps the large title in the bar while scrolling; every system title mode shrinks it (seen in the simulator)
        ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1).accessibilityHidden(true) }
            .sharedBackgroundVisibility(.hidden)
        ToolbarItem(placement: .topBarLeading) {
            // (the bar insets a plain text by 20; Photos' title stands above the section titles)
            Text("Collections").font(.system(size: 34, weight: .bold)).lineLimit(1).fixedSize().offset(x: -4)
                .accessibilityAddTraits(.isHeader).accessibilityIdentifier("collections.title")
        }
        .sharedBackgroundVisibility(.hidden)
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
                        Button("Show All") { withAnimation(.snappy) { collapsedRaw = "" } }
                        Button("Collapse All") {
                            withAnimation(.snappy) { collapsedRaw = Sec.allCases.map(\.title).joined(separator: "|") }
                        }
                        Divider()
                        Button("Reorder") { startReorder() }
                } label: {
                    Label(String(localized: "More"), systemImage: "ellipsis")
                }
            }
            ToolbarSpacer(.fixed, placement: .topBarTrailing)
            // like Photos: the avatar opens an account sheet (counts, settings, sign out), not a menu
            ToolbarItem(placement: .topBarTrailing) {
                Button { showAccount = true } label: {
                    AccountAvatar(name: model.userName, size: 44).contentShape(.circle)
                        .overlay(alignment: .topTrailing) { UpdateMark() }
                }
                .buttonStyle(.plain)
                .offset(x: 4)
                .accessibilityLabel(update.newer == nil ? "Account" : "Account, update available").accessibilityIdentifier("collections.account")
            }
            .sharedBackgroundVisibility(.hidden)
        }
    }

    // MARK: Abschnitts-Gerüst (einklappbar wie in Fotos)

    /// Measured in Photos: title row 28 high, 8 above the cards; round button and pill 28 high, 8 apart.
    private func section<C: View>(_ title: String, route: CollectionRoute? = nil, pill: (title: String, action: () -> Void)? = nil,
                                  @ViewBuilder content: () -> C) -> some View {
        let collapsed = collapsedRaw.split(separator: "|").contains(Substring(title))
        let id = Sec.allCases.first { $0.title == title }?.rawValue ?? ""
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    if let route { path.append(route) }
                } label: {
                    HStack(spacing: 7) {
                        Text(title).font(.system(size: 22, weight: .bold))
                        // Photos shows the chevron only while the section is open
                        if route != nil && !collapsed {
                            Image(systemName: "chevron.right").font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary)
                                .transition(.opacity)
                        }
                    }
                    .foregroundStyle(.primary)
                    .contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("section." + id)
                Spacer(minLength: 0)
                if let pill, !collapsed {
                    Button(action: pill.action) {
                        Text(pill.title).font(.system(size: 13, weight: .semibold)).foregroundStyle(.blue).lineLimit(1).fixedSize()
                    }
                    .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
                    .accessibilityIdentifier("section." + id + ".pill")
                    .transition(.opacity)
                }
                Button {
                    Haptics.selection()
                    withAnimation(.smooth(duration: 0.3)) { toggle(title) }
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .bold))
                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                        .foregroundStyle(.blue)
                        .frame(width: 14, height: 14)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle).controlSize(.small)
                .accessibilityLabel(collapsed ? "Expand" : "Collapse")
                .accessibilityIdentifier("section." + id + ".fold")
            }
            .frame(height: 28)
            .padding(.horizontal, 16)
            if collapsed {
                // Photos closes a collapsed section with a hairline
                Rectangle().fill(Color(uiColor: .separator)).frame(height: 1 / displayScale)
                    .padding(.horizontal, 16).padding(.top, 2).padding(.bottom, -18)
                    .transition(.opacity)
            } else {
                // comes in where it stands while the sections below make room
                content().transition(.opacity)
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
                      action: (String(localized: "Erstellen"), { createMemory = true }))
        } else {
            row {
                Button { createMemory = true } label: {
                    CreateMemoryTile(assetID: model.featured.first?.id ?? memories.items.last?.key.id, size: memorySide,
                                     label: cardSize == 1 ? "Create" : "Type to Create")
                }
                .buttonStyle(.plain)
                if memories.items.isEmpty {
                    // wie Fotos: graue Karten, solange die Rückblicke noch berechnet werden
                    ForEach(0..<2, id: \.self) { _ in
                        RoundedRectangle(cornerRadius: cardSize == 2 ? 24 : 14, style: .continuous).fill(Color.appFill)
                            .frame(width: memorySide, height: memorySide)
                    }
                }
                ForEach(memories.items.prefix(12)) { m in
                    Button { MemoryZoom.open(m, from: "row", app: app) } label: {
                        memoryTile(m).memoryCard(m, place: "row", radius: cardSize == 2 ? 24 : 14, in: memorySpace)
                    }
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
            SmallCard(assetID: m.key.id, title: m.title, large: true)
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
                      action: (String(localized: "Erstellen"), { albumName = ""; newAlbum = true }))
        } else { albumsList }
    }

    private var albumsList: some View {
        row {
            ForEach((AlbumSort(rawValue: albumSortRaw) ?? .modified).apply(model.albums)) { a in
                CollectionTile(route: .album(AlbumRef(id: a.id, name: a.albumName)), place: "albums") {
                    SmallCard(assetID: a.albumThumbnailAssetId, title: a.albumName).tilePicture()
                }
                .albumContextMenu(a)
            }
            Button { albumName = ""; newAlbum = true } label: { NewAlbumCard() }.buttonStyle(.plain)
        }
    }

    /// Like Photos: shared albums in a row of their own, newest activity first (iCloud's are view-only).
    private var sharedAlbumsRow: some View {
        row {
            ForEach(AlbumSort.modified.apply(model.sharedAlbums)) { a in
                CollectionTile(route: .album(AlbumRef(id: a.id, name: a.albumName)), place: "shared") {
                    SmallCard(assetID: a.albumThumbnailAssetId, title: a.albumName)
                        .overlay(alignment: .topTrailing) { OwnerBadge(album: a.id, size: 26).padding(8) }
                        .tilePicture()
                }
                .sharedAlbumContextMenu(a.id)
            }
            NewSharedAlbumCard()
        }
    }

    private var foldersRow: some View {
        let top = FolderStore.shared.children(of: FolderStore.shared.root)
        return row {
            ForEach((folderOrder.isEmpty ? top : folderOrder).prefix(30), id: \.self) { f in
                CollectionTile(route: .folder(f), place: "folders") { FolderCard(path: f).tilePicture() }
            }
        }
        // gleiche Reihenfolge wie die in der Ordneransicht gewählte Sortierung (GitHub #57)
        .task(id: "\(folderSortRaw)\(top.count)\(FolderStore.shared.root)") {
            folderOrder = await FolderStore.shared.sorted(top, by: FolderSort(rawValue: folderSortRaw) ?? .nameAsc)
        }
    }

    @ViewBuilder private var peopleRow: some View {
        if model.people.isEmpty {
            EmptyCard(icon: "person.crop.circle", title: String(localized: "Noch keine Personen"))
        } else { peopleList }
    }

    private var peopleList: some View {
        row {
            ForEach(groups.all.prefix(2)) { g in
                CollectionTile(route: .group(g), place: "people") {
                    PeopleGroupPicture(group: g)
                        .frame(width: side, height: side)
                        .overlay(alignment: .bottomLeading) { CardLabel(g.title(model.people), large: true) }
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .tilePicture()
                }
            }
            ForEach(model.people.prefix(20)) { p in
                CollectionTile(route: .person(PersonRef(id: p.id, name: p.name)), place: "people") {
                    PersonThumb(id: p.id)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay(alignment: .bottomLeading) {
                            CardLabel(p.name.isEmpty ? String(localized: "Unbenannt") : p.name, large: true)
                        }
                        .tilePicture()
                }
            }
        }
    }

    private var featuredRow: some View {
        row {
            ForEach(Array(model.featured.enumerated()), id: \.element.id) { i, a in
                Button { tiles.open(model.featured, at: i, app: app) } label: {
                    AssetThumb(id: a.id, size: .preview)
                        .frame(width: side, height: side)
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .photoTile(a.id, tiles)
                }
                .buttonStyle(.plain)
                // wie Fotos: von überall ziehen – auf ein Album (AlbumDropTarget) oder in andere Apps
                .draggable("fotos-asset:\(a.id)") {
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
    private var recentDaysRow: some View {
        row {
            ForEach(model.days.prefix(10)) { d in
                CollectionTile(route: .day(d), place: "days") {
                    SmallCard(assetID: model.dayCovers[d.day] ?? d.keyAsset.id, title: Fmt.relativeDay(d.day, fallback: Fmt.dayMonthYear)).tilePicture()
                }
            }
        }
    }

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
            out.append(Trip(title: country ?? place ?? String(localized: "Reise"), start: f.date, end: l.date, assets: cur))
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

    private var tripsRow: some View {
        row {
            ForEach(model.trips) { t in
                CollectionTile(route: .trip(t), place: "trips") {
                    SmallCard(assetID: t.cover, title: t.title, large: true).tilePicture()
                }
            }
        }
    }

}

// MARK: - Karten-Bausteine

/// Name at the lower left of a card. Photos' own sizes: 13 pt, 10 in from the edges; people, memories and trips 15 pt, 13 in.
struct CardLabel: View {
    let text: String
    var large = false
    init(_ text: String, large: Bool = false) { self.text = text; self.large = large }
    var body: some View {
        Text(text).font(.system(size: large ? 15 : 13, weight: .medium)).foregroundStyle(.white)
            .lineLimit(2).multilineTextAlignment(.leading).shadow(color: .black.opacity(0.35), radius: 4)
            .padding(large ? 13 : 10)
    }
}

/// Memory hero card ("Memories Large"): title 20 pt heavy and a small uppercase subtitle, no play button (like Photos).
struct BigCard: View {
    let assetID: String?
    let title: String
    let subtitle: String
    var body: some View {
        ZStack {
            if let assetID { AssetThumb(id: assetID, size: .preview).id(assetID) } else { Color.appFill }
        }
        .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay {
            LinearGradient(colors: [.clear, .clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom)
                .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
        }
        .overlay(alignment: .bottomLeading) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 20, weight: .heavy)).lineLimit(2)
                if !subtitle.isEmpty {
                    Text(subtitle.uppercased()).font(.system(size: 11, weight: .semibold)).lineLimit(1).opacity(0.9)
                }
            }
            .foregroundStyle(.white).shadow(color: .black.opacity(0.3), radius: 4).padding(16)
        }
    }
}

/// First tile of the Memories row: a photo with a light capsule – "Create" in the 3-up layout, "Type to Create" in the
/// 2-up and hero layouts. Opens the memory creation sheet.
struct CreateMemoryTile: View {
    let assetID: String?
    let size: CGFloat
    let label: String
    private var hero: Bool { size > 200 }
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: hero ? 24 : 14, style: .continuous)
        ZStack {
            if let assetID { AssetThumb(id: assetID, size: .preview) } else { Color.appFill }
        }
        .frame(width: size, height: size)
        .clipShape(shape)
        .overlay(alignment: .bottom) {
            HStack(spacing: 4) {
                Image(systemName: "sparkles").font(.system(size: hero ? 15 : 12, weight: .semibold))
                Text(label).font(.system(size: hero ? 16 : 13, weight: .medium)).fixedSize()
            }
            .foregroundStyle(.black.opacity(0.85))
            .padding(.horizontal, hero ? 14 : 8)
            .frame(height: hero ? 36 : 28)
            .background(.regularMaterial, in: .capsule)
            .environment(\.colorScheme, .light)
            .padding(.bottom, hero ? 14 : 8)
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
    /// the larger label of memories and trips
    var large = false
    @Environment(\.cardSide) private var side
    var body: some View {
        ZStack {
            if let assetID { AssetThumb(id: assetID, size: .preview) } else { Color.appFill }
        }
        .frame(width: side, height: side)
        .overlay { LinearGradient(colors: [.clear, .black.opacity(0.4)], startPoint: .center, endPoint: .bottom) }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .bottomLeading) { CardLabel(title, large: large) }
        .overlay(alignment: .topTrailing) {
            if let badge { Image(systemName: badge).font(.system(size: 17)).foregroundStyle(.white).shadow(radius: 3).padding(11) }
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
            CardLabel(title)
        }
    }
}

/// Statisches Kartenbild (MKMapSnapshotter) – ohne „Legal“-Hinweis, wie die Karten-Kachel in Fotos.
struct MapCard: View {
    let markers: [MapMarkerDTO]
    @State private var image: UIImage?
    /// the last picture, there in the first frame when the tile is built again
    @MainActor private static var last: (count: Int, image: UIImage)?
    @Environment(\.cardSide) private var side

    var body: some View {
        ZStack(alignment: .top) {
            // Bild ist höher als die Kachel: Karten-Logo unten links liegt außerhalb und wird abgeschnitten
            if let image = image ?? Self.last?.image { Image(uiImage: image).resizable().frame(width: side, height: side * 1.375) } else { Color.appFill }
        }
        .frame(width: side, height: side, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .bottomLeading) {
            CardLabel(String(localized: "Karte"))
        }
        .task(id: markers.count) {
            if let last = Self.last, last.count == markers.count { image = last.image; return }
            guard let i = await snapshot() else { return }
            image = i; Self.last = (markers.count, i)
        }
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
