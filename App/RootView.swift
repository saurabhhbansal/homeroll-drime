import SwiftUI

struct RootView: View {
    @State private var backupConsent = false
    @State private var index = PhotoIndex.shared
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Namespace private var zoom
    @Environment(\.scenePhase) private var phase

    @State private var optimize = OptimizeStorage.shared

    var body: some View {
        @Bindable var app = app
        @Bindable var optimize = optimize
        ZStack(alignment: .bottom) {
            Color.appBackground.ignoresSafeArea()
            Group {
                switch app.tab {
                case .library: LibraryView()
                case .collections: CollectionsView()
                }
            }
            .environment(\.zoomNamespace, zoom)
            // Search works like a tab in Photos: the content cuts over, only the bottom bar morphs
            if app.showSearch { SearchView().transition(.identity).zIndex(1) }
            // Photos has no blur band at the bottom of the library: photos stay sharp under the glass bar
            VStack(spacing: 10) {
                // Free Up Space, prepared in the background, offered here (Settings → Optimize Automatically)
                if optimize.showsCard, app.tab == .library, !app.selecting {
                    OptimizeCard().frame(maxWidth: 600).transition(.move(edge: .bottom).combined(with: .opacity))
                }
                Group {
                    if app.showSearch || app.hideTabBar {   // Search has its own bar; Reorder in Collections hides it
                        EmptyView()
                    } else if app.selecting {
                        SelectionBar().padding(.horizontal, 22)
                    } else {
                        // like Photos: both forms centred on one line 52 pt above the screen's bottom edge
                        BottomBar().frame(height: 62)
                    }
                }
                // iPad: Leiste nicht über die ganze Breite ziehen (GitHub #47)
                .frame(maxWidth: 600)
            }
            .padding(.bottom, app.selecting ? 38 : 52 - 31)
            .ignoresSafeArea(.container, edges: .bottom)
            .animation(.snappy, value: optimize.showsCard)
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
        .onChange(of: app.tabsExpanded) { _, open in
            // opened by tapping the circle away from the newest photos (Months/Years): closes again after a while;
            // in "All" the scroll position decides (scrolling away collapses it)
            guard open, !(app.scale == .all && app.libraryAtBottom) else { return }
            Task { try? await Task.sleep(for: .seconds(6)); withAnimation(.snappy) { app.tabsExpanded = false } }
        }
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
            .onPreferenceChange(SpringFrames.self) { f in SpringLoadWindow.shared.frames.merge(f) { $1 } }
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

    nonisolated func dropInteraction(_ i: UIDropInteraction, canHandle s: UIDropSession) -> Bool { s.localDragSession != nil }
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

/// Schwebende Glasleiste unten – in der Mediathek mit Jahre/Monate/Alle, sonst Tabs.
struct BottomBar: View {
    @Environment(AppModel.self) private var app
    @Namespace private var ns
    /// Federnde Tabs wie bei Apple (UITabBar springLoaded): gezogenes Foto kurz über dem Tab halten → Tab wechselt,
    /// so landet ein Foto aus der Mediathek mit einem Finger auf einem Album in den Sammlungen.
    @State private var hovering: Tab?

    /// Library away from the newest photos (or in Months/Years): the round Library button and Years/Months/All.
    /// At the newest end of "All" (and in Collections): the Library | Collections tabs. Like Photos in iOS 26.
    private var collapsed: Bool {
        app.tab == .library && !app.tabsExpanded && !(app.scale == .all && app.libraryAtBottom)
    }

    var body: some View {
        GlassEffectContainer(spacing: 14) {
            HStack(spacing: 13) {
                if collapsed {
                    Button { withAnimation(.snappy(duration: 0.16)) { app.tabsExpanded = true } } label: {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.system(size: 20, weight: .medium))
                            .symbolRenderingMode(.multicolor)
                            .foregroundStyle(.blue)
                            .frame(width: 48, height: 48)
                    }
                    .glassEffect(.regular.interactive(), in: .circle)
                    .glassEffectID("tab", in: ns)
                    .springLoaded(to: .collections, hovering: $hovering)

                    ScaleSwitcher()
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .transition(.opacity.combined(with: .blurReplace))
                } else {
                    TabSwitcher()
                        .glassEffect(.regular.interactive(), in: .capsule)
                        .glassEffectID("tab", in: ns)
                        .springLoaded(to: app.tab == .library ? .collections : .library, hovering: $hovering)
                    Spacer(minLength: 0)
                }
                Button { app.showSearch = true } label: {   // the field grows out of this circle (SearchView)
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: collapsed ? 20 : 22, weight: .medium))
                        .foregroundStyle(.primary)
                        .frame(width: collapsed ? 49 : 62, height: collapsed ? 49 : 62)
                }
                .glassEffect(.regular.interactive(), in: .circle)
            }
            // collapsed: 28 pt from the edges; expanded: 21 pt
            .padding(.horizontal, collapsed ? 28 : 21)
        }
        .animation(.snappy(duration: 0.23), value: collapsed)
    }
}

private struct ScaleSwitcher: View {
    @Environment(AppModel.self) private var app
    @Namespace private var sel
    var body: some View {
        HStack(spacing: 0) {
            ForEach(LibraryScale.allCases) { s in
                Button {
                    // wie Apple: „Alle“ erneut antippen springt zum Neuesten ganz unten
                    if s == .all && app.scale == .all { NotificationCenter.default.post(name: .scrollToNewest, object: nil) }
                    withAnimation(.snappy(duration: 0.25)) { app.scale = s }
                } label: {
                    Text(L(s.rawValue))
                        .font(.system(size: 17, weight: .regular))   // Photos does not bold the selected one
                        .foregroundStyle(.primary)
                        .lineLimit(1).minimumScaleFactor(0.7)
                        // Text mit Innenabstand IN der Zelle: so passt das fette „Months“ immer in die Markierung
                        // (vorher füllte der Text die ganze Zelle, die Markierung war 4 pt schmaler – GitHub #44)
                        .padding(.horizontal, 10)
                        // minWidth 0: alle drei gleich breit (GitHub #37)
                        .frame(minWidth: 0, maxWidth: .infinity, minHeight: 42)
                        .background {
                            if app.scale == s {
                                Capsule().fill(Color.selectionFill)
                                    .matchedGeometryEffect(id: "sel", in: sel)
                                    .padding(.vertical, 4).padding(.horizontal, 2)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 3)
        .frame(height: 48)
    }
}

extension Color {
    /// Selected tab / scale: a darker capsule inside the glass in dark mode (as in Photos), a light one in light mode.
    static let selectionFill = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor.black.withAlphaComponent(0.32)
                                                                               : UIColor.black.withAlphaComponent(0.08) })
}

private struct TabSwitcher: View {
    @Environment(AppModel.self) private var app
    @Namespace private var sel
    /// Where the selection lens sits. Photos cuts the content over in one frame and animates only the lens,
    /// so the tab itself changes without animation and the lens follows it on its own.
    @State private var lens: Tab?
    private static let slide = Animation.snappy(duration: 0.3)

    var body: some View {
        HStack(spacing: 0) {
            item(.library, "photo.on.rectangle.angled", String(localized: "Mediathek"))
            item(.collections, "square.stack.fill", String(localized: "Sammlungen"))
        }
        .padding(.horizontal, 1).padding(.vertical, 3.75)   // 192 × 61.5 pt like Photos
        .onAppear { lens = app.tab }
        // tab changed elsewhere (spring-loading, links): the lens slides after it
        .onChange(of: app.tab) { _, t in
            if lens != t { withAnimation(Self.slide) { lens = t } }
        }
    }

    private func item(_ t: Tab, _ icon: String, _ title: String) -> some View {
        let on = (lens ?? app.tab) == t
        return Button {
            withAnimation(Self.slide) { lens = t }
            app.tab = t; app.tabsExpanded = false   // no animation: the content cuts over
        } label: {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 21, weight: .medium))
                Text(title).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(on ? Color.blue : Color.primary)
            .frame(width: 95, height: 54)
            .background {
                if on { Capsule().fill(Color.selectionFill).matchedGeometryEffect(id: "tabsel", in: sel) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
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
