import Photos
import AVFoundation
import UIKit

/// Liegt ein Server-Objekt auch auf diesem iPhone (Fotos-Mediathek), nimmt HomeRoll von dort Video und Vorschau –
/// wie die Immich-App und Apple: sofort da, auch wenn der Server Vorschau oder Umwandlung nicht hinbekommt
/// (GitHub-Issue #1). Nur mit schon erteiltem Fotozugriff (fürs Backup); fragt nie selbst danach und lädt nichts
/// aus iCloud nach (nur, was wirklich auf dem iPhone liegt).
enum LocalCopy {
    /// Für die Video-Diagnose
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

    /// Passendes iPhone-Objekt: zuerst aus dem eigenen Backup (genau), sonst über Aufnahmezeit, Dateiname und Länge
    /// (Uploads aus der Immich-App – deren Kennung liefert der Server seit v3 nicht mehr aus).
    static func asset(_ id: String) async -> PHAsset? {
        guard allowed else { return nil }
        return await HomeRollCatalog.shared.localAsset(id)
    }

    /// Video vom iPhone (Original wie auf dem Server – Zeitlupe verlangsamt die Einzelansicht selbst).
    static func video(_ id: String) async -> AVURLAsset? {
        guard let a = await asset(id), a.mediaType == .video else { return nil }
        let o = PHVideoRequestOptions()
        o.version = .original
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = false
        // Original = Datei (AVURLAsset); AVAsset selbst ist nicht Sendable
        final class Box: @unchecked Sendable { let av: AVURLAsset?; init(_ av: AVAsset?) { self.av = av as? AVURLAsset } }
        let box: Box = await withCheckedContinuation { c in
            PHImageManager.default().requestAVAsset(forVideo: a, options: o) { av, _, _ in c.resume(returning: Box(av)) }
        }
        return box.av
    }

    /// Vorschaubild vom iPhone (Kantenlänge in Pixeln).
    static func image(_ id: String, edge: CGFloat) async -> UIImage? {
        guard let a = await asset(id) else { return nil }
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.resizeMode = .fast
        o.isNetworkAccessAllowed = false
        return await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: a, targetSize: CGSize(width: edge, height: edge),
                                                  contentMode: .aspectFill, options: o) { img, _ in c.resume(returning: img) }
        }
    }

    static func reset() {}
}
