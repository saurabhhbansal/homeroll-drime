import UIKit
import SwiftUI
import UniformTypeIdentifiers
import CryptoKit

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
    /// Left for the app to send (`ShareInbox`)
    var left = 0
    var running = false
    var finished = false
    var error: String?
    let access = AppGroup.loadAccess()

    func upload() async {
        guard let access, URL(string: access.server) != nil else { error = String(localized: "Open Photos once and connect Drime first."); return }
        running = true
        for p in providers {
            guard let (file, name) = await Self.file(from: p) else { failed += 1; continue }
            defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
            switch await send(file, name, access) {
            case .created: done += 1
            case .duplicate: duplicates += 1
            case .refused: if leave(file, name, access) { left += 1 } else { failed += 1 }
            case .failed: failed += 1
            }
        }
        running = false; finished = true
    }

    /// With "Sign in with Drime" the app's token lasts an hour, and only the app may renew it (two at once would end the
    /// sign-in). So it is used while it is good; if it is not, the file is left for the app.
    private func send(_ file: URL, _ name: String, _ first: AppGroup.Access) async -> Uploader.Result {
        var a = AppGroup.loadAccess() ?? first   // the app may have renewed it meanwhile
        for _ in 0..<2 {
            guard let base = URL(string: a.server) else { return .failed }
            if ShareInbox.waits(expires: a.expires, now: Date()) { return .refused }
            let r = await Uploader(base: base, token: a.token, folder: a.folder ?? "Camera uploads/iPhone/Shared", workspace: a.workspace ?? 0).upload(file, name: name)
            guard r == .refused else { return r }
            guard a.expires != nil else { return .failed }
            guard let new = AppGroup.loadAccess(), new.token != a.token else { return .refused }
            a = new
        }
        return .refused
    }

    private func leave(_ file: URL, _ name: String, _ first: AppGroup.Access) -> Bool {
        guard let dir = AppGroup.shareInbox else { return false }
        let a = AppGroup.loadAccess() ?? first
        let created = ((try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date())
        return ShareInbox.put(file, name: safeFilename(name), created: Int64(created.timeIntervalSince1970 * 1000), account: a.account,
                              folder: a.folder ?? "Camera uploads/iPhone/Shared", workspace: a.workspace, in: dir)
    }

    /// Datei aus der fremden App holen (Video vor Bild, damit Live-/Bewegtbilder als Video ankommen).
    private static func file(from p: NSItemProvider) async -> (URL, String)? {
        let type = p.hasItemConformingToTypeIdentifier(UTType.movie.identifier) ? UTType.movie : UTType.image
        let preferred = p.registeredTypeIdentifiers.first { UTType($0)?.conforms(to: type) == true } ?? type.identifier
        return await withCheckedContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: preferred) { url, _ in
                guard let url else {
                    // manche Apps liefern nur Daten (z. B. ein Bild aus Safari)
                    p.loadDataRepresentation(forTypeIdentifier: preferred) { d, _ in
                        guard let d else { cont.resume(returning: nil); return }
                        let ext = UTType(preferred)?.preferredFilenameExtension ?? "jpg"
                        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                        let f = dir.appendingPathComponent("geteilt.\(ext)")
                        cont.resume(returning: (try? d.write(to: f)) != nil ? (f, f.lastPathComponent) : nil)
                    }
                    return
                }
                // die Datei gehört dem System nur während dieses Rückrufs → kopieren
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                let f = dir.appendingPathComponent(url.lastPathComponent)
                cont.resume(returning: (try? FileManager.default.copyItem(at: url, to: f)) != nil ? (f, url.lastPathComponent) : nil)
            }
        }
    }
}

/// Saves into Drime like the app's backup: skipped if Drime already has these bytes (SHA-256), otherwise uploaded to
/// "Camera uploads/<iPhone>/Shared" (Drime creates the folders from `relativePath`).
struct Uploader {
    /// `refused`: Drime does not take the token (any more)
    enum Result { case created, duplicate, refused, failed }
    let base: URL, token: String, folder: String, workspace: Int64

    func upload(_ file: URL, name: String) async -> Result {
        guard let sum = try? sha256(file) else { return .failed }
        let session = URLSession(configuration: .default)
        var check = URLRequest(url: base.appendingPathComponent("file-entries/hash/check"))
        check.httpMethod = "POST"
        check.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        check.setValue("application/json", forHTTPHeaderField: "Content-Type")
        check.httpBody = try? JSONSerialization.data(withJSONObject: ["fileHash": sum, "workspaceId": workspace])
        if let (d, r) = try? await session.data(for: check) {
            if (r as? HTTPURLResponse)?.statusCode == 401 { return .refused }
            if (try? JSONSerialization.jsonObject(with: d) as? [String: Any])?["exists"] as? Bool == true { return .duplicate }
        }
        let created = ((try? file.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date())
        let fields = ["workspaceId": String(workspace), "relativePath": "/\(folder)/\(safeFilename(name))", "fileHash": sum,
                      "lastModified": String(Int64(created.timeIntervalSince1970 * 1000))]
        let boundary = "fotos-\(UUID().uuidString)"
        let body = FileManager.default.temporaryDirectory.appendingPathComponent("upload-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: body) }
        FileManager.default.createFile(atPath: body.path, contents: nil)
        guard let out = try? FileHandle(forWritingTo: body), let src = try? FileHandle(forReadingFrom: file) else { return .failed }
        var head = ""
        for (k, v) in fields.sorted(by: { $0.key < $1.key }) { head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(k)\"\r\n\r\n\(v)\r\n" }
        let mime = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        head += "--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"\(safeFilename(name))\"\r\nContent-Type: \(mime)\r\n\r\n"
        do {   // with the storage full, half a file must not go out under the hash of the whole one
            try out.write(contentsOf: Data(head.utf8))
            try src.forEachChunk { try out.write(contentsOf: $0) }
            try out.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            try out.close(); try? src.close()
        } catch { return .failed }
        var req = URLRequest(url: base.appendingPathComponent("uploads"))
        req.httpMethod = "POST"; req.timeoutInterval = 600
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        guard let (_, resp) = try? await session.upload(for: req, fromFile: body), let h = resp as? HTTPURLResponse else { return .failed }
        return (200..<300).contains(h.statusCode) ? .created : h.statusCode == 401 ? .refused : .failed
    }

    private func sha256(_ url: URL) throws -> String {
        var h = SHA256()
        let f = try FileHandle(forReadingFrom: url)
        try f.forEachChunk { h.update(data: $0) }
        try f.close()
        return h.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

final class TrustHomeCA: NSObject, URLSessionDelegate {
    private let anchor: SecCertificate? = {
        guard let url = Bundle.main.url(forResource: "HeimnetzCA", withExtension: "der"), let d = try? Data(contentsOf: url) else { return nil }
        return SecCertificateCreateWithData(nil, d as CFData)
    }()
    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else { return (.performDefaultHandling, nil) }
        if SecTrustEvaluateWithError(trust, nil) { return (.useCredential, URLCredential(trust: trust)) }
        if let anchor {
            SecTrustSetAnchorCertificates(trust, [anchor] as CFArray); SecTrustSetAnchorCertificatesOnly(trust, false)
            if SecTrustEvaluateWithError(trust, nil) { return (.useCredential, URLCredential(trust: trust)) }
        }
        return (.cancelAuthenticationChallenge, nil)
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
                    ProgressView(value: Double(model.done + model.duplicates + model.failed + model.left), total: Double(max(1, model.providers.count)))
                        .padding(.horizontal, 40)
                }
                if model.finished, model.left > 0 {
                    Text("Open Photos to finish saving to Drime.").foregroundStyle(.secondary).multilineTextAlignment(.center)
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
        .onAppear { if model.access == nil { model.error = String(localized: "Open Photos once and connect Drime first.") } }
    }
    private var title: String {
        let n = model.providers.count
        if model.finished {
            var parts = model.done > 0 || model.left == 0 ? [String(localized: "\(model.done) gesichert")] : []
            if model.left > 0 { parts.append(String(localized: "\(model.left) waiting for Photos")) }
            if model.duplicates > 0 { parts.append(String(localized: "\(model.duplicates) waren schon da")) }
            if model.failed > 0 { parts.append(String(localized: "\(model.failed) fehlgeschlagen")) }
            return parts.joined(separator: " · ")
        }
        return n == 1 ? String(localized: "1 Objekt auf deinen Server sichern") : String(localized: "\(n) Objekte auf deinen Server sichern")
    }
}
