import SwiftUI

/// Bearbeiten wie in Fotos (iOS 26), for photos, Live Photos and videos: Adjust · Filters · Crop · Tools, for a video Video ·
/// Adjust · Filters · Crop, and the tabs the item itself brings along. The picture is `EditorStage`, the settings and the
/// rendering `EditSession`. Sizes are measured in a recording of Photos (iPhone 402 × 874 pt).
struct EditorView: View {
    let asset: Asset
    let onDone: (Asset) -> Void
    @State private var session: EditSession
    @State private var mode: Mode
    /// Clean Up, Extend or Reframe is open, on a page of its own
    @State private var tool: EditTool?
    /// Everything but the dial steps back while a value is set
    @State private var scrubbing = false
    @State private var confirmDiscard = false
    @State private var confirmRestore = false
    @State private var saveError: String?
    @State private var dial: DialItem = .auto
    @State private var geo: Geo = .straighten
    @State private var aspect: AspectChoice = .free
    @State private var aspectWide = false
    /// "Lock Aspect Ratio": the frame keeps the shape it has
    @State private var locked: Double?
    /// Crop shows the aspect ratios instead of the ruler
    @State private var aspects = false
    @State private var levelNote: String?
    /// Tone, Colour and Palette of the style are open; everything else is gone meanwhile
    @State private var customizing = false
    /// UNDERTONE or MOOD, for a moment after another style was chosen
    @State private var group: String?
    /// "UNDO STYLE", for a moment
    @State private var undoNote: String?
    @State private var undoCount = 0
    /// Styles are asked for in the menu, or were used before
    @State private var showsStyles = false
    /// The other way round: Photos has no Filters for a photo taken with styles
    @State private var showsFilters = false
    @State private var portraitPane: PortraitPane = .aperture
    @State private var markup: MarkupSheet?
    /// The photo has arrived from the viewer and the controls are there
    @State private var open = false
    @State private var stage = CGRect.zero
    @State private var safe = EdgeInsets()
    @State private var back: UIImage?
    @State private var copyNote = false
    /// shown in place by the viewer, see EditorHome
    @Environment(\.editorHome) private var home
    @Environment(\.verticalSizeClass) private var height
    @Environment(\.accessibilityReduceMotion) private var calm
    @Environment(\.colorScheme) private var scheme
    @State private var glassScheme: ColorScheme?
    @State private var glass = 0
    @Environment(AppModel.self) private var app
    @AppStorage(EditorLook.key) private var look: EditorLook = .system

    enum Mode: String, CaseIterable { case video = "Video", portrait = "Porträt", styles = "Stile", live = "Live", adjust = "Anpassen", filter = "Filter", crop = "Zuschneiden", tools = "Tools" }
    enum Geo: String, CaseIterable { case straighten = "Begradigen", vertical = "Vertikal", horizontal = "Horizontal" }
    struct MarkupSheet: Identifiable { let id = UUID(); let image: UIImage; let drawing: Data?; let canvas: CGSize? }

    /// Height of the bar's buttons
    static let bar: CGFloat = 44
    /// Buttons and ruler below the photo
    static let pane: CGFloat = 131

    init(asset: Asset, onDone: @escaping (Asset) -> Void) {
        self.asset = asset; self.onDone = onDone
        _session = State(initialValue: EditSession(asset: asset))
        _mode = State(initialValue: asset.isVideo ? .video : .adjust)
    }

    /// iPhone on its side: the tools stand next to the photo instead of below it.
    /// The tools stand beside the photo: an iPhone on its side, or a wide window (iPad, open iPhone Duo)
    private var sideways: Bool { height == .compact || (window.width >= 800 && window.width > window.height * 1.1) }
    @State private var window = AppWindow.bounds.size
    /// Cancel and Done stand beside the camera, where the status bar was
    private var beside: Bool { !sideways && safe.top >= 44 }

    var body: some View {
        ZStack {
            Color.clear.onGeometryChange(for: EdgeInsets.self) { $0.safeAreaInsets } action: { safe = $0 }
            backdrop.ignoresSafeArea()
            if let tool {
                EditToolPage(tool: tool, session: session) { withAnimation(.easeInOut(duration: 0.25)) { self.tool = nil } }
                    .transition(.opacity)
            } else {
                page.transition(.opacity)
            }
        }
        .overlay {
            if let m = markup {
                MarkupEditor(image: m.image, drawing: m.drawing, canvas: m.canvas) { result in
                    if let result {
                        var s = session.state
                        s.markup = result.data; s.markupCanvas = result.data == nil ? nil : result.size
                        s.markupFrame = result.data == nil ? nil : s.currentMarkupFrame
                        session.state = s
                    }
                    withAnimation(.easeInOut(duration: 0.25)) { markup = nil }
                }
                .transition(.opacity)
            }
        }
        .background {
            Color.clear.onGeometryChange(for: CGSize.self) { $0.size } action: { window = $0 }.ignoresSafeArea()
        }
        .statusBarHidden()
        .allowsHitTesting(!session.saving && open)
        .animation(.easeInOut(duration: 0.2), value: scrubbing)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)     // like the system's own bars
        .preferredColorScheme(look.scheme)
        .onAppear { app.editorScheme = look.scheme }
        .onChange(of: look) { _, l in app.editorScheme = l.scheme }
        .onDisappear { app.editorScheme = nil }
        .task {
            await session.load()
            if session.state.hasStyle { showsStyles = true }
            if session.nativeStyles && session.state.filter != .original { showsFilters = true }
            guard session.savesCopy, session.ready else { return }
            withAnimation { copyNote = true }
            try? await Task.sleep(for: .seconds(4))
            withAnimation { copyNote = false }
        }
        .task(id: stage == .zero) { arrive() }
        .onDisappear { session.close() }
        .onChange(of: mode) { _, new in modeChanged(new) }
        .onChange(of: tool) { _, t in
            session.marking = t == .clean
            session.wantsCrop = t == .extend || t == .reframe
        }
        .onChange(of: scrubbing) { _, on in session.interacting = on }
        .task(id: session.flat) { if !asset.isVideo, let f = session.flat { back = SoftPicture.make(f) } }
        .alert("Couldn’t Save Changes", isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(saveError ?? "") }
        .confirmationDialog(String(localized: "Original wiederherstellen?"), isPresented: $confirmRestore, titleVisibility: .visible) {
            Button(String(localized: "Original wiederherstellen"), role: .destructive) { finish { try await session.restore() } }
        } message: { Text(String(localized: "Alle Änderungen an diesem Foto werden entfernt.")) }
    }

    /// The page behind everything: black, while cropping the photo itself, blurred (a video: dark grey)
    private var backdrop: some View {
        ZStack {
            Color(uiColor: .systemBackground)
            if mode == .crop || tool == .extend {
                Color(uiColor: CropView.back)
                    .overlay { if let back { Image(uiImage: back).resizable().scaledToFill().opacity(scheme == .dark ? 0.42 : 0.6) } }
                    .clipped().transition(.opacity)
            }
        }
        .opacity(open ? 1 : 0)
        .animation(.easeInOut(duration: 0.25), value: mode)
        .accessibilityHidden(true)
    }

    private var page: some View {
        let layout = sideways ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
        return VStack(spacing: sideways ? 4 : 10) {
            topBar.opacity(open && !scrubbing && !customizing ? 1 : 0)
                .overlay(alignment: .bottom) { if customizing { StyleValues(session: session).padding(.bottom, 3).transition(.opacity) } }
            layout {
                stageArea
                VStack(spacing: 0) {
                    // beside the photo the name stands with what it names
                    if sideways, height != .compact { ZStack { if let name { chip(name) } }.frame(height: 26).padding(.bottom, 16).opacity(customizing ? 0 : 1) }
                    controls.frame(minHeight: Self.pane, alignment: .top).transition(.opacity)
                    modeBar.opacity(scrubbing || customizing ? 0 : 1)
                }
                // also over the place of the tabs, which are gone
                .overlay(alignment: .top) { if customizing { StyleCustomPane(session: session).transition(.opacity) } }
                .frame(maxWidth: sideways ? 380 : .infinity)
                .disabled(!session.ready)
                .opacity(open ? 1 : 0)
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private var stageArea: some View {
        EditorStage(session: session, playing: mode == .video || session.video.map { $0.playing || $0.scrubbing } == true,
                    focusing: mode == .portrait && portraitActive, marking: false, ratio: fixedRatio, dialing: mode == .crop && scrubbing,
                    cropping: mode == .crop)
            .scaleEffect(flight?.scale ?? 1).offset(flight?.move ?? .zero)
            .opacity(open || flight != nil ? 1 : 0)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stage = $0 }
            .overlay(alignment: .bottom) {
                VStack(spacing: 2) {
                    if let v = session.video, mode != .video, session.ready {
                        MiniPlayer(video: v, trim: session.state.video)
                            .frame(maxWidth: max(160, min(stage.width - 24, stage.height * ratio) - 28)).opacity(scrubbing ? 0 : 1)
                    }
                    if let name, !sideways || height == .compact { chip(name) }
                }
                .padding(.bottom, mode == .crop ? 19 : mode == .styles ? 14 : 9)
                .opacity(open ? 1 : 0)
            }
            .overlay(alignment: .top) {
                if copyNote { chip("Edits will be saved as a new photo.").padding(.top, 9).transition(.opacity) }
                else if let group, mode == .styles, !customizing {
                    Text(group).font(.system(size: 12)).kerning(0.2).foregroundStyle(.white).contentTransition(.opacity)
                        .padding(.horizontal, 12).frame(height: 24).background(.ultraThinMaterial, in: .capsule).environment(\.colorScheme, .dark)
                        .padding(.top, 11 + above).transition(.opacity).allowsHitTesting(false)
                }
            }
            .overlay(alignment: .top) {
                if let undoNote {
                    Text(undoNote).font(.system(size: 14)).kerning(0.2).foregroundStyle(.white).contentTransition(.opacity)
                        .padding(.horizontal, 8).frame(height: 24).background(.black.opacity(0.8), in: .rect(cornerRadius: 5))
                        .padding(.top, 37 + above).transition(.opacity).allowsHitTesting(false)
                        .accessibilityIdentifier("editor.undo.note")
                }
            }
            .overlay {
                if customizing {
                    Button { withAnimation(.easeInOut(duration: 0.25)) { customizing = false } } label: { Color.clear.contentShape(.rect) }
                        .buttonStyle(.plain).accessibilityLabel("Close").accessibilityIdentifier("editor.style.close")
                }
            }
            .task(id: undoCount) {
                guard undoNote != nil else { return }
                try? await Task.sleep(for: .seconds(1.1 + Linger.extra))
                if !Task.isCancelled { withAnimation(.easeOut(duration: 0.25)) { undoNote = nil } }
            }
            .task(id: mode == .styles ? session.state.style : nil) {
                guard mode == .styles else { group = nil; return }
                withAnimation(.easeInOut(duration: 0.25)) { group = session.state.style.group }
                try? await Task.sleep(for: .seconds(2.5))
                if !Task.isCancelled { withAnimation(.easeInOut(duration: 0.4)) { group = nil } }
            }
    }

    /// What is being set, over the lower edge of the photo
    private var name: String? {
        switch mode {
        case .adjust: dial.title.uppercased()
        case .filter: session.state.filter.title.uppercased()
        case .styles: customizing ? nil : session.state.style.title.uppercased()
        case .crop: levelNote ?? (aspects ? nil : L(geo.rawValue).uppercased())
        default: nil
        }
    }
    private func chip(_ s: String) -> some View {
        Text(s).font(.system(size: 16)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
            .contentTransition(.opacity)
            .padding(.horizontal, 8).frame(height: 26)
            .background(.regularMaterial, in: .rect(cornerRadius: 5))
            .allowsHitTesting(false)
    }

    // MARK: Opening and closing

    private var ratio: CGFloat {
        if let s = session.preview?.size, s.height > 0 { return s.width / s.height }
        return max(0.05, asset.ratio)
    }
    /// Free room over a photo that does not fill the stage
    private var above: CGFloat { max(0, (stage.height - min(stage.height, (stage.width - 24) / max(0.05, ratio))) / 2) }
    /// From its place in the viewer the photo shrinks onto the stage, and back.
    private var flight: (scale: CGFloat, move: CGSize)? {
        guard !open, !calm, mode != .crop, stage.width > 60, stage.height > 60, let from = home.rect(ratio) else { return nil }
        let w = min(stage.width - 24, stage.height * ratio)
        return (from.width / max(1, w), CGSize(width: from.midX - stage.midX, height: from.midY - stage.midY))
    }
    private func arrive() {
        guard stage != .zero, !open else { return }
        withAnimation(.smooth(duration: 0.32)) { open = true }
    }
    private func leave(_ result: Asset? = nil) {
        session.video?.pause()
        if let result { onDone(result) }
        home.leaving()
        withAnimation(.smooth(duration: 0.3)) { open = false } completion: { home.left() }
    }

    private func modeChanged(_ m: Mode) {
        session.wantsCrop = m == .crop
        if m != .video { session.video?.pause() }
        if m != .live { session.peek = nil }
        levelNote = nil; aspects = false; customizing = false
    }

    /// Save or revert, then back to the viewer. A "Don't Allow" in iOS' question leaves everything as it is.
    private func finish(_ work: @escaping () async throws -> Asset) {
        Task {
            do {
                let result = try await work()
                Haptics.success()
                leave(result)
            } catch {
                if !PhotoEdits.declined(error) { Haptics.error(); saveError = error.localizedDescription }
            }
        }
    }

    // MARK: Kopf

    /// Cancel | Done beside the camera, below them the tools of the tab with its name in the middle.
    @ViewBuilder private var topBar: some View {
        if sideways {
            HStack(spacing: 12) { cancelButton; leftTools; Spacer(minLength: 0); middle; Spacer(minLength: 0); rightTools; doneButton }
                .frame(height: Self.bar).padding(.horizontal, 16)
        } else {
            VStack(spacing: 8) {
                if !beside { HStack { cancelButton; Spacer(); doneButton }.padding(.horizontal, 16) }
                ZStack {
                    middle.frame(maxWidth: 170)
                    HStack { leftTools; Spacer(minLength: 0); rightTools }
                }
                .frame(height: Self.bar).padding(.horizontal, 16)
            }
            .overlay(alignment: .top) {
                if beside {
                    // half as high as the camera's row; both in the middle of what is left beside the camera
                    HStack { cancelButton.frame(width: 100); Spacer(); doneButton.frame(width: 100) }
                        .padding(.horizontal, 27).frame(height: 28).offset(y: -(safe.top * 0.484 + 14))
                }
            }
        }
    }

    private var cancelButton: some View {
        Button { if session.changed { confirmDiscard = true } else { leave() } } label: {
            Text("Cancel").font(.system(size: 14, weight: .bold)).fixedSize()
        }
        .buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.small)
        .accessibilityIdentifier("editor.cancel")
        .confirmationDialog(String(localized: "Möchtest du deine Änderungen wirklich verwerfen?"), isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button(String(localized: "Änderungen verwerfen"), role: .destructive) { leave() }
        }
        .disabled(session.saving)
    }

    @ViewBuilder private var doneButton: some View {
        let ready = session.changed && session.ready && !session.saving && !session.cleaning
        let button = Button { finish { try await session.save() } } label: {
            Text("Done").font(.system(size: 14, weight: .bold)).foregroundStyle(ready ? Color.black : .secondary).fixedSize()
                .frame(minWidth: 46)      // as wide as Cancel
        }
        .buttonBorderShape(.capsule).controlSize(.small).disabled(!ready)
        Group {
            if ready { button.buttonStyle(.glassProminent).tint(.yellow) } else { button.buttonStyle(.glass) }
        }
        .accessibilityIdentifier("editor.done")
    }

    /// The tab's name; in Crop Auto (levels the horizon) or, once something is cut or turned, Reset
    @ViewBuilder private var middle: some View {
        if mode == .live {
            tag("LIVE", session.state.liveOff == true ? "livephoto.slash" : "livephoto", on: session.state.liveOff != true) {
                session.state.liveOff = session.state.liveOff == true ? nil : true
            }
            .accessibilityLabel("Live").accessibilityIdentifier("editor.live")
        } else if mode == .portrait {
            tag(L(mode.rawValue).uppercased(), nil, on: portraitActive) { switchPortrait() }
                .accessibilityLabel("Portrait").accessibilityIdentifier("editor.portrait")
        } else if mode != .crop {
            Text(L(mode.rawValue).uppercased()).font(.system(size: 15)).foregroundStyle(.secondary).lineLimit(1).minimumScaleFactor(0.7)
                .contentTransition(.opacity)
        } else if session.state.croppedOrTurned {
            Button { Haptics.light(); aspect = .free; locked = nil; session.resetCrop() } label: { note("RESET", nil, on: true).foregroundStyle(Color.white) }
                .buttonStyle(.plain).accessibilityLabel("Reset").accessibilityIdentifier("editor.reset")
        } else if !asset.isVideo {
            Button { level() } label: { note("AUTO", "viewfinder").foregroundStyle(.secondary) }
                .buttonStyle(.plain).accessibilityLabel("Straighten automatically").accessibilityIdentifier("editor.level")
                .disabled(!session.ready)
        }
    }
    /// The tab's name as a switch: yellow while it is on
    private func tag(_ s: String, _ icon: String?, on: Bool, _ press: @escaping () -> Void) -> some View {
        Button { Haptics.light(); withAnimation(.easeInOut(duration: 0.2), press) } label: {
            HStack(spacing: 5) {
                if let icon { Image(systemName: icon).font(.system(size: 14)).contentTransition(.symbolEffect(.replace)) }
                Text(s).font(.system(size: 16))
            }
            .foregroundStyle(on ? Color.black.opacity(0.75) : .secondary)
            .padding(.horizontal, 6).frame(height: 27)
            .background(on ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.regularMaterial), in: .rect(cornerRadius: 4))
            .frame(minHeight: 44).contentShape(.rect)
        }
        .buttonStyle(.plain).disabled(!session.ready)
        .accessibilityValue(on ? "On" : "Off").accessibilityAddTraits(.isToggle)
    }
    private func note(_ s: String, _ icon: String?, on: Bool = false) -> some View {
        HStack(spacing: 4) {
            if let icon { Image(systemName: icon).font(.system(size: 13)) }
            Text(s).font(.system(size: 15))
        }
        .padding(.horizontal, 6).frame(height: 26)
        .background(on ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.regularMaterial), in: .rect(cornerRadius: 4))
        .frame(minHeight: 44).contentShape(.rect)
    }

    /// Two or more tools share one piece of glass, like in the system's own bars.
    private func pill(@ViewBuilder _ content: () -> some View) -> some View {
        HStack(spacing: 8, content: content).glassEffect(.regular.interactive(), in: .capsule)
    }

    @ViewBuilder private var leftTools: some View {
        switch mode {
        case .crop:
            pill {
                item("arrow.left.and.right.righttriangle.left.righttriangle.right") { Haptics.light(); session.flip() }
                    .accessibilityLabel("Flip").accessibilityIdentifier("editor.flip")
                item("rotate.left") {
                    Haptics.light(); session.rotateLeft()
                    if aspect.turns { aspectWide.toggle() }     // the frame turns with the photo
                    if let l = locked { locked = 1 / l }
                }
                .accessibilityLabel("Rotate").accessibilityIdentifier("editor.rotate")
            }
            .disabled(!session.ready)
        case .video:
            if let v = session.video { SoundButton(session: session, video: v) }
        case .live:
            let off = session.state.liveMuted == true
            Button { Haptics.light(); session.state.liveMuted = off ? nil : true } label: {
                Image(systemName: off ? "speaker.slash.fill" : "speaker.wave.2.fill").font(BarSize.topSymbol).frame(width: BarSize.inTop, height: BarSize.inTop)
            }
            .buttonStyle(.glass).buttonBorderShape(.circle).disabled(!session.ready || session.state.liveOff == true)
            .accessibilityLabel(off ? "Sound Off" : "Sound On").accessibilityIdentifier("editor.live.sound")
        case .portrait:
            pill {
                if session.hasMatte {
                    Button { Haptics.selection(); withAnimation(.snappy) { portraitPane = .light } } label: {
                        ZStack { Image(systemName: "hexagon").font(.system(size: 22, weight: .medium)); Image(systemName: "circle.fill").font(.system(size: 9)) }
                            .frame(width: Self.bar, height: Self.bar).contentShape(.rect)
                    }
                    .buttonStyle(.plain).foregroundStyle(lighting ? Color.yellow : .primary)
                    .accessibilityLabel("Portrait Lighting").accessibilityIdentifier("editor.portrait.light").accessibilityAddTraits(lighting ? .isSelected : [])
                }
                item("f.cursive.circle") { Haptics.selection(); withAnimation(.snappy) { portraitPane = .aperture } }
                    .foregroundStyle(lighting ? Color.primary : .yellow)
                    .accessibilityLabel("Depth").accessibilityIdentifier("editor.portrait.depth").accessibilityAddTraits(lighting ? [] : .isSelected)
            }
            .disabled(!session.ready)
        default:
            pill {
                item("arrow.uturn.backward", disabled: !session.canUndo) { undo() }
                    .accessibilityLabel(String(localized: "Widerrufen")).accessibilityIdentifier("editor.undo")
                item("arrow.uturn.forward", disabled: !session.history.canRedo) { redo() }
                    .accessibilityLabel("Redo").accessibilityIdentifier("editor.redo")
            }
        }
    }

    private var rightTools: some View {
        rightPill.id(glass)
            .task(id: scheme) {
                // Sometimes glass that a menu grew out of keeps the old appearance (seen on iOS 26.4): made anew when the menu is gone
                guard let old = glassScheme, old != scheme else { glassScheme = scheme; return }
                try? await Task.sleep(for: .milliseconds(600))
                if !Task.isCancelled { glassScheme = scheme; glass += 1 }
            }
    }
    private var rightPill: some View {
        pill {
            switch mode {
            case .crop:
                item(aspects ? "aspectratio.fill" : "aspectratio") { Haptics.light(); withAnimation(.snappy) { aspects.toggle() } }
                    .accessibilityLabel("Aspect Ratio").accessibilityValue(aspect.title(wide: aspectWide))
                    .accessibilityAddTraits(aspects ? .isSelected : []).accessibilityIdentifier("editor.aspect")
            case .video:
                if let v = session.video { SpeedMenu(session: session, video: v) }
            default:
                if !asset.isVideo {
                    item("pencil.tip.crop.circle") { openMarkup() }.accessibilityLabel("Markup").accessibilityIdentifier("editor.markup")
                }
            }
            Menu { moreMenu } label: { icon("ellipsis") }
                .buttonStyle(.plain)
                .accessibilityLabel("More").accessibilityIdentifier("editor.more")
        }
        .disabled(!session.ready)
    }
    private func item(_ name: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) { icon(name) }.buttonStyle(.plain).disabled(disabled).opacity(disabled ? 0.35 : 1)
    }
    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(BarSize.topSymbol).frame(width: Self.bar, height: Self.bar).contentShape(.rect)
    }

    /// The photo as it lies now: turned photos count with their new sides
    private var cropSize: CGSize { EditState.oriented(session.photoSize, session.state.angle) }
    private var fixedRatio: Double? {
        if let locked { return locked }
        return aspect.ratio(cropSize, wide: aspectWide, screen: AppWindow.bounds.size).map { Double($0) }
    }
    private func choose(_ a: AspectChoice, wide: Bool? = nil) {
        // a new ratio starts the way the photo lies
        aspectWide = wide ?? (aspect.turns ? aspectWide : cropSize.width > cropSize.height)
        aspect = a; locked = nil
        Haptics.selection()
        if let r = fixedRatio { session.crop(ratio: r) }
    }

    /// Portrait or landscape, below it the ratios (Photos: buttons 31 pt, words 22 pt high)
    private var aspectPane: some View {
        VStack(spacing: 0) {
            HStack(spacing: -3) { orientation(wide: false); orientation(wide: true) }
                .frame(height: AdjustDial.size)
            ScrollViewReader { proxy in
                ScrollView(.horizontal) {
                    HStack(spacing: 8) {
                        ForEach(AspectChoice.allCases) { a in
                            Button { withAnimation(.snappy) { choose(a); proxy.scrollTo(a.id, anchor: .center) } } label: {
                                Text(a.title(wide: a.turns && (aspect.turns ? aspectWide : cropSize.width > cropSize.height)).uppercased())
                                    .font(.system(size: 14)).kerning(0.1).fixedSize()
                                    .foregroundStyle(a == aspect ? Color.primary : .secondary)
                                    .padding(.horizontal, 8).frame(height: 22)
                                    .background(a == aspect ? Color.primary.opacity(0.22) : .clear, in: .capsule)
                                    .frame(height: 44).contentShape(.rect)
                            }
                            .buttonStyle(.plain).id(a.id)
                            .accessibilityLabel(a.title(wide: aspectWide)).accessibilityAddTraits(a == aspect ? .isSelected : [])
                            .accessibilityIdentifier("editor.aspect.\(a.rawValue)")
                        }
                    }
                }
                .contentMargins(.horizontal, 90, for: .scrollContent)
                .scrollIndicators(.hidden)
                .onAppear { proxy.scrollTo(aspect.id, anchor: .center) }
            }
            // the row fades at both ends, as in Photos
            .mask { LinearGradient(stops: [.init(color: .clear, location: 0.04), .init(color: .black, location: 0.17),
                                           .init(color: .black, location: 0.83), .init(color: .clear, location: 0.96)],
                                   startPoint: .leading, endPoint: .trailing) }
            .frame(height: 44).padding(.top, 10)
        }
        .padding(.top, 15).padding(.bottom, 11.5)
    }
    private func orientation(wide: Bool) -> some View {
        let on = aspect.turns && aspectWide == wide
        return Button { if !on { withAnimation(.snappy) { choose(aspect, wide: wide) } } } label: {
            RoundedRectangle(cornerRadius: 3).fill(Color.dialFill)
                .overlay { RoundedRectangle(cornerRadius: 3).strokeBorder(on ? Color.primary : .secondary, lineWidth: 2) }
                .overlay { if on { Image(systemName: "checkmark").font(.system(size: 11, weight: .bold)) } }
                .frame(width: wide ? 31 : 21, height: wide ? 21 : 31)
                .frame(width: 44, height: 44).contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(!aspect.turns).opacity(aspect.turns ? 1 : 0.5)
        .accessibilityLabel(wide ? "Horizontal" : "Vertical").accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Photos' menu, row by row. What only this app has stands at the end.
    @ViewBuilder private var moreMenu: some View {
        Section {
            Button("Copy Edits", systemImage: "slider.horizontal.2.square.on.square") {
                app.toast(EditClipboard.copy(session.state) ? String(localized: "Bearbeitungen kopiert") : String(localized: "Nur Licht, Farbe, Filter und Stil lassen sich kopieren"))
            }
            .disabled(!(session.state.hasColor || session.state.auto))
            Button("Paste Edits", systemImage: "slider.horizontal.2.square.badge.arrow.down") {
                if let clip = EditClipboard.current { session.paste(clip) }
            }
            .disabled(EditClipboard.current == nil)
        }
        Section {
            Button("Save as Duplicate", systemImage: "plus.square.on.square") { saveDuplicate() }.disabled(!session.changed)
        }
        Section {
            Menu("Appearance", systemImage: "circle.lefthalf.filled") {
                Picker("Appearance", selection: $look) { ForEach(EditorLook.allCases) { Text($0.title).tag($0) } }.pickerStyle(.inline).labelsHidden()
            }
        }
        Section {
            Button(session.undoName.map { "Undo \($0)" } ?? "Undo", systemImage: "arrow.uturn.backward") { undo() }.disabled(!session.canUndo)
            Button(session.redoName.map { "Redo \($0)" } ?? "Redo", systemImage: "arrow.uturn.forward") { redo() }.disabled(!session.history.canRedo)
        }
        Section {
            if mode == .crop {
                Toggle(isOn: Binding(get: { locked != nil }, set: { on in
                    let f = session.state.cropFrame(session.photoSize)
                    locked = on && f.b > 0 ? f.a / f.b : nil
                })) { Label("Lock Aspect Ratio", systemImage: "lock") }
            } else if asset.isVideo {
                Button("Save Video Frame as Photo", systemImage: "photo.badge.plus") { saveFrame() }
            } else {
                Toggle(isOn: Binding(get: { session.state.redEye == true }, set: { setRedEye($0) })) { Label("Red-Eye", systemImage: "eye.slash") }
            }
        }
        Section {
            if !asset.isVideo {
                if !modes.contains(.styles) {
                    Button("Styles", systemImage: "square.grid.2x2") { showsStyles = true; withAnimation(.snappy) { mode = .styles } }
                }
                if !modes.contains(.filter) {
                    Button("Filters", systemImage: "camera.filters") { showsFilters = true; withAnimation(.snappy) { mode = .filter } }
                }
            }
            if session.state.markup != nil {
                Button("Remove Markup", systemImage: "pencil.slash") {
                    var s = session.state
                    s.markup = nil; s.markupCanvas = nil; s.markupFrame = nil
                    session.state = s
                }
            }
            if session.canRestore {
                Button("Revert to Original", systemImage: "arrow.uturn.backward.circle", role: .destructive) { confirmRestore = true }
            }
        }
    }

    private func saveFrame() {
        Task {
            do { try await session.saveFrame(); Haptics.success(); app.toast(String(localized: "Videobild als Foto gesichert")) }
            catch { app.toast(String(localized: "Videobild konnte nicht gesichert werden")) }
        }
    }
    private func saveDuplicate() {
        Task {
            do {
                _ = try await session.saveAsDuplicate()
                app.toast(String(localized: "Als Duplikat gesichert"))
                leave()
            } catch { if !PhotoEdits.declined(error) { saveError = error.localizedDescription } }
        }
    }
    private func setRedEye(_ on: Bool) {
        Task { if await !session.setRedEye(on) { app.toast("No red eyes found in this photo") } else { Haptics.light() } }
    }

    private func undo() {
        let name = session.undoName
        Haptics.light(); withAnimation(.snappy) { session.undo() }
        note(name.map { "Undo \($0)" })
    }
    private func redo() {
        let name = session.redoName
        Haptics.light(); withAnimation(.snappy) { session.redo() }
        note(name.map { "Redo \($0)" })
    }
    /// What was taken back, over the photo
    private func note(_ s: String?) {
        guard let s else { return }
        withAnimation(.easeInOut(duration: 0.2)) { undoNote = s.uppercased() }
        undoCount += 1
    }
    private func openMarkup() {
        Task {
            guard let img = await session.canvasForMarkup() else { return }
            let d = session.drawing()
            withAnimation(.easeInOut(duration: 0.25)) { markup = MarkupSheet(image: img, drawing: d?.data, canvas: d?.canvas) }
        }
    }

    // MARK: Werkzeuge

    @ViewBuilder private var controls: some View {
        switch mode {
        case .video: if let v = session.video { VideoControlsPane(session: session, video: v, scrubbing: $scrubbing) }
        case .live: LivePane(session: session, scrubbing: $scrubbing)
        case .portrait: portraitControls
        case .adjust: AdjustPane(session: session, shown: $dial, scrubbing: $scrubbing)
        case .filter: FilterPane(session: session, scrubbing: $scrubbing)
        case .styles:
            StyleStrip(session: session) { withAnimation(.easeInOut(duration: 0.25)) { customizing = true } }
                .opacity(customizing ? 0 : 1).allowsHitTesting(!customizing).accessibilityHidden(customizing)
        case .crop: cropControls
        case .tools: tools
        }
    }

    /// Clean Up, Extend and Reframe: each opens a page of its own.
    private var tools: some View {
        HStack(alignment: .top, spacing: 32) {
            ForEach(EditTool.allCases) { t in
                Button { Haptics.light(); withAnimation(.easeInOut(duration: 0.25)) { tool = t } } label: {
                    VStack(spacing: 10) {
                        Image(systemName: t.symbol).font(.system(size: 20)).frame(width: 50, height: 50).background(Color.dialFill, in: .circle)
                        Text(t.title).font(.system(size: 14, weight: .medium)).fixedSize()
                    }
                    .frame(width: 50).contentShape(.rect)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editor.tool.\(t.rawValue)")
            }
        }
        .padding(.top, 18).frame(maxWidth: .infinity)
    }

    private var modes: [Mode] {
        Mode.allCases.filter {
            switch $0 {
            case .video: asset.isVideo
            case .live: session.isLive
            case .portrait: session.hasDepth
            case .styles: !asset.isVideo && (session.nativeStyles || showsStyles || mode == .styles)
            case .filter: !session.nativeStyles || showsFilters || mode == .filter
            case .tools: !asset.isVideo
            default: true
            }
        }
    }

    /// Schmale Kapsel in der Mitte, gewählter Modus mit gelbem Punkt darüber (wie iOS 26).
    private var modeBar: some View {
        ViewThatFits(in: .horizontal) {
            modeButtons
            ScrollView(.horizontal) { modeButtons }
                .scrollIndicators(.hidden)
                .fixedSize(horizontal: false, vertical: true)
                .clipShape(.capsule)
        }
        .glassEffect(.regular, in: .capsule)
        .padding(.horizontal, 8).padding(.bottom, safe.bottom > 0 && !sideways ? 29 : 14)
    }

    private var modeButtons: some View {
        HStack(spacing: 0) {
            ForEach(modes, id: \.self) { m in
                Button {
                    guard mode != m else { return }
                    Haptics.selection()
                    withAnimation(.snappy(duration: 0.25)) { mode = m }
                } label: { modeLabel(m).contentShape(.rect) }
                .buttonStyle(.plain)
                .accessibilityIdentifier("editor.mode.\(m)")
                .accessibilityAddTraits(mode == m ? .isSelected : [])
            }
        }
        .padding(.horizontal, 13)
    }

    /// Measured in Photos (iOS 26): 62 pt high, 47.5 pt apart, centres of mark, symbol and name at 6.5, 23.6 and 44.6 pt.
    /// The chosen one is filled and bright, the others are outlines.
    private func modeLabel(_ m: Mode) -> some View {
        ZStack {
            Image(systemName: "triangle.fill").font(.system(size: 5)).rotationEffect(.degrees(180)).foregroundStyle(.yellow)
                .opacity(mode == m ? 1 : 0).offset(y: -24.5)
            Group {
                if m == .styles { StylesGlyph(on: mode == m) }
                else if m == .tools { ToolsGlyph().stroke(lineWidth: 1.5).frame(width: 21, height: 21) }
                else { Image(systemName: Self.symbol(m, on: mode == m)).font(.system(size: m == .video ? 22 : 19)) }
            }
            .offset(y: -7.4)
            Text(L(m.rawValue)).font(.system(size: 10, weight: .medium)).kerning(0.2).lineLimit(1).fixedSize().offset(y: 13.6)
        }
        .foregroundStyle(mode == m ? Color.primary : .secondary)
        .frame(width: 47.5, height: 62)
    }
    private static func symbol(_ m: Mode, on: Bool) -> String {
        switch m {
        case .video: on ? "video.fill" : "video"
        case .live: "livephoto"
        case .portrait: on ? "f.cursive.circle.fill" : "f.cursive.circle"
        case .adjust: on ? "dial.low.fill" : "dial.low"
        case .filter: "camera.filters"
        case .styles: on ? "square.grid.2x2.fill" : "square.grid.2x2"
        case .crop: "crop.rotate"
        case .tools: ""
        }
    }

    // MARK: Porträt

    private var portraitActive: Bool { session.state.aperture != nil && !session.state.portraitOff }

    /// The lights are shown, not the aperture (they need to know who is in front)
    private var lighting: Bool { portraitPane == .light && session.hasMatte }
    /// As the Camera took it
    private var firstAperture: Double { session.disparity?.aperture ?? 4.5 }
    private func switchPortrait() {
        if session.state.aperture == nil { session.state.aperture = firstAperture; session.state.portraitOff = false }
        else { session.state.portraitOff.toggle() }
    }

    /// As in Photos: the aperture's name and number over its ruler, or the wheel of lights with their strength.
    /// Setting something here switches Portrait on.
    @ViewBuilder private var portraitControls: some View {
        if lighting {
            let light = session.state.light
            VStack(spacing: 0) {
                LightWheel(light: lightValue, active: portraitActive) { scrubbing = $0 }
                TickDial(value: Binding(get: { session.state.strength(light) }, set: { session.state.lightStrength[light] = $0 }),
                         scale: DialScale(range: 0...1, step: 0.025), home: 0.5, enabled: portraitActive && light != .natural, lit: portraitActive, label: light.title) { scrubbing = $0 }
                    .id(light).frame(height: 44)
                    .opacity(light == .natural ? 0 : 1).allowsHitTesting(light != .natural).accessibilityHidden(light == .natural)
                    .animation(.easeInOut(duration: 0.2), value: light)
            }
        } else {
            let f = portraitActive ? session.state.aperture : nil
            VStack(spacing: 27) {
                ZStack {
                    Text("DEPTH").frame(maxWidth: .infinity, alignment: .leading)
                    Text(verbatim: f.map { "ƒ" + FNumber.text($0) } ?? "OFF").font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(scrubbing ? AnyShapeStyle(Color.yellow) : AnyShapeStyle(.secondary))
                        .contentTransition(.opacity).accessibilityIdentifier("editor.aperture")
                }
                .font(.system(size: 13)).kerning(0.3).foregroundStyle(.secondary).padding(.horizontal, 11).frame(height: 22)
                ApertureDial(value: Binding(get: { f }, set: { v in
                    var s = session.state
                    if let v { s.aperture = v }
                    s.portraitOff = v == nil
                    session.state = s
                }), home: firstAperture) { scrubbing = $0 }
                    .frame(height: 44)
            }
            .padding(.top, 28)
        }
    }
    private var lightValue: Binding<PortraitLight> {
        Binding(get: { session.state.light }, set: { l in
            var s = session.state
            s.light = l
            if s.aperture == nil { s.aperture = firstAperture }
            s.portraitOff = false   // Effekt wählen schaltet das Porträt wieder ein (wie Fotos)
            session.state = s
        })
    }

    // MARK: Zuschneiden

    /// Straighten and the two perspectives: a dial of round buttons and the ruler, or the aspect ratios.
    @ViewBuilder private var cropControls: some View {
        if aspects {
            aspectPane
        } else {
            VStack(spacing: 0) {
                DialRow(items: Geo.allCases, shown: $geo, scrubbing: scrubbing, label: { geoDial($0) })
                TickDial(value: geoBinding, scale: geo == .straighten ? DialScale(range: -45...45, step: 1, unit: 0.1) : DialScale(),
                         label: L(geo.rawValue), onEditing: { scrubbing = $0 }, text: { geoText($0, geo) })
                    .id(geo).frame(height: 44).padding(.top, -2)
            }
            .padding(.top, 15).padding(.bottom, 18)
            .onChange(of: geo) { _, _ in levelNote = nil }
        }
    }
    private func geoDial(_ g: Geo) -> some View {
        let v = geoValue(g), full = g == .straighten ? 45.0 : 1
        return ZStack {
            ValueRing(share: v / full, tint: .yellow)
            if geo == g && v != 0 {
                Text(geoText(v, g).replacingOccurrences(of: "°", with: "")).font(.system(size: 17).monospacedDigit())
                    .foregroundStyle(.yellow).minimumScaleFactor(0.7)
            } else {
                Image(systemName: g == .straighten ? "circle.and.line.horizontal.fill"
                      : g == .vertical ? "trapezoid.and.line.vertical.fill" : "trapezoid.and.line.horizontal.fill")
                    .font(.system(size: 18))
            }
        }
        .frame(width: AdjustDial.size, height: AdjustDial.size)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L(g.rawValue)).accessibilityValue(geoText(v, g)).accessibilityAddTraits(geo == g ? [.isButton, .isSelected] : .isButton)
    }
    private func geoValue(_ g: Geo) -> Double {
        switch g {
        case .straighten: session.state.straighten
        case .vertical: session.state.perspV
        case .horizontal: session.state.perspH
        }
    }
    private func geoText(_ v: Double, _ g: Geo) -> String {
        guard g == .straighten else { return String(Int((v * 100).rounded())) }
        return v == v.rounded() ? "\(Int(v))°" : String(format: "%.1f°", v)
    }
    private var geoBinding: Binding<Double> {
        let g = geo
        return Binding(get: { geoValue(g) }, set: { v in
            session.tilt { s in
                switch g {
                case .straighten: s.straighten = v
                case .vertical: s.perspV = v
                case .horizontal: s.perspH = v
                }
            }
        })
    }
    private func level() {
        Haptics.light()
        Task {
            if let a = await session.suggestedStraighten() {
                session.tilt { $0.straighten = max(-45, min(45, a)) }
            } else {
                levelNote = String(localized: "Kein schiefer Horizont gefunden")
                try? await Task.sleep(for: .seconds(2)); levelNote = nil
            }
        }
    }
}

/// Six loops around a middle: Photos' sign for Tools. Apple's own is `apple.intelligence`, which may only stand for Apple Intelligence.
struct ToolsGlyph: Shape {
    func path(in r: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: r.midX, y: r.midY), a = min(r.width, r.height) / 2, b = a * 0.52
        for i in 0..<3 {
            let turn = CGAffineTransform(translationX: c.x, y: c.y).rotated(by: .pi / 2 + CGFloat(i) * .pi / 3)
            p.addPath(Path(roundedRect: CGRect(x: -a, y: -b, width: 2 * a, height: 2 * b), cornerRadius: b, style: .continuous).applying(turn))
        }
        return p
    }
}

/// Photos' "Appearance" in the editor's menu: only the editor changes, not the app.
enum EditorLook: String, CaseIterable, Identifiable {
    case system, dark, light
    static let key = "editor.appearance"
    var id: String { rawValue }
    var title: String { switch self { case .system: "System"; case .dark: "Dark"; case .light: "Light" } }
    /// Never nil: the viewer around the editor is always dark, so "System" has to be asked for
    @MainActor var scheme: ColorScheme {
        switch self {
        case .dark: .dark
        case .light: .light
        case .system: AppTheme.saved.scheme ?? (AppWindow.systemStyle == .light ? .light : .dark)
        }
    }
}

// MARK: - Anpassen

/// Wie Fotos: der Knopf in der Mitte ist der aktive Regler. Wischen wählt, Tippen auf die Mitte schaltet aus/ein,
/// beim Schieben verschwindet alles außer dem aktiven Knopf und dem Lineal.
private struct AdjustPane: View {
    let session: EditSession
    @Binding var shown: DialItem
    @Binding var scrubbing: Bool

    /// Heights as in Photos: 18 to the buttons (50.7), the ruler's frame right below, 18 to the mode bar
    var body: some View {
        let s = session.state
        VStack(spacing: 0) {
            DialRow(items: DialItem.all, shown: $shown, scrubbing: scrubbing, press: press) { d in
                AdjustDial(item: d, state: s, centered: d == shown)
            }
            TickDial(value: binding(shown), scale: DialScale(range: shown.range), enabled: isOn(shown), label: shown.title) { scrubbing = $0 }
                .id(shown).frame(height: 44).padding(.top, -2)
        }
        .padding(.top, 15).padding(.bottom, 18)
    }

    /// The button in the middle
    private func press(_ d: DialItem) {
        switch d {
        case .auto: Haptics.light(); session.toggleAuto()
        case .adjust(let a):
            // Wie Apple: nur ein Regler mit Wert lässt sich aus- und wieder einschalten
            guard session.state.storedValue(a) != 0 else { return }
            Haptics.light()
            if session.state.disabled.contains(a) { session.state.disabled.remove(a) } else { session.state.disabled.insert(a) }
        }
    }
    private func isOn(_ d: DialItem) -> Bool {
        switch d {
        case .auto: session.state.auto
        case .adjust(let a): !session.state.disabled.contains(a)
        }
    }
    private func binding(_ d: DialItem) -> Binding<Double> {
        switch d {
        case .auto:
            Binding(get: { session.state.autoStrength },
                    set: { if !session.state.auto { session.toggleAuto() }; session.state.autoStrength = $0 })
        case .adjust(let a):
            Binding(get: { session.state.storedValue(a) },
                    set: { v in
                        var s = session.state
                        s.disabled.remove(a)
                        // back at 0 with nothing from Auto: as if never touched
                        if v == 0 && s.autoValue(a) == 0 { s.values[a] = nil } else { s.values[a] = v }
                        session.state = s
                    })
        }
    }
}

// MARK: - Filter

/// Photos' filter wheel: the framed tile in the middle is the chosen one, the others stand close together and get narrower
/// towards the edges; the name above, the ruler below (not for Original).
private struct FilterPane: View {
    let session: EditSession
    @Binding var scrubbing: Bool
    @State private var current: PhotoFilter?
    @State private var placed = false
    @State private var width: CGFloat = 390
    /// Measured in Photos: tiles 50 × 52, 2 apart, the frame of the chosen one 58
    private static let tile = CGSize(width: 50, height: 52), frame: CGFloat = 58
    /// Radius of the wheel the tiles lie on
    private nonisolated static let radius: CGFloat = 225
    /// Not `.scrollView`: that one begins behind the content margin
    private nonisolated static let space = "filter wheel"

    var body: some View {
        let chosen = session.state.filter
        VStack(spacing: 0) {
            Circle().fill(.primary).frame(width: 5, height: 5).opacity(chosen == .original || session.state.filterAmount != 1 ? 1 : 0)
                .padding(.top, 5.5).padding(.bottom, 4.5)
            ScrollView(.horizontal) {
                HStack(spacing: 2) {
                    ForEach(PhotoFilter.allCases, id: \.self) { f in       // the id has to be of `current`'s type, else a swipe chooses nothing
                        Button { withAnimation(.snappy) { current = f } } label: { tile(f, on: f == chosen) }
                            .buttonStyle(.plain)
                            .accessibilityLabel(f.title).accessibilityAddTraits(f == chosen ? .isSelected : [])
                            .opacity(scrubbing && f != chosen ? 0 : 1)
                            .visualEffect { [width] c, p in
                                let d = p.frame(in: .named(Self.space)).midX - width / 2
                                let angle = max(-CGFloat.pi / 2, min(.pi / 2, d / Self.radius))
                                return c.scaleEffect(x: max(0.05, cos(angle))).offset(x: Self.radius * sin(angle) - d)
                            }
                            .zIndex(f == chosen ? 1 : 0)
                    }
                }
                .scrollTargetLayout()
                .frame(height: Self.frame)
            }
            .contentMargins(.horizontal, max(0, (width - Self.tile.width) / 2), for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .scrollTargetBehavior(.viewAligned)
            .scrollPosition(id: $current, anchor: .center)
            .scrollIndicators(.hidden)
            .scrollDisabled(scrubbing)
            .coordinateSpace(.named(Self.space))
            .onScrollPhaseChange { _, p in if placed { session.interacting = p != .idle } }     // one undo step per swipe
            .frame(height: Self.frame)
            .mask(LinearGradient(stops: [.init(color: .clear, location: 0.04), .init(color: .black, location: 0.1),
                                         .init(color: .black, location: 0.9), .init(color: .clear, location: 0.96)], startPoint: .leading, endPoint: .trailing))
            // always there, so the photo above does not change its size with the first filter
            TickDial(value: Binding(get: { session.state.filterAmount }, set: { session.state.filterAmount = $0 }), scale: DialScale(range: 0...1), home: 1,
                     enabled: chosen != .original, label: chosen.title) { scrubbing = $0 }
                .id(chosen).frame(height: 44).padding(.top, -4)
                .opacity(chosen == .original ? 0 : 1).allowsHitTesting(chosen != .original).accessibilityHidden(chosen == .original)
        }
        .padding(.bottom, 18)
        .onChange(of: current) { _, f in
            guard placed, let f, f != session.state.filter else { return }
            Haptics.selection()
            var s = session.state
            s.filter = f; s.filterAmount = 1
            session.state = s
        }
        .onChange(of: chosen) { _, f in if current != f { withAnimation(.snappy) { current = f } } }      // undo
        .onAppear { let start = chosen; Task { @MainActor in current = start; try? await Task.sleep(for: .milliseconds(150)); placed = true } }
        .task { await session.renderFilterThumbs() }
    }
    private func tile(_ f: PhotoFilter, on: Bool) -> some View {
        Color.appFill2
            .overlay { if let image = session.filterThumbs[f] { Image(uiImage: image).resizable().scaledToFill() } }
            .frame(width: on ? Self.frame : Self.tile.width, height: on ? Self.frame : Self.tile.height)
            .clipShape(.rect(cornerRadius: on ? 7 : 0))
            .overlay { if on { RoundedRectangle(cornerRadius: 7).strokeBorder(Color.primary, lineWidth: 3) } }
            .frame(width: Self.tile.width, height: Self.frame)
            .contentShape(.rect)
    }
}

// MARK: - Live Photo

/// Photos' frame viewer: all pictures of the motion in a grey track, a white frame around the one that is shown, a dot over
/// the photo itself. Another one is only looked at until "Make Key Photo" is tapped.
private struct LivePane: View {
    let session: EditSession
    @Binding var scrubbing: Bool
    @GestureState private var touched = false
    /// Measured in Apple's pictures of the editor
    private static let height: CGFloat = 51, side: CGFloat = 18

    var body: some View {
        GeometryReader { g in viewer(g.size.width) }
            .frame(height: Self.height).padding(.horizontal, 15)
            // where the rulers of the other pages are, just above the tabs, with room for "Make Key Photo" over it
            .padding(.top, 58).padding(.bottom, 22)
            .task { await session.loadLive() }
    }

    private func release(_ key: Double) {
        guard scrubbing else { return }
        session.interacting = false; scrubbing = false
        if session.peek == key { session.peek = nil }
    }
    private func viewer(_ width: CGFloat) -> some View {
        let w = max(1, width - 2 * Self.side), d = max(session.liveDuration, 0.01), n = CGFloat(max(1, session.liveFrames.count))
        let size = session.photoSize, frame = max(30, min(66, 45 * size.width / max(1, size.height)))
        let key = session.state.keyFrame ?? session.liveStill, shown = session.peek ?? key
        func x(_ t: Double) -> CGFloat { Self.side + frame / 2 + CGFloat(max(0, min(1, t / d))) * (w - frame) }
        return ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 4).fill(Color(.systemGray3))
            HStack(spacing: 0) {
                ForEach(Array(session.liveFrames.enumerated()), id: \.offset) { _, f in
                    Image(uiImage: f).resizable().scaledToFill().frame(width: w / n, height: 41).clipped()
                }
            }
            .frame(width: w, height: 41).background(Color.appFill2).offset(x: Self.side, y: 5)
            .opacity(session.state.liveOff == true ? 0.45 : 1)
            if session.liveFrames.isEmpty {
                // until the motion is there: the photo itself, blurred, like Photos
                if let p = session.preview {
                    HStack(spacing: 0) { ForEach(0..<12, id: \.self) { _ in Image(uiImage: p).resizable().scaledToFill().frame(width: w / 12, height: 41).blur(radius: 4).clipped() } }
                        .frame(width: w, height: 41).clipped().opacity(0.7).offset(x: Self.side, y: 5)
                }
            } else {
                Group {
                    if session.hasDepth {
                        Image(systemName: "f.cursive.circle.fill").resizable().scaledToFit().foregroundStyle(.primary).frame(width: 11, height: 11)
                    } else { Circle().fill(.primary).frame(width: 6, height: 6) }
                }
                .position(x: x(session.liveStill), y: -11.5).accessibilityHidden(true)
                RoundedRectangle(cornerRadius: 4).strokeBorder(.white, lineWidth: 2.5).shadow(color: .black.opacity(0.35), radius: 1.5)
                    .frame(width: frame, height: 47).position(x: x(shown), y: Self.height / 2)
            }
        }
        .frame(width: width, height: Self.height)
        .contentShape(Rectangle().inset(by: -8))
        .gesture(DragGesture(minimumDistance: 0)
            .updating($touched) { _, on, _ in on = true }
            .onChanged { v in
                guard !session.liveFrames.isEmpty else { return }
                if !scrubbing { scrubbing = true }
                session.interacting = true
                // in steps of a frame: that is what can be told apart, and felt; it catches at the photo itself
                var t = (Double(max(0, min(1, (v.location.x - Self.side - frame / 2) / max(1, w - frame)))) * d * 30).rounded() / 30
                t = min(t, max(0, d - 0.04))
                if abs(x(t) - x(session.liveStill)) < 5 { t = session.liveStill }
                if t != session.peek { Haptics.selection(); session.peek = t }
            }
            .onEnded { _ in release(key) })
        .onChange(of: touched) { _, on in if !on { release(key) } }        // also when the system took the finger away
        .accessibilityElement(children: .ignore).accessibilityLabel("Key Photo").accessibilityIdentifier("editor.live.frames")
        .accessibilityValue(session.liveFrames.isEmpty ? "Loading" : session.state.keyFrame == nil ? "Original" : String(format: "%.1f s", key))
        .overlay {
            if let p = session.peek, p != key, !scrubbing {
                Button { Haptics.rigid(); withAnimation(.snappy) { session.setKeyFrame(session.isStill(p) ? nil : p) } } label: {
                    Text("Make Key Photo").font(.system(size: 17)).foregroundStyle(.primary).fixedSize().padding(.horizontal, 12).frame(height: 44)
                        .background(alignment: .bottom) { Bubble().fill(.regularMaterial).frame(height: 53).offset(y: 9) }
                }
                .buttonStyle(.plain).accessibilityIdentifier("editor.live.key")
                .position(x: max(78, min(width - 78, x(p))), y: -40)
                .transition(.opacity)
            }
        }
        .animation(.easeOut(duration: 0.15), value: session.peek != nil && !scrubbing)
        .onDisappear { if scrubbing { scrubbing = false } }
    }

    /// Rounded, with a point below (9 high)
    private struct Bubble: Shape {
        func path(in r: CGRect) -> Path {
            var p = Path(roundedRect: CGRect(x: r.minX, y: r.minY, width: r.width, height: r.height - 9), cornerRadius: 15, style: .continuous)
            p.move(to: CGPoint(x: r.midX - 10, y: r.maxY - 9.5)); p.addLine(to: CGPoint(x: r.midX, y: r.maxY)); p.addLine(to: CGPoint(x: r.midX + 10, y: r.maxY - 9.5))
            p.closeSubpath()
            return p
        }
    }
}
