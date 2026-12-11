import SwiftUI
import Combine
import Photos
import UIKit

@main
struct CloudRollApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var store = LibraryStore()
    @State private var selection = Section.library
    @AppStorage("vault-timeout") private var timeout = 120.0

    private enum Section { case library, collections, backup }
    private let timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some Scene {
        WindowGroup {
            TabView(selection: $selection) {
                Tab("Library", systemImage: "photo.on.rectangle", value: .library) {
                    LibraryScreen(store: store)
                }
                Tab("Collections", systemImage: "rectangle.stack", value: .collections) {
                    CollectionsScreen(store: store)
                }
                Tab("Backup", systemImage: "externaldrive.badge.icloud", value: .backup) {
                    BackupScreen(store: store)
                }
            }
            .tint(.teal)
            .task {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--synthetic-empty-library") { return }
                if ProcessInfo.processInfo.arguments.contains("--synthetic-photo-library") {
                    let color = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).image { context in
                        UIColor.systemTeal.setFill()
                        context.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
                    }
                    store.items = [GalleryItem(id: "synthetic-photo", local: nil, record: nil, mapping: nil, fixture: color)]
                    return
                }
                #endif
                store.start()
            }
            #if DEBUG && targetEnvironment(simulator)
            .task(id: store.authorization) {
                guard ProcessInfo.processInfo.arguments.contains("--seed-permission-test-photo"),
                      store.authorization == .authorized else { return }
                await seedPermissionTestPhoto()
            }
            #endif
            .onReceive(timer) { _ in store.checkTimeout(seconds: timeout) }
            .onChange(of: phase) { _, state in
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains(where: { $0.hasPrefix("--synthetic-") }) { return }
                #endif
                if state == .background { store.foregroundChanged(false) }
                if state == .active { store.foregroundChanged(true) }
            }
            .overlay {
                if phase == .background || (phase == .inactive && (store.unlocked || store.vaultSetupCode != nil)) {
                    Rectangle()
                        .fill(.background)
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                }
            }
            .alert("Remove the full-size original?", isPresented: Binding(
                get: { store.proxy != nil },
                set: { if !$0 { store.proxy = nil } }
            ), presenting: store.proxy) { proxy in
                Button("Keep Both", role: .cancel) { store.proxy = nil }
                Button("Request Removal", role: .destructive) { store.removeOriginal(proxy) }
            } message: { proxy in
                Text("The optimized copy can save approximately \(proxy.savings.formatted(.byteCount(style: .file))). CloudRoll verifies the archive and replacement again before asking Photos to remove the original. iCloud Photos may sync this removal across devices. Recently Deleted can retain it for up to 30 days.")
            }
            .sheet(item: $store.share, onDismiss: { store.dismissShare() }) { files in
                ActivitySheet(urls: files.files) {
                    try? FileManager.default.removeItem(at: files.directory)
                }
            }
        }
    }
    #if DEBUG && targetEnvironment(simulator)
    private func seedPermissionTestPhoto() async {
        let defaults = UserDefaults.standard
        let key = "simulator-permission-test-fixture"
        if let id = defaults.string(forKey: key), PhotoLibrary.asset(id) != nil { return }
        let sample = UIGraphicsImageRenderer(size: CGSize(width: 128, height: 96)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 128, height: 96))
        }
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let request = PHAssetChangeRequest.creationRequestForAsset(from: sample)
                if let id = request.placeholderForCreatedAsset?.localIdentifier {
                    defaults.set(id, forKey: key)
                }
            }
            store.refreshLibrary()
        } catch {
            store.status = "Could not insert the simulator Photos fixture."
        }
    }
    #endif

}

private struct ActivitySheet: UIViewControllerRepresentable {
    let urls: [URL]
    let completed: () -> Void

    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: urls, applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in completed() }
        return controller
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
