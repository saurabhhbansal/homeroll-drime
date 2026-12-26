import Foundation

// The rules of "Restore Originals", without iOS:
//   swiftc -parse-as-library App/Backup/RestoreRules.swift scripts/check-restore.swift -o /tmp/check-restore && /tmp/check-restore

@main enum CheckRestore {
    static func main() throws {
        var failed = 0
        func check(_ ok: Bool, _ what: String) { print("\(ok ? "ok  " : "FAIL") \(what)"); if !ok { failed += 1 } }
        typealias R = RestoreRules

        // what comes back
        let own = "My iPhone"
        check(R.device("My iPhone/Trips") == own && R.device(own) == own && R.device("") == "", "the device is the first folder")
        let places = ["My Photos/Phone", "Family/Trips", "My Photos"]
        func device(_ f: String) -> String { R.device(f, own: own, mine: places[0], places: places) }
        check(device("My Photos/Phone/2026/09") == own && device("My Photos/Phone") == own, "the folder this iPhone backs up to now")
        check(device("Family/Trips/2026") == "Family/Trips" && device("My Photos/Phone 2/x") == "My Photos", "another chosen folder")
        check(device("My iPhone/Trips") == own && device("Old/x") == "Old", "Camera uploads as before")
        check(R.wanted(.freed, hidden: false, own: own, devices: []) && R.wanted(.freed, hidden: true, own: own, devices: []), "always what was removed from this iPhone")
        check(!R.wanted(.here, hidden: false, own: own, devices: [own]), "never what is there")
        check(!R.wanted(.cloud(device: "Old"), hidden: false, own: own, devices: []), "another device only when chosen")
        check(R.wanted(.cloud(device: "Old"), hidden: true, own: own, devices: ["Old"]), "chosen: its hidden ones, too")
        check(!R.wanted(.cloud(device: "Old"), hidden: true, own: own, devices: []), "not chosen: not its hidden ones either")
        check(!R.wanted(.cloud(device: own), hidden: false, own: own, devices: []), "what was deleted here stays away")
        check(R.wanted(.cloud(device: own), hidden: true, own: own, devices: []), "hidden here before a reinstall")
        check(!R.wanted(.cloud(device: ""), hidden: true, own: "", devices: []), "no device is not this one")

        // space
        let gb = R.gigabyte
        check(R.keep(nil) == 10 && R.keep(1) == 5 && R.keep(50) == 50, "10 GB unless chosen, never below 5")
        check(R.fits(gb, free: 12 * gb, onTheWay: 0, keep: 10) && !R.fits(gb + 1, free: 12 * gb, onTheWay: 0, keep: 10), "twice the size while it is made")
        check(!R.fits(gb, free: 12 * gb, onTheWay: 1, keep: 10), "those on the way count")

        // what is kept
        var s = RestoreState(active: true, devices: ["Old"], copies: ["a"], hidden: [7])
        s.made["x"] = .init(lid: "l", done: [1, 2]); s.finished = Date(timeIntervalSince1970: 5)
        check(try JSONDecoder().decode(RestoreState.self, from: JSONEncoder().encode(s)) == s, "stored and read again")

        print(failed == 0 ? "all good" : "\(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
