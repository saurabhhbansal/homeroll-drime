import Foundation

/// The folder in Drime the owner wants backups in, and how files are sorted there. Choosing another one moves nothing: every
/// folder that was ever used stays part of the library, on this device and, through a small list in Drime, on the others.
@MainActor @Observable
final class BackupPlace {
    static let shared = BackupPlace()
    private typealias Rules = LocationRules
    private static let key = "backup.location", foldersKey = "backup.folders"

    private var state: LocationState
    private(set) var folders: BackupFolders

    private init() {
        let d = UserDefaults.standard
        state = d.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(LocationState.self, from: $0) } ?? LocationState()
        folders = d.string(forKey: Self.foldersKey).flatMap { BackupFolders(rawValue: $0) } ?? .album
        tell()
    }
    private func tell() { DrimeAPI.shared.workspaces = Rules.workspaces(chosen: chosen, known: known) }

    /// The IDs mean nothing in another account
    private var current: Bool {
        guard let a = state.account, let b = DrimeAccountStore.account?.id else { return true }
        return a == b
    }
    /// nil: this device's folder in "Camera uploads"
    var chosen: BackupLocation? { current ? state.chosen : nil }
    var known: [BackupLocation] { current ? state.known ?? [] : [] }

    var title: String { chosen?.title ?? path.replacingOccurrences(of: "/", with: " / ") }
    /// 0: the personal one
    var workspace: Int64 { chosen?.workspace ?? 0 }

    /// As it is called in Drime, in its workspace
    var path: String {
        if let c = chosen { return c.path }
        let device = BackupEngine.shared.deviceFolder
        return "\(Rules.standard)/\(device.isEmpty ? DrimeLayout.defaultDeviceName : device)"
    }

    /// `sorted`: the folder has month folders already, so new photos follow them.
    func choose(_ c: LocationRules.Choice, sorted: Bool = false) {
        switch c {
        case .nowhere: return
        case .device(let name):
            change { $0.chosen = nil }
            BackupEngine.shared.deviceFolder = name
        case .folder(let l):
            change { $0.chosen = l; $0.known = Rules.union($0.known ?? [], [l]) }
        }
        if sorted { sort(.month) }
        DrimeLayout.shared.placeChanged()
        Log.note("backup: another folder in Drime chosen")
        Task { await BackupEngine.shared.locationChanged() }
    }

    /// Only for new files
    func sort(_ f: BackupFolders) {
        folders = f
        UserDefaults.standard.set(f.rawValue, forKey: Self.foldersKey)
    }

    /// The first backup of this device into a folder that Drime's app (or another one) sorted by month: so does this one.
    func adoptFolders() async throws {
        guard UserDefaults.standard.string(forKey: Self.foldersKey) == nil else { return }
        let api = DrimeAPI.shared, layout = DrimeLayout.shared
        var dir = layout.base?.entry
        if dir == nil, let root = layout.root {
            dir = try await api.children(of: root, type: "folder").first { $0.name == layout.device }
        }
        guard let dir else { return }
        if Rules.sortedByMonth(try await api.children(of: dir, type: "folder").map(\.name)) { sort(.month) }
    }

    /// Renamed or moved in Drime
    func moved(_ id: Int64, to path: String) {
        change {
            if $0.chosen?.id == id { $0.chosen?.path = path }
            $0.known = $0.known?.map { l in var l = l; if l.id == id { l.path = path }; return l }
        }
        WidgetFeeder.syncAccess()
    }

    private func change(_ f: (inout LocationState) -> Void) {
        var s = current ? state : LocationState()
        s.account = DrimeAccountStore.account?.id ?? s.account
        f(&s)
        guard s != state else { return }
        state = s
        if let d = try? JSONEncoder().encode(s) { UserDefaults.standard.set(d, forKey: Self.key) }
        tell()
    }

    #if DEBUG
    /// As after a reinstall
    func forget() {
        state = LocationState(); folders = .album
        UserDefaults.standard.removeObject(forKey: Self.key); UserDefaults.standard.removeObject(forKey: Self.foldersKey)
        DrimeLayout.shared.placeChanged(); tell()
    }
    #endif

    // MARK: The list in Drime

    /// All folders any device ever backed up to, from the lists in "Camera uploads" and this device. What Drime does not know yet is added.
    func gather(_ files: [DrimeEntry], in root: DrimeEntry) async throws -> [BackupLocation] {
        var stored: [BackupLocation] = [], read: [Int64] = []
        for f in files.sorted(by: { ($0.clientLastModified ?? 0, $0.id) < ($1.clientLastModified ?? 0, $1.id) }) {
            do {
                // one that can't be understood stays where it is
                guard let l = LocationFile.read(try await DrimeAPI.shared.data(f.hash)) else { continue }
                stored = Rules.union(stored, l.folders); read.append(f.id)
            } catch DrimeError.http(404, _) {}   // listed, but its content is gone
        }
        let mine = known, all = Rules.union(mine, stored)
        if all != mine { change { $0.known = all } }
        if Rules.incomplete(stored, known: mine) {
            do { try await write(all, in: root, replacing: read) } catch {
                if error is CancellationError { throw error }
                Log.note("backup: the list of folders could not be saved in Drime, the next listing tries again")
            }
        }
        return all
    }

    /// The copies it was made from go to the trash only once Drime proves it holds the new one.
    private func write(_ l: [BackupLocation], in root: DrimeEntry, replacing old: [Int64]) async throws {
        let dir = FileManager.default.temporaryDirectory
        let file = dir.appendingPathComponent("folders-\(UUID().uuidString).json"), body = dir.appendingPathComponent("folders-body-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: file); try? FileManager.default.removeItem(at: body) }
        try JSONEncoder().encode(LocationFile(version: 1, folders: l)).write(to: file, options: .atomic)
        let (sha, size) = try BackupEngine.sha256(of: file), api = DrimeAPI.shared
        let u = DrimeAPI.Upload(file: file, name: LocationFile.name, size: size, mime: "application/json", parentID: root.id,
                                sha256: sha, lastModified: Int64(Date().timeIntervalSince1970 * 1000))
        var r = try api.directUploadRequest(u, body: body)
        r.httpBody = try Data(contentsOf: body)
        let (d, resp) = try await api.send(r, retries: 1)
        let entry = try DrimeAPI.uploadResult(d, resp)
        guard try await api.verify(entry.id, sha256: sha) else { throw DrimeError.integrity }
        try? await api.trash(old.filter { $0 != entry.id })
    }
}
