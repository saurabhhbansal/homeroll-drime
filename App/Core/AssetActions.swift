import SwiftUI
import AVFoundation
import MapKit
import UniformTypeIdentifiers
import ImageIO

/// Bögen, die von überall aus (Einzelansicht, Auswahl, Kontextmenü) geöffnet werden.
enum ActionSheet: Identifiable {
    case addToAlbum([String])
    case newAlbum([String])
    case addToShared([String])
    case newShared([String])
    /// "Show Selected"
    case selected([Asset])
    case dateTime([Asset])
    case location([Asset])
    case slideshow([Asset])
    case shareLink([String])
    /// Link auf ein ganzes Album (Immich: type ALBUM) – Empfänger sehen auch später hinzugefügte Fotos
    case albumLink(String)
    /// A whole album: link, people or copies
    case shareAlbum(AlbumRef, [String])
    /// Teilen-Optionen (Ort, Bildunterschriften, Format, Original) und danach teilen
    case shareOptions([String])
    /// Rückfragen wie bei Apple; `done` läuft nach der Aktion (z. B. Einzelansicht weiterblättern).
    case confirmHide([Asset], done: () -> Void)
    case confirmDeleteForever([Asset], done: () -> Void)
    var id: String {
        switch self {
        case .addToAlbum(let i): "album\(i)"
        case .newAlbum(let i): "newalbum\(i)"
        case .addToShared(let i): "toshared\(i)"
        case .newShared(let i): "newshared\(i)"
        case .selected: "selected"
        case .dateTime(let a): "date\(a.map(\.id))"
        case .location(let a): "loc\(a.map(\.id))"
        case .slideshow(let a): "show\(a.map(\.id))"
        case .shareLink(let i): "link\(i)"
        case .albumLink(let i): "albumlink\(i)"
        case .shareAlbum(let r, _): "sharealbum\(r.id)"
        case .shareOptions(let i): "shareopts\(i)"
        case .confirmHide(let a, _): "hide\(a.map(\.id))"
        case .confirmDeleteForever(let a, _): "forever\(a.map(\.id))"
        }
    }
    var isDialog: Bool {
        switch self { case .confirmHide, .confirmDeleteForever: true; default: false }
    }
}

/// Aktionen wie im Fotos-Menü „…“ / Kontextmenü.
@MainActor
enum AssetActions {
    // MARK: Datum/Ort kopieren und einsetzen (wie Fotos „Datum & Uhrzeit kopieren“)
    static var copiedDate: Date?
    static var copiedLocation: (lat: Double, lon: Double)?

    static func copyDate(_ a: Asset, app: AppModel) {
        copiedDate = a.date
        app.toast(String(localized: "Datum & Uhrzeit kopiert"))
    }
    static func pasteDate(_ assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        guard let d = copiedDate else { return }
        let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DateParsing.utc
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        let api = ImmichClient.shared
        for a in assets { try? await api.raw("assets/\(a.id)", method: "PUT", body: api.json(["dateTimeOriginal": f.string(from: d)])) }
        app.toast(assets.count == 1 ? String(localized: "Datum & Uhrzeit eingesetzt") : String(localized: "Datum & Uhrzeit für \(assets.count) Objekte eingesetzt"))
        try? await Task.sleep(for: .seconds(2))   // Server liest Metadaten neu ein
        await timeline.reload()
    }
    static func copyLocation(_ a: Asset, app: AppModel) async {
        guard let e = try? await ImmichClient.shared.asset(a.id).exifInfo, let lat = e.latitude, let lon = e.longitude else {
            app.toast(String(localized: "Dieses Foto hat keinen Ort")); return
        }
        copiedLocation = (lat, lon)
        app.toast(String(localized: "Ort kopiert"))
    }
    static func pasteLocation(_ assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        guard let l = copiedLocation else { return }
        try? await ImmichClient.shared.update(assets.map(\.id), ["latitude": l.lat, "longitude": l.lon])
        app.toast(assets.count == 1 ? String(localized: "Ort eingesetzt") : String(localized: "Ort für \(assets.count) Objekte eingesetzt"))
        try? await Task.sleep(for: .seconds(2))
        await timeline.reload()
    }

    // MARK: Stapeln (z. B. RAW + JPEG): das erste Objekt bleibt sichtbar, die anderen liegen darunter
    static func stack(_ assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        guard assets.count > 1 else { return }
        do {
            try await ImmichClient.shared.createStack(assets.sorted { $0.date < $1.date }.map(\.id))
            app.toast(String(localized: "\(assets.count) Objekte gestapelt"))
            await timeline.reload()
        } catch { app.toast(String(localized: "Stapeln fehlgeschlagen")) }
    }
    static func unstack(_ a: Asset, app: AppModel, timeline: TimelineStore) async {
        guard let s = try? await ImmichClient.shared.asset(a.id).stack else { app.toast(String(localized: "Dieses Foto ist nicht gestapelt")); return }
        do {
            try await ImmichClient.shared.deleteStack(s.id)
            app.toast(String(localized: "Stapel aufgelöst"))
            await timeline.reload()
        } catch { app.toast(String(localized: "Stapel konnte nicht aufgelöst werden")) }
    }

    // MARK: Videobild / Live-Video als eigenes Objekt sichern (Datum und Ort vom Original)
    static func saveVideoFrame(_ a: Asset, at seconds: Double, app: AppModel, timeline: TimelineStore) async {
        guard let url = ImmichClient.shared.originalURL(a.id, edited: true) else { return }
        app.busy = String(localized: "Wird gesichert …")
        defer { app.busy = nil }
        do {
            let api = ImmichClient.shared
            let data = try await api.data(url)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("frame-\(UUID().uuidString).mov")
            try data.write(to: file); defer { try? FileManager.default.removeItem(at: file) }
            let gen = AVAssetImageGenerator(asset: AVURLAsset(url: file))
            gen.appliesPreferredTrackTransform = true
            gen.requestedTimeToleranceBefore = .zero; gen.requestedTimeToleranceAfter = .zero
            let cg = try await gen.image(at: CMTime(seconds: seconds, preferredTimescale: 600)).image
            guard let jpeg = UIImage(cgImage: cg).jpegData(compressionQuality: 0.95) else { return }
            let dto = try await api.asset(a.id)
            let base = ((dto.originalFileName ?? "VIDEO") as NSString).deletingPathExtension
            let id = try await api.upload(jpeg, filename: base + "_bild.jpg", created: dto.fileCreatedAt)
            await copyPlace(from: dto, to: id)
            await PrivateHide.inherit(from: a.id, to: id)
            app.toast(String(localized: "Videobild als Foto gesichert"))
            await timeline.reload()
        } catch { app.toast(String(localized: "Videobild konnte nicht gesichert werden")) }
    }
    static func saveLiveAsVideo(_ a: Asset, app: AppModel, timeline: TimelineStore) async {
        guard let vid = a.livePhotoVideoId, let url = ImmichClient.shared.originalURL(vid, edited: false) else { return }
        app.busy = String(localized: "Wird gesichert …")
        defer { app.busy = nil }
        do {
            let api = ImmichClient.shared
            let data = try await api.data(url)
            let dto = try await api.asset(a.id)
            let base = ((dto.originalFileName ?? "LIVE") as NSString).deletingPathExtension
            let id = try await api.upload(data, filename: base + "_video.mov", created: dto.fileCreatedAt, mime: "video/quicktime")
            await copyPlace(from: dto, to: id)
            await PrivateHide.inherit(from: a.id, to: id)
            app.toast(String(localized: "Als Video gesichert"))
            await timeline.reload()
        } catch { app.toast(String(localized: "Video konnte nicht gesichert werden")) }
    }
    /// Ort vom Original übernehmen (das neue Objekt hat sonst keinen)
    private static func copyPlace(from dto: AssetDTO, to id: String) async {
        if let lat = dto.exifInfo?.latitude, let lon = dto.exifInfo?.longitude {
            try? await ImmichClient.shared.update([id], ["latitude": lat, "longitude": lon])
        }
    }

    /// „Kopieren“ – Bild in die Zwischenablage (zum Einsetzen in Nachrichten, Notizen …).
    static func copy(_ assets: [Asset], app: AppModel) async {
        let api = ImmichClient.shared
        var items: [[String: Any]] = []
        app.busy = String(localized: "Wird kopiert …")
        for a in assets {
            guard let url = a.isImage ? api.thumbnailURL(a.id, .fullsize) : api.originalURL(a.id),
                  let d = try? await api.data(url) else { continue }
            if a.isImage, let img = UIImage(data: d) { items.append([UTType.jpeg.identifier: img.jpegData(compressionQuality: 0.95) ?? d]) }
            else { items.append([UTType.mpeg4Movie.identifier: d]) }
        }
        UIPasteboard.general.setItems(items)
        app.busy = nil
        app.toast(assets.count == 1 ? String(localized: "Kopiert") : String(localized: "\(assets.count) Objekte kopiert"))
    }

    /// „Drucken“ (REA: PXPhotoKitPrintAssetActionPerformer) – Fotos in voller Größe an AirPrint, Videos nicht.
    static func print(_ assets: [Asset], app: AppModel) async {
        let api = ImmichClient.shared
        let photos = assets.filter(\.isImage)
        guard !photos.isEmpty else { app.toast(String(localized: "Videos lassen sich nicht drucken")); return }
        var images: [UIImage] = []
        for (i, a) in photos.enumerated() {
            app.busy = photos.count == 1 ? String(localized: "Wird vorbereitet …") : String(localized: "Wird vorbereitet … \(i + 1) von \(photos.count)")
            guard let url = api.thumbnailURL(a.id, .fullsize), let d = try? await api.data(url),
                  let img = UIImage(data: d) else { continue }
            images.append(img)
        }
        app.busy = nil
        guard !images.isEmpty else { app.toast(String(localized: "Foto konnte nicht geladen werden")); return }
        let pc = UIPrintInteractionController.shared
        let info = UIPrintInfo.printInfo()
        info.outputType = .photo
        info.jobName = images.count == 1 ? "Photo" : "\(images.count) Photos"
        pc.printInfo = info
        pc.printingItems = images
        pc.present(animated: true)
    }

    /// „Duplizieren“ – echte zweite Datei. Der Server erkennt gleiche Dateien an der Prüfsumme,
    /// deshalb wird das Foto neu gespeichert (gleiche Metadaten, andere Bytes).
    static func duplicate(_ assets: [Asset], app: AppModel, timeline: TimelineStore) async {
        let api = ImmichClient.shared
        var n = 0
        for (i, a) in assets.enumerated() where a.isImage {
            app.busy = String(localized: "Wird dupliziert … \(i + 1) von \(assets.count)")
            guard let url = api.originalURL(a.id, edited: true), let data = try? await api.data(url),
                  let dto = try? await api.asset(a.id), let copy = reencode(data) else { continue }
            let name = ((dto.originalFileName ?? "IMG") as NSString).deletingPathExtension + "_kopie.jpg"
            if let id = try? await api.upload(copy, filename: name, created: dto.fileCreatedAt) {
                try? await api.raw("assets/copy", method: "PUT",
                                   body: api.json(["sourceId": a.id, "targetId": id, "albums": true, "favorite": true] as [String: Any]))
                await PrivateHide.inherit(from: a.id, to: id)
                n += 1
            }
        }
        app.busy = nil
        app.toast(n == 0 ? String(localized: "Videos können nicht dupliziert werden") : String(localized: "\(n) dupliziert"))
        await timeline.reload()
    }

    private static func reencode(_ data: Data) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        props[kCGImageDestinationLossyCompressionQuality] = 0.95
        let out = NSMutableData()
        guard let dst = CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dst, img, props as CFDictionary)
        return CGImageDestinationFinalize(dst) ? out as Data : nil
    }

    /// „Link teilen“: öffnet den Bogen mit den Link-Optionen (Passwort, Ablauf, Herunterladen … wie in Immich).
    static func shareLink(_ ids: [String], app: AppModel) async {
        app.sheet = .shareLink(ids)
    }

    /// Hidden belongs to this app: hiding takes the photo out of iPhone Photos once it is proven in Drime
    /// (see PrivateHide); unhiding puts the original back.
    static func setHidden(_ hidden: Bool, ids: [String], app: AppModel, timeline: TimelineStore,
                          done: @escaping () -> Void) {
        if ids.contains(where: { PhotoIndex.shared.isShared($0) }) {
            app.toast(String(localized: "Visibility unchanged. Check your Photos access and try again."))
            return
        }
        Task {
            if hidden {
                timeline.remove(ids)
                // the selection ends at once: backing up and proving can take minutes
                let r = await PrivateHide.hide(ids) { n in
                    if n >= PrivateHide.large { app.toast(String(localized: "Hidden here. Keep the app open while \(n) photos leave iPhone Photos.")) }
                    NotificationCenter.default.post(name: .albumsChanged, object: nil)
                    done()
                }
                if r.declined || r.postponed {
                    app.toast(String(localized: "Hidden here. \(r.waiting) are still in iPhone Photos."))
                } else if r.waiting > 0 {
                    app.toast(String(localized: "Hidden here. \(r.waiting) are still in iPhone Photos – the Hidden album shows why."))
                } else {
                    app.toast(ids.count == 1 ? String(localized: "Ausgeblendet") : String(localized: "\(ids.count) ausgeblendet"))
                }
                NotificationCenter.default.post(name: .albumsChanged, object: nil)
                return
            } else {
                let r = await PrivateHide.unhide(ids)
                if r.unedited > 0 {
                    app.toast(String(localized: "Shown again. \(r.unedited) came back without the edit, which is safe in Drime and will be added later."))
                } else if r.notRestored > 0 {
                    app.toast(String(localized: "Shown again. \(r.notRestored) go back into iPhone Photos when Drime can be reached."))
                } else {
                    app.toast(ids.count == 1 ? String(localized: "Eingeblendet") : String(localized: "\(ids.count) eingeblendet"))
                }
            }
            NotificationCenter.default.post(name: .albumsChanged, object: nil)
            done()
        }
    }

    static func restore(_ ids: [String], app: AppModel, timeline: TimelineStore) {
        // Legacy viewer actions have library asset IDs, never Drime trash entry IDs.
        app.toast(String(localized: "Open Recently Deleted to recover photos."))
    }

    static func deleteForever(_ ids: [String], app: AppModel) {
        app.toast(String(localized: "Manage permanent deletion in Apple Photos or Drime."))
    }

    /// „Foto“, „2 Fotos“, „Video“, „3 Objekte“ – für Rückfragen.
    static func noun(_ assets: [Asset]) -> String {
        let n = assets.count
        if assets.allSatisfy(\.isImage) { return n == 1 ? String(localized: "Foto") : String(localized: "\(n) Fotos") }
        if assets.allSatisfy(\.isVideo) { return n == 1 ? String(localized: "Video") : String(localized: "\(n) Videos") }
        return n == 1 ? String(localized: "Objekt") : String(localized: "\(n) Objekte")
    }
    /// Ganze Sätze je Sprache (Bausteine wie „Diese“ + „Fotos“ + „werden“ lassen sich nicht übersetzen)
    static func hideQuestion(_ assets: [Asset]) -> String {
        let n = assets.count
        if assets.allSatisfy(\.isImage) {
            return n == 1 ? String(localized: "Dieses Foto wird ausgeblendet, ist aber weiterhin im Album „Ausgeblendet“ zu sehen.")
                          : String(localized: "Diese \(n) Fotos werden ausgeblendet, sind aber weiterhin im Album „Ausgeblendet“ zu sehen.")
        }
        if assets.allSatisfy(\.isVideo) {
            return n == 1 ? String(localized: "Dieses Video wird ausgeblendet, ist aber weiterhin im Album „Ausgeblendet“ zu sehen.")
                          : String(localized: "Diese \(n) Videos werden ausgeblendet, sind aber weiterhin im Album „Ausgeblendet“ zu sehen.")
        }
        return n == 1 ? String(localized: "Dieses Objekt wird ausgeblendet, ist aber weiterhin im Album „Ausgeblendet“ zu sehen.")
                      : String(localized: "Diese \(n) Objekte werden ausgeblendet, sind aber weiterhin im Album „Ausgeblendet“ zu sehen.")
    }

    static func setFavorite(_ assets: [Asset], _ on: Bool, timeline: TimelineStore) {
        for var a in assets { a.isFavorite = on; timeline.update(a) }
        Task { try? await ImmichClient.shared.update(assets.map(\.id), ["isFavorite": on]) }
    }

    static func delete(_ ids: [String], app: AppModel, timeline: TimelineStore, done: @escaping () -> Void = {}) {
        Task {
            do {
                try await ImmichClient.shared.trash(ids)
                timeline.remove(ids)
                done()
            } catch Actions.DeleteFailure.disconnected {
                app.toast(String(localized: "Connect Drime before deleting backed-up items."))
            } catch Actions.DeleteFailure.unconfirmed(let removedLocal) {
                app.toast(removedLocal
                    ? String(localized: "iPhone copies moved to Recently Deleted. Check Drime Trash separately.")
                    : String(localized: "Couldn’t confirm deletion. Check Drime Trash and try again."))
            } catch {
                app.toast(String(localized: "Deletion cancelled or unavailable."))
            }
        }
    }
}

/// Items of iCloud Shared Albums: view-only here (PhotoKit can't change or delete them, and they are not part of
/// the library or its backup); "Save to Library" makes a copy the owner's own.
@MainActor
enum SharedItems {
    /// an album shared through Drime takes photos from this account
    @MainActor static var canAdd: Bool {
        (SharedAlbums.shared.mine + SharedAlbums.shared.withMe).contains { SharedAlbums.shared.canAdd($0.id) }
    }
    static func isShared(_ assets: [Asset]) -> Bool { !assets.isEmpty && assets.allSatisfy { PhotoIndex.shared.isShared($0.id) } }

    static func save(_ ids: [String], app: AppModel) async {
        guard !ids.isEmpty else { return }
        app.busy = String(localized: "Saving …")
        let n = await Actions.saveToLibrary(ids)
        app.busy = nil
        if n == 0 { app.toast(String(localized: "Couldn't save to the library")) }
        else { app.toast(n == 1 ? String(localized: "Saved to Library") : String(localized: "\(n) saved to Library")) }
    }
}

// MARK: - Bögen

struct AddToAlbumSheet: View {
    let ids: [String]
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var albums: [AlbumDTO] = []
    @State private var askName = false
    @State private var created = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible(), spacing: 14)], spacing: 18) {
                    Button { askName = true } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.appFill2)
                                .aspectRatio(1, contentMode: .fit)
                                .overlay { Image(systemName: "plus").font(.system(size: 34, weight: .medium)).foregroundStyle(.blue) }
                            Text(String(localized: "Neues Album …")).font(.system(size: 15, weight: .semibold))
                            Text(" ").font(.system(size: 13))
                        }
                    }
                    ForEach(albums) { a in
                        Button { add(a.id) } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Group { if let t = a.albumThumbnailAssetId { AssetThumb(id: t, size: .preview) } else { Color.appFill2 } }
                                    .aspectRatio(1, contentMode: .fit)
                                    .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                                Text(a.albumName).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                                Text("\(a.assetCount)").font(.system(size: 13)).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .buttonStyle(.plain)
                .padding(20)
            }
            .navigationTitle(String(localized: "Zum Album hinzufügen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Abbrechen"), role: .cancel) { dismiss() } } }
        }
        .task { albums = AlbumSort.modified.apply((try? await ImmichClient.shared.albums()) ?? []) }
        .sheet(isPresented: $askName, onDismiss: { if created { dismiss() } }) {
            NewAlbumSheet(initial: ids) { _ in created = true }
        }
    }

    private func add(_ album: String) {
        Task { await AlbumActions.add(album, ids) }
        app.toast(String(localized: "Zum Album hinzugefügt"))
        dismiss()
    }
}

/// „Datum/Uhrzeit anpassen“ – ein Objekt: neues Datum; mehrere: um die Differenz verschieben (wie Apple).
struct DateTimeSheet: View {
    let assets: [Asset]
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @State private var date = Date()

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(String(localized: "Original")).font(.footnote).foregroundStyle(.secondary)
                        Text(Fmt.fullDate.string(from: assets.first?.date ?? Date()) + " " + Fmt.time.string(from: assets.first?.date ?? Date()))
                        if assets.count > 1 {
                            Text(String(localized: "Alle \(assets.count) Objekte werden um denselben Abstand verschoben.")).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
                Section {
                    DatePicker(String(localized: "Datum"), selection: $date).datePickerStyle(.graphical)
                        .environment(\.timeZone, DateParsing.utc)
                }
            }
            .navigationTitle(String(localized: "Datum & Uhrzeit anpassen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Anpassen")) { save() }.bold() }
            }
        }
        .onAppear { date = assets.first?.date ?? Date() }
    }

    private func save() {
        guard let first = assets.first else { return }
        let api = ImmichClient.shared
        let minutes = Int((date.timeIntervalSince(first.date) / 60).rounded())
        Task {
            if assets.count == 1 {
                // Wanduhrzeit ohne Zone → Server rechnet mit der bisherigen Zeitzone des Fotos
                let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.timeZone = DateParsing.utc
                f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
                try? await api.raw("assets/\(first.id)", method: "PUT", body: api.json(["dateTimeOriginal": f.string(from: date)]))
            } else if minutes != 0 {
                try? await api.update(assets.map(\.id), ["dateTimeRelative": minutes])
            }
            try? await Task.sleep(for: .seconds(2))   // Server liest Metadaten neu ein
            await timeline.reload()
        }
        dismiss()
    }
}

/// „Ort anpassen“ – Ort suchen oder auf der Karte wählen, „Kein Ort“ entfernt ihn.
struct LocationSheet: View {
    let assets: [Asset]
    @Environment(\.dismiss) private var dismiss
    @Environment(TimelineStore.self) private var timeline
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var position: MapCameraPosition = .automatic
    @State private var picked: CLLocationCoordinate2D?
    @State private var pickedName = ""

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                MapReader { proxy in
                    Map(position: $position) {
                        if let picked { Marker(pickedName.isEmpty ? String(localized: "Ort") : pickedName, coordinate: picked) }
                    }
                    .onTapGesture { p in
                        if let c = proxy.convert(p, from: .local) { picked = c; pickedName = "" }
                    }
                }
                .frame(height: 260)
                List {
                    if query.isEmpty {
                        Button(String(localized: "Kein Ort"), systemImage: "location.slash", role: .destructive) { save(nil) }
                    }
                    ForEach(results, id: \.self) { item in
                        Button { save(item.location.coordinate) } label: {
                            VStack(alignment: .leading) {
                                Text(item.name ?? "").foregroundStyle(.primary)
                                if let a = item.address?.shortAddress { Text(a).font(.footnote).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: String(localized: "Ort suchen"))
            .task(id: query) {
                guard query.count > 1 else { results = []; return }
                try? await Task.sleep(for: .milliseconds(250))
                let r = MKLocalSearch.Request(); r.naturalLanguageQuery = query
                results = (try? await MKLocalSearch(request: r).start().mapItems) ?? []
            }
            .navigationTitle(String(localized: "Ort anpassen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Fertig")) { save(picked) }.bold().disabled(picked == nil) }
            }
        }
    }

    private func save(_ c: CLLocationCoordinate2D?) {
        // Immich kennt kein „Ort löschen“ – 0/0 wird beim Einlesen als „kein Ort“ behandelt
        let lat = c?.latitude ?? 0, lon = c?.longitude ?? 0
        Task {
            try? await ImmichClient.shared.update(assets.map(\.id), ["latitude": lat, "longitude": lon])
            try? await Task.sleep(for: .seconds(2))
            await timeline.reload()
        }
        dismiss()
    }
}

/// Diashow im Vollbild: Überblendung, langsamer Zoom, Tippen pausiert.
struct SlideshowView: View {
    let assets: [Asset]
    @Environment(\.dismiss) private var dismiss
    @State private var index = 0
    @State private var zoom = false
    @State private var paused = false
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        let photos = assets.filter(\.isImage)
        ZStack {
            Color.black.ignoresSafeArea()
            if !photos.isEmpty {
                AssetThumb(id: photos[index % photos.count].id, size: .preview)
                    .aspectRatio(photos[index % photos.count].ratio, contentMode: .fit)
                    .scaleEffect(zoom ? 1.08 : 1)
                    .animation(.linear(duration: 3), value: zoom)
                    .id(index)
                    .transition(.opacity)
            }
            if paused {
                VStack {
                    HStack {
                        Spacer()
                        Button { dismiss() } label: {
                            Image(systemName: "xmark").font(.system(size: 17, weight: .semibold)).foregroundStyle(.white).frame(width: 44, height: 44).contentShape(.rect)
                        }
                        .glassEffect(.regular.interactive(), in: .circle)
                    }
                    Spacer()
                    Image(systemName: "play.fill").font(.system(size: 22)).foregroundStyle(.white)
                        .frame(width: 60, height: 60).glassEffect(.regular, in: .circle)
                    Spacer()
                }
                .padding(20)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { withAnimation { paused.toggle() } }
        .statusBarHidden()
        .onAppear { zoom = true }
        .onReceive(timer) { _ in
            guard !paused, photos.count > 1 else { return }
            withAnimation(.easeInOut(duration: 0.9)) { index += 1 }
            zoom = false; DispatchQueue.main.async { zoom = true }
        }
    }
}

/// Kurze Bestätigung oben („Kopiert“, „Zum Album hinzugefügt“ …).
struct ToastBadge: View {
    @Environment(AppModel.self) private var app
    var body: some View {
        if let t = app.toastText {
            Text(t).font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 22).padding(.vertical, 11)
                .glassEffect(.regular.tint(.black.opacity(0.45)), in: .capsule)
                .padding(.top, 8)
                .transition(.move(edge: .top).combined(with: .opacity))
        }
    }
}

/// Menüeinträge wie in Fotos – `style` bestimmt, welche Gruppe oben als Symbolreihe steht.
struct AssetMenu: View {
    enum Style { case context, selection, viewer }
    let assets: [Asset]
    let style: Style
    let present: (ActionSheet) -> Void
    var onDelete: () -> Void = {}
    /// viewer: what only this kind of item offers, under More
    var extra: AnyView?
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline

    private var ids: [String] { assets.map(\.id) }
    private var allFav: Bool { !assets.isEmpty && assets.allSatisfy(\.isFavorite) }
    private var inTrash: Bool { !assets.isEmpty && assets.allSatisfy { $0.trashedAt != nil } }
    private var allHidden: Bool { !assets.isEmpty && assets.allSatisfy(\.isHidden) }

    var body: some View {
        if inTrash { trashMenu } else if SharedItems.isShared(assets) { sharedMenu } else { normalMenu }
    }

    /// In a shared album (view-only): share, save a copy to the library, copy, slideshow, print.
    @ViewBuilder private var sharedMenu: some View {
        Button(String(localized: "Teilen"), systemImage: "square.and.arrow.up") { Task { await ShareService.share(ids, app: app) } }
        Button(String(localized: "Save to Library"), systemImage: "square.and.arrow.down") {
            let chosen = ids
            Task { await SharedItems.save(chosen, app: app) }
        }
        Button(String(localized: "Kopieren"), systemImage: "doc.on.doc") { Task { await AssetActions.copy(assets, app: app) } }
        Button(String(localized: "Start Slideshow"), systemImage: "play.rectangle") { present(.slideshow(assets)) }
        if assets.contains(where: \.isImage) {
            Button("Drucken", systemImage: "printer") { Task { await AssetActions.print(assets, app: app) } }
        }
    }

    /// In „Zuletzt gelöscht“ gibt es wie bei Apple nur Wiederherstellen und endgültiges Löschen.
    @ViewBuilder private var trashMenu: some View {
        Button(String(localized: "Wiederherstellen"), systemImage: "arrow.uturn.backward.circle") {
            AssetActions.restore(ids, app: app, timeline: timeline); onDelete()
        }
        Button(String(localized: "Löschen"), systemImage: "trash", role: .destructive) {
            present(.confirmDeleteForever(assets, done: onDelete))
        }
    }

    @ViewBuilder private var normalMenu: some View {
        switch style {
        case .context:
            // Photos' menu of a tile (iOS 26), row by row
            topRow
            Section { shareButton; favButton }
            Section { addToMenu; adjustMenu; showInLibraryButton }
            Section { deleteButton }
        case .selection:
            topRow
            Section { slideshowButton; favButton }
            Section { addToMenu; adjustMenu; showInLibraryButton }
            Section {
                pasteEditsButton
                Menu("More", systemImage: "ellipsis.circle") {
                    copyPasteInfo
                    printButton
                    memoryButton
                    stackButton
                }
            }
            Section { deleteButton }
        case .viewer:
            viewerMenu
        }
    }

    /// Photos' menu in the viewer (iOS 26): Copy, Duplicate, Hide | Start Slideshow | Add To, Adjust Info | Don't Feature
    /// This Person. (Delete is in the bar below.) What only this app has is under More.
    @ViewBuilder private var viewerMenu: some View {
        let picture = assets.contains(where: \.isImage)
        topRow
        Section { slideshowButton }
        Section { addToMenu; adjustMenu; showInLibraryButton }
        Section {
            pasteEditsButton
            Menu("More", systemImage: "ellipsis.circle") {
                if picture { copyEditsButton }
                copyPasteInfo
                printButton
                stackButton
                extra
            }
        }
        Section { dontFeature }
    }

    private var topRow: some View {
        ControlGroup { copyButton; duplicateButton; hideButton }.controlGroupStyle(.menu)
    }
    /// (Share Options and Save to Device are in here and behind the share button of the bars, not in the menus)
    private var shareButton: some View {
        Menu("Share", systemImage: "square.and.arrow.up") { ShareChoices(ids: ids) { present(.shareOptions(ids)) } }
    }
    private var addToMenu: some View {
        Menu("Add To", systemImage: "rectangle.stack.badge.plus") {
            Section {
                Button("Album", systemImage: "rectangle.stack") { present(.addToAlbum(ids)) }
                if SharedItems.canAdd { Button("Shared Album", systemImage: "person.2.crop.square.stack") { present(.addToShared(ids)) } }
            }
            Section {
                Button("New Album", systemImage: "plus.rectangle.on.rectangle") { present(.newAlbum(ids)) }
                if DrimeAPI.shared.isConnected { Button("New Shared Album", systemImage: "person.2.badge.plus") { present(.newShared(ids)) } }
            }
        }
    }
    private var adjustMenu: some View {
        Menu("Adjust Info", systemImage: "info.circle") {
            Button("Adjust Date & Time", systemImage: "calendar.badge.clock") { present(.dateTime(assets)) }
            Button("Adjust Location", systemImage: "mappin.circle") { present(.location(assets)) }
        }
    }
    @ViewBuilder private var dontFeature: some View {
        if let a = assets.first, assets.count == 1 {
            ForEach(FaceStore.shared.people(in: a.id).filter { !$0.hidden && !NotFeatured.contains($0.id) }.prefix(3), id: \.id) { p in
                Button(p.name.isEmpty ? "Don’t Feature This Person" : "Don’t Feature \(p.name)", systemImage: "xmark.circle", role: .destructive) {
                    NotFeatured.set(p.id, true)
                    app.toast(String(localized: "Kommt nicht mehr in Rückblicke und Empfehlungen"))
                    NotificationCenter.default.post(name: .notFeaturedChanged, object: nil)
                }
            }
        }
    }

    @ViewBuilder private var showInLibraryButton: some View {
        if assets.count == 1, let a = assets.first, app.outsideLibrary, !a.isHidden, !PhotoIndex.shared.leftOut.ids.contains(a.id) {
            Button("Show in Library", systemImage: "photo.on.rectangle") { app.showInLibrary(a.id) }
        }
    }
    @ViewBuilder private var printButton: some View {
        if assets.contains(where: \.isImage) {
            Button("Print", systemImage: "printer") { Task { await AssetActions.print(assets, app: app) } }
        }
    }
    @ViewBuilder private var stackButton: some View {
        if assets.count > 1 {
            Button("Stack", systemImage: "square.stack.3d.down.right") {
                let chosen = assets
                onDelete()   // ends the selection: the other photos of the stack leave the grid anyway
                Task { await AssetActions.stack(chosen, app: app, timeline: timeline) }
            }
        } else if let a = assets.first, style == .viewer {
            Button("Unstack", systemImage: "square.stack.3d.up.slash") { Task { await AssetActions.unstack(a, app: app, timeline: timeline) } }
        }
    }
    private var copyButton: some View {
        Button("Copy", systemImage: "doc.on.doc") { Task { await AssetActions.copy(assets, app: app) } }
    }
    private var duplicateButton: some View {
        Button("Duplicate", systemImage: "plus.square.on.square") { Task { await AssetActions.duplicate(assets, app: app, timeline: timeline) } }
    }
    @ViewBuilder private var hideButton: some View {
        if allHidden {
            Button("Unhide", systemImage: "eye") { AssetActions.setHidden(false, ids: ids, app: app, timeline: timeline, done: onDelete) }
        } else {
            Button("Hide", systemImage: "eye.slash") { present(.confirmHide(assets, done: onDelete)) }
        }
    }
    private var slideshowButton: some View {
        Button("Start Slideshow", systemImage: "play.rectangle") { present(.slideshow(assets)) }
    }
    private var deleteButton: some View {
        Button("Delete", systemImage: "trash", role: .destructive) { AssetActions.delete(ids, app: app, timeline: timeline, done: onDelete) }
    }
    /// Carry the edits of one photo over to others
    @ViewBuilder private var copyEditsButton: some View {
        if assets.count == 1, let a = assets.first, a.isImage {
            Button("Copy Edits", systemImage: "slider.horizontal.2.square.on.square") { Task { await EditClipboard.copy(from: a, app: app) } }
        }
    }
    @ViewBuilder private var pasteEditsButton: some View {
        if EditClipboard.hasEdits, assets.contains(where: \.isImage) {
            Button("Paste Edits", systemImage: "slider.horizontal.2.square.badge.arrow.down") {
                Task { await EditClipboard.paste(on: assets, app: app, timeline: timeline) }
            }
        }
    }

    /// Eigener Rückblick aus den ausgewählten Fotos (GitHub #55): Titel = häufigster Ort, sonst „Mein Rückblick“;
    /// spielt gleich ab und lässt sich im Rückblick umbenennen.
    @ViewBuilder private var memoryButton: some View {
        let photos = assets.filter(\.isImage)
        // memories are shown in Collections and on the widget: never made of hidden photos
        if photos.count >= 3, !photos.contains(where: \.isHidden) {
            Button(String(localized: "Rückblick erstellen"), systemImage: "sparkles") {
                let cities = Dictionary(grouping: photos.compactMap(\.city), by: { $0 })
                let title = cities.max { $0.value.count < $1.value.count }?.key ?? String(localized: "Mein Rückblick")
                guard let m = MemoryCenter.shared.addCustom(title: title, assets: photos) else { return }
                onDelete()
                Task { try? await Task.sleep(for: .milliseconds(300)); app.memory = m }
            }
        }
    }

    private var favButton: some View {
        Button(allFav ? "Unfavourite" : "Favourite", systemImage: allFav ? "heart.slash" : "heart") {
            AssetActions.setFavorite(assets, !allFav, timeline: timeline)
        }
    }

    /// Datum und Ort kopieren/einsetzen
    private var copyPasteInfo: some View {
        Menu(String(localized: "Kopieren & Einsetzen"), systemImage: "doc.on.clipboard") {
            if assets.count == 1, let a = assets.first {
                Button(String(localized: "Datum & Uhrzeit kopieren"), systemImage: "calendar") { AssetActions.copyDate(a, app: app) }
                Button(String(localized: "Ort kopieren"), systemImage: "mappin") { Task { await AssetActions.copyLocation(a, app: app) } }
            }
            if AssetActions.copiedDate != nil {
                Button(String(localized: "Datum & Uhrzeit einsetzen"), systemImage: "calendar.badge.plus") {
                    Task { await AssetActions.pasteDate(assets, app: app, timeline: timeline) }
                }
            }
            if AssetActions.copiedLocation != nil {
                Button(String(localized: "Ort einsetzen"), systemImage: "mappin.and.ellipse") {
                    Task { await AssetActions.pasteLocation(assets, app: app, timeline: timeline) }
                }
            }
        }
    }
}

/// Kontextmenü der Mediathek in UIKit – gleiche Einträge wie `AssetMenu` im Stil `.context`
/// (das Raster hat UIKit-Kacheln, ein SwiftUI-`.contextMenu` je Kachel kostete beim Scrollen spürbar).
@MainActor
enum AssetMenuUIKit {
    static func context(_ a: Asset, app: AppModel, timeline: TimelineStore, onRemove: (() -> Void)? = nil) -> UIMenu {
        let ids = [a.id]
        func img(_ n: String) -> UIImage? { UIImage(systemName: n) }
        let top = UIMenu(options: .displayInline, preferredElementSize: .medium, children: [
            UIAction(title: "Copy", image: img("doc.on.doc")) { _ in Task { await AssetActions.copy([a], app: app) } },
            UIAction(title: "Duplicate", image: img("plus.square.on.square")) { _ in
                Task { await AssetActions.duplicate([a], app: app, timeline: timeline) }
            },
            a.isHidden
                ? UIAction(title: "Unhide", image: img("eye")) { _ in
                    AssetActions.setHidden(false, ids: ids, app: app, timeline: timeline) { onRemove?() }
                }
                : UIAction(title: "Hide", image: img("eye.slash")) { _ in app.sheet = .confirmHide([a], done: { onRemove?() }) },
        ])
        var how: [UIMenuElement] = [UIAction(title: "Share…", image: img("square.and.arrow.up")) { _ in Task { await ShareService.share(ids, app: app) } }]
        switch SaveToDevice.offer(ids) {
        case .save: how.append(UIAction(title: "Save to Device", image: img("square.and.arrow.down")) { _ in Task { await SaveToDevice.save(ids, app: app) } })
        case .remove: how.append(UIAction(title: "Remove from Device", image: img("iphone.slash")) { _ in Task { await SaveToDevice.remove(ids, app: app) } })
        case nil: break
        }
        how.append(UIAction(title: "Share Options…", image: img("slider.horizontal.3")) { _ in app.sheet = .shareOptions(ids) })
        let share = UIMenu(options: .displayInline, children: [
            UIMenu(title: "Share", image: img("square.and.arrow.up"), children: how),
            UIAction(title: a.isFavorite ? "Unfavourite" : "Favourite", image: img(a.isFavorite ? "heart.slash" : "heart")) { _ in
                AssetActions.setFavorite([a], !a.isFavorite, timeline: timeline)
            },
        ])
        var add: [UIMenuElement] = [UIAction(title: "Album", image: img("rectangle.stack")) { _ in app.sheet = .addToAlbum(ids) }]
        if SharedItems.canAdd {
            add.append(UIAction(title: "Shared Album", image: img("person.2.crop.square.stack")) { _ in app.sheet = .addToShared(ids) })
        }
        var new: [UIMenuElement] = [UIAction(title: "New Album", image: img("plus.rectangle.on.rectangle")) { _ in app.sheet = .newAlbum(ids) }]
        if DrimeAPI.shared.isConnected {
            new.append(UIAction(title: "New Shared Album", image: img("person.2.badge.plus")) { _ in app.sheet = .newShared(ids) })
        }
        var place: [UIMenuElement] = [
            UIMenu(title: "Add To", image: img("rectangle.stack.badge.plus"),
                   children: [UIMenu(options: .displayInline, children: add), UIMenu(options: .displayInline, children: new)]),
            UIMenu(title: "Adjust Info", image: img("info.circle"), children: [
                UIAction(title: "Adjust Date & Time", image: img("calendar.badge.clock")) { _ in app.sheet = .dateTime([a]) },
                UIAction(title: "Adjust Location", image: img("mappin.circle")) { _ in app.sheet = .location([a]) },
            ]),
        ]
        if app.outsideLibrary, !a.isHidden, !PhotoIndex.shared.leftOut.ids.contains(a.id) {
            place.append(UIAction(title: "Show in Library", image: img("photo.on.rectangle")) { _ in app.showInLibrary(a.id) })
        }
        let delete = UIMenu(options: .displayInline, children: [
            UIAction(title: "Delete", image: img("trash"), attributes: .destructive) { _ in
                AssetActions.delete(ids, app: app, timeline: timeline) { onRemove?() }
            },
        ])
        return UIMenu(children: [top, share, UIMenu(options: .displayInline, children: place), delete])
    }
}

/// "Add To › Shared Album": the albums shared through Drime this account may add to.
struct AddToSharedSheet: View {
    let ids: [String]
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    var body: some View {
        let list = (SharedAlbums.shared.mine + SharedAlbums.shared.withMe).filter { SharedAlbums.shared.canAdd($0.id) }
        NavigationStack {
            List(list, id: \.id) { a in
                Button {
                    let app = self.app, ids = self.ids
                    dismiss()
                    Task { await SharedAlbumActions.add(ids, to: a.id, app: app) }
                } label: {
                    HStack(spacing: 12) {
                        AlbumPicture(id: a.rows.last.map { SharedAlbums.itemID($0.file.id) }).frame(width: 56, height: 56)
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        VStack(alignment: .leading) {
                            Text(a.name).foregroundStyle(.primary)
                            Text(a.rows.count.formatted()).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                    }
                    .contentShape(.rect)
                }
                .tint(.primary)
            }
            .listStyle(.plain)
            .overlay { if list.isEmpty { ContentUnavailableView("No Shared Albums", systemImage: "person.2.crop.square.stack") } }
            .navigationTitle("Add to Shared Album")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .topBarLeading) { Button("Cancel", role: .cancel) { dismiss() } } }
        }
    }
}

/// "Show Selected" as in Photos: only the chosen photos, a tap takes one out (or back in); the blue check goes back to
/// the page with what is left.
struct SelectedSheet: View {
    let assets: [Asset]
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var large = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 2), count: large ? 1 : 3), spacing: 2) {
                    ForEach(assets) { a in tile(a) }
                }
                .padding(.bottom, 70)
            }
            .overlay(alignment: .bottom) {
                Button(app.selected.isEmpty ? "Select All" : "Deselect All") {
                    Haptics.selection()
                    app.selected = app.selected.isEmpty ? Set(assets.map(\.id)) : []
                }
                .font(.system(size: 17, weight: .medium)).buttonStyle(.glass).buttonBorderShape(.capsule).controlSize(.large)
                .padding(.bottom, 8)
                .accessibilityIdentifier("selected.none")
            }
            .navigationTitle(SelectionText.make(assets.filter { app.selected.contains($0.id) }, count: app.selected.count))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { withAnimation(.smooth(duration: 0.3)) { large.toggle() } } label: {
                        Image(systemName: large ? "square.grid.3x3" : "rectangle.grid.1x2")
                    }
                    .accessibilityLabel(large ? "Small Pictures" : "Large Pictures")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "checkmark") }
                        .buttonStyle(.glassProminent).tint(.blue)
                        .accessibilityLabel("Done").accessibilityIdentifier("selected.done")
                }
            }
        }
        .presentationDetents([.large])
    }

    private func tile(_ a: Asset) -> some View {
        let on = app.selected.contains(a.id)
        return Button { Haptics.selection(); app.toggle(a.id) } label: {
            Color.appFill.aspectRatio(large ? a.ratio : 1, contentMode: .fit)
                .overlay { AssetThumb(id: a.id, size: large ? .preview : .thumbnail) }
                .overlay { if !on { Color.black.opacity(0.35) } }
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                        .symbolRenderingMode(.palette).foregroundStyle(.white, on ? Color.blue : .white)
                        .shadow(color: .black.opacity(0.3), radius: 2).padding(6)
                }
                .clipped().contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(a.isVideo ? "Video" : "Photo")
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

extension View {
    /// Zeigt die Bögen aus `AssetMenu` an (Mediathek über AppModel, Einzelansicht mit eigenem Zustand).
    func actionSheets(_ item: Binding<ActionSheet?>) -> some View {
        modifier(ConfirmDialogs(item: item))
            .sheet(item: Binding(get: { if case .slideshow = item.wrappedValue { nil } else if item.wrappedValue?.isDialog == true { nil } else { item.wrappedValue } },
                                 set: { item.wrappedValue = $0 })) { s in
                switch s {
                case .addToAlbum(let ids): AddToAlbumSheet(ids: ids)
                case .newAlbum(let ids): NewAlbumSheet(initial: ids)
                case .addToShared(let ids): AddToSharedSheet(ids: ids)
                case .newShared(let ids): NewSharedAlbumSheet(initial: ids)
                case .selected(let a): SelectedSheet(assets: a)
                case .dateTime(let a): DateTimeSheet(assets: a).presentationDetents([.large])
                case .location(let a): LocationSheet(assets: a)
                case .shareLink(let ids): ShareLinkSheet(ids: ids).presentationDetents([.large])
                case .albumLink(let id): ShareLinkSheet(ids: [], album: id).presentationDetents([.large])
                case .shareAlbum(let ref, let ids): AlbumShareSheet(ref: ref, ids: ids)
                case .shareOptions(let ids): ShareOptionsSheet(ids: ids).presentationDetents([.medium, .large])
                case .slideshow, .confirmHide, .confirmDeleteForever: EmptyView()
                }
            }
            .fullScreenCover(item: Binding(get: { if case .slideshow = item.wrappedValue { item.wrappedValue } else { nil } },
                                           set: { item.wrappedValue = $0 })) { s in
                if case .slideshow(let a) = s { SlideshowView(assets: a).preferredColorScheme(.dark) }
            }
    }
}

/// Wie lange ein gelöschtes Objekt noch in „Zuletzt gelöscht“ bleibt (Server-Einstellung: 30 Tage).
enum TrashDays {
    static let keep = 30
    static func left(_ a: Asset) -> Int {
        guard let t = a.trashedAt else { return keep }
        let gone = Calendar.current.dateComponents([.day], from: t, to: Date()).day ?? 0
        return max(0, keep - gone)
    }
    static func text(_ a: Asset) -> String {
        let d = left(a)
        return d == 1 ? String(localized: "1 Tag") : d == 0 ? String(localized: "Heute") : String(localized: "\(d) Tage")
    }
}

/// Rückfragen vor Ausblenden / endgültigem Löschen (Texte wie in Fotos).
private struct ConfirmDialogs: ViewModifier {
    @Binding var item: ActionSheet?
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline

    private var shown: Binding<Bool> {
        Binding(get: { item?.isDialog == true }, set: { if !$0 { item = nil } })
    }

    func body(content: Content) -> some View {
        content.confirmationDialog(title, isPresented: shown, titleVisibility: .visible) {
            switch item {
            case .confirmHide(let a, let done):
                Button(String(localized: "\(AssetActions.noun(a)) ausblenden"), role: .destructive) {
                    AssetActions.setHidden(true, ids: a.map(\.id), app: app, timeline: timeline, done: done)
                }
            case .confirmDeleteForever(let a, let done):
                Button(String(localized: "\(AssetActions.noun(a)) löschen"), role: .destructive) {
                    AssetActions.deleteForever(a.map(\.id), app: app); done()
                }
            default: EmptyView()
            }
        }
    }

    private var title: String {
        switch item {
        case .confirmHide(let a, _):
            return AssetActions.hideQuestion(a)
        case .confirmDeleteForever(let a, _):
            return a.count == 1 ? String(localized: "Dieses Objekt wird endgültig gelöscht. Dieser Vorgang kann nicht widerrufen werden.")
                                : String(localized: "Diese \(a.count) Objekte werden endgültig gelöscht. Dieser Vorgang kann nicht widerrufen werden.")
        default: return ""
        }
    }
}
