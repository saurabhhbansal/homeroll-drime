// Where backups go in Drime (App/Drime/BackupLocation.swift).
// swiftc -parse-as-library App/Drime/BackupLocation.swift scripts/check-location.swift -o /tmp/check-location && /tmp/check-location
import Foundation

@main enum CheckLocation {
    static func main() throws {
        typealias R = LocationRules
        typealias L = BackupLocation
        func check(_ ok: Bool, _ what: String) { precondition(ok, what) }

        check(R.shown(["Camera uploads", "iPhone", "2026"]) == "iPhone/2026", "below Camera uploads as always")
        check(R.shown(["My Photos", "iPhone"]) == "My Photos/iPhone", "elsewhere from the top")
        check(R.sortedByMonth(["2025", "2026"]) && R.sortedByMonth(["Paris", "2026"]), "month folders of Drime's app")
        check(!R.sortedByMonth(["Paris 2024", "20245", "DCIM", "3026"]) && !R.sortedByMonth([]), "no month folders")
        check(R.device(["Old iPhone"], otherwise: "iPhone") == "Old iPhone", "the only device folder is taken")
        check(R.device(["A", "B"], otherwise: "iPhone") == "iPhone" && R.device([], otherwise: "iPhone") == "iPhone", "else a folder of its own")
        check(R.device(["2026"], otherwise: "iPhone") == "iPhone", "a year is no device")

        let utc = TimeZone(identifier: "UTC")!, late = Date(timeIntervalSince1970: 1_790_812_800 - 60)   // 30 Sep 2026, 23:59 UTC
        check(R.month(late, zone: utc) == ["2026", "09"], "month: \(R.month(late, zone: utc))")
        check(R.month(late, zone: TimeZone(secondsFromGMT: 3600)!) == ["2026", "10"], "the month where the photo's owner is")

        check(R.typed(" /My Photos/ iPhone / ") == ["My Photos", "iPhone"], "typed path")
        check(R.typed("a\\b") == ["a", "b"], "backslash")
        check(R.typed(" / ") == nil && R.typed("") == nil && R.typed("a/../b") == nil, "no path")
        check(R.match("photos", in: ["Photos", "photos"]) == 1 && R.match("PHOTOS", in: ["x", "Photos"]) == 1 && R.match("y", in: ["x"]) == nil, "name found")

        check(R.choice(id: 1, names: []) == .nowhere && R.choice(id: 1, names: ["Camera uploads"]) == .nowhere, "not the top")
        check(R.choice(id: 1, names: ["Camera uploads", "Pixel"]) == .device("Pixel"), "a device folder")
        check(R.choice(id: 7, names: ["Camera uploads", "Pixel", "x"]) == .folder(L(id: 7, path: "Camera uploads/Pixel/x")), "deeper")
        check(R.choice(id: 7, names: ["Photos"]) == .folder(L(id: 7, path: "Photos")), "elsewhere")

        let a = [L(id: 1, path: "A"), L(id: 2, path: "B")], b = [L(id: 2, path: "B2"), L(id: 3, path: "C"), L(id: 0, path: "bad")]
        check(R.union(a, b) == [L(id: 1, path: "A"), L(id: 2, path: "B2"), L(id: 3, path: "C")], "no folder is ever lost")
        check(R.incomplete(a, known: b.filter { $0.id > 0 }) && !R.incomplete(a, known: [a[0]]), "written only when something is missing")

        let team = L(id: 9, path: "Camera uploads/iPhone", workspace: 5, workspaceName: "Family")
        check(R.choice(id: 9, names: ["Camera uploads", "iPhone"], workspace: (5, "Family")) == .folder(team), "a device folder in another workspace")
        check(R.choice(id: 1, names: ["Camera uploads"], workspace: (5, "Family")) == .nowhere, "not all devices of a workspace")
        check(team.listed == "Family/Camera uploads/iPhone" && L(id: 7, path: "Camera uploads/Pixel/x").listed == "Pixel/x", "as in the listing")
        check(team.title == "Family / Camera uploads / iPhone" && a[0].title == "A", "title")
        check(R.shown(["Camera uploads", "iPhone"], workspace: "Family") == "Family/Camera uploads/iPhone", "told apart from the personal one")
        check(R.workspaces(chosen: team, known: [team, a[0]]) == [5, 0] && R.workspaces(chosen: nil, known: [team]) == [0, 5]
              && R.workspaces(chosen: a[0], known: a) == [0] && R.workspaces(chosen: nil, known: []) == [0], "workspaces")

        let f = LocationFile(version: 1, folders: a)
        check(LocationFile.read(try JSONEncoder().encode(f)) == f, "file")
        check(LocationFile.read(Data(#"{"folders":[{"id":5,"path":"X","new":1}],"later":true}"#.utf8))?.folders == [L(id: 5, path: "X")], "a later version's file")
        check(LocationFile.read(Data("[]".utf8)) == nil && !LocationFile.matches("drime-photos-hidden.json"), "another file")
        print("backup location: ok")
    }
}
