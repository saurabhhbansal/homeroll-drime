import Photos
import AVFoundation
import UIKit

/// The item's copy on this iPhone (Photos library), if it has one – videos and pictures play from there instantly.
/// Items only in Drime (freed or from another phone) have none and stream from Drime.
enum LocalCopy {
    /// For the video diagnostics
    static var accessText: String {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized: "full"; case .limited: "limited"; case .denied: "denied"; case .restricted: "restricted"
        case .notDetermined: "not asked"; @unknown default: "unknown"
        }
    }
    static var allowed: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .authorized || s == .limited
    }

    static func asset(_ id: String) async -> PHAsset? {
        guard allowed else { return nil }
        return MediaSource.shared.phAsset(id)
    }

    /// Video with its current edits (trim) from Photos, else streamed from Drime.
    static func video(_ id: String) async -> AVURLAsset? {
        await MediaSource.shared.avAsset(id)
    }

    static func image(_ id: String, edge: CGFloat) async -> UIImage? {
        await MediaSource.shared.image(id, edge <= 400 ? .thumbnail : .preview)
    }

    static func reset() {}
}
