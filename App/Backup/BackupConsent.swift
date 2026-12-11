import Photos
import SwiftUI

/// Asked once instead of uploading unasked: connect Drime with a token, then back up (or not now).
struct BackupConsentView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var count: Int?
    @State private var connected = DrimeAPI.shared.isConnected

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(systemName: "arrow.triangle.2.circlepath.icloud").font(.system(size: 52)).foregroundStyle(.tint)
                    .padding(.top, 24)
                Text(String(localized: "Back up your photos to Drime?")).font(.title2.bold()).multilineTextAlignment(.center)
                VStack(spacing: 8) {
                    Text(String(localized: "Originals go to your Drime, one folder per album:")).foregroundStyle(.secondary)
                    Text(verbatim: "\(BackupEngine.cameraUploads) / \(DrimeLayout.defaultDeviceName) / \(String(localized: "Album"))").font(.headline)
                    if let count { Text(String(localized: "\(count.formatted()) photos and videos on this iPhone")).font(.subheadline).foregroundStyle(.secondary) }
                    Text(String(localized: "Photos Drime’s app already uploaded are recognised and not uploaded again."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                if !connected {
                    DrimeConnectForm { connected = true }
                } else if let a = DrimeAccountStore.account {
                    Label(a.email, systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                }
                Text(String(localized: "Nothing is deleted from this iPhone. You can change this any time in Backup."))
                    .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button { BackupEngine.shared.consent(true); dismiss() } label: {
                    Text(String(localized: "Back Up to Drime")).font(.headline).frame(maxWidth: .infinity, minHeight: 50)
                }
                .buttonStyle(.glassProminent)
                .disabled(!connected)
                Button(String(localized: "Not now")) { BackupEngine.shared.consent(false); dismiss() }
                    .padding(.bottom, 8)
            }
            .padding(.horizontal, 28)
        }
        .interactiveDismissDisabled()
        .presentationDetents([.large])
        .task {
            let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if s == .notDetermined { _ = await PHPhotoLibrary.requestAuthorization(for: .readWrite); PhotoIndex.shared.rebuild() }
            let now = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if now == .authorized || now == .limited { count = PHAsset.fetchAssets(with: PhotoIndex.fetchOptions(hidden: true)).count }
        }
    }
}
