import SwiftUI

/// The one page every asset collection uses (albums, favourites, media types, utilities, people, trips, days, folders,
/// places) – like an album in Photos: a big key photo with title, count and dates that scrolls away with the photos,
/// the Library's own grid (pinch zoom, swipe selection, preloading, photos fly out of and back into their tiles) and
/// the **system** navigation bar. The system bar matters: hiding it or its back button switches off the swipe back.
struct AssetGridScreen: View {
    let title: String
    /// replaces the dates under the title (a day: its weekday)
    var subtitle: String = ""
    let assets: [Asset]
    var loading = false
    /// the full count while pages still arrive
    var total: Int? = nil
    /// key photo (default: the first photo shown)
    var cover: String? = nil
    /// false: a plain large title without a key photo (Hidden, like in Photos)
    var hero = true
    /// in front of the number of items
    var symbol = "photo.on.rectangle.angled"
    /// a "…" menu next to the filter
    var menu: AnyView? = nil
    var onRemove: ((String) -> Void)? = nil
    /// own albums: order per album, key photo, removing and adding photos
    var album: AlbumGridActions? = nil

    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @AppStorage("collections.newestFirst") private var newestFirstAll = true
    @AppStorage("collections.columns") private var columns = 3
    @State private var filter: LibraryFilter = .all
    @State private var grid = GridController()
    @State private var titleShown = false
    @State private var showMap = false
    @State private var places: [MapMarkerDTO] = []
    /// the open viewer was opened from this page (pages below it in the stack must not answer for its tiles)
    @State private var openedHere = false

    private static let filters: [LibraryFilter] = [.all, .favorites, .photos, .videos, .livePhotos]

    private var newestFirst: Bool { album?.newestFirst.wrappedValue ?? newestFirstAll }
    private var order: Binding<Bool> { album?.newestFirst ?? $newestFirstAll }
    @State private var shown = ShownPhotos()

    var body: some View {
        let photos = shown.make(assets, filter, newestFirst: newestFirst), list = photos.list
        GeometryReader { geo in
            if assets.isEmpty && !loading { empty } else { gridView(photos, geo) }
        }
        .background(Color.appBackground)
        .overlay(alignment: .top) {
            // behind the title and the status bar once the header has scrolled away
            TopBlur().frame(height: 24).opacity(titleShown ? 1 : 0)
                .ignoresSafeArea(edges: app.barsAtSide ? .horizontal : [])
        }
        .overlay(alignment: .bottom) {
            // RootView's bar for the selection lives in the Library and Collections only
            if app.selecting && app.showSearch {
                SelectionBar().modifier(SelectionPlace())
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(app.selecting)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar { bar(list) }
        .navigationDestination(isPresented: $showMap) { MapScreen(markers: places) }
        .onDisappear { app.endSelection() }
        // paged on in the viewer: bring that photo's tile on screen, the photo flies back there
        .onChange(of: app.zoomID) { _, id in
            guard openedHere, app.viewer != nil, app.zoomRect != nil, let i = list.firstIndex(where: { $0.id == id }) else { return }
            app.zoomRect = grid.frame(of: i, reveal: true)
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
            guard openedHere, app.viewer != nil else { return }
            Task {   // turned while a photo is open: its tile stands somewhere else now
                try? await Task.sleep(for: .milliseconds(500))
                guard openedHere, app.viewer != nil, app.zoomRect != nil, let i = list.firstIndex(where: { $0.id == app.zoomID }) else { return }
                app.zoomRect = grid.frame(of: i, reveal: true)
            }
        }
        .onChange(of: app.viewer == nil) { _, closed in if closed { openedHere = false } }
    }

    // MARK: Photos

    private func gridView(_ photos: ShownPhotos, _ geo: GeometryProxy) -> some View {
        let list = photos.list
        // under the bars at the side of an iPhone Duo the photos go on
        let sides = app.barsAtSide ? geo.safeAreaInsets : EdgeInsets()
        let width = geo.size.width + sides.leading + sides.trailing, bar = geo.safeAreaInsets.top
        let height = headerHeight(width: width, bar: bar, screen: geo.size.height + bar + geo.safeAreaInsets.bottom)
        let perRow = GridLayout.effective(columns, width: width)
        return PhotoGrid(items: photos.items, columns: columns, topInset: height, controller: grid,
                         fit: false, selection: app.selecting ? app.selected : nil, highlight: nil,
                         hiddenID: app.viewer != nil ? app.zoomID : nil, me: app.userID,
                         onTop: { i in showTitle(i >= perRow) }, onShow: { _ in },
                         onColumns: { columns = $0 },
                         onOpen: { i, rect in open(list, i, rect) },
                         onToggle: { app.toggle($0) }, onSelect: { app.selected = $0 },
                         menu: { a in photoMenu(a) }, trailingBar: sides.trailing,
                         autoplay: app.autoplay && app.viewer == nil && app.memory == nil, startAtTop: true,
                         header: AnyView(header(list, sides: sides)))
            // another order or filter: built anew, from the top
            .id("\(newestFirst)\(filter.rawValue)")
            // beside a sidebar the photos keep clear of it
            .ignoresSafeArea(edges: app.sidebar ? .vertical : .all)
            .overlay {
                if list.isEmpty {
                    Group {
                        if loading { LoadingIndicator() }
                        else { Text(String(localized: "Keine Objekte")).font(.headline).foregroundStyle(.secondary) }
                    }
                    .padding(.top, hero ? height * 0.8 : 0)
                }
            }
    }

    private func headerHeight(width: CGFloat, bar: CGFloat, screen: CGFloat) -> CGFloat {
        guard hero else { return bar + 78 }
        return max(bar + 120, min(width * 1.225, 600, screen * 0.563))   // 492 of 874
    }

    private func header(_ list: [Asset], sides: EdgeInsets) -> some View {
        CollectionHeader(title: title, detail: detail(list), cover: hero ? cover ?? list.first(where: \.isImage)?.id ?? list.first?.id : nil,
                         hero: hero, symbol: symbol, sides: sides, play: list.isEmpty || !hero ? nil : { app.sheet = .slideshow(list) })
    }

    private func detail(_ list: [Asset]) -> String {
        if loading && list.isEmpty && total == nil { return "" }
        return ([album?.status, subtitle].compactMap { $0 }.filter { !$0.isEmpty } + [itemCount(list)]).joined(separator: " · ")
    }

    private func itemCount(_ list: [Asset]) -> String { CollectionText.count((filter == .all ? total : nil) ?? list.count) }

    private var empty: some View {
        ContentUnavailableView {
            Label(title, systemImage: "photo.on.rectangle")
        } description: {
            Text(album?.status ?? (album == nil ? String(localized: "Keine Fotos oder Videos") : String(localized: "Dieses Album ist leer.")))
        } actions: {
            if let add = album?.add {
                Button(String(localized: "Fotos hinzufügen"), action: add).buttonStyle(.glassProminent)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Called while the grid lays out: change the state after that.
    private func showTitle(_ on: Bool) {
        guard on != titleShown else { return }
        Task { @MainActor in withAnimation(.easeOut(duration: 0.18)) { titleShown = on } }
    }

    private func open(_ list: [Asset], _ i: Int, _ rect: CGRect) {
        guard i < list.count else { return }
        openedHere = true
        app.open(list, at: i, from: grid.fillsWindow ? rect : nil)
    }

    // MARK: Bar

    @ToolbarContentBuilder private func bar(_ list: [Asset]) -> some ToolbarContent {
        ToolbarItem(placement: .principal) {
            // the title is in the header; it moves into the bar when the header is gone
            VStack(spacing: 0) {
                Text(title).font(.headline).lineLimit(1)
                if !list.isEmpty { Text(album?.status ?? itemCount(list)).font(.system(size: 12)).foregroundStyle(.secondary) }
            }
            .opacity(titleShown ? 1 : 0).accessibilityHidden(!titleShown)
        }
        .sharedBackgroundVisibility(.hidden)
        if app.selecting {
            ToolbarItem(placement: .topBarLeading) {
                let every = app.selected.count >= list.count
                Button(every ? "Deselect All" : "Select All") { app.selected = every ? [] : Set(list.map(\.id)) }
                    .accessibilityIdentifier("collection.selectAll")
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu { selectionMenu(list) } label: { Image(systemName: "ellipsis") }
                    .accessibilityLabel(String(localized: "More"))
                    .disabled(app.selected.isEmpty)
                Button(role: .close) { withAnimation(.snappy) { app.endSelection() } }
                    .accessibilityIdentifier("collection.cancel")
            }
        } else {
            // (Hidden while it loads: no buttons that go again if there is nothing in it)
            if !assets.isEmpty || loading && hero {
                ToolbarItem(placement: .topBarTrailing) { viewMenu }
            }
            if let menu {
                ToolbarItem(placement: .topBarTrailing) { menu }
            } else if hero, !assets.isEmpty || loading {
                ToolbarItem(placement: .topBarTrailing) { pageMenu(list) }
            }
            if !assets.isEmpty || loading && hero {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(String(localized: "Auswählen")) { withAnimation(.snappy) { app.selecting = true } }
                        .disabled(list.isEmpty)
                        .accessibilityIdentifier("collection.select")
                }
            }
        }
    }

    /// Photos' "…" of a collection
    private func pageMenu(_ list: [Asset]) -> some View {
        Menu {
            Button("Show Map", systemImage: "map") {
                let ids = Set(list.map(\.id))
                Task {
                    places = ((try? await ImmichClient.shared.mapMarkers()) ?? []).filter { ids.contains($0.id) }
                    if places.isEmpty { app.toast("No photos with a location here") } else { showMap = true }
                }
            }
            .disabled(list.isEmpty)
            Button("Start Slideshow", systemImage: "play.rectangle") { app.sheet = .slideshow(list) }.disabled(list.isEmpty)
        } label: { Image(systemName: "ellipsis") }
            .accessibilityLabel("More")
            .accessibilityIdentifier("collection.more")
    }

    /// Order, filter and tile size, built like the Library's menu.
    private var viewMenu: some View {
        Menu {
            Picker("Sort", selection: order) {
                Text("Sort by Newest First").tag(true)
                Text("Sort by Oldest First").tag(false)
            }
            .pickerStyle(.inline).labelsHidden()
            Section("Filter:") {
                Picker("Filter", selection: $filter) {
                    ForEach(Self.filters) { f in Label(L(f.title), systemImage: f.icon).tag(f) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            Section {
                Menu("View Options") {
                    Button("Zoom In", systemImage: "plus.magnifyingglass") { columns = GridZoom.steps.last { $0 < columns } ?? columns }
                        .disabled(columns == GridZoom.steps.first)
                    Button("Zoom Out", systemImage: "minus.magnifyingglass") { columns = GridZoom.steps.first { $0 > columns } ?? columns }
                        .disabled(columns == GridZoom.steps.last)
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(filter == .all ? Color.primary : Color.accentColor)
        }
        .accessibilityLabel(String(localized: "Sortieren und Zoomen"))
        .accessibilityIdentifier("collection.view")
    }

    // MARK: Menus

    @ViewBuilder private func selectionMenu(_ list: [Asset]) -> some View {
        let chosen = list.filter { app.selected.contains($0.id) }
        AssetMenu(assets: chosen, style: .selection, present: { app.sheet = $0 }) {
            withAnimation(.snappy) { app.endSelection() }
        }
        if let album {
            Section {
                if chosen.count == 1, let a = chosen.first, let setCover = album.setCover {
                    Button(String(localized: "Als Schlüsselfoto festlegen"), systemImage: "photo") { setCover(a); app.endSelection() }
                }
                if let remove = album.remove, album.canRemove?(chosen.map(\.id)) ?? true {
                    Button(String(localized: "Aus Album entfernen"), systemImage: "rectangle.stack.badge.minus") {
                        let ids = chosen.map(\.id)
                        withAnimation(.snappy) { app.endSelection() }
                        remove(ids)
                    }
                }
            }
        }
    }

    /// Long press on a photo: the Library's menu plus what the album adds; view-only items get what they allow.
    private func photoMenu(_ a: Asset) -> UIMenu {
        let base = SharedItems.isShared([a]) ? sharedMenu(a)
            : AssetMenuUIKit.context(a, app: app, timeline: timeline) { onRemove?(a.id) }
        guard let album else { return base }
        var extra: [UIMenuElement] = []
        if let setCover = album.setCover {
            extra.append(UIAction(title: String(localized: "Als Schlüsselfoto festlegen"), image: UIImage(systemName: "photo")) { _ in setCover(a) })
        }
        if let remove = album.remove, album.canRemove?([a.id]) ?? true {
            extra.append(UIAction(title: String(localized: "Aus Album entfernen"), image: UIImage(systemName: "rectangle.stack.badge.minus")) { _ in remove([a.id]) })
        }
        return UIMenu(children: base.children + [UIMenu(options: .displayInline, children: extra)])
    }

    private func sharedMenu(_ a: Asset) -> UIMenu {
        let ids = [a.id], app = self.app
        return UIMenu(children: [
            UIAction(title: String(localized: "Teilen"), image: UIImage(systemName: "square.and.arrow.up")) { _ in Task { await ShareService.share(ids, app: app) } },
            UIAction(title: String(localized: "Save to Library"), image: UIImage(systemName: "square.and.arrow.down")) { _ in Task { await SharedItems.save(ids, app: app) } },
            UIAction(title: String(localized: "Kopieren"), image: UIImage(systemName: "doc.on.doc")) { _ in Task { await AssetActions.copy([a], app: app) } },
        ])
    }
}

/// The photos on the page and their grid items, kept while nothing about them changes: the page is evaluated again on
/// every tap of a selection, and the grid sees at once that it is the very same list. (Comparing arrays that share
/// their storage costs nothing.)
@MainActor
final class ShownPhotos {
    private(set) var list: [Asset] = []
    private(set) var items: [GridItemRef] = []
    private var source: [Asset] = []
    private var filter = LibraryFilter.all
    private var newestFirst = true

    func make(_ assets: [Asset], _ filter: LibraryFilter, newestFirst: Bool) -> ShownPhotos {
        guard assets != source || filter != self.filter || newestFirst != self.newestFirst else { return self }
        source = assets; self.filter = filter; self.newestFirst = newestFirst
        list = CollectionOrder.sorted(filter == .all ? assets : assets.filter { CollectionOrder.matches($0, filter) }, newestFirst: newestFirst)
        items = list.map { .asset($0, bucket: "") }
        return self
    }
}

/// What an album adds to the shared page. nil = not possible (view-only shared albums).
struct AlbumGridActions {
    let newestFirst: Binding<Bool>
    var setCover: ((Asset) -> Void)? = nil
    var remove: (([String]) -> Void)? = nil
    /// these photos may be taken out (nil: any)
    var canRemove: (([String]) -> Bool)? = nil
    var add: (() -> Void)? = nil
    /// what is going on with the album, in front of the number of items
    var status: String? = nil
}

/// Key photo with title, count and dates (or just the title). Lives inside the grid's scroll view and grows when pulled.
private struct CollectionHeader: View {
    let title: String
    let detail: String
    let cover: String?
    let hero: Bool
    let symbol: String
    /// What the system's bars at the side cover: the picture goes on there, the words don't
    let sides: EdgeInsets
    let play: (() -> Void)?

    var body: some View {
        if hero { keyPhoto } else { plain }
    }

    private var keyPhoto: some View {
        ZStack(alignment: .bottomLeading) {
            if let cover { AssetThumb(id: cover, size: .preview).id(cover) } else { Color.appFill }
            LinearGradient(colors: [.black.opacity(0.35), .clear, .clear, .black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 34, weight: .bold)).lineLimit(2).minimumScaleFactor(0.7)
                    if !detail.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: symbol).font(.system(size: 11, weight: .medium)).accessibilityHidden(true)
                            Text(detail).lineLimit(1).accessibilityIdentifier("collection.count")
                        }
                        .font(.system(size: 13, weight: .medium))
                    }
                }
                .foregroundStyle(.white).shadow(color: .black.opacity(0.4), radius: 8)
                Spacer(minLength: 0)
                if let play {
                    Button(action: play) {
                        Image(systemName: "play.fill").font(.system(size: 16)).foregroundStyle(.white).frame(width: 24, height: 24)
                    }
                    .buttonStyle(.glass).buttonBorderShape(.circle)
                    .accessibilityLabel(String(localized: "Diashow"))
                }
            }
            .padding(.horizontal, 16).padding(.bottom, 16)
            .padding(.leading, sides.leading).padding(.trailing, sides.trailing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .padding(.bottom, 2)
    }

    private var plain: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.system(size: 34, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
            if !detail.isEmpty {
                HStack(spacing: 5) {
                    Image(systemName: symbol).accessibilityHidden(true)
                    Text(detail).lineLimit(1).accessibilityIdentifier("collection.count")
                }
                .font(.system(size: 13, weight: .medium))
            }
        }
        .padding(.horizontal, 16).padding(.bottom, 12)
        .padding(.leading, sides.leading).padding(.trailing, sides.trailing)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
    }
}

/// Order and filter of a collection.
enum CollectionOrder {
    /// Most lists arrive already in one of the two orders: then no sort (this runs on every change of the selection).
    static func sorted(_ list: [Asset], newestFirst: Bool) -> [Asset] {
        var up = true, down = true
        for (a, b) in zip(list, list.dropFirst()) {
            if a.date > b.date { up = false } else if a.date < b.date { down = false }
            if !up && !down { break }
        }
        if newestFirst ? down : up { return list }
        if newestFirst ? up : down { return list.reversed() }
        return list.sorted { newestFirst ? $0.date > $1.date : $0.date < $1.date }
    }

    static func matches(_ a: Asset, _ f: LibraryFilter) -> Bool {
        switch f {
        case .favorites: a.isFavorite
        case .photos: a.isImage
        case .videos: a.isVideo
        case .livePhotos: a.isLivePhoto
        default: true
        }
    }
}

enum CollectionText {
    static func count(_ n: Int) -> String { n == 1 ? String(localized: "1 Objekt") : String(localized: "\(n) Objekte") }

    /// "14 July 2026", "3 Sep – 9 Oct 2026", "Mar 2019 – Oct 2026" (capture dates are wall-clock times kept as UTC)
    static func range(_ a: Date?, _ b: Date?) -> String {
        guard let a, let b else { return "" }
        let from = min(a, b), to = max(a, b), cal = Calendar.wall
        if cal.isDate(from, inSameDayAs: to) { return Fmt.dayLongMonthYear.string(from: from) }
        if cal.component(.year, from: from) == cal.component(.year, from: to) { return days.string(from: from, to: to) }
        return Fmt.monthShortYear.string(from: from) + " – " + Fmt.monthShortYear.string(from: to)
    }

    private static let days: DateIntervalFormatter = {
        let f = DateIntervalFormatter()
        f.timeZone = DateParsing.utc
        f.dateTemplate = "dMMMy"
        return f
    }()
}
