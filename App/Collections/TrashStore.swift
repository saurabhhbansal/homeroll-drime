import UIKit

/// Drime's trash, listed ahead of time. The album used to start listing after the unlock, one page after the other,
/// and showed nothing until the last page was in. Now the first page is asked for when Collections (or the album's
/// lock page) appears, the others follow four at a time and show as they arrive, and a visit later starts with what
/// is known while a fresh listing runs. In memory only; nothing of it is shown before LockGate opens.
@MainActor @Observable
final class TrashStore {
    static let shared = TrashStore()

    private(set) var entries: [DrimeEntry]?
    private(set) var loading = false
    /// nothing to show (the first page did not arrive)
    private(set) var failed = false
    /// a later page did not arrive: what is shown is not everything
    private(set) var incomplete = false
    private(set) var account: UUID?

    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var listedAt = Date.distantPast
    /// restored or deleted while a listing was on its way: it may still contain them
    @ObservationIgnored private var gone = Set<Int64>()
    /// Small pictures of the unlocked album; forgotten when it locks. Never written to disk.
    @ObservationIgnored let images: NSCache<NSNumber, UIImage> = {
        let c = NSCache<NSNumber, UIImage>()
        c.countLimit = 600
        return c
    }()
    @ObservationIgnored var durations: [Int64: Int] = [:]
    /// A tile asks for the length of its video
    @ObservationIgnored var measuring = false

    /// What the connected account may see (another account signed in meanwhile: nothing).
    var visible: [DrimeEntry]? {
        TrashSample.enabled || account == DrimeAPI.shared.accountSession ? entries : nil
    }

    func prefetch() {
        guard !TrashSample.enabled, DrimeAPI.shared.isConnected, job == nil,
              visible == nil || Date().timeIntervalSince(listedAt) > 120 else { return }
        Task { await refresh() }
    }

    func refresh() async {
        #if DEBUG && targetEnvironment(simulator)
        if TrashSample.enabled {
            if entries == nil { entries = TrashSample.entries }
            return
        }
        #endif
        if let job { await job.value; return }
        let new = Task { await self.list() }
        job = new
        await new.value
        job = nil
    }

    func remove(_ ids: Set<Int64>) {
        gone.formUnion(ids)
        entries?.removeAll { ids.contains($0.id) }
    }

    /// The private albums locked again.
    func forgetPictures() { images.removeAllObjects() }

    private func shown(_ pages: TrashPages) -> [DrimeEntry] {
        let away = gone.union(PhotoParts.left)
        return pages.media.filter { !away.contains($0.id) }
    }

    private func clear() {
        entries = nil; account = nil; failed = false; incomplete = false
        images.removeAllObjects(); durations = [:]; gone = []
    }

    private func list() async {
        let api = DrimeAPI.shared
        guard api.isConnected else { clear(); return }
        let session = api.accountSession
        if account != session { clear(); account = session }
        loading = true; failed = false; gone = []
        defer { loading = false }
        // a repeat visit keeps its list until the new one is complete, so tiles don't jump
        let known = entries != nil
        var pages = TrashPages()
        do {
            let first = try await Self.page(1)
            guard session == api.accountSession else { clear(); return }
            pages.add(1, first.data)
            if !known { entries = shown(pages) }
            let last = first.data.isEmpty ? 1 : first.lastPage ?? 1
            if last > 1 {
                try await withThrowingTaskGroup(of: (Int, [DrimeEntry]).self) { group in
                    var next = 2
                    func more() {
                        guard next <= last else { return }
                        let n = next
                        next += 1
                        group.addTask { (n, try await Self.page(n).data) }
                    }
                    for _ in 0..<4 { more() }
                    var got = 1
                    while let (n, data) = try await group.next() {
                        pages.add(n, data)
                        got += 1
                        // not after every page: each time the whole grid is compared again
                        if !known, got % 4 == 0, session == api.accountSession { entries = shown(pages) }
                        more()
                    }
                }
            }
            // of other workspaces only what was in a folder of the backup: the rest belongs to their other members
            for (i, space) in api.workspaces.filter({ $0 != 0 }).enumerated() {
                var n = 1
                while true {
                    let p: Page
                    do { p = try await Self.page(n, in: space) } catch where DrimeAPI.closed(error) { break }
                    pages.add((i + 1) * 1_000_000 + n, p.data.filter { DrimeLayout.shared.knows($0.parentId) })
                    if p.data.isEmpty || n >= p.lastPage ?? 1 { break }
                    n += 1
                }
            }
            guard session == api.accountSession else { clear(); return }
            entries = shown(pages)
            incomplete = false
            listedAt = Date()
        } catch {
            guard session == api.accountSession else { clear(); return }
            if entries == nil { failed = true } else { incomplete = true }
        }
    }

    private struct Page: Decodable, Sendable {
        let data: [DrimeEntry]
        let lastPage: Int?
        enum CodingKeys: String, CodingKey { case data; case lastPage = "last_page" }
    }

    /// The personal trash spans the entire workspace, including files outside Camera uploads.
    nonisolated private static func page(_ n: Int, in workspace: Int64 = 0) async throws -> Page {
        try await DrimeAPI.shared.json("drive/file-entries", query: [
            "workspaceId": String(workspace), "deletedOnly": "true", "perPage": "250", "page": String(n)
        ])
    }
}

/// Pages in the order of their numbers, whatever order they arrive in; photos and videos only, each once (an item
/// moves to another page when the trash changes meanwhile).
struct TrashPages {
    private var pages: [Int: [DrimeEntry]] = [:]

    mutating func add(_ n: Int, _ entries: [DrimeEntry]) { pages[n] = entries }

    var media: [DrimeEntry] {
        var seen = Set<Int64>()
        return pages.keys.sorted().flatMap { pages[$0] ?? [] }.filter { e in
            !e.isFolder && Self.isMedia(e) && seen.insert(e.id).inserted
        }
    }

    static func isMedia(_ e: DrimeEntry) -> Bool {
        e.type == "image" || e.type == "video" || e.mime?.hasPrefix("image/") == true || e.mime?.hasPrefix("video/") == true
    }
}
