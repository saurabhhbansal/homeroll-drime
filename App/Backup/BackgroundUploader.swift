import UserNotifications
import Foundation
import UIKit

/// Backup uploads (single-request Drime uploads) through an iOS background session, like iCloud Photos: the transfer
/// continues in the system when the app goes to the background, is locked or suspended.
/// - App open: a normal session (iOS schedules background sessions at its discretion – slower while you watch).
/// - App in the background: the background session; if the app is gone when it finishes, iOS relaunches it in the
///   background and the result goes to `BackupEngine.adopt` (the details travel in `taskDescription`).
final class BackgroundUploader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    static let shared = BackgroundUploader()
    static let sessionID = "org.homeroll.drime.upload"

    /// Request bodies (multipart form) waiting for the system; removed when the upload finished.
    static let bodies: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("backup-uploads")
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    struct Meta: Codable {
        var localID: String
        var assetID: String
        var kind: String            // "main" | "live" | "edited"
        var body: String
        var sha256: String
        var size: Int64
        var folder: String
        var modified: Double
    }

    private let lock = NSLock()
    private var waiting: [Int: CheckedContinuation<DrimeEntry, Error>] = [:]
    private var received: [Int: Data] = [:]
    var finishEvents: (() -> Void)?

    private lazy var session: URLSession = {
        let c = URLSessionConfiguration.background(withIdentifier: Self.sessionID)
        c.isDiscretionary = false
        c.sessionSendsLaunchEvents = true
        c.timeoutIntervalForResource = 3 * 24 * 3600
        return URLSession(configuration: c, delegate: self, delegateQueue: nil)
    }()

    private lazy var foreground: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 120
        c.timeoutIntervalForResource = 24 * 3600
        c.waitsForConnectivity = true
        return URLSession(configuration: c)
    }()

    func reconnect() { _ = session }

    func upload(_ req: URLRequest, body: URL, meta: Meta) async throws -> DrimeEntry {
        if await UIApplication.shared.applicationState == .active {
            return try await uploadNow(req, body: body, meta: meta)
        }
        let task = session.uploadTask(with: req, fromFile: body)
        task.taskDescription = (try? String(data: JSONEncoder().encode(meta), encoding: .utf8)) ?? nil
        let id = task.taskIdentifier
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { c in
                lock.withLock { waiting[id] = c }
                task.resume()
            }
        } onCancel: {
            // stop waiting – the transfer itself continues and is adopted later
            if let c = lock.withLock({ waiting.removeValue(forKey: id) }) { c.resume(throwing: CancellationError()) }
        }
    }

    private func uploadNow(_ req: URLRequest, body: URL, meta: Meta) async throws -> DrimeEntry {
        defer { try? FileManager.default.removeItem(atPath: meta.body) }
        let progress = UploadProgress(localID: meta.localID)
        var attempt = 0
        while true {
            do {
                let (data, resp) = try await foreground.upload(for: req, fromFile: body, delegate: progress)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if (status == 429 || status >= 500), attempt < 3 {
                    attempt += 1; try await Task.sleep(for: .seconds(pow(2, Double(attempt)))); continue
                }
                return try await Self.result(data, resp, meta)
            } catch let e as URLError where attempt < 3 && [.networkConnectionLost, .timedOut].contains(e.code) {
                attempt += 1; try await Task.sleep(for: .seconds(pow(2, Double(attempt))))
            }
        }
    }

    /// The entry Drime created; if the reply got lost after a successful upload, Drime finds it by its hash.
    private static func result(_ data: Data, _ resp: URLResponse?, _ meta: Meta) async throws -> DrimeEntry {
        do { return try DrimeAPI.uploadResult(data, resp) } catch {
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200..<300).contains(status), let e = try? await DrimeAPI.shared.existing(sha256: meta.sha256) { return e }
            throw error
        }
    }

    func cancelAll() { session.getAllTasks { $0.forEach { $0.cancel() } } }

    private func metas() async -> [Meta] {
        let tasks = await session.allTasks.filter { $0.state == .running || $0.state == .suspended }
        return tasks.compactMap { $0.taskDescription.flatMap { try? JSONDecoder().decode(Meta.self, from: Data($0.utf8)) } }
    }
    func activeLocalIDs() async -> Set<String> { Set(await metas().map(\.localID)) }
    func activeBodies() async -> Set<String> { Set(await metas().map { ($0.body as NSString).lastPathComponent }) }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0,
              let meta = task.taskDescription.flatMap({ try? JSONDecoder().decode(Meta.self, from: Data($0.utf8)) }) else { return }
        let p = Double(totalBytesSent) / Double(totalBytesExpectedToSend)
        Task { @MainActor in BackupEngine.shared.setProgress(meta.localID, p) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.withLock { received[dataTask.taskIdentifier, default: Data()].append(data) }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let id = task.taskIdentifier
        let (c, data) = lock.withLock { (waiting.removeValue(forKey: id), received.removeValue(forKey: id) ?? Data()) }
        let meta = task.taskDescription.flatMap { try? JSONDecoder().decode(Meta.self, from: Data($0.utf8)) }
        if let meta { try? FileManager.default.removeItem(atPath: meta.body) }
        let response = task.response
        Task {
            var result: Result<DrimeEntry, Error>
            if let error { result = .failure(error) }
            else if let meta {
                do { result = .success(try await Self.result(data, response, meta)) } catch { result = .failure(error) }
            } else { result = .failure(DrimeError.invalidResponse) }
            if let c { c.resume(with: result); return }
            guard let meta, case .success(let e) = result else { return }
            await BackupEngine.shared.adopt(e, meta: meta)
        }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        DispatchQueue.main.async { [weak self] in
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self?.finishEvents?(); self?.finishEvents = nil }
        }
    }
}

/// Receives iOS' wake-up for the background session and decides which orientations are allowed.
final class HomeRollAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
        return true
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { Orientation.allowed }
    }
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == BackgroundUploader.sessionID else { completionHandler(); return }
        BackgroundUploader.shared.finishEvents = completionHandler
        BackgroundUploader.shared.reconnect()
    }
}

/// Portrait everywhere, only the single-photo view may rotate (like Photos).
@MainActor enum Orientation {
    static var allowed: UIInterfaceOrientationMask = .portrait

    static func set(_ mask: UIInterfaceOrientationMask) {
        guard allowed != mask else { return }
        allowed = mask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            scene.keyWindow?.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            if mask == .portrait, scene.interfaceOrientation != .portrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait))
            }
        }
    }
}

/// Upload progress with the app open, for the ring on the grid tile.
private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    let localID: String
    init(localID: String) { self.localID = localID }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let p = Double(totalBytesSent) / Double(totalBytesExpectedToSend), id = localID
        Task { @MainActor in BackupEngine.shared.setProgress(id, p) }
    }
}
