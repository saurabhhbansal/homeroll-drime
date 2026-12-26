import Foundation
import Photos

/// Exact copies among the photos and videos in Photos, and merging them into one (rules: `DuplicateRules`).
/// Items that are only in Drime are not looked at: the library shows the same file there only once anyway.
@MainActor
enum Duplicates {
    struct Group: Sendable {
        var keep: String
        /// What goes to Recently Deleted when the group is merged
        var go: [String]
    }

    enum Failure: LocalizedError {
        case changed, unread
        var errorDescription: String? {
            switch self {
            case .changed: String(localized: "These items are no longer the same. Nothing was removed.")
            case .unread: String(localized: "Couldn’t compare these items. Nothing was removed.")
            }
        }
    }

    /// Item and version of its pixels → SHA-256 of its original, for photos the backup has not read yet
    private static var read: [String: String] = [:]

    static func find() async -> [Group] {
        #if DEBUG && targetEnvironment(simulator)
        await DuplicateSample.add()
        #endif
        let index = PhotoIndex.shared
        let items = index.items, records = Ledger.shared.records
        let suspects = await Task.detached(priority: .userInitiated) {
            DuplicateRules.suspects(items.values.compactMap { it in
                guard let lid = it.localID, !it.asset.isHidden else { return nil }
                return .init(id: it.asset.id, video: it.asset.isVideo, width: it.width, height: it.height, durationMs: it.asset.durationMs,
                             taken: it.taken, sha: known(records[lid]))
            })
        }.value
        let files = await content(suspects.flatMap { $0 }.compactMap { items[$0]?.localID })
        // the same number of files of the same sizes, then the same content
        var same: [String: [String]] = [:]
        for group in suspects {
            let bySize = Dictionary(grouping: group.filter { items[$0]?.localID.flatMap { files[$0] } != nil }) { sizes(files[items[$0]!.localID!]!) }
            for (size, ids) in bySize where ids.count > 1 {
                for id in ids {
                    guard !Task.isCancelled else { return [] }
                    guard let it = items[id], let lid = it.localID, let main = files[lid]?.first(where: { $0.type == .photo || $0.type == .video }) else { continue }
                    let key = "\(id) \(it.token)"
                    var sha = known(records[lid]) ?? read[key]
                    // (not loaded from iCloud only to look for copies)
                    if sha == nil { sha = try? await FreeUp.localHash(main, network: false); read[key] = sha }
                    if let sha { same["\(it.asset.isVideo) \(it.width) \(it.height) \(size) \(sha)", default: []].append(id) }
                }
            }
        }
        let groups = same.values.filter { $0.count > 1 }.compactMap { ids in
            DuplicateRules.choose(ids.compactMap { items[$0].map(copy) }).map { Group(keep: $0.keep, go: $0.go) }
        }
        Log.note("duplicates: \(suspects.count) looked into, \(groups.count) found")
        return groups.sorted { (items[$0.keep]!.taken, $0.keep) > (items[$1.keep]!.taken, $1.keep) }
    }

    /// One item stays, with the albums, the caption, the favorite and the place of the others; those go to Recently Deleted (iOS asks).
    /// Every file is read again before: only what is the same to the last byte goes.
    static func merge(_ keep: String, _ others: [String]) async throws {
        let index = PhotoIndex.shared
        let go = others.filter { $0 != keep }
        guard !go.isEmpty else { return }
        let items = ([keep] + go).compactMap { index.item($0) }
        guard items.count == go.count + 1, items.allSatisfy({ $0.isLocal && !$0.asset.isHidden }) else { throw Failure.changed }
        // (versions in Drime that only a removed copy has would go with it)
        let versions = items.map { copy($0).versions }
        guard versions.dropFirst().allSatisfy({ $0.isSubset(of: versions[0]) }) else { throw Failure.changed }
        let lids = items.compactMap(\.localID), files = await content(lids)
        var wanted: [String]?
        for lid in lids {
            guard let list = files[lid] else { throw Failure.changed }
            var prints: [String] = []
            for f in list {
                guard let sha = try? await FreeUp.localHash(f) else { throw Failure.unread }
                prints.append("\(f.type.rawValue) \(sha)")
            }
            prints.sort()
            guard wanted == nil || wanted == prints else { throw Failure.changed }
            wanted = prints
        }
        // Added first: should the app end now, nothing is lost
        let there = Set(Albums.list(containing: keep).map(\.id))
        var added = there
        for id in go {
            for a in Albums.list(containing: id) where added.insert(a.id).inserted && a.collection.canPerform(.addContent) {
                try await Albums.add([keep], to: a)
            }
        }
        var fields: [String: Any] = [:]
        if !items[0].asset.isFavorite, items.contains(where: \.asset.isFavorite) { fields["isFavorite"] = true }
        let captions = items.map { Ledger.shared.extra($0.asset.id).caption }
        if let c = DuplicateRules.caption(captions[0], Array(captions.dropFirst())), c != captions[0] { fields["description"] = c }
        if items[0].latitude == nil, let p = items.first(where: { $0.latitude != nil && $0.longitude != nil }) {
            fields["latitude"] = p.latitude; fields["longitude"] = p.longitude
        }
        if !fields.isEmpty { try await Actions.update([keep], fields) }
        try await Actions.delete(go)
        #if DEBUG && targetEnvironment(simulator)
        DuplicateSample.check(items[0].localID!, gone: Array(lids.dropFirst()))
        #endif
    }

    /// SHA-256 of the original from its backup (not of another form of it)
    nonisolated private static func known(_ r: BackupRecord?) -> String? { r?.alternateOnly == true ? nil : r?.sha256 }

    private static func copy(_ it: CatalogItem) -> DuplicateRules.Copy {
        var c = DuplicateRules.Copy(id: it.asset.id, taken: it.taken)
        c.favorite = it.asset.isFavorite
        c.caption = Ledger.shared.extra(it.asset.id).caption?.isEmpty == false
        c.albums = Albums.count(containing: it)
        if let r = it.localID.flatMap({ Ledger.shared.record(local: $0) }) {
            c.backedUp = r.alternateOnly != true
            c.versions = Set((r.alternates ?? []) + [r.editedEntryID].compactMap { $0 } + (r.alternateOnly == true ? [r.entryID] : []))
        }
        return c
    }

    /// The files of these items that must be the same. Left out: what Photos edited without storing a result to compare
    /// (Photos writes the description of an edit anew for every item).
    private static func content(_ lids: [String]) async -> [String: [PHAssetResource]] {
        guard !lids.isEmpty else { return [:] }
        return await Task.detached(priority: .userInitiated) {
            var out: [String: [PHAssetResource]] = [:]
            PHAsset.fetchAssets(withLocalIdentifiers: lids, options: PhotoIndex.fetchOptions(hidden: false)).enumerateObjects { a, _, _ in
                autoreleasepool {
                    let all = PHAssetResource.assetResources(for: a), content = all.filter { $0.type != .adjustmentData }
                    let results: Set<PHAssetResourceType> = [.fullSizePhoto, .fullSizeVideo, .fullSizePairedVideo]
                    guard !content.isEmpty, content.count == all.count || content.contains(where: { results.contains($0.type) }) else { return }
                    out[a.localIdentifier] = content
                }
            }
            return out
        }.value
    }
    private static func sizes(_ files: [PHAssetResource]) -> String {
        files.map { "\($0.type.rawValue):\($0.bytes ?? -1)" }.sorted().joined(separator: " ")
    }
}
