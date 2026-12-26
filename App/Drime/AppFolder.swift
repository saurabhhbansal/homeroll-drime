import Foundation

/// The app's own folder at the top of the Drive: the copy of the analysis, "Shared", "Synced Albums" and "AI Assistants".
///
/// It was called "HomeRoll Drime" and is still used under that name where it exists: other devices of the owner may run an
/// older version, which would make a second one if it were renamed. New accounts get "Fotos". A folder somebody made
/// themselves (or shared) with that name is left alone.
enum AppFolder {
    static let name = "Fotos", before = "HomeRoll Drime", spare = "Fotos App"

    struct Found: Equatable, Sendable { let id: Int64; let name: String; let content: [String]; var foreign = false }

    /// What the app puts into it
    static func isOurs(_ content: [String]) -> Bool {
        content.contains { $0 == "Shared" || $0 == "Synced Albums" || $0 == "AI Assistants" || $0.hasPrefix("analysis-v") }
    }

    enum Choice: Equatable, Sendable { case use(Int64), make(String) }

    /// Among folders called `name` or `spare`: the one with our things in it, else an empty one (made a moment ago by another part of the app)
    static func choose(_ all: [Found]) -> Choice {
        let l = all.filter { !$0.foreign && [name, spare].contains($0.name) }.sorted { $0.id < $1.id }
        if let f = l.first(where: { isOurs($0.content) }) ?? l.first(where: { $0.content.isEmpty }) { return .use(f.id) }
        return .make(all.contains { $0.name == name } ? spare : name)
    }
}
