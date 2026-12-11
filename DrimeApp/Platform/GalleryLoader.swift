import Foundation
import Photos
import CryptoKit

/// Serializes PhotoKit gallery reads off the UI thread. A superseded refresh
/// checks cancellation while enumerating and cannot replace a newer snapshot.
actor GalleryLoader {
    func load(canReadPhotos: Bool, mappings: [LocalMapping], quarantined: Set<String>,
              records: [UUID: NormalRecord], accountId: Int64?, key: SymmetricKey) throws -> [GalleryItem] {
        try Task.checkCancellation()
        let accountMappings = mappings.filter { $0.account == accountId }
        let mapped = Set(accountMappings.flatMap { [$0.source, $0.replacement, $0.restored].compactMap { $0 } })
        let logical = Set(accountMappings.map(\.asset))
        var byId: [String: PHAsset] = [:]
        var result: [GalleryItem] = []

        if canReadPhotos {
            let assets = PhotoLibrary.assetResults()
            for index in 0..<assets.count {
                try Task.checkCancellation()
                autoreleasepool {
                    let asset = assets.object(at: index)
                    let id = asset.localIdentifier
                    guard quarantined.isEmpty ||
                          !quarantined.contains(AssetLedger.fingerprint(id, using: key)) else { return }
                    if mapped.contains(id) {
                        byId[id] = asset
                    } else if !PhotoLibrary.isProxy(asset) {
                        result.append(GalleryItem(id: id, local: asset, record: nil, mapping: nil))
                    }
                }
            }
        }

        for row in accountMappings {
            try Task.checkCancellation()
            let record = records[row.asset]
            let local = byId[row.restored ?? ""] ?? byId[row.source] ?? byId[row.replacement ?? ""]
            if local != nil || record != nil {
                result.append(GalleryItem(id: row.asset.uuidString, local: local, record: record, mapping: row))
            }
        }
        for (id, record) in records where !logical.contains(id) {
            try Task.checkCancellation()
            if !quarantined.contains(AssetLedger.fingerprint(id.uuidString, using: key)) {
                result.append(GalleryItem(id: id.uuidString, local: nil, record: record, mapping: nil))
            }
        }

        // Snapshot each date once to avoid repeated PhotoKit lookups during the sort.
        let ordered = result.map { (item: $0, date: $0.date) }.sorted {
            ($0.date, $0.item.id) > ($1.date, $1.item.id)
        }
        return ordered.map(\.item)
    }

    func albumMembership(visible: Set<String>) throws -> [String: Set<String>] {
        guard !visible.isEmpty else { return [:] }
        var membership: [String: Set<String>] = [:]
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        let albums = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .any, options: nil)
        for index in 0..<albums.count {
            try Task.checkCancellation()
            let album = albums.object(at: index)
            guard let title = album.localizedTitle else { continue }
            let assets = PHAsset.fetchAssets(in: album, options: options)
            for index in 0..<assets.count {
                try Task.checkCancellation()
                autoreleasepool {
                    let id = assets.object(at: index).localIdentifier
                    if visible.contains(id) {
                        membership[title, default: []].insert(id)
                    }
                }
            }
        }
        return membership
    }
}
