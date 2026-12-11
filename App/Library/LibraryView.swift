import SwiftUI
import CoreImage

struct LibraryView: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var gridSubtitle = ""
    /// Monate/Jahre werden beim ersten Öffnen gebaut und danach wie das Raster nur ausgeblendet (GitHub #44)
    @State private var monthsBuilt = false
    @State private var yearsBuilt = false
    /// Photo behind Months / Years (blurred and darkened), following the month or year in view
    @State private var monthsBackdrop: String?
    @State private var yearsBackdrop: String?
    /// The scale on screen and the one leaving it: the switch is animated here with Photos' timings,
    /// whatever animation the button that changed `app.scale` used
    @State private var shown: LibraryScale?
    @State private var leaving: LibraryScale?
    @State private var settle = 0

    private var current: LibraryScale { shown ?? app.scale }

    var body: some View {
        let current = self.current
        ZStack(alignment: .top) {
            ScaleBackdrop(id: current == .years ? yearsBackdrop : monthsBackdrop)
                .opacity(current == .all ? 0 : 1)
            // Das Raster bleibt bestehen und wird nur ausgeblendet: es jedes Mal neu aufzubauen (80 000 Kacheln) ließ
            // das Umschalten Jahre/Monate/Alle ruckeln (GitHub #37) – und so bleibt auch die Scrollposition erhalten
            AllGrid(subtitle: $gridSubtitle)
                .modifier(look(.all))
                .allowsHitTesting(current == .all)
                .accessibilityHidden(current != .all)
            if monthsBuilt || current == .months {
                MonthsList(backdrop: $monthsBackdrop)
                    .modifier(look(.months))
                    .allowsHitTesting(current == .months)
                    .accessibilityHidden(current != .months)
                    .transition(AnyTransition.scale(scale: 1.08).combined(with: .opacity))
                    .onAppear { monthsBuilt = true }
            }
            if yearsBuilt || current == .years {
                YearsList(backdrop: $yearsBackdrop)
                    .modifier(look(.years))
                    .allowsHitTesting(current == .years)
                    .accessibilityHidden(current != .years)
                    .transition(AnyTransition.scale(scale: 1.08).combined(with: .opacity))
                    .onAppear { yearsBuilt = true }
            }
            // Photos shows no header over Months and Years; leaving "All" it is gone in ≈ 50 ms
            if current == .all {
                LibraryHeader(subtitle: gridSubtitle)
                    .transition(AnyTransition.asymmetric(insertion: AnyTransition.opacity.animation(.easeOut(duration: 0.2)),
                                                         removal: AnyTransition.opacity.animation(.linear(duration: 0.05))))
            }
        }
        // from here on the layers follow `shown`, so that a change of `app.scale` is animated only below
        .onAppear { if shown == nil { shown = app.scale } }
        .onChange(of: app.scale) { old, new in
            let from = shown ?? old
            guard from != new else { return }
            withAnimation(ScaleLook.animation(from: from, to: new)) { leaving = from; shown = new }
            // once the old scale is out of sight, park it where it will next come in from
            settle += 1
            let token = settle
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(600))
                guard settle == token else { return }
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { leaving = nil }
            }
        }
        .overlay {
            if timeline.buckets.isEmpty {
                if timeline.loading { ProgressView().tint(Color.primary) }
                else if let e = timeline.error {
                    ContentUnavailableView {
                        Label(String(localized: "Server nicht erreichbar"), systemImage: "wifi.exclamationmark")
                    } description: { Text(e) } actions: {
                        Button(String(localized: "Erneut versuchen")) { Task { await timeline.reload() } }
                            .buttonStyle(.glassProminent)
                        // Ausweg statt Neuinstallation, wenn die Adresse nicht (mehr) stimmt
                        Button(String(localized: "Abmelden / anderer Server")) { app.signOut(timeline) }
                    }
                } else {
                    ContentUnavailableView(String(localized: "Noch keine Fotos"), systemImage: "photo.on.rectangle")
                }
            }
        }
        .sheet(isPresented: Binding(get: { app.showBackup }, set: { app.showBackup = $0 })) { BackupView() }
    }
}

extension LibraryView {
    /// How a scale layer looks: on screen, leaving toward `current`, or waiting to come in from it.
    private func look(_ layer: LibraryScale) -> ScaleLook {
        let current = self.current
        if layer == current { return ScaleLook() }
        if layer == leaving {
            switch (layer, current) {
            case (.all, _): return ScaleLook(opacity: 0, scale: 0.95)          // cross-zoom out of the grid
            case (_, .all): return ScaleLook(opacity: 0, scale: 0.92)          // the cards shrink toward their place
            default: return ScaleLook(opacity: 0)                              // Months ↔ Years: cross-fade
            }
        }
        switch (layer, current) {
        case (.all, _): return ScaleLook(opacity: 0)                           // the grid only fades in
        case (_, .all): return ScaleLook(opacity: 0, scale: 1.08)              // zooms in from the grid
        case (.months, _): return ScaleLook(opacity: 0, y: 45)                 // springs ≈ 45 pt into place
        default: return ScaleLook(opacity: 0, y: -45)
        }
    }
}

/// Scale layer state, measured from Photos (iOS 26): All → Months/Years header gone in ≈ 50 ms and a ≈ 200 ms
/// cross-zoom; Months ↔ Years a cross-fade with a ≈ 45 pt spring (≈ 350 ms); back to All the cards shrink toward
/// their place while the grid fades in (≈ 300 ms).
struct ScaleLook: ViewModifier {
    var opacity: Double = 1
    var scale: CGFloat = 1
    var y: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .offset(y: y)
            .opacity(opacity)
    }

    static func animation(from: LibraryScale, to: LibraryScale) -> Animation {
        switch (from, to) {
        case (.all, _): return .easeOut(duration: 0.2)
        case (_, .all): return .easeInOut(duration: 0.3)
        default: return .spring(duration: 0.35, bounce: 0.15)
        }
    }
}

/// Großer Titel über den Fotos mit weichem Verlauf – wie in Apple Fotos (iOS 26).
struct LibraryHeader: View {
    let subtitle: String
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var confirmSignOut = false

    /// Wie Apple („2 Objekte synchronisieren …“): Backup bzw. fehlende Verbindung statt Datum.
    private var status: String? {
        let b = BackupEngine.shared
        if b.phase == .uploading, b.total > 0 { return String(localized: "\(b.total - b.finished) Objekte werden gesichert …") }
        if Connectivity.shared.serverOffline { return String(localized: "Offline – nur Vorschauen") }
        return nil
    }

    var body: some View {
        @Bindable var app = app
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 2) {
                Text(String(localized: "Mediathek"))
                    .font(.system(size: 34, weight: .bold))
                // swaps without animation, like Photos
                Text(app.filter != .all ? app.filter.title : status ?? subtitle)
                    .font(.system(size: 15, weight: .semibold))
            }
            .foregroundStyle(.primary)
            .shadow(color: Color.appBackground.opacity(0.35), radius: 6)
            Spacer()
            GlassEffectContainer {
                HStack(spacing: 12) {
                    if app.selecting {
                        HStack(spacing: 0) {
                            Menu { libraryMenu } label: {
                                Image(systemName: "line.3.horizontal.decrease").font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.primary).frame(width: 50, height: 46).contentShape(.rect)
                            }
                            SelectionMenuButton()
                        }
                        .padding(.horizontal, 4)
                        .glassEffect(.regular.interactive(), in: .capsule)
                        Button { withAnimation(.snappy) { app.endSelection() } } label: {
                            Image(systemName: "xmark").font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(.primary).frame(width: 46, height: 46).contentShape(.rect)
                        }
                        .glassEffect(.regular.interactive(), in: .circle)
                    } else {
                        Menu { libraryMenu } label: {
                            Image(systemName: "line.3.horizontal.decrease")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(app.libraryCustomized ? Color.black : Color.primary)
                                .frame(width: 44, height: 44)
                                .background { if app.libraryCustomized { Circle().fill(.blue).padding(3) } }
                        }
                        .glassEffect(.regular.interactive(), in: .circle)
                        Button { withAnimation(.snappy) { app.selecting = true } } label: {
                            Text(String(localized: "Auswählen"))
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(.primary)
                                .padding(.horizontal, 18)
                                .frame(height: 44)
                        }
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 30)
        .background(alignment: .top) { TopBlur() }
        // Abmelden löscht Offline-Vorschauen und Zwischenspeicher → vorher nachfragen
        .confirmationDialog(String(localized: "Abmelden"), isPresented: $confirmSignOut, titleVisibility: .visible) {
            Button(String(localized: "Abmelden"), role: .destructive) { app.signOut(timeline) }
            Button(String(localized: "Abbrechen"), role: .cancel) {}
        }
    }

    /// Aufbau wie das Fotos-Menü: Sortierung, Darstellungsoptionen, Filter.
    @ViewBuilder private var libraryMenu: some View {
        @Bindable var app = app
        Picker(String(localized: "Sortierung"), selection: $app.sortByAdded) {
            Text(String(localized: "Nach zuletzt hinzugefügten Inhalten sortieren")).tag(true)
            Text(String(localized: "Nach Aufnahmedatum sortieren")).tag(false)
        }
        .pickerStyle(.inline)
        Menu {
            Button(String(localized: "Vergrößern"), systemImage: "plus.magnifyingglass") { step(-1) }.disabled(app.columns <= 1)
            Button(String(localized: "Verkleinern"), systemImage: "minus.magnifyingglass") { step(1) }.disabled(app.columns >= GridZoom.steps.last!)
            Toggle(isOn: $app.aspectGrid) { Label(String(localized: "Seitenverhältnisraster"), systemImage: "aspectratio") }
            Toggle(isOn: $app.autoplay) { Label(String(localized: "Videos & Live Photos automatisch abspielen"), systemImage: "play.square") }
            Toggle(isOn: $app.alwaysOriginal) { Label(String(localized: "Original immer anzeigen (HDR)"), systemImage: "sun.max") }
            Section(String(localized: "Anzeigen:")) {
                Toggle(isOn: $app.showScreenshots) { Label(String(localized: "Bildschirmfotos"), systemImage: "camera.viewfinder") }
                Toggle(isOn: $app.showShared) { Label(String(localized: "Mit dir geteilt"), systemImage: "person.2") }
            }
        } label: { Label(String(localized: "Darstellungsoptionen"), systemImage: "eye") }
        Menu {
            Picker(String(localized: "Filter"), selection: $app.filter) {
                ForEach(LibraryFilter.allCases) { f in Label(L(f.title), systemImage: f.icon).tag(f) }
            }
            .pickerStyle(.inline)
        } label: { Label(String(localized: "Filter"), systemImage: "line.3.horizontal.decrease.circle") }
        Divider()
        Button(String(localized: "Einstellungen", table: "Theme"), systemImage: "gearshape") { app.showSettings = true }
        Button(String(localized: "Aktualisieren"), systemImage: "arrow.clockwise") { Task { await timeline.reload() } }
        Button(String(localized: "Abmelden"), systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) { confirmSignOut = true }
    }

    private func step(_ dir: Int) {
        let steps = GridZoom.steps
        let i = steps.firstIndex(of: app.columns) ?? 1
        withAnimation(.snappy) { app.columns = steps[max(0, min(steps.count - 1, i + dir))] }
    }
}

/// Weicher Unschärfe-Verlauf hinter Kopfzeilen wie bei Apple: oben dicht, nach unten ausblendend.
struct TopBlur: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.45),
                                             .init(color: .clear, location: 1)], startPoint: .top, endPoint: .bottom))
            LinearGradient(colors: [Color.appBackground.opacity(0.7), Color.appBackground.opacity(0.3), .clear], startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea(edges: .top)
        .allowsHitTesting(false)
    }
}

/// Gegenstück unten: Verlauf hinter der schwebenden Leiste, damit Text darauf lesbar bleibt.
struct BottomBlur: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.ultraThinMaterial)
                .mask(LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.55),
                                             .init(color: .black, location: 1)], startPoint: .top, endPoint: .bottom))
            LinearGradient(colors: [.clear, Color.appBackground.opacity(0.35), Color.appBackground.opacity(0.75)], startPoint: .top, endPoint: .bottom)
        }
        .frame(height: 190)
        .frame(maxHeight: .infinity, alignment: .bottom)
        .ignoresSafeArea()
        .allowsHitTesting(false)
    }
}

// MARK: - Alle

struct AllGrid: View {
    @Binding var subtitle: String
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var query = LibraryQuery()
    @State private var highlight: String?
    @State private var capsule = ""

    /// Durchgehendes Raster über alle Monate (wie Apple): geladene Fotos oder Platzhalter je Monat.
    /// Mit Filter/Sortierung: die gefilterte Liste (dafür wird alles geladen). Beides ist vorberechnet –
    /// bei 80 000 Objekten darf `body` keine Liste neu bauen.
    private var cells: [GridItemRef] { app.libraryCustomized ? query.cells : timeline.gridCells }
    private var cellIndex: [String: Int] { app.libraryCustomized ? query.index : timeline.gridIndex }

    /// Springt zu `app.revealID` und lässt die Kachel kurz aufleuchten.
    private func reveal() {
        guard let id = app.revealID else { return }
        Task { @MainActor in
            // Monat evtl. noch nicht geladen → kurz nachladen lassen
            for _ in 0..<20 where cellIndex[id] == nil {
                await timeline.loadAll()
                try? await Task.sleep(for: .milliseconds(100))
            }
            // Objekt liegt in einem Stapel und ist nicht die sichtbare Fassung → zur sichtbaren springen
            var target = id
            if cellIndex[id] == nil, let p = (try? await ImmichClient.shared.asset(id))?.stack?.primaryAssetId { target = p }
            guard let i = cellIndex[target] else { app.revealID = nil; return }
            try? await Task.sleep(for: .milliseconds(120))
            grid.scroll(to: i, anchor: .center)
            highlight = target
            app.revealID = nil
            try? await Task.sleep(for: .seconds(1.2))
            withAnimation(.easeOut(duration: 0.5)) { highlight = nil }
        }
    }

    static let range: DateIntervalFormatter = {
        let f = DateIntervalFormatter()
        f.dateTemplate = "dMMMy"   // "28 Nov – 4 Dec 2026", "1–28 Nov 2026"
        return f
    }()

    private func date(_ item: GridItemRef) -> Date {
        switch item {
        case .asset(let a, _): return app.sortByAdded ? (a.addedAt ?? a.date) : a.date
        case .placeholder(let b, _): return timeline.buckets.first(where: { $0.timeBucket == b })?.monthDate ?? .distantPast
        }
    }

    @State private var grid = GridController()
    /// Rahmen der Kachel, aus der die Einzelansicht aufzoomt (und in die sie beim Schließen zurückzoomt)
    @State private var zoomRect: CGRect?
    @Environment(\.zoomNamespace) private var zoomNS

    var body: some View {
        let items = cells
        let app = self.app, timeline = self.timeline, query = self.query
        PhotoGrid(items: items, columns: app.columns,
                  topInset: 120, controller: grid,
                  fit: app.aspectGrid, selection: app.selecting ? app.selected : nil, highlight: highlight,
                  hiddenID: app.viewer != nil ? app.zoomID : nil, me: app.userID,
                  onTop: { i in
                      guard i < items.count else { return }
                      let date = date(items[i])
                      // dense steps: month or year as a capsule; the others show a date range (onRange)
                      switch app.columns {
                      case GridZoom.steps.last!: subtitle = ""; capsule = String(Calendar.wall.component(.year, from: date))
                      case GridZoom.dense: subtitle = ""; capsule = Fmt.monthShortYear.string(from: date)
                      default: capsule = ""
                      }
                  },
                  onShow: { item in
                      switch item {
                      case .placeholder(let b, _): Task { await timeline.load(b) }
                      case .asset(_, let b): if !b.isEmpty { timeline.touch(b) }
                      }
                  },
                  onColumns: { c in app.columns = c },
                  onOpen: { i, rect in
                      guard i < items.count, case .asset(let a, _) = items[i] else { return }
                      zoomRect = rect
                      // noch nicht gesicherte iPhone-Fotos stehen hinter der Server-Zeitleiste
                      let all = app.libraryCustomized ? (query.list ?? []) : timeline.allLoaded + timeline.localAssets.sorted { $0.date < $1.date }
                      app.open(all, at: all.firstIndex { $0.id == a.id } ?? 0, from: rect)
                  },
                  onToggle: { app.toggle($0) },
                  onSelect: { app.selected = $0.filter { !$0.hasPrefix(LocalPending.prefix) } },
                  menu: { a in AssetMenuUIKit.context(a, app: app, timeline: timeline) },
                  // nicht hinter der Einzelansicht oder in anderen Tabs weiterspielen (Akku, Leitung fürs Video vorn)
                  autoplay: app.autoplay && app.tab == .library && app.scale == .all && app.viewer == nil && app.memory == nil,
                  showsScrollIndicator: true,
                  scrubLabel: { i in
                      guard i < items.count else { return nil }
                      switch items[i] {
                      case .asset(let a, _): return Fmt.monthYear.string(from: app.sortByAdded ? (a.addedAt ?? a.date) : a.date)
                      case .placeholder(let b, _): return timeline.buckets.first { $0.timeBucket == b }.map { Fmt.monthYear.string(from: $0.monthDate) }
                      }
                  },
                  onRange: { lo, hi, atEnd in
                      guard lo < items.count, hi < items.count else { return }
                      if app.libraryAtBottom != atEnd {
                          withAnimation(.snappy(duration: atEnd ? 0.16 : 0.23)) {
                              app.libraryAtBottom = atEnd
                              if !atEnd { app.tabsExpanded = false }
                          }
                      }
                      guard app.columns < GridZoom.dense else { return }
                      // like Photos: "4,600 Items" at the newest end, the dates of the visible rows while scrolling
                      if atEnd, !app.libraryCustomized {
                          subtitle = String(localized: "\(timeline.totalCount.formatted()) Items")
                      } else {
                          subtitle = Self.range.string(from: min(date(items[lo]), date(items[hi])), to: max(date(items[lo]), date(items[hi])))
                      }
                  },
                  // Apple shows no footer; ours only when the backup needs a tap (paused, failed)
                  footer: app.libraryCustomized || !LibraryFooter.needsAttention ? nil
                      : AnyView(LibraryFooter(refresh: timeline.totalCount) { app.showBackup = true }))
            .ignoresSafeArea()
            .overlay {
                // Quelle des Zoom-Übergangs: unsichtbar über der Kachel (UIKit-Kacheln können selbst keine sein)
                ZStack(alignment: .topLeading) {
                    if let r = zoomRect, !app.zoomID.isEmpty {
                        Color.clear.frame(width: r.width, height: r.height)
                            .zoomSource(app.zoomID, zoomNS)
                            .offset(x: r.minX, y: r.minY)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
            .overlay {
                if app.libraryCustomized {
                    if query.list == nil { ProgressView().tint(Color.primary) }
                    else if query.list?.isEmpty == true {
                        ContentUnavailableView(String(localized: "Keine Objekte"), systemImage: app.filter.icon,
                                               description: Text(String(localized: "Für „\(app.filter.title)“ gibt es nichts.")))
                    }
                }
            }
            .overlay(alignment: .bottom) {
                // wie Apples Filterleiste: sichtbar machen, dass nicht alles gezeigt wird, mit Ausschalter
                if app.filter != .all && !app.selecting {
                    Button { withAnimation(.snappy) { app.filter = .all } } label: {
                        HStack(spacing: 8) {
                            Image(systemName: app.filter.icon)
                            Text(String(localized: "Gefiltert: \(app.filter.title)")).font(.system(size: 15, weight: .semibold))
                            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                        }
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 16).frame(height: 40)
                        .glassEffect(.regular.interactive(), in: .capsule)
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 118)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .topLeading) {
                if !capsule.isEmpty {
                    Text(capsule).font(.system(size: 30, weight: .bold)).foregroundStyle(.primary)
                        .padding(.horizontal, 16).padding(.vertical, 6)
                        .glassEffect(.regular, in: .capsule)
                        .padding(.leading, 14).padding(.top, 118)
                        .allowsHitTesting(false)
                        .transition(.opacity)
                }
            }
            .onAppear {
                if let t = app.scrollTarget, let first = items.firstIndex(where: { $0.bucket == t }) {
                    grid.scroll(to: first, anchor: .top); app.scrollTarget = nil
                }
                reveal()
            }
            // Raster bleibt im Hintergrund bestehen → Sprungziel aus Jahre/Monate beim Zurückwechseln anwenden
            .onChange(of: app.scale) { _, s in
                guard s == .all, let t = app.scrollTarget, let first = items.firstIndex(where: { $0.bucket == t }) else { return }
                grid.scroll(to: first, anchor: .top); app.scrollTarget = nil
            }
            .onChange(of: app.revealID) { reveal() }
            // In der Einzelansicht weitergewischt → Kachel dieses Fotos ins Bild holen, dorthin zurückzoomen
            .onChange(of: app.zoomID) { _, id in
                guard app.viewer != nil, let i = cellIndex[id] else { return }
                zoomRect = grid.frame(of: i, reveal: true)
                if app.zoomRect != nil { app.zoomRect = zoomRect }   // nur wenn die Mediathek das Foto geöffnet hat
            }
            .onReceive(NotificationCenter.default.publisher(for: .scrollToNewest)) { _ in grid.scrollToEnd() }
            .task(id: query.key(app, timeline)) {
                if app.libraryCustomized { await query.refresh(app: app, timeline: timeline) }
            }
    }

}

/// Gefilterte/umsortierte Mediathek (Menü neben „Auswählen“).
@MainActor @Observable
final class LibraryQuery {
    var list: [Asset]? { didSet {
        cells = (list ?? []).map { .asset($0, bucket: "") }
        index = Dictionary(cells.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { a, _ in a })
    } }
    private(set) var cells: [GridItemRef] = []
    @ObservationIgnored private(set) var index: [String: Int] = [:]

    func key(_ app: AppModel, _ t: TimelineStore) -> String {
        "\(app.sortByAdded)|\(app.filter.rawValue)|\(app.showScreenshots)|\(app.showShared)|\(t.totalCount)|\(t.allLoaded.count)"
    }

    func refresh(app: AppModel, timeline: TimelineStore) async {
        await timeline.loadAll()
        var all = timeline.allLoaded
        func ids(_ c: Category) async -> Set<String> { Set(await CategoryLoader.load(c, timeline: timeline).map(\.id)) }
        if !app.showScreenshots { let shots = await ids(.screenshots); all.removeAll { shots.contains($0.id) } }
        if !app.showShared, !app.userID.isEmpty { all.removeAll { ($0.ownerId ?? app.userID) != app.userID } }
        switch app.filter {
        case .all: break
        case .favorites: all = all.filter(\.isFavorite)
        case .photos: all = all.filter(\.isImage)
        case .videos: all = all.filter(\.isVideo)
        // wie Fotos (REA: PhotosGridToggleLiveFilter / TogglePortraitFilter)
        case .livePhotos: let s = await ids(.livePhotos); all = all.filter { $0.isLivePhoto || s.contains($0.id) }
        case .portrait: let s = await ids(.portrait); all = all.filter { s.contains($0.id) }
        case .screenshots: let s = await ids(.screenshots); all = all.filter { s.contains($0.id) }
        case .edited: let s = await ids(.recentlyEdited); all = all.filter { s.contains($0.id) }
        case .shared: all = all.filter { $0.ownerId != nil && $0.ownerId != app.userID }
        case .notInAlbum:
            let inAlbum = Set(((try? await ImmichClient.shared.search(filter: ["hasAlbums": ["eq": true]], size: 100_000)) ?? []).map(\.id))
            all.removeAll { inAlbum.contains($0.id) }
        }
        if app.sortByAdded { all.sort { ($0.addedAt ?? $0.date) < ($1.addedAt ?? $1.date) } }
        list = all
    }
}

enum GridItemRef: Identifiable, Sendable {
    case asset(Asset, bucket: String)
    case placeholder(bucket: String, index: Int)
    var id: String {
        switch self {
        case .asset(let a, _): a.id
        case .placeholder(let b, let i): "\(b)#\(i)"
        }
    }
    var bucket: String {
        switch self {
        case .asset(_, let b), .placeholder(let b, _): b
        }
    }
}

struct GridCell: View {
    let asset: Asset
    var square = true
    /// Seitenverhältnisraster: ganzes Bild in der quadratischen Kachel (wie Apple).
    var fit = false
    /// nil = keine Auswahl aktiv
    var selected: Bool? = nil
    @Environment(\.zoomNamespace) private var zoomNS

    var body: some View {
        Color.clear
            .aspectRatio(square ? 1 : asset.ratio, contentMode: .fit)
            .overlay {
                if fit && square {
                    AssetThumb(id: asset.id, size: .thumbnail)
                        .aspectRatio(asset.ratio, contentMode: .fit)
                } else {
                    AssetThumb(id: asset.id, size: square ? .thumbnail : .preview)
                }
            }
            .clipped()
            .overlay(alignment: .bottomTrailing) {
                if asset.isVideo {
                    Text(Fmt.duration(asset.durationMs))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .shadow(radius: 3)
                        .padding(5)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if asset.isFavorite {
                    Image(systemName: "heart.fill").font(.system(size: 11)).foregroundStyle(.white)
                        .shadow(radius: 3).padding(5)
                }
            }
            .overlay {
                if selected == true { Color.white.opacity(0.25) }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected == true {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.blue)
                        .shadow(radius: 2).padding(5)
                }
            }
            .contentShape(Rectangle())
            // wie die Mediathek (AssetCell): VoiceOver liest „Foto, 13. September 2026“ statt nur „Favorit“
            .accessibilityElement(children: .ignore)
            .accessibilityLabel((asset.isVideo ? String(localized: "Video, ") : String(localized: "Foto, ")) + Fmt.dayLongMonthYear.string(from: asset.date))
            .accessibilityValue(asset.isFavorite ? String(localized: "Favorit") : "")
            .accessibilityAddTraits(selected == true ? [.isImage, .isSelected] : .isImage)
            .zoomSource(asset.id, zoomNS)
    }
}

/// Zoom-Übergang Raster → Einzelansicht (iOS 18+ Navigation-Transition).
private struct ZoomNamespaceKey: EnvironmentKey { static let defaultValue: Namespace.ID? = nil }
extension EnvironmentValues {
    var zoomNamespace: Namespace.ID? {
        get { self[ZoomNamespaceKey.self] }
        set { self[ZoomNamespaceKey.self] = newValue }
    }
}
extension View {
    @ViewBuilder func zoomSource(_ id: String, _ ns: Namespace.ID?) -> some View {
        if let ns { matchedTransitionSource(id: id, in: ns) } else { self }
    }
}

// MARK: - Monate

struct MonthsList: View {
    /// Photo behind the list (see ScaleBackdrop): the key photo of the month in view
    @Binding var backdrop: String?
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    /// List rows on screen (not observed: only the month they add up to is state)
    @State private var onScreen = MonthRowsOnScreen()
    @State private var monthInView: String?

    /// List (UICollectionView darunter) statt LazyVStack: springt auch bei 116 unterschiedlich hohen Monaten genau
    /// (LazyVStack verschätzte sich → schwarzer Schirm nach „Jahr antippen“). Jede Kachelreihe ist eine eigene Zeile.
    var body: some View {
        let wanted = monthInView.flatMap { MonthMosaic.keyDay(timeline.days(in: $0))?.keyAsset.id }
        ScrollViewReader { proxy in
            List {
                Color.clear.frame(height: 60).plainRow()
                ForEach(timeline.buckets) { b in
                    MonthHeader(bucket: b).id(b.timeBucket).plainRow()
                        .onAppear { track("h", of: b.timeBucket, true) }
                        .onDisappear { track("h", of: b.timeBucket, false) }
                    MonthDays(bucket: b) { row, on in track(row, of: b.timeBucket, on) }
                }
                Color.clear.frame(height: 50).id("ende").plainRow()
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .ignoresSafeArea(edges: .top)
            .task { await arrive(proxy, first: true) }
            // bleibt im Hintergrund bestehen: beim Zurückkommen nur noch zum gewählten Jahr springen
            .onChange(of: app.scale) { _, s in
                guard s == .months, app.scrollTarget != nil else { return }
                Task { await arrive(proxy, first: false) }
            }
            .onChange(of: wanted, initial: true) { _, id in if let id, id != backdrop { backdrop = id } }
        }
    }

    /// A row of `bucket` came on screen or left it; the month in the middle of the visible ones is "in view".
    private func track(_ row: String, of bucket: String, _ on: Bool) {
        let key = MonthRowsOnScreen.Row(bucket: bucket, row: row)
        if on { onScreen.rows.insert(key); timeline.touch(bucket) } else { onScreen.rows.remove(key) }
        let months = Set(onScreen.rows.map(\.bucket)).sorted()   // "2024-12-01": sorts by date
        guard !months.isEmpty else { return }
        let mid = months[(months.count - 1) / 2]
        if mid != monthInView { monthInView = mid }
    }
}

final class MonthRowsOnScreen {
    struct Row: Hashable { let bucket: String; let row: String }
    var rows = Set<Row>()
}

extension MonthsList {
    func arrive(_ proxy: ScrollViewProxy, first: Bool) async {
        if let t = app.scrollTarget {
            app.scrollTarget = nil
            await timeline.load(t)
            try? await Task.sleep(for: .milliseconds(50))
            proxy.scrollTo(t, anchor: .top)
            return
        }
        guard first, !timeline.buckets.isEmpty else { return }
        for b in timeline.buckets.suffix(2) { await timeline.load(b.timeBucket) }
        try? await Task.sleep(for: .milliseconds(50))
        proxy.scrollTo("ende", anchor: .bottom)
    }
}

private extension View {
    func plainRow() -> some View {
        listRowInsets(EdgeInsets()).listRowSeparator(.hidden).listRowBackground(Color.clear)
    }
    /// A row of the month mosaic: 20 pt margins, 6 pt between rows (like Photos)
    func mosaicRow() -> some View {
        padding(.horizontal, 20).padding(.vertical, 3).plainRow()
    }
}

/// "Nov 2026" over each month, 22 pt bold at x 20 (Photos, iOS 26).
struct MonthHeader: View {
    let bucket: TimeBucket
    var body: some View {
        Text(Fmt.monthShortYear.string(from: bucket.monthDate))
            .font(.system(size: 22, weight: .bold))
            .foregroundStyle(.primary)
            .padding(.horizontal, 20)
            .padding(.top, 26)
            .padding(.bottom, 9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }
}

/// How Photos lays out a month: the day with the most photos as one wide key tile, the other days in rows of three
/// (or two, so that no tile stands alone). A month of two days is one row of two tall tiles.
struct MonthMosaic {
    let key: DayGroup?
    let rows: [[DayGroup]]
    let perRow: Int

    init(days: [DayGroup], perRow: Int) {
        self.perRow = perRow
        if days.count == 2 && perRow == 3 {
            key = nil; rows = [days]
        } else if let k = Self.keyDay(days) {
            key = k
            rows = Self.rows(days.filter { $0.id != k.id }, perRow: perRow)
        } else {
            key = nil; rows = []
        }
    }

    /// The day with the most photos (the earliest of equals).
    static func keyDay(_ days: [DayGroup]) -> DayGroup? {
        days.max { $0.assets.count < $1.assets.count }
    }

    static func rows(_ days: [DayGroup], perRow: Int) -> [[DayGroup]] {
        var sizes: [Int] = []
        var left = days.count
        while left > 0 {
            let n: Int
            if perRow == 3 { n = left == 4 || left == 2 ? 2 : min(3, left) }   // 4 → 2 + 2: never a lone tile
            else { n = min(perRow, left) }
            sizes.append(n); left -= n
        }
        var out: [[DayGroup]] = []
        var i = 0
        for n in sizes { out.append(Array(days[i..<i + n])); i += n }
        return out
    }
}

/// Die Tage eines Monats als Mosaik, jede Kachelreihe eine eigene Zeile (Platzhalter, bis der Monat geladen ist).
struct MonthDays: View {
    let bucket: TimeBucket
    /// A row of this month came on screen (true) or left it (false)
    var onScreen: (String, Bool) -> Void = { _, _ in }
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Environment(\.horizontalSizeClass) private var sizeClass
    private var wide: Bool { sizeClass == .regular }
    private var keyHeight: CGFloat { wide ? 360 : 240 }

    private func height(of row: [DayGroup], hasKey: Bool) -> CGFloat {
        if wide { return 170 }
        if !hasKey || row.count == 1 { return keyHeight }   // a month of two days: two tall tiles
        return row.count == 3 ? 116 : 140
    }

    private func tile(_ d: DayGroup, size: ImmichClient.Size) -> some View {
        Button {
            app.scrollTarget = bucket.timeBucket
            withAnimation(.snappy) { app.scale = .all }
        } label: { DayTile(group: d, size: size) }
        .buttonStyle(.plain)
        .accessibilityLabel(Fmt.dayLongMonthYear.string(from: d.day))
    }

    var body: some View {
        let days = timeline.days(in: bucket.timeBucket)
        if days.isEmpty {
            RoundedRectangle(cornerRadius: 13, style: .continuous).fill(Color.appFill.opacity(0.6))
                .frame(height: keyHeight)
                .mosaicRow()
                .onAppear { onScreen("p", true) }
                .onDisappear { onScreen("p", false) }
                .task { await timeline.load(bucket.timeBucket) }
        } else {
            let m = MonthMosaic(days: days, perRow: wide ? 5 : 3)
            if let k = m.key {
                tile(k, size: .preview)
                    .frame(height: keyHeight)
                    .mosaicRow()
                    .onAppear { onScreen("k", true) }
                    .onDisappear { onScreen("k", false) }
            }
            ForEach(Array(m.rows.enumerated()), id: \.offset) { i, row in
                HStack(spacing: 6) {
                    ForEach(row) { d in tile(d, size: m.key == nil || row.count < 3 ? .preview : .thumbnail) }
                    // iPad: a short last row keeps the tile width
                    if wide && row.count < m.perRow {
                        ForEach(row.count..<m.perRow, id: \.self) { _ in Color.clear.frame(maxWidth: .infinity) }
                    }
                }
                .frame(height: height(of: row, hasKey: m.key != nil))
                .mosaicRow()
                .onAppear { onScreen("r\(i)", true) }
                .onDisappear { onScreen("r\(i)", false) }
            }
        }
    }
}

/// One day of the month mosaic: its key photo with only the day number at the top left (Photos, iOS 26).
struct DayTile: View {
    let group: DayGroup
    var size: ImmichClient.Size = .thumbnail
    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { AssetThumb(id: group.keyAsset.id, size: size) }
            .clipShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
            .overlay(alignment: .topLeading) {
                Text(verbatim: String(Calendar.wall.component(.day, from: group.day)))
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 4)
                    .padding(.leading, 12)
                    .padding(.top, 9)
            }
            .contentShape(RoundedRectangle(cornerRadius: 13, style: .continuous))
    }
}

/// Behind Months and Years, as in Photos: the photo in view, heavily blurred and darkened (not black),
/// cross-fading when it changes. A small, pre-blurred copy of the thumbnail is scaled up – nothing is blurred per frame.
struct ScaleBackdrop: View {
    let id: String?
    @State private var image: UIImage?
    @State private var imageID: String?

    var body: some View {
        Color.appBackground
            .overlay {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .interpolation(.high)
                        .scaledToFill()
                        .id(imageID)
                        .transition(.opacity)
                }
            }
            .overlay { Color.appBackground.opacity(0.45) }
            .clipped()
            .animation(.easeInOut(duration: 0.6), value: imageID)
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .task(id: id) {
                guard let id, id != imageID else { return }
                let c = ImageCache.shared
                var source = c.get("\(id)-\(ImmichClient.Size.thumbnail.rawValue)")
                if source == nil { source = await c.loadStored(id, .thumbnail) }
                if source == nil, c.canLoad(id) { source = await c.load(id, .thumbnail) }
                if source == nil { source = c.placeholder(id) }
                guard let source else { return }
                let blurred = await Task.detached(priority: .utility) { BackdropBlur.make(source) }.value
                guard let blurred, !Task.isCancelled else { return }
                image = blurred
                imageID = id
            }
    }
}

enum BackdropBlur {
    private static let context = CIContext(options: [.cacheIntermediates: false])

    /// Shrinks the photo to ≈ 72 px and blurs it; scaled up to the screen this reads as a very large blur.
    static func make(_ img: UIImage) -> UIImage? {
        guard let input = img.cgImage.map({ CIImage(cgImage: $0) }) ?? img.ciImage else { return nil }
        let side = max(input.extent.width, input.extent.height)
        guard side > 0 else { return nil }
        let f = min(1, 72 / side)
        let small = input.transformed(by: CGAffineTransform(scaleX: f, y: f))
        let rect = small.extent.integral
        let out = small.clampedToExtent().applyingGaussianBlur(sigma: 5).cropped(to: rect)
        guard let cg = context.createCGImage(out, from: rect) else { return nil }
        return UIImage(cgImage: cg, scale: 1, orientation: img.imageOrientation)
    }
}

// MARK: - Jahre

struct YearsList: View {
    /// Photo behind the list (see ScaleBackdrop): the title photo of the year in view
    @Binding var backdrop: String?
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var width: CGFloat = 390
    /// Row of cards in the middle of the screen (nil: the newest, where the list opens)
    @State private var rowInView: Int?

    /// Like Photos: 20 pt margins, ≈ 32 pt between the cards
    private static let spacing: CGFloat = 32
    private static let top: CGFloat = 40

    var body: some View {
        // iPad: zwei Spalten statt bildschirmbreiter Karten (GitHub #47); Reihen von oben, das neueste Jahr unten rechts
        let n = width > 700 ? 2 : 1
        let cardHeight: CGFloat = n == 2 ? 340 : 270
        let years = timeline.years
        let rows = stride(from: 0, to: years.count, by: n).map { Array(years[$0..<min($0 + n, years.count)]) }
        let inView = rows.isEmpty ? nil : rows[max(0, min(rows.count - 1, rowInView ?? rows.count - 1))].last
        let wanted = inView.flatMap { timeline.yearKey($0)?.id }
        ScrollView {
            // nur ~12 Karten → normaler VStack: LazyVStack + Anker unten landete hinter dem Inhalt (schwarzer Schirm)
            VStack(spacing: Self.spacing) {
                Color.clear.frame(height: Self.top)
                ForEach(rows, id: \.self) { row in
                    HStack(spacing: 20) {
                        ForEach(row, id: \.self) { y in
                            Button {
                                app.scrollTarget = timeline.buckets(inYear: y).first?.timeBucket
                                withAnimation(.snappy) { app.scale = .months }
                            } label: { YearCard(year: y, height: cardHeight) }
                            .buttonStyle(.plain)
                        }
                        if row.count < n { Color.clear.frame(maxWidth: .infinity) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 60)
        }
        .defaultScrollAnchor(.bottom)
        .scrollIndicators(.hidden)
        .ignoresSafeArea(edges: .top)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        // the card rows have fixed heights: the row in the middle of the screen follows from the offset
        .onScrollGeometryChange(for: Int.self) { g in
            let mid = g.contentOffset.y + g.containerSize.height / 2
            return Int(((mid - Self.top - Self.spacing / 2) / (cardHeight + Self.spacing)).rounded(.down))
        } action: { _, row in
            rowInView = row
        }
        .onChange(of: wanted, initial: true) { _, id in if let id, id != backdrop { backdrop = id } }
    }
}

extension TimelineStore {
    /// Titelbild eines Jahres: neuestes Foto mit Vorschau (fehlt sie noch auf dem Server oder offline, wäre die Karte grau)
    func yearKey(_ year: Int) -> Asset? {
        let months = buckets(inYear: year)
        return months.reversed().lazy.compactMap { self.assets($0.timeBucket)?.last(where: { $0.isImage && ImageCache.shared.hash($0.id) != nil }) }.first
            ?? months.reversed().lazy.compactMap { self.assets($0.timeBucket)?.last(where: \.isImage) }.first
    }
}

/// A year as in Photos: a 270 pt card, radius ≈ 14, the year 23 pt bold inset 20 at the top left.
struct YearCard: View {
    let year: Int
    var height: CGFloat = 270
    @Environment(TimelineStore.self) private var timeline

    var body: some View {
        let months = timeline.buckets(inYear: year)
        let key = timeline.yearKey(year)
        ZStack {
            if let key { AssetThumb(id: key.id, size: .preview) } else { Color.appFill }
        }
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topLeading) {
            Text(String(year))
                .font(.system(size: 23, weight: .bold))
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.45), radius: 6)
                .padding(.leading, 20)
                .padding(.top, 18)
        }
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .task {
            for m in months.reversed() {
                await timeline.load(m.timeBucket)
                if timeline.assets(m.timeBucket)?.contains(where: { $0.isImage && ImageCache.shared.hash($0.id) != nil }) == true { break }
            }
        }
    }
}

extension View {
    /// Langes Drücken: große Vorschau + Menü wie in Fotos.
    func assetContextMenu(_ a: Asset, enabled: Bool = true, onRemove: @escaping () -> Void = {}) -> some View {
        modifier(AssetContextMenu(asset: a, enabled: enabled, onRemove: onRemove))
    }
}

private struct AssetContextMenu: ViewModifier {
    let asset: Asset
    let enabled: Bool
    let onRemove: () -> Void
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        if enabled {
            content.contextMenu {
                AssetMenu(assets: [asset], style: .context, present: { app.sheet = $0 }, onDelete: onRemove)
            } preview: {
                AssetThumb(id: asset.id, size: .preview)
                    .aspectRatio(asset.ratio, contentMode: .fit)
                    .frame(width: 360, height: 360 / max(0.5, min(2, asset.ratio)))
            }
        } else { content }
    }
}
