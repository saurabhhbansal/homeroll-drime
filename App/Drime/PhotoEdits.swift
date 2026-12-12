import Foundation
import Photos
import CoreImage
import UIKit

/// Edits are saved into the Photos library like Apple's editor does: the rendered image replaces what is shown,
/// the original stays underneath ("Revert to Original"), and HomeRoll's slider settings travel along as adjustment
/// data – so reopening the editor (also on another device with this app) continues from the same sliders.
enum PhotoEdits {
    static let format = "org.homeroll.edit"
    static let version = "1"

    struct Input: @unchecked Sendable {
        let input: PHContentEditingInput
        /// Our own settings (then `url` is the unedited original); nil = unedited or edited elsewhere (then `url`
        /// is the current rendition and new edits build on it).
        let state: EditState?
        var url: URL? { input.fullSizeImageURL }
    }

    static func input(_ a: PHAsset) async -> Input? {
        let o = PHContentEditingInputRequestOptions()
        o.isNetworkAccessAllowed = true
        o.canHandleAdjustmentData = { $0.formatIdentifier == format && $0.formatVersion == version }
        let input: PHContentEditingInput? = await withCheckedContinuation { c in
            a.requestContentEditingInput(with: o) { input, _ in c.resume(returning: input) }
        }
        guard let input else { return nil }
        var state: EditState?
        if let adj = input.adjustmentData, adj.formatIdentifier == format {
            state = try? JSONDecoder().decode(EditState.self, from: adj.data)
        }
        return Input(input: input, state: state)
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

    /// Screen-size preview of the editing input (CIImage, orientation applied), decoded off the main actor.
    static func preview(_ url: URL, edge: CGFloat = 1440) async -> CIImage? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge] as CFDictionary) else { return nil }
        return CIImage(cgImage: cg)
    }

    /// Writes a still edit.
    static func save(_ a: PHAsset, _ input: Input, state: EditState, jpeg: Data) async throws {
        let output = PHContentEditingOutput(contentEditingInput: input.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: format, formatVersion: version,
                                                 data: try JSONEncoder().encode(state))
        try jpeg.write(to: output.renderedContentURL, options: .atomic)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
    }

    /// Writes a Live Photo edit: every frame of the motion gets the same look, so it stays a Live Photo.
    static func saveLive(_ a: PHAsset, _ input: Input, state: EditState, render: @escaping @Sendable (CIImage) -> CIImage) async throws {
        guard let ctx = PHLivePhotoEditingContext(livePhotoEditingInput: input.input) else { throw APIError.badURL }
        ctx.frameProcessor = { frame, _ in render(frame.image) }
        let output = PHContentEditingOutput(contentEditingInput: input.input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: format, formatVersion: version,
                                                 data: try JSONEncoder().encode(state))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            ctx.saveLivePhoto(to: output, options: nil) { ok, error in
                if ok { c.resume() } else { c.resume(throwing: error ?? APIError.badURL) }
            }
        }
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
    }

    /// Writes a trimmed/re-timed video (`movie` must be a .mov file).
    static func saveVideo(_ a: PHAsset, movie: URL, note: [String: String]) async throws {
        let o = PHContentEditingInputRequestOptions()
        o.isNetworkAccessAllowed = true
        o.canHandleAdjustmentData = { _ in false }
        let input: PHContentEditingInput? = await withCheckedContinuation { c in
            a.requestContentEditingInput(with: o) { input, _ in c.resume(returning: input) }
        }
        guard let input else { throw APIError.badURL }
        let output = PHContentEditingOutput(contentEditingInput: input)
        output.adjustmentData = PHAdjustmentData(formatIdentifier: format + ".video", formatVersion: version,
                                                 data: try JSONEncoder().encode(note))
        try? FileManager.default.removeItem(at: output.renderedContentURL)
        try FileManager.default.copyItem(at: movie, to: output.renderedContentURL)
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).contentEditingOutput = output }
    }

    static func revert(_ a: PHAsset) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest(for: a).revertAssetContentToOriginal() }
    }

    /// Edited at all (here or in Apple's Photos)?
    static func hasEdits(_ a: PHAsset) -> Bool {
        PHAssetResource.assetResources(for: a).contains { $0.type == .fullSizePhoto || $0.type == .fullSizeVideo || $0.type == .adjustmentData }
    }
}
