import Foundation

// "Sync to Drime" for iCloud Shared Albums, the part without iOS: what is kept about a synced album, which photos are
// due, and which photo is which after iOS gave them new identifiers. Foundation only – tested by scripts/check-album-sync.swift.

/// One photo of a synced album: whether the owner wants it in Drime, and where it is there.
/// Stored on the iPhone and in Drime: new fields must be Optional.
struct SyncedItem: Codable, Equatable, Sendable {
    /// localIdentifier in Photos
    var lid: String
    /// Capture time (seconds since 1970)
    var taken: Double
    var video: Bool
    /// Selected in the review. false is remembered: this photo is not to be synced.
    var chosen: Bool
    /// Its name in the shared album; nil until it was read
    var name: String?
    var offset: Int?
    var ratio: Double?
    var durationMs: Int?
    /// Its copy in Drime
    var entry: Int64?
    var hash: String?
    var file: String?
    var size: Int64?
    var mime: String?
    var sha: String?
    var thumbnail: String?
    /// Motion of a Live Photo
    var liveEntry: Int64?
    var liveHash: String?

    /// Wanted and in Drime
    var synced: Bool { chosen && entry != nil }
    var entries: [Int64] { [entry, liveEntry].compactMap { $0 } }
    mutating func forgetCopy() {
        entry = nil; hash = nil; file = nil; size = nil; mime = nil; sha = nil; thumbnail = nil; liveEntry = nil; liveHash = nil
    }
}

/// An iCloud Shared Album the owner syncs to Drime, or what is left of it there after it was deleted.
struct SyncedAlbum: Codable, Equatable, Sendable {
    var version: Int?
    /// The album's ID in the app
    var id: String
    /// localIdentifier of the album in Photos
    var localID: String
    var title: String
    /// All photos were selected: new ones are synced without asking
    var everything: Bool
    var items: [SyncedItem] = []
    /// Its folder in Drime
    var folder: Int64?
    var folderHash: String?
    /// New photos the owner was told about, not decided on yet
    var told: [String]?
    /// The notes in Drime are older than this
    var changed: Bool?

    /// Exactly the file in the album's folder that holds these notes
    static let notes = "fotos-album-sync.json"
    static let currentVersion = 1
    static let maxBytes: Int64 = 8 << 20

    var kept: [SyncedItem] { items.filter(\.synced) }
    var waiting: [SyncedItem] { items.filter { $0.chosen && $0.entry == nil } }
    var leaving: [SyncedItem] { items.filter { !$0.chosen && $0.entry != nil } }
    func item(_ lid: String) -> SyncedItem? { items.first { $0.lid == lid } }
}

enum AlbumSyncRules {
    /// A photo as the shared album has it now
    struct Photo: Equatable, Sendable {
        var lid: String
        var taken: Double
        var video: Bool
        var name: String?
        var offset: Int?
        var ratio: Double?
        var durationMs: Int?
    }

    /// Every photo of the album is in Drime: "Unsync" instead of "Sync to Drime". Of an album that is gone from iCloud
    /// what was synced is all there is.
    static func complete(_ a: SyncedAlbum, present: [String]) -> Bool {
        guard !a.kept.isEmpty, a.waiting.isEmpty || present.isEmpty else { return false }
        let done = Set(a.kept.map(\.lid))
        return present.allSatisfy(done.contains)
    }

    /// Photos of the album nobody has decided on
    static func unknown(_ a: SyncedAlbum, present: [Photo]) -> [Photo] {
        let known = Set(a.items.map(\.lid))
        return present.filter { !known.contains($0.lid) }
    }

    /// The owner confirmed the review: `selected` are to be in Drime, everything else shown is not.
    static func choose(_ a: SyncedAlbum, present: [Photo], selected: Set<String>) -> SyncedAlbum {
        var out = a
        for i in out.items.indices { out.items[i].chosen = selected.contains(out.items[i].lid) }
        for p in unknown(a, present: present) { out.items.append(item(p, chosen: selected.contains(p.lid))) }
        // (a photo that is only in Drime any more says nothing about new ones)
        out.everything = !present.isEmpty ? present.allSatisfy { selected.contains($0.lid) } : a.everything
        out.told = nil; out.changed = true
        return out
    }

    /// New photos in the album: synced as well when everything is, otherwise the ones to tell the owner about (each once).
    static func arrived(_ a: SyncedAlbum, present: [Photo]) -> (album: SyncedAlbum, tell: Int) {
        let new = unknown(a, present: present)
        guard !new.isEmpty else { return (a, 0) }
        var out = a
        if a.everything {
            out.items += new.map { item($0, chosen: true) }
            out.changed = true
            return (out, 0)
        }
        let told = Set(a.told ?? []), tell = new.filter { !told.contains($0.lid) }
        // only what is still in the album, so that the list does not grow for ever
        if !tell.isEmpty { out.told = new.map(\.lid) }
        return (out, tell.count)
    }

    static func item(_ p: Photo, chosen: Bool) -> SyncedItem {
        SyncedItem(lid: p.lid, taken: p.taken, video: p.video, chosen: chosen, name: p.name, offset: p.offset, ratio: p.ratio, durationMs: p.durationMs)
    }

    /// iOS gives photos new identifiers when Shared Albums were off for a while, or on another iPhone: the same photo is
    /// known by name and capture time then. Only for items whose old identifier is gone; each photo is used once.
    static func relinked(_ a: SyncedAlbum, present: [Photo]) -> SyncedAlbum {
        let here = Set(present.map(\.lid)), new = unknown(a, present: present)
        guard !new.isEmpty else { return a }
        func key(_ name: String?, _ video: Bool) -> String? { name.flatMap { $0.isEmpty ? nil : "\($0.lowercased())|\(video)" } }
        var free: [String: [Photo]] = [:]
        for p in new { if let k = key(p.name, p.video) { free[k, default: []].append(p) } }
        var out = a
        for i in out.items.indices where !here.contains(out.items[i].lid) {
            let x = out.items[i]
            guard let k = key(x.name, x.video), let at = free[k]?.firstIndex(where: { abs($0.taken - x.taken) < 1.5 }) else { continue }
            out.items[i].lid = free[k]!.remove(at: at).lid
            out.changed = true
        }
        return out
    }

    /// The album itself got a new identifier: same title, and at least one of its photos is in it.
    static func relinked(_ a: SyncedAlbum, to id: String, localID: String, title: String, present: [Photo]) -> SyncedAlbum? {
        guard a.title == title else { return nil }
        let x = relinked(a, present: present), here = Set(present.map(\.lid))
        guard x.items.contains(where: { here.contains($0.lid) }) else { return nil }
        var out = x
        out.id = id; out.localID = localID; out.changed = true
        return out
    }

    /// A name nothing else in the folder has: Drime would take a second file of the same name for a new version of the first.
    static func available(_ name: String, taken: Set<String>) -> String {
        guard taken.contains(name.lowercased()) else { return name }
        let stem = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
        var n = 1
        while true {
            let s = "\(stem) (\(n))" + (ext.isEmpty ? "" : ".\(ext)")
            if !taken.contains(s.lowercased()) { return s }
            n += 1
        }
    }

    /// Notes from Drime. nil: not readable, or from a newer version that may mean something else by them.
    static func read(_ d: Data) -> SyncedAlbum? {
        guard Int64(d.count) <= SyncedAlbum.maxBytes, let a = try? JSONDecoder().decode(SyncedAlbum.self, from: d),
              (a.version ?? 1) <= SyncedAlbum.currentVersion else { return nil }
        return a
    }

    /// As it is after a reinstall: only what the folder really holds counts as synced.
    static func restored(_ a: SyncedAlbum, folder: Int64, hash: String, holds: Set<Int64>) -> SyncedAlbum {
        var out = a
        out.folder = folder; out.folderHash = hash
        for i in out.items.indices {
            if let e = out.items[i].entry, !holds.contains(e) { out.items[i].forgetCopy() }
            else if let l = out.items[i].liveEntry, !holds.contains(l) { out.items[i].liveEntry = nil; out.items[i].liveHash = nil }
        }
        return out
    }
}
