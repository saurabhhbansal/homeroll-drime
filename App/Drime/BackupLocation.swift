import Foundation

// Where backups go in Drime, the part without iOS. Foundation only – tested by scripts/check-location.swift.

/// A folder the owner chose. Drime's ID counts: renamed or moved there, it stays the same folder. New fields must be Optional.
struct BackupLocation: Codable, Equatable, Hashable, Sendable {
    var id: Int64
    /// From the top of the Drive ("My Photos/iPhone"), as last seen
    var path: String
    /// nil: the personal workspace
    var workspace: Int64?
    var workspaceName: String?

    /// As the listing names it (`CloudItem.folder`)
    var listed: String { LocationRules.shown(path.split(separator: "/").map(String.init), workspace: workspaceName) }
    /// For people: with the workspace in front
    var title: String { ([workspaceName].compactMap { $0 } + path.split(separator: "/").map(String.init)).joined(separator: " / ") }
}

/// How new files are filed below the backup folder. Files that are there already stay where they are.
enum BackupFolders: String, CaseIterable, Sendable {
    /// One folder per album, everything else directly in the backup folder
    case album
    /// "2026/09", what Drime's own app calls "Organize by month"
    case month
    case none
}

/// What this device keeps about it (UserDefaults `backup.location`). New fields must be Optional.
struct LocationState: Codable, Equatable, Sendable {
    /// The Drime account the IDs belong to
    var account: Int64?
    /// nil: "Camera uploads/<device>"
    var chosen: BackupLocation?
    /// Every folder a backup ever went to, of all devices: they stay part of the library
    var known: [BackupLocation]?
}

/// The same list in Drime ("Camera uploads/drime-photos-folders.json"), for the other devices and after a reinstall.
struct LocationFile: Codable, Equatable, Sendable {
    static let name = "drime-photos-folders.json"
    static func matches(_ n: String) -> Bool { n == name || n == "." + name }

    var version: Int?
    var folders: [BackupLocation]

    /// nil: not such a file
    static func read(_ d: Data) -> LocationFile? {
        guard d.count < 1 << 20 else { return nil }
        return try? JSONDecoder().decode(LocationFile.self, from: d)
    }
}

enum LocationRules {
    /// The folder Drime's own app makes for backups (same English name in every language)
    static let standard = "Camera uploads"

    /// Both lists together, one entry per folder. The later list knows the newer path.
    static func union(_ a: [BackupLocation], _ b: [BackupLocation]) -> [BackupLocation] {
        var out = Dictionary(a.map { ($0.id, $0) }, uniquingKeysWith: { _, n in n })
        for l in b where l.id > 0 { out[l.id] = l }
        return out.values.filter { $0.id > 0 }.sorted { $0.id < $1.id }
    }

    /// The list in Drime lacks a folder this device knows
    static func incomplete(_ stored: [BackupLocation], known: [BackupLocation]) -> Bool {
        !Set(known.map(\.id)).isSubset(of: stored.map(\.id))
    }

    /// The path as the listing has it: below "Camera uploads" without that name, elsewhere from the top of the Drive.
    /// In another workspace with its name in front.
    static func shown(_ names: [String], workspace: String? = nil) -> String {
        if let workspace { return ([workspace] + names).joined(separator: "/") }
        return (names.first == standard ? Array(names.dropFirst()) : names).joined(separator: "/")
    }

    /// Where files are looked for: always the personal workspace, first the one backups go to now.
    static func workspaces(chosen: BackupLocation?, known: [BackupLocation]) -> [Int64] {
        var out: [Int64] = chosen.map { [$0.workspace ?? 0] } ?? []
        let all: [Int64] = [0] + known.map { $0.workspace ?? 0 }
        for w in all where !out.contains(w) { out.append(w) }
        return out
    }

    static func isYear(_ n: String) -> Bool {
        n.count == 4 && (n.hasPrefix("19") || n.hasPrefix("20")) && n.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Drime's app (or somebody) sorts by month in this folder: new photos follow that.
    static func sortedByMonth(_ folders: [String]) -> Bool { folders.contains(where: isYear) }

    /// This device's folder in "Camera uploads" where nobody chose one: the one that is there, if it is the only one.
    static func device(_ folders: [String], otherwise name: String) -> String {
        let devices = folders.filter { !isYear($0) }
        return devices.count == 1 ? devices[0] : name
    }

    /// ["2026", "09"]
    static func month(_ d: Date, zone: TimeZone = .current) -> [String] {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = zone
        let p = c.dateComponents([.year, .month], from: d)
        return [String(format: "%04d", p.year ?? 1970), String(format: "%02d", p.month ?? 1)]
    }

    /// A typed path as folder names; nil if it can't be one.
    static func typed(_ s: String) -> [String]? {
        let parts = s.replacingOccurrences(of: "\\", with: "/").split(separator: "/")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !parts.isEmpty, parts.count <= 20, parts.allSatisfy({ !$0.hasPrefix(".") && $0.count <= 120 }) else { return nil }
        return parts
    }

    /// The folder with this name: written exactly like it, else without regard to capitals.
    static func match(_ name: String, in folders: [String]) -> Int? {
        folders.firstIndex(of: name) ?? folders.firstIndex { $0.compare(name, options: .caseInsensitive) == .orderedSame }
    }

    enum Choice: Equatable, Sendable {
        /// "Camera uploads/<name>", which has always been a setting of its own
        case device(String)
        case folder(BackupLocation)
        /// The top of the Drive and "Camera uploads" itself hold more than one device's photos
        case nowhere
    }
    static func choice(id: Int64, names: [String], workspace: (id: Int64, name: String)? = nil) -> Choice {
        if names.isEmpty || names == [standard] { return .nowhere }
        if let workspace {
            return .folder(BackupLocation(id: id, path: names.joined(separator: "/"), workspace: workspace.id, workspaceName: workspace.name))
        }
        if names.count == 2, names[0] == standard { return .device(names[1]) }
        return .folder(BackupLocation(id: id, path: names.joined(separator: "/")))
    }
}
