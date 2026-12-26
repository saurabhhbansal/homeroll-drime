import SwiftUI
import LocalAuthentication

/// Medienarten und „Sonstige“ wie in Apple Fotos. Woher die Zuordnung kommt:
/// - `tag`: Server-Dienst `immich-kategorien` (server/kategorien.py) bzw. später der Backup-Motor der App setzt Tags „Kategorie/<tag>“
/// - sonst: direkt aus Immich (Typ, Favorit, Papierkorb …) oder lokal auf dem Gerät (zuletzt angesehen/geteilt)
enum Category: String, CaseIterable, Hashable, Identifiable {
    case videos, selfies, livePhotos, portrait, panoramas, timelapse, slomo, cinematic, bursts,
         screenshots, screenRecordings, animated, raw, prores
    case favorites, hidden, trash, duplicates, receipts, handwriting, illustrations, qrCodes,
         recentlySaved, recentlyViewed, recentlyEdited, recentlyShared, documents, imports, map, pets, largeVideos

    var id: String { rawValue }

    static let mediaTypes: [Category] = [.videos, .selfies, .livePhotos, .portrait, .panoramas, .timelapse,
                                         .slomo, .cinematic, .bursts, .screenshots, .screenRecordings, .animated, .raw, .prores]
    static let others: [Category] = [.favorites, .hidden, .trash, .duplicates, .largeVideos, .pets, .receipts, .handwriting,
                                     .illustrations, .qrCodes, .recentlySaved, .recentlyViewed, .recentlyEdited,
                                     .recentlyShared, .documents, .imports, .map]

    var title: String {
        switch self {
        case .videos: String(localized: "Videos"); case .selfies: String(localized: "Selfies"); case .livePhotos: String(localized: "Live Photos"); case .portrait: String(localized: "Porträt")
        case .panoramas: String(localized: "Panoramen"); case .timelapse: String(localized: "Zeitraffer"); case .slomo: String(localized: "Slo-Mo"); case .cinematic: String(localized: "Kino")
        case .bursts: String(localized: "Serien"); case .screenshots: String(localized: "Bildschirmfotos"); case .screenRecordings: String(localized: "Bildschirmaufnahmen")
        case .animated: String(localized: "Animiert"); case .raw: "RAW"; case .prores: "ProRes"
        case .favorites: String(localized: "Favoriten"); case .hidden: String(localized: "Ausgeblendet"); case .trash: String(localized: "Zuletzt gelöscht")
        case .duplicates: String(localized: "Duplikate"); case .largeVideos: String(localized: "Große Videos"); case .receipts: String(localized: "Belege"); case .handwriting: String(localized: "Handschrift")
        case .illustrations: String(localized: "Illustrationen"); case .qrCodes: String(localized: "QR-Codes"); case .recentlySaved: String(localized: "Zuletzt gesichert")
        case .recentlyViewed: String(localized: "Zuletzt angesehen"); case .recentlyEdited: String(localized: "Zuletzt bearbeitet")
        case .recentlyShared: String(localized: "Zuletzt geteilt"); case .documents: String(localized: "Dokumente"); case .imports: String(localized: "Importe"); case .map: String(localized: "Karte")
        case .pets: String(localized: "Haustiere")
        }
    }

    var icon: String {
        switch self {
        case .videos: "video"; case .selfies: "person.crop.square"; case .livePhotos: "livephoto"
        case .portrait: "f.cursive.circle"; case .panoramas: "pano"; case .timelapse: "timelapse"
        case .slomo: "slowmo"; case .cinematic: "film"; case .bursts: "square.stack.3d.down.right"
        case .screenshots: "camera.viewfinder"; case .screenRecordings: "record.circle"
        case .animated: "square.stack.3d.forward.dottedline"; case .raw: "r.square.on.square"; case .prores: "p.circle"
        case .favorites: "heart"; case .hidden: "eye.slash"; case .trash: "trash"; case .duplicates: "square.on.square"
        case .receipts: "doc.text"; case .handwriting: "pencil.and.scribble"; case .illustrations: "scribble.variable"
        case .qrCodes: "qrcode"; case .recentlySaved: "square.and.arrow.down"; case .recentlyViewed: "eye"
        case .recentlyEdited: "slider.horizontal.3"; case .recentlyShared: "square.and.arrow.up"
        case .documents: "doc"; case .imports: "square.and.arrow.down.on.square"; case .map: "map"
        case .pets: "pawprint"; case .largeVideos: "externaldrive"
        }
    }

    /// Name des Tags unter „Kategorie/…“ (gleiche Namen setzt später auch die App beim Sichern).
    var tag: String? {
        switch self {
        // feste (deutsche) Namen wie auf dem Server – nicht `title`, das ist übersetzt
        case .selfies: "Selfies"; case .livePhotos: "Live Photos"; case .panoramas: "Panoramen"; case .bursts: "Serien"
        case .screenshots: "Bildschirmfotos"; case .screenRecordings: "Bildschirmaufnahmen"; case .animated: "Animiert"
        case .receipts: "Belege"; case .handwriting: "Handschrift"; case .illustrations: "Illustrationen"; case .documents: "Dokumente"
        case .portrait: "Porträt"; case .timelapse: "Zeitraffer"; case .slomo: "Slo-Mo"; case .cinematic: "Kino"
        case .raw: "RAW"; case .prores: "ProRes"; case .qrCodes: "QR-Codes"; case .imports: "Importe"
        case .recentlyEdited: "Bearbeitet"   // setzt der Editor der App
        case .pets: "Haustiere"              // Bildanalyse auf dem iPhone
        default: nil
        }
    }

    var locked: Bool { self == .hidden || self == .trash }

    /// Anhang an den Dateinamen bearbeiteter Fassungen (in der Sprache des iPhones; liest niemand zurück).
    static var editedSuffix: String { String(localized: "_bearbeitet", comment: "Anhang an Dateinamen bearbeiteter Fotos") }

    /// Server-Tag „Kategorie/<Name>“ in der Sprache des iPhones anzeigen (gespeichert bleibt der deutsche Name).
    static func displayName(forTag value: String) -> String {
        let prefix = "Kategorie/"
        guard value.hasPrefix(prefix) else { return value }
        let name = String(value.dropFirst(prefix.count))
        let shown: String
        switch name {
        case "Bearbeitet": shown = String(localized: "Bearbeitet")
        case "Bereinigt": shown = String(localized: "Bereinigt")
        default: shown = allCases.first { $0.tag == name }?.title ?? name
        }
        return String(localized: "Kategorie") + "/" + shown
    }

    /// Suchwörter, mit denen die Suche direkt auf die Kategorie springt.
    var synonyms: [String] {
        switch self {
        case .screenshots: ["screenshot", "screenshots", "bildschirmfoto"]
        case .screenRecordings: ["bildschirmaufnahme", "bildschirmvideo", "screen recording"]
        case .selfies: ["selfie"]; case .videos: ["video", "film", "filme"]; case .panoramas: ["panorama"]
        case .receipts: ["beleg", "quittung", "kassenbon", "kassenzettel", "rechnung", "receipt", "invoice"]
        case .documents: ["dokument", "brief", "scan", "document"]; case .qrCodes: ["qr", "qr-code", "qrcode"]
        case .pets: ["haustier", "haustiere", "pet", "pets"]
        case .favorites: ["favorit", "lieblingsfotos"]; case .livePhotos: ["live photo", "live photos", "livephoto", "livephotos"]
        case .animated: ["gif", "gifs"]; case .portrait: ["portrait", "porträts", "porträtmodus"]
        default: []
        }
    }
}

/// Lokal geführte Listen (Apple führt sie auch nur auf dem Gerät).
enum RecentStore {
    static func ids(_ c: Category) -> [String] { UserDefaults.standard.stringArray(forKey: "recent.\(c.rawValue)") ?? [] }
    static func add(_ id: String, to c: Category) {
        add([id], to: c)
    }
    static func add(_ newIDs: [String], to c: Category) {
        var seen = Set<String>()
        var recent: [String] = []
        for id in newIDs + ids(c) where seen.insert(id).inserted {
            recent.append(id)
            if recent.count == 300 { break }
        }
        UserDefaults.standard.set(recent, forKey: "recent.\(c.rawValue)")
    }
    /// „Verlauf löschen“ wie bei Apple (nur die Liste, die Fotos bleiben)
    static func clear(_ c: Category) { UserDefaults.standard.removeObject(forKey: "recent.\(c.rawValue)") }
}

/// Lädt die Objekte einer Kategorie.
@MainActor
enum CategoryLoader {
    private static var tagIDs: [String: String] = [:]

    static func load(_ c: Category, timeline: TimelineStore) async -> [Asset] {
        let api = ImmichClient.shared
        func s(_ f: [String: Any], _ size: Int = 5000) async -> [Asset] {
            ((try? await api.search(filter: f, size: size)) ?? []).map(\.asset)
        }
        switch c {
        case .videos: return await s(["type": ["eq": "VIDEO"]])
        case .favorites: return await s(["isFavorite": ["eq": true]])
        case .livePhotos:
            // Server kennt Live Photos über isMotion (auch ohne Tag), dazu was die Zeitleiste schon weiß
            var out = await s(["isMotion": ["eq": true]])
            let have = Set(out.map(\.id))
            out += timeline.allLoaded.filter { $0.isLivePhoto && !have.contains($0.id) }
            return out
        case .hidden, .trash: return []  // dedicated views behind LockGate
        case .recentlySaved:
            let since = ISO8601DateFormatter().string(from: Date().addingTimeInterval(-30 * 86400))
            return await s(["createdAt": ["gte": since]], 1000)
        case .recentlyViewed, .recentlyShared:
            return RecentStore.ids(c).compactMap { timeline.asset($0) }
        case .duplicates, .map, .largeVideos: return []
        default:
            guard let tag = c.tag, let id = await tagID(tag) else { return [] }
            var out = await s(["tagIds": ["any": [id]]])
            if c == .livePhotos {   // Live Photos kennt die Zeitleiste auch ohne Tag
                let have = Set(out.map(\.id))
                out += timeline.allLoaded.filter { $0.isLivePhoto && !have.contains($0.id) }
            }
            return out
        }
    }

    static func tagID(_ name: String) async -> String? {
        if tagIDs.isEmpty || tagIDs["Kategorie/\(name)"] == nil {
            for t in (try? await ImmichClient.shared.tags()) ?? [] { tagIDs[t.value] = t.id }
        }
        return tagIDs["Kategorie/\(name)"]
    }
}

/// Kachel wie in Fotos: Symbol + Name, Schloss bei geschützten Alben.
/// Measured (docs/apple-photos-ios26.md): 38 pt high, the icons centred 18 pt from the left, the names 38 pt from it.
struct CategoryTile: View {
    static let height: CGFloat = 38
    let category: Category
    let width: CGFloat
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: category.icon).font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 28)
            Text(category.title).font(.system(size: 17)).lineLimit(1).minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if category.locked {
                Image(systemName: "lock.fill").font(.system(size: 12)).foregroundStyle(.secondary)
            }
        }
        .foregroundStyle(.primary)
        .padding(.leading, 4).padding(.trailing, 12)
        .frame(width: width, height: Self.height)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.appFill))
        .contentShape(.rect)
    }
}

/// Seitlich blätterndes Raster mit drei Reihen (Medienarten / Sonstige).
struct CategoryRows: View {
    let items: [Category]
    @Environment(\.cardSide) private var side
    /// The columns line up with the cards of the other rows: two small cards wide, or one large
    private var width: CGFloat { side < 160 ? side * 2 + 8 : side }
    var body: some View {
        ScrollView(.horizontal) {
            LazyHGrid(rows: Array(repeating: GridItem(.fixed(CategoryTile.height), spacing: 6), count: 3), spacing: 8) {
                ForEach(items) { c in
                    NavigationLink(value: CollectionRoute.category(c)) { CategoryTile(category: c, width: width) }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("collection.\(c.rawValue)")
                }
            }
            .scrollTargetLayout()
        }
        .contentMargins(.horizontal, 16, for: .scrollContent)
        .scrollTargetBehavior(.viewAligned)
        .scrollIndicators(.hidden)
    }
}

/// Komplette Liste (Tippen auf „Medienarten >“ / „Sonstige >“).
struct CategoryListScreen: View {
    let title: String
    let items: [Category]
    var body: some View {
        List(items) { c in
            NavigationLink(value: CollectionRoute.category(c)) {
                Label { Text(c.title) } icon: { Image(systemName: c.icon) }
                    .badge(c.locked ? Text(Image(systemName: "lock.fill")) : nil)
            }
            .accessibilityIdentifier("collection.\(c.rawValue)")
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .scrollContentBackground(.hidden)
        .background(Color.appBackground)
    }
}

/// Title of a private album in the system bar. The system's back button stays (it carries the swipe back); it only
/// goes while an action runs.
struct PrivateAlbumHeader: ViewModifier {
    let title: String
    var busy = false

    func body(content: Content) -> some View {
        // Photos' title stands large at the left under the bar; it is part of the page, so that the bar stays the same
        // from the locked page to the open one
        content
            .safeAreaInset(edge: .top, spacing: 0) {
                Text(title).font(.system(size: 34, weight: .bold)).lineLimit(1).minimumScaleFactor(0.7)
                    .accessibilityAddTraits(.isHeader)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.top, 5)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .navigationBarBackButtonHidden(busy)
            .toolbar { ToolbarItem(placement: .principal) { Color.clear.frame(width: 1, height: 1) } }
    }
}

/// Face ID / Code vor „Ausgeblendet“ und „Zuletzt gelöscht“ – wie in Fotos:
/// Sperrseite mit „Album anzeigen“, Face ID startet von selbst, der Code nur auf Knopfdruck.
/// Einmal entsperrt bleiben beide Alben offen, bis die App in den Hintergrund geht.
struct LockGate<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var phase
    @State private var hint: String?
    @State private var asking = false
    @State private var visit = Visit()

    /// Whether the page is on screen, and the question iOS is asking for it
    @MainActor private final class Visit { var here = false; var question: LAContext? }

    /// Locked again as soon as the page is left, as in Photos: whoever opens it next is asked. (The viewer, sheets and iOS'
    /// own questions lie above the page, which stays.) A question still open goes, too: answered later, it would unlock an
    /// album nobody is looking at.
    var body: some View {
        ZStack { page }
            .onAppear { visit.here = true }
            .onDisappear {
                visit.here = false
                visit.question?.invalidate(); visit.question = nil
                // something that covers the whole screen may count as leaving: the page is back after it
                @MainActor func covered() -> Bool { app.viewer != nil || app.memory != nil || app.sheet != nil }
                guard covered() else { app.privateUnlocked = false; return }
                Task {
                    while covered() { try? await Task.sleep(for: .milliseconds(300)) }
                    try? await Task.sleep(for: .milliseconds(800))
                    if !visit.here { app.privateUnlocked = false }
                }
            }
    }

    @ViewBuilder private var page: some View {
        // nur am Entsperrt-Zustand hängen (nicht an der Szenen-Phase): Während der Face-ID-/Code-Abfrage ist die App
        // „inaktiv“ – das ließ die Ansicht zwischen Sperre und Inhalt springen und die Abfrage abbrechen (GitHub #69)
        if app.privateUnlocked {
            // (not `privacySensitive`: iOS then draws the buttons in the bar as grey blocks whenever the app is not quite in
            // front, as while Face ID closes, and leaves them there next to the real ones. The cover below and
            // `PrivacyShield` hide the pictures.)
            content()
                .overlay {
                    if phase != .active { Color.appBackground.ignoresSafeArea() }
                }
        } else {
            VStack(spacing: 16) {
                Image(systemName: "lock.fill").font(.system(size: 44)).foregroundStyle(.secondary)
                Text(Self.prompt).font(.system(size: 22, weight: .bold)).multilineTextAlignment(.center)
                Button(String(localized: "Album anzeigen")) { Task { await unlock() } }
                    .font(.body).buttonStyle(.borderless).disabled(asking)
                    .accessibilityIdentifier("privateAlbum.unlock")
                if let hint {
                    Text(hint).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button(String(localized: "Einstellungen öffnen")) {
                        if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                    }.font(.footnote)
                }
            }
            .padding(.horizontal, 44)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.appBackground)
            .modifier(PrivateAlbumHeader(title: title))
            .task {
                #if DEBUG && targetEnvironment(simulator)
                // The UI test taps View Album to simulate a successful authentication.
                if ProcessInfo.processInfo.environment["HR_TEST_ALBUM_AUTH"] == "manual" { return }
                #endif
                // erst nach dem Hereinschieben der Seite fragen – sonst brach iOS die Face-ID-Abfrage oft sofort ab
                try? await Task.sleep(for: .milliseconds(450))
                await unlock()
            }
        }
    }

    static var prompt: String {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_TEST_ALBUM_AUTH"] == "manual" {
            return String(localized: "Code eingeben, um dieses Album anzuzeigen")
        }
        #endif
        let ctx = LAContext()
        _ = ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch ctx.biometryType {
        case .faceID: return String(localized: "Face ID verwenden oder Code eingeben, um dieses Album anzuzeigen")
        case .touchID: return String(localized: "Touch ID verwenden oder Code eingeben, um dieses Album anzuzeigen")
        case .opticID: return String(localized: "Optic ID verwenden oder Code eingeben, um dieses Album anzuzeigen")
        default: return String(localized: "Code eingeben, um dieses Album anzuzeigen")
        }
    }

    /// Face ID mit Code als Ausweg (wie Fotos). Jede Abfrage mit frischem Kontext; abgebrochene System-Abfragen einmal wiederholen.
    private func unlock(retry: Bool = true) async {
        guard !Task.isCancelled, visit.here, !app.privateUnlocked, !asking, UIApplication.shared.applicationState == .active else { return }
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_TEST_ALBUM_AUTH"] == "manual" {
            app.privateUnlocked = true
            return
        }
        #endif
        asking = true; defer { asking = false }
        let ctx = LAContext()
        visit.question = ctx
        defer { if visit.question === ctx { visit.question = nil } }
        ctx.localizedCancelTitle = String(localized: "Abbrechen")
        ctx.localizedFallbackTitle = String(localized: "Code eingeben")
        var err: NSError?
        // Ohne Gerätecode gibt es nichts zu schützen (wie bei Apple).
        guard ctx.canEvaluatePolicy(.deviceOwnerAuthentication, error: &err) else {
            if (err as? LAError)?.code == .passcodeNotSet { app.privateUnlocked = true }
            return
        }
        // Face ID für die App abgeschaltet → trotzdem per Code, aber sagen, wo man es einschaltet
        var bioErr: NSError?
        if !ctx.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &bioErr), ctx.biometryType != .none,
           (bioErr as? LAError)?.code == .biometryNotAvailable {
            hint = String(localized: "Face ID ist für diese App ausgeschaltet. Du kannst es in den Einstellungen erlauben.")
        }
        do {
            if try await ctx.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: String(localized: "Geschützte Alben anzeigen")) {
                // Face ID's own window closes first: the album comes once, with its buttons
                for _ in 0..<20 where UIApplication.shared.applicationState == .inactive { try? await Task.sleep(for: .milliseconds(50)) }
                guard !Task.isCancelled, visit.here, UIApplication.shared.applicationState != .background else { return }
                app.privateUnlocked = true
            }
        } catch let e as LAError where retry && (e.code == .systemCancel || e.code == .appCancel) {
            asking = false
            try? await Task.sleep(for: .milliseconds(500))
            await unlock(retry: false)
        } catch {}
    }
}

/// Speicher aufräumen wie Apples Speicherverwaltung: die größten Videos zuerst, mit Größe; Löschen geht in
/// „Zuletzt gelöscht“ (30 Tage wiederherstellbar).
struct LargeVideosScreen: View {
    @Environment(AppModel.self) private var app
    @State private var videos: [(Asset, Int)]?
    @State private var tiles = PhotoTiles()
    @State private var loaded = 0

    var body: some View {
        let list = videos ?? []
        ScrollView {
            if !list.isEmpty {
                Text(String(localized: "Zusammen \(ByteCountFormatter.string(fromByteCount: Int64(list.reduce(0) { $0 + $1.1 }), countStyle: .file))"))
                    .font(.subheadline).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.top, 8)
            }
            FitGrid(columns: 3) {
                ForEach(Array(list.enumerated()), id: \.element.0.id) { i, e in
                    Button { tiles.open(list.map(\.0), at: i, app: app) } label: {
                        GridCell(asset: e.0).overlay(alignment: .topLeading) {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(e.1), countStyle: .file))
                                .font(.system(size: 12, weight: .semibold)).foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Capsule().fill(.black.opacity(0.55))).padding(5)
                        }
                        .photoTile(e.0.id, tiles)
                    }
                    .buttonStyle(.plain)
                    .assetContextMenu(e.0) { videos?.removeAll { $0.0.id == e.0.id } }
                }
            }
            .padding(.top, 8)
        }
        .photoTilePage(tiles)
        .overlay {
            if videos == nil { LoadingIndicator(label: loaded > 0 ? String(localized: "\(loaded) Videos geprüft …") : String(localized: "Videos werden geprüft …")) }
            else if list.isEmpty { ContentUnavailableView(String(localized: "Keine Videos"), systemImage: "video") }
        }
        .navigationTitle(String(localized: "Große Videos"))
        .navigationBarTitleDisplayMode(.inline)
        .background(Color.appBackground)
        .task {
            // Immich sortiert nicht nach Größe → alle Videos mit Dateigröße holen (in Seiten), hier sortieren
            let all = (try? await ImmichClient.shared.search(filter: ["type": ["eq": "VIDEO"]], size: 50_000)) ?? []
            loaded = all.count
            videos = all.compactMap { d in d.exifInfo?.fileSizeInByte.map { (d.asset, $0) } }
                .sorted { $0.1 > $1.1 }.prefix(200).map { $0 }
        }
    }
}

/// Duplicates: exact copies in groups, merged one group at a time (`Duplicates`).
struct DuplicatesScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(TimelineStore.self) private var timeline
    @State private var groups: [DuplicateGroupDTO]?
    @State private var confirm: DuplicateGroupDTO?
    @State private var tiles = PhotoTiles()

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 26) {
                if let groups, !groups.isEmpty {
                    Text(groups.count == 1 ? String(localized: "1 group") : String(localized: "\(groups.count) Gruppen"))
                        .font(.subheadline.weight(.medium)).foregroundStyle(.secondary)
                        .padding(.horizontal, 20).padding(.bottom, -14)
                }
                ForEach(groups ?? []) { g in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text(g.assets.first.map { Fmt.dayMonthYear.string(from: $0.asset.date) } ?? "")
                                .font(.system(size: 17, weight: .semibold))
                            Spacer()
                            Button(String(localized: "Zusammenführen")) { confirm = g }
                                .font(.system(size: 15, weight: .semibold))
                                .padding(.horizontal, 14).frame(height: 32)
                                .glassEffect(.regular.interactive(), in: .capsule)
                                .disabled(app.busy != nil)
                                .accessibilityIdentifier("duplicates.merge")
                        }
                        ScrollView(.horizontal) {
                            HStack(spacing: 8) {
                                let list = g.assets.map(\.asset)
                                ForEach(Array(list.enumerated()), id: \.element.id) { i, a in
                                    Button { tiles.open(list, at: i, app: app) } label: {
                                        AssetThumb(id: a.id).frame(width: 110, height: 110)
                                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                            .overlay(alignment: .bottomTrailing) {
                                                if g.suggestedKeepAssetIds?.contains(a.id) == true {
                                                    Image(systemName: "checkmark.circle.fill").symbolRenderingMode(.multicolor)
                                                        .font(.system(size: 20)).padding(6)
                                                }
                                            }
                                            .photoTile(a.id, tiles)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                        }
                        .scrollIndicators(.hidden)
                    }
                    .padding(.horizontal, 20)
                }
            }
            .padding(.top, 4).padding(.bottom, 110)
        }
        .photoTilePage(tiles)
        .background(Color.appBackground)
        .navigationTitle(String(localized: "Duplikate"))
        .navigationBarTitleDisplayMode(.inline)
        .overlay { if groups == nil { LoadingIndicator() } }
        .overlay { if groups?.isEmpty == true { ContentUnavailableView(String(localized: "Keine Duplikate"), systemImage: "square.on.square",
                                                                              description: Text("Photos and videos that are in your library more than once as exactly the same file appear here.")) } }
        // again when the library has changed: a copy deleted elsewhere is no duplicate any more
        .task(id: PhotoIndex.shared.version) {
            let now = try? await ImmichClient.shared.duplicates()
            if !Task.isCancelled { groups = now ?? groups ?? [] }
        }
        .confirmationDialog(String(localized: "Duplikate zusammenführen?"), isPresented: .init(get: { confirm != nil }, set: { if !$0 { confirm = nil } }),
                            titleVisibility: .visible, presenting: confirm) { g in
            Button(String(localized: "Zusammenführen")) { Task { await merge(g) } }
        } message: { _ in
            Text("One copy stays, with the albums, captions, and favorite of the others. Those go to Recently Deleted for 30 days.")
        }
    }

    private func merge(_ g: DuplicateGroupDTO) async {
        let keep = g.suggestedKeepAssetIds?.isEmpty == false ? g.suggestedKeepAssetIds! : [g.assets[0].id]
        app.busy = String(localized: "Merging …")
        defer { app.busy = nil }
        do {
            try await ImmichClient.shared.resolveDuplicate(g, keep: keep)
            groups?.removeAll { $0.id == g.id }
            timeline.remove(g.assets.map(\.id).filter { !keep.contains($0) })
        } catch where PhotoEdits.declined(error) {
            // "Don't Allow": the group stays
        } catch Actions.DeleteFailure.disconnected {
            app.toast(String(localized: "Connect Drime before deleting backed-up items."))
        } catch Actions.DeleteFailure.unconfirmed(let removedLocal) {
            app.toast(removedLocal
                ? String(localized: "iPhone copies moved to Recently Deleted. Check Drime Trash separately.")
                : String(localized: "Couldn’t confirm deletion. Check Drime Trash and try again."))
        } catch {
            app.toast(error is Duplicates.Failure ? error.localizedDescription : String(localized: "Deletion cancelled or unavailable."))
        }
    }
}
