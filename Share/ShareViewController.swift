import UIKit
import SwiftUI
import UniformTypeIdentifiers
import Photos

/// „Fotos“ im Teilen-Menü anderer Apps (WhatsApp, Safari, Dateien …): Bilder und Videos direkt auf den eigenen
/// Server sichern – wie „In Fotos sichern“, nur ohne iCloud. Server und Token kommen aus der App (App-Gruppe).
final class ShareViewController: UIViewController {
    private let model = ShareModel()

    override func viewDidLoad() {
        super.viewDidLoad()
        // gleiches Erscheinungsbild wie die App (Einstellungen → Erscheinungsbild); „Automatisch“ = wie das iPhone
        overrideUserInterfaceStyle = switch AppGroup.loadTheme() { case "light": .light; case "dark": .dark; default: .unspecified }
        let host = UIHostingController(rootView: ShareView(model: model) { [weak self] in
            self?.extensionContext?.completeRequest(returningItems: nil)
        })
        addChild(host); host.view.frame = view.bounds; host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(host.view); host.didMove(toParent: self)
        model.providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
            .filter { $0.hasItemConformingToTypeIdentifier(UTType.image.identifier) || $0.hasItemConformingToTypeIdentifier(UTType.movie.identifier) }
    }
}

@MainActor @Observable
final class ShareModel {
    var providers: [NSItemProvider] = []
    var done = 0
    var duplicates = 0
    var failed = 0
    var running = false
    var finished = false
    var error: String?
    let access = AppGroup.loadAccess()

    func upload() async {
        guard let access = AppGroup.loadAccess() else { error = String(localized: "Bitte zuerst die Fotos-App öffnen und anmelden."); return }
        running = true
        let up = Uploader(access: access)
        for p in providers {
            guard let (file, name, type) = await Self.file(from: p) else { failed += 1; continue }
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            switch await up.upload(file, name: name, type: type) {
            case .created: done += 1
            case .failed: failed += 1
            }
        }
        running = false; finished = true
    }

    /// Datei aus der fremden App holen (Video vor Bild, damit Live-/Bewegtbilder als Video ankommen).
    private static func file(from p: NSItemProvider) async -> (URL, String, UTType)? {
        let type = p.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ? UTType.movie : UTType.image
        let preferred = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: type) == true } ?? type.identifier
        return await withCheckedContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: preferred) { url, _ in
                guard let url else {
                    p.loadDataRepresentation(forTypeIdentifier: preferred) { data, _ in
                        guard let data else { cont.resume(returning: nil); return }
                        let name = "Shared.\(UTType(preferred)?.preferredFilenameExtension ?? "bin")"
                        cont.resume(returning: stage(name: name, type: UTType(preferred) ?? type) {
                            try Staging.write(data, to: $0)
                        })
                    }
                    return
                }
                cont.resume(returning: stage(name: safeFilename(url.lastPathComponent), type: UTType(preferred) ?? type) {
                    try FileManager.default.copyItem(at: url, to: $0)
                    try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: $0.path)
                })
            }
        }
    }

    private nonisolated static func stage(name: String, type: UTType,
                                          write: (URL) throws -> Void) -> (URL, String, UTType)? {
        guard let dir = try? Staging.directory(in: FileManager.default.temporaryDirectory) else { return nil }
        let file = dir.appendingPathComponent(name)
        do {
            try write(file)
            return (file, name, type)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
    }
}

struct Uploader {
    enum Result { case created, failed }
    let access: AppGroup.Access

    func upload(_ file: URL, name: String, type: UTType) async -> Result {
        let provider = DrimeProvider(token: access.token, cellular: access.cellular)
        do {
            let root = try await provider.folder(named: access.root, in: nil)
            let originals = try await provider.folder(named: "Originals", in: root)
            let archive = NormalArchive(cloud: provider, root: originals)
            let video = type.conforms(to: .movie)
            let resourceType: PHAssetResourceType = video ? .video : .photo
            let mediaType: PHAssetMediaType = video ? .video : .image
            let descriptor = MediaResource(filename: name, uti: type.identifier, type: resourceType.rawValue)
            let resource = StagedResource(descriptor: descriptor, file: file, digest: try FileDigest.read(file))
            let info = AssetInfo(creation: nil, modification: nil, latitude: nil, longitude: nil,
                                 favorite: false, mediaType: mediaType.rawValue, subtypes: 0,
                                 duration: 0, width: 0, height: 0, albums: [])
            _ = try await archive.commit(asset: UUID(), revision: UUID(), recorded: Date(), info: info,
                                         staged: [resource], work: file.deletingLastPathComponent())
            return .created
        } catch { return .failed }
    }
}

struct ShareView: View {
    let model: ShareModel
    let close: () -> Void
    var body: some View {
        NavigationStack {
            VStack(spacing: 18) {
                Image(systemName: model.finished ? "checkmark.circle.fill" : "photo.badge.arrow.down")
                    .font(.system(size: 54)).foregroundStyle(model.finished ? .green : .blue).padding(.top, 30)
                Text(title).font(.title3.bold()).multilineTextAlignment(.center)
                if model.running {
                    ProgressView(value: Double(model.done + model.duplicates + model.failed), total: Double(max(1, model.providers.count)))
                        .padding(.horizontal, 40)
                }
                if let e = model.error { Text(e).foregroundStyle(.orange).multilineTextAlignment(.center) }
                Spacer()
                if model.finished {
                    Button(String(localized: "Fertig"), action: close).buttonStyle(.borderedProminent).controlSize(.large)
                } else {
                    Button { Task { await model.upload() } } label: {
                        Label(String(localized: "Auf deinem Server sichern"), systemImage: "arrow.up.circle.fill").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(model.running || model.providers.isEmpty || model.access == nil)
                }
            }
            .padding(24)
            .navigationTitle(String(localized: "Fotos")).navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(String(localized: "Abbrechen"), action: close).disabled(model.running) } }
        }
        .onAppear { if model.access == nil { model.error = String(localized: "Bitte zuerst die Fotos-App öffnen und anmelden.") } }
    }
    private var title: String {
        let n = model.providers.count
        if model.finished {
            var parts = [String(localized: "\(model.done) gesichert")]
            if model.duplicates > 0 { parts.append(String(localized: "\(model.duplicates) waren schon da")) }
            if model.failed > 0 { parts.append(String(localized: "\(model.failed) fehlgeschlagen")) }
            return parts.joined(separator: " · ")
        }
        return n == 1 ? String(localized: "1 Objekt auf deinen Server sichern") : String(localized: "\(n) Objekte auf deinen Server sichern")
    }
}
