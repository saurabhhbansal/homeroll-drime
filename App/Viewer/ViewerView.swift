import SwiftUI
import AVKit
import MapKit

struct ViewerView: View {
    @State var assets: [Asset]
    let start: Int
    /// Tile the photo flies out of (nil: fade in)
    private let from: CGRect?
    @State private var selection: String = ""
    @State private var chrome = true
    /// Pages, flight, info and pull to close (UIKit, see ViewerStage)
    @State private var stage = ViewerStage()
    /// The photo that has come to rest: only its page loads the original, plays or is analysed
    @State private var settledID = ""
    /// The bars are built one turn after the flight has started, so building them can't hold it up
    @State private var barsReady = false
    @State private var confirmTrash = false
    @State private var editing: Asset?
    /// The photo flies back from the editor: the bars come already
    @State private var editorLeaves = false
    @State private var captions = VideoCaptions()
    /// Edits keep the item's ID (saved into Photos) – a new revision rebuilds its page with the new pixels
    @State private var revisions: [String: Int] = [:]
    @State private var sheet: ActionSheet?
    @State private var video = VideoState()
    @State private var analysis = PhotoAnalysis()
    /// Spatial scene on/off; stays on while one swipes on, like Photos
    @State private var spatial = SpatialState()
    /// Live-Photo-Effekt je Foto (gemerkt, siehe LiveMode)
    @State private var liveModes: [String: LiveMode] = [:]
    /// Wischen durch die Vorschau-Leiste: Fotos wechseln im Takt, Video und Analyse erst beim Loslassen
    @State private var stripScrubbing = false
    @State private var screen: CGSize = .zero
    @State private var safe = EdgeInsets()
    /// Top edge of the top bar = the safe area's top (measured; the proxy's insets are only the fallback)
    @State private var barTop: CGFloat = 0
    @State private var barHeight: CGFloat = 44
    @State private var toolbarHeight: CGFloat = 42
    private var safeTop: CGFloat { barTop > 0 ? barTop : safe.top }
    /// Albums for "Add To" in the "…" menu (most recently changed first)
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app

    init(assets: [Asset], start: Int, from: CGRect? = nil) {
        _assets = State(initialValue: assets)
        self.start = start
        self.from = from
        _selection = State(initialValue: assets.indices.contains(start) ? assets[start].id : "")
    }

    private var current: Asset? { assets.first { $0.id == selection } }
    /// Info exists for items in the library (not for unsaved or deleted ones)
    private func hasInfo(_ a: Asset) -> Bool { !a.isLocalOnly && a.trashedAt == nil }

    private var showsBars: Bool {
        barsReady && (chrome || stage.infoVisible) && !stage.dragging && !stage.closing && (editing == nil || editorLeaves)
    }

    var body: some View {
        ZStack {
            ViewerStageView(stage: stage, config: config)
                .ignoresSafeArea()
            // Photos: the bars cross-fade in while the photo is still flying out of its tile
            if captions.on, let a = current, a.isVideo, editing == nil { captionLayer(a) }
            if showsBars, let a = current {
                chromeLayer(a)
            }
            // Edit in place like Photos: the photo shrinks from here into the editor (no slide-up cover)
            if let a = editing {
                editorLayer(a)
            }
        }
        .background {
            Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { screen = $0 }
                .ignoresSafeArea()  // the same full canvas as the pages, including the safe areas
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safe = $0 }
        .statusBarHidden(!chrome || video.scrubbing || editing != nil && !editorLeaves)     // only the outermost one counts, not the editor's own
        .onChange(of: selection) { _, id in
            if stripScrubbing { video.stop(); return }
            // a page turn reports when it has come to rest
            if !stage.paging { settled(id) }
        }
        .onDisappear { spatial.on = false; SpatialScenes.shared.clear(); video.stop(); Orientation.set(.portrait); ViewerZoom.zoomed = false; ViewerZoom.holding = false }
        .onAppear { ViewerZoom.zoomed = false }
        // Quer drehen nur in der Einzelansicht selbst – Bearbeiten, Info und Teilen bleiben im Hochformat
        .onChange(of: !stage.landed || editing != nil || stage.infoOpen || sheet != nil) { _, busy in
            Orientation.set(busy ? .portrait : .allButUpsideDown)
            spatial.covered = busy
        }
        // Text/Objekte im Foto erkennen, sobald es gezeigt wird (VisionKit, auf dem iPhone)
        .task(id: settledID) {
            analysis.lookUp = false
            guard !settledID.isEmpty, let a = current, a.id == settledID else { return }
            // not while someone leafs through, and not in the same moment as the original is decoded
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled { await analysis.analyze(a) }
        }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($sheet)
    }

    // MARK: Stage

    private var config: StageConfig {
        StageConfig(assets: assets, selection: selection, revisions: revisions, geometry: geometry,
                    place: { geometry(of: $0) }, turns: Orientation.free(nil),
                    hasInfo: current.map(hasInfo) ?? false, locked: editing != nil, scrubbing: stripScrubbing, opening: from,
                    page: { page($0) }, info: { infoPanel }, tile: { tile },
                    onOpening: { opened() },
                    onSelect: { id in if selection != id { selection = id } },
                    onSettle: { settled($0) },
                    // the grid behind shows (and leaves empty) the tile of the photo that is pulled away
                    onPull: { if app.viewer != nil, app.zoomID != selection { app.zoomID = selection } },
                    // taking the player apart costs a few frames: that comes after the flight (onDisappear)
                    onClosing: { video.pause() },
                    onClosed: { finish() })
    }

    private var geometry: InfoGeometry {
        guard let a = current else {
            return InfoGeometry(screen: screen, safeTop: safeTop, rest: CGRect(origin: .zero, size: screen), ratio: 1)
        }
        return geometry(of: a)
    }
    private func geometry(of a: Asset) -> InfoGeometry {
        let r = ratio(a)
        return InfoGeometry(screen: screen, safeTop: safeTop, rest: fit(a).frame(ratio: r), ratio: r, beside: beside ? safe.trailing : nil, card: infoCard)
    }
    /// A wide window (iPad, open iPhone Duo): the info stands beside the photo, and the bars stay
    private var beside: Bool { infoCard == nil && InfoGeometry.fitsBeside(screen) }
    /// iPad, as in Photos: every button in the bar at the top, the info as a card under its button, the photo across the window
    private var infoCard: CGRect? {
        guard UIDevice.current.userInterfaceIdiom == .pad else { return nil }
        return InfoGeometry.card(in: screen, top: safe.top, bottom: safe.bottom, trailing: safe.trailing)
    }
    private func allOnTop(_ a: Asset) -> Bool {
        infoCard != nil && !a.isLocalOnly && a.trashedAt == nil && !PhotoIndex.shared.isShared(a.id)
    }

    /// Frame of the tile to fly back to: only the grid that opened this viewer knows it
    private var tile: CGRect? { app.viewer != nil && app.zoomID == selection ? app.zoomRect : nil }

    private func page(_ a: Asset) -> AnyView {
        AnyView(Page(asset: a, isCurrent: a.id == settledID, chrome: $chrome, video: video, fit: fit(a),
                     live: liveModes[a.id] ?? LiveMode.get(a.id), analysis: analysis, spatial: spatial, onPinchClose: { stage.close() })
            .environment(app).environment(timeline).environment(\.colorScheme, .dark))
    }

    @ViewBuilder private var infoContent: some View {
        if let a = current {
            InfoPanel(asset: a, active: stage.infoOpen,
                      lookUp: analysis.hasLookUp(a.id) ? { stage.setInfo(false); analysis.lookUp = true } : nil,
                      edges: beside ? EdgeInsets(top: safe.top, leading: 0, bottom: safe.bottom, trailing: safe.trailing) : infoCard == nil ? nil : EdgeInsets(),
                      close: infoCard == nil ? nil : { stage.setInfo(false) })
                .id(a.id)
        }
    }
    private var infoPanel: AnyView {
        AnyView(infoContent.environment(app).environment(timeline).environment(\.colorScheme, .dark))
    }

    /// The flight has started
    private func opened() {
        if let a = current, a.isVideo, !Connectivity.shared.serverOffline { video.attach(a) }   // ready on landing
        DispatchQueue.main.async { withAnimation(.easeOut(duration: 0.2)) { barsReady = true } }
    }

    private func finish() {
        var t = Transaction(); t.disablesAnimations = true
        // opened by RootView, or by a memory in a cover of its own
        withTransaction(t) { if app.viewer != nil { app.viewer = nil } else { dismiss() } }
    }

    // MARK: Layers

    /// Top bar, filmstrip and toolbar; Photos cross-fades them in while the photo is still flying out of its tile
    private func chromeLayer(_ a: Asset) -> some View {
        let open = stage.infoVisible && !beside && infoCard == nil
        return VStack(spacing: 0) {
            VStack(spacing: 8) {
                Group { if allOnTop(a) { wideBar(a) } else { topBar(a) } }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barTop = $0.minY; barHeight = $0.height }
                pills(a)
            }
            .opacity(chrome && !video.scrubbing && !open ? 1 : 0)
            .allowsHitTesting(chrome && !open && !video.scrubbing)
            Spacer(minLength: 0)
            if a.isVideo, !video.unplayable {
                VideoControls(video: video, captions: captions).id(a.id).padding(.bottom, 20)
                    .opacity(open ? 0 : 1).allowsHitTesting(!open)
            }
            VStack(spacing: 0) {
                if assets.count > 1 || a.isVideo {
                    // Photos: 30 pt high, 19 pt above the toolbar; without one 28 pt above the edge of the screen
                    ScrubberStrip(assets: assets, selection: $selection) { on in
                        stripScrubbing = on
                        if !on { settled(selection) }
                    }
                    .frame(height: 30).padding(.bottom, allOnTop(a) ? BarSize.below : 19)
                    .opacity(open ? 0 : 1).allowsHitTesting(!open)
                }
                Group { if allOnTop(a) { Color.clear.frame(height: 0) } else { bottomBar(a) } }
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { toolbarHeight = $0 }
            }
            .opacity(video.scrubbing ? 0 : 1)
            .allowsHitTesting(!video.scrubbing)
        }
        .animation(.easeInOut(duration: 0.18), value: video.scrubbing)
        // one short fade when the info starts to move – glass that changes with every point of the finger stutters
        .animation(.easeOut(duration: 0.18), value: open)
        .padding(.trailing, beside && stage.infoOpen ? InfoGeometry.column(screen) : 0)   // over the photo, not over its info
        .animation(.smooth(duration: 0.32), value: stage.infoOpen)
        .ignoresSafeArea(.keyboard)   // the caption field in the info must not lift the toolbar
        .transition(.opacity)
    }

    /// What is being said, above the playback bar; it stays when the bars are gone.
    private func captionLayer(_ a: Asset) -> some View {
        let bars = showsBars && !stage.infoVisible
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            if let s = captions.text(at: video.slowMo.map { $0.source(video.time) } ?? video.time, of: a.id) {
                Text(verbatim: s).font(.system(size: 18, weight: .medium)).foregroundStyle(.white).multilineTextAlignment(.center)
                    .padding(.horizontal, 10).padding(.vertical, 5)
                    .background(.black.opacity(0.65), in: .rect(cornerRadius: 8))
                    .accessibilityIdentifier("video.caption")
            }
        }
        .padding(.horizontal, 28)
        .padding(.bottom, bars ? max(76, safe.bottom + toolbarHeight) + 49 + VideoControls.height + 32 - safe.bottom : 28)
        .frame(maxWidth: .infinity)
        .opacity(stage.infoVisible || stage.dragging || stage.closing ? 0 : 1)
        .animation(.easeInOut(duration: 0.18), value: bars)
        .allowsHitTesting(false)
    }

    /// Second row of the top bar: LIVE on the left, spatial scene on the right
    @ViewBuilder private func pills(_ a: Asset) -> some View {
        let live = a.isLivePhoto && a.isImage, offered = spatial.offeredID == a.id
        if live || offered {
            HStack(spacing: 0) {
                if live { liveMenu(a).padding(.leading, 18) }
                Spacer(minLength: 0)
                if offered { SpatialPill(state: spatial) { toggleSpatial() }.padding(.trailing, 16).transition(.opacity) }
            }
        }
    }
    private func toggleSpatial() {
        Haptics.soft()
        spatial.on.toggle()
    }

    @ViewBuilder private func editorLayer(_ a: Asset) -> some View {
        Group {
            if a.isVideo { VideoTrimView(asset: a) { result in replace(a, with: result) } }
            else { EditorView(asset: a) { result in replace(a, with: result) } }
        }
        .environment(\.editorHome, EditorHome(rect: { [screen] in screen.width > 0 ? fit(a).frame(ratio: $0) : nil },
                                              leaving: { withAnimation(.easeInOut(duration: 0.25)) { editorLeaves = true } },
                                              left: { editing = nil; editorLeaves = false }))
        .transition(.identity)
        .zIndex(3)
    }

    // MARK: Geometry

    private func ratio(_ a: Asset) -> CGFloat {
        if video.id == a.id, let r = video.presentationRatio { return r }
        return ViewerRatio.of(a)
    }

    private func fit(_ a: Asset) -> ViewerFit {
        guard chrome, screen.height > screen.width, !allOnTop(a) else {
            return ViewerFit(screen: screen, top: 0, bottom: screen.height)
        }
        // Reserve the extra rows per page, so the next video is already fitted during a swipe.
        let live: CGFloat = a.isLivePhoto && a.isImage ? 42 : 0  // 8 spacing + 34 Live menu
        let playback: CGFloat = a.isVideo && !(video.id == a.id && video.unplayable) ? VideoControls.height + 20 : 0
        // The bars lay out in the safe area. Use their heights, not a window position
        // captured during presentation, to reserve space inside the full page.
        let top = max(safe.top, safeTop) + barHeight
        let actions = max(76, safe.bottom + toolbarHeight)
        let strip: CGFloat = assets.count > 1 || a.isVideo ? 49 : 0
        return ViewerFit(screen: screen, top: top + live, bottom: screen.height - actions - strip - playback,
                         videoToolbarInset: a.isVideo ? actions : nil)
    }

    /// Foto steht (nicht nur vorbeigewischt): merken, Video starten (wie Apple sofort), sonst anhalten.
    private func settled(_ id: String) {
        guard !id.isEmpty, stage.landed, !stage.closing else { return }
        let first = settledID != id || video.id != id   // not again after a pull or a page turn that went back
        if settledID != id { settledID = id }
        // the grid behind scrolls to this tile; once per rested photo, not for every one that passes by
        if app.viewer != nil, app.zoomID != id { app.zoomID = id }
        RecentStore.add(id, to: .recentlyViewed)
        withAnimation(.easeOut(duration: 0.2)) { spatial.offer(assets.first { $0.id == id }) }
        if let a = assets.first(where: { $0.id == id }), a.isVideo, !Connectivity.shared.serverOffline {
            if first { video.attach(a); if app.autoplay { video.play() }; captions.follow(id) }
        } else { video.stop() }
    }

    /// Photos edits in place: the bars fade out and the photo moves into the editor.
    private func openEditor(_ a: Asset) {
        // shared-album photos can't be edited in place (Save to Library first)
        guard !PhotoIndex.shared.isShared(a.id) else { app.toast(String(localized: "Save to Library to edit this photo")); return }
        if a.isVideo { video.pause() }
        if stage.infoVisible { stage.setInfo(false) }
        editorLeaves = false
        withAnimation(.easeInOut(duration: 0.2)) { editing = a }
    }

    // MARK: Bars

    private func topBar(_ a: Asset) -> some View {
        HStack(spacing: 6) {
            Button { stage.close() } label: {
                Image(systemName: "chevron.left").font(BarSize.topSymbol)
                    .foregroundStyle(.white).frame(width: BarSize.inTop, height: BarSize.inTop).contentShape(.rect)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
            .accessibilityLabel(String(localized: "Back")).accessibilityIdentifier("viewer.back")
            Spacer(minLength: 0)
            title(a)
            Spacer(minLength: 0)
            if a.isVideo, video.routesAvailable {
                AirPlayButton().frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }
            if !a.isLocalOnly {
                moreMenu(a, CGSize(width: BarSize.inTop, height: BarSize.inTop))
                    .buttonStyle(.glass).buttonBorderShape(.circle)
            }
        }
        .padding(.horizontal, 16 - BarSize.slack)
    }

    private func moreMenu(_ a: Asset, _ size: CGSize) -> some View {
        Menu {
            AssetMenu(assets: [a], style: .viewer, present: { sheet = $0 }, onDelete: { removeLocal(a) }, extra: AnyView(moreFor(a)))
        } label: {
            Image(systemName: "ellipsis").font(BarSize.symbol)
                .foregroundStyle(.white).frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .accessibilityLabel(String(localized: "More"))
        .accessibilityIdentifier("viewer.more")
    }

    /// Place or day, and the time
    private func title(_ a: Asset) -> some View {
        VStack(spacing: 1) {
            if let city = a.city, !city.isEmpty {
                Text(city).font(.system(size: 17, weight: .semibold))
                    .minimumScaleFactor(0.8)
                Text(Fmt.relativeDay(a.date, fallback: Fmt.dayMonthYear) + "  " + Fmt.time.string(from: a.date))
                    .font(.system(size: 13)).minimumScaleFactor(0.8)
            } else {
                ViewThatFits(in: .horizontal) {
                    Text(Fmt.relativeDay(a.date))
                    Text(Fmt.relativeDay(a.date, fallback: Fmt.dayMonthYear)).minimumScaleFactor(0.8)
                }
                .font(.system(size: 17, weight: .semibold))
                Text(Fmt.time.string(from: a.date)).font(.system(size: 13))
            }
        }
        .lineLimit(1)
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(minWidth: a.isVideo && video.routesAvailable ? nil : 160, minHeight: 44)
        .glassEffect(.regular, in: .capsule)
    }

    /// Photos on iPad: Back, Share and Favorite at the left, Edit, Info, Delete and More at the right
    private func wideBar(_ a: Asset) -> some View {
        let size = CGSize(width: 54, height: BarSize.top)
        return ZStack {
            title(a)
            HStack(spacing: 12) {
                HStack(spacing: 0) {
                    Button { stage.close() } label: { Image(systemName: "chevron.left").frame(width: size.width, height: size.height).contentShape(.rect) }
                        .accessibilityLabel(String(localized: "Back")).accessibilityIdentifier("viewer.back")
                    ShareButton(ids: [a.id], options: { sheet = .shareOptions([a.id]) }) {
                        Image(systemName: "square.and.arrow.up").frame(width: size.width, height: size.height).contentShape(.rect)
                    }
                    .accessibilityLabel(String(localized: "Teilen")).accessibilityIdentifier("viewer.share")
                    favoriteButton(a, size)
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer(minLength: 0)
                if a.isVideo, video.routesAvailable {
                    AirPlayButton().frame(width: BarSize.top, height: BarSize.top).glassEffect(.regular.interactive(), in: .circle)
                }
                HStack(spacing: 0) {
                    editButton(a, size)
                    infoButton(a, size)
                    trashButton(a, size)
                    moreMenu(a, size)
                }
                .glassEffect(.regular.interactive(), in: .capsule)
            }
        }
        .font(BarSize.topSymbol)
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 10)
    }

    @ViewBuilder private func moreFor(_ a: Asset) -> some View {
        if a.isVideo {
            Button("Save Frame as Photo", systemImage: "photo.badge.plus") {
                let t = video.time
                Task { await AssetActions.saveVideoFrame(a, at: t, app: app, timeline: timeline) }
            }
            // for problem reports: what was asked for, answers, codec, times
            Button("Copy Video Diagnostics", systemImage: "stethoscope") {
                Task {
                    UIPasteboard.general.string = await video.diagnostics(a)
                    app.toast(String(localized: "Diagnose kopiert"))
                }
            }
        }
        if a.isLivePhoto && a.isImage {
            Button("Save as Video", systemImage: "video.badge.plus") {
                Task { await AssetActions.saveLiveAsVideo(a, app: app, timeline: timeline) }
            }
        }
    }

    /// „LIVE ⌄“ oben links wie bei Apple: Effekt wählen.
    private func liveMenu(_ a: Asset) -> some View {
        let mode = liveModes[a.id] ?? LiveMode.get(a.id)
        return Menu {
            Picker(String(localized: "Effekt"), selection: Binding(get: { mode }, set: { m in liveModes[a.id] = m; LiveMode.set(m, for: a.id) })) {
                ForEach(LiveMode.allCases) { m in Label(m.title, systemImage: m.icon).tag(m) }
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: mode.icon).font(.system(size: 13, weight: .semibold))
                Text(mode == .live ? "LIVE" : mode.title.uppercased()).font(.system(size: 12, weight: .bold))
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .bold))
            }
            .foregroundStyle(.white)
            .lineLimit(1)
        }
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
        .padding(.top, 4)
    }

    @ViewBuilder private func bottomBar(_ a: Asset) -> some View {
        if a.isLocalOnly { localBar(a) } else if a.trashedAt != nil { trashBar(a) }
        else if PhotoIndex.shared.isShared(a.id) { sharedBar(a) } else { normalBar(a) }
    }

    private func shareButton(_ a: Asset) -> some View {
        ShareButton(ids: [a.id], options: { sheet = .shareOptions([a.id]) }) {
            Image(systemName: "square.and.arrow.up").frame(width: BarSize.inBottom, height: BarSize.inBottom).contentShape(.rect)
        }
        .buttonStyle(.glass).buttonBorderShape(.circle)
        .accessibilityLabel(String(localized: "Teilen"))
        .accessibilityIdentifier("viewer.share")
    }

    /// iCloud Shared Album: view only – share, info and "Save to Library" (no favorite, edit or delete:
    /// PhotoKit can't change other people's shared photos).
    private func sharedBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                shareButton(a)
                Spacer()
                Button { stage.setInfo(!stage.infoOpen) } label: {
                    Image(systemName: stage.infoOpen ? "info.circle.fill" : "info.circle").frame(width: BarSize.inBottom, height: BarSize.inBottom)
                }
                .buttonStyle(.glass).buttonBorderShape(.capsule)
                .accessibilityLabel(String(localized: "Info"))
                Spacer()
                Button { Task { await SharedItems.save([a.id], app: app) } } label: {
                    Image(systemName: "square.and.arrow.down").frame(width: BarSize.inBottom, height: BarSize.inBottom).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(String(localized: "Save to Library"))
            }
            .font(BarSize.symbol)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, BarSize.side - BarSize.slack)
        .padding(.bottom, BarSize.below)
    }

    /// Noch nicht gesichert: Bearbeiten, Favorit usw. gehen erst, wenn das Foto auf dem Server ist
    private func localBar(_ a: Asset) -> some View {
        HStack(spacing: 8) {
            if case .uploading(let p) = LocalPending.shared.badges[a.id] {
                LoadingIndicator(value: p, diameter: 22)
                Text(String(localized: "Wird gesichert …"))
            } else if LocalPending.shared.badges[a.id] == .processing {
                Image(systemName: "checkmark.icloud")
                Text(String(localized: "Gesichert, wird verarbeitet …"))
            } else {
                Image(systemName: "icloud.slash")
                Text(String(localized: "Noch nicht gesichert"))
            }
        }
        .font(.system(size: 15, weight: .medium)).foregroundStyle(.white)
        .lineLimit(1).minimumScaleFactor(0.8)
        .padding(.horizontal, 18).frame(minHeight: BarSize.bottom)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 6)
    }

    /// In „Zuletzt gelöscht“ wie bei Apple: Löschen · verbleibende Tage · Wiederherstellen.
    private func trashBar(_ a: Asset) -> some View {
        let delete = Button(String(localized: "Löschen")) { sheet = .confirmDeleteForever([a]) { removeLocal(a) } }
            .foregroundStyle(.red)
        let restore = Button(String(localized: "Wiederherstellen")) {
            AssetActions.restore([a.id], app: app, timeline: timeline); removeLocal(a)
        }
        let days = Text(TrashDays.text(a)).font(.footnote).foregroundStyle(.secondary)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                delete
                Spacer(minLength: 0)
                days
                Spacer(minLength: 0)
                restore
            }
            VStack(spacing: 8) {
                days
                HStack { delete; Spacer(minLength: 0); restore }
            }
            VStack(spacing: 8) { days; restore; delete }
        }
        .font(.body.weight(.semibold))
        .foregroundStyle(.white)
        .lineLimit(1)
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private func normalBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                shareButton(a)
                Spacer()
                // 54 pt from symbol to symbol, as in Photos
                HStack(spacing: 0) {
                    favoriteButton(a, CGSize(width: 54, height: BarSize.bottom))
                    infoButton(a, CGSize(width: 54, height: BarSize.bottom))
                    editButton(a, CGSize(width: 54, height: BarSize.bottom))
                }
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer()
                trashButton(a, CGSize(width: BarSize.inBottom, height: BarSize.inBottom))
                    .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
            }
            .font(BarSize.symbol)
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        // Photos: 48 pt controls 28 pt from the sides and from the screen's bottom edge
        .padding(.horizontal, BarSize.side - BarSize.slack)
        .padding(.bottom, BarSize.below)
    }

    private func favoriteButton(_ a: Asset, _ size: CGSize) -> some View {
        Button { toggleFavorite(a) } label: {
            Image(systemName: a.isFavorite ? "heart.fill" : "heart").frame(width: size.width, height: size.height).contentShape(.rect)
        }
    }

    private func infoButton(_ a: Asset, _ size: CGSize) -> some View {
        Button { stage.setInfo(!stage.infoOpen) } label: {
            // wie Apple: Sterne am „i“, wenn sich etwas im Foto nachschlagen lässt; gefüllt, solange die Info offen ist
            Image(systemName: stage.infoOpen ? "info.circle.fill" : "info.circle")
                .overlay(alignment: .topTrailing) {
                    if analysis.hasLookUp(a.id) {
                        Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).offset(x: 5, y: -4)
                    }
                }
                .frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .accessibilityLabel(analysis.hasLookUp(a.id) ? String(localized: "Info, Nachschlagen verfügbar") : String(localized: "Info"))
    }

    private func editButton(_ a: Asset, _ size: CGSize) -> some View {
        Button { openEditor(a) } label: {
            Image(systemName: "slider.horizontal.3").frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .accessibilityLabel(String(localized: "Bearbeiten"))
        .accessibilityIdentifier("viewer.edit")
    }

    private func trashButton(_ a: Asset, _ size: CGSize) -> some View {
        // on the iPhone iOS asks itself before deleting; items only in Drime get the popover from the button
        Button(role: .destructive) {
            if MediaSource.shared.item(a.id)?.isLocal == true { trash(a) } else { confirmTrash = true }
        } label: {
            Image(systemName: "trash").foregroundStyle(.white).frame(width: size.width, height: size.height).contentShape(.rect)
        }
        .confirmationDialog("", isPresented: $confirmTrash, titleVisibility: .hidden) {
            Button(a.isVideo ? String(localized: "Delete Video") : String(localized: "Delete Photo"), role: .destructive) { Haptics.medium(); trash(a) }
        } message: {
            Text(a.isVideo ? String(localized: "This video will be moved to the Drime trash.")
                           : String(localized: "This photo will be moved to the Drime trash."))
        }
    }

    private func toggleFavorite(_ a: Asset) {
        guard !PhotoIndex.shared.isShared(a.id) else { return }
        guard let i = assets.firstIndex(of: a) else { return }
        Haptics.light()
        var b = a; b.isFavorite.toggle()
        assets[i] = b; timeline.update(b)
        Task { try? await ImmichClient.shared.setFavorite(a.id, b.isFavorite) }
    }

    /// Nach dem Bearbeiten: gleiche ID (Server-Zuschnitt) oder neue bearbeitete Fassung.
    private func replace(_ old: Asset, with new: Asset) {
        guard let i = assets.firstIndex(where: { $0.id == old.id }) else { return }
        OriginalImages.shared.forget(new.id)
        revisions[new.id, default: 0] += 1
        assets[i] = new
        selection = new.id
        // what was found in the picture as it was, and the player with the video as it was
        analysis.forget(new.id); captions.forget(new.id)
        if new.isVideo, video.id == new.id { video.stop(); video.attach(new); captions.follow(new.id) }
        Task { await timeline.reload() }
    }

    /// Removed from the screen only once it is really deleted ("Don't Allow" in iOS' prompt keeps it).
    private func trash(_ a: Asset) {
        AssetActions.delete([a.id], app: app, timeline: timeline) { removeLocal(a) }
    }

    /// Nach Löschen/Ausblenden zum nächsten Objekt springen.
    private func removeLocal(_ a: Asset) {
        guard let i = assets.firstIndex(where: { $0.id == a.id }) else { return }
        assets.remove(at: i)
        if assets.isEmpty { stage.fadeOut(); return }
        selection = assets[min(i, assets.count - 1)].id
    }
}

private struct Page: View {
    let asset: Asset
    let isCurrent: Bool
    @Binding var chrome: Bool
    let video: VideoState
    let fit: ViewerFit
    let live: LiveMode
    let analysis: PhotoAnalysis
    let spatial: SpatialState
    var onPinchClose: () -> Void = {}

    var body: some View {
        Group {
            if asset.isVideo {
                VideoPage(asset: asset, video: video, chrome: $chrome, fit: fit, isCurrent: isCurrent, onPinchClose: onPinchClose)
            } else {
                ZoomableImage(asset: asset, chrome: $chrome, fit: fit, live: isCurrent ? live : .live,
                              analysis: isCurrent ? analysis : nil, spatial: spatial, onPinchClose: onPinchClose)
            }
        }
        // the bars come and go: the photo glides between its two places
        .animation(.easeInOut(duration: 0.2), value: chrome)
    }
}

/// The photo's real aspect ratio (width / height): the loaded picture's own when there is one – a Drime item's
/// catalog ratio can be a placeholder (1) until its preview was made, and a squished or cropped photo follows from
/// a wrong ratio. Previews and originals are read with their orientation applied, so the ratio is the displayed one.
@MainActor
enum ViewerRatio {
    static func of(_ a: Asset) -> CGFloat {
        if let img = OriginalImages.shared.cached(a.id) ?? ImageCache.shared.get("\(a.id)-preview"),
           let r = of(img) { return r }
        // a placeholder ratio: the tile's picture knows better
        if a.ratio == 1, let r = of(ImageCache.shared.get("\(a.id)-thumbnail")) { return r }
        return max(0.05, CGFloat(a.ratio))
    }
    static func of(_ img: UIImage?) -> CGFloat? {
        guard let img, img.size.width > 0, img.size.height > 0 else { return nil }
        return max(0.05, img.size.width / img.size.height)
    }
}

/// The viewer's picture below the original: the preview (≤ 1600 px; for items only in Drime the stored or
/// derived preview – never the original, see `OriginalImages`), shown whole (aspect fit, never squished).
/// Until it is there the small thumbnail or the blurred placeholder fills in. Reports the preview to the page,
/// which takes its aspect ratio.
private struct ViewerStill: View {
    let id: String
    @Binding var image: UIImage?
    @State private var low: UIImage?
    @State private var reload = 0

    var body: some View {
        let shown = image ?? ImageCache.shared.get("\(id)-preview")
        ZStack {
            if let shown {
                Image(uiImage: shown).resizable().scaledToFit()
                    .transition(.opacity)
            // at once from memory, so there is something to see in the very first frame
            } else if let low = low ?? ImageCache.shared.get("\(id)-thumbnail") {
                Image(uiImage: low).resizable().interpolation(.medium).scaledToFill()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onReceive(NotificationCenter.default.publisher(for: .thumbChanged)) { n in
            if n.object as? String == id { image = nil; reload += 1 }
        }
        .task(id: "\(id)#\(reload)") {
            let cache = ImageCache.shared
            if let hit = cache.get("\(id)-preview") { image = hit; return }
            if low == nil {
                if let t = cache.get("\(id)-thumbnail") { low = t }
                else if let t = await cache.loadStored(id, .thumbnail) { low = t } else { low = cache.placeholder(id) }
            }
            // no preview yet (Drime is still making it) → `.thumbChanged` reports when it is there
            if !cache.canLoad(id) { return }
            for attempt in 0..<2 {
                if let img = await cache.load(id, .preview) {
                    withAnimation(.easeOut(duration: 0.15)) { image = img }
                    return
                }
                if attempt == 0 { try? await Task.sleep(for: .seconds(3)) }
                if Task.isCancelled { return }
            }
        }
    }
}

/// Originale der zuletzt angesehenen Fotos (HDR, bis 4096 px) – wenige im Speicher, sie sind groß.
/// Only for photos on this iPhone (read from Photos): viewing and zooming never download an original from Drime –
/// items only in Drime show their preview. Originals are downloaded only to share, edit, export, copy or play.
@MainActor
final class OriginalImages {
    static let shared = OriginalImages()
    /// May the viewer show this photo's original? Only when it is in the iPhone's library.
    static func canLoad(_ id: String) -> Bool { MediaSource.shared.item(id)?.isLocal == true }
    /// After an edit (same ID, new pixels): forget the cached original so the viewer shows the new version
    func forget(_ id: String) {
        cache.removeAll { $0.0 == id }; depthData.removeAll { $0.0 == id }; running[id]?.cancel(); running[id] = nil
        SpatialScenes.shared.forget(id)
    }
    private var cache: [(String, UIImage)] = []
    /// schon geladenes Original (ohne Laden) – für den Rückflug in die Kachel
    func cached(_ id: String) -> UIImage? { cache.last { $0.0 == id }?.1 }
    private var running: [String: Task<UIImage?, Never>] = [:]
    /// Originaldaten von Fotos mit Tiefenkarte (für die räumliche Szene)
    private var depthData: [(String, Data)] = []
    func portraitData(_ id: String) -> Data? { depthData.first { $0.0 == id }?.1 }

    /// Up to 4096 px, ready to draw. `hdr`: with the photo's gain map, so its bright parts shine as in Photos.
    nonisolated static func decode(_ data: Data, hdr: Bool) -> UIImage? {
        if hdr, let bright = HDRPhoto.decode(data, maxPixels: 4096) { return UIImage(cgImage: bright) }
        var c = UIImageReader.Configuration()
        c.prefersHighDynamicRange = hdr
        c.preparesImagesForDisplay = true
        c.preferredThumbnailSize = CGSize(width: 4096, height: 4096)
        return UIImageReader(configuration: c).image(data: data)
    }

    func load(_ id: String) async -> UIImage? {
        if let hit = cache.first(where: { $0.0 == id })?.1 { return hit }
        guard Self.canLoad(id) else { return nil }
        let t = running[id] ?? Task {
            guard let url = ImmichClient.shared.originalURL(id), let data = try? await ImmichClient.shared.data(url) else { return nil }
            if await Task.detached(priority: .utility, operation: { DepthMaps(data: data) != nil }).value {
                depthData.removeAll { $0.0 == id }; depthData.append((id, data)); if depthData.count > 2 { depthData.removeFirst() }
            }
            return await Task.detached(priority: .userInitiated) { () -> UIImage? in
                #if targetEnvironment(simulator)
                Self.decode(data, hdr: false)               // der Simulator zeichnet HDR-Bilder schwarz
                #else
                Self.decode(data, hdr: true)
                #endif
            }.value
        }
        running[id] = t
        let img = await t.value
        running[id] = nil
        // two decoded originals at most (up to 4096 px with HDR: tens of MB each)
        if let img { cache.removeAll { $0.0 == id }; cache.append((id, img)); if cache.count > 2 { cache.removeFirst() } }
        return img
    }
}

/// Bild mit Pinch-Zoom, Doppeltipp und Verschieben.
private struct ZoomableImage: View {
    let asset: Asset
    @Binding var chrome: Bool
    let fit: ViewerFit
    var live: LiveMode = .live
    var analysis: PhotoAnalysis? = nil
    let spatial: SpatialState
    var onPinchClose: () -> Void = {}
    @State private var exposure: UIImage?
    @State private var scale: CGFloat = 1
    @State private var playLive = false
    /// the preview below (loaded by ViewerStill) and the original above it (photos on this iPhone only)
    @State private var preview: UIImage?
    @State private var full: UIImage?
    /// Shown in place of the photo while spatial scenes are on
    @State private var scene: SpatialScene?
    @State private var finger = SpatialFinger()
    @Environment(AppModel.self) private var app
    /// Apples „Vitality“: beim Hinwischen bewegt sich ein Live Photo einmal kurz (stumm), dann steht das Foto
    /// Der Clip wird vorher geladen (sonst ist das feste Zeitfenster beim Streamen oft vorbei, bevor ein Bild kommt).
    @State private var vitality: URL?
    @State private var vitalityShown = false

    var body: some View {
        // Zoom wie in Fotos über eine UIScrollView (GitHub #52): Pinch am Fingerpunkt, gezoomt frei schieben mit
        // Schwung und Abfedern am Rand, Doppeltipp zoomt an die getippte Stelle. Ungezoomt ist das Schieben aus,
        // damit Blättern (TabView) und Wischen zum Schließen wie bisher gehen.
        let ratio = shownRatio
        ZoomScroll(ratio: ratio, pixelWidth: full.map { $0.size.width * $0.scale } ?? 0, scale: $scale,
                   onHold: holds ? { held($0) } : nil, onPinchClose: onPinchClose, active: analysis != nil,
                   onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }) {
            layers.environment(app)
        }
        .restingFit(fit.transform(ratio: ratio), zoomed: scale > 1.01, chrome: $chrome)
        .overlay(alignment: .bottom) {
            // ohne Server: gespeicherte Vorschau statt Original (wie Apple bei „Speicher optimieren“)
            if Connectivity.shared.serverOffline && chrome && scale <= 1.01 && !OriginalImages.canLoad(asset.id) {
                OfflineBadge(text: String(localized: "Offline – Vorschau, Original nicht verfügbar")).padding(.bottom, 170)
            }
        }
        .task(id: live) {
            guard live == .longExposure, exposure == nil, let v = asset.livePhotoVideoId else { return }
            exposure = await LiveClip.longExposure(v)
        }
        .task(id: analysis != nil) {
            guard app.autoplay, analysis != nil, asset.isLivePhoto, live == .live, !vitalityShown, let v = asset.livePhotoVideoId else { return }
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let f = await LiveClip.file(v), !Task.isCancelled else { return }
            vitalityShown = true
            withAnimation(.easeIn(duration: 0.15)) { vitality = f }
            // falls das Ende-Signal ausbleibt
            try? await Task.sleep(for: .seconds(3))
            if vitality != nil { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }
        }
        .task(id: "\(analysis != nil)\(app.alwaysOriginal || scale > 1.01)") {
            // nur das gerade gezeigte Foto, kurz verzögert (beim schnellen Wischen nichts laden);
            // „Original immer anzeigen“ aus → erst beim Hineinzoomen (Immichs Vorschau ist ohne HDR)
            // only photos on this iPhone: an item only in Drime keeps its preview (no download for viewing)
            guard analysis != nil, full == nil, app.alwaysOriginal || scale > 1.01, OriginalImages.canLoad(asset.id) else { return }
            try? await Task.sleep(for: .milliseconds(scale > 1.01 ? 0 : 300))
            guard !Task.isCancelled, let img = await OriginalImages.shared.load(asset.id) else { return }
            withAnimation(.easeOut(duration: 0.2)) { full = img }
        }
        .task(id: wantsScene) { await showScene() }
    }

    private var wantsScene: Bool { spatial.on && analysis != nil && spatial.offeredID == asset.id }

    private func showScene() async {
        guard wantsScene else {
            if scene != nil { withAnimation(.easeOut(duration: 0.35)) { scene = nil } }
            return
        }
        spatial.working = true
        let made = await SpatialScenes.shared.scene(asset.id)
        guard !Task.isCancelled, wantsScene else { return }   // swiped on: the next page takes over
        spatial.working = false
        if let made { Haptics.light(); scene = made } else {
            withAnimation { spatial.on = false }
            app.toast(String(localized: "Räumliche Szene nicht möglich"))
        }
    }

    /// Aspect ratio the page fits: the loaded picture's own, else the catalog's
    private var shownRatio: CGFloat {
        ViewerRatio.of(full) ?? ViewerRatio.of(preview ?? ImageCache.shared.get("\(asset.id)-preview")) ?? max(0.05, CGFloat(asset.ratio))
    }

    /// Alle Ebenen eines Fotos in der Größe des eingepassten Bildes (Vorschau, Original, Live-Text, Live Photo)
    private var layers: some View {
        ZStack {
            ViewerStill(id: asset.id, image: $preview)
            // Original über der Vorschau: scharf beim Zoomen und mit HDR (Gain-Map) wie bei Apple
            if let full {
                Image(uiImage: full).resizable()
                    .allowedDynamicRange(.high)
                    .scaledToFit()
                    .transition(.opacity)
            }
            // (its view is only built once there is something to select in the photo)
            if let analysis, let found = analysis.analysis(asset.id), scene == nil, !playLive, live != .loop, live != .bounce {
                AnalysisOverlay(analysis: found, chrome: chrome, lookUp: analysis.lookUp)
            }
            if let v = asset.livePhotoVideoId {
                switch live {
                case .loop, .bounce:
                    LiveEffectPlayer(videoID: v, bounce: live == .bounce).id("\(v)\(live.rawValue)")
                case .longExposure:
                    if let exposure { Image(uiImage: exposure).resizable().scaledToFit() }
                    else { LoadingIndicator().tint(.white) }
                case .live:
                    if playLive { LoopingVideo(id: v) }
                    else if let f = vitality {
                        VitalityVideo(url: f) { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }.transition(.opacity)
                    }
                case .off: EmptyView()
                }
            }
            // its first frame is the photo itself, then the light runs over it and it gains depth; zoomed in, the
            // original takes over (the scene is only as sharp as the screen)
            if let scene {
                SpatialPhotoView(scene: scene, finger: finger, paused: scale > 1.01 || spatial.covered)
                    .id(ObjectIdentifier(scene))
                    .opacity(scale > 1.01 ? 0 : 1)
                    .animation(.easeInOut(duration: 0.2), value: scale > 1.01)
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            } else if wantsScene {
                SpatialShimmer().transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(.rect)
    }

    private var holds: Bool { scene != nil || asset.isLivePhoto && live == .live }

    /// Live Photo plays while it is held. (It used to start with the first touch – every swipe and tap on a Live Photo
    /// built a player and loaded its movie.)
    /// With a spatial scene on, the finger moves the scene instead.
    private func held(_ h: ZoomHold) {
        switch h {
        case .began where scene != nil: Haptics.soft(); finger.way = .zero
        case .began: if holds { Haptics.medium(); playLive = true }
        case .moved(let way): if finger.way != nil { finger.way = way }
        case .ended: finger.way = nil; playLive = false
        }
    }
}

private struct VideoPage: View {
    let asset: Asset
    let video: VideoState
    @Binding var chrome: Bool
    let fit: ViewerFit
    let isCurrent: Bool
    var onPinchClose: () -> Void = {}
    @Environment(AppModel.self) private var app
    @State private var scale: CGFloat = 1
    @State private var preview: UIImage?

    var body: some View {
        // Videos zoomen wie Fotos (GitHub #64): dieselbe Zoom-Ansicht, Hinweise bleiben ungezoomt obenauf
        let ratio = (video.id == asset.id ? video.presentationRatio : nil) ?? ViewerRatio.of(preview) ?? ViewerRatio.of(asset)
        ZoomScroll(ratio: ratio, scale: $scale, onPinchClose: onPinchClose, active: isCurrent,
                   onTap: { withAnimation(.easeInOut(duration: 0.2)) { chrome.toggle() } }) {
            ZStack {
                ViewerStill(id: asset.id, image: $preview)
                if video.id == asset.id, !video.unplayable, let p = video.player { PlayerSurface(player: p) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
        }
        .restingFit(fit.transform(ratio: ratio), zoomed: scale > 1.01, chrome: $chrome)
        .overlay {
            if video.id == asset.id, video.unplayable { UnplayableVideoNote() }
            else if video.id == asset.id, video.buffering { LoadingIndicator().tint(.white).allowsHitTesting(false).accessibilityIdentifier("video.buffering") }
            else if video.id != asset.id, Connectivity.shared.serverOffline {
                VStack(spacing: 10) {
                    Image(systemName: "play.slash.fill").font(.system(size: 40))
                    Text(String(localized: "Video braucht Verbindung zum Server")).font(.headline)
                }
                .foregroundStyle(.white).shadow(radius: 6)
            }
        }
        .onChange(of: Connectivity.shared.serverOffline) { _, off in
            if !off, video.id.isEmpty || video.id == asset.id { video.attach(asset); if app.autoplay { video.play() } }
        }
    }
}

private extension View {
    /// Keep the zoomed image full-size even when the user brings the controls back.
    /// Taps in the margins beside a fitted image still toggle the controls.
    func restingFit(_ fit: PageFit, zoomed: Bool, chrome: Binding<Bool>) -> some View {
        scaleEffect(zoomed ? 1 : fit.scale)
            .offset(zoomed ? .zero : fit.offset)
            .ignoresSafeArea()
            .animation(.easeInOut(duration: 0.2), value: zoomed)
            .background {
                Color.clear.contentShape(.rect).ignoresSafeArea().onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { chrome.wrappedValue.toggle() }
                }
            }
            .onChange(of: zoomed) { _, zoomed in
                if zoomed, chrome.wrappedValue { withAnimation(.easeInOut(duration: 0.2)) { chrome.wrappedValue = false } }
            }
    }
}

struct OfflineBadge: View {
    let text: String
    var body: some View {
        Label(text, systemImage: "wifi.slash")
            .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
            .padding(.horizontal, 14).padding(.vertical, 8)
            .glassEffect(.regular, in: .capsule)
    }
}

/// Statt schwarzem Bild: Video ist auf dem iPhone nicht abspielbar – und wie der Server-Admin es lösen kann.
private struct UnplayableVideoNote: View {
    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "play.slash.fill").font(.system(size: 40))
            Text(String(localized: "Dieses Video kann das iPhone nicht abspielen")).font(.headline)
            Text(String(localized: "Das Dateiformat wird von iOS nicht unterstützt (z. B. HEVC mit Kennung „hev1“, VP9 oder AV1). Abhilfe in Immich unter Verwaltung → Einstellungen → Video-Transkodierung: Echtzeit-Transkodierung einschalten oder solche Videos in H.264 umwandeln lassen."))
                .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.white.opacity(0.85))
        }
        .foregroundStyle(.white).shadow(radius: 6)
        .padding(24)
        .frame(maxWidth: 420)
        .background(.black.opacity(0.55), in: .rect(cornerRadius: 22))
        .padding(20)
    }
}

/// Live-Photo-Video stumm in Schleife (beim Gedrückthalten).
private struct LoopingVideo: UIViewRepresentable {
    let id: String
    var muted = false
    func makeUIView(context: Context) -> PlayerView {
        let v = PlayerView()
        let c = context.coordinator, muted = muted, id = id
        c.task = Task { @MainActor [weak v] in
            guard let av = await MediaSource.shared.playable(id), let v, !Task.isCancelled else { return }
            let p = AVQueuePlayer(); p.isMuted = muted
            c.looper = AVPlayerLooper(player: p, templateItem: AVPlayerItem(asset: av))
            v.layer0.player = p; v.layer0.videoGravity = .resizeAspect
            p.play()
        }
        return v
    }
    func updateUIView(_ uiView: PlayerView, context: Context) {}
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var looper: AVPlayerLooper?; var task: Task<Void, Never>?; deinit { task?.cancel() } }
    final class PlayerView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var layer0: AVPlayerLayer { layer as! AVPlayerLayer }
    }
}

/// Apples „Vitality“: einmal die Bewegung bis zum Foto-Zeitpunkt (Mitte des Live-Clips), stumm, dann `done`.
private struct VitalityVideo: UIViewRepresentable {
    let url: URL
    // @MainActor: der Beobachter läuft auf der Hauptwarteschlange; so gilt der Abschluss als sicher weitergebbar (Swift 6 / neues SDK)
    let done: @MainActor () -> Void
    func makeUIView(context: Context) -> LoopingVideo.PlayerView {
        let v = LoopingVideo.PlayerView()
        let item = AVPlayerItem(url: url)
        let p = AVPlayer(playerItem: item); p.isMuted = true
        v.layer0.player = p; v.layer0.videoGravity = .resizeAspect
        let c = context.coordinator, done = done
        c.player = p
        c.end = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { _ in
            MainActor.assumeIsolated { done() }
        }
        Task { @MainActor in
            let d = (try? await item.asset.load(.duration).seconds) ?? 0
            let mid = d > 0.5 ? d / 2 : max(d, 0.1)
            item.forwardPlaybackEndTime = CMTime(seconds: mid, preferredTimescale: 600)
            await p.seek(to: CMTime(seconds: max(0, mid - 1.3), preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            p.play()
        }
        return v
    }
    func updateUIView(_ uiView: LoopingVideo.PlayerView, context: Context) {}
    static func dismantleUIView(_ uiView: LoopingVideo.PlayerView, coordinator: Coord) {
        coordinator.player?.pause()
        if let e = coordinator.end { NotificationCenter.default.removeObserver(e) }
    }
    func makeCoordinator() -> Coord { Coord() }
    final class Coord { var player: AVPlayer?; var end: NSObjectProtocol? }
}

/// Geteiltes Album wie bei Apple: „Gefällt mir“ und Kommentare zum Foto (Immich-Aktivitäten).
private struct AlbumActivityView: View {
    let album: AlbumDTO
    let assetId: String
    @Environment(AppModel.self) private var app
    @State private var items: [ActivityDTO] = []
    @State private var draft = ""
    @State private var sending = false

    private var likes: [ActivityDTO] { items.filter { $0.type == "like" } }
    private var comments: [ActivityDTO] { items.filter { $0.type == "comment" } }
    private var myLike: ActivityDTO? { likes.first { $0.user.id == app.userID } }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("„\(album.albumName)“").font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                Spacer()
                Button { Task { await toggleLike() } } label: {
                    Label(likes.isEmpty ? String(localized: "Gefällt mir") : "\(likes.count)", systemImage: myLike == nil ? "hand.thumbsup" : "hand.thumbsup.fill")
                        .font(.system(size: 15, weight: .medium))
                }
                .accessibilityLabel(myLike == nil ? String(localized: "Gefällt mir") : String(localized: "Gefällt mir nicht mehr"))
            }
            ForEach(comments) { c in
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.user.name).font(.system(size: 13, weight: .semibold))
                    Text(c.comment ?? "").font(.system(size: 15))
                }
                .contextMenu {
                    if c.user.id == app.userID {
                        Button(String(localized: "Kommentar löschen"), systemImage: "trash", role: .destructive) { Task { await remove(c) } }
                    }
                }
            }
            HStack {
                TextField(String(localized: "Kommentar hinzufügen"), text: $draft, axis: .vertical).textFieldStyle(.roundedBorder)
                Button(String(localized: "Senden")) { Task { await send() } }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sending)
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color(white: 0.12)))
        .task { items = (try? await ImmichClient.shared.activities(album: album.id, asset: assetId)) ?? [] }
    }

    private func toggleLike() async {
        if let l = myLike {
            try? await ImmichClient.shared.deleteActivity(l.id); items.removeAll { $0.id == l.id }
        } else if let a = try? await ImmichClient.shared.addActivity(album: album.id, asset: assetId, comment: nil) {
            items.append(a)
        }
    }
    private func send() async {
        let t = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        sending = true; defer { sending = false }
        if let a = try? await ImmichClient.shared.addActivity(album: album.id, asset: assetId, comment: t) { items.append(a); draft = "" }
        else { app.toast(String(localized: "Kommentar nicht gesendet")) }
    }
    private func remove(_ c: ActivityDTO) async {
        try? await ImmichClient.shared.deleteActivity(c.id); items.removeAll { $0.id == c.id }
    }
}

/// Info wie in Fotos, inline unter dem Foto: Nachschlagen, Untertitel, eine Karte mit Datum, Dateiname, Kamera
/// und Größe, dann der Ort; danach Personen, Alben und Kommentare.
private struct InfoPanel: View {
    let asset: Asset
    /// The info is open or opening. Before that the panel is only laid out (date, caption), so the first swipe finds
    /// it ready; map, people, albums and sizes are loaded once it is up.
    let active: Bool
    /// nil = nichts zum Nachschlagen im Foto
    var lookUp: (() -> Void)? = nil
    /// Beside the photo: what the edges of the screen take of it (nil: below the photo)
    var edges: EdgeInsets? = nil
    /// On an iPad the info is a card with a title of its own
    var close: (() -> Void)? = nil
    /// The spring has come to rest: now the expensive cards
    @State private var full = false
    @Environment(AppModel.self) private var app
    @State private var dto: AssetDTO?
    @State private var nearby: [MapMarkerDTO] = []
    /// „Mit Bereinigen bearbeitet“: alle so bearbeiteten Fotos (für den Tipp auf den Hinweis)
    @State private var cleanedIDs: [String]?
    @State private var nearbyChecked = false
    @State private var albums: [AlbumDTO] = []
    @State private var sharedAlbums: Set<String> = []
    @State private var naming: PersonDTO?
    @State private var newName = ""
    @State private var caption = ""
    @State private var sheet: ActionSheet?
    /// album, person or a list of photos opened from the info (in a sheet – the info itself is only half a screen)
    @State private var route: CollectionRoute?
    @FocusState private var editingCaption: Bool
    /// Typed in, not saved yet
    @State private var captionOpen = false
    @State private var savedCaption: String?

    /// Photos' cards: #1C1C1E
    fileprivate static let card = Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let close {
                    HStack {
                        Text("Info").font(.system(size: 22, weight: .bold))
                        Spacer()
                        Button(role: .close, action: close) {
                            Image(systemName: "xmark").font(.system(size: 19, weight: .medium)).frame(width: 44, height: 36, alignment: .trailing).contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("info.close")
                    }
                }
                if let lookUp {
                    Button(action: lookUp) {
                        HStack(spacing: 12) {
                            Image(systemName: "sparkle.magnifyingglass").font(.system(size: 20)).foregroundStyle(.blue)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(localized: "Nachschlagen")).font(.system(size: 16, weight: .semibold))
                                Text(String(localized: "Pflanze, Tier, Sehenswürdigkeit oder Kunstwerk im Foto")).font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .padding(14)
                        .background(Self.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    }
                    .buttonStyle(.plain)
                }
                TextField(String(localized: "Untertitel hinzufügen"), text: $caption, axis: .vertical)
                    .font(.system(size: 17))
                    .focused($editingCaption)
                    .submitLabel(.done)
                    .disabled(PhotoIndex.shared.isShared(asset.id))   // shared albums are view-only
                    .onChange(of: editingCaption) { _, f in if f { captionOpen = true } else { saveCaption() } }
                    .onDisappear { if captionOpen { saveCaption() } }
                    // the app is left while typing: iOS may end it there
                    .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
                        if captionOpen { saveCaption(); captionOpen = true }
                    }
                    .padding(.horizontal, 14).padding(.vertical, 13)
                    .background(Self.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                metaCard
                if full {
                    StorageCard(asset: asset)
                    mapCard
                    peopleRow
                    albumsRow
                }
                ForEach(albums.filter { sharedAlbums.contains($0.id) }) { AlbumActivityView(album: $0, assetId: asset.id) }
            }
            .padding(.horizontal, 16).padding(.top, 16 + (edges?.top ?? 0)).padding(.trailing, edges?.trailing ?? 0)
            .padding(.bottom, edges.map { $0.bottom + 16 } ?? 120)   // room for the toolbar that stays over the info
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        .task(id: active) {
            guard active else { return }
            // the text can come while the panel is still moving; everything that lays out anew waits for its rest
            if dto == nil {
                let d = try? await ImmichClient.shared.asset(asset.id)
                dto = d
                if caption.isEmpty { caption = d?.exifInfo?.description ?? "" }
            }
            if !full {
                try? await Task.sleep(for: .milliseconds(380))
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.2)) { full = true }
            }
            await loadCleaned()
            albums = (try? await ImmichClient.shared.albums(containing: asset.id)) ?? []
            if !albums.isEmpty { sharedAlbums = await ImmichClient.shared.sharedAlbumIDs() }
        }
        .actionSheets($sheet)
        .sheet(isPresented: Binding(get: { route != nil }, set: { if !$0 { route = nil } })) {
            if let route {
                NavigationStack {
                    CollectionDetail(route: route, model: CollectionsModel())
                        .toolbar { ToolbarItem(placement: .topBarLeading) { Button(role: .close) { self.route = nil } } }
                        .navigationDestination(for: CollectionRoute.self) { r in CollectionDetail(route: r, model: CollectionsModel()) }
                }
                .preferredColorScheme(.dark)
            }
        }
        // naming with contact suggestions (the same prompt as on the person's page)
        .sheet(item: $naming) { p in
            PersonNamePrompt(title: String(localized: "Name hinzufügen"), text: "") { n, contact in
                if let contact { ContactLinks.set(contact.id, for: p.id) }
                var f: [String: String] = [:]
                if !n.isEmpty { f["name"] = n }
                if let b = contact?.birthDate { f["birthDate"] = b }
                let id = p.id, fields = f
                Task {
                    if !fields.isEmpty { try? await ImmichClient.shared.updatePerson(id, fields) }
                    dto = try? await ImmichClient.shared.asset(asset.id)
                }
            }
        }
    }

    /// Photos: weekday • date • time
    private var dateLine: String {
        [Fmt.weekday.string(from: asset.date), Fmt.dayMonthYear.string(from: asset.date), Fmt.time.string(from: asset.date)]
            .joined(separator: " • ")
    }

    /// One card like Photos: date with "Adjust" and file name, then camera (or "Screenshot") with the format,
    /// lens, megapixels • pixels • size, and the exposure values when there are any.
    private var metaCard: some View {
        let e = dto?.exifInfo
        let ext = ((dto?.originalFileName ?? "") as NSString).pathExtension.uppercased()
        let format = ["HEIC": "HEIF", "JPG": "JPEG", "JPEG": "JPEG", "PNG": "PNG", "MOV": "MOV", "MP4": "MP4", "DNG": "RAW"][ext] ?? ext
        let w = e?.exifImageWidth ?? 0, h = e?.exifImageHeight ?? 0
        let mp = Int((w * h / 1_000_000).rounded())
        let size = e?.fileSizeInByte.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? ""
        // its size stands in the storage card, which a photo of a shared album has not got
        let line = [mp > 0 ? "\(mp) MP" : nil, w > 0 ? "\(Int(w)) × \(Int(h))" : nil, PhotoIndex.shared.isShared(asset.id) ? size.nonEmpty : nil].compactMap { $0 }.joined(separator: " • ")
        let source = Provenance.source(dto?.originalFileName, make: e?.make)
        let screen = source.map(Provenance.isScreen) ?? false
        let camera = [e?.make, e?.model].compactMap { $0 }.joined(separator: " ").nonEmpty
        let hasExposure = e?.iso != nil || e?.focalLength != nil || e?.fNumber != nil || e?.exposureTime != nil
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(dateLine).font(.system(size: 15, weight: .semibold))
                    if !fileName.isEmpty { Text(fileName).font(.system(size: 15)).foregroundStyle(.secondary) }
                }
                Spacer()
                Button(String(localized: "Anpassen")) { sheet = .dateTime([asset]) }.font(.system(size: 15))
            }
            .padding(14)
            Divider().padding(.leading, 14)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(screen ? (source ?? "") : (camera ?? String(localized: "Unbekannte Kamera")))
                        .font(.system(size: 15, weight: .semibold))
                    Spacer()
                    // "HDR": the original is shown right now, with its full brightness
                    ForEach([OriginalImages.shared.cached(asset.id)?.isHighDynamicRange == true ? "HDR" : "", format].filter { !$0.isEmpty }, id: \.self) { f in
                        Text(verbatim: f).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color(white: 0.24)))
                    }
                    if screen { Image(systemName: "camera.viewfinder").font(.system(size: 15)).foregroundStyle(.secondary) }
                }
                .padding(.bottom, 4)
                Text(e?.lensModel ?? String(localized: "Keine Objektivinformationen")).font(.system(size: 15))
                    .foregroundStyle(e?.lensModel == nil ? .secondary : .primary)
                if !line.isEmpty { Text(line).font(.system(size: 15)).foregroundStyle(.secondary) }
                if let source, !screen {
                    Label(source, systemImage: "square.and.arrow.down").font(.system(size: 15)).foregroundStyle(.secondary)
                }
                if let ids = cleanedIDs {
                    Button { route = .assets(title: String(localized: "Mit Bereinigen bearbeitet"), ids: ids) } label: {
                        Label(String(localized: "Mit Bereinigen bearbeitet"), systemImage: "eraser")
                            .font(.system(size: 15)).foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(14)
            if hasExposure {
                Divider().padding(.leading, 14)
                HStack(spacing: 0) {
                    exif(e?.iso.map { "ISO \(Int($0))" })
                    exif(e?.focalLength.map { "\(Int($0)) mm" })
                    exif(nil)
                    exif(e?.fNumber.map { String(format: "ƒ%.1f", $0) })
                    exif(e?.exposureTime.map { "\($0) s" })
                }
                .padding(.vertical, 12)
            }
        }
        .background(Self.card)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    /// Personen auf dem Foto (wie Apple: Gesichter mit Namen, unbenannte mit „Name hinzufügen“).
    @ViewBuilder private var peopleRow: some View {
        let people = (dto?.people ?? []).filter { $0.isHidden != true }
        if !people.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(String(localized: "Personen")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack(spacing: 16) {
                        ForEach(people) { p in
                            if p.name.isEmpty {
                                Button { newName = ""; naming = p } label: { face(p, String(localized: "Name hinzufügen")) }.buttonStyle(.plain)
                            } else {
                                Button { route = .person(PersonRef(id: p.id, name: p.name)) } label: { face(p, p.name) }
                                    .buttonStyle(.plain)
                                    .contextMenu {
                                        // wie Fotos (REA: PXPhotoKitPersonMakeKeyPhotoActionPerformer)
                                        Button("Als Titelbild für \(p.name)", systemImage: "person.crop.square") {
                                            Task {
                                                do {
                                                    let api = ImmichClient.shared
                                                    func fetch() async -> Data? {
                                                        guard let base = api.personThumbURL(p.id) else { return nil }
                                                        // eigene Adresse je Abfrage, sonst antwortet der URL-Cache mit dem alten Bild
                                                        return try? await api.data(base.appending(queryItems: [URLQueryItem(name: "t", value: UUID().uuidString)]))
                                                    }
                                                    let before = await fetch()
                                                    try await api.updatePerson(p.id, ["featureFaceAssetId": asset.id])
                                                    app.toast(String(localized: "Titelbild festgelegt"))
                                                    // Server rechnet das Personenbild im Hintergrund neu – erst neu zeigen, wenn es da ist
                                                    for _ in 0..<20 {
                                                        try? await Task.sleep(for: .milliseconds(600))
                                                        if let now = await fetch(), now != before { break }
                                                    }
                                                    ImageCache.shared.bumpPerson(p.id)
                                                } catch { app.toast(String(localized: "Hat nicht geklappt")) }
                                            }
                                        }
                                        Button("Das ist nicht \(p.name)", systemImage: "person.crop.circle.badge.xmark") {
                                            Task {
                                                do {
                                                    try await ImmichClient.shared.notThisPerson(asset: asset.id, person: p.id)
                                                    app.toast(String(localized: "Aus „\(p.name)“ entfernt"))
                                                } catch { app.toast(String(localized: "Hat nicht geklappt")) }
                                                dto = try? await ImmichClient.shared.asset(asset.id)
                                            }
                                        }
                                    }
                            }
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func face(_ p: PersonDTO, _ title: String) -> some View {
        VStack(spacing: 6) {
            PersonThumb(id: p.id).frame(width: 60, height: 60).clipShape(Circle())
            Text(title).font(.system(size: 12, weight: .medium)).lineLimit(1).frame(width: 76)
                .foregroundStyle(p.name.isEmpty ? Color.blue : .primary)
        }
    }

    /// In welchen Alben das Foto liegt (Apple: „In Alben“).
    @ViewBuilder private var albumsRow: some View {
        if !albums.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Text(albums.count == 1 ? String(localized: "In Album") : String(localized: "In \(albums.count) Alben")).font(.system(size: 15, weight: .semibold)).foregroundStyle(.secondary)
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(albums) { al in
                            Button { route = .album(AlbumRef(id: al.id, name: al.albumName)) } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    Group { if let t = al.albumThumbnailAssetId { AssetThumb(id: t) } else { Color(white: 0.16) } }
                                        .frame(width: 86, height: 86).clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(al.albumName).font(.system(size: 12, weight: .medium)).lineLimit(1).frame(width: 86, alignment: .leading)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private var fileName: String { ((dto?.originalFileName ?? "") as NSString).deletingPathExtension }

    private func exif(_ v: String?) -> some View {
        Text(v ?? "–").font(.system(size: 13)).foregroundStyle(.secondary).frame(maxWidth: .infinity)
            .overlay(alignment: .trailing) { Rectangle().fill(Color(white: 0.3)).frame(width: 1, height: 16) }
    }

    /// War es eine Bereinigen-Bearbeitung? (gespeicherter Bearbeitungsstand mit Strichen) → Hinweis + Liste aller bereinigten Fotos
    private func loadCleaned() async {
        let api = ImmichClient.shared
        guard let meta = await api.metadata(asset.id, key: "fotos.edit"), let json = meta["state"] as? String,
              let st = try? JSONDecoder().decode(EditState.self, from: Data(json.utf8)), !st.cleanup.isEmpty else { return }
        var ids = [asset.id]
        if let t = (try? await api.tags())?.first(where: { $0.value == "Kategorie/Bereinigt" }),
           let found = try? await api.search(filter: ["tagIds": ["any": [t.id]]], size: 1000) {
            ids = Array(Set(ids + found.map(\.id)))
        }
        cleanedIDs = ids
    }

    /// Fotos im Umkreis von ~1 km (Immich-Kartenpunkte), ohne dieses Foto
    private func loadNearby(_ lat: Double, _ lon: Double) async {
        let all = (try? await ImmichClient.shared.mapMarkers()) ?? []
        let here = CLLocation(latitude: lat, longitude: lon)
        nearby = all.filter { $0.id != asset.id && here.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon)) < 1000 }
        nearbyChecked = true
        if nearby.isEmpty { app.toast(String(localized: "Keine anderen Fotos in der Nähe")) }
    }

    @ViewBuilder private var mapCard: some View {
        if let lat = dto?.exifInfo?.latitude, let lon = dto?.exifInfo?.longitude, !(lat == 0 && lon == 0) {
            VStack(spacing: 0) {
                Map(initialPosition: .region(MKCoordinateRegion(center: .init(latitude: lat, longitude: lon),
                                                                latitudinalMeters: 1500, longitudinalMeters: 1500)),
                    interactionModes: []) {
                    // „Fotos in der Nähe zeigen“: andere Fotos im Umkreis von ~1 km als kleine Vorschauen
                    ForEach(nearby.prefix(25)) { m in
                        Annotation("", coordinate: .init(latitude: m.lat, longitude: m.lon), anchor: .bottom) {
                            AssetThumb(id: m.id).frame(width: 30, height: 30)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.white, lineWidth: 2))
                        }
                    }
                    Annotation("", coordinate: .init(latitude: lat, longitude: lon), anchor: .bottom) {
                        AssetThumb(id: asset.id).frame(width: 48, height: 48)
                            .clipShape(RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white, lineWidth: 3))
                    }
                }
                .frame(height: 170)
                HStack {
                    Text([dto?.exifInfo?.city, dto?.exifInfo?.country].compactMap { $0 }.joined(separator: ", "))
                        .font(.system(size: 15)).foregroundStyle(.secondary)
                    Spacer()
                    Button(String(localized: "Anpassen")) { sheet = .location([asset]) }
                }
                .padding(14)
                if !nearby.isEmpty {
                    Button { route = .assets(title: String(localized: "In der Nähe"), ids: nearby.map(\.id)) } label: {
                        HStack {
                            Label(String(localized: "\(nearby.count) Fotos in der Nähe"), systemImage: "mappin.and.ellipse")
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(.tertiary)
                        }
                        .font(.system(size: 15)).padding(.horizontal, 14).padding(.bottom, 14)
                    }
                    .buttonStyle(.plain)
                } else if !nearbyChecked {
                    Button(String(localized: "Fotos in der Nähe zeigen")) { Task { await loadNearby(lat, lon) } }
                        .font(.system(size: 15)).padding(.horizontal, 14).padding(.bottom, 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .background(Self.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        } else {
            // Photos: a plain blue "Add a location…" under the card
            Button { sheet = .location([asset]) } label: {
                Label(String(localized: "Ort hinzufügen"), systemImage: "mappin.and.ellipse")
                    .font(.system(size: 15)).frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }
            .background(Self.card)
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private func saveCaption() {
        captionOpen = false
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        // against what was saved last, not what was there when the info opened: else going back to the first text is lost
        guard text != savedCaption ?? dto?.exifInfo?.description ?? "" else { return }
        savedCaption = text
        Task { try? await ImmichClient.shared.raw("assets/\(asset.id)", method: "PUT", body: ImmichClient.shared.json(["description": text])) }
    }
}

extension String { var nonEmpty: String? { isEmpty ? nil : self } }

/// Woher ein Foto stammt – aus dem Dateinamen, wie ihn Apps beim Speichern vergeben (Apple: „Gespeichert aus …“).
enum Provenance {
    /// Bildschirmfoto/-aufnahme statt gespeicherter Datei (Symbol)
    static func isScreen(_ s: String) -> Bool { s == String(localized: "Bildschirmfoto") || s == String(localized: "Bildschirmaufnahme") }
    static func source(_ fileName: String?, make: String?) -> String? {
        guard let n = fileName?.lowercased(), !n.isEmpty else { return nil }
        let app: String?
        if n.contains("-wa") || n.hasPrefix("whatsapp") { app = "WhatsApp" }
        else if n.hasPrefix("screenshot") || n.hasPrefix("bildschirmfoto") || n.hasPrefix("simulator screenshot") { return String(localized: "Bildschirmfoto") }
        else if CatalogRules.isScreenRecording(n) { return String(localized: "Bildschirmaufnahme") }
        else if n.hasPrefix("fb_img") || n.hasPrefix("fb_vid") { app = "Facebook" }
        else if n.hasPrefix("received_") { app = "Messenger" }
        else if n.hasPrefix("snapchat-") { app = "Snapchat" }
        else if n.hasPrefix("signal-") { app = "Signal" }
        else if n.hasPrefix("telegram") || (n.hasPrefix("photo_") && n.contains("_20")) { app = "Telegram" }
        else if n.contains("instagram") { app = "Instagram" }
        else if n.contains("tiktok") || n.hasPrefix("snaptik") || n.hasPrefix("ssstik") { app = "TikTok" }
        else if n.hasPrefix("threema") { app = "Threema" }
        else if make == nil, n.hasSuffix(".png"), n.hasPrefix("img_") { return String(localized: "Bildschirmfoto") }
        else { app = nil }
        return app.map { String(localized: "Gespeichert aus \($0)") }
    }
}

