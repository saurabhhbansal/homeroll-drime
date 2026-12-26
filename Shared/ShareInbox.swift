import Foundation

/// Files the share extension could not send itself, for the app to send: with "Sign in with Drime" the extension holds
/// a token that lasts an hour at most, and it must never renew it – two processes renewing at once would make Drime end
/// the sign-in. In the app group's folder "share-inbox": `<id>.data` first, then its note `<id>.json`, so a copy that
/// was cut off is never taken for a file. New fields must be Optional.
enum ShareInbox {
    struct Item: Codable, Identifiable, Sendable, Equatable {
        var id: String
        var name: String
        /// Milliseconds since 1970
        var created: Int64
        /// The Drime account it was meant for (`users/me` id)
        var account: Int64?
        /// "Camera uploads/<iPhone>/Shared"
        var folder: String
        /// nil: the personal one
        var workspace: Int64? = nil
    }

    /// Is the token (it ends at `expires`, seconds since 1970; nil = never) too old to start an upload with?
    static func waits(expires: Double?, now: Date) -> Bool { expires.map { $0 - now.timeIntervalSince1970 < 120 } ?? false }

    static func file(_ i: Item, in dir: URL) -> URL { dir.appendingPathComponent(i.id + ".data") }

    /// Takes the file over. false: it is still where it was.
    static func put(_ source: URL, name: String, created: Int64, account: Int64?, folder: String, workspace: Int64? = nil, in dir: URL) -> Bool {
        let fm = FileManager.default
        let i = Item(id: UUID().uuidString, name: name, created: created, account: account, folder: folder, workspace: workspace)
        let target = file(i, in: dir)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try fm.moveItem(at: source, to: target)
            #if os(iOS)
            // the app sends it in the background too, while the iPhone is locked
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: target.path)
            let options: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let options: Data.WritingOptions = .atomic
            #endif
            do { try JSONEncoder().encode(i).write(to: dir.appendingPathComponent(i.id + ".json"), options: options) } catch {
                try? fm.moveItem(at: target, to: source)
                throw error
            }
            return true
        } catch { return false }
    }

    /// Oldest first
    static func list(in dir: URL) -> [Item] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "json" }
            .compactMap { try? JSONDecoder().decode(Item.self, from: Data(contentsOf: $0)) }
            .filter { fm.fileExists(atPath: file($0, in: dir).path) }
            .sorted { ($0.created, $0.id) < ($1.created, $1.id) }
    }

    /// Only once Drime has it.
    static func remove(_ i: Item, in dir: URL) {
        try? FileManager.default.removeItem(at: dir.appendingPathComponent(i.id + ".json"))
        try? FileManager.default.removeItem(at: file(i, in: dir))
    }
}
