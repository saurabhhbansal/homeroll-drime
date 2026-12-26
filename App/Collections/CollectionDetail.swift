import SwiftUI
import MapKit
import ContactsUI

/// Lädt die Inhalte einer Sammlung und zeigt sie als Raster.
struct CollectionDetail: View {
    let route: CollectionRoute
    let model: CollectionsModel
    @Environment(TimelineStore.self) private var timeline
    @Environment(AppModel.self) private var app
    @State private var loaded: [Asset]?
    /// Person umbenannt: neuer Titel ohne Neuladen
    @State private var renamed: String?
    /// Gesamtzahl, solange eine große Person noch seitenweise nachlädt
    @State private var total: Int?
    @AppStorage("collections.newestFirst") private var newestFirst = true

    var body: some View {
        switch route {
        case .category(.map): MapScreen(markers: model.markers)
        case .category(.duplicates): DuplicatesScreen()
        case .category(.largeVideos): LargeVideosScreen()
        case .category(.hidden): LockGate(title: Category.hidden.title) { HiddenAlbum() }
        case .category(.trash): LockGate(title: Category.trash.title) { RecentlyDeletedAlbum() }.task { TrashStore.shared.prefetch() }
        case .allMemories: MemoriesScreen()
        case .allMediaTypes: CategoryListScreen(title: String(localized: "Medienarten"), items: Category.mediaTypes)
        case .allOthers: CategoryListScreen(title: String(localized: "Sonstige"), items: Category.others)
        case .allAlbums: AlbumsPage(model: model, tab: .personal)
        case .allSharedAlbums: AlbumsPage(model: model, tab: .shared)
        case .sharedActivity: AlbumsPage(model: model, tab: .activity)
        case .albumFolder(let id): AlbumFolderPage(model: model, folderID: id)
        case .allDays: DaysScreen(model: model)
        case .allTrips: TripsScreen(model: model)
        case .allGroups: PeopleGroupsScreen(people: model.people)
        case .album(let a): AlbumScreen(ref: a)
        case .folder(let p): FolderScreen(path: p)
        case .allPeople:
            PeopleScreen(people: model.people)
        default: grid
        }
    }

    /// The photos a page starts from: other ones, and it is loaded again (a photo taken out of Featured Photos)
    private var fixed: [String] {
        switch route {
        case .assets(_, let ids): ids
        case .featured: model.featured.map(\.id)
        default: []
        }
    }

    private var grid: some View {
        AssetGridScreen(title: renamed ?? title, subtitle: subtitle, assets: loaded ?? known ?? [], loading: loaded == nil && known == nil,
                        total: total, symbol: symbol, menu: extraMenu,
                        onRemove: { id in withAnimation(.snappy) { loaded?.removeAll { $0.id == id } } })
            .task(id: fixed) {
                switch route {
                case .person(let p): if loaded == nil { await streamPerson(p.id) }
                case .featured:
                    // on the way back the page stays as it is until the new list is there
                    await FeaturedPage.load(row: model.featured, timeline: timeline) { now in if now != loaded { loaded = now } }
                case .trip, .day: if loaded == nil { loaded = await load() }
                default:
                    // a page of the sidebar stays open behind the others: what came in meanwhile is added on the way back
                    let now = await load()
                    if !Task.isCancelled, now != loaded { loaded = now }
                }
            }
            // deleted or hidden meanwhile (selection bar, viewer): gone here too; favourites and edits follow
            .onChange(of: PhotoIndex.shared.version) { _, _ in
                guard let now = loaded else { return }
                loaded = now.compactMap { a in PhotoIndex.shared.anyItem(a.id)?.asset }.filter { !$0.isHidden }
            }
    }

    private var extraMenu: AnyView? {
        if case .category(let c) = route, c == .recentlyViewed || c == .recentlyShared {
            // wie Apple: Verlauf von „Zuletzt angesehen/geteilt“ löschen
            return AnyView(Menu {
                Button(String(localized: "Verlauf löschen"), systemImage: "clock.badge.xmark", role: .destructive) {
                    RecentStore.clear(c); withAnimation(.snappy) { loaded = [] }
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .accessibilityLabel(String(localized: "More")))
        }
        guard case .person(let p) = route else { return nil }
        return AnyView(PersonMenu(person: p) { renamed = $0.isEmpty ? String(localized: "Unbenannt") : $0 })
    }

    /// What the tile already had: the page grows out of it with its photos in place
    private var known: [Asset]? {
        switch route {
        case .trip(let t): t.assets
        case .day(let d): d.assets
        case .featured: model.featured
        default: nil
        }
    }

    private var symbol: String {
        switch route {
        case .category(let c): c.icon
        case .person: "person.crop.square"
        case .group: "person.2.crop.square.stack"
        case .smart: "gearshape"
        default: "photo.on.rectangle.angled"
        }
    }

    private var subtitle: String {
        if case .trip(let t) = route { return CollectionText.range(t.start, t.end) }
        if case .day(let d) = route { return Fmt.weekdayDay.string(from: d.day) }
        return ""
    }

    private var title: String {
        switch route {
        case .trip(let t): t.title
        case .day(let d): d.title
        case .category(let c): c.title
        case .album(let a): a.name
        case .person(let p): p.name.isEmpty ? String(localized: "Unbenannt") : p.name
        case .assets(let t, _): t
        case .featured: String(localized: "Empfohlene Fotos")
        case .folderPhotos(let p): FolderStore.name(p)
        case .smart(let id): SmartAlbums.shared.album(id)?.name ?? ""
        case .group(let g): g.title(model.people)
        default: ""
        }
    }

    /// Person seitenweise: die ersten Fotos sofort zeigen, den Rest im Hintergrund anhängen (GitHub #70).
    /// Zuerst die Seite, die oben im Raster steht (neueste bzw. älteste).
    private func streamPerson(_ id: String) async {
        Task { if let n = await ImmichClient.shared.personCount(id) { total = n } }
        var first = true
        do {
            try await ImmichClient.shared.searchStream(filter: ["personIds": ["any": [id]]],
                                                       order: newestFirst ? "desc" : "asc") { page in
                let add = page.map(\.asset)
                if first { loaded = add; first = false } else { loaded?.append(contentsOf: add) }
            }
        } catch {}
        if loaded == nil { loaded = [] }
        total = nil   // ab jetzt zählt die geladene Liste (Entfernen aktualisiert sie)
    }

    private func load() async -> [Asset] {
        let c = ImmichClient.shared
        let all = timeline.allLoaded
        switch route {
        case .category(let cat): return await CategoryLoader.load(cat, timeline: timeline)
        case .group(let g):
            return ((try? await c.search(filter: ["personIds": ["all": g.people]], size: 200_000, order: "asc")) ?? []).map(\.asset)
        case .album(let a):
            return ((try? await c.search(filter: ["albumIds": ["any": [a.id]]], size: 200_000, order: "asc")) ?? []).map(\.asset)
        case .person(let p):
            return ((try? await c.search(filter: ["personIds": ["any": [p.id]]], size: 200_000, order: "asc")) ?? []).map(\.asset)
        case .assets(_, let ids):
            let set = Set(ids); return all.filter { set.contains($0.id) }
        case .folderPhotos(let p): return await FolderStore.shared.assets(p)
        case .trip(let t): return t.assets
        case .day(let d): return d.assets
        case .smart(let id):
            guard let a = SmartAlbums.shared.album(id) else { return [] }
            return ((try? await c.search(filter: a.filter, size: 2000)) ?? []).map(\.asset)
        default: return []
        }
    }
}

extension CollectionsModel {
    /// The people row again, after People was grouped anew (`peopleChanged`): named first, like `load()`.
    func reloadPeople() async {
        guard let p = try? await ImmichClient.shared.people() else { return }
        people = p.filter { !$0.name.isEmpty } + p.filter { $0.name.isEmpty }
    }
}

/// „…“ einer Person wie in Fotos: benennen, Favorit, zusammenführen, ausblenden.
struct PersonMenu: View {
    let person: PersonRef
    let renamed: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var askName = false
    @State private var merging = false
    @State private var reviewing = false
    @State private var askBirthday = false
    @State private var birthday: Date?
    @State private var birthdayDraft = Date()
    @State private var favorite = false
    @State private var hidden = false
    @State private var linked = false
    @State private var contactPhoto = false
    @State private var notFeatured = false

    var body: some View {
        Menu {
            Section {
                AutomaticNameButtons(person: person.id, name: person.name) { linked = false; contactPhoto = false; renamed("") }
                Button(person.name.isEmpty ? String(localized: "Name hinzufügen") : String(localized: "Umbenennen"), systemImage: "pencil") { askName = true }
            }
            Section {
                Button(String(localized: "Mit Person zusammenführen …"), systemImage: "person.2.badge.plus") { merging = true }
                Button(String(localized: "Weitere Fotos prüfen"), systemImage: "person.crop.circle.badge.questionmark") { reviewing = true }
            }
            Section {
                Button(favorite ? String(localized: "Kein Favorit") : String(localized: "Als Favorit"), systemImage: favorite ? "heart.slash" : "heart") {
                    favorite.toggle()
                    let on = favorite
                    Task { try? await ImmichClient.shared.updatePerson(person.id, ["isFavorite": on]) }
                }
                Button(birthday == nil ? String(localized: "Geburtstag hinzufügen") : String(localized: "Geburtstag ändern"), systemImage: "gift") {
                    birthdayDraft = birthday ?? Calendar.current.date(byAdding: .year, value: -30, to: Date())!; askBirthday = true
                }
                if linked {
                    // the person's picture: the linked contact's photo or their face (needs access to Contacts)
                    if ContactSearch.access == .allowed {
                        Button(contactPhoto ? String(localized: "Use Face as Picture") : String(localized: "Use Contact Photo"),
                               systemImage: contactPhoto ? "face.smiling" : "person.crop.square") {
                            contactPhoto.toggle()
                            ContactLinks.setUsesPhoto(contactPhoto, for: person.id)
                            PersonThumbs.forget(person.id); ImageCache.shared.bumpPerson(person.id)
                        }
                    }
                    Button(String(localized: "Kontakt trennen"), systemImage: "person.crop.circle.badge.xmark") {
                        let hadPhoto = contactPhoto
                        ContactLinks.set(nil, for: person.id); linked = false; contactPhoto = false
                        if hadPhoto { PersonThumbs.forget(person.id); ImageCache.shared.bumpPerson(person.id) }
                        app.toast(String(localized: "Kontakt getrennt"))
                    }
                } else {
                    Button(String(localized: "Kontaktdaten verknüpfen"), systemImage: "person.crop.circle.badge.plus") { ContactPicker.present { c in link(c) } }
                }
            }
            Section {
                Button(notFeatured ? String(localized: "Diese Person wieder vorschlagen") : String(localized: "Diese Person nicht vorschlagen"),
                       systemImage: notFeatured ? "star" : "star.slash") {
                    notFeatured.toggle()
                    NotFeatured.set(person.id, notFeatured)
                    app.toast(notFeatured ? String(localized: "Kommt nicht mehr in Rückblicke und Empfehlungen") : String(localized: "Wird wieder vorgeschlagen"))
                    NotificationCenter.default.post(name: .notFeaturedChanged, object: nil)
                }
                Button(hidden ? String(localized: "Wieder anzeigen") : String(localized: "Aus „Personen“ ausblenden"), systemImage: hidden ? "eye" : "eye.slash") {
                    hidden.toggle()
                    let on = hidden
                    Task { try? await ImmichClient.shared.updatePerson(person.id, ["isHidden": on]) }
                    app.toast(on ? String(localized: "Ausgeblendet") : String(localized: "Wird wieder angezeigt"))
                    if on { dismiss() }
                }
            }
        } label: {
            Image(systemName: "ellipsis")   // in the system bar, which draws the glass
        }
        .accessibilityLabel(String(localized: "More"))
        .onAppear { notFeatured = NotFeatured.contains(person.id) }
        .sheet(isPresented: $askName) {
            // typing offers matching contacts; choosing one names the person and links the contact
            PersonNamePrompt(title: person.name.isEmpty ? String(localized: "Name hinzufügen") : String(localized: "Umbenennen"),
                             text: person.name) { n, contact in
                if let contact {
                    link(id: contact.id, name: n, born: contact.birthday)
                } else {
                    Task { try? await ImmichClient.shared.updatePerson(person.id, ["name": n]) }
                    renamed(n)
                }
            }
        }
        .sheet(isPresented: $merging) { MergePeopleSheet(target: person) { dismiss() } }
        .sheet(isPresented: $reviewing) { FaceReviewSheet(person: person) }
        .sheet(isPresented: $askBirthday) {
            NavigationStack {
                DatePicker(String(localized: "Geburtstag"), selection: $birthdayDraft, in: ...Date(), displayedComponents: .date)
                    .datePickerStyle(.wheel).labelsHidden().padding()
                    .navigationTitle(String(localized: "Geburtstag")).navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { askBirthday = false } }
                        ToolbarItem(placement: .topBarTrailing) {
                            Button(String(localized: "Sichern")) {
                                let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
                                let d = f.string(from: birthdayDraft); birthday = birthdayDraft; askBirthday = false
                                Task { try? await ImmichClient.shared.updatePerson(person.id, ["birthDate": d]) }
                                app.toast(String(localized: "Geburtstag gesichert – erscheint in Rückblicken"))
                            }.bold()
                        }
                    }
            }
            .presentationDetents([.medium])
        }
        .task {
            linked = ContactLinks.contact(for: person.id) != nil
            contactPhoto = linked && ContactLinks.usesPhoto(person.id)
            if let all = try? await ImmichClient.shared.allPeople(withHidden: true), let me = all.first(where: { $0.id == person.id }) {
                favorite = me.isFavorite == true; hidden = me.isHidden == true
                if let b = me.birthDate { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; birthday = f.date(from: String(b.prefix(10))) }
            }
        }
    }
}

extension PersonMenu {
    /// Kontakt übernehmen: Name (Vor- und Nachname) und – falls im Kontakt – Geburtstag auf den Server schreiben
    fileprivate func link(_ c: CNContact) {
        link(id: c.identifier, name: [c.givenName, c.familyName].filter { !$0.isEmpty }.joined(separator: " "), born: c.birthday)
    }

    /// Link a contact (from the picker or chosen while typing the name): its name and birthday go to the person.
    fileprivate func link(id contact: String, name n: String, born: DateComponents?) {
        ContactLinks.set(contact, for: person.id); linked = true
        var fields: [String: String] = [:]   // nur Text → Sendable (Swift 6: kein Datenrennen beim Weitergeben an den Task)
        if !n.isEmpty { fields["name"] = n; renamed(n) }
        if let b = born, let y = b.year, let m = b.month, let d = b.day {
            fields["birthDate"] = String(format: "%04d-%02d-%02d", y, m, d)
            birthday = Calendar.current.date(from: DateComponents(year: y, month: m, day: d))
        }
        if !fields.isEmpty {
            let id = person.id, name = fields["name"] as? String, birth = fields["birthDate"] as? String
            Task {
                var f: [String: Any] = [:]
                if let name { f["name"] = name }
                if let birth { f["birthDate"] = birth }
                try? await ImmichClient.shared.updatePerson(id, f)
            }
        }
        app.toast(String(localized: "Mit Kontakt verknüpft"))
    }
}

/// "Review More Photos": groups and single faces that look like this person. What is tapped joins them, and so do later
/// photos of the same group.
struct FaceReviewSheet: View {
    let person: PersonRef
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var matches: [PeopleSuggestions.Match]?
    @State private var chosen: Set<String> = []
    @State private var no: Set<String> = []
    @State private var indexer = VisionIndexer.shared
    @AppStorage("faces.rejected") private var rejectedRaw = ""

    private var name: String { person.name.isEmpty ? "this person" : person.name }
    private var shown: [PeopleSuggestions.Match] { (matches ?? []).filter { !no.contains($0.id) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                // as wide as the page also without content: what lies over it would have no room otherwise
                Color.clear.frame(maxWidth: .infinity).frame(height: 0)
                if !shown.isEmpty {
                    VStack(spacing: 10) {
                        PersonThumb(id: person.id).frame(width: 84, height: 84).clipShape(Circle())
                        Text("Tap everyone who is \(name)").font(.headline).multilineTextAlignment(.center)
                    }
                    .padding(.vertical, 12)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 100), spacing: 12)], spacing: 14) {
                        ForEach(shown) { m in tile(m) }
                    }
                    .padding(.horizontal, 16)
                    if indexer.looking { ProgressView().padding(24) }
                }
            }
            .overlay {
                if shown.isEmpty {
                    if matches == nil || indexer.looking { LoadingIndicator(label: "Looking for similar faces…") } else {
                        ContentUnavailableView("Nothing to Review", systemImage: "person.crop.circle.badge.checkmark",
                                               description: Text("Similar faces in new photos show up here."))
                    }
                }
            }
            .navigationTitle("Review More Photos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel", systemImage: "xmark") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add", systemImage: "checkmark") { add() }.disabled(chosen.isEmpty).accessibilityIdentifier("review.add")
                }
                if !shown.isEmpty, chosen.isEmpty {
                    ToolbarItem(placement: .bottomBar) { Button("None of These") { decline(shown) } }
                }
            }
        }
        .task {
            await load()
            // iOS 27: whoever this app has not looked at yet, this person first; suggestions come in meanwhile
            guard FaceStore.usesApple else { return }
            let work = Task { await indexer.lookAtPeople(first: person.id) }
            repeat { try? await Task.sleep(for: .seconds(2)); await load() } while indexer.looking && !Task.isCancelled
            work.cancel()
        }
    }

    private func tile(_ m: PeopleSuggestions.Match) -> some View {
        let on = chosen.contains(m.id)
        return Button { if on { chosen.remove(m.id) } else { chosen.insert(m.id) } } label: {
            VStack(spacing: 5) {
                FaceCut(face: m.face).aspectRatio(1, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").font(.system(size: 24))
                            .symbolRenderingMode(.palette).foregroundStyle(.white, on ? .blue : .clear).shadow(radius: 2).padding(7)
                    }
                if m.photos > 1 { Text("\(m.photos.formatted()) photos").font(.caption).foregroundStyle(.secondary) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(m.photos > 1 ? "\(m.photos) photos" : "Photo").accessibilityAddTraits(on ? .isSelected : [])
        .contextMenu { Button("Not \(person.name.isEmpty ? "This Person" : person.name)", systemImage: "person.crop.circle.badge.xmark") { decline([m]) } }
    }

    private func load() async {
        let id = person.id, library = LocalServer.shared.visibleIDs, rejected = Set(rejectedRaw.split(separator: ",").map(String.init))
        var new = await Task.detached(priority: .userInitiated) { PeopleSuggestions.review(id, library: library) }.value.filter { !rejected.contains($0.id) }
        #if DEBUG
        // tests: every other face, the few sample pictures hold nobody twice
        if ProcessInfo.processInfo.environment["HR_TEST_FACES"] == "1" {
            new = FaceStore.shared.allFaces().filter { $0.person != id && !rejected.contains($0.id) }.map { .init(face: $0, person: nil, photos: 1, score: 0.5) }
        }
        #endif
        guard !Task.isCancelled else { return }
        // what is on screen keeps its place
        let known = Set((matches ?? []).map(\.id))
        matches = (matches ?? []) + new.filter { !known.contains($0.id) }
    }

    private func decline(_ list: [PeopleSuggestions.Match]) {
        let id = person.id
        no.formUnion(list.map(\.id)); chosen.subtract(list.map(\.id))
        let others = list.compactMap(\.person)
        if !others.isEmpty { FaceStore.shared.updatePerson(id) { $0.notPeople = Array(Set(($0.notPeople ?? []) + others)).sorted() } }
        for m in list where m.person == nil {
            rejectedRaw = (rejectedRaw.isEmpty ? "" : rejectedRaw + ",") + m.face.id
            FaceStore.shared.refuse(m.face.id, person: id)
        }
    }

    private func add() {
        let picked = shown.filter { chosen.contains($0.id) }, id = person.id, count = picked.map(\.photos).reduce(0, +)
        Task {
            let groups = picked.compactMap(\.person)
            if !groups.isEmpty { try? await ImmichClient.shared.mergePeople(into: id, groups) }
            for m in picked where m.person == nil { try? await ImmichClient.shared.assignFace(m.face.id, to: id) }
            NotificationCenter.default.post(name: .peopleChanged, object: nil)
        }
        app.toast(count == 1 ? "1 photo added" : "\(count.formatted()) photos added")
        dismiss()
    }
}

/// One face, cut from its photo
private struct FaceCut: View {
    let face: FaceRecord
    @State private var image: UIImage?
    var body: some View {
        Color.appFill2.overlay { if let image { Image(uiImage: image).resizable().scaledToFill() } }
            .task(id: face.id) { image = await PersonThumbs.cut(face) }
    }
}

/// Andere Personen auswählen, die dieselbe sind – sie gehen in `target` auf (Immich: zusammenführen).
struct MergePeopleSheet: View {
    let target: PersonRef
    let done: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppModel.self) private var app
    @State private var people: [PersonDTO] = []
    @State private var chosen: Set<String> = []
    @State private var confirm = false

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())], spacing: 18) {
                    ForEach(people.filter { $0.id != target.id }) { p in
                        Button { if chosen.contains(p.id) { chosen.remove(p.id) } else { chosen.insert(p.id) } } label: {
                            VStack(spacing: 6) {
                                PersonThumb(id: p.id).aspectRatio(1, contentMode: .fit).clipShape(Circle())
                                    .overlay(alignment: .bottomTrailing) {
                                        if chosen.contains(p.id) {
                                            Image(systemName: "checkmark.circle.fill").font(.system(size: 24))
                                                .symbolRenderingMode(.palette).foregroundStyle(.white, .blue)
                                        }
                                    }
                                Text(p.name.isEmpty ? String(localized: "Unbenannt") : p.name).font(.system(size: 13)).lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(20)
            }
            .navigationTitle(String(localized: "Gleiche Person auswählen"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { Button(String(localized: "Abbrechen")) { dismiss() } }
                ToolbarItem(placement: .topBarTrailing) { Button(String(localized: "Zusammenführen")) { confirm = true }.bold().disabled(chosen.isEmpty) }
            }
            .confirmationDialog(chosen.count == 1 ? String(localized: "Diese Person ist „\(target.name.isEmpty ? String(localized: "Unbenannt") : target.name)“?")
                                                  : String(localized: "Diese \(chosen.count) Personen sind „\(target.name.isEmpty ? String(localized: "Unbenannt") : target.name)“?"),
                                isPresented: $confirm, titleVisibility: .visible) {
                Button(String(localized: "Zusammenführen")) {
                    let ids = Array(chosen)
                    Task { try? await ImmichClient.shared.mergePeople(into: target.id, ids) }
                    app.toast(String(localized: "Zusammengeführt"))
                    dismiss(); done()
                }
            } message: { Text(String(localized: "Alle Fotos dieser Personen erscheinen danach unter einem Namen.")) }
        }
        .task {
            let all = (try? await ImmichClient.shared.allPeople(withHidden: false)) ?? []
            people = all
            // the most alike first: usually the one looked for
            let id = target.id, library = LocalServer.shared.visibleIDs
            let alike = await Task.detached(priority: .userInitiated) { () -> [String] in
                PeopleSuggestions.alike(id, library: library)
                    .filter { $0.score >= FaceModel.current.tuning.suggest }.map { $0.person }
            }.value
            let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let first = alike.compactMap { byID[$0] }, ids = Set(first.map(\.id))
            people = first + all.filter { !ids.contains($0.id) }
        }
    }
}

/// Karte wie in Fotos: Fotos als Vorschaubilder, je nach Zoomstufe zusammengefasst;
/// Tippen öffnet das Raster der Fotos an diesem Ort.
struct MapScreen: View {
    let markers: [MapMarkerDTO]
    @Environment(TimelineStore.self) private var timeline
    @State private var position: MapCameraPosition = .automatic
    @State private var groups: [MapGroup] = []
    @State private var clustering: Task<Void, Never>?
    @State private var region: MKCoordinateRegion?
    /// Kartenart wie Fotos: Erkunden / Satellit (mit Beschriftung) – und 2D/3D
    @AppStorage("map.kind") private var kind = 0
    @AppStorage("map.flat") private var flat = false
    @State private var opened: MapGroup?

    struct MapGroup: Identifiable, Hashable {
        let id: String
        let coord: CLLocationCoordinate2D
        let ids: [String]
        let title: String
        static func == (a: MapGroup, b: MapGroup) -> Bool { a.id == b.id }
        func hash(into h: inout Hasher) { h.combine(id) }
    }

    var body: some View {
        Map(position: $position) {
            ForEach(groups) { g in
                Annotation("", coordinate: g.coord, anchor: .bottom) {
                    Button { opened = g } label: { pin(g) }.buttonStyle(.plain)
                }
            }
        }
        .mapStyle(kind == 1 ? .imagery(elevation: flat ? .flat : .realistic)
                  : kind == 2 ? .hybrid(elevation: flat ? .flat : .realistic, pointsOfInterest: .excludingAll)
                  : .standard(elevation: flat ? .flat : .realistic, pointsOfInterest: .excludingAll))
        .mapControls { MapCompass() }
        .onMapCameraChange(frequency: .onEnd) { ctx in recluster(ctx.region) }
        .ignoresSafeArea()
        .navigationTitle(String(localized: "Karte"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackgroundVisibility(.hidden, for: .navigationBar)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Picker(String(localized: "Kartenart"), selection: $kind) {
                        Label(String(localized: "Erkunden"), systemImage: "map").tag(0)
                        Label(String(localized: "Satellit"), systemImage: "globe.europe.africa").tag(1)
                        Label(String(localized: "Hybrid"), systemImage: "globe.europe.africa.fill").tag(2)
                    }
                    Picker(String(localized: "Ansicht"), selection: $flat) {
                        Text("3D").tag(false)
                        Text("2D").tag(true)
                    }
                } label: {
                    Image(systemName: kind == 0 ? "map" : "globe.europe.africa")
                }
                .accessibilityLabel(String(localized: "Kartenart"))
            }
        }
        // Startausschnitt im Hintergrund berechnen – bei großen Mediatheken (80 000 Orte) hing hier der Hauptthread (#67)
        .task {
            let m = markers
            let r = await Task.detached(priority: .userInitiated) { Self.startRegion(m) }.value
            position = .region(r); recluster(r)
        }
        .onChange(of: markers.count) { if let region { recluster(region) } }
        .navigationDestination(item: $opened) { g in
            AssetGridScreen(title: g.title, assets: assets(for: g.ids))
        }
    }

    private func pin(_ g: MapGroup) -> some View {
        AssetThumb(id: g.ids[0])
            .frame(width: 58, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(.white, lineWidth: 2.5))
            .shadow(color: .black.opacity(0.35), radius: 5, y: 2)
            .overlay(alignment: .topTrailing) {
                if g.ids.count > 1 {
                    Text("\(g.ids.count)").font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                        .padding(.horizontal, 7).frame(minWidth: 22, minHeight: 22)
                        .background(Capsule().fill(.blue)).offset(x: 9, y: -9)
                }
            }
    }

    /// Start wie Apple: um den Ort mit den meisten Fotos, nicht die ganze Welt.
    nonisolated static func startRegion(_ markers: [MapMarkerDTO]) -> MKCoordinateRegion {
        var count: [Int64: Int] = [:], best: Int64 = 0, bestN = 0
        for m in markers {
            let k = Int64(Int(m.lat)) << 32 | Int64(UInt32(truncatingIfNeeded: Int(m.lon)))
            let n = (count[k] ?? 0) + 1; count[k] = n
            if n > bestN { bestN = n; best = k }
        }
        let cell = markers.filter { (Int64(Int($0.lat)) << 32 | Int64(UInt32(truncatingIfNeeded: Int($0.lon)))) == best }
        // ohne Orte: Weltkarte statt eines festen Ortes
        guard !cell.isEmpty else { return MKCoordinateRegion(center: .init(latitude: 20, longitude: 0), span: .init(latitudeDelta: 120, longitudeDelta: 120)) }
        let c = CLLocationCoordinate2D(latitude: cell.map(\.lat).reduce(0, +) / Double(cell.count), longitude: cell.map(\.lon).reduce(0, +) / Double(cell.count))
        return MKCoordinateRegion(center: c, span: MKCoordinateSpan(latitudeDelta: 6, longitudeDelta: 6))
    }

    /// Im Hintergrund neu zusammenfassen, sobald die Karte steht; ältere Rechnungen verwerfen.
    private func recluster(_ r: MKCoordinateRegion) {
        region = r
        clustering?.cancel()
        let markers = markers
        clustering = Task {
            let g = await Task.detached(priority: .userInitiated) { Self.cluster(markers, r) }.value
            guard !Task.isCancelled else { return }
            groups = g
        }
    }

    /// Zusammenfassen auf ein Raster, das mit der Zoomstufe mitwächst (~6 Felder über die Bildhöhe). Nur der sichtbare
    /// Bereich mit etwas Rand, Zahlen statt Text als Zellschlüssel, Überlappende (≈ 1/8 der Höhe) nur mit Nachbarzellen
    /// verschmelzen: 85 000 Orte in < 10 ms statt Sekunden auf dem Hauptthread (Anstoß: Fork vands2013).
    nonisolated static func cluster(_ markers: [MapMarkerDTO], _ r: MKCoordinateRegion) -> [MapGroup] {
        let span = max(r.span.latitudeDelta, 0.002)
        let cellSize = span / 6, near = span / 8
        let all = span >= 30 || r.span.longitudeDelta >= 90          // Weltansicht: nichts wegfiltern
        let latHalf = span * 0.75, lonHalf = max(r.span.longitudeDelta, span) * 0.75   // etwas Rand: Ziehen zeigt keine leeren Ränder
        func key(_ y: Int, _ x: Int) -> Int64 { Int64(y) << 32 | Int64(UInt32(truncatingIfNeeded: x)) }
        struct Cell { var idx: [Int] = []; var lat = 0.0; var lon = 0.0 }
        var cells: [Int64: Cell] = [:]
        for (i, m) in markers.enumerated() {
            if !all {
                var dl = m.lon - r.center.longitude
                if dl > 180 { dl -= 360 } else if dl < -180 { dl += 360 }
                guard abs(m.lat - r.center.latitude) <= latHalf, abs(dl) <= lonHalf else { continue }
            }
            let k = key(Int(floor(m.lat / cellSize)), Int(floor(m.lon / cellSize)))
            cells[k, default: Cell()].idx.append(i)
            cells[k]!.lat += m.lat; cells[k]!.lon += m.lon
        }
        let keys = Array(cells.keys)
        var pos: [Int64: Int] = [:]
        for (n, k) in keys.enumerated() { pos[k] = n }
        var parent = Array(keys.indices)
        func find(_ x: Int) -> Int { var x = x; while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }; return x }
        func center(_ c: Cell) -> (Double, Double) { (c.lat / Double(c.idx.count), c.lon / Double(c.idx.count)) }
        for (n, k) in keys.enumerated() {
            let a = center(cells[k]!)
            let y = Int(Int32(truncatingIfNeeded: k >> 32)), x = Int(Int32(truncatingIfNeeded: k))
            for dy in -1...1 { for dx in -1...1 where dy != 0 || dx != 0 {
                let nk = key(y + dy, x + dx)
                guard let m = pos[nk], let c = cells[nk] else { continue }
                let b = center(c)
                if abs(a.0 - b.0) < near && abs(a.1 - b.1) < near { parent[find(n)] = find(m) }
            } }
        }
        var merged: [Int: [Int]] = [:]
        for (n, k) in keys.enumerated() { merged[find(n), default: []] += cells[k]!.idx }
        // höchstens 120 Stecknadeln (die größten) – jede ist ein eigenes Vorschaubild; mehr ließ die Karte hängen (#67)
        let biggest = merged.values.sorted { $0.count > $1.count }.prefix(120)
        return biggest.map { idx in
            var lat = 0.0, lon = 0.0, first = markers[idx[0]].id
            var places: [String: Int] = [:]
            for i in idx {
                let m = markers[i]
                lat += m.lat; lon += m.lon
                if m.id < first { first = m.id }
                if let c = m.city { places[c, default: 0] += 1 }
            }
            return MapGroup(id: "\(first)@\(cellSize)",
                            coord: CLLocationCoordinate2D(latitude: lat / Double(idx.count), longitude: lon / Double(idx.count)),
                            ids: idx.map { markers[$0].id },
                            title: places.max { $0.value < $1.value }?.key ?? String(localized: "Fotos"))
        }
    }

    private func assets(for ids: [String]) -> [Asset] {
        timeline.assets(ids)
    }
}

