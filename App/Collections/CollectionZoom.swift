import SwiftUI

// How Photos opens what lies in Collections: the tile grows into the page and the page shrinks back into its tile –
// with the back button, the swipe from the edge, a pull down or a pinch. This is the system's zoom transition; section
// headers, list rows and the pills under Media Types and Utilities push as usual.

/// A tile's way to its page: the page and the tile it grows from. The same album can stand under Pinned and in the
/// Albums row, so the place is part of `source`.
struct CollectionLink: Hashable {
    let route: CollectionRoute
    let source: String
}

/// The tile around a picture, for `tilePicture`
struct TileSource {
    let id: String
    let space: Namespace.ID
}

private struct CollectionSpaceKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }
private struct TileSourceKey: EnvironmentKey { static let defaultValue: TileSource? = nil }
extension EnvironmentValues {
    /// Set by a navigation stack that has a destination for `CollectionLink`; nil: tiles push
    var collectionSpace: Namespace.ID? {
        get { self[CollectionSpaceKey.self] }
        set { self[CollectionSpaceKey.self] = newValue }
    }
    var tileSource: TileSource? {
        get { self[TileSourceKey.self] }
        set { self[TileSourceKey.self] = newValue }
    }
}

/// iOS 26 can leave the tile invisible after an interactive swipe back (Apple forums 796805, 807715). A tile is built
/// anew once its page is gone; its picture comes from the memory cache, so nothing is seen of it.
@MainActor @Observable
final class ZoomReturns {
    static let shared = ZoomReturns()
    private(set) var count: [String: Int] = [:]
    func done(_ source: String) { count[source, default: 0] += 1 }
}

/// A tile that opens a collection. The picture in its label carries `tilePicture`.
struct CollectionTile<Label: View>: View {
    let route: CollectionRoute
    /// where the tile stands ("pinned", "albums" …)
    let place: String
    @ViewBuilder let label: () -> Label
    @Environment(\.collectionSpace) private var space

    var body: some View {
        if let space {
            let source = place + "/" + route.sourceKey
            NavigationLink(value: CollectionLink(route: route, source: source)) {
                label().environment(\.tileSource, TileSource(id: source, space: space))
            }
            .buttonStyle(.plain)
        } else {
            NavigationLink(value: route) { label() }.buttonStyle(.plain)
        }
    }
}

extension CollectionRoute {
    /// Names the route in a tile's source id
    var sourceKey: String {
        switch self {
        case .assets(let title, _): "assets." + title
        case .category(let c): "category." + c.rawValue
        case .featured: "featured"
        case .album(let a): "album." + a.id
        case .person(let p): "person." + p.id
        case .albumFolder(let id): "albumFolder." + id
        case .folder(let p): "folder." + p
        case .folderPhotos(let p): "folderPhotos." + p
        case .smart(let id): "smart." + id
        case .trip(let t): "trip." + t.id
        case .day(let d): "day.\(d.day.timeIntervalSinceReferenceDate)"
        case .allAlbums: "allAlbums"
        case .allSharedAlbums: "allSharedAlbums"
        case .sharedActivity: "sharedActivity"
        case .allPeople: "allPeople"
        case .allGroups: "allGroups"
        case .group(let g): "group." + g.id
        case .allDays: "allDays"
        case .allTrips: "allTrips"
        case .allMemories: "allMemories"
        case .allMediaTypes: "allMediaTypes"
        case .allOthers: "allOthers"
        case .allPinned: "allPinned"
        }
    }
}

private struct ZoomFrom: ViewModifier {
    let source: TileSource?
    let radius: CGFloat

    func body(content: Content) -> some View {
        if let source {
            content
                .matchedTransitionSource(id: source.id, in: source.space) {
                    $0.clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                }
                .id(ZoomReturns.shared.count[source.id] ?? 0)
        } else {
            content
        }
    }
}

private struct TilePicture: ViewModifier {
    let radius: CGFloat
    @Environment(\.tileSource) private var source
    func body(content: Content) -> some View { content.modifier(ZoomFrom(source: source, radius: radius)) }
}

extension View {
    /// The part of a `CollectionTile` that grows into the page, with its corner radius (at most half the tile).
    func tilePicture(radius: CGFloat = 14) -> some View { modifier(TilePicture(radius: radius)) }

    /// The page a tile grew into
    func grown(from source: String, in space: Namespace.ID) -> some View {
        navigationTransition(.zoom(sourceID: source, in: space))
            .onDisappear { ZoomReturns.shared.done(source) }
    }

    /// A memory's card; the player grows out of the card that was tapped.
    func memoryCard(_ m: Memory, place: String, radius: CGFloat, in space: Namespace.ID?) -> some View {
        modifier(ZoomFrom(source: space.map { TileSource(id: MemoryZoom.id(m, place), space: $0) }, radius: radius))
    }
}

/// The card a memory was opened from. Opened otherwise (widget, album, "Up Next") there is none.
@MainActor
enum MemoryZoom {
    private static var last: (memory: String, place: String)?
    static func id(_ m: Memory, _ place: String) -> String { "memory/" + place + "/" + m.id }
    static func open(_ m: Memory, from place: String, app: AppModel) {
        last = (m.id, place)
        app.memory = m
    }
    static func source(_ m: Memory) -> String { id(m, last?.memory == m.id ? last?.place ?? "" : "") }
}

// MARK: - Single photos in rows and small grids

/// Where the photos of a page drawn by SwiftUI stand on screen (Featured Photos, Duplicates, Large Videos, search
/// results), so that a photo flies out of its tile and back like in the big grids. Not observed: written while scrolling.
@MainActor
final class PhotoTiles {
    fileprivate var frames: [String: CGRect] = [:]
    /// the open viewer was opened from this page
    fileprivate var opened = false

    func open(_ list: [Asset], at i: Int, app: AppModel) {
        guard list.indices.contains(i) else { return }
        opened = true
        app.open(list, at: i, from: frame(list[i].id))
    }

    /// nil: scrolled away
    fileprivate func frame(_ id: String) -> CGRect? {
        guard let f = frames[id], AppWindow.bounds.contains(CGPoint(x: f.midX, y: f.midY)) else { return nil }
        return f
    }
}

private struct PhotoTile: ViewModifier {
    let id: String
    let tiles: PhotoTiles
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content
            // empty while its photo is open, like the tiles of the Library
            .opacity(app.viewer != nil && app.zoomID == id ? 0 : 1)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { f in
                tiles.frames[id] = f
                if tiles.opened, app.viewer != nil, app.zoomID == id { app.zoomRect = tiles.frame(id) }
            }
            .onDisappear { tiles.frames[id] = nil }
    }
}

private struct PhotoTilePage: ViewModifier {
    let tiles: PhotoTiles
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        ScrollViewReader { reader in
            content
                // paged on in the viewer: its tile comes on screen, the photo flies back there
                .onChange(of: app.zoomID) { _, id in
                    guard tiles.opened, app.viewer != nil else { return }
                    app.zoomRect = tiles.frame(id)
                    if app.zoomRect == nil { reader.scrollTo(id) }
                }
                .onChange(of: app.viewer == nil) { _, closed in if closed { tiles.opened = false } }
        }
    }
}

extension View {
    /// The tile of a photo in a page with `photoTilePage`; its `ForEach` goes by the photo's id.
    func photoTile(_ id: String, _ tiles: PhotoTiles) -> some View { modifier(PhotoTile(id: id, tiles: tiles)) }
    /// Outside the page's scroll view
    func photoTilePage(_ tiles: PhotoTiles) -> some View { modifier(PhotoTilePage(tiles: tiles)) }
}
