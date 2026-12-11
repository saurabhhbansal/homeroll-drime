import UIKit
import Photos

extension Asset {
    var isLocalOnly: Bool { id.hasPrefix(LocalPending.prefix) }
    var localIdentifier: String? { isLocalOnly ? String(id.dropFirst(LocalPending.prefix.count)) : nil }
}

@MainActor @Observable
final class LocalPending {
    static let shared = LocalPending()
    nonisolated static let prefix = "local:"
    enum Badge: Equatable { case waiting, uploading(Double), processing }

    var badges: [String: Badge] {
        guard let current = BackupEngine.library.backupBatch?.current else { return [:] }
        return [Self.prefix + current: .uploading(0)]
    }

    nonisolated static func image(_ lid: String, _ size: MediaClient.Size) async -> UIImage? {
        let id = prefix + lid
        guard let photo = await LocalCopy.asset(id) else { return nil }
        let px: CGSize = switch size {
        case .thumbnail: CGSize(width: 360, height: 360)
        case .preview: CGSize(width: 1440, height: 1440)
        default: PHImageManagerMaximumSize
        }
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.isNetworkAccessAllowed = false
        options.resizeMode = .fast
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(for: photo, targetSize: px, contentMode: .aspectFill,
                                                  options: options) { image, _ in
                continuation.resume(returning: image)
            }
        }
    }
}

extension Notification.Name { static let localBadgesChanged = Notification.Name("localBadgesChanged") }
