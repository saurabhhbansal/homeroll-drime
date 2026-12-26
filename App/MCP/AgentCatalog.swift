import Foundation

/// What agents may see of the library, decided in one place: hidden and shared-album items never, people and places
/// only when the owner shares them. Pure, so scripts/check-mcp.swift can prove it.
enum AgentCatalog {
    /// One item as the app knows it.
    struct Row: Sendable {
        var id: String
        var hidden = false
        var video = false
        var taken = Date(timeIntervalSince1970: 0)
        var offset = 0
        var width = 0, height = 0
        var durationMs: Int?
        var live = false, favorite = false
        var place = "phone"         // phone | freed | drime
        var backedUp = false
        var verified: Bool?
        var name: String?
        var size: Int64?
        var sha: String?
        var caption: String?
        var latitude: Double?, longitude: Double?
        /// The app's own (German) names of kinds and categories
        var kinds: [String] = []
        var labels: [String: Float] = [:]
        var text = ""
        var stored: AgentStored?
    }
    struct Album: Sendable { var id: String; var name: String; var members: [String] }
    struct Person: Sendable { var id: String; var name: String; var items: Set<String>; var fit: AgentFit? }

    static let kinds: [String: String] = [
        "Bildschirmfotos": "screenshot", "Bildschirmaufnahmen": "screen recording", "ProRes": "prores", "Importe": "import", "Panoramen": "panorama", "Porträt": "portrait", "Live Photos": "live photo", "Zeitraffer": "time-lapse",
        "Slo-Mo": "slo-mo", "Kino": "cinematic", "Serien": "burst", "Selfies": "selfie", "Animiert": "animated", "RAW": "raw", "Belege": "receipt",
        "Dokumente": "document", "Handschrift": "handwriting", "Illustrationen": "illustration", "QR-Codes": "qr code", "Haustiere": "pet",
        "Essen": "food", "Karten": "map",
    ]

    /// `unknown`: item → faces that belong to nobody in `people`
    static func build(_ rows: [Row], albums: [Album], people: [Person], unknown: [String: Int] = [:], sharing: AgentSharing,
                      similarity: (String, String) -> Float?) -> AgentSnapshot {
        let shown = rows.filter { !$0.hidden && AgentText.isID($0.id) }.sorted { ($0.taken, $0.id) < ($1.taken, $1.id) }
        let visible = Set(shown.map(\.id))
        var inAlbums: [String: [String]] = [:], inPictures: [String: [String]] = [:]
        var s = AgentSnapshot()
        s.sharing = sharing
        for a in albums.sorted(by: { $0.id < $1.id }) where AgentText.isID(a.id) {
            let members = Set(a.members).intersection(visible)
            for m in members { inAlbums[m, default: []].append(a.id) }
            s.albums.append(AgentAlbum(id: a.id, name: AgentText.name(a.name), count: members.count))
        }
        if sharing.people {
            for p in people.sorted(by: { $0.id < $1.id }) where AgentText.isID(p.id) {
                let items = p.items.intersection(visible)
                guard !items.isEmpty else { continue }
                for i in items { inPictures[i, default: []].append(p.id) }
                s.people.append(AgentPerson(id: p.id, name: AgentText.name(p.name), photos: items.count))
            }
        }
        if sharing.people {
            let who = Set(s.people.map(\.id))
            let years = Dictionary(shown.map { ($0.id, String(AgentTime.iso($0.taken, offset: $0.offset).prefix(4))) }, uniquingKeysWith: { a, _ in a })
            for p in people where who.contains(p.id) { s.fits[p.id] = p.fit?.shown({ years[$0] }, who) }
        }
        s.items = shown.map { r in
            let labels = r.labels.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.prefix(8).map(\.key)
            var tags: [String] = []
            for k in r.kinds { let t = kinds[k] ?? k.lowercased(); if !tags.contains(t) { tags.append(t) } }
            let text = r.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return AgentItem(
                id: r.id, type: r.video ? "video" : "photo", taken: AgentTime.iso(r.taken, offset: r.offset), name: r.name, size: r.size,
                w: r.width > 0 ? r.width : nil, h: r.height > 0 ? r.height : nil, dur: r.video ? r.durationMs.map { Double($0) / 1000 } : nil,
                live: r.live ? true : nil, fav: r.favorite ? true : nil,
                cap: r.caption.flatMap { $0.isEmpty ? nil : String($0.prefix(AgentFormat.maxCaption)) },
                labels: labels.isEmpty ? nil : labels, tags: tags.isEmpty ? nil : tags,
                text: text.isEmpty ? nil : String(text.prefix(AgentFormat.maxText)),
                albums: inAlbums[r.id], people: inPictures[r.id], where: r.place, backedUp: r.backedUp, verified: r.verified,
                lat: sharing.locations ? r.latitude : nil, lon: sharing.locations ? r.longitude : nil,
                unknown: sharing.people ? unknown[r.id] : nil)
        }
        if sharing.originals {
            for r in shown { s.stored[r.id] = r.stored }
        }
        s.duplicates = AgentDuplicates.groups(shown.map { r in
            .init(id: r.id, taken: r.taken, video: r.video, sha: r.sha, pixels: r.width * r.height, bytes: r.size ?? 0, favorite: r.favorite,
                  caption: r.caption?.isEmpty == false, albums: inAlbums[r.id]?.count ?? 0, onPhone: r.place == "phone", backedUp: r.backedUp, live: r.live)
        }, similarity: similarity)
        return s
    }
}
