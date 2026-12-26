import SwiftUI

/// Abschnitte der Sammlungen (Reihenfolge per „Neu anordnen“ änderbar).
enum Sec: String, CaseIterable {
    case memories, pinned, albums, sharedAlbums, folders, people, featured, recentDays, trips, mediaTypes, others
    var title: String {
        switch self {
        case .memories: String(localized: "Rückblicke"); case .pinned: String(localized: "Angepinnt"); case .albums: String(localized: "Alben"); case .sharedAlbums: String(localized: "Shared Albums"); case .folders: String(localized: "Ordner"); case .people: String(localized: "Personen")
        case .featured: String(localized: "Empfohlene Fotos"); case .recentDays: String(localized: "Letzte Tage"); case .trips: String(localized: "Reisen")
        case .mediaTypes: String(localized: "Medienarten"); case .others: String(localized: "Sonstige")
        }
    }
}

/// Ein Eintrag unter „Angepinnt“: eine Medienart/Sonstiges oder ein ganzer Abschnitt.
enum PinItem: Hashable {
    case category(Category)
    case section(Sec)
    case album(String)

    static let defaults = "favorites,recentlySaved,map,videos,screenshots,trash"
    static let sectionSuggestions: [Sec] = [.people, .albums, .sharedAlbums, .trips, .memories, .featured, .mediaTypes, .others]
    /// what may be pinned as a whole; Drime's folders only where there are any
    @MainActor static var suggestions: [PinItem] {
        (sectionSuggestions + (FolderStore.shared.paths.isEmpty ? [] : [.folders])).map(PinItem.section)
    }

    var key: String {
        switch self { case .category(let c): c.rawValue; case .section(let s): "s." + s.rawValue; case .album(let id): "a." + id }
    }
    init?(key: String) {
        if key.hasPrefix("a.") { self = .album(String(key.dropFirst(2))) }
        else if key.hasPrefix("s."), let s = Sec(rawValue: String(key.dropFirst(2))) { self = .section(s) }
        else if let c = Category(rawValue: key) { self = .category(c) }
        else { return nil }
    }
    var title: String {
        switch self { case .category(let c): c.title; case .section(let s): s.title; case .album(let id): AlbumNames.byID[id] ?? String(localized: "Album") }
    }
    var icon: String {
        switch self {
        case .category(let c): c.icon
        case .album: "rectangle.stack"
        case .section(let s):
            switch s {
            case .people: "person.2"; case .albums: "rectangle.stack"; case .sharedAlbums: "person.2.crop.square.stack"; case .folders: "folder"; case .trips: "airplane"; case .memories: "clock.arrow.circlepath"
            case .featured: "sparkles"; case .mediaTypes: "photo.on.rectangle"; case .others: "ellipsis.circle"; default: "square"
            }
        }
    }
    /// The page it opens
    @MainActor func route(_ model: CollectionsModel) -> CollectionRoute {
        switch self {
        case .category(let c): return .category(c)
        case .album(let id): return .album(AlbumRef(id: id, name: title))
        case .section(let s):
            switch s {
            case .people: return .allPeople
            case .albums: return .allAlbums
            case .sharedAlbums: return .allSharedAlbums
            case .folders: return .folder(FolderStore.shared.root)
            case .trips: return .allTrips
            case .featured: return .featured
            case .mediaTypes: return .allMediaTypes
            case .others: return .allOthers
            default: return .allMemories
            }
        }
    }
    static func parse(_ raw: String) -> [PinItem] {
        raw.split(separator: ",").compactMap { PinItem(key: String($0)) }
            .filter { if case .album(let id) = $0 { AlbumNames.byID.isEmpty || AlbumNames.byID[id] != nil } else { true } }
    }
    static func join(_ items: [PinItem]) -> String { items.map(\.key).joined(separator: ",") }
}

struct CardSideKey: EnvironmentKey { static let defaultValue: CGFloat = 128 }
extension EnvironmentValues {
    var cardSide: CGFloat {
        get { self[CardSideKey.self] }
        set { self[CardSideKey.self] = newValue }
    }
}

/// Karte für einen angepinnten Eintrag.
struct PinCard: View {
    let item: PinItem
    let model: CollectionsModel
    var place = "pinned"
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.cardSide) private var side
    @State private var cover: String?

    var body: some View {
        CollectionTile(route: route, place: place) { card.tilePicture() }
            .accessibilityIdentifier("pin.\(item.key)")
            .task(id: item) { cover = await coverID() }
            .onChange(of: PhotoIndex.shared.version) {
                if let id = cover, PhotoIndex.shared.item(id)?.asset.isHidden != false { cover = nil }
            }
    }

    private var route: CollectionRoute { item.route(model) }

    @ViewBuilder private var card: some View {
        switch item {
        case .category(.recentlySaved):
            MosaicCard(ids: Array(timeline.allLoaded.suffix(4).reversed().map(\.id)), title: item.title)
        case .category(.map):
            MapCard(markers: model.markers)
        case .section(.folders):
            FolderCard(path: FolderStore.shared.root)
        case .category(let c) where c.locked:
            // the album's own symbol, not a lock
            RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.appFill2)
                .frame(width: side, height: side)
                .overlay { Image(systemName: c.icon).font(.system(size: 24)).foregroundStyle(.secondary) }
                .overlay(alignment: .bottomLeading) {
                    Text(item.title).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary)
                        .lineLimit(2).multilineTextAlignment(.leading).padding(10)
                }
        default:
            SmallCard(assetID: currentCover, title: item.title,
                      badge: item == .category(.favorites) ? "heart.fill" : nil)
                .overlay {
                    if currentCover == nil {
                        Image(systemName: item.icon).font(.system(size: 28)).foregroundStyle(.secondary).offset(y: -10)
                    }
                }
        }
    }

    // Albums often finish loading after the pin appears. Observe their current
    // cover directly so a new key photo or removal also updates a visible pin.
    private var currentCover: String? {
        switch item {
        case .album(let id): return model.albums.first { $0.id == id }?.albumThumbnailAssetId
        case .section(.albums): return model.albums.first?.albumThumbnailAssetId
        case .section(.sharedAlbums): return AlbumSort.modified.apply(model.sharedAlbums).first?.albumThumbnailAssetId
        default: return cover
        }
    }

    /// Titelbild: neuestes passendes Objekt.
    private func coverID() async -> String? {
        let all = timeline.allLoaded
        switch item {
        case .category(.favorites): return all.last(where: \.isFavorite)?.id
        case .category(.videos): return all.last(where: \.isVideo)?.id
        case .category(let c):
            if c.locked || c == .map || c == .recentlySaved || c == .duplicates { return nil }
            return await CategoryLoader.load(c, timeline: timeline).last?.id
        case .album, .section(.albums), .section(.sharedAlbums), .section(.people), .section(.folders): return nil
        case .section(.featured): return model.featured.first?.id
        case .section(.memories): return MemoryCenter.shared.items.first?.key.id
        case .section: return timeline.shownLoaded.last(where: \.isImage)?.id
        }
    }
}

/// „Bearbeiten“ bei Angepinnt: entfernen, sortieren, aus Vorschlägen hinzufügen.
struct PinnedEditor: View {
    @Binding var raw: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let pinned = PinItem.parse(raw)
        let albums = AlbumNames.byID.sorted { $0.value.localizedStandardCompare($1.value) == .orderedAscending }.map { PinItem.album($0.key) }
        let suggestions = PinItem.suggestions + albums + Category.allCases.map(PinItem.category)
        NavigationStack {
            List {
                Section {
                    ForEach(pinned, id: \.self) { p in
                        Text(p.title).font(.system(size: 19, weight: .semibold))
                    }
                    .onDelete { idx in Haptics.light(); var l = pinned; l.remove(atOffsets: idx); raw = PinItem.join(l) }
                    .onMove { from, to in Haptics.light(); var l = pinned; l.move(fromOffsets: from, toOffset: to); raw = PinItem.join(l) }
                }
                Section(String(localized: "Vorschläge")) {
                    ForEach(suggestions.filter { !pinned.contains($0) }, id: \.self) { p in
                        Button { Haptics.light(); raw = PinItem.join(pinned + [p]) } label: {
                            HStack(spacing: 14) {
                                Image(systemName: "plus.circle.fill").symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .green).font(.system(size: 22))
                                Text(p.title).font(.system(size: 19, weight: .semibold)).foregroundStyle(.primary)
                            }
                        }
                    }
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle(String(localized: "Angepinnt"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                }
            }
        }
    }
}

/// Two columns of square cards, 16 from the edges and 8 apart (Pinned, Days); more of them on an iPad.
struct CardGrid<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var width: CGFloat = AppWindow.bounds.width
    var body: some View {
        // the window's width, not the screen's (Split View)
        let n = max(2, Int((width - 32) / 200))
        ScrollView {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: n), spacing: 8, content: content)
                .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 90)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .environment(\.cardSide, (width - 32 - CGFloat(n - 1) * 8) / CGFloat(n))
        .background(Color.appBackground)
    }
}

/// Tap on "Pinned ›": everything pinned, large.
struct PinnedScreen: View {
    let items: [PinItem]
    let model: CollectionsModel
    @AppStorage("pinned") private var pinnedRaw = PinItem.defaults
    @State private var editing = false
    var body: some View {
        CardGrid { ForEach(items, id: \.self) { p in PinCard(item: p, model: model, place: "allPinned") } }
            .navigationTitle(String(localized: "Angepinnt"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button("Edit") { editing = true } } }
            .sheet(isPresented: $editing) { PinnedEditor(raw: $pinnedRaw) }
    }
}

/// Tap on "Recent Days ›": the same cards, one per day.
struct DaysScreen: View {
    let model: CollectionsModel
    var body: some View {
        CardGrid {
            ForEach(model.days) { d in
                CollectionTile(route: .day(d), place: "allDays") {
                    SmallCard(assetID: model.dayCovers[d.day] ?? d.keyAsset.id, title: Fmt.relativeDay(d.day, fallback: Fmt.dayMonthYear)).tilePicture()
                }
            }
        }
        .navigationTitle("Days")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Tap on "Trips ›": one large card per trip with its dates, all of them or those of one year.
struct TripsScreen: View {
    let model: CollectionsModel
    @State private var year = 0

    var body: some View {
        let years: [Int] = Array(Set(model.trips.map { Calendar.wall.component(.year, from: $0.end) }).sorted(by: >).prefix(4))
        let list = model.trips.filter { year == 0 || Calendar.wall.component(.year, from: $0.end) == year }
        ScrollView {
            if !years.isEmpty {
                GlassSegments(items: [0] + years, selection: $year) { $0 == 0 ? "All" : String($0) }.fixedSize()
                    .padding(.top, 10)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300), spacing: 20)], spacing: 20) {
                ForEach(list) { t in
                    CollectionTile(route: .trip(t), place: "allTrips") {
                        LargeCard(assetID: t.cover, title: t.title, subtitle: CollectionText.range(t.start, t.end)).tilePicture(radius: LargeCard.radius)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.top, 10).padding(.bottom, 90)
        }
        .background(Color.appBackground)
        .overlay { if list.isEmpty { ContentUnavailableView("No Trips", systemImage: "airplane") } }
        .navigationTitle(String(localized: "Reisen"))
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Photos' large square card (Memories, Trips): corners 27, title 26 bold, dates in small capitals.
struct LargeCard: View {
    static let radius: CGFloat = 27
    let assetID: String?
    let title: String
    let subtitle: String
    /// a memory: a play button at the lower right
    var play = false
    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .continuous)
        Color.appFill
            .aspectRatio(1, contentMode: .fit)
            .overlay { if let assetID { AssetThumb(id: assetID, size: .preview) } }
            .overlay { LinearGradient(colors: [.clear, .clear, .black.opacity(0.5)], startPoint: .top, endPoint: .bottom) }
            .clipShape(shape)
            .overlay(alignment: .bottom) {
                HStack(alignment: .bottom, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title).font(.system(size: 26, weight: .bold)).lineLimit(2).minimumScaleFactor(0.8)
                        if !subtitle.isEmpty {
                            Text(subtitle.uppercased()).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        }
                    }
                    .foregroundStyle(.white).shadow(color: .black.opacity(0.35), radius: 6)
                    .multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                    if play {
                        Image(systemName: "play.fill").font(.system(size: 17)).foregroundStyle(.white)
                            .frame(width: 44, height: 44).glassEffect(.regular, in: .circle)
                            .environment(\.colorScheme, .dark)
                    }
                }
                .padding(.leading, 21).padding(.trailing, 16).padding(.bottom, 18)
            }
            .contentShape(shape)
    }
}

/// The switch under the bar of Albums and Trips: the system's segmented control in its large size, on glass.
struct GlassSegments<T: Hashable>: View {
    let items: [T]
    @Binding var selection: T
    let title: (T) -> String
    @State private var width: CGFloat = 0
    @Environment(\.layoutDirection) private var layout

    var body: some View {
        Picker("View", selection: $selection.animation(.smooth(duration: 0.25))) {
            ForEach(items, id: \.self) { Text(title($0)).tag($0) }
        }
        .pickerStyle(.segmented).labelsHidden()
        .controlSize(.extraLarge)
        // not `.interactive()`: that glass takes touches of its own, and a tap now and then never reached the switch
        .glassEffect(.regular, in: .capsule)
        .contentShape(.capsule)
        // a tap anywhere on the capsule counts, also between two names and at its edge
        .overlay { GeometryReader { g in
            Color.clear.onAppear { width = g.size.width }.onChange(of: g.size.width) { _, w in width = w }
        }.allowsHitTesting(false) }
        .simultaneousGesture(SpatialTapGesture().onEnded { tap in
            guard width > 0, !items.isEmpty else { return }
            let i = min(items.count - 1, max(0, Int(tap.location.x / width * CGFloat(items.count))))
            let item = items[layout == .rightToLeft ? items.count - 1 - i : i]
            if item != selection { withAnimation(.smooth(duration: 0.25)) { selection = item } }
        })
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Leerer Abschnitt wie bei Apple: Symbol, Titel, optional Knopf rechts oben.
struct EmptyCard: View {
    let icon: String
    let title: String
    var action: (String, () -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                Image(systemName: icon).font(.system(size: 28)).foregroundStyle(.secondary)
                Spacer()
                if let action {
                    Button(action.0, action: action.1)
                        .font(.callout.weight(.semibold)).foregroundStyle(.blue)
                        .lineLimit(1).minimumScaleFactor(0.8)
                        .buttonStyle(.glass).buttonBorderShape(.capsule)
                }
            }
            .padding(.bottom, 4)
            Text(title).font(.system(size: 17, weight: .semibold)).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 24, style: .continuous).fill(Color.appFill))
        .padding(.horizontal, 16)
    }
}

struct NewAlbumCard: View {
    @Environment(\.cardSide) private var side
    var body: some View {
        RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.appFill)
            .frame(width: side, height: side)
            .overlay { Image(systemName: "plus").font(.system(size: 30, weight: .medium)).foregroundStyle(.blue) }
            .overlay(alignment: .bottomLeading) {
                Text(String(localized: "Neues Album")).font(.system(size: 13, weight: .medium)).foregroundStyle(.primary).padding(10)
            }
    }
}
