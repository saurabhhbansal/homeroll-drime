import SwiftUI
import CoreImage

struct LibraryView: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    /// Text over the grid. An object of its own: only the two texts are drawn again when a row scrolls by, not the
    /// Library with its grid (that configured every visible tile once more per row).
    @State private var caption = GridCaption()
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

    /// The stack is there for the system's own bar: beside the tab bar on iPad, at the side of an iPhone Duo. On other
    /// iPhones it stays hidden and `LibraryHeader` draws the title.
    var body: some View {
        NavigationStack {
            layers
                .toolbarTitleDisplayMode(.inline)
                .toolbar { LibraryBar(caption: caption, app: app, shown: app.freeScale && current == .all) }
                .toolbar(app.freeScale ? .visible : .hidden, for: .navigationBar)
                // buttons, clock and battery are light on the dark fade over the photos
                .toolbarColorScheme(app.freeScale && current == .all ? .dark : nil, for: .navigationBar)
                .overlay(alignment: .bottom) {
                    if app.freeScale && !app.selecting { FreeScale().transition(.opacity) }
                }
        }
    }

    private var layers: some View {
        let current = self.current
        return ZStack(alignment: .top) {
            ScaleBackdrop(id: current == .years ? yearsBackdrop : monthsBackdrop)
                .opacity(current == .all ? 0 : 1)
            // Das Raster bleibt bestehen und wird nur ausgeblendet: es jedes Mal neu aufzubauen (80 000 Kacheln) ließ
            // das Umschalten Jahre/Monate/Alle ruckeln (GitHub #37) – und so bleibt auch die Scrollposition erhalten
            AllGrid(caption: caption)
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
                Group {
                    if app.freeScale {
                        // up to the window's edge, behind the sidebar too: the clock over it is light
                        Color.clear.frame(height: 30).background(alignment: .top) {
                            TopBlur().environment(\.colorScheme, .dark).padding(.leading, app.sidebar ? -app.sideWidth : 0)
                                .ignoresSafeArea(edges: app.barsAtSide ? .horizontal : [])
                        }
                    }
                    else { LibraryHeader(caption: caption) }
                }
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
            if timeline.shownBuckets.isEmpty {
                if timeline.loading { LoadingIndicator().tint(Color.primary) }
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

/// What the grid says about the rows in view: dates or item count under "Library", month or year of the dense steps.
@MainActor @Observable
final class GridCaption {
    private(set) var subtitle = ""
    private(set) var capsule = ""
    /// The newest end: the subtitle is the item count
    private(set) var atRest = false
    func show(subtitle s: String, atRest rest: Bool = false) {
        if s != subtitle { subtitle = s }
        if rest != atRest { atRest = rest }
    }
    func show(capsule c: String) { if c != capsule { capsule = c } }
}

/// The line under "Library" (swaps without animation, like Photos).
private struct LibrarySubtitle: View {
    let caption: GridCaption
    @Environment(AppModel.self) private var app
    /// Lasted longer than a moment: a check that is over at once must not flicker here
    @State private var settled: WorkStatus.Line.Kind?

    /// Like Photos ("Syncing 2 Items …"): what the app is doing, in place of the item count. A backup also in place of
    /// the dates while scrolling.
    private func status(_ now: WorkStatus.Line?) -> String? {
        if let now, now.important { return now.title }
        if Connectivity.shared.serverOffline { return String(localized: "Offline – nur Vorschauen") }
        if let now, now.kind == settled, caption.atRest { return now.title }
        return nil
    }

    var body: some View {
        let now = WorkStatus.current, line = app.filter == .all ? status(now) : nil
        Text(app.filter != .all ? app.filter.title : line ?? caption.subtitle)
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
            .contentShape(.rect)
            .onTapGesture { if line != nil { app.showBackup = true } }
            .accessibilityIdentifier("library.subtitle")
            .task(id: now?.kind) {
                guard let kind = now?.kind else { settled = nil; return }
                try? await Task.sleep(for: .seconds(1))
                if !Task.isCancelled { settled = kind }
            }
    }
}

/// Month or year of the dense steps, as a glass capsule.
private struct GridCapsule: View {
    let caption: GridCaption
    var body: some View {
        if !caption.capsule.isEmpty {
            Text(caption.capsule).font(.system(size: 30, weight: .bold)).foregroundStyle(.primary)
                .padding(.horizontal, 16).padding(.vertical, 6)
                .glassEffect(.regular, in: .capsule)
                .padding(.leading, 14).padding(.top, 118)
                .allowsHitTesting(false)
                .transition(.opacity)
        }
    }
}

/// Großer Titel über den Fotos mit weichem Verlauf – wie in Apple Fotos (iOS 26).
struct LibraryHeader: View {
    let caption: GridCaption
    @Environment(AppModel.self) private var app

    var body: some View {
        HStack(alignment: .top) {
            LibraryTitle(caption: caption)
            Spacer()
            HStack(spacing: 12) {
                HStack(spacing: 0) {
                    Menu { LibraryMenu() } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(BarSize.topSymbol)
                            .foregroundStyle(app.libraryCustomized ? Color.blue : Color.primary)
                            .frame(width: BarSize.top, height: BarSize.top).contentShape(.rect)
                    }
                    .accessibilityLabel("Sort and Filter")
                    if app.selecting { SelectionMenuButton().transition(.blurReplace) }
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                SelectionToggle()
            }
            .padding(.top, -2)
            .layoutPriority(1)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
        .padding(.bottom, 30)
        .background(alignment: .top) { TopBlur() }
    }
}

private struct LibraryTitle: View {
    let caption: GridCaption
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(String(localized: "Mediathek"))
                .font(.system(size: 34, weight: .bold))
            LibrarySubtitle(caption: caption)
        }
        .lineLimit(1).minimumScaleFactor(0.7)
        .foregroundStyle(.primary)
        .shadow(color: Color.appBackground.opacity(0.35), radius: 6)
    }
}

/// The Library's buttons in the system's bar
private struct LibraryBar: ToolbarContent {
    let caption: GridCaption
    let app: AppModel
    let shown: Bool

    var body: some ToolbarContent {
        if shown {
            // white on the dark fade over the photos, also in light mode – as in Photos
            ToolbarItem(placement: .topBarLeading) { LibraryTitle(caption: caption).fixedSize().environment(\.colorScheme, .dark).offset(y: app.sidebar ? 9 : 0) }
                .sharedBackgroundVisibility(.hidden)
            ToolbarItem(placement: .topBarTrailing) {
                Menu { LibraryMenu() } label: { Label("Sort and Filter", systemImage: "line.3.horizontal.decrease") }
                    .tint(app.libraryCustomized ? Color.blue : Color.primary)
            }
            .staysOnTop()
            if app.selecting {
                ToolbarItem(placement: .topBarTrailing) { SelectionMenuButton() }.staysOnTop()
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button(role: .close) { withAnimation(.smooth(duration: 0.32)) { app.endSelection() } }
                        .accessibilityLabel("Cancel").accessibilityIdentifier("library.cancel")
                }
                .staysOnTop()
            } else {
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Select") { Haptics.selection(); withAnimation(.smooth(duration: 0.32)) { app.selecting = true } }
                        .accessibilityIdentifier("library.select")
                }
                .staysOnTop()
            }
        }
    }
}

private extension ToolbarContent {
    /// Beside Select above the photos, as in Photos: iPhone Duo would move a button with a symbol into the bar at the side,
    /// and Select ↔ Cancel would jump between the two.
    @ToolbarContentBuilder func staysOnTop() -> some ToolbarContent {
        #if canImport(MediaIntelligence)
        if #available(iOS 27.1, *) { axisBehavior(.horizontalOnly) } else { self }
        #else
        self
        #endif
    }
}

/// Photos' own menu (iOS 26): Added | Captured, the filters, View Options. Settings and Sign Out are behind the avatar.
private struct LibraryMenu: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        @Bindable var app = app
        ControlGroup {
            Toggle("Added", systemImage: "clock", isOn: Binding(get: { app.sortByAdded }, set: { _ in app.sortByAdded = true }))
            Toggle("Captured", systemImage: "camera", isOn: Binding(get: { !app.sortByAdded }, set: { _ in app.sortByAdded = false }))
        }
        .controlGroupStyle(.menu)
        Section("Filter:") { FilterRows(selection: $app.filter) }
        Section {
            Menu("View Options") {
                Section {
                    Button("Zoom In", systemImage: "plus.magnifyingglass") { step(-1) }.disabled(app.columns <= 1)
                    Button("Zoom Out", systemImage: "minus.magnifyingglass") { step(1) }.disabled(app.columns >= GridZoom.steps.last!)
                    Toggle(isOn: $app.aspectGrid) { Label("Aspect Ratio Grid", systemImage: "aspectratio") }
                }
                Section("Show:") {
                    Toggle(isOn: $app.showScreenshots) { Label("Screenshots", systemImage: "camera.viewfinder") }
                    Toggle(isOn: $app.showShared) { Label("Shared with You", systemImage: "shared.with.you") }
                }
                Section {
                    // Small libraries may have too few rows to reveal the time scale by scrolling.
                    Picker("Library", selection: $app.scale) {
                        ForEach(LibraryScale.allCases) { Text(L($0.rawValue)).tag($0) }
                    }
                    .pickerStyle(.menu)
                    Toggle(isOn: $app.autoplay) { Label(String(localized: "Videos & Live Photos automatisch abspielen"), systemImage: "play.square") }
                    Toggle(isOn: $app.alwaysOriginal) { Label(String(localized: "Original immer anzeigen (HDR)"), systemImage: "sun.max") }
                }
            }
        }
    }

    private func step(_ dir: Int) {
        let steps = GridZoom.steps
        let i = steps.firstIndex(of: app.columns) ?? 1
        withAnimation(.snappy) { app.columns = steps[max(0, min(steps.count - 1, i + dir))] }
    }
}

/// The filters in Photos' order; the kinds of media are one level down.
struct FilterRows: View {
    @Binding var selection: LibraryFilter
    /// Only these are offered (nil = all)
    var only: [LibraryFilter]?
    var body: some View {
        rows(LibraryFilter.main)
        Menu("Media Types", systemImage: "photo.on.rectangle.angled") { rows(LibraryFilter.media) }
    }

    private func rows(_ list: [LibraryFilter]) -> some View {
        Picker("Filter", selection: $selection) {
            ForEach(list.filter { only?.contains($0) ?? true }) { f in Label(L(f.title), systemImage: f.icon).tag(f) }
        }
        .pickerStyle(.inline).labelsHidden()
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
    let caption: GridCaption
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var query = LibraryQuery()
    @State private var highlight: String?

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
    /// What the system's bars cover (iPad, iPhone Duo)
    @State private var insets = EdgeInsets()
    @Environment(\.zoomNamespace) private var zoomNS

    var body: some View {
        let items = cells
        let app = self.app, timeline = self.timeline, query = self.query, caption = self.caption
        PhotoGrid(items: items, columns: app.columns,
                  // (with the system's bar the first row starts behind the title, as in Photos)
                  // and the last row ends at the edge of the screen, with Years/Months/All over it; only while selecting it can go above the bar
                  topInset: app.freeScale ? 0 : 120, bottomInset: !app.freeScale ? 95 : app.selecting ? insets.bottom + 76 : 0, topFade: !app.freeScale, controller: grid,
                  fit: app.aspectGrid, selection: app.selecting ? app.selected : nil, highlight: highlight,
                  hiddenID: app.viewer != nil ? app.zoomID : nil, me: app.userID,
                  onTop: { i in
                      guard i < items.count else { return }
                      // dense steps: month or year as a capsule; the others show a date range (onRange)
                      guard app.columns >= GridZoom.dense else { caption.show(capsule: ""); return }
                      let date = date(items[i])
                      caption.show(subtitle: "")
                      caption.show(capsule: app.columns == GridZoom.dense ? Fmt.monthShortYear.string(from: date)
                                   : String(Calendar.wall.component(.year, from: date)))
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
                      let all = app.libraryCustomized ? (query.list ?? []) : timeline.shownLoaded + timeline.localAssets.sorted { $0.date < $1.date }
                      // The grid snapshot can be ahead of the backing list during a refresh.
                      guard let index = all.firstIndex(where: { $0.id == a.id }) else {
                          // tapped in the first moments: swipe through the rows remembered from the last use
                          let rows = items.suffix(200).compactMap { c -> Asset? in if case .asset(let x, _) = c { x } else { nil } }
                          if let at = rows.firstIndex(where: { $0.id == a.id }) { app.open(rows, at: at, from: rect) }
                          return
                      }
                      app.open(all, at: index, from: rect)
                  },
                  onToggle: { app.toggle($0) },
                  onSelect: { app.selected = $0.filter { !$0.hasPrefix(LocalPending.prefix) } },
                  menu: { a in AssetMenuUIKit.context(a, app: app, timeline: timeline) },
                  // nicht hinter der Einzelansicht oder in anderen Tabs weiterspielen (Akku, Leitung fürs Video vorn)
                  trailingBar: app.barsAtSide ? insets.trailing : 0,
                  autoplay: app.autoplay && app.tab == .library && app.scale == .all && app.viewer == nil && app.memory == nil,
                  showsScrollIndicator: true,
                  scrubLabel: { i in
                      guard i < items.count else { return nil }
                      switch items[i] {
                      case .asset(let a, _): return Fmt.monthYear.string(from: app.sortByAdded ? (a.addedAt ?? a.date) : a.date)
                      case .placeholder(let b, _): return timeline.buckets.first { $0.timeBucket == b }.map { Fmt.monthYear.string(from: $0.monthDate) }
                      }
                  },
                  onRange: { lo, hi, scroll in
                      guard lo < items.count, hi < items.count else { return }
                      if app.libraryShowsTabs != scroll.showTabs {
                          app.libraryShowsTabs = scroll.showTabs
                      }
                      guard app.columns < GridZoom.dense else { return }
                      // like Photos: "4,600 Items" at the newest end, the dates of the visible rows while scrolling
                      if scroll.atEnd, !app.libraryCustomized {
                          caption.show(subtitle: String(localized: "\(timeline.shownCount.formatted()) Items"), atRest: true)
                      } else {
                          let a = date(items[lo]), b = date(items[hi])
                          caption.show(subtitle: Self.range.string(from: min(a, b), to: max(a, b)))
                      }
                  },
                  // Apple shows no footer; ours only when the backup needs a tap (paused, failed)
                  footer: app.libraryCustomized || !LibraryFooter.needsAttention ? nil
                      : AnyView(LibraryFooter(refresh: timeline.shownCount) { app.showBackup = true }))
            // beside a sidebar the photos keep clear of it; under the bars at the side of an iPhone Duo they go on, as in Photos
            .ignoresSafeArea(edges: app.sidebar ? .vertical : .all)
            .background { Color.clear.onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { insets = $0 } }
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
                    if query.list == nil { LoadingIndicator().tint(Color.primary) }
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
                        .lineLimit(1).minimumScaleFactor(0.75)
                    }
                    .buttonStyle(.glass)
                    .controlSize(.large)
                    .padding(.bottom, 118)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .overlay(alignment: .topLeading) { GridCapsule(caption: caption) }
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
                // (the grids in Collections and Search look after their own tiles)
                guard app.viewer != nil, app.tab == .library, !app.showSearch, let i = cellIndex[id] else { return }
                zoomRect = grid.frame(of: i, reveal: true)
                if app.zoomRect != nil { app.zoomRect = zoomRect }   // nur wenn die Mediathek das Foto geöffnet hat
            }
            // turned while a photo is open: its tile stands somewhere else now
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in
                guard app.viewer != nil, app.tab == .library, !app.showSearch else { return }
                Task {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard app.viewer != nil, app.zoomRect != nil, let i = cellIndex[app.zoomID] else { return }
                    zoomRect = grid.frame(of: i, reveal: true)
                    app.zoomRect = zoomRect
                }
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
        "\(app.sortByAdded)|\(app.filter.rawValue)|\(app.showScreenshots)|\(app.showShared)|\(t.totalCount)|\(t.allLoaded.count)|\(t.leftOut.ids.hashValue)"
    }

    func refresh(app: AppModel, timeline: TimelineStore) async {
        await timeline.loadAll()
        var all = timeline.shownLoaded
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
        case .capturedByMe: let s = await ids(.screenshots); all = all.filter { !s.contains($0.id) && LibraryFilter.fromCamera($0) }
        case .notInAlbum:
            let inAlbum = Set(((try? await ImmichClient.shared.search(filter: ["hasAlbums": ["eq": true]], size: 100_000)) ?? []).map(\.id))
            all.removeAll { inAlbum.contains($0.id) }
        }
        guard !Task.isCancelled else { return }        // another filter was chosen meanwhile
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
    /// Width to height of its row at one photo per row
    var rowRatio: CGFloat {
        if case .asset(let a, _) = self { return a.ratio }
        return 1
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
                if asset.isVideo && selected != true {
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
                if selected == true { Color.black.opacity(0.25) }
            }
            .overlay(alignment: .bottomTrailing) {
                if selected == true {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 22, weight: .semibold))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.blue)
                        .background(.white, in: .circle)
                        .shadow(radius: 2).padding(6)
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
                ForEach(timeline.shownBuckets) { b in
                    MonthHeader(bucket: b).id(b.timeBucket).plainRow()
                        .onAppear { track("h", of: b.timeBucket, true) }
                        .onDisappear { track("h", of: b.timeBucket, false) }
                    MonthDays(bucket: b) { row, on in track(row, of: b.timeBucket, on) }
                }
                Color.clear.frame(height: 50).id("ende").plainRow()
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollIndicators(.visible, axes: .vertical)
            .onScrollPhaseChange { _, phase in OfflineSync.shared.userBusy(phase != .idle) }
            .environment(\.defaultMinListRowHeight, 0)
            .ignoresSafeArea(edges: .top)
            .task { await arrive(proxy, first: true) }
            // bleibt im Hintergrund bestehen: beim Zurückkommen nur noch zum gewählten Jahr springen
            .onChange(of: app.scale) { _, s in
                guard s == .months, app.scrollTarget != nil else { return }
                Task { await arrive(proxy, first: false) }
            }
            .onChange(of: wanted, initial: true) { _, id in if let id, id != backdrop { backdrop = id } }
            .onReceive(NotificationCenter.default.publisher(for: .scaleReselected)) { n in
                guard n.object as? LibraryScale == .months else { return }
                withAnimation(.smooth(duration: 0.4)) { proxy.scrollTo("ende", anchor: .bottom) }
            }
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
        guard first, !timeline.shownBuckets.isEmpty else { return }
        for b in timeline.shownBuckets.suffix(2) { await timeline.load(b.timeBucket) }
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
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
                let c = ImageCache.shared
                var source = c.get("\(id)-\(ImmichClient.Size.thumbnail.rawValue)")
                if source == nil { source = await c.loadStored(id, .thumbnail) }
                if source == nil, c.canLoad(id) { source = await c.load(id, .thumbnail) }
                if source == nil { source = c.placeholder(id) }
                guard let source, !Task.isCancelled else { return }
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
        ScrollViewReader { proxy in
            cards
                .onReceive(NotificationCenter.default.publisher(for: .scaleReselected)) { n in
                    guard n.object as? LibraryScale == .years else { return }
                    withAnimation(.smooth(duration: 0.4)) { proxy.scrollTo("ende", anchor: .bottom) }
                }
        }
    }

    @ViewBuilder private var cards: some View {
        // iPad: zwei Spalten statt bildschirmbreiter Karten (GitHub #47); Reihen von oben, das neueste Jahr unten rechts
        let n = width > 700 ? 2 : 1
        let cardHeight: CGFloat = n == 2 ? 340 : 270
        let grouped = Dictionary(grouping: timeline.shownBuckets) { String($0.timeBucket.prefix(4)) }
        let years = grouped.keys.sorted()
        let rows = stride(from: 0, to: years.count, by: n).map { Array(years[$0..<min($0 + n, years.count)]) }
        let center = max(0, min(rows.count - 1, rowInView ?? rows.count - 1))
        let wanted = rows.isEmpty ? nil : rows[center].last.flatMap { timeline.yearKey(grouped[$0] ?? [])?.id }
        ScrollView {
            // Keep exact heights for bottom anchoring, but only build images and
            // load months for the viewport and its immediate neighbours.
            VStack(spacing: Self.spacing) {
                Color.clear.frame(height: Self.top)
                ForEach(Array(rows.enumerated()), id: \.element) { index, row in
                    HStack(spacing: 20) {
                        ForEach(row, id: \.self) { year in
                            let months = grouped[year] ?? []
                            Button {
                                app.scrollTarget = months.first?.timeBucket
                                withAnimation(.snappy) { app.scale = .months }
                            } label: {
                                YearCard(year: year, months: months, height: cardHeight,
                                         active: app.scale == .years && abs(index - center) <= 3)
                            }
                            .buttonStyle(.plain)
                        }
                        if row.count < n { Color.clear.frame(maxWidth: .infinity) }
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 60)
            .id("ende")
        }
        .defaultScrollAnchor(.bottom)
        .onScrollPhaseChange { _, phase in OfflineSync.shared.userBusy(phase != .idle) }
        .scrollIndicators(.visible, axes: .vertical)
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
    /// Photos of a month the Library shows
    private func images(_ month: String) -> [Asset] { leftOut.without((assets(month) ?? []).filter(\.isImage), id: \.id) }
    /// Titelbild eines Jahres: neuestes Foto mit Vorschau (fehlt sie noch auf dem Server oder offline, wäre die Karte grau)
    func yearKey(_ months: [TimeBucket]) -> Asset? {
        return months.reversed().lazy.compactMap { self.images($0.timeBucket).last(where: { ImageCache.shared.hash($0.id) != nil }) }.first
            ?? months.reversed().lazy.compactMap { self.images($0.timeBucket).last }.first
    }
    /// The month has a photo for the card of its year.
    func hasPicture(_ month: String) -> Bool { images(month).contains { ImageCache.shared.hash($0.id) != nil } }
}

/// A year as in Photos: a 270 pt card, radius ≈ 14, the year 23 pt bold inset 20 at the top left.
struct YearCard: View {
    let year: String
    let months: [TimeBucket]
    let height: CGFloat
    let active: Bool
    @Environment(TimelineStore.self) private var timeline

    var body: some View {
        ZStack {
            if active, let key = timeline.yearKey(months) {
                // Prefer the grid thumbnail for a cloud cover without a stored preview.
                let large = OfflineStore.shared.has(.preview, key.id) || MediaSource.shared.item(key.id)?.isLocal == true
                AssetThumb(id: key.id, size: large ? .preview : .thumbnail).id(key.id)
            } else { Color.appFill }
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
        .task(id: active ? months : []) {
            guard active else { return }
            for m in months.reversed() {
                guard !Task.isCancelled else { return }
                await timeline.load(m.timeBucket)
                if timeline.hasPicture(m.timeBucket) { break }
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
