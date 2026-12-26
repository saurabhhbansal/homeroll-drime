import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import Vision
import AVFoundation
import Photos
import PencilKit

/// „Bearbeitungen kopieren / einsetzen“ wie Fotos (REA: PUPhotoEditCopyEdits / PastingEdits): nur Licht, Farbe,
/// Filter und Stil wandern mit – Zuschnitt, Markierungen, Bereinigen, Schlüsselbild und Tiefe gehören zum einzelnen Foto.
enum EditClipboard {
    private static let key = "edit.clipboard"

    static var current: EditState? {
        UserDefaults.standard.data(forKey: key).flatMap { try? JSONDecoder().decode(EditState.self, from: $0) }
    }
    static var hasEdits: Bool { current != nil }

    /// Nur die übertragbaren Teile merken; false = nichts Übertragbares (nur Zuschnitt o. Ä.).
    @discardableResult
    static func copy(_ s: EditState) -> Bool {
        var c = EditState()
        c.values = s.values; c.auto = s.auto; c.autoStrength = s.autoStrength; c.disabled = s.disabled
        c.filter = s.filter; c.filterAmount = s.filterAmount
        c.style = s.style; c.styleTone = s.styleTone; c.styleColor = s.styleColor; c.stylePalette = s.stylePalette
        c.styleTexture = s.styleTexture; c.styleGrain = s.styleGrain
        c.curves = s.curves; c.levels = s.levels; c.selective = s.selective
        guard c.hasColor || c.auto else { return false }
        UserDefaults.standard.set(try? JSONEncoder().encode(c), forKey: key)
        return true
    }

    /// Übertragbare Teile in `s` übernehmen; Auto rechnet für das Zielbild neu.
    static func apply(_ c: EditState, to s: inout EditState, autoValues: [Adjust: Double]) {
        s.values = c.values; s.auto = c.auto; s.autoStrength = c.autoStrength; s.disabled = c.disabled
        s.filter = c.filter; s.filterAmount = c.filterAmount
        s.style = c.style; s.styleTone = c.styleTone; s.styleColor = c.styleColor; s.stylePalette = c.stylePalette
        s.styleTexture = c.styleTexture; s.styleGrain = c.styleGrain
        s.curves = c.curves; s.levels = c.levels; s.selective = c.selective
        s.autoValues = c.auto ? autoValues : [:]
    }

    /// Einsetzen auf mehrere Fotos: jedes wird wie im Editor gerechnet und als bearbeitete Fassung gestapelt.
    @MainActor
    static func paste(on assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        guard let clip = current else { return }
        let photos = assets.filter(\.isImage)
        var done = 0
        for (i, a) in photos.enumerated() {
            app.busy = photos.count == 1 ? String(localized: "Bearbeitungen werden eingesetzt …") : String(localized: "Bearbeitungen einsetzen … \(i + 1) von \(photos.count)")
            let session = EditSession(asset: a)
            await session.load(show: false)
            guard session.error == nil, session.base != nil else { continue }
            EditClipboard.apply(clip, to: &session.state, autoValues: clip.auto ? await session.suggestAuto() : [:])
            if (try? await session.save()) != nil { done += 1 }
        }
        app.busy = nil
        await timeline.reload()
        app.toast(done == 0 ? String(localized: "Bearbeitungen konnten nicht eingesetzt werden")
                  : done == 1 ? String(localized: "Bearbeitungen eingesetzt") : String(localized: "Bearbeitungen auf \(done) Fotos eingesetzt"))
    }

    /// „Bearbeitungen kopieren“ aus Mediathek/Einzelansicht: gespeicherten Stand des Fotos holen.
    @MainActor
    static func copy(from a: Asset, app: AppModel) async {
        let session = EditSession(asset: a)
        await session.load(show: false)
        app.toast(copy(session.state) ? String(localized: "Bearbeitungen kopiert") : String(localized: "Dieses Foto hat keine Licht- oder Farbbearbeitungen"))
    }
}

/// One photo or video in the editor: its settings, the rendered preview, undo, and saving.
/// Edits a PhotoKit input in place, or saves a new photo from the full-size current rendition.
@MainActor @Observable
final class EditSession {
    let asset: Asset
    var state = EditState() { didSet { if state != oldValue { stateChanged() } } }
    private(set) var initial = EditState()
    private(set) var history = EditHistory(EditState())
    /// A finger is on a dial, the crop frame or a filmstrip: one undo step at the end, smaller previews meanwhile.
    var interacting = false {
        didSet {
            guard interacting != oldValue, !interacting else { return }
            commitSoon(); setNeedsRender()
        }
    }

    // What the screen shows
    /// The edited photo (while loading: the picture the viewer already had)
    private(set) var preview: UIImage?
    /// Same crop without colour changes, for holding the photo to compare
    private(set) var original: UIImage?
    /// The whole photo, not turned or cropped, with colours: the crop view places it itself
    private(set) var flat: UIImage?
    /// Crop is on screen. Follows `wantsCrop` as soon as the matching picture is ready, so nothing jumps.
    private(set) var cropShown = false
    var wantsCrop = false { didSet { if wantsCrop != oldValue { if wantsCrop { startCrop() }; setNeedsRender() } } }
    private(set) var filterThumbs: [PhotoFilter: UIImage] = [:]
    /// Without colour; the strip of styles tints it
    private(set) var styleThumb: UIImage?
    /// Taken with Photographic Styles: Photos then offers Styles instead of Filters
    private(set) var nativeStyles = false
    /// What was set for a style, for when it is chosen again
    @ObservationIgnored private var styleLooks: [PhotoStyle: StyleLook] = [:]
    private(set) var ready = false
    private(set) var saving = false
    private(set) var error: String?

    /// Unedited picture the preview is calculated from (up to 2880 px; the key frame or the current video frame)
    private(set) var base: CIImage?
    var photoSize: CGSize { base.map { state.canvasSize($0.extent.size) } ?? CGSize(width: 3, height: 2) }

    /// Tiefenkarte (Porträtfotos) – dann gibt es „Porträt“
    private(set) var disparity: DepthMaps?
    var hasDepth: Bool { disparity != nil && !state.isExtended }
    /// Porträtlicht braucht die Personen-Maske (Bühne/High-Key stellen die Person frei)
    var hasMatte: Bool { disparity?.matte != nil }

    /// Live Photo: Standbilder des Videos (Auswahlleiste) und Länge
    private(set) var liveFrames: [UIImage] = []
    private(set) var liveDuration: Double = 0
    /// Second of the live video the photo itself was taken at
    private(set) var liveStill: Double = 0
    /// A frame that is only looked at: it becomes the key photo with "Make Key Photo"
    var peek: Double? { didSet { if peek != oldValue { setNeedsRender() } } }
    var isLive: Bool { asset.isLivePhoto || Self.sample }
    #if DEBUG
    /// Tests: a photo with depth and motion, which the simulator does not have
    static let sample = ProcessInfo.processInfo.environment["HR_EDIT_SAMPLE"] == "1"
    #else
    static let sample = false
    #endif
    @ObservationIgnored private var liveFile: URL?
    @ObservationIgnored private var photoBase: CIImage?
    /// Second of the live video `base` shows now (nil = the photo)
    @ObservationIgnored private var shownKeyFrame: Double?

    /// Videos: player, filmstrip, trim
    let video: EditVideo?

    /// Drime-only items: edits are saved as a new item
    private(set) var savesCopy = false
    @ObservationIgnored private var originalID: String
    @ObservationIgnored private var isCopy = false
    @ObservationIgnored private var stackID: String?
    private var hadEdits = false
    /// On this iPhone: Photos' own editing input (original + our earlier settings)
    @ObservationIgnored private var photoInput: PhotoEdits.Input?
    let renderer = EditRenderer()
    @ObservationIgnored private let alive = Alive("EditSession")

    init(asset: Asset) {
        self.asset = asset; originalID = asset.id
        // there at once: the photo flies from the viewer to its place in the editor
        preview = ImageCache.shared.get("\(asset.id)-preview") ?? ImageCache.shared.placeholder(asset.id)
        video = asset.isVideo ? EditVideo() : nil
    }

    var canRestore: Bool { isCopy || hadEdits }
    var changed: Bool { state != initial }

    // MARK: Load

    /// show=false: only the settings and the picture (copy and paste of edits), nothing for the screen.
    func load(show: Bool = true) async {
        guard base == nil else { return }
        let media = MediaSource.shared
        if show, let cached = await ImageCache.shared.load(asset.id, .preview), base == nil { preview = cached }
        if media.item(asset.id) == nil { await PhotoIndex.shared.settled() }
        guard !media.isShared(asset.id) else { return fail(LocalServer.Failure.readOnly.localizedDescription) }
        if let video { await loadVideo(video) } else { await loadPhoto() }
        guard error == nil, let base, !Task.isCancelled else { return }
        state.upgradeGeometry(base.extent.size)
        if state.auto && state.autoValues.isEmpty { state.autoValues = await suggestAuto() }
        if state.hasPortrait { await loadDepth() }
        initial = state; history = EditHistory(state)
        guard show else { return }
        await render()
        guard preview != nil else { return fail(String(localized: "Bild konnte nicht berechnet werden")) }
        ready = true
        if disparity == nil { await loadDepth() }
    }

    /// "Change Filter" for "Undo Change Filter"
    var undoName: String? {
        guard marks.isEmpty else { return nil }
        if history.committed != state { return EditState.change(history.committed, state) }
        return history.undoSteps.last.flatMap { EditState.change($0, history.committed) }
    }
    var redoName: String? { history.redoSteps.last.flatMap { EditState.change(history.committed, $0) } }

    private func fail(_ text: String) { if !Task.isCancelled { error = text } }

    private func loadPhoto() async {
        let media = MediaSource.shared
        if let a = media.phAsset(asset.id), a.canPerform(.content),
           let input = await PhotoEdits.input(a), let url = input.url, let image = await PhotoEdits.preview(url) {
            // Only reapply our adjustments to PhotoKit's editing input, never to the already rendered preview.
            photoInput = input
            hadEdits = await PhotoEdits.hasEdits(a)
            if let st = input.state { state = st }
            nativeStyles = await Self.hasStyles(url) || Self.sample
            base = image; photoBase = image
            return
        }
        // Drime-only items and local photos without a usable editing input are edited as copies.
        savesCopy = true
        let api = ImmichClient.shared
        if media.item(asset.id)?.isLocal == false,
           let meta = await api.metadata(asset.id, key: "fotos.edit"), let orig = meta["originalId"] as? String {
            originalID = orig; isCopy = true
            if let js = meta["state"] as? String, let d = js.data(using: .utf8), let s = try? JSONDecoder().decode(EditState.self, from: d) { state = s }
            stackID = (try? await api.asset(asset.id))?.stack?.id
        }
        guard let image = await PhotoEdits.currentPreview(originalID) else { return fail(String(localized: "Bild konnte nicht geladen werden")) }
        base = image; photoBase = image
    }

    private func loadVideo(_ v: EditVideo) async {
        let media = MediaSource.shared
        var source: AVAsset?
        if let a = media.phAsset(asset.id), a.canPerform(.content), let input = await PhotoEdits.videoInput(a) {
            photoInput = input
            hadEdits = await PhotoEdits.hasEdits(a)
            // our own earlier edit: go on from its settings, on the unedited video
            if let st = input.state, let av = input.input.audiovisualAsset { state = st; source = av }
        }
        savesCopy = photoInput == nil
        if source == nil { source = await media.avAsset(asset.id) }
        if source == nil, let f = try? await media.namedOriginal(asset.id, edited: true) {
            if f.temporary { temporary.append(f.url) }
            source = AVURLAsset(url: f.url)     // Photos hands out Apple's slo-mo only as a composition: take the file
        }
        guard let source, await v.load(source, trim: state.video) else { return fail("This video can’t be loaded right now.") }
        v.still = { [weak self] in await self?.useVideoFrame() }
        base = await v.frame()
        v.follow(state)
        if base == nil { fail(String(localized: "Bild konnte nicht geladen werden")) }
    }

    /// The frame under the playhead becomes the picture Adjust, Filters and Crop work with.
    private func useVideoFrame() async {
        guard let img = await video?.frame() else { return }
        base = img; baseRevision += 1; setNeedsRender()
    }

    /// Porträtfotos haben im Original eine Tiefenkarte (HEIC) – nur dann zeigt der Editor „Porträt“.
    /// A Drime original is never downloaded just to look for one.
    private func loadDepth() async {
        guard asset.isImage else { return }
        #if DEBUG
        if Self.sample, let e = base?.extent {
            // somebody in the middle, near; everything else far away
            func spot(_ r: CGFloat) -> CIImage {
                CIFilter(name: "CIRadialGradient", parameters: [kCIInputCenterKey: CIVector(x: 100, y: 100), "inputRadius0": r, "inputRadius1": r * 1.15,
                                                               "inputColor0": CIColor.white, "inputColor1": CIColor.black])!.outputImage!.cropped(to: CGRect(x: 0, y: 0, width: 200, height: 200 * e.height / e.width))
            }
            var maps = DepthMaps(disparity: spot(45), matte: spot(45))
            maps.faces = [DepthMaps.Face(box: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), upright: true)]
            maps.aperture = 2.8
            disparity = maps
            setNeedsRender()
            return
        }
        #endif
        var data: Data?
        if let url = photoInput?.url { data = try? Data(contentsOf: url, options: .mappedIfSafe) }
        else if state.hasPortrait { data = try? await fullResolutionData() }     // a copy that already uses it
        guard let file = data, var maps = await EditWork.run({ DepthMaps(data: file) }) else { return }
        // Portrait light and the focus need the faces; looked for once, in Vision's own queue
        if let base = photoBase, let cg = await small(base, 800) {
            maps.faces = await VisionWork.run(.userInitiated) {
                let req = VNDetectFaceRectanglesRequest()
                try? VNImageRequestHandler(cgImage: cg).perform([req])
                return (req.results ?? []).map { DepthMaps.Face(box: $0.boundingBox, upright: abs($0.roll?.doubleValue ?? 0) < .pi / 3) }
            }
        }
        disparity = maps
        setNeedsRender()
    }
    private func small(_ img: CIImage, _ edge: CGFloat) async -> CGImage? {
        let r = renderer, k = min(1, edge / max(img.extent.width, img.extent.height))
        return await EditWork.run { r.cgImage(img.transformed(by: CGAffineTransform(scaleX: k, y: k))) }
    }

    /// Match the preview's source at full resolution, also for copies of photos edited elsewhere.
    private func fullResolutionData() async throws -> Data {
        if let url = photoInput?.url {
            return try Data(contentsOf: url, options: .mappedIfSafe)      // only mapped: read while rendering
        }
        return try await MediaSource.shared.originalData(originalID, edited: true)
    }

    /// Files made only for this editor (what a killed app leaves behind is swept at the next launch, see TempFiles)
    @ObservationIgnored private var temporary: [URL] = []
    /// The editor is gone from the screen.
    func close() {
        video?.stop()
        ready = false
        for f in temporary { try? FileManager.default.removeItem(at: f) }
        temporary = []; liveFile = nil
        AIPatchStore.delete(made.subtracting(kept)); made = []
    }

    // MARK: Undo

    @ObservationIgnored private var commitPending = false
    /// After the current action, so a button that sets three values is one step.
    private func commitSoon() {
        guard !commitPending else { return }
        commitPending = true
        Task {
            commitPending = false
            if ready, !interacting { history.commit(state) }
        }
    }
    private func stateChanged() {
        if !interacting { commitSoon() }
        setNeedsRender()
        video?.follow(state)
    }
    var canUndo: Bool { !marks.isEmpty || history.canUndo || history.committed != state }
    func undo() {
        guard marks.isEmpty else { marks.removeLast(); return }
        if let s = history.undo(from: state) { state = s }
    }
    func redo() { if let s = history.redo() { state = s } }

    // MARK: Preview

    @ObservationIgnored private(set) var rendering = false
    @ObservationIgnored private var renderAgain = false
    @ObservationIgnored private var baseRevision = 0
    @ObservationIgnored private var stage: (key: EditState, edge: CGFloat, revision: Int, depth: Bool, image: EditRenderer.Prepared)?
    @ObservationIgnored private var flatKey: (look: EditState, revision: Int, depth: Bool)?

    /// One render at a time, always the newest settings: a moving finger never queues up old pictures.
    private func setNeedsRender() {
        guard ready else { return }
        if rendering { renderAgain = true; return }
        rendering = true
        Task { await renderAll() }
    }

    private func render() async {
        guard !rendering else { renderAgain = true; return }
        rendering = true
        await renderAll()
    }
    /// `rendering` is set by the caller, at once: whoever waits for the picture must not come before the first line here.
    private func renderAll() async {
        repeat {
            renderAgain = false
            await showKeyFrame()
            if wantsCrop { await renderFlat(); if wantsCrop { cropShown = true } }
            else { await renderPreview(); if !wantsCrop { cropShown = false } }
        } while renderAgain
        rendering = false
    }

    private func renderPreview() async {
        guard let base else { return }
        var s = state
        if marking { s.perspV = 0; s.perspH = 0 }       // what is marked must be where the finger is
        if shownKeyFrame != s.keyFrame {                // another frame is only looked at: what was cleaned up and its depth belong to the photo
            if s.isExtended { s.resetGeometry() }
            s.patches = nil; s.portraitOff = true
        }
        let r = renderer, d = disparity, edge: CGFloat = interacting ? 1100 : 1600
        let key = s.geometryOnly
        if stage?.key != key || stage?.edge != edge || stage?.revision != baseRevision || stage?.depth != (d != nil) {
            let revision = baseRevision
            let now = s
            let p = await EditWork.run { () -> EditRenderer.Prepared in
                var p = r.prepare(base, now, disparity: d, edge: edge)
                p.image = p.image.insertingIntermediate(cache: true)     // kept on the GPU while only colours change
                return p
            }
            stage = (key, edge, revision, d != nil, p)
            original = nil
        }
        guard let p = stage?.image else { return }
        let look = s
        if let cg = await EditWork.run({ r.cgImage(r.finish(p, look)) }) { preview = UIImage(cgImage: cg) }
    }

    private func renderFlat() async {
        guard let base else { return }
        let look = state.lookOnly, r = renderer, d = disparity
        guard flat == nil || flatKey?.look != look || flatKey?.revision != baseRevision || flatKey?.depth != (d != nil) else { return }
        let revision = baseRevision
        let cg = await EditWork.run { r.cgImage(r.finish(r.prepare(base, look, disparity: d, edge: 1600, geometry: false), look)) }
        guard let cg else { return }
        flat = UIImage(cgImage: cg); flatKey = (look, revision, d != nil)
    }

    /// The unedited colours in the same crop, made when they are first asked for.
    func loadOriginal() async {
        guard original == nil, let p = stage?.image else { return }
        let r = renderer
        if let cg = await EditWork.run({ r.cgImage(p.image) }) { original = UIImage(cgImage: cg) }
    }

    /// The edited picture without its drawing: Markup shows the drawing itself, on top.
    func canvasForMarkup() async -> UIImage? {
        guard let p = stage?.image else { return preview }
        let r = renderer, s = state
        return await EditWork.run { r.cgImage(r.finish(p, s, markup: false)) }.map { UIImage(cgImage: $0) }
    }

    /// The existing drawing for Markup, moved along if the crop has changed since it was made.
    func drawing(in target: EditState? = nil) -> (data: Data, canvas: CGSize)? {
        let s = target ?? state, size = photoSize
        guard let data = s.markup, let canvas = s.markupCanvas, canvas.width > 0, canvas.height > 0 else { return nil }
        guard let m = s.markupFrame, m != s.currentMarkupFrame, let d = try? PKDrawing(data: data) else { return (data, canvas) }
        var old = s
        old.crop = m.crop; old.angle = m.angle; old.mirrored = m.mirrored; old.straighten = m.straighten
        let f = old.cropFrame(size), g = s.cropFrame(size)
        guard g.a > 0, g.b > 0 else { return (data, canvas) }
        let from = EditState.placement(crop: m.crop, angle: m.angle, mirrored: m.mirrored, straighten: m.straighten, size)
        let to = EditState.placement(crop: s.crop, angle: s.angle, mirrored: s.mirrored, straighten: s.straighten, size)
        let k = 1000 / (2 * g.a)
        let t = Affine.scale(2 * f.a / Double(canvas.width), 2 * f.b / Double(canvas.height)).then(from.inverse).then(to).then(.scale(k, k))
        let moved = d.transformed(using: CGAffineTransform(a: t.a, b: t.b, c: t.c, d: t.d, tx: t.tx, ty: t.ty))
        return (moved.dataRepresentation(), CGSize(width: 1000, height: 2 * g.b * k))
    }

    @ObservationIgnored private var thumbKey: EditState?
    /// Filter tiles show the photo as it is now (crop, adjustments), one after the other.
    func renderFilterThumbs() async {
        guard let base else { return }
        var s = state; s.filter = .original; s.filterAmount = 1; s.markup = nil; s.video = nil
        guard thumbKey != s else { return }
        let r = renderer, d = disparity, now = s
        let small = await EditWork.run { r.prepare(base, now, disparity: d, edge: 220) }
        for f in PhotoFilter.allCases {
            var t = s; t.filter = f
            let look = t
            let cg = await EditWork.run { r.cgImage(r.finish(small, look)) }
            guard !Task.isCancelled else { return }
            if let cg { filterThumbs[f] = UIImage(cgImage: cg) }
        }
        thumbKey = s
    }
    @ObservationIgnored private var styleThumbOf: (patches: [AIPatch]?, revision: Int)?
    func renderStyleThumb() async {
        guard let base, styleThumb == nil || styleThumbOf?.patches != state.patches || styleThumbOf?.revision != baseRevision else { return }
        var look = EditState(); look.style = .mutedBW
        var plain = EditState(); plain.patches = state.patches
        let r = renderer, now = plain, grey = look, revision = baseRevision
        if let cg = await EditWork.run({ r.cgImage(r.finish(r.prepare(base, now, edge: 180), grey)) }) {
            styleThumb = UIImage(cgImage: cg); styleThumbOf = (now.patches, revision)
        }
    }
    func choose(_ st: PhotoStyle) {
        guard st != state.style else { return }
        styleLooks[state.style] = StyleLook(state)
        let look = styleLooks[st] ?? StyleLook()
        var s = state
        s.style = st; s.styleTone = look.tone; s.styleColor = look.color; s.stylePalette = look.palette
        state = s
    }
    func resetStyle() {
        var s = state
        s.styleTone = 0; s.styleColor = 0; s.stylePalette = 1; s.styleTexture = 0; s.styleGrain = 0
        state = s
    }
    /// The Camera leaves a map of the style in the file; its name stands in the first kilobytes.
    private nonisolated static func hasStyles(_ url: URL) async -> Bool {
        await Task.detached(priority: .userInitiated) {
            guard let f = try? FileHandle(forReadingFrom: url) else { return false }
            defer { try? f.close() }
            guard let head = try? f.read(upToCount: 128 * 1024) else { return false }
            return head.range(of: Data("photo:aux:styledeltamap".utf8)) != nil
        }.value
    }

    // MARK: Auto

    /// For the photo as it is now: without what Clean Up took away
    func suggestAuto() async -> [Adjust: Double] {
        guard let base else { return [:] }
        let r = renderer, s = state, d = disparity
        return await EditWork.run { r.autoValues(for: r.patched(base, s, d)) }
    }
    /// What the suggestion in the settings was made for (nil = saved earlier)
    @ObservationIgnored private var autoFor: (patches: [AIPatch]?, keyFrame: Double?)?

    /// Auto on or off, at once. The suggestion follows a moment later (it looks for faces) and belongs to the same undo step.
    func toggleAuto() {
        state.auto.toggle()
        guard state.auto, autoFor == nil || autoFor?.patches != state.patches || autoFor?.keyFrame != state.keyFrame else { return }
        later {
            while self.state.auto {
                let of = (patches: self.state.patches, keyFrame: self.state.keyFrame)
                let v = await self.suggestAuto()
                // cleaned, or another frame chosen meanwhile: once more, for the photo as it is now
                guard self.state.patches == of.patches, self.state.keyFrame == of.keyFrame else { continue }
                guard self.state.auto else { return }
                let done = self.history.committed == self.state
                self.autoFor = of
                self.state.autoValues = v
                if done { self.history.amend(self.state) }
                return
            }
        }
    }

    /// Settings that are still being worked out, one after the other
    @ObservationIgnored private var pending: Task<Void, Never>?
    private func later(_ work: @escaping @MainActor () async -> Void) {
        let before = pending
        pending = Task { await before?.value; await work() }
    }
    /// Before anything is saved: what was just touched (Auto, Paste) belongs to it, even if Done followed at once.
    private func settled() async {
        while let p = pending { await p.value; if pending == p { pending = nil } }
    }

    /// false = nothing to correct in this photo
    func setRedEye(_ on: Bool) async -> Bool {
        guard on else { state.redEye = nil; return true }
        guard let base else { return false }
        let r = renderer, s = state, d = disparity
        guard await EditWork.run({ r.withoutRedEyes(r.patched(base, s, d)) != nil }) else { return false }
        state.redEye = true
        return true
    }

    func paste(_ clip: EditState) {
        later {
            let auto = clip.auto ? await self.suggestAuto() : [:]
            var s = self.state
            EditClipboard.apply(clip, to: &s, autoValues: auto)
            self.state = s
        }
    }

    // MARK: Crop

    /// The frame as the owner set it. Tilt and perspective shrink it only as far as needed and give it back.
    @ObservationIgnored private var wanted: (frame: CropFrame, result: CGRect)?

    private func startCrop() { state.upgradeGeometry(photoSize, force: true) }

    func tilt(_ change: (inout EditState) -> Void) {
        let size = photoSize
        var s = state
        var f = wanted.flatMap { $0.result == s.crop ? $0.frame : nil } ?? s.cropFrame(size)
        change(&s)
        f.turn = s.straighten * .pi / 180
        s.setCropFrame(s.cropSpace(size).fit(f), size)
        wanted = (f, s.crop)
        state = s
    }
    func crop(to f: CropFrame) { wanted = nil; var s = state; s.setCropFrame(f, photoSize); state = s }
    func crop(ratio: Double) {
        let f = state.cropFrame(photoSize)
        crop(to: state.cropSpace(photoSize).largest(ratio: ratio, near: f))
    }
    func rotateLeft() { wanted = nil; state.rotateLeft() }
    func flip() { wanted = nil; state.flip() }
    func resetCrop() { wanted = nil; state.resetGeometry() }

    /// Automatisch begradigen wie Apple (_suggestedStraightenAngle): Horizont mit Vision erkennen.
    func suggestedStraighten() async -> Double? {
        guard let base, let cg = await small(renderer.patched(base, state, disparity), 1024) else { return nil }
        let flipped = state.mirrored
        return await VisionWork.run(.userInitiated) {
            let req = VNDetectHorizonRequest()
            try? VNImageRequestHandler(cgImage: cg).perform([req])
            guard let a = req.results?.first?.angle else { return nil }
            let deg = Double(a) * 180 / .pi * (flipped ? -1 : 1)
            return abs(deg) < 0.3 || abs(deg) > 30 ? nil : (deg * 10).rounded() / 10
        }
    }

    /// Tapped point of the shown picture (0…1) → the same point of the unedited photo, for the focus.
    func setFocus(_ p: CGPoint) {
        let q = state.shown(photoSize).toPhoto(p)
        state.focus = CGPoint(x: min(1, max(0, q.x)), y: min(1, max(0, q.y)))
    }

    /// The frame around what is sharp, on the shown picture: where was tapped, else the face
    var shownFocus: CGPoint? {
        let face = disparity.map { renderer.depth($0, state) }?.faces.max { $0.box.width * $0.box.height < $1.box.width * $1.box.height }?.box
        return (state.focus ?? face.map { CGPoint(x: $0.midX, y: 1 - $0.midY) }).map(state.shown(photoSize).fromPhoto)
    }

    // MARK: Clean Up

    /// Clean Up is on screen
    var marking = false {
        didSet {
            guard marking != oldValue else { return }
            looking?.cancel()
            if marking { state.upgradeGeometry(photoSize, force: true); looking = Task { await suggest() } }
            else { marks = []; suggestions = []; CleanModel.shared?.unload() }
            setNeedsRender()
        }
    }
    @ObservationIgnored private var looking: Task<Void, Never>?
    /// Marked, not sent yet. In the unedited photo, like everything in the settings.
    private(set) var marks: [CleanStroke] = []
    /// An AI service is at work
    private(set) var cleaning = false
    @ObservationIgnored private var cleanRun = 0
    /// Cancel: the marks can be used again at once. The step that is still being calculated ends by itself, and nothing comes of it.
    func stopCleaning() { cleanRun += 1; cleaning = false }
    /// Files made since the editor was opened, and those the saved settings need
    @ObservationIgnored private var made: Set<String> = []
    @ObservationIgnored private var kept: Set<String> = []

    /// The marks where they are on the shown picture
    var shownMarks: [CleanStroke] {
        guard !marks.isEmpty else { return [] }
        let m = state.shown(photoSize)
        return marks.map { CleanStroke(points: $0.points.map(m.fromPhoto), width: $0.width / m.scale, filled: $0.filled) }
    }
    /// Points and width as parts of the shown picture
    func mark(_ points: [CGPoint], width: Double, closed: Bool) {
        guard !cleaning, !points.isEmpty else { return }
        let m = state.shown(photoSize)
        func short(_ v: CGFloat) -> CGFloat { (v * 10_000).rounded() / 10_000 }       // the settings travel with the photo
        marks.append(CleanStroke(points: points.map(m.toPhoto).map { CGPoint(x: short($0.x), y: short($0.y)) }, width: width * m.scale, filled: closed ? true : nil))
    }
    /// A tap means the thing under the finger; until it is found, or if nothing stands out there, a dot.
    /// `seen`: the part of the shown picture on screen. Zoomed in, only that is looked at, and more closely.
    func mark(thingAt p: CGPoint, width: Double, seen: CGRect) {
        if let s = suggested(at: p) { marks.append(s); return }
        mark([p], width: width, closed: false)
        let at = state.shown(photoSize).toPhoto(p)
        whole(seen) { await ThingFinder.tapped(CGPoint(x: (at.x - $1.minX) / $1.width, y: (at.y - $1.minY) / $1.height), in: $0) }
    }
    /// Brushed roughly over a thing or drawn around it: all of it is meant. If there is none, the stroke stays as it is.
    func brush(_ points: [CGPoint], width: Double, closed: Bool, seen: CGRect) {
        mark(points, width: width, closed: closed)
        guard let s = marks.last else { return }
        whole(seen) { await ThingFinder.brushed(s.into($1), in: $0) }
    }
    /// The last mark becomes the outline of what is found there.
    private func whole(_ seen: CGRect, _ find: @escaping (CGImage, CGRect) async -> CleanStroke?) {
        guard !cleaning, let rough = marks.last, base != nil else { return }
        let m = state.shown(photoSize)
        let corners = [CGPoint(x: seen.minX, y: seen.minY), .init(x: seen.maxX, y: seen.minY), .init(x: seen.minX, y: seen.maxY), .init(x: seen.maxX, y: seen.maxY)].map(m.toPhoto)
        let xs = corners.map(\.x), ys = corners.map(\.y), all = CGRect(x: 0, y: 0, width: 1, height: 1)
        var part = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        // a little more than is on screen: a thing cut off there is still one
        part = part.insetBy(dx: -0.15 * part.width, dy: -0.15 * part.height).intersection(all)
        if part.isNull || part.width * part.height > 0.7 || part.width < 0.02 || part.height < 0.02 { part = all }
        Task {
            guard let cg = await look(at: part), let found = await find(cg, part), !cleaning, let i = marks.lastIndex(of: rough) else { return }
            marks[i] = found.out(of: part)
        }
    }
    /// A part of the unedited photo (with earlier AI edits), for Vision
    private func look(at part: CGRect) async -> CGImage? {
        guard let base else { return nil }
        let img = renderer.patched(base, state, disparity), e = img.extent
        let r = CGRect(x: e.minX + part.minX * e.width, y: e.minY + (1 - part.maxY) * e.height, width: part.width * e.width, height: part.height * e.height).integral.intersection(e)
        return await small(img.cropped(to: r).transformed(by: CGAffineTransform(translationX: -r.minX, y: -r.minY)), 1024)
    }

    // What is probably in the way
    private var suggestions: [CleanStroke] = []
    /// On the shown picture, without what is marked already
    var shownSuggestions: [CleanStroke] {
        guard marking, !suggestions.isEmpty else { return [] }
        let m = state.shown(photoSize)
        return suggestions.filter { !marks.contains($0) }.map { CleanStroke(points: $0.points.map(m.fromPhoto), width: $0.width / m.scale, filled: $0.filled) }
    }
    private func suggested(at p: CGPoint) -> CleanStroke? {
        let q = state.shown(photoSize).toPhoto(p)
        return suggestions.first { s in
            guard !cleaning, !marks.contains(s), let f = s.points.first else { return false }
            let path = CGMutablePath(); path.move(to: f); for q in s.points.dropFirst() { path.addLine(to: q) }; path.closeSubpath()
            // a fingertip is wider than somebody far away
            return path.contains(q) || path.boundingBox.insetBy(dx: -0.015, dy: -0.015).contains(q)
        }
    }
    private func suggest() async {
        #if DEBUG
        if AIEditor.sample {
            suggestions = [CleanStroke(points: (0..<40).map { let a = Double($0) / 20 * .pi; return CGPoint(x: 0.82 + 0.05 * cos(a), y: 0.3 + 0.09 * sin(a)) }, width: 0.012, filled: true)]
            return
        }
        #endif
        guard let cg = await look(at: CGRect(x: 0, y: 0, width: 1, height: 1)) else { return }
        let found = await ThingFinder.distractions(in: cg)
        if marking, !Task.isCancelled { suggestions = found }
    }

    /// Removes what is marked, on this iPhone or with the AI service; with a wish the service changes it, or the whole photo.
    func clean(_ wish: String, here: Bool) async throws {
        let ai = AIEditor.shared, service = ai.service, quality = ai.quality, own = ai.own, words = ai.words
        guard !cleaning, !(marks.isEmpty && (wish.isEmpty || here)) else { return }
        cleaning = true; cleanRun += 1
        let run = cleanRun
        defer { if run == cleanRun { cleaning = false } }
        let time = BackgroundTime.begin("ai edit")
        defer { time.end() }
        let s = state, strokes = marks, r = renderer, d = disparity
        var new: [AIPatch] = []
        if here {
            guard let model = CleanModel.shared else { throw EditError.render }
            var photo = r.patched(try await fullPicture(s).image, s, d)
            // one after the other: what is filled already belongs to the surroundings of the next
            for group in CleanStroke.groups(strokes, in: photo.extent.size) {
                let now = photo
                let (job, image, mask) = try await EditWork.run { Result { try AIPicture.here(now, strokes: group, all: strokes, context: r.context) } }.get()
                try Task.checkCancellation()
                let filled = try await VisionWork.run(.userInitiated) { Result { try model.fill(image, mask: mask) } }.get()
                let patch = try await EditWork.run { Result { try AIPicture.patch(filled, job, context: r.context) } }.get()
                made.insert(patch.id); new.append(patch)
                try Task.checkCancellation()
                photo = AIPicture.laid([patch], on: now)
            }
        } else {
            guard let key = ai.key else { throw AIFailure(kind: .key, text: ai.missing) }
            let full = try await fullPicture(s).image
            let job = try await EditWork.run { Result { try AIPicture.job(r.patched(full, s, d), strokes: strokes, text: wish, service: service, quality: quality, key: key, own: own, words: words, context: r.context) } }.get()
            let picture = try await AIClient.picture(service, job, base: own?.base)
            try Task.checkCancellation()
            let patch = try await EditWork.run { Result { try AIPicture.patch(picture, job, context: r.context) } }.get()
            made.insert(patch.id); new = [patch]
            try Task.checkCancellation()
        }
        // with a wish something else may stand there now: that keeps the depth it had
        if here || wish.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { for i in new.indices { new[i].removed = true } }
        state.patches = (state.patches ?? []) + new
        suggestions.removeAll { strokes.contains($0) }
        await drawn()       // the marks go when the new picture is there, not before
        marks = []
    }
    /// The settings as they are now have become the picture on screen.
    private func drawn() async {
        while rendering { try? await Task.sleep(for: .milliseconds(20)); if Task.isCancelled { return } }
    }
    /// Extend and Reframe: `draft` carries the frame, which may reach over the photo's edge, and the perspective. What is on the
    /// photo is simply cropped; what is not comes from the AI service, and the photo then lies on a canvas of that size.
    func extend(_ draft: EditState) async throws {
        guard !cleaning else { return }
        let size = photoSize
        guard draft.cropSpace(size).beyond(draft.cropFrame(size)).contains(where: { $0 > 0.5 }) else { state = draft; return }
        let ai = AIEditor.shared, service = ai.service, quality = ai.quality, own = ai.own, words = ai.words
        guard let key = ai.key else { throw AIFailure(kind: .key, text: ai.missing) }
        cleaning = true; cleanRun += 1
        let run = cleanRun
        defer { if run == cleanRun { cleaning = false } }
        let time = BackgroundTime.begin("ai edit")
        defer { time.end() }
        let s = state, r = renderer, d = disparity, canvas = AICanvas(draft)
        let full = try await fullPicture(s).image
        let job = try await EditWork.run { Result { try AIPicture.job(s.isExtended ? r.patched(full, s, d) : r.portrait(r.patched(full, s), s, d), canvas: canvas, service: service, quality: quality, key: key, own: own, words: words, context: r.context) } }.get()
        try Task.checkCancellation()
        let picture = try await AIClient.picture(service, job, base: own?.base)
        try Task.checkCancellation()
        let patch = try await EditWork.run { Result { try AIPicture.patch(picture, job, context: r.context) } }.get()
        made.insert(patch.id)
        try Task.checkCancellation()
        // what was drawn stays on its place of the photo
        let ink = drawing(in: draft)
        var n = s
        n.patches = (n.patches ?? []) + [patch]
        n.resetGeometry()
        if let ink { n.markup = ink.data; n.markupCanvas = ink.canvas; n.markupFrame = n.currentMarkupFrame }
        state = n
    }
    private func keepPatches() { kept = Set((state.patches ?? []).map(\.id)) }

    @ObservationIgnored private var portraitRests = false
    /// Another picture of the Live Photo: AI edits belonged to the one before.
    func setKeyFrame(_ t: Double?) {
        peek = nil
        guard t != state.keyFrame else { return }
        var s = state
        if s.isExtended { s.resetGeometry() }       // the crop belonged to the canvas
        s.keyFrame = t; s.patches = nil
        // The depth was measured for the photo itself. On another moment it blurs the wrong places: Portrait goes off, and is back with the photo
        if t != nil, s.hasPortrait { s.portraitOff = true; portraitRests = true }
        else if t == nil, portraitRests { s.portraitOff = false; portraitRests = false }
        state = s
    }

    // MARK: Live Photo

    /// Live-Video einmal laden: Leiste mit Standbildern fürs Schlüsselbild (wie Apple PXLivePhotoTrimScrubber).
    func loadLive() async {
        guard let f = await loadLiveFile(), liveFrames.isEmpty else { return }
        let av = AVURLAsset(url: f)
        let length = (try? await av.load(.duration).seconds) ?? 0
        liveStill = await LiveClip.stillTime(av) ?? length / 2
        liveDuration = length
        liveFrames = await EditVideo.strip(av, duration: liveDuration, count: 14)
    }
    private func loadLiveFile() async -> URL? {
        if let liveFile { return liveFile }
        #if DEBUG
        if Self.sample, let v = PhotoIndex.shared.items.values.first(where: { if case .local = $0.source { $0.asset.isVideo } else { false } }), let f = try? await MediaSource.shared.namedOriginal(v.asset.id, edited: true) {
            liveFile = f.url
            return f.url
        }
        #endif
        guard let v = asset.livePhotoVideoId else { return nil }
        var f: URL?
        if let photoInput, let a = MediaSource.shared.phAsset(asset.id) { f = await PhotoEdits.liveVideo(a, unedited: photoInput.state != nil) }
        if f == nil { f = await LiveClip.file(v) } else if let f { temporary.append(f) }
        liveFile = f
        return f
    }

    /// Bild aus dem Live-Video in voller Videoauflösung (nil = Sekunde fehlt).
    private func liveFrame(at t: Double, preview: Bool) async -> CIImage? {
        guard let f = await loadLiveFile() else { return nil }
        let gen = AVAssetImageGenerator(asset: AVURLAsset(url: f)); gen.appliesPreferredTrackTransform = true
        gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
        if preview { gen.maximumSize = CGSize(width: 1600, height: 1600) }
        guard let cg = try? await gen.image(at: CMTime(seconds: t, preferredTimescale: 600)).image else { return nil }
        return CIImage(cgImage: cg)
    }

    /// The photo itself, not a frame next to it
    func isStill(_ t: Double) -> Bool { abs(t - liveStill) < 0.02 }

    /// The key frame in the settings (also after undo) decides which picture is edited.
    private func showKeyFrame() async {
        var want = state.keyFrame
        if let peek { want = isStill(peek) ? nil : peek }
        guard video == nil, want != shownKeyFrame else { return }
        if let want {
            guard let img = await liveFrame(at: want, preview: true) else { return }
            base = img
        } else { base = photoBase }
        shownKeyFrame = want; baseRevision += 1
    }

    // MARK: Sichern

    /// Gibt das Objekt zurück, das danach angezeigt werden soll.
    func save() async throws -> Asset {
        saving = true; defer { saving = false }
        let time = BackgroundTime.begin("save edit")        // the app may be left while it writes
        defer { time.end() }
        await settled()
        guard let input = photoInput else { return try await saveCopy() }
        guard let a = MediaSource.shared.phAsset(asset.id) else { throw LocalServer.Failure.notFound }
        if state.isIdentity {
            // Our own settings, all taken back: the photo as it was. An edit made in Apple's Photos (or one whose AI picture
            // is missing here) is what `base` shows: nothing was changed about it, so it stays.
            if hadEdits, input.state != nil { return try await restore() }
            return asset
        }
        if let video {
            let movie = try await exportVideo(video)
            defer { try? FileManager.default.removeItem(at: movie) }
            try await PhotoEdits.saveVideo(a, input, state: state, movie: movie)
        } else {
            try await savePhoto(a, input)
            keepPatches()
        }
        try? await ImmichClient.shared.tag([asset.id], with: "Kategorie/Bearbeitet")
        ImageCache.shared.bump(asset.id)
        return edited(id: asset.id)
    }

    /// „Als Duplikat sichern“ – neue, eigenständige Datei; das Original bleibt unverändert.
    func saveAsDuplicate() async throws -> Asset {
        saving = true; defer { saving = false }
        await settled()
        return try await saveCopy()
    }

    private func saveCopy() async throws -> Asset {
        if let video { return try await saveVideoCopy(video) }
        let api = ImmichClient.shared
        let jpeg = try await finalJPEG()
        let orig = try await api.asset(originalID)
        let name = ((orig.originalFileName ?? "IMG") as NSString).deletingPathExtension + "_kopie.jpg"
        let id = try await api.upload(jpeg, filename: name, created: orig.fileCreatedAt)
        Self.keepCaptureTime(id, of: orig)
        try? await api.tag([id], with: "Kategorie/Bearbeitet")
        await PrivateHide.inherit(from: asset.id, to: id)
        return try await api.asset(id).asset
    }

    /// The saved item as the viewer shows it until the library is read again.
    private func edited(id: String) -> Asset {
        let f = state.cropFrame(photoSize)
        let ms = video.map { Int($0.playLength(state.video) * 1000) }
        return Asset(id: id, isImage: asset.isImage, isFavorite: asset.isFavorite, date: asset.date, ratio: f.b > 0 ? f.a / f.b : asset.ratio,
                     durationMs: ms, livePhotoVideoId: asset.livePhotoVideoId, city: asset.city, country: asset.country)
    }

    /// The picture in full resolution. Fails rather than saving something else than what was on screen.
    private func finalJPEG() async throws -> Data {
        let s = state, r = renderer
        let (full, data) = try await fullPicture(s)
        if s.hasPortrait && disparity == nil || !AIPatchStore.has(s.patches) { throw EditError.render }
        let depth = s.hasPortrait ? disparity : nil
        let jpeg: Data? = await EditWork.run { r.file(full, s, disparity: depth, original: data) }
        guard let jpeg else { throw EditError.render }
        return jpeg
    }

    /// The unedited picture in full resolution (the photo or the chosen frame of a Live Photo), and the photo's file.
    private func fullPicture(_ s: EditState) async throws -> (image: CIImage, data: Data) {
        let data = try await fullResolutionData()
        if let t = s.keyFrame {
            guard let f = await liveFrame(at: t, preview: false) else { throw EditError.keyFrame }
            return (f, data)
        }
        guard let full = await EditWork.run({ CIImage(data: data, options: [.applyOrientationProperty: true]) }) else { throw EditError.render }
        return (full, data)
    }

    /// Saves into Photos: same item, new rendition; Live Photos keep their motion.
    private func savePhoto(_ a: PHAsset, _ input: PhotoEdits.Input) async throws {
        let s = state, r = renderer
        // an AI edit is one picture, it can't be made for every frame of the motion
        if a.mediaSubtypes.contains(.photoLive) && s.liveOff != true && !s.hasPatches {
            if s.hasPortrait && disparity == nil { throw EditError.render }
            let maps = s.hasPortrait ? disparity : nil
            // with another key photo it stays a Live Photo: that frame takes the place of the still picture
            let full = try await fullPicture(s)
            try await PhotoEdits.saveLive(a, input, state: s, key: s.keyFrame == nil ? nil : full.image,
                                          still: { r.liveStill($0, full.image, s, disparity: maps, original: full.data) }) { r.apply($0, s, disparity: maps) }
        } else {
            try await PhotoEdits.save(a, input, state: s, jpeg: try await finalJPEG())
        }
    }

    /// „Original wiederherstellen“
    func restore() async throws -> Asset {
        if isCopy {
            let original = try await ImmichClient.shared.asset(originalID).asset
            try await dropCopy()
            return original
        }
        guard let a = MediaSource.shared.phAsset(asset.id) else { throw LocalServer.Failure.notFound }
        try await PhotoEdits.revert(a)
        ImageCache.shared.bump(asset.id)
        return asset
    }

    private func dropCopy() async throws {
        let api = ImmichClient.shared
        if let stackID { _ = try? await api.raw("stacks/\(stackID)", method: "DELETE") }
        try await api.trash([asset.id])
    }

    // MARK: Video

    func trim(_ change: (inout VideoTrim) -> Void) {
        guard let video else { return }
        var t = state.video ?? VideoTrim()
        change(&t)
        state.video = video.normal(t)
    }

    /// "Save Video Frame as Photo": the frame under the playhead in full size, as it looks now
    func saveFrame() async throws {
        guard let video, let img = await video.frame(full: true) else { throw EditError.render }
        saving = true; defer { saving = false }
        await settled()
        var s = state; s.video = nil
        let look = s, r = renderer
        guard let jpeg = await EditWork.run({ r.jpeg(r.apply(img, look), originalData: Data()) }) else { throw EditError.render }
        let api = ImmichClient.shared, orig = try await api.asset(asset.id)
        let name = ((orig.originalFileName ?? "VIDEO") as NSString).deletingPathExtension + "_frame.jpg"
        let id = try await api.upload(jpeg, filename: name, created: orig.fileCreatedAt)
        Self.keepCaptureTime(id, of: orig)
        await PrivateHide.inherit(from: asset.id, to: id)
    }

    private func exportVideo(_ v: EditVideo) async throws -> URL {
        guard let source = v.source else { throw EditError.render }
        return try await v.export(source, state, renderer)
    }

    /// Drime-only videos: the original is fetched, the edited version becomes a new video next to it.
    private func saveVideoCopy(_ v: EditVideo) async throws -> Asset {
        let api = ImmichClient.shared
        let dto = try await api.asset(asset.id)
        let file = try await MediaSource.shared.namedOriginal(asset.id, edited: true)
        defer { if file.temporary { try? FileManager.default.removeItem(at: file.url) } }
        // AVFoundation goes by the file name extension, the cached original may have none
        let ext = file.temporary ? file.url.pathExtension : (file.name as NSString).pathExtension
        let src = FileManager.default.temporaryDirectory.appendingPathComponent("original-edit-\(UUID().uuidString).\(ext.isEmpty ? "mov" : ext)")
        try FileManager.default.copyItem(at: file.url, to: src)
        defer { try? FileManager.default.removeItem(at: src) }
        let out = try await v.export(photoInput?.state == nil ? AVURLAsset(url: src) : v.source ?? AVURLAsset(url: src), state, renderer)
        defer { try? FileManager.default.removeItem(at: out) }
        let name = ((dto.originalFileName ?? "VIDEO") as NSString).deletingPathExtension + Category.editedSuffix + ".mov"
        let sum = try await EditWork.run { Result { try EditVideo.sha1(out) } }.get()
        let iso = ISO8601DateFormatter().string(from: Date())
        let r = try await api.uploadAsset(file: out, filename: name, uti: "com.apple.quicktime-movie",
                                          fields: ["fileCreatedAt": dto.fileCreatedAt, "fileModifiedAt": iso, "filename": name,
                                                   "deviceAssetId": "fotos-trim-\(UUID().uuidString)", "deviceId": "fotos-app"],
                                          checksum: sum, expensive: true)
        _ = try? await api.raw("assets/copy", method: "PUT",
                               body: api.json(["sourceId": asset.id, "targetId": r.id, "albums": true, "favorite": true] as [String: Any]))
        try? await api.createStack([r.id, asset.id])
        // Aufnahmezeit des Originals setzen, mit Zeitzone wie im Original
        api.setCaptureTime(r.id, dto.captureTimeWithZone ?? dto.exifInfo?.dateTimeOriginal ?? dto.fileCreatedAt)
        try? await api.tag([r.id], with: "Kategorie/Bearbeitet")
        await PrivateHide.inherit(from: asset.id, to: r.id)
        return edited(id: r.id)
    }

    /// Aufnahmezeit des Originals mit Zeitzone übernehmen (wie beim Kürzen von Videos). Sonst gilt `fileCreatedAt`
    /// (UTC), wenn die Datei selbst keine Zeitzone trägt (Bildschirmfotos, PNG, iCloud-Importe) → Uhrzeit verschoben.
    /// Setzen + prüfen übernimmt `setCaptureTime` (der Server liest die Datei erst nach dem Hochladen aus).
    private static func keepCaptureTime(_ id: String, of orig: AssetDTO) {
        guard let when = orig.captureTimeWithZone else { return }
        ImmichClient.shared.setCaptureTime(id, when)
    }
}
