import SwiftUI

struct RootView: View {
    @State private var backupConsent = false
    @State private var index = PhotoIndex.shared
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Namespace private var zoom
    @Environment(\.scenePhase) private var phase

    @State private var optimize = OptimizeStorage.shared
    @State private var libraryCanScroll = true

    /// The tab bar's selection: Search is a tab of its own, Library/Collections are the app's `tab`.
    private var rootTab: Binding<RootTab> {
        Binding(get: { app.showSearch ? .search : (app.tab == .library ? .library : .collections) },
                set: { v in
                    switch v {
                    case .search: app.showSearch = true
                    case .library: app.showSearch = false; app.tab = .library
                    case .collections: app.showSearch = false; app.tab = .collections
                    }
                })
    }

    var body: some View {
        @Bindable var app = app
        @Bindable var optimize = optimize
        // Keep the tab stacks and the system Search field. The Library controls depend on distance
        // from the newest row, which direction-based tab bar minimisation cannot express.
        TabView(selection: rootTab) {
            SwiftUI.Tab(String(localized: "Mediathek"), systemImage: "photo.on.rectangle.angled", value: RootTab.library) {
                LibraryView(canScroll: $libraryCanScroll)
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(.hidden, for: .tabBar)
            }
            SwiftUI.Tab(String(localized: "Sammlungen"), systemImage: "square.stack.fill", value: RootTab.collections) {
                CollectionsView()
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(.hidden, for: .tabBar)
            }
            SwiftUI.Tab(value: RootTab.search, role: .search) {
                SearchView()
            }
        }
        .overlay(alignment: .bottom) {
            if !app.showSearch && !app.hideTabBar {
                if app.selecting {
                    SelectionBar().padding(.horizontal, 22).padding(.bottom, 4)
                } else {
                    VStack(spacing: 10) {
                        if optimize.showsCard, app.tab == .library {
                            OptimizeCard().transition(.move(edge: .bottom).combined(with: .opacity))
                        }
                        LibraryTabBar(canScroll: libraryCanScroll).frame(height: 62)
                    }
                    .frame(maxWidth: 600, maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 21)  // both bar shapes centre 52 pt from the screen edge
                    .ignoresSafeArea(.container, edges: .bottom)
                    .animation(.snappy, value: optimize.showsCard)
                }
            }
        }
        .sheet(isPresented: $optimize.reviewing) { OptimizeReview() }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($app.sheet)
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        .sheet(isPresented: Binding(get: { backupConsent }, set: { if !$0 { backupConsent = false } })) { BackupConsentView() }
        .task {
            PhotoIndex.shared.start()
            if timeline.buckets.isEmpty { await timeline.showCached() }
            Task { await ImmichClient.shared.prepareVideo() }
            Task { await LockedFolder.lock() }   // falls die App mit offenem gesperrten Ordner beendet wurde
            var reloaded = false
            if let me = try? await ImmichClient.shared.me() {
                app.userID = me.id; app.userName = me.name; reloaded = await timeline.setUser(me.id)
            }
            if !reloaded { await timeline.reload() }
            #if DEBUG && targetEnvironment(simulator)
            if let sample = ProcessInfo.processInfo.environment["HR_VIEWER_SAMPLE"] {
                await index.settled()
                let item = sample == "cloud" ? index.item(PhotoIndex.cloudID(-1))
                    : index.items.values.first { $0.asset.isVideo && $0.asset.ratio < 0.6 }
                if let item { app.open([item.asset], at: 0) }
            }
            #endif
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil, BackupEngine.shared.needsConsent { BackupEngine.shared.consent(true) }
            #endif
            if BackupEngine.shared.needsConsent { backupConsent = true }
            LocalPending.shared.timeline = timeline
            LibraryWatcher.shared.start()
            LocalPending.shared.refresh()
            BackupEngine.shared.runIfDue()
            WidgetFeeder.syncAccess()
            OfflineSync.shared.timeline = timeline
            // Widgets füllen, wenn die Zeitleiste steht (leise im Hintergrund)
            Task { try? await Task.sleep(for: .seconds(12)); await WidgetFeeder.update(timeline: timeline) }
            OfflineSync.shared.kick()
            VisionIndexer.shared.kick()
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil { BackupEngine.shared.start() }
            if let d = ProcessInfo.processInfo.environment["FOTOS_BACKUP_DEMO"] { BackupEngine.shared.demo(d) }
            #endif
        }
        // Photos or Drime changed (new photo, edit, backup, freed items) → the timeline picks up what differs
        .onChange(of: index.version) {
            VisionIndexer.shared.kick()   // also without a Drime account
            guard !app.userID.isEmpty else { return }
            Task { await timeline.reload(); LocalPending.shared.refresh() }
        }
        .onChange(of: app.tab) { app.endSelection(); app.tabsExpanded = false }
        .onChange(of: perfScreen, initial: true) { _, s in PerfLog.setScreen(s) }
        .onChange(of: phase) { _, p in
            // erst nachladen, wenn das Konto feststeht (beim Start erledigt das .task)
            if p == .active { PhotoIndex.shared.start(); VisionIndexer.shared.kick() }
            if p == .active, !app.userID.isEmpty {
                LibraryWatcher.shared.start(); LocalPending.shared.refresh()
                BackupEngine.shared.runIfDue(); Task { await timeline.reload(); OfflineSync.shared.kick() }
            }
            // wie Fotos: geschützte Alben sperren sich wieder, sobald die App in den Hintergrund geht
            guard p == .background else { return }
            BackupEngine.shared.schedule()
            VisionIndexer.shared.schedule()
            CLIPEncoder.shared?.unloadText()
            OfflineSync.shared.stop()
            Task { await MemoryNotifications.schedule(timeline: timeline); await WidgetFeeder.update(timeline: timeline) }
            app.privateUnlocked = false
            Task { await LockedFolder.lock() }   // Immich-Sitzung wieder sperren (GitHub #68)
            if app.viewer?.assets.contains(where: { $0.isHidden || $0.isLocked || $0.trashedAt != nil }) == true { app.viewer = nil }
        }
        .onChange(of: app.showSearch) { app.tabsExpanded = false }
        .fullScreenCover(item: $app.viewer) { req in
            // ohne Apples Zoom-Übergang: der verkleinerte das Raster dahinter (weiße Ränder, GitHub #63);
            // das Foto fliegt selbst aus seiner Kachel bzw. die Ansicht blendet ein
            ViewerView(assets: req.assets, start: req.index, from: req.from)
                .preferredColorScheme(.dark)   // Fotos-Ansicht und Editor bleiben auch im hellen Modus dunkel
                // durchsichtig: beim Wischen nach unten scheint das Raster durch, wie in Fotos (GitHub #63);
                // den schwarzen Grund zeichnet der Viewer selbst und blendet ihn beim Ziehen aus
                .presentationBackground(.clear)
        }

        // Tippen aufs Widget: homeroll://memory/<id> bzw. homeroll://asset/<id>
        .onOpenURL { open($0) }
        .onReceive(NotificationCenter.default.publisher(for: .openFotosURL)) { n in if let u = n.object as? URL { open(u) } }
        .fullScreenCover(item: $app.memory) { MemoryPlayer(memory: $0).preferredColorScheme(.dark) }
    }

    private func open(_ url: URL) {
            guard url.scheme == "homeroll", let id = url.pathComponents.dropFirst().first else { return }
            app.viewer = nil; app.showSearch = false
            if url.host == "album" || url.host == "person" {
                let name = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "name" }?.value ?? ""
                app.tab = .collections
                Task {
                    var title = name
                    if url.host == "album", title.isEmpty { title = (try? await ImmichClient.shared.albums())?.first { $0.id == id }?.albumName ?? "" }
                    app.pendingRoute = url.host == "album" ? .album(AlbumRef(id: id, name: title)) : .person(PersonRef(id: id, name: title))
                }
                return
            }
            if url.host == "memory", let m = MemoryCenter.shared.items.first(where: { $0.id == id }) { app.memory = m }
            else if url.host == "asset" {
                // wie Apple: Foto direkt öffnen (mit den Nachbarn aus der Mediathek zum Weiterwischen)
                Task {
                    await timeline.loadAll()
                    // war schon ein Foto offen: erst schließen lassen, sonst bleibt die alte Einzelansicht stehen
                    try? await Task.sleep(for: .milliseconds(450))
                    let all = timeline.allLoaded
                    #if DEBUG
                    if id == "latest", !all.isEmpty { app.open(all, at: all.count - 1); return }   // simulator smoke test
                    #endif
                    if let i = all.firstIndex(where: { $0.id == id }) { app.open(all, at: i) }
                    else if let dto = try? await ImmichClient.shared.asset(id) { app.open([dto.asset], at: 0) }
                }
            }
    }
}

extension RootView {
    /// Für das Leistungsprotokoll: wo man gerade ist.
    private var perfScreen: String {
        if app.viewer != nil { return "Einzelansicht" }
        if app.showSearch { return "Suche" }
        if app.memory != nil { return "Rückblick" }
        if app.tab == .collections { return "Sammlungen" }
        return app.scale == .all ? "Mediathek \(app.columns) Spalten" : "Mediathek \(app.scale.rawValue)"
    }
}

private extension View {
    /// Während ein Foto darüber gezogen wird, nach 0,6 s zum Tab `to` wechseln (Ablegen selbst passiert nicht hier).
    func springLoaded(to tab: Tab, hovering: Binding<Tab?>) -> some View {
        modifier(SpringLoad(tab: tab, hovering: hovering))
    }
}

private struct SpringLoad: ViewModifier {
    let tab: Tab
    @Binding var hovering: Tab?
    @Environment(AppModel.self) private var app
    func body(content: Content) -> some View {
        content
            .background { GeometryReader { g in Color.clear.preference(key: SpringFrames.self, value: [tab: g.frame(in: .global)]) } }
            .onPreferenceChange(SpringFrames.self) { frames in SpringLoadWindow.shared.frames = frames }
            .background { SpringLoadWindow.Attach() }
            .onAppear {
                SpringLoadWindow.shared.onHover = { t in
                    hovering = t
                    guard let t else { return }
                    Task {
                        try? await Task.sleep(for: .milliseconds(600))
                        guard hovering == t, app.tab != t else { return }
                        UISelectionFeedbackGenerator().selectionChanged()
                        // like Photos: the content cuts over; only the selection lens slides (TabSwitcher)
                        app.tab = t; app.tabsExpanded = false
                    }
                }
            }
    }
}

private struct SpringFrames: PreferenceKey {
    static let defaultValue: [Tab: CGRect] = [:]
    static func reduce(value: inout [Tab: CGRect], nextValue: () -> [Tab: CGRect]) { value.merge(nextValue()) { $1 } }
}

/// Ablegeziel am Fenster: UIKit nimmt es nur, wenn unter dem Finger kein anderes Ziel annimmt (Alben bleiben
/// Ziele). Liegt der Finger über einem Tab-Knopf, meldet es den Tab – abgelegt wird hier nie.
@MainActor
final class SpringLoadWindow: NSObject, UIDropInteractionDelegate {
    static let shared = SpringLoadWindow()
    var frames: [Tab: CGRect] = [:]
    var onHover: (Tab?) -> Void = { _ in }
    private weak var window: UIWindow?
    private var current: Tab?

    func attach(to w: UIWindow) {
        guard window !== w else { return }
        window = w
        w.addInteraction(UIDropInteraction(delegate: self))
    }
    private func report(_ t: Tab?) { guard t != current else { return }; current = t; onHover(t) }

    nonisolated func dropInteraction(_ i: UIDropInteraction, canHandle s: UIDropSession) -> Bool {
        MainActor.assumeIsolated { s.localDragSession != nil }
    }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidUpdate s: UIDropSession) -> UIDropProposal {
        // UIDropProposal.init ist im neuen SDK auf den Main Actor beschränkt → hier drinnen erzeugen
        MainActor.assumeIsolated {
            if let w = window {
                let p = s.location(in: w)
                report(frames.first { $0.value.insetBy(dx: -8, dy: -8).contains(p) }?.key)
            }
            return UIDropProposal(operation: .cancel)
        }
    }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidExit s: UIDropSession) { MainActor.assumeIsolated { report(nil) } }
    nonisolated func dropInteraction(_ i: UIDropInteraction, sessionDidEnd s: UIDropSession) { MainActor.assumeIsolated { report(nil) } }

    struct Attach: UIViewRepresentable {
        func makeUIView(context: Context) -> V { V() }
        func updateUIView(_ v: V, context: Context) {}
        final class V: UIView {
            override func didMoveToWindow() { super.didMoveToWindow(); if let window { SpringLoadWindow.shared.attach(to: window) } }
        }
    }
}

extension Color {
    /// Selected tab / scale: a darker capsule inside the glass in dark mode (as in Photos), a light one in light mode.
    static let selectionFill = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor.black.withAlphaComponent(0.32)
                                                                               : UIColor.black.withAlphaComponent(0.08) })
}

/// Kleine Glas-Kapsel oben, solange etwas vorbereitet wird (Teilen, Sichern …).
struct BusyBadge: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if let text = app.busy {
            HStack(spacing: 10) {
                ProgressView().tint(.white)
                Text(text).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            .padding(.horizontal, 18).frame(height: 44)
            .glassEffect(.regular.tint(.black.opacity(0.45)), in: .capsule)   // auf hellen Fotos lesbar
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}


extension Notification.Name {
    static let notFeaturedChanged = Notification.Name("notFeaturedChanged")
    static let scrollToNewest = Notification.Name("scrollToNewest")
    static let openFotosURL = Notification.Name("openFotosURL")
    static let personThumbChanged = Notification.Name("personThumbChanged")
}


enum RootTab: Hashable { case library, collections, search }

/// A single row throughout the transition. Reversing scroll direction doesn't expand the tabs.
private struct LibraryTabBar: View {
    let canScroll: Bool
    @Environment(AppModel.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @Namespace private var glass
    @State private var hovering: Tab?
    @State private var showScalesForShortGrid = false

    private var collapsed: Bool {
        app.tab == .library && !app.tabsExpanded &&
            (app.scale != .all || !app.libraryShowsTabs || showScalesForShortGrid)
    }

    var body: some View {
        GlassEffectContainer(spacing: 6) {
            HStack(spacing: 13) {
                if collapsed {
                    Button {
                        showScalesForShortGrid = false
                        app.tabsExpanded = app.scale != .all || !app.libraryShowsTabs
                    } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(.blue)
                            .frame(width: 48, height: 48)
                    }
                    .accessibilityLabel(String(localized: "Mediathek"))
                    .accessibilityIdentifier("tabs.expand")
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("tabs", in: glass)
                    .springLoaded(to: .collections, hovering: $hovering)

                    ScaleSwitcher {
                        showScalesForShortGrid = false
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .transition(.opacity.combined(with: .blurReplace))
                } else {
                    TabSwitcher {
                        // A library that fits on screen has no scroll gesture to reveal the scales.
                        if !canScroll { showScalesForShortGrid = true }
                    }
                    .glassEffect(.regular.interactive(), in: .capsule)
                    .glassEffectID("tabs", in: glass)
                    .springLoaded(to: app.tab == .library ? .collections : .library, hovering: $hovering)
                    Spacer(minLength: 0)
                }

                Button { app.showSearch = true } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: collapsed ? 20 : 22, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: collapsed ? 49 : 62, height: collapsed ? 49 : 62)
                }
                .accessibilityLabel(String(localized: "Suchen"))
                .accessibilityIdentifier("tabs.search")
                .glassEffect(.regular.interactive(), in: .circle)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, collapsed ? 28 : 21)
        }
        .animation(reduceMotion ? nil : .smooth(duration: collapsed ? 0.23 : 0.16), value: collapsed)
        .onDisappear { SpringLoadWindow.shared.frames.removeAll() }
        .onChange(of: canScroll) { showScalesForShortGrid = false }
        .onChange(of: app.tab) { showScalesForShortGrid = false }
        .task(id: app.tabsExpanded) {
            guard app.tabsExpanded, !voiceOver else { return }
            do { try await Task.sleep(for: .seconds(6)) } catch { return }
            app.tabsExpanded = false
        }
    }
}

private struct ScaleSwitcher: View {
    let returnToGrid: () -> Void
    @Environment(AppModel.self) private var app
    @Namespace private var selection

    var body: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScale.allCases) { scale in
                Button {
                    if scale == .all {
                        if app.scale == .all { NotificationCenter.default.post(name: .scrollToNewest, object: nil) }
                        returnToGrid()
                    }
                    app.scale = scale
                } label: {
                    Text(L(scale.rawValue))
                        .font(.system(size: 17))
                        .lineLimit(1).minimumScaleFactor(0.65)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 42)
                        .background {
                            if app.scale == scale {
                                Capsule().fill(Color.selectionFill).matchedGeometryEffect(id: "scale", in: selection)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("scale.\(scale)")
                .accessibilityAddTraits(app.scale == scale ? .isSelected : [])
                .accessibilityShowsLargeContentViewer()
            }
        }
        .padding(3)
        .animation(.smooth(duration: 0.2), value: app.scale)
    }
}

private struct TabSwitcher: View {
    let reselectLibrary: () -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.layoutDirection) private var direction
    @Namespace private var selection
    @GestureState private var sliding: Tab?

    var body: some View {
        HStack(spacing: 0) {
            item(.library, "photo.on.rectangle.angled", String(localized: "Mediathek"))
            item(.collections, "square.stack.fill", String(localized: "Sammlungen"))
        }
        .padding(.horizontal, 1).padding(.vertical, 4)
        .animation(.smooth(duration: 0.25), value: sliding ?? app.tab)
        .simultaneousGesture(DragGesture(minimumDistance: 8)
            .updating($sliding) { drag, tab, _ in tab = target(at: drag.location.x) }
            .onEnded { drag in app.tab = target(at: drag.location.x); app.tabsExpanded = false })
    }

    private func target(at x: CGFloat) -> Tab {
        (x < 96) == (direction == .leftToRight) ? .library : .collections
    }

    private func item(_ tab: Tab, _ symbol: String, _ title: String) -> some View {
        let selected = (sliding ?? app.tab) == tab
        return Button {
            if app.tab == .library && tab == .library { reselectLibrary() }
            app.tab = tab
            app.tabsExpanded = false
        } label: {
            VStack(spacing: 3) {
                Image(systemName: symbol).font(.system(size: 21, weight: .medium))
                Text(title).font(.system(size: 11, weight: .medium)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .foregroundStyle(selected ? Color.blue : Color.primary)
            .frame(width: 95, height: 54)
            .background {
                if selected {
                    Capsule().fill(Color.selectionFill).matchedGeometryEffect(id: "tab", in: selection)
                }
            }
            .contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("tabs.\(tab)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityShowsLargeContentViewer()
    }
}
