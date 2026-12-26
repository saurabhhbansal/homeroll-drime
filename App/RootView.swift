import SwiftUI

struct RootView: View {
    #if DEBUG && targetEnvironment(simulator)
    @State private var sampleAlbum = false
    @State private var sampleClips = false
    @State private var sampleSpace = false
    #endif
    @State private var backupConsent = false
    @State private var news: WhatsNew?
    @State private var index = PhotoIndex.shared
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @Namespace private var zoom
    @Environment(\.scenePhase) private var phase

    @State private var optimize = OptimizeStorage.shared
    @State private var albumSync = AlbumSync.shared
    /// Behind Collections and the sidebar
    @State private var model = CollectionsModel()
    @Environment(\.horizontalSizeClass) private var widthClass
    @AppStorage("pinned") private var pinnedRaw = PinItem.defaults
    @AppStorage("albumSort") private var albumSortRaw = AlbumSort.modified.rawValue
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// Hidden only for what happens on the tab itself. A tab that is not on screen keeps its bar as it was: iOS takes a change
    /// there for the bar everyone sees, and put it back under Years, Months and All when a selection ended (if Collections had been open).
    private func tabBar(on shown: Bool) -> Visibility {
        shown && (app.selecting || app.hideTabBar) ? .hidden : .visible
    }
    private var inCollections: Bool { app.tab == .collections && app.side == nil && !app.showSearch }

    private var browsingLibrary: Bool { !app.outsideLibrary && !app.selecting && !app.hideTabBar }
    private var showScale: Bool {
        browsingLibrary && folded
    }

    @State private var compact = false
    /// Search asked for from our bar: the system tab bar shows first, then its Search tab is selected – iOS only
    /// expands its search field for a selection made while that bar is on screen.
    @State private var searchHandoff = false

    /// Our bar is only on screen while folded (Years/Months/All); at rest the Library shows the system tab bar.
    private var ownBar: Bool { browsingLibrary && compact && !searchHandoff && !app.freeScale }

    private func openSearch() {
        guard browsingLibrary && compact && !app.freeScale else { app.showSearch = true; return }
        guard !searchHandoff else { return }
        searchHandoff = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(450))
            app.showSearch = true
            try? await Task.sleep(for: .milliseconds(100))
            searchHandoff = false
        }
    }

    /// The grid is where the time scale belongs. Also true while photos are being selected or another tab is open: back
    /// from there our bar is on at once. If it only came a moment later, iOS showed its tab bar in between and left it there.
    private var folded: Bool { app.scale != .all || !app.libraryShowsTabs }

    /// Fold while the scroll is still moving (the morph follows `folded` at once, not when scrolling stops).
    private func updateLibraryBar() {
        let target = folded
        guard target != compact else { return }
        guard browsingLibrary, !reduceMotion else { compact = target; return }
        withAnimation(.smooth(duration: target ? 0.24 : 0.18)) { compact = target }
    }

    /// The tab bar's selection: Search is a tab of its own, Library/Collections are the app's `tab`.
    private var rootTab: Binding<RootTab> {
        Binding(get: { app.showSearch ? .search : (app.tab == .library ? .library : app.side.map { .side($0) } ?? .collections) },
                set: { v in
                    switch v {
                    case .search: openSearch()
                    case .library:
                        if app.tab == .library && !app.showSearch { app.goToNewest() }
                        selectBrowserTab(.library)
                    case .collections:
                        if app.tab == .collections && app.side == nil && !app.showSearch {
                            NotificationCenter.default.post(name: .collectionsReselected, object: nil)
                        }
                        app.side = nil
                        selectBrowserTab(.collections)
                    case .side(let key):
                        if app.side == key && !app.showSearch {
                            NotificationCenter.default.post(name: .collectionsReselected, object: key)
                        }
                        app.side = key
                        selectBrowserTab(.collections)
                    }
                })
    }

    private func selectBrowserTab(_ tab: Tab) {
        guard app.showSearch else { app.tab = tab; return }
        withAnimation(reduceMotion ? nil : .smooth(duration: 0.26)) {
            app.showSearch = false
            app.tab = tab
        }
    }

    var body: some View {
        @Bindable var app = app
        @Bindable var optimize = optimize
        @Bindable var albumSync = albumSync
        TabView(selection: rootTab) {
            SwiftUI.Tab(String(localized: "Mediathek"), systemImage: "photo.on.rectangle.angled", value: RootTab.library) {
                LibraryView()
                    .modifier(BesideSidebar { app.sideWidth = $0 })
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(ownBar ? .hidden : tabBar(on: !app.outsideLibrary), for: .tabBar)
            }
            .accessibilityIdentifier("tabs.library")
            SwiftUI.Tab(String(localized: "Sammlungen"), systemImage: "square.stack.fill", value: RootTab.collections) {
                CollectionsView(model: model)
                    .modifier(BesideSidebar { app.sideWidth = $0 })
                    .environment(\.zoomNamespace, zoom)
                    .toolbar(tabBar(on: inCollections), for: .tabBar)
            }
            .accessibilityIdentifier("tabs.collections")
            SwiftUI.Tab(value: RootTab.search, role: .search) {
                SearchView()
            }
            .accessibilityIdentifier("tabs.search")
            if app.sidebar {
                ForEach(sides, id: \.title) { s in sideSection(s.title, s.items) }
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .onChange(of: widthClass, initial: true) { _, w in
            // iPhones have no sidebar, however wide they are held
            app.sidebar = w == .regular && UIDevice.current.userInterfaceIdiom == .pad
            // the page of the sidebar goes on in Collections when the window becomes narrow
            if !app.sidebar, let key = app.side { app.pendingRoute = sideItem(key)?.route }
        }
        .modifier(BarsAtSide { app.barsAtSide = $0 })
        .modifier(CollectionsFeed(model: model, on: app.sidebar))
        // the open page is gone (album deleted, no longer pinned): on to Collections
        .onChange(of: app.sidebar ? sides.flatMap(\.items).map(\.key) : []) { _, keys in
            if let key = app.side, !keys.isEmpty, !keys.contains(key) { app.side = nil }
        }
        .tabViewSearchActivation(.searchTabSelection)
        .tabBarMinimizeBehavior(.never)
        .overlay(alignment: .bottom) {
            // At rest the Library shows the system tab bar, exactly as Collections does. Scrolling into older photos
            // folds it into Library · Years/Months/All · Search, which the system has no bar for; back at the newest
            // photos the system bar returns.
            LibraryScaleBar(compact: compact, selection: rootTab)
                .padding(.bottom, 21)
                .frame(maxWidth: 600, maxHeight: .infinity, alignment: .bottom)
                .ignoresSafeArea(.container, edges: .bottom)
                .opacity(ownBar ? 1 : 0)
                .allowsHitTesting(ownBar)
                .accessibilityHidden(!ownBar)
        }
        .onChange(of: folded, initial: true) { updateLibraryBar() }
        .overlay(alignment: .bottom) {
            if !app.showSearch && !app.hideTabBar {
                if app.selecting {
                    SelectionBar().modifier(SelectionPlace())
                        .padding(.leading, app.sidebar ? app.sideWidth : 0)
                        .transition(.blurReplace)
                } else if app.tab == .library && optimize.showsCard && !showScale {
                    OptimizeCard().frame(maxWidth: 600)
                        .padding(.bottom, 92).padding(.leading, app.sidebar ? app.sideWidth : 0)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
        .sheet(isPresented: $optimize.reviewing) { OptimizeReview() }
        .sheet(item: $albumSync.reviewing) { AlbumSyncPage(id: $0.id) }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($app.sheet)
        .sheet(isPresented: $app.showSettings) { SettingsView() }
        .sheet(item: $news, onDismiss: { if BackupEngine.shared.needsConsent { backupConsent = true } }) {
            WhatsNewSheet(news: $0, welcome: BackupEngine.shared.needsConsent)
        }
        #if DEBUG && targetEnvironment(simulator)
        .sheet(isPresented: $sampleAlbum) { NewSharedAlbumSheet() }
        .sheet(isPresented: $sampleClips) { NavigationStack { ClipsPage() } }
        .sheet(isPresented: $sampleSpace) {
            List {
                DrimeSpaceBar(photos: 80 << 30, used: 240 << 30, total: 5 << 40)
                DrimeSpaceBar(photos: 300 << 30, used: 1200 << 30, total: 2 << 40)
            }
        }
        #endif
        .sheet(isPresented: Binding(get: { backupConsent }, set: { if !$0 { backupConsent = false } })) { BackupConsentView() }
        .task {
            PhotoIndex.shared.start()
            await timeline.showCached()
            // nothing else is open yet, unless a widget or a notification led here: then the next start shows it
            if app.viewer == nil, app.memory == nil, app.sheet == nil { news = WhatsNew.afterUpdate(newHere: BackupEngine.shared.needsConsent) }
            Task { await ImmichClient.shared.prepareVideo() }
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
                if let item, !item.asset.isHidden { app.open([item.asset], at: 0) }
            }
            // the pages of album sharing, with a made-up Drime behind them
            if ProcessInfo.processInfo.environment["HR_TEST_EXCLUDED"] == "1" { await ExcludedSample.add() }
            if let page = ProcessInfo.processInfo.environment["HR_ALBUM_SHARE"] {
                await index.settled()
                if !page.hasPrefix("sync") { SharedAlbums.shared.sample(linked: page == "linked") }
                if page.hasPrefix("sync") {
                    AlbumSync.shared.sample(fresh: page == "sync")
                    index.rebuild()
                }
                else if page == "new" { sampleAlbum = true }
                else if page == "space" { sampleSpace = true }
                else if page == "clips" {
                    // a video first; found to be a clip it leaves the library for its own page
                    let id = PhotoIndex.cloudID(-2)
                    Ledger.shared.updateExtra(id) { $0.motion = nil }
                    index.rebuild(); await index.settled()
                    let before = index.item(id) != nil && index.clips[id] == nil
                    Ledger.shared.updateExtra(id) { $0.motion = true }
                    index.rebuild(); await index.settled()
                    if before, index.item(id) == nil { sampleClips = true }
                }
                else { app.sheet = .shareAlbum(AlbumRef(id: "sample-album", name: "Summer"), Array(index.items.keys.prefix(6))) }
            }
            #endif
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil, BackupEngine.shared.needsConsent { BackupEngine.shared.consent(true) }
            #endif
            if BackupEngine.shared.needsConsent, news == nil { backupConsent = true }   // else after that page
            UpdateCheck.shared.check()
            LongWork.shared.returned()
            LocalPending.shared.timeline = timeline
            LibraryWatcher.shared.start()
            LocalPending.shared.refresh()
            BackupEngine.shared.runIfDue()
            AlbumSync.shared.kick()
            Task { await resumeHiding(); RestoreOriginals.shared.appeared() }
            DrimeConnection.shared.refresh()   // tells the share extension too
            Task { await ShareInboxSender.shared.send() }
            OfflineSync.shared.timeline = timeline
            // Widgets füllen, wenn die Zeitleiste steht (leise im Hintergrund)
            Task {
                try? await Task.sleep(for: .seconds(12))
                await timeline.saveLaunchSnapshot(columns: app.columns)   // also when iOS ends the app without notice
                await WidgetFeeder.update(timeline: timeline)
                TrashStore.shared.prefetch()   // there when Recently Deleted opens
            }
            OfflineSync.shared.kick()
            fillSmallPictures()
            VisionIndexer.shared.kick()
            AgentCenter.appeared { app.toast($0) }
            #if DEBUG
            if ProcessInfo.processInfo.environment["FOTOS_BACKUP_NOW"] != nil { BackupEngine.shared.start() }
            if let d = ProcessInfo.processInfo.environment["FOTOS_BACKUP_DEMO"] { BackupEngine.shared.demo(d) }
            #endif
        }
        // Photos or Drime changed (new photo, edit, backup, freed items) → the timeline picks up what differs
        .onChange(of: index.version) {
            AlbumSync.shared.kick()
            AgentCenter.libraryChanged()
            VisionIndexer.shared.kick()   // also without a Drime account
            fillSmallPictures()
            guard !app.userID.isEmpty else { return }
            Task {
                await timeline.reload(); LocalPending.shared.refresh()
                // what was deleted or hidden must not be in the first frame of the next start
                await timeline.saveLaunchSnapshot(columns: app.columns)
            }
        }
        // an album was excluded from All Photos or shown again, or an excluded one got other photos
        .onChange(of: index.leftOut) { old, new in
            WidgetFeeder.remove(new.ids.subtracting(old.ids))
            Task {
                await timeline.leftOutChanged()
                await timeline.saveLaunchSnapshot(columns: app.columns)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.batteryStateDidChangeNotification)) { _ in
            RestoreOriginals.shared.kick()
            let engine = BackupEngine.shared
            if engine.chargingOnly, !engine.waitingForPower, phase == .active, engine.enabled, !engine.needsConsent {
                engine.start()
            }
        }
        .onChange(of: app.tab) { app.endSelection() }
        .onChange(of: app.side) { app.endSelection() }
        .onChange(of: perfScreen, initial: true) { _, s in PerfLog.setScreen(s) }
        .onChange(of: phase) { old, p in
            if old == .active { LongWork.shared.carryOn() }   // being left: iOS takes it only now
            // before iOS takes the picture for the app switcher; stays until the app is in front again
            if p == .active { PrivacyShield.hide() } else if app.privateUnlocked { PrivacyShield.show() }
            // erst nachladen, wenn das Konto feststeht (beim Start erledigt das .task)
            if p == .active { PhotoIndex.shared.start(); VisionIndexer.shared.kick(); Task { await PhotosCaptions.sync() }; fillSmallPictures(); AgentCenter.appeared { app.toast($0) } }
            if p == .active { LongWork.shared.returned(); UpdateCheck.shared.check() }
            if p == .active { DrimeConnection.shared.refresh(); Task { await ShareInboxSender.shared.send() } }
            if p == .active, !app.userID.isEmpty {
                LibraryWatcher.shared.start(); LocalPending.shared.refresh()
                HiddenSync.refresh(); Task { await PrivateHide.retryEdits(); await PhotoParts.tidy(); await resumeHiding() }
                RestoreOriginals.shared.appeared()
                AlbumSync.shared.kick()
                BackupEngine.shared.runIfDue(); Task { await timeline.reload(); OfflineSync.shared.kick() }
            }
            // wie Fotos: geschützte Alben sperren sich wieder, sobald die App in den Hintergrund geht
            guard p == .background else { return }
            BackupEngine.shared.schedule()
            VisionIndexer.shared.schedule()
            Notices.remind()
            WorkStatus.publish()
            AgentCenter.left()
            CLIPEncoder.shared?.unloadText()
            OfflineSync.shared.stop()
            Task { await timeline.saveLaunchSnapshot(columns: app.columns) }
            Task { await MemoryNotifications.schedule(timeline: timeline); await WidgetFeeder.update(timeline: timeline) }
            // Locked again: whatever was opened from a protected album goes too (slideshow, sheets, a memory made of it)
            if app.privateUnlocked { app.sheet = nil; app.memory = nil; app.endSelection() }
            app.privateUnlocked = false
            if app.viewer?.assets.contains(where: { $0.isHidden || $0.trashedAt != nil }) == true { app.viewer = nil }
        }
        .fullScreenCover(item: $app.viewer) { req in
            // ohne Apples Zoom-Übergang: der verkleinerte das Raster dahinter (weiße Ränder, GitHub #63);
            // das Foto fliegt selbst aus seiner Kachel bzw. die Ansicht blendet ein
            ViewerView(assets: req.assets, start: req.index, from: req.from)
                .preferredColorScheme(app.editorScheme ?? .dark)   // the viewer stays dark in light mode, the editor may choose
                // durchsichtig: beim Wischen nach unten scheint das Raster durch, wie in Fotos (GitHub #63);
                // den schwarzen Grund zeichnet der Viewer selbst und blendet ihn beim Ziehen aus
                .presentationBackground(.clear)
        }

        // Tippen aufs Widget: fotos://memory/<id> bzw. fotos://asset/<id>
        .onOpenURL { open($0) }
        .onReceive(NotificationCenter.default.publisher(for: .openFotosURL)) { n in if let u = n.object as? URL { open(u) } }
        .fullScreenCover(item: $app.memory) { m in
            // grows out of the card that was tapped
            MemoryPlayer(memory: m).preferredColorScheme(.dark).grown(from: MemoryZoom.source(m), in: zoom)
        }
    }

    /// A heading of the sidebar with its pages. Only there: the tab bar at the top keeps Library, Collections and Search.
    private func sideSection(_ title: String, _ items: [SideItem]) -> some TabContent<RootTab> {
        TabSection(title) {
            ForEach(items) { item in
                SwiftUI.Tab(item.title, systemImage: item.icon, value: RootTab.side(item.key)) {
                    SidePage(item: item, model: model)
                        .environment(\.zoomNamespace, zoom)
                        .toolbar(tabBar(on: app.tab == .collections && app.side == item.key && !app.showSearch), for: .tabBar)
                }
                .accessibilityIdentifier("side.\(item.key.place).\(item.key.id)")
            }
        }
        .tabPlacement(.sidebarOnly)
    }

    private var sides: [(title: String, items: [SideItem])] {
        [("Pinned", SideItem.pinned(pinnedRaw, model)),
         ("Albums", SideItem.albums((AlbumSort(rawValue: albumSortRaw) ?? .modified).apply(model.albums), shared: false, open: app.side)),
         ("Shared Albums", SideItem.albums(AlbumSort.modified.apply(model.sharedAlbums), shared: true, open: app.side)),
         ("Media Types", SideItem.categories("types", Category.mediaTypes)),
         ("Utilities", SideItem.categories("others", Category.others))]
    }
    private func sideItem(_ key: SideItem.Key) -> SideItem? { sides.lazy.flatMap(\.items).first { $0.key == key } }

    /// Hidden photos that are still in Apple's Photos go on leaving it.
    private func resumeHiding() async {
        await PrivateHide.resume { app.toast(String(localized: "\($0) hidden photos are leaving iPhone Photos. iOS will ask you: tap Delete.")) }
    }

    /// The tiny pictures the grid shows in the first frame of a tile: draw those still missing, newest first.
    private func fillSmallPictures() {
        guard index.ready else { return }
        let months = index.months, items = index.items, shared = index.sharedItems, clips = index.clips
        MicroThumbs.shared.fill {
            var ids: [String] = []
            for m in months.keys.sorted(by: >) { ids += (months[m] ?? []).reversed() }
            return (ids, Set(items.keys).union(shared.keys).union(clips.keys))
        }
    }

    private func open(_ url: URL) {
            // "homeroll": widgets and search results made by an older version
            guard ["fotos", "homeroll"].contains(url.scheme), let id = url.pathComponents.dropFirst().first else { return }
            app.viewer = nil; app.showSearch = false
            // status widget and Live Activity
            if url.host == "backup" { app.tab = .library; app.showBackup = true; return }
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
                    guard index.item(id)?.asset.isHidden != true else { return }
                    let all = timeline.allLoaded.filter { !$0.isHidden && index.item($0.id)?.asset.isHidden != true }
                    #if DEBUG
                    if id == "latest", !all.isEmpty { app.open(all, at: all.count - 1); return }   // simulator smoke test
                    #endif
                    if let i = all.firstIndex(where: { $0.id == id }) { app.open(all, at: i) }
                    else if let dto = try? await ImmichClient.shared.asset(id), !dto.asset.isHidden { app.open([dto.asset], at: 0) }
                }
            }
    }
}

extension RootView {
    /// Für das Leistungsprotokoll: wo man gerade ist.
    private var perfScreen: String {
        if app.viewer != nil { return "Viewer" }
        if app.showSearch { return "Search" }
        if app.memory != nil { return "Memory" }
        if app.tab == .collections { return "Collections" }
        return app.scale == .all ? "Library, \(app.columns) columns" : "Library \(L(app.scale.rawValue))"
    }
}

/// Kleine Glas-Kapsel oben, solange etwas vorbereitet wird (Teilen, Sichern …).
struct BusyBadge: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if let text = app.busy {
            VStack(spacing: 6) {
                Text(text).font(.subheadline.weight(.semibold)).foregroundStyle(.white)
                    .lineLimit(1).minimumScaleFactor(0.75)
                LoadingIndicator().tint(.white)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .glassEffect(.regular.tint(.black.opacity(0.45)), in: .capsule)   // auf hellen Fotos lesbar
            .padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}


extension Notification.Name {
    static let notFeaturedChanged = Notification.Name("notFeaturedChanged")
    static let scrollToNewest = Notification.Name("scrollToNewest")
    /// The selected scale (object: LibraryScale) was tapped again
    static let scaleReselected = Notification.Name("scaleReselected")
    /// The Collections tab was tapped while it was selected
    static let collectionsReselected = Notification.Name("collectionsReselected")
    static let openFotosURL = Notification.Name("openFotosURL")
    static let personThumbChanged = Notification.Name("personThumbChanged")
}


/// Tells when iPhone Duo puts the system's bars at the side of the screen (closed, or open and turned).
private struct BarsAtSide: ViewModifier {
    let changed: (Bool) -> Void
    func body(content: Content) -> some View {
        #if canImport(MediaIntelligence)
        if #available(iOS 27.1, *) { content.background { Reader(changed: changed) } } else { content }
        #else
        content
        #endif
    }

    #if canImport(MediaIntelligence)
    @available(iOS 27.1, *)
    private struct Reader: View {
        let changed: (Bool) -> Void
        @Environment(\.toolbarVerticalEdge) private var edge
        var body: some View { Color.clear.onChange(of: edge != nil, initial: true) { _, on in changed(on) } }
    }
    #endif
}

enum RootTab: Hashable { case library, collections, search, side(SideItem.Key) }

/// The resting tabs belong to TabView. During the fold the Library half
/// contracts to its icon and the Collections half widens into the native picker.
private struct LibraryScaleBar: View {
    let compact: Bool
    @Binding var selection: RootTab
    @Environment(AppModel.self) private var app
    @Namespace private var glass
    @Namespace private var pillSpace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The tab under the selection pill: like Photos, the pill slides to Collections before the screen changes.
    @State private var highlighted: RootTab = .library
    /// The fold is over
    @State private var folded = false
    private var height: CGFloat { compact ? 48 : 62 }
    private let tabWidth: CGFloat = 95

    var body: some View {
        @Bindable var app = app
        GlassEffectContainer(spacing: 10) {
            HStack(spacing: 0) {
                ZStack {
                    if compact {
                        Button { app.goToNewest() } label: {
                            tabLabel("photo.on.rectangle.angled", title: nil)
                                .frame(width: height, height: height).contentShape(.circle)
                        }
                        .accessibilityLabel(String(localized: "Mediathek"))
                        .accessibilityIdentifier("library.newest")
                        .contextMenu {
                            Button(String(localized: "Sammlungen"), systemImage: "square.stack.fill") {
                                selection = .collections
                            }
                        }
                    } else {
                        Button { selection = .library } label: {
                            tabLabel("photo.on.rectangle.angled", title: String(localized: "Mediathek"))
                                .frame(width: tabWidth, height: height).contentShape(.capsule)
                                .background { pill(.library) }
                        }
                        .accessibilityLabel(String(localized: "Mediathek"))
                        .accessibilityIdentifier("tabs.library")
                        .accessibilityAddTraits(.isSelected)
                    }
                }
                .foregroundStyle(compact || highlighted == .library ? Color.accentColor : Color.primary)
                .frame(width: compact ? height : tabWidth, height: height)
                .glassEffect(.regular.interactive(), in: .capsule)
                .glassEffectID("library", in: glass)
                .glassEffectUnion(id: compact ? nil : "tabs", namespace: glass)

                ZStack {
                    if compact {
                        // only the place: the system's control lies above it, with glass of its own
                        Color.clear
                            .anchorPreference(key: ScaleFrame.self, value: .bounds) { $0 }
                    } else {
                        Button { slide(to: .collections) } label: {
                            tabLabel("square.stack.fill", title: String(localized: "Sammlungen"))
                                .frame(width: tabWidth, height: height).contentShape(.capsule)
                                .background { pill(.collections) }
                        }
                        .foregroundStyle(highlighted == .collections ? Color.accentColor : Color.primary)
                        .accessibilityLabel(String(localized: "Sammlungen"))
                        .accessibilityIdentifier("tabs.collections")
                        .transition(.opacity)
                    }
                }
                .frame(width: compact ? nil : tabWidth, height: height)
                // the bar's glass carries the fold; then the control's own takes over (one glass, not two)
                .glassEffect(folded ? .identity : .regular, in: .capsule)
                .glassEffectID("collections-scale", in: glass)
                .glassEffectUnion(id: compact ? nil : "tabs", namespace: glass)
                .padding(.leading, compact ? 14 : 0)

                Spacer(minLength: 14).frame(maxWidth: compact ? 14 : .infinity)
                ZStack {
                    if compact {
                        Button { selection = .search } label: {
                            Image(systemName: "magnifyingglass")
                                .frame(width: height, height: height).contentShape(.circle)
                        }
                        .accessibilityLabel(String(localized: "Suchen"))
                        .accessibilityIdentifier("library.search")
                    } else {
                        Button { selection = .search } label: {
                            Image(systemName: "magnifyingglass")
                                .frame(width: height, height: height).contentShape(.circle)
                        }
                        .accessibilityLabel(String(localized: "Suchen"))
                        .accessibilityIdentifier("tabs.search")
                    }
                }
                .font(.system(size: 23, weight: .medium))
                .frame(width: height, height: height)
                .glassEffect(.regular.interactive(), in: .circle)
                .glassEffectID("search", in: glass)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, compact ? 28 : 21)
            .frame(height: 62)
        }
        .overlayPreferenceValue(ScaleFrame.self) { anchor in
            GeometryReader { g in
                if compact, let anchor {
                    let r = g[anchor]
                    ScalePill(scale: $app.scale, size: r.size)
                        .offset(x: r.minX, y: r.minY)
                        .transition(.opacity)
                }
            }
        }
        .task(id: compact) {
            guard compact else { folded = false; return }
            try? await Task.sleep(for: .milliseconds(reduceMotion ? 50 : 450))
            if !Task.isCancelled { folded = true }
        }
        .onChange(of: selection) { _, tab in
            if tab == .library { highlighted = .library }   // back in the Library: the pill rests on it again
        }
    }

    @ViewBuilder private func pill(_ tab: RootTab) -> some View {
        if highlighted == tab {
            Capsule().fill(.primary.opacity(0.12)).padding(4)
                .matchedGeometryEffect(id: "pill", in: pillSpace)
        }
    }

    /// The pill travels first, then the tab changes underneath – the same bar, not a swap to another one.
    private func slide(to tab: RootTab) {
        Haptics.selection()
        guard !reduceMotion else { selection = tab; return }
        withAnimation(.snappy(duration: 0.2)) { highlighted = tab }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(160))
            selection = tab
        }
    }

    private func tabLabel(_ symbol: String, title: String?) -> some View {
        VStack(spacing: 2) {
            Image(systemName: symbol).font(.system(size: 22, weight: .medium))
            if let title { Text(title).font(.caption2.weight(.medium)).lineLimit(1).minimumScaleFactor(0.7) }
        }
    }
}

/// Where the bar leaves room for Years · Months · All
private struct ScaleFrame: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

/// Years · Months · All in the system's own glass: a tab bar with words for icons (`UITabBar`), the control Library and
/// Collections sit in. Glass, the lens that follows the finger and its feel all come from iOS.
/// The system always draws it 62 points high, 21 in from each side; it is laid out like that and scaled to the folded bar.
struct ScalePill: View {
    @Binding var scale: LibraryScale
    let size: CGSize
    var font: CGFloat = 17
    /// "All Photos" where there is room
    var long = false
    @Environment(AppModel.self) private var app

    var body: some View {
        let k = size.height / ScaleTabBar.glass
        ScaleTabBar(scale: scale, fontSize: font / k, long: long) { s in
            if s == scale { app.reselect(s) } else { scale = s }
        }
        .frame(width: size.width / k + 2 * ScaleTabBar.side, height: ScaleTabBar.height)
        .scaleEffect(k, anchor: .top)
        .frame(width: size.width, height: size.height, alignment: .top)
    }
}

/// Tells how far the page starts from the window's left edge (the sidebar of an iPad; 0 without one)
private struct BesideSidebar: ViewModifier {
    let tell: (CGFloat) -> Void
    func body(content: Content) -> some View {
        content.background {
            Color.clear.onGeometryChange(for: CGFloat.self) { max(0, $0.frame(in: .global).minX) } action: { tell($0) }
        }
    }
}

/// The same control by itself over the photos, where the system's bars are elsewhere (iPad, iPhone Duo).
struct FreeScale: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        @Bindable var app = app
        // Photos on iPad: 400 × 44, 20 pt above the edge of the screen
        if app.sidebar {
            ScalePill(scale: $app.scale, size: CGSize(width: 400, height: 44), font: 15, long: true)
                .padding(.bottom, max(0, 20 - AppWindow.safeBottom))
        } else {
            ScalePill(scale: $app.scale, size: CGSize(width: 270, height: 48)).padding(.bottom, 16)
        }
    }
}

private struct ScaleTabBar: UIViewRepresentable {
    static let glass: CGFloat = 62, side: CGFloat = 21, height: CGFloat = 83
    let scale: LibraryScale
    let fontSize: CGFloat
    let long: Bool
    let choose: (LibraryScale) -> Void

    /// Takes touches only where its glass is: the rest of its frame lies over photos and the neighbouring buttons.
    final class Bar: UITabBar {
        private var pill: CGRect { CGRect(x: ScaleTabBar.side, y: 0, width: bounds.width - 2 * ScaleTabBar.side, height: ScaleTabBar.glass) }
        override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { pill.insetBy(dx: -4, dy: -4).contains(point) }
        /// It hangs above the edge of the screen already; the bar must not make room for the home indicator as well.
        override var safeAreaInsets: UIEdgeInsets { .zero }
        override var accessibilityFrame: CGRect {
            get { UIAccessibility.convertToScreenCoordinates(pill, in: self) }
            set {}
        }
    }

    final class Coordinator: NSObject, UITabBarDelegate {
        var choose: (LibraryScale) -> Void = { _ in }
        func tabBar(_ tabBar: UITabBar, didSelect item: UITabBarItem) {
            let all = LibraryScale.allCases
            if all.indices.contains(item.tag) { choose(all[item.tag]) }
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> Bar {
        let bar = Bar()
        bar.traitOverrides.horizontalSizeClass = .compact   // side by side words need no iPad layout
        bar.tintColor = .label
        bar.delegate = context.coordinator
        bar.accessibilityIdentifier = "library.scale"
        if long {      // three parts of the same width, not as narrow as their words
            bar.itemPositioning = .centered; bar.itemSpacing = 0; bar.itemWidth = 400 / 3 * ScaleTabBar.glass / 44
        }
        let font = UIFont.systemFont(ofSize: fontSize, weight: .medium)
        bar.items = LibraryScale.allCases.enumerated().map { n, s in
            let word = long && s == .all ? "All Photos" : L(s.rawValue)
            let item = UITabBarItem(title: nil, image: Self.picture(word, font), tag: n)
            item.accessibilityLabel = word
            item.accessibilityIdentifier = "scale.\(s)"
            return item
        }
        return bar
    }

    func updateUIView(_ bar: Bar, context: Context) {
        context.coordinator.choose = choose
        let n = LibraryScale.allCases.firstIndex(of: scale) ?? 0
        if let item = bar.items?[n], bar.selectedItem !== item { bar.selectedItem = item }
    }

    private static func picture(_ word: String, _ font: UIFont) -> UIImage {
        let text = NSAttributedString(string: word, attributes: [.font: font, .foregroundColor: UIColor.black])
        let s = text.size()
        return UIGraphicsImageRenderer(size: CGSize(width: ceil(s.width), height: ceil(s.height)))
            .image { _ in text.draw(at: .zero) }.withRenderingMode(.alwaysTemplate)
    }
}
