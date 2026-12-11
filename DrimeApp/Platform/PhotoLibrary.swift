import Foundation
import Photos
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import CoreLocation

enum PhotoLibrary {
    static func asset(_ id: String) -> PHAsset? {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        return PHAsset.fetchAssets(withLocalIdentifiers: [id], options: options).firstObject
    }

    static func assetResults() -> PHFetchResult<PHAsset> {
        let options = PHFetchOptions()
        options.includeHiddenAssets = false
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
        return PHAsset.fetchAssets(with: options)
    }

    static func assets() -> [PHAsset] {
        var assets: [PHAsset] = []
        assetResults().enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    static func isProxy(_ asset: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: asset).contains {
            $0.originalFilename.hasPrefix("CloudRollProxy-v1-")
        }
    }

    static func info(_ asset: PHAsset) -> AssetInfo {
        let result = PHAssetCollection.fetchAssetCollectionsContaining(asset, with: .album, options: nil)
        var albums: [AlbumInfo] = []
        result.enumerateObjects { album, _, _ in
            if let title = album.localizedTitle { albums.append(AlbumInfo(id: album.localIdentifier, title: title)) }
        }
        return AssetInfo(creation: asset.creationDate, modification: asset.modificationDate,
                         latitude: asset.location?.coordinate.latitude, longitude: asset.location?.coordinate.longitude,
                         favorite: asset.isFavorite, mediaType: asset.mediaType.rawValue,
                         subtypes: asset.mediaSubtypes.rawValue, duration: asset.duration,
                         width: asset.pixelWidth, height: asset.pixelHeight, albums: albums.sorted { $0.id < $1.id })
    }

    static func descriptor(_ resource: PHAssetResource) -> MediaResource {
        MediaResource(filename: resource.originalFilename, uti: resource.uniformTypeIdentifier,
                      type: resource.type.rawValue)
    }

    static func originals(_ asset: PHAsset, in directory: URL, network: Bool) async throws -> [StagedResource] {
        var result: [StagedResource] = []
        for resource in PHAssetResource.assetResources(for: asset) {
            let file = directory.appendingPathComponent(UUID().uuidString)
            try Staging.write(Data(), to: file)
            let handle = try FileHandle(forWritingTo: file)
            let reader = ResourceRead<FileDigest>()
            let digest = try await reader.run(resource, network: network, append: { try handle.write(contentsOf: $0) }) {
                try handle.close()
                return try FileDigest.read(file)
            }
            result.append(StagedResource(descriptor: descriptor(resource), file: file, digest: digest))
        }
        guard !result.isEmpty else { throw RollError.missing }
        return result
    }

    static func encrypt(_ resource: PHAssetResource, to file: URL, master: SymmetricKey,
                        id: UUID, network: Bool) async throws -> FileDigest {
        let writer = try VaultCrypto.Writer(master: master, id: id, domain: .resource, file: file)
        return try await ResourceRead<FileDigest>().run(resource, network: network, append: writer.append,
                                                        finish: writer.finish)
    }

    static func basicStill(_ asset: PHAsset, resources: [PHAssetResource]) -> Bool {
        guard asset.mediaType == .image, asset.mediaSubtypes.isEmpty, !asset.representsBurst,
              asset.burstIdentifier == nil, resources.count == 1, let first = resources.first,
              first.type == .photo, let type = UTType(first.uniformTypeIdentifier),
              [.jpeg, .heic].contains(type) else { return false }
        return true
    }

    static func makeProxy(_ source: URL, to output: URL, edge: Int, quality: Double) throws {
        guard let image = CGImageSourceCreateWithURL(source as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(image) == 1, CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeDepth) == nil,
              CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeDisparity) == nil,
              CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypeHDRGainMap) == nil,
              CGImageSourceCopyAuxiliaryDataInfoAtIndex(image, 0, kCGImageAuxiliaryDataTypePortraitEffectsMatte) == nil,
              let original = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? [CFString: Any],
              let bitmap = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
              ] as CFDictionary),
              bitmap.bitsPerComponent <= 8,
              let writer = CGImageDestinationCreateWithURL(output as CFURL, UTType.heic.identifier as CFString, 1, nil)
        else { throw RollError.unsupported }
        var metadata: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality,
                                         kCGImagePropertyOrientation: 1]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyIPTCDictionary,
                    kCGImagePropertyTIFFDictionary, kCGImagePropertyGPSDictionary] {
            metadata[key] = original[key]
        }
        if var exif = metadata[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            exif[kCGImagePropertyExifPixelXDimension] = bitmap.width
            exif[kCGImagePropertyExifPixelYDimension] = bitmap.height
            metadata[kCGImagePropertyExifDictionary] = exif
        }
        if var tiff = metadata[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            metadata[kCGImagePropertyTIFFDictionary] = tiff
        }
        CGImageDestinationAddImage(writer, bitmap, metadata as CFDictionary)
        guard CGImageDestinationFinalize(writer),
              let check = CGImageSourceCreateWithURL(output as CFURL, nil),
              let rendered = CGImageSourceCreateImageAtIndex(check, 0, nil),
              rendered.width == bitmap.width, rendered.height == bitmap.height else { throw RollError.integrity }
    }

    static func importResources(_ files: [StagedResource], info: AssetInfo,
                                recreateAlbums: Bool = false) async throws -> String {
        let collectionIds = info.albums.map(\.id)
        let albums = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: collectionIds, options: nil)
        var existingIDs = Set<String>()
        albums.enumerateObjects { album, _, _ in _ = existingIDs.insert(album.localIdentifier) }
        let missing = recreateAlbums ? Set(info.albums.filter { !existingIDs.contains($0.id) }.map(\.title)) : []
        let resources = try files.map { resource in
            guard let type = PHAssetResourceType(rawValue: resource.descriptor.type) else { throw RollError.unsupported }
            return (type, resource)
        }
        guard !resources.isEmpty,
              PHAssetCreationRequest.supportsAssetResourceTypes(resources.map { NSNumber(value: $0.0.rawValue) }) else {
            throw RollError.unsupported
        }
        let output = IdentifierBox()
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetCreationRequest.forAsset()
            for (type, resource) in resources {
                let options = PHAssetResourceCreationOptions()
                options.uniformTypeIdentifier = resource.descriptor.uti
                options.originalFilename = resource.descriptor.filename
                request.addResource(with: type, fileURL: resource.file, options: options)
            }
            request.creationDate = info.creation
            request.isFavorite = info.favorite
            if let latitude = info.latitude, let longitude = info.longitude {
                request.location = CLLocation(latitude: latitude, longitude: longitude)
            }
            guard let placeholder = request.placeholderForCreatedAsset else { return }
            output.set(placeholder.localIdentifier)
            albums.enumerateObjects { album, _, _ in
                guard album.canPerform(.addContent) else { return }
                PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
            }
            for title in missing {
                let options = PHFetchOptions()
                options.predicate = NSPredicate(format: "title == %@", title)
                let candidates = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular,
                                                                           options: options)
                if candidates.count == 1, let album = candidates.firstObject, album.canPerform(.addContent) {
                    PHAssetCollectionChangeRequest(for: album)?.addAssets([placeholder] as NSArray)
                } else if candidates.count == 0 {
                    PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                        .addAssets([placeholder] as NSArray)
                }
            }
        }
        guard let id = output.get(), asset(id) != nil else { throw RollError.integrity }
        return id
    }

    static func approvedRemoval(id: String, expected: AssetInfo) async throws {
        try await approvedRemoval(expected: [id: expected])
    }

    static func approvedRemoval(expected: [String: AssetInfo]) async throws {
        try Task.checkCancellation()
        guard !expected.isEmpty else { throw RollError.missing }
        let requested = IdentifierBox()
        try await PHPhotoLibrary.shared().performChanges {
            guard PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized else { return }
            let assets = expected.compactMap { id, version -> PHAsset? in
                guard let current = asset(id), info(current) == version else { return nil }
                return current
            }
            guard assets.count == expected.count else { return }
            requested.set("approved")
            PHAssetChangeRequest.deleteAssets(assets as NSArray)
        }
        guard requested.get() != nil else { throw RollError.changed }
        guard expected.keys.allSatisfy({ asset($0) == nil }) else { throw RollError.integrity }
    }
}

private final class IdentifierBox: @unchecked Sendable {
    private let lock = NSLock()
    private var id: String?
    func set(_ id: String) { lock.withLock { self.id = id } }
    func get() -> String? { lock.withLock { id } }
}

/// Owns the request and continuation, including cancellation before PhotoKit supplies the request ID.
private final class ResourceRead<Result: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var outcome: Swift.Result<Result, any Error>?
    private var continuation: CheckedContinuation<Result, any Error>?
    private var id: PHAssetResourceDataRequestID?

    func run(_ resource: PHAssetResource, network: Bool, append: @escaping (Data) throws -> Void,
             finish: @escaping () throws -> Result) async throws -> Result {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let completed = lock.withLock {
                    if outcome == nil { self.continuation = continuation }
                    return outcome
                }
                if let completed { continuation.resume(with: completed); return }
                let options = PHAssetResourceRequestOptions()
                options.isNetworkAccessAllowed = network
                let request = PHAssetResourceManager.default().requestData(for: resource, options: options) { bytes in
                    do {
                        try self.lock.withLock {
                            if self.outcome == nil { try append(bytes) }
                        }
                    } catch { self.complete(.failure(error), cancel: true) }
                } completionHandler: { error in
                    if let error { self.complete(.failure(error), cancel: false); return }
                    let result: Swift.Result<Result, any Error>? = self.lock.withLock {
                        if self.outcome != nil { return nil }
                        return Swift.Result(catching: finish)
                    }
                    if let result { self.complete(result, cancel: false) }
                }
                let cancel = lock.withLock {
                    id = request
                    if case .failure? = outcome { return true }
                    return false
                }
                if cancel { PHAssetResourceManager.default().cancelDataRequest(request) }
            }
        } onCancel: { self.complete(.failure(CancellationError()), cancel: true) }
    }

    private func complete(_ result: Swift.Result<Result, any Error>, cancel: Bool) {
        let pending = lock.withLock {
            guard outcome == nil else { return (nil as CheckedContinuation<Result, any Error>?, nil as PHAssetResourceDataRequestID?) }
            outcome = result
            let pending = continuation
            continuation = nil
            return (pending, id)
        }
        pending.0?.resume(with: result)
        if cancel, let request = pending.1 { PHAssetResourceManager.default().cancelDataRequest(request) }
    }
}
