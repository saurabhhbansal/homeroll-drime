import Foundation
import Photos

/// Adapts the original HomeRoll backup panel and status badges to the verified Drime queue.
@MainActor @Observable
final class BackupEngine {
    static let shared = BackupEngine()
    static let library = LibraryStore()

    enum Phase: Equatable { case idle, scanning, uploading, done, failed(String) }
    private let defaults = UserDefaults.standard
    private var library: LibraryStore { Self.library }
    var enabled = UserDefaults.standard.bool(forKey: "auto-backup") {
        didSet {
            defaults.set(enabled, forKey: "auto-backup")
            if !enabled { library.pause() }
        }
    }
    var wifiOnly = !UserDefaults.standard.bool(forKey: "cellular") {
        didSet { library.setCellular(!wifiOnly) }
    }
    var fullLibrary = UserDefaults.standard.bool(forKey: "backup.full") {
        didSet { defaults.set(fullLibrary, forKey: "backup.full") }
    }
    var importCutoff = UserDefaults.standard.object(forKey: "backup.importCutoff") as? Date {
        didSet { defaults.set(importCutoff, forKey: "backup.importCutoff") }
    }
    var pausedUntil: Date?
    var paused: Bool { pausedUntil.map { $0 > Date() } ?? false }
    var needsConsent: Bool { library.connected && defaults.object(forKey: "backup.consented") == nil }
    var running: Bool { library.backupBatch != nil }
    var background: Int { 0 }
    var uploading: [String: Double] {
        guard let id = library.backupBatch?.current else { return [:] }
        return [id: 0]
    }
    var phase: Phase {
        if running { return .uploading }
        if let summary = library.backupSummary {
            if summary.succeeded == 0 && summary.failed > 0, let problem = library.status { return .failed(problem) }
            return .done
        }
        return .idle
    }
    var pending: Int? { total > 0 ? total - finished : nil }
    var total: Int { library.backupBatch?.total ?? 0 }
    var finished: Int { library.backupBatch?.finished ?? 0 }
    var uploaded: Int { library.backupSummary?.succeeded ?? 0 }
    var duplicates: Int { 0 }
    var failed: Int { library.backupSummary?.failed ?? 0 }
    var current: String { library.progress ?? "" }
    var problems: [String] { failed > 0 ? [library.status ?? "Some items could not be backed up."] : [] }
    var backedUpCount: Int { library.items.filter { $0.record != nil }.count }
    var lastRun: Date? {
        let time = defaults.double(forKey: "last-backup")
        return time > 0 ? Date(timeIntervalSince1970: time) : nil
    }

    func consent(_ yes: Bool) {
        defaults.set(yes, forKey: "backup.consented")
        enabled = yes
        if yes { library.requestPhotos(); library.resumeAutoBackup() }
    }

    func start() {
        guard library.connected else { return }
        guard LocalCopy.allowed else { library.requestPhotos(); return }
        library.backUp(library.items.filter { item in
            guard item.local != nil, !item.proxied else { return false }
            return fullLibrary || importCutoff.map { item.date >= $0 } ?? true
        })
    }

    func pause(for seconds: TimeInterval = 86_400) {
        pausedUntil = Date().addingTimeInterval(seconds)
        library.pause()
    }

    func resume() {
        pausedUntil = nil
        library.resumeAutoBackup()
        start()
    }

    func schedule() {
        if enabled && !needsConsent && !paused { library.resumeAutoBackup() }
    }

    func cancel() { library.pause() }

    func localID(forRemote id: String) -> String? {
        library.items.first { $0.record?.manifest.asset.uuidString == id }?.local?.localIdentifier
    }
}
