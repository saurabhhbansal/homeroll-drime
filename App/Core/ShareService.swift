import SwiftUI
import UIKit
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

/// Teilen-Optionen wie in Fotos (gemerkt fürs nächste Teilen): Ort, Bildunterschriften, Format, unbearbeitetes Original.
struct ShareOptions: Codable, Equatable {
    var location = true
    var captions = true
    /// „Kompatibelstes“: Fotos als JPEG, Videos als H.264 statt HEIC/HEVC
    var compatible = false
    var unedited = false

    static var saved: ShareOptions {
        get { UserDefaults.standard.data(forKey: "shareOptions").flatMap { try? JSONDecoder().decode(ShareOptions.self, from: $0) } ?? ShareOptions() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "shareOptions") }
    }
    var needsProcessing: Bool { !location || !captions || compatible }
}

/// Teilen wie in Fotos: lädt die Originale (inkl. Bearbeitung) als Dateien und öffnet das System-Teilen-Fenster.
/// Ein reiner Link ginge nicht – der Server verlangt Anmeldung.
///
/// Many items at once must not hang the phone: every item is prepared as a file in its own share folder (never
/// held in memory as `Data`), two at a time, rewriting (options) one at a time off the main thread. A progress
/// sheet with Cancel shows while it runs; the folder is removed once the share sheet has closed, and the Drime
/// originals cache is trimmed afterwards.
@MainActor
enum ShareService {
    /// Items prepared at the same time (downloads from Drime / copies out of Photos)
    private static let parallel = 2
    /// The share being prepared (one at a time)
    private typealias Prepared = (id: String, url: URL)
    private static var current: Task<[Prepared], Never>?

    /// Folder of the share folders (one per share, removed when its share sheet closes)
    nonisolated static var root: URL {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["HR_VIEWER_SAMPLE"] == "cloud" {
            return URL(fileURLWithPath: "/tmp/hr-share", isDirectory: true)
        }
        #endif
        return FileManager.default.temporaryDirectory.appendingPathComponent("teilen", isDirectory: true)
    }

    /// Leftovers of earlier shares (folders not changed for `age` seconds).
    nonisolated static func removeStaleFiles(olderThan age: TimeInterval) {
        let fm = FileManager.default
        guard let list = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        let now = Date()
        for u in list {
            let d = (try? u.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if now.timeIntervalSince(d) > age { try? fm.removeItem(at: u) }
        }
    }

    static func share(_ ids: [String], app: AppModel) async {
        guard !ids.isEmpty else { return }
        guard current == nil else { return }   // the progress sheet of the running share is on screen
        let o = ShareOptions.saved
        let dir = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let progress = ShareProgress(total: ids.count)
        let work = Task { await Self.prepareAll(ids, o, dir, progress) }
        current = work
        progress.cancel = { work.cancel() }
        // a single photo on this iPhone is ready at once: the sheet only shows when it takes a moment
        let sheet = Task {
            try? await Task.sleep(for: .milliseconds(ids.count > 1 ? 150 : 500))
            if !Task.isCancelled { Self.showProgress(progress) }
        }
        let files = await work.value
        sheet.cancel()
        await hideProgress()
        current = nil
        let cancelled = work.isCancelled
        Task.detached(priority: .utility) { MediaSource.shared.trimOriginals() }
        guard !cancelled, !files.isEmpty else {
            try? FileManager.default.removeItem(at: dir)
            if !cancelled { app.toast(String(localized: "Could not prepare for sharing")) }
            return
        }
        if files.count < ids.count {
            app.toast(String(localized: "\(ids.count - files.count) items could not be prepared"))
        }
        present(files.map(\.url), removing: dir, sharedIDs: files.map(\.id))
    }

    /// All items, `parallel` at a time, in their original order.
    private static func prepareAll(_ ids: [String], _ o: ShareOptions, _ dir: URL, _ progress: ShareProgress) async -> [Prepared] {
        var out = [URL?](repeating: nil, count: ids.count)
        await withTaskGroup(of: (Int, URL?).self) { g in
            var next = 0
            while next < min(Self.parallel, ids.count) {
                let i = next
                g.addTask { let u = await Self.prepareOne(ids[i], i, o, dir); return (i, u) }
                next += 1
            }
            while let r = await g.next() {
                out[r.0] = r.1
                progress.done += 1
                if next < ids.count, !Task.isCancelled {
                    let i = next
                    g.addTask { let u = await Self.prepareOne(ids[i], i, o, dir); return (i, u) }
                    next += 1
                }
            }
        }
        return out.enumerated().compactMap { i, url in url.map { (ids[i], $0) } }
    }

    /// One item as a file in the share folder: the original from Photos (written as a file) or from Drime (the
    /// cached download, cloned), named like the original, rewritten when the options ask for it.
    private static func prepareOne(_ id: String, _ n: Int, _ o: ShareOptions, _ dir: URL) async -> URL? {
        guard !Task.isCancelled,
              let (source, name, temporary) = try? await MediaSource.shared.namedOriginal(id, edited: !o.unedited) else { return nil }
        let fm = FileManager.default
        guard !Task.isCancelled else {
            if temporary { try? fm.removeItem(at: source) }
            return nil
        }
        // the original's name with the extension of the file really written (an edit may be JPEG or HEIC)
        var stem = (safeFilename(name, fallback: id) as NSString).deletingPathExtension
        if stem.isEmpty { stem = id }
        // A Drime cache path retains the original suffix even if an edited rendition changed format.
        let ext = temporary && !source.pathExtension.isEmpty && source.pathExtension != "bin"
            ? source.pathExtension : (name as NSString).pathExtension
        let base = ext.isEmpty ? stem : "\(stem).\(ext)"
        var file = dir.appendingPathComponent(base)
        if fm.fileExists(atPath: file.path) { file = dir.appendingPathComponent("\(n)-\(base)") }
        do {
            // a copy written for this share is moved; the Drime cache keeps its file (APFS clone, no extra space)
            if temporary { try fm.moveItem(at: source, to: file) } else { try fm.copyItem(at: source, to: file) }
        } catch {
            if temporary { try? fm.removeItem(at: source) }
            return nil
        }
        guard !Task.isCancelled else { return nil }   // the folder is removed by `share`
        if o.needsProcessing {
            await Self.rewriteGate.enter()
            let done = Task.isCancelled ? nil : await Self.prepare(file, o)
            await Self.rewriteGate.leave()
            // Never fall back to the unfiltered original when metadata removal fails.
            return done
        }
        return file
    }

    /// Rewriting decodes the whole picture: one at a time
    private static let rewriteGate = ShareGate()

    /// Datei nach den Optionen umschreiben: Ort/Bildunterschrift entfernen, Fotos als JPEG, Videos als H.264 (MP4).
    /// Off the main thread; the result keeps the original's name (with the new extension) and replaces the input.
    nonisolated static func prepare(_ file: URL, _ o: ShareOptions) async -> URL? {
        let type = UTType(filenameExtension: file.pathExtension.lowercased())
        let out: URL?
        if type?.conforms(to: .movie) == true || type?.conforms(to: .video) == true {
            out = await prepareVideo(file, o)
        } else {
            out = autoreleasepool { Self.prepareImage(file, o) }
        }
        guard let out else { return nil }
        return replace(file, with: out)
    }

    /// Temporary output next to the input
    nonisolated private static func scratch(_ file: URL, ext: String) -> URL {
        file.deletingLastPathComponent().appendingPathComponent(".out-\(UUID().uuidString).\(ext)")
    }

    /// The rewritten file takes the input's place and name (extension of the new format).
    nonisolated private static func replace(_ input: URL, with out: URL) -> URL? {
        let fm = FileManager.default
        try? fm.removeItem(at: input)
        var final = input.deletingPathExtension().appendingPathExtension(out.pathExtension)
        if fm.fileExists(atPath: final.path) {
            final = input.deletingLastPathComponent().appendingPathComponent("\(UUID().uuidString.prefix(4))-\(final.lastPathComponent)")
        }
        do { try fm.moveItem(at: out, to: final); return final } catch { try? fm.removeItem(at: out); return nil }
    }

    nonisolated private static func prepareImage(_ file: URL, _ o: ShareOptions) -> URL? {
        guard let src = CGImageSourceCreateWithURL(file as CFURL, nil), let srcType = CGImageSourceGetType(src) else { return nil }
        var props = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]) ?? [:]
        if !o.location { props[kCGImagePropertyGPSDictionary] = nil }
        if !o.captions {
            if var t = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] { t[kCGImagePropertyTIFFImageDescription] = nil; props[kCGImagePropertyTIFFDictionary] = t }
            if var i = props[kCGImagePropertyIPTCDictionary] as? [CFString: Any] { i[kCGImagePropertyIPTCCaptionAbstract] = nil; props[kCGImagePropertyIPTCDictionary] = i }
            if var e = props[kCGImagePropertyExifDictionary] as? [CFString: Any] { e[kCGImagePropertyExifUserComment] = nil; props[kCGImagePropertyExifDictionary] = e }
        }
        let outType = o.compatible ? UTType.jpeg.identifier as CFString : srcType
        let out = scratch(file, ext: o.compatible ? "jpg" : file.pathExtension)
        guard let dst = CGImageDestinationCreateWithURL(out as CFURL, outType, 1, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        props[kCGImageDestinationLossyCompressionQuality] = 0.92
        CGImageDestinationAddImage(dst, img, props as CFDictionary)
        // XMP wird nicht übernommen – so rutscht kein Ort über den Metadaten-Baum mit
        guard CGImageDestinationFinalize(dst) else { try? FileManager.default.removeItem(at: out); return nil }
        return out
    }

    nonisolated private static func prepareVideo(_ file: URL, _ o: ShareOptions) async -> URL? {
        let asset = AVURLAsset(url: file)
        let preset = o.compatible ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough   // HighestQuality = H.264
        guard let ex = AVAssetExportSession(asset: asset, presetName: preset) else { return nil }
        let out = scratch(file, ext: o.compatible ? "mp4" : file.pathExtension)
        var meta = (try? await asset.load(.metadata)) ?? []
        if !o.location {
            meta = meta.filter { $0.commonKey != .commonKeyLocation && $0.identifier != .quickTimeMetadataLocationISO6709 && $0.identifier != .commonIdentifierLocation }
        }
        if !o.captions { meta = meta.filter { $0.commonKey != .commonKeyDescription } }
        ex.metadata = meta
        do { try await ex.export(to: out, as: o.compatible ? .mp4 : (UTType(filenameExtension: file.pathExtension).flatMap { AVFileType(rawValue: $0.identifier) } ?? .mov)) }
        catch { try? FileManager.default.removeItem(at: out); return nil }
        return out
    }

    /// Teilen-Fenster für fertige Dateien (z. B. Rückblick-Video). `removing`: folder deleted once the sheet has
    /// closed (it can stay open after an activity such as AirDrop; extensions get a few seconds more to read).
    static func present(_ files: [URL], removing dir: URL? = nil, sharedIDs: [String] = []) {
        guard !files.isEmpty, let top = topController() else {
            if let dir { try? FileManager.default.removeItem(at: dir) }
            return
        }
        let vc = UIActivityViewController(activityItems: files, applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = top.view
        if let dir {
            vc.completionWithItemsHandler = { [weak vc] _, completed, _, error in
                if completed, error == nil { RecentStore.add(sharedIDs, to: .recentlyShared) }
                Self.removeWhenClosed(vc, dir)
            }
        }
        top.present(vc, animated: true)
    }

    /// Deletes a share folder once its share sheet is gone (checked every 2 s, at most half an hour; leftovers
    /// go with `removeStaleFiles`).
    private static func removeWhenClosed(_ vc: UIViewController?, _ dir: URL, checks: Int = 0) {
        if let vc, vc.presentingViewController != nil, checks < 900 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak vc] in Self.removeWhenClosed(vc, dir, checks: checks + 1) }
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { try? FileManager.default.removeItem(at: dir) }
    }

    static func topController() -> UIViewController? {
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        var c = scene?.windows.first(where: \.isKeyWindow)?.rootViewController
        while let p = c?.presentedViewController { c = p }
        return c
    }

    // MARK: Progress

    private static var progressSheet: UIViewController?
    private static var progressAppearing = false

    /// Small sheet with the progress and Cancel (stays responsive: the work runs off the main thread).
    private static func showProgress(_ p: ShareProgress) {
        guard progressSheet == nil, let top = topController() else { return }
        let host = UIHostingController(rootView: ShareProgressView(progress: p))
        host.isModalInPresentation = true
        if let sheet = host.sheetPresentationController {
            sheet.detents = [.custom { _ in 170 }]
            sheet.prefersGrabberVisible = false
        }
        progressSheet = host
        progressAppearing = true
        top.present(host, animated: true) { Self.progressAppearing = false }
    }

    private static func hideProgress() async {
        // dismissing while it is still sliding in would fail
        var waited = 0
        while progressAppearing, waited < 40 { try? await Task.sleep(for: .milliseconds(50)); waited += 1 }
        progressAppearing = false
        guard let vc = progressSheet else { return }
        progressSheet = nil
        guard vc.presentingViewController != nil else { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in vc.dismiss(animated: true) { c.resume() } }
    }
}

/// Progress of a share being prepared
@MainActor @Observable
final class ShareProgress {
    let total: Int
    var done = 0
    var cancelling = false
    @ObservationIgnored var cancel: () -> Void = {}
    init(total: Int) { self.total = total }
}

private struct ShareProgressView: View {
    let progress: ShareProgress

    var body: some View {
        VStack(spacing: 16) {
            Text(title).font(.headline).monospacedDigit()
            ProgressView(value: Double(progress.done), total: Double(max(1, progress.total)))
            Button(role: .cancel) {
                progress.cancelling = true
                progress.cancel()
            } label: {
                Text(String(localized: "Cancel")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(progress.cancelling)
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var title: String {
        if progress.cancelling { return String(localized: "Cancelling…") }
        if progress.total > 1 { return String(localized: "Preparing \(min(progress.done + 1, progress.total)) of \(progress.total)…") }
        return String(localized: "Preparing…")
    }
}

/// Counts concurrent rewrites (one at a time)
private actor ShareGate {
    private var free = 1
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func enter() async {
        if free > 0 { free -= 1; return }
        await withCheckedContinuation { waiting.append($0) }
    }
    func leave() {
        if waiting.isEmpty { free += 1 } else { waiting.removeFirst().resume() }
    }
}
