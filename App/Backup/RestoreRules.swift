import Foundation

// "Restore Originals", the part without iOS: what is kept about a restore, which photos it takes, what fits on the iPhone
// and when iOS is asked to remove small copies. Foundation only – tested by scripts/check-restore.swift.

/// What a restore has to remember, so it goes on where it was after a pause, a lost connection or the end of the app.
/// Which originals are still missing is not kept: the library itself says so. New fields must be Optional.
struct RestoreState: Codable, Equatable, Sendable {
    /// Accepted by the owner and not finished
    var active = false
    var paused = false
    /// Folders of other devices in Drime (and of this one) whose photos come, too
    var devices: [String] = []
    /// Synced shared albums that are made again
    var albums: [String] = []
    var done = 0
    var doneBytes: Int64 = 0
    /// Small copies (localIdentifiers) whose original is back, waiting to be removed with the button
    var copies: [String] = []
    var copyBytes: Int64?
    /// Files in Drime whose photo went into Apple's Hidden album. Apps can't see in there: without this they would come
    /// again with every restore, and Hide would take out again what is visible to it.
    var hidden: [Int64] = []
    var made: [String: MadeAlbum] = [:]
    /// Photos that could not be restored in the last run
    var problems: [String] = []
    var finished: Date?

    struct MadeAlbum: Codable, Equatable, Sendable {
        /// The new album in Photos
        var lid: String
        /// Files in Drime that are in it already
        var done: [Int64] = []
    }
}

enum RestoreRules {
    static let gigabyte: Int64 = 1_000_000_000
    /// Space to leave free, in GB: the first is the least there is
    static let keepChoices = [5, 10, 20, 50]
    static let keepDefault = 10
    static func keep(_ stored: Int?) -> Int { max(keepChoices[0], stored ?? keepDefault) }

    /// The device a file in Drime came from: the first folder below "Camera uploads" ("" = none).
    static func device(_ folder: String) -> String { folder.split(separator: "/").first.map(String.init) ?? "" }
    /// The same with backup folders that were chosen (`places`, as the listing names them): this iPhone's now (`mine`) counts like
    /// its folder in "Camera uploads" (`own`), any other one under its whole path.
    static func device(_ folder: String, own: String, mine: String?, places: [String]) -> String {
        func lies(in p: String) -> Bool { !p.isEmpty && (folder == p || folder.hasPrefix(p + "/")) }
        if let mine, lies(in: mine) { return own }
        return places.filter(lies).max { $0.count < $1.count } ?? device(folder)
    }

    enum Place: Equatable, Sendable {
        case here
        /// Removed from this iPhone by Free Up Space, Optimize or Hide
        case freed
        /// Only in Drime
        case cloud(device: String)
    }
    /// Does this photo come back? Always those removed from this iPhone. A hidden one of this iPhone that is only in Drime was
    /// removed by Hide (before a reinstall); any other photo that is only in Drime was deleted here or is of another device.
    static func wanted(_ p: Place, hidden: Bool, own: String, devices: Set<String>) -> Bool {
        switch p {
        case .here: false
        case .freed: true
        case .cloud(let d): (hidden && !own.isEmpty && d == own) || devices.contains(d)
        }
    }

    /// A photo is on the iPhone twice for a moment: the file from Drime, and what Photos makes of it.
    static func fits(_ size: Int64, free: Int64, onTheWay: Int64, keep: Int) -> Bool {
        free - 2 * onTheWay - 2 * size >= Int64(keep) * gigabyte
    }
}
