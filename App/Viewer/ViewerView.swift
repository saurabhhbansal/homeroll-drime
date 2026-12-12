import SwiftUI
import AVKit
import MapKit

/// Render transform about the screen centre, leaving UIKit zoom and paging at full size.
struct PageFit: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
}

/// Use the same resting frame for the loaded media, the flight to/from the grid and the info transition.
private struct ViewerFit {
    let screen: CGSize
    let top: CGFloat
    let bottom: CGFloat

    func transform(ratio: CGFloat) -> PageFit {
        let height = min(screen.height, screen.width / ratio)
        let margin = (screen.height - height) / 2
        // Leave an ordinary photo exactly where it is if it already clears both bars.
        guard height > 0, bottom - top > 16, margin < top || margin < screen.height - bottom else { return PageFit() }
        let scale = min(1, (bottom - top - 16) / height)  // 8 pt clear of each bar
        return PageFit(scale: scale, offset: CGSize(width: 0, height: (top + bottom - screen.height) / 2))
    }

    func frame(ratio: CGFloat) -> CGRect {
        let fit = transform(ratio: ratio)
        let height = min(screen.height, screen.width / ratio) * fit.scale
        return CGRect(x: (screen.width - height * ratio) / 2, y: (screen.height - height) / 2 + fit.offset.height,
                      width: height * ratio, height: height)
    }
}

/// Closes the editor the viewer shows in place (Photos fades it in and out instead of a slide-up cover).
/// The editors call it like `dismiss()`.
struct EditorDismissAction {
    var action: () -> Void = {}
    func callAsFunction() { action() }
}
private struct EditorDismissKey: EnvironmentKey { static let defaultValue = EditorDismissAction() }
extension EnvironmentValues {
    var editorDismiss: EditorDismissAction {
        get { self[EditorDismissKey.self] }
        set { self[EditorDismissKey.self] = newValue }
    }
}

struct ViewerView: View {
    @State var assets: [Asset]
    let start: Int
    @State private var selection: String = ""
    @State private var chrome = true
    /// Info below the photo like Photos (swipe up or ⓘ): 0 closed … 1 open; follows the finger while swiping
    @State private var info: CGFloat = 0
    /// The info stays in the tree until it has slid all the way down
    @State private var infoMounted = false
    /// Current vertical pan: info (with the progress it started from) or close
    @State private var panMode: PanMode?
    @State private var confirmTrash = false
    @State private var editing: Asset?
    /// Edits keep the item's ID (saved into Photos) – a new revision rebuilds its page with the new pixels
    @State private var revisions: [String: Int] = [:]
    @State private var sheet: ActionSheet?
    @State private var video = VideoState()
    @State private var analysis = PhotoAnalysis()
    /// Live-Photo-Effekt je Foto (gemerkt, siehe LiveMode)
    @State private var liveModes: [String: LiveMode] = [:]
    /// Wischen durch die Vorschau-Leiste: Fotos wechseln im Takt, Video und Analyse erst beim Loslassen
    @State private var stripScrubbing = false
    /// Wischen nach unten zum Schließen: Versatz des Fotos (eigene Geste, siehe ViewerDismissGesture)
    @State private var drag: CGSize = .zero
    private var dragProgress: CGFloat { min(1, max(0, drag.height / 400)) }
    /// Eigener Rückflug in die Kachel (GitHub #63): Rahmen des fliegenden Fotos auf dem Bildschirm
    @State private var flyRect: CGRect?
    @State private var flyImage: UIImage?
    @State private var screen: CGSize = .zero
    @State private var safe = EdgeInsets()
    /// Top edge of the top bar = the safe area's top (measured; the proxy's insets are only the fallback)
    @State private var barTop: CGFloat = 0
    @State private var barBottom: CGFloat = 0
    @State private var stripTop: CGFloat = 0
    private var safeTop: CGFloat { barTop > 0 ? barTop : safe.top }
    /// Closing via back: the bars go at once (Photos: in one frame)
    @State private var closing = false
    /// Albums for "Add To" in the "…" menu (most recently changed first)
    @State private var albums: [AlbumDTO] = []
    /// Deckkraft des schwarzen Grunds (Hin- und Rückflug blenden ihn mit, Wischen zusätzlich über dragProgress)
    @State private var blackLevel: Double = 1
    /// Hinflug aus der Kachel startet, sobald die Bildschirmgröße bekannt ist
    @State private var flyInPending = false
    /// Deckkraft von Foto und Leisten (ohne Kachel: Ein-/Ausblenden statt Flug)
    @State private var shown: Double = 0
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app

    private enum PanMode: Equatable { case info(CGFloat), close }

    init(assets: [Asset], start: Int, from: CGRect? = nil) {
        _assets = State(initialValue: assets)
        self.start = start
        _selection = State(initialValue: assets.indices.contains(start) ? assets[start].id : "")
        // wie in Fotos: das Foto fliegt aus seiner Kachel, das Raster dahinter bleibt unverändert (GitHub #63)
        if let from, assets.indices.contains(start),
           let img = ImageCache.shared.get("\(assets[start].id)-preview") ?? ImageCache.shared.get("\(assets[start].id)-thumbnail") {
            _flyRect = State(initialValue: from)
            _flyImage = State(initialValue: img)
            _flyInPending = State(initialValue: true)
        }
        _blackLevel = State(initialValue: 0)
    }

    private var current: Asset? { assets.first { $0.id == selection } }
    /// Info exists for items in the library (not for unsaved or deleted ones)
    private func hasInfo(_ a: Asset) -> Bool { !a.isLocalOnly && a.trashedAt == nil }

    var body: some View {
        ZStack {
            Color.black.opacity(blackLevel * Double(max(0, 1 - dragProgress * 2.5))).ignoresSafeArea()   // Raster scheint schnell durch (#63)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                    screen = size
                    if flyInPending {
                        flyInPending = false
                        // one turn later: the bars have been measured, so the photo flies to its final place
                        DispatchQueue.main.async { flyIn() }
                    }
                    else if shown == 0 { withAnimation(.easeOut(duration: 0.22)) { shown = 1; blackLevel = 1 } }
                }
            TabView(selection: $selection) {
                ForEach(assets) { a in
                    let t = infoTransform(a)
                    Page(asset: a, isCurrent: a.id == selection, chrome: $chrome, video: video, fit: fit(a),
                         live: liveModes[a.id] ?? LiveMode.get(a.id), analysis: analysis, dragging: drag != .zero)
                        // info: full width, slid up above the info
                        .scaleEffect(t.scale)
                        .offset(t.offset)
                        // wie in Fotos: nur das aktuelle Foto folgt dem Finger und wird kleiner (GitHub #63)
                        .scaleEffect(a.id == selection ? CGFloat(1) - dragProgress * 0.3 : CGFloat(1))
                        .offset(a.id == selection ? drag : .zero)
                        .id("\(a.id)#\(revisions[a.id] ?? 0)")
                        .tag(a.id)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .ignoresSafeArea()
            .opacity(flyRect == nil ? shown : 0)
            .background(ViewerDismissGesture(changed: { panChanged($0) }, ended: { t, v in panEnded(t, v) },
                                             begin: { p, v in panMayBegin(p, v) }))

            if infoMounted || info > 0, let a = current {
                infoLayer(a)
            }

            if let r = flyRect, let img = flyImage {
                Image(uiImage: img).resizable().scaledToFill()
                    .frame(width: r.width, height: r.height)
                    .clipped()
                    .position(x: r.midX, y: r.midY)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            // Photos: the bars cross-fade in while the photo is still flying out of its tile
            if chrome || infoMounted || info > 0, drag == .zero, !closing, editing == nil, let a = current {
                chromeLayer(a)
            }

            // Edit in place like Photos: the bars fade out, the editor fades in (no slide-up cover)
            if let a = editing {
                editorLayer(a)
            }
        }
        .onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safe = $0 }
        .statusBarHidden(!chrome)
        .onChange(of: selection, initial: true) { _, id in
            app.zoomID = id   // beim Schließen zur gerade gezeigten Kachel zurückzoomen
            if stripScrubbing { video.stop(); return }
            settled(id)
        }
        // Während ein Video läuft, blenden sich die Leisten nach kurzer Zeit aus; angehalten kommen sie zurück
        .task(id: "\(video.playing)\(chrome)\(info == 0)") {
            if video.playing, chrome, info == 0 {
                try? await Task.sleep(for: .seconds(2.5))
                if video.playing, info == 0, !Task.isCancelled { withAnimation(.easeInOut(duration: 0.25)) { chrome = false } }
            }
        }
        .onChange(of: video.playing) { _, p in if !p { withAnimation(.easeInOut(duration: 0.2)) { chrome = true } } }
        .onDisappear { video.stop(); Orientation.set(.portrait) }
        // Quer drehen nur in der Einzelansicht selbst – Bearbeiten, Info und Teilen bleiben im Hochformat
        .onAppear { Orientation.set(.allButUpsideDown); ViewerZoom.zoomed = false }
        .onChange(of: editing != nil || info > 0 || sheet != nil, initial: true) { _, busy in
            Orientation.set(busy ? .portrait : .allButUpsideDown)
        }
        // Text/Objekte im Foto erkennen, sobald es gezeigt wird (VisionKit, auf dem iPhone)
        .task(id: "\(selection)\(stripScrubbing)") {
            analysis.lookUp = false
            if !stripScrubbing, let a = current { await analysis.analyze(a) }
        }
        .task {
            // after the opening flight: albums for "Add To" in the "…" menu
            try? await Task.sleep(for: .milliseconds(600))
            albums = AlbumSort.modified.apply((try? await ImmichClient.shared.albums()) ?? [])
        }
        .overlay(alignment: .top) { VStack { BusyBadge(); ToastBadge() } }
        .actionSheets($sheet)
    }

    // MARK: Layers

    /// Top bar, filmstrip and toolbar; Photos cross-fades them in while the photo is still flying out of its tile
    private func chromeLayer(_ a: Asset) -> some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                topBar(a)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barTop = $0.minY; barBottom = $0.maxY }
                if a.isLivePhoto && a.isImage { liveMenu(a).frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 18) }
            }
            .opacity(chrome ? Double(1 - info) : 0)
            .allowsHitTesting(chrome && info == 0)
            Spacer(minLength: 0)
            if a.isVideo, !video.unplayable {
                VideoControls(video: video).padding(.bottom, 8)
                    .opacity(Double(1 - info)).allowsHitTesting(info == 0)
            }
            VStack(spacing: 0) {
                if assets.count > 1 || a.isVideo {
                    // Photos: 30 pt high, 20 pt above the toolbar
                    ScrubberStrip(assets: assets, selection: $selection, video: video) { on in
                        stripScrubbing = on
                        if !on { settled(selection) }
                    }
                    .frame(height: 30).padding(.bottom, 20)
                    .opacity(Double(1 - info)).allowsHitTesting(info == 0)
                }
                bottomBar(a)
            }
            .onGeometryChange(for: CGFloat.self) { $0.frame(in: .global).minY } action: { stripTop = $0 }
        }
        .ignoresSafeArea(.keyboard)   // the caption field in the info must not lift the toolbar
        .transition(.opacity)
        .opacity(shown)
    }

    @ViewBuilder private func editorLayer(_ a: Asset) -> some View {
        Group {
            if a.isVideo { VideoTrimView(asset: a) { result in replace(a, with: result) } }
            else { EditorView(asset: a) { result in replace(a, with: result) } }
        }
        .environment(\.editorDismiss, EditorDismissAction { withAnimation(.easeInOut(duration: 0.25)) { editing = nil } })
        .transition(.opacity)
        .zIndex(3)
    }

    // MARK: Info (inline below the photo, like Photos)

    /// Where the photo and the info sit when the info is open: the photo full width, the info from about
    /// the middle of the screen; short photos sit centred above it, tall ones slide up behind the top edge.
    private func infoLayout(_ a: Asset) -> (photo: CGRect, panel: CGFloat) {
        let w = screen.width, h = screen.width / ratio(a)
        let panel = (screen.height * 0.5).rounded()
        let y: CGFloat = safeTop + h <= panel
            ? safeTop + (panel - safeTop - h) / 2
            : max(panel - h, min(safeTop, panel - h * 0.6))
        return (CGRect(x: 0, y: y, width: w, height: h), panel)
    }

    /// Top edge of the info on the screen right now (it rises with `info`)
    private func panelY(_ a: Asset) -> CGFloat {
        let p = infoLayout(a).panel
        return p + (1 - info) * (screen.height - p)
    }

    @ViewBuilder private func infoLayer(_ a: Asset) -> some View {
        let panel = infoLayout(a).panel
        // a tap on the photo closes the info (and keeps zoom/paging away while it is open)
        Color.clear.contentShape(.rect)
            .frame(height: max(0, panelY(a)))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
            .onTapGesture { setInfo(false) }
        InfoPanel(asset: a,
                  lookUp: analysis.hasLookUp(a.id) ? { setInfo(false); analysis.lookUp = true } : nil,
                  onPullDown: { setInfo(false) })
            .id(a.id)
            .frame(width: screen.width, height: max(0, screen.height - panel))
            .background(Color.black)
            .offset(y: (1 - info) * (screen.height - panel))
            .position(x: screen.width / 2, y: panel + (screen.height - panel) / 2)
            .ignoresSafeArea()
    }

    private func setInfo(_ open: Bool) {
        if open { infoMounted = true }
        // Photos: ≈ 300–350 ms up, ≈ 250 ms down, no overshoot
        withAnimation(.spring(duration: open ? 0.32 : 0.25, bounce: 0)) { info = open ? 1 : 0 } completion: {
            if info == 0 { infoMounted = false }
        }
    }

    /// Distance the finger travels for the whole way to the info
    private var infoTravel: CGFloat { max(200, screen.height * 0.38) }

    private func panMayBegin(_ p: CGPoint, _ v: CGPoint) -> Bool {
        guard editing == nil, flyRect == nil, !closing, abs(v.y) > abs(v.x) * 1.2, let a = current else { return false }
        // info open: only on the photo above it (the info scrolls itself)
        if info > 0.01 { return p.y < panelY(a) }
        // down closes; up opens the info (portrait, library items)
        return v.y > 0 || (hasInfo(a) && screen.height > screen.width)
    }

    private func panChanged(_ t: CGSize) {
        if panMode == nil {
            let canInfo = current.map(hasInfo) ?? false
            panMode = info > 0.01 || (t.height < 0 && canInfo) ? .info(info) : .close
        }
        switch panMode {
        case .info(let base)?:
            infoMounted = true
            info = min(1, max(0, base - t.height / infoTravel))
        default: drag = t
        }
    }

    private func panEnded(_ t: CGSize, _ v: CGPoint) {
        let mode = panMode
        panMode = nil
        switch mode {
        case .info(let base)?:
            let open: Bool
            if v.y < -300 { open = true }
            else if v.y > 300 { open = false }
            else { open = base > 0.5 ? info > 0.75 : info > 0.25 }
            setInfo(open)
        default:
            if t.height > 110 || (t.height > 40 && v.y > 900) { flyBack() }
            else { withAnimation(.spring(duration: 0.3)) { drag = .zero } }
        }
    }

    // MARK: Geometry

    private func ratio(_ a: Asset) -> CGFloat {
        if video.id == a.id, let r = video.presentationRatio { return r }
        return ViewerRatio.of(a)
    }

    private func fit(_ a: Asset) -> ViewerFit {
        guard chrome, editing == nil, screen.height > screen.width else {
            return ViewerFit(screen: screen, top: 0, bottom: screen.height)
        }
        // Reserve the extra rows per page, so the next video is already fitted during a swipe.
        let live: CGFloat = a.isLivePhoto && a.isImage ? 42 : 0  // 8 spacing + 34 Live menu
        let playback: CGFloat = a.isVideo && !(video.id == a.id && video.unplayable) ? 48 : 0
        let top = barBottom > 0 ? barBottom : safeTop + 44
        let bottom = stripTop > 0 ? stripTop : screen.height - safe.bottom - (assets.count > 1 || a.isVideo ? 92 : 42)
        return ViewerFit(screen: screen, top: top + live, bottom: bottom - playback)
    }

    private func baseRect(_ a: Asset) -> CGRect { fit(a).frame(ratio: ratio(a)) }

    /// Page transform from the resting place towards the info layout (by `info`)
    private func infoTransform(_ a: Asset) -> PageFit {
        guard info > 0, screen.width > 0 else { return PageFit() }
        let b = baseRect(a), i = infoLayout(a).photo
        guard b.width > 0 else { return PageFit() }
        let w = b.width + (i.width - b.width) * info
        let mid = CGPoint(x: b.midX + (i.midX - b.midX) * info, y: b.midY + (i.midY - b.midY) * info)
        let s = w / b.width
        let c = CGPoint(x: screen.width / 2, y: screen.height / 2)
        return PageFit(scale: s, offset: CGSize(width: mid.x - c.x - s * (b.midX - c.x), height: mid.y - c.y - s * (b.midY - c.y)))
    }

    /// Bildschirm-Rahmen des ruhenden Fotos, verkleinert/verschoben wie beim Wischen (Skalierung um die Bildschirmmitte).
    private func photoRect(_ a: Asset, scale k: CGFloat, offset: CGSize) -> CGRect {
        let b = baseRect(a)
        let c = CGPoint(x: screen.width / 2, y: screen.height / 2)
        let w = b.width * k, h = b.height * k
        let mid = CGPoint(x: c.x + (b.midX - c.x) * k + offset.width, y: c.y + (b.midY - c.y) * k + offset.height)
        return CGRect(x: mid.x - w / 2, y: mid.y - h / 2, width: w, height: h)
    }

    // MARK: Opening and closing

    /// Wie in Fotos: das Foto gleitet von der Fingerposition in seine Kachel, das Raster dahinter bleibt unverändert;
    /// die Kachel bleibt leer, bis es angekommen ist. Ohne bekannte Kachel (andere Raster) Apples Zoom-Übergang.
    /// Photos (back): the bars go in one frame, black fades in ≈ 100 ms, the photo flies back in ≈ 230 ms.
    private func flyBack() {
        guard flyRect == nil, info == 0, let target = app.zoomRect, let a = current, a.id == app.zoomID, !ViewerZoom.zoomed,
              screen.width > 0, screen.height > 0, screen.height > screen.width,
              let img = OriginalImages.shared.cached(a.id) ?? ImageCache.shared.get("\(a.id)-preview")
                ?? ImageCache.shared.get("\(a.id)-thumbnail") else { fadeOut(); return }
        closing = true
        flyImage = img
        flyRect = photoRect(a, scale: 1 - dragProgress * 0.3, offset: drag)
        video.stop()
        withAnimation(.easeOut(duration: 0.1)) { blackLevel = 0 }
        withAnimation(.spring(duration: 0.23, bounce: 0)) { flyRect = target } completion: {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { app.viewer = nil }
        }
    }

    /// Ohne bekannte Kachel: ausblenden, dann ohne System-Animation schließen.
    private func fadeOut() {
        video.stop()
        withAnimation(.easeIn(duration: 0.2)) { shown = 0; blackLevel = 0 } completion: {
            var t = Transaction(); t.disablesAnimations = true
            withTransaction(t) { app.viewer = nil }
        }
    }

    /// Hinflug: von der Kachel auf den Ruheplatz, ≈ 270 ms ohne Überschwingen; Schwarz in ≈ 170 ms, die Leisten
    /// blenden von Anfang an mit ein. Danach übernimmt die Seite.
    private func flyIn() {
        guard let a = current, screen.width > 0, screen.height > 0 else {
            flyRect = nil; flyImage = nil; blackLevel = 1; shown = 1; return
        }
        withAnimation(.easeOut(duration: 0.17)) { blackLevel = 1 }
        withAnimation(.easeOut(duration: 0.2)) { shown = 1 }
        withAnimation(.spring(duration: 0.27, bounce: 0)) { flyRect = photoRect(a, scale: 1, offset: .zero) } completion: {
            flyRect = nil; flyImage = nil
        }
    }

    /// Foto steht (nicht nur vorbeigewischt): merken, Video starten (wie Apple sofort), sonst anhalten.
    private func settled(_ id: String) {
        guard !id.isEmpty else { return }
        RecentStore.add(id, to: .recentlyViewed)
        if let a = current, a.isVideo, !Connectivity.shared.serverOffline { video.attach(a); video.play() } else { video.stop() }
    }

    /// Photos edits in place: the bars fade out and the editor fades in over the photo.
    private func openEditor(_ a: Asset) {
        // shared-album photos can't be edited in place (Save to Library first)
        guard !PhotoIndex.shared.isShared(a.id) else { app.toast(String(localized: "Save to Library to edit this photo")); return }
        if a.isVideo { video.pause() }
        infoMounted = false
        withAnimation(.easeInOut(duration: 0.3)) { editing = a; info = 0 }
    }

    // MARK: Bars

    private func topBar(_ a: Asset) -> some View {
        HStack {
            Button { flyBack() } label: {
                Image(systemName: "chevron.left").font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 32, height: 32).contentShape(.rect)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
            Spacer()
            VStack(spacing: 1) {
                Text(Fmt.relativeDay(a.date)).font(.system(size: 17, weight: .semibold))
                Text(Fmt.time.string(from: a.date) + (a.city.map { " · \($0)" } ?? ""))
                    .font(.system(size: 13)).opacity(0.8)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16).frame(minWidth: 160, minHeight: 44)
            .glassEffect(.regular, in: .capsule)
            Spacer()
            if a.isVideo {
                Button { video.muted.toggle() } label: {
                    Image(systemName: video.muted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                        .font(.system(size: 16, weight: .semibold)).foregroundStyle(.white).frame(width: 32, height: 32).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
                .accessibilityLabel(video.muted ? String(localized: "Ton an") : String(localized: "Ton aus"))
                AirPlayButton().frame(width: 44, height: 44).glassEffect(.regular.interactive(), in: .circle)
            }
            if !a.isLocalOnly {
            Menu {
                AssetMenu(assets: [a], style: .viewer, present: { sheet = $0 }, onDelete: { removeLocal(a) }, albums: albums)
                if a.isVideo {
                    Button(String(localized: "Videobild als Foto sichern"), systemImage: "photo.badge.plus") {
                        let t = video.time
                        Task { await AssetActions.saveVideoFrame(a, at: t, app: app, timeline: timeline) }
                    }
                }
                if a.isLivePhoto && a.isImage {
                    Button(String(localized: "Als Video sichern"), systemImage: "video.badge.plus") {
                        Task { await AssetActions.saveLiveAsVideo(a, app: app, timeline: timeline) }
                    }
                }
                if a.isVideo {
                    // Für Fehlerberichte (GitHub-Issue #1): was die App angefragt hat, Antworten, Codec, Zeiten
                    Button(String(localized: "Video-Diagnose kopieren"), systemImage: "stethoscope") {
                        Task {
                            UIPasteboard.general.string = await video.diagnostics(a)
                            app.toast(String(localized: "Diagnose kopiert"))
                        }
                    }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(.white).frame(width: 32, height: 32).contentShape(.rect)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
            }
        }
        .padding(.horizontal, 16)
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
            .padding(.horizontal, 12).frame(height: 30)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .padding(.top, 4)
    }

    @ViewBuilder private func bottomBar(_ a: Asset) -> some View {
        if a.isLocalOnly { localBar(a) } else if a.trashedAt != nil { trashBar(a) }
        else if PhotoIndex.shared.isShared(a.id) { sharedBar(a) } else { normalBar(a) }
    }

    /// iCloud Shared Album: view only – share, info and "Save to Library" (no favorite, edit or delete:
    /// PhotoKit can't change other people's shared photos).
    private func sharedBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                Button { Task { await ShareService.share([a.id], app: app) } } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 36, height: 36).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                Spacer()
                Button { setInfo(info < 0.5) } label: {
                    Image(systemName: info > 0.5 ? "info.circle.fill" : "info.circle").frame(width: 44, height: 48).contentShape(.rect)
                }
                .accessibilityLabel(String(localized: "Info"))
                .padding(.horizontal, 12).frame(height: 48)
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer()
                Button { Task { await SharedItems.save([a.id], app: app) } } label: {
                    Image(systemName: "square.and.arrow.down").frame(width: 36, height: 36).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)
                .accessibilityLabel(String(localized: "Save to Library"))
            }
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 28)
        .padding(.bottom, -6)
    }

    /// Noch nicht gesichert: Bearbeiten, Favorit usw. gehen erst, wenn das Foto auf dem Server ist
    private func localBar(_ a: Asset) -> some View {
        HStack(spacing: 8) {
            if case .uploading(let p) = LocalPending.shared.badges[a.id] {
                ProgressView(value: p).progressViewStyle(.circular).controlSize(.small).tint(.white)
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
        .padding(.horizontal, 18).frame(height: 46)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 6)
    }

    /// In „Zuletzt gelöscht“ wie bei Apple: Löschen · verbleibende Tage · Wiederherstellen.
    private func trashBar(_ a: Asset) -> some View {
        HStack {
            Button(String(localized: "Löschen")) { sheet = .confirmDeleteForever([a]) { removeLocal(a) } }
                .foregroundStyle(.red)
                .padding(.horizontal, 18).frame(height: 48)
                .glassEffect(.regular.interactive(), in: .capsule)
            Spacer()
            Text(TrashDays.text(a)).font(.system(size: 13)).foregroundStyle(.secondary)
            Spacer()
            Button(String(localized: "Wiederherstellen")) {
                AssetActions.restore([a.id], app: app, timeline: timeline); removeLocal(a)
            }
            .padding(.horizontal, 18).frame(height: 48)
            .glassEffect(.regular.interactive(), in: .capsule)
        }
        .font(.system(size: 17, weight: .semibold))
        .foregroundStyle(.white)
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
        .padding(.bottom, 6)
    }

    private func normalBar(_ a: Asset) -> some View {
        GlassEffectContainer {
            HStack(spacing: 12) {
                // Tippen teilt die Datei wie in Fotos, langes Drücken bietet zusätzlich „Als Link teilen“
                // share links are an Immich-server feature: here the share sheet only (like Photos)
                Button { Task { await ShareService.share([a.id], app: app) } } label: {
                    Image(systemName: "square.and.arrow.up").frame(width: 36, height: 36).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
                .accessibilityLabel(String(localized: "Teilen"))
                .accessibilityIdentifier("viewer.share")
                Spacer()
                HStack(spacing: 2) {
                    // Tippfläche 44 × 52 (Apple: mindestens 44 pt), sonst traf man nur das 20-pt-Symbol
                    Button { toggleFavorite(a) } label: {
                        Image(systemName: a.isFavorite ? "heart.fill" : "heart").frame(width: 44, height: 48).contentShape(.rect)
                    }
                    Button { setInfo(info < 0.5) } label: {
                        // wie Apple: Sterne am „i“, wenn sich etwas im Foto nachschlagen lässt; gefüllt, solange die Info offen ist
                        Image(systemName: info > 0.5 ? "info.circle.fill" : "info.circle")
                            .overlay(alignment: .topTrailing) {
                                if analysis.hasLookUp(a.id) {
                                    Image(systemName: "sparkle").font(.system(size: 9, weight: .bold)).offset(x: 5, y: -4)
                                }
                            }
                            .frame(width: 44, height: 48).contentShape(.rect)
                    }
                    .accessibilityLabel(analysis.hasLookUp(a.id) ? String(localized: "Info, Nachschlagen verfügbar") : String(localized: "Info"))
                    Button { openEditor(a) } label: { Image(systemName: "slider.horizontal.3").frame(width: 44, height: 48).contentShape(.rect) }
                        .accessibilityLabel(String(localized: "Bearbeiten"))
                        .accessibilityIdentifier("viewer.edit")
                }
                .padding(.horizontal, 12).frame(height: 48)
                .glassEffect(.regular.interactive(), in: .capsule)
                Spacer()
                // on the iPhone iOS asks itself before deleting; items only in Drime get the popover from the button
                Button(role: .destructive) {
                    if MediaSource.shared.item(a.id)?.isLocal == true { trash(a) } else { confirmTrash = true }
                } label: {
                    Image(systemName: "trash").frame(width: 36, height: 36).contentShape(.rect)
                }
                .buttonStyle(.glass).buttonBorderShape(.circle)   // the system glass button
                .confirmationDialog("", isPresented: $confirmTrash, titleVisibility: .hidden) {
                    Button(a.isVideo ? String(localized: "Delete Video") : String(localized: "Delete Photo"), role: .destructive) { trash(a) }
                } message: {
                    Text(a.isVideo ? String(localized: "This video will be moved to the Drime trash.")
                                   : String(localized: "This photo will be moved to the Drime trash."))
                }
            }
            .font(.system(size: 20, weight: .medium))
            .foregroundStyle(.white)
            .buttonStyle(.plain)
        }
        // Photos: 48 pt controls 28 pt from the sides and from the screen's bottom edge
        .padding(.horizontal, 28)
        .padding(.bottom, -6)
    }

    private func toggleFavorite(_ a: Asset) {
        guard !PhotoIndex.shared.isShared(a.id) else { return }
        guard let i = assets.firstIndex(of: a) else { return }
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
        Task { await timeline.reload() }
    }

    /// Removed from the screen only once it is really deleted ("Don't Allow" in iOS' prompt keeps it).
    private func trash(_ a: Asset) {
        Task {
            guard (try? await ImmichClient.shared.trash([a.id])) != nil else { return }
            timeline.remove(a.id)
            removeLocal(a)
        }
    }

    /// Nach Löschen/Ausblenden zum nächsten Objekt springen.
    private func removeLocal(_ a: Asset) {
        guard let i = assets.firstIndex(where: { $0.id == a.id }) else { return }
        assets.remove(at: i)
        if assets.isEmpty { fadeOut(); return }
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
    var dragging = false

    var body: some View {
        Group {
            if asset.isVideo {
                VideoPage(asset: asset, video: video, chrome: $chrome, fit: fit, isCurrent: isCurrent)
            } else {
                ZoomableImage(asset: asset, chrome: $chrome, fit: fit, live: isCurrent ? live : .live,
                              analysis: isCurrent ? analysis : nil, dragging: dragging)
            }
        }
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
            } else if let low {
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
                if let t = await cache.loadStored(id, .thumbnail) { low = t } else { low = cache.placeholder(id) }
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
    }
    private var cache: [(String, UIImage)] = []
    /// schon geladenes Original (ohne Laden) – für den Rückflug in die Kachel
    func cached(_ id: String) -> UIImage? { cache.last { $0.0 == id }?.1 }
    private var running: [String: Task<UIImage?, Never>] = [:]
    /// Originaldaten von Fotos mit Tiefenkarte (für die räumliche Szene)
    private var depthData: [(String, Data)] = []
    func hasDepth(_ id: String) -> Bool { depthData.contains { $0.0 == id } }

    /// Vorder-/Hintergrund für die räumliche Szene (auf 2048 px verkleinert).
    /// Ohne Tiefenkarte (alle Fotos außer Porträts) wie Apple in iOS 26 eine Tiefe schätzen (GitHub #61):
    /// das freigestellte Motiv vorne, der Hintergrund von unten (nah) nach oben (fern).
    func spatialLayers(_ id: String) async -> SpatialLayers? {
        guard let data = depthData.first(where: { $0.0 == id })?.1 else {
            guard let ui = cache.first(where: { $0.0 == id })?.1,
                  let src = CIImage(image: ui, options: [.applyOrientationProperty: true]) else { return nil }
            return await Task.detached(priority: .userInitiated) { () -> SpatialLayers? in
                let s = min(1, 2048 / max(src.extent.width, src.extent.height))
                let img = src.transformed(by: CGAffineTransform(scaleX: s, y: s))
                let img0 = img.transformed(by: CGAffineTransform(translationX: -img.extent.minX, y: -img.extent.minY))
                guard let subject = SpatialLayers.subjectMask(img0) else { return nil }
                let e = img0.extent
                let mask = EditRenderer.fit(subject, to: e)
                // Boden-Verlauf: unten nah (0,6) → oben fern (0); Core Image zählt y von unten
                let ground = CIImage(color: .black).cropped(to: e).applyingFilter("CILinearGradient", parameters: [
                    "inputPoint0": CIVector(x: 0, y: e.minY), "inputColor0": CIColor(red: 0.6, green: 0.6, blue: 0.6),
                    "inputPoint1": CIVector(x: 0, y: e.maxY), "inputColor1": CIColor(red: 0, green: 0, blue: 0)]).cropped(to: e)
                let disparity = mask.applyingFilter("CIMaximumCompositing", parameters: [kCIInputBackgroundImageKey: ground]).cropped(to: e)
                return SpatialLayers.make(image: img0, depth: DepthMaps(disparity: disparity, matte: nil))
            }.value
        }
        return await Task.detached(priority: .userInitiated) { () -> SpatialLayers? in
            guard let img = CIImage(data: data, options: [.applyOrientationProperty: true]), let depth = DepthMaps(data: data) else { return nil }
            let s = min(1, 2048 / max(img.extent.width, img.extent.height))
            return SpatialLayers.make(image: img.transformed(by: CGAffineTransform(scaleX: s, y: s)), depth: depth)
        }.value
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
                var c = UIImageReader.Configuration()
                #if targetEnvironment(simulator)
                c.prefersHighDynamicRange = false           // der Simulator zeichnet HDR-Bilder schwarz
                #else
                c.prefersHighDynamicRange = true            // Gain-Map/HDR erhalten
                #endif
                c.preparesImagesForDisplay = true
                c.preferredThumbnailSize = CGSize(width: 4096, height: 4096)
                return UIImageReader(configuration: c).image(data: data)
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
    /// Wischen nach unten läuft: 3D-Knopf weg (GitHub #63)
    var dragging = false
    @State private var exposure: UIImage?
    @State private var scale: CGFloat = 1
    @State private var playLive = false
    /// the preview below (loaded by ViewerStill) and the original above it (photos on this iPhone only)
    @State private var preview: UIImage?
    @State private var full: UIImage?
    @State private var spatialAvailable = false
    @State private var spatial: SpatialLayers?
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
        ZoomScroll(ratio: ratio, pixelWidth: full.map { $0.size.width * $0.scale } ?? 0, scale: $scale, active: analysis != nil,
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
            guard analysis != nil, asset.isLivePhoto, live == .live, !vitalityShown, let v = asset.livePhotoVideoId else { return }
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
            try? await Task.sleep(for: .milliseconds(app.alwaysOriginal ? 200 : 0))
            guard !Task.isCancelled, let img = await OriginalImages.shared.load(asset.id) else { return }
            withAnimation(.easeOut(duration: 0.2)) { full = img; spatialAvailable = asset.isImage && !asset.isLivePhoto || OriginalImages.shared.hasDepth(asset.id) }
        }
        .overlay(alignment: .topTrailing) {
            // Apple: Knopf für die räumliche Szene oben rechts bei geeigneten Fotos
            if spatialAvailable && chrome && scale <= 1.01 && !dragging {
                Button {
                    Task { spatial = await OriginalImages.shared.spatialLayers(asset.id); if spatial == nil { app.toast(String(localized: "Räumliche Szene nicht möglich")) } }
                } label: {
                    Image(systemName: "cube.transparent").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white).frame(width: 44, height: 44).contentShape(.rect)
                }
                .glassEffect(.regular.interactive(), in: .circle)
                .padding(.trailing, 16).padding(.top, 120)
                .accessibilityLabel(String(localized: "Räumliche Szene"))
            }
        }
        .fullScreenCover(isPresented: Binding(get: { spatial != nil }, set: { if !$0 { spatial = nil } })) {
            if let spatial { SpatialSceneView(layers: spatial) { self.spatial = nil } }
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
            if let analysis, PhotoAnalysis.supported, !playLive, live != .loop, live != .bounce {
                AnalysisOverlay(analysis: analysis.analysis(asset.id), chrome: chrome, lookUp: analysis.lookUp)
            }
            if let v = asset.livePhotoVideoId {
                switch live {
                case .loop, .bounce:
                    LiveEffectPlayer(videoID: v, bounce: live == .bounce).id("\(v)\(live.rawValue)")
                case .longExposure:
                    if let exposure { Image(uiImage: exposure).resizable().scaledToFit() }
                    else { ProgressView().tint(.white) }
                case .live:
                    if playLive { LoopingVideo(id: v) }
                    else if let f = vitality {
                        VitalityVideo(url: f) { withAnimation(.easeOut(duration: 0.3)) { vitality = nil } }.transition(.opacity)
                    }
                case .off: EmptyView()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .contentShape(.rect)
        .onLongPressGesture(minimumDuration: 0.3, perform: {}, onPressingChanged: { p in
            if asset.isLivePhoto, live == .live, scale <= 1.01 { playLive = p }
        })
    }
}

private struct VideoPage: View {
    let asset: Asset
    let video: VideoState
    @Binding var chrome: Bool
    let fit: ViewerFit
    let isCurrent: Bool
    @State private var scale: CGFloat = 1
    @State private var preview: UIImage?

    var body: some View {
        // Videos zoomen wie Fotos (GitHub #64): dieselbe Zoom-Ansicht, Hinweise bleiben ungezoomt obenauf
        let ratio = (video.id == asset.id ? video.presentationRatio : nil) ?? ViewerRatio.of(preview) ?? ViewerRatio.of(asset)
        ZoomScroll(ratio: ratio, scale: $scale, active: isCurrent,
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
            else if video.id != asset.id, Connectivity.shared.serverOffline {
                VStack(spacing: 10) {
                    Image(systemName: "play.slash.fill").font(.system(size: 40))
                    Text(String(localized: "Video braucht Verbindung zum Server")).font(.headline)
                }
                .foregroundStyle(.white).shadow(radius: 6)
            }
        }
        .onChange(of: Connectivity.shared.serverOffline) { _, off in
            if !off, video.id.isEmpty || video.id == asset.id { video.attach(asset); video.play() }
        }
    }
}

private extension View {
    /// Keep the zoomed image full-size even when the user brings the controls back.
    /// Taps in the margins beside a fitted image still toggle the controls.
    func restingFit(_ fit: PageFit, zoomed: Bool, chrome: Binding<Bool>) -> some View {
        ignoresSafeArea()
            .scaleEffect(zoomed ? 1 : fit.scale)
            .offset(zoomed ? .zero : fit.offset)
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
    /// nil = nichts zum Nachschlagen im Foto
    var lookUp: (() -> Void)? = nil
    /// pulled down at the top of the info: close it (like Photos)
    var onPullDown: () -> Void = {}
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

    /// Photos' cards: #1C1C1E
    fileprivate static let card = Color(red: 28 / 255, green: 28 / 255, blue: 30 / 255)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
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
                    .onChange(of: editingCaption) { _, f in if !f { saveCaption() } }
                    .padding(.horizontal, 14).padding(.vertical, 13)
                    .background(Self.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                metaCard
                mapCard
                peopleRow
                albumsRow
                ForEach(albums.filter { sharedAlbums.contains($0.id) }) { AlbumActivityView(album: $0, assetId: asset.id) }
            }
            .padding(.horizontal, 16).padding(.top, 16)
            .padding(.bottom, 120)   // room for the toolbar that stays over the info
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.immediately)
        // pulled down past the top: close the info
        .onScrollGeometryChange(for: Bool.self) { g in g.contentOffset.y + g.contentInsets.top < -70 } action: { _, pulled in
            if pulled { onPullDown() }
        }
        .task {
            dto = try? await ImmichClient.shared.asset(asset.id)
            caption = dto?.exifInfo?.description ?? ""
            await loadCleaned()
            albums = (try? await ImmichClient.shared.albums(containing: asset.id)) ?? []
            if !albums.isEmpty { sharedAlbums = await ImmichClient.shared.sharedAlbumIDs() }
        }
        .actionSheets($sheet)
        .sheet(isPresented: Binding(get: { route != nil }, set: { if !$0 { route = nil } })) {
            if let route {
                NavigationStack {
                    CollectionDetail(route: route, model: CollectionsModel())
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
        let line = [mp > 0 ? "\(mp) MP" : nil, w > 0 ? "\(Int(w)) × \(Int(h))" : nil, size.isEmpty ? nil : size].compactMap { $0 }.joined(separator: " • ")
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
                    if !format.isEmpty {
                        Text(format).font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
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
                                                } catch { app.toast("Hat nicht geklappt") }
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
        let text = caption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != (dto?.exifInfo?.description ?? "") else { return }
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
        else if n.hasPrefix("rpreplay") || n.hasPrefix("screenrecording") || n.hasPrefix("bildschirmaufnahme") { return String(localized: "Bildschirmaufnahme") }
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

