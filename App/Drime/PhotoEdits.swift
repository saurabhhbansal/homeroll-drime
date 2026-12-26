import Foundation
import Photos
import CoreImage
import UIKit

/// Edits are saved into the Photos library like Apple's editor does: the rendered image replaces what is shown,
/// the original stays underneath ("Revert to Original"), and the app's slider settings travel along as adjustment
/// data – so reopening the editor (also on another device with this app) continues from the same sliders.
enum PhotoEdits {
    static let format = "org.homeroll.edit"
    static let version = "1"
    /// With AI edits. Up to 2.1 beta 4 the app does not know them: it then takes the finished photo instead of dropping them.
    static let patchedVersion = "2"

    struct Input: @unchecked Sendable {
        let input: PHContentEditingInput
        /// Our own settings (then `url` is the unedited original); nil = unedited or edited elsewhere (then `url`
        /// is the current rendition and new edits build on it).
        let state: EditState?
        var url: URL? { input.fullSizeImageURL }
    }

    /// Our own settings inside Photos' adjustment data; nil = none, or made by another app or in a way we can't read.
    private static func state(_ d: PHAdjustmentData?, _ format: String, _ version: String) -> EditState? {
        guard let d, d.formatIdentifier == format, d.formatVersion == version || (format == Self.format && d.formatVersion == patchedVersion),
              let s = try? JSONDecoder().decode(EditState.self, from: d.data) else { return nil }
        return AIPatchStore.has(s.patches) ? s : nil
    }

    /// Only what we can really read counts as ours: otherwise Photos would hand out the unedited original and
    /// the earlier edit would silently be lost with the next save.
    private static func request(_ a: PHAsset, format: String, version: String) async -> PHContentEditingInput? {
        await PhotosAnswer<PHContentEditingInput>.to(quiet: 90) { w in
            @Sendable func ask() -> PHContentEditingInputRequestID {
                let o = PHContentEditingInputRequestOptions()
                o.isNetworkAccessAllowed = true
                o.canHandleAdjustmentData = { state($0, format, version) != nil }
                o.progressHandler = { _, _ in w.moved() }
                return a.requestContentEditingInput(with: o) { input, _ in w.give(input) }
            }
            let id = ask()
            // Photos now and then never answers the first question after a start (seen on fresh simulators: the editor stood there for
            // 90 s and then saved a copy). Asked once more, it does; whichever answer comes first counts.
            Task.detached {
                for _ in 0..<20 {
                    try? await Task.sleep(for: .seconds(1))
                    if w.silent(for: 8) { _ = ask(); return }
                }
            }
            return { a.cancelContentEditingInputRequest(id) }
        }
    }

    static func input(_ a: PHAsset) async -> Input? {
        guard let input = await request(a, format: format, version: version) else { return nil }
        return Input(input: input, state: state(input.adjustmentData, format, version))
    }

    /// Videos: "2" carries all settings (`EditState`). "1" (up to 2.0.11) only noted the cut; those videos open as they are.
    static let videoFormat = format + ".video"
    static let videoVersion = "2"
    static func videoInput(_ a: PHAsset) async -> Input? {
        guard let input = await request(a, format: videoFormat, version: videoVersion) else { return nil }
        return Input(input: input, state: state(input.adjustmentData, videoFormat, videoVersion))
    }

    /// Use the same oriented preview as the viewer, including an offline Drime preview. Only an explicit
    /// edit may fall back to requesting the full file when there is no usable preview.
    static func currentPreview(_ id: String) async -> CIImage? {
        if let image = await ImageCache.shared.load(id, .preview),
           let ci = CIImage(image: image, options: [.applyOrientationProperty: true]) { return ci }
        guard !Task.isCancelled, let file = try? await MediaSource.shared.namedOriginal(id, edited: true) else { return nil }
        defer { if file.temporary { try? FileManager.default.removeItem(at: file.url) } }
        return await preview(file.url)
    }

    /// Preview of the editing input, large enough to crop into (CIImage, orientation applied), decoded off the main actor.
    static func preview(_ url: URL, edge: CGFloat = 2880) async -> CIImage? {
        // a few hundred ms for a 48 MP photo
        await EditWork.run { () -> CIImage? in
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceShouldCacheImmediately: true,
                    kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary) else { return nil }
            return CIImage(cgImage: cg)
        }
    }

    /// Writes a still edit.
    static func save(_ a: PHAsset, _ input: Input, state: EditState, jpeg: Data) async throws {
        let output = PHContentEditingOutput(contentEditingInput: input.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: format, formatVersion: state.hasPatches ? patchedVersion : version,
                                                 data: try JSONEncoder().encode(state))
        try jpeg.write(to: output.renderedContentURL, options: .atomic)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
    }

    /// Writes a Live Photo edit: every frame of the motion gets the same look, so it stays a Live Photo.
    /// `key`: another picture for the still one (a frame of the motion, chosen as key photo).
    /// `still`: gets the still picture as Photos made it and may return a better one (HDR). If Photos doesn't take that, its own is saved.
    static func saveLive(_ a: PHAsset, _ input: Input, state: EditState, key: CIImage? = nil, still: @escaping @Sendable (Data) -> Data? = { _ in nil }, render: @escaping @Sendable (CIImage) -> CIImage) async throws {
        guard let ctx = PHLivePhotoEditingContext(livePhotoEditingInput: input.input) else { throw APIError.badURL }
        ctx.frameProcessor = { frame, _ in
            guard frame.type == .photo, let key else { return render(frame.image) }
            // as large as the photo was, filled if the motion has another shape
            let e = frame.image.extent, k = max(e.width / key.extent.width, e.height / key.extent.height)
            let large = key.transformed(by: CGAffineTransform(translationX: -key.extent.midX, y: -key.extent.midY).concatenating(CGAffineTransform(scaleX: k, y: k))
                .concatenating(CGAffineTransform(translationX: e.midX, y: e.midY)))
            return render(large.cropped(to: e))
        }
        if state.liveMuted == true { ctx.audioVolume = 0 }
        defer { withExtendedLifetime(ctx) {} }       // it renders until the callback below
        let output = PHContentEditingOutput(contentEditingInput: input.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: format, formatVersion: version,
                                                 data: try JSONEncoder().encode(state))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            ctx.saveLivePhoto(to: output, options: nil) { ok, error in
                if ok { c.resume() } else { c.resume(throwing: error ?? APIError.badURL) }
            }
        }
        let url = output.renderedContentURL
        if let made = try? Data(contentsOf: url), let better = await EditWork.run({ still(made) }), (try? better.write(to: url, options: .atomic)) != nil {
            do {
                try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
                return
            } catch {
                if declined(error) { throw error }
                try made.write(to: url, options: .atomic)
            }
        }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
    }

    /// Writes an edited video (`movie` must be a .mov file).
    static func saveVideo(_ a: PHAsset, _ input: Input, state: EditState, movie: URL) async throws {
        let output = PHContentEditingOutput(contentEditingInput: input.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: videoFormat, formatVersion: videoVersion,
                                                 data: try JSONEncoder().encode(state))
        try? FileManager.default.removeItem(at: output.renderedContentURL)
        try FileManager.default.copyItem(at: movie, to: output.renderedContentURL)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
    }

    /// "Don't Allow" in iOS' own question is an answer, not a failure.
    static func declined(_ error: Error) -> Bool { (error as? PHPhotosError)?.code == .userCancelled }

    /// The motion of a Live Photo that belongs to the picture being edited: below our own edit it is the unedited one.
    static func liveVideo(_ a: PHAsset, unedited: Bool) async -> URL? {
        let res = PHAssetResource.assetResources(for: a)
        let want: [PHAssetResourceType] = unedited ? [.adjustmentBasePairedVideo, .pairedVideo] : [.fullSizePairedVideo, .pairedVideo]
        guard let r = want.lazy.compactMap({ t in res.first { $0.type == t } }).first else { return nil }
        let f = FileManager.default.temporaryDirectory.appendingPathComponent("original-edit-live-\(UUID().uuidString).mov")
        do { try await MediaSource.write(r, to: f, network: true) } catch { return nil }
        return f
    }

    static func revert(_ a: PHAsset) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).revertAssetContentToOriginal() }
    }

    /// Edited at all (here or in Apple's Photos)?
    static func hasEdits(_ a: PHAsset) async -> Bool {
        await resources(a).contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo || $0.type == .adjustmentData }
    }

    /// The files of a photo. Never asked on the main thread: PhotoKit answers only when the library has finished what
    /// it is doing, which froze the editor for seconds while photos were being analysed.
    static func resources(_ a: PHAsset) async -> [PHAssetResource] {
        await Task.detached(priority: .userInitiated) { PHAssetResource.assetResources(for: a) }.value
    }
}
