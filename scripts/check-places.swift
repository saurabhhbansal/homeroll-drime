import Foundation

/// Town and country of a location, with the list that ships in the app: `swiftc … && check-places Resources/places.bin`
@main struct CheckPlaces {
    static func main() throws {
        let file = try Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[1]))
        var failed = false
        let began = Date()
        guard let p = PlaceNames(file) else { fatalError("places.bin cannot be read") }
        let loaded = Date().timeIntervalSince(began)
        func expect(_ la: Double, _ lo: Double, _ city: String?, _ country: String?, _ what: String) {
            let got = p.place(la, lo)
            if got?.city != city || got?.country != country { print("\(what): \(String(describing: got))"); failed = true }
        }
        expect(48.1374, 11.5755, "Munich", "Germany", "a city's centre")
        expect(28.6129, 77.2295, "Delhi", "India", "India Gate")
        expect(19.0896, 72.8656, "Mumbai", "India", "the airport is still the city")
        expect(41.8902, 12.4922, "Rome", "Italy", "the Colosseum")
        expect(1.2834, 103.8607, "Singapore", "Singapore", "a city state")
        expect(-33.8568, 151.2153, "Sydney", "Australia", "south and east")
        expect(37.8199, -122.4783, "San Francisco", "United States", "the Golden Gate Bridge")
        expect(36.5054, -117.0794, nil, "United States", "Death Valley: no town near it, the country is known all the same")
        expect(-25.3444, 131.0369, nil, nil, "Uluru: 200 km and more from any town")
        expect(0, 0, nil, nil, "how some cameras write \"unknown\"")
        expect(30, -40, nil, nil, "the middle of the Atlantic")
        expect(95, 10, nil, nil, "no such latitude")
        precondition(p.place(nil, 10) == nil && p.place(10, nil) == nil, "half a location is none")
        // the date line runs between them, and near the poles the square degrees get narrow
        precondition(p.place(-16.8, 179.99)?.country == "Fiji" && p.place(-16.8, -179.99)?.country == "Fiji", "both sides of the date line")
        precondition(p.place(78.2232, 15.6267)?.country == "Svalbard & Jan Mayen", "far north: \(String(describing: p.place(78.2232, 15.6267)))")
        for la in [-90.0, 90] { for lo in [-180.0, 180] { _ = p.place(la, lo) } }

        // files that are cut off are refused, not read past their end
        for n in [0, 4, 8, 100, file.count / 2] { precondition(PlaceNames(file.prefix(n)) == nil, "cut off at \(n)") }

        guard !failed else { exit(1) }

        let start = Date()
        var known = 0
        for i in 0..<80_000 where p.place(35 + Double(i % 300) / 20, 5 + Double(i / 300) / 20) != nil { known += 1 }
        print("places: ok (\(Int(loaded * 1000)) ms to load, 80 000 photos in \(Int(Date().timeIntervalSince(start) * 1000)) ms, \(known) with a place)")
    }
}
